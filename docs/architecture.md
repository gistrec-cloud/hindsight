# Устройство

## Манифесты: каталог auto-deploy k3s

`deploy/deploy.sh` кладёт три файла в `/var/lib/rancher/k3s/server/manifests/`,
и k3s применяет их сам как AddOn в `kube-system`:

| Файл | Шаблон | Что внутри |
|---|---|---|
| `hindsight-base.yaml` | `k8s/base.yaml.j2` | Namespace, PriorityClass `hindsight`, StorageClass `hindsight-local-retain` |
| `hindsight-secrets.yaml` | `k8s/secrets.yaml.j2` | четыре Secret (файл 0600 root) |
| `hindsight.yaml` | `k8s/hindsight.yaml.j2` + `k8s/edge.yaml.j2` | Postgres (StatefulSet и PVC), API, CP, edge (Deployment, ConfigMap, PVC сертификатов), Service, NetworkPolicy |

Общие макросы лежат в `k8s/macros.j2`.

Почему не `kubectl apply`: kubeconfig не нужен, повторный деплой с тем же
содержимым ничего не меняет, а k3s заново применяет файлы на каждом старте,
в том числе после перезагрузки хоста. Цена этого: ошибки применения не
возвращаются в скрипт. Поэтому после записи каждого файла `deploy.sh` ждёт,
пока в `spec.checksum` его AddOn появится sha256 записанного файла: k3s пишет
его только после успешного применения. Не дождался за 180 с — печатает события
AddOn и останавливается; подробнее: `k3s kubectl -n kube-system describe addon hindsight`.

Порядок деплоя такой:

1. base, ждём его AddOn;
2. секреты, ждём их AddOn;
3. поды, ждём их AddOn;
4. ждём rollout.

Сумма набора стоит аннотацией в шаблоне подов, которые его читают. Поэтому
смена ключа LLM перезапускает только API, а смена клиентского токена только
edge. Postgres при смене ключей не перезапускается: его пароли нужны только
initdb, а меняют их вручную ([operations.md](operations.md#ротация-ключей)).

Файл на хост пишется через `DEST.tmp` с последующим переименованием. k3s
читает только `*.yaml`, поэтому недописанный файл он не увидит. Если файл не
изменился (совпал sha256), его не трогают.

**Удаление файла ресурсы не удаляет** (документация k3s), а удаление объекта из
файла удаляет его. Полный снос описан в [operations.md](operations.md#снос).

## Экспозиция: hostPort с hostIP

NodePort k3s без `nodeport-addresses` слушает все адреса узла: kube-proxy
делает DNAT для любого локального адреса, и пакет уходит в FORWARD мимо
INPUT-правил файрвола. Поэтому всё публикуется через `hostPort` с `hostIP`.
Плагин CNI portmap при заданном hostIP добавляет в DNAT-правило `-d <hostIP>`
(containernetworking/plugins, `portmap_iptables.go`), так что на других адресах
узла правило не срабатывает.

- **Edge** публикуется на `:80` и `:443` адреса из A-записи `edge_dns_name`.
  `deploy.sh` перед деплоем проверяет, что этот адрес есть на хосте.
- **API** публикуется на `:31888` адреса с интерфейса `mesh_interface`. Этот
  вход только для парента netdata: `/health/ready` и `/metrics`.
- **CP** наружу не публикуется, к нему ходят только через edge.

Из-за hostPort два пода одной Deployment не уживутся, поэтому стратегия
`Recreate`. Она же нужна воркеру: `HINDSIGHT_API_WORKER_ID` стабильный, а
экземпляр один.

NetworkPolicy (встроенный в k3s kube-router):

- к Postgres пускает только API;
- к API пускает edge, CP и `api_allow_from` (меш);
- к CP пускает только edge;
- к edge пускает всех на 8080/8443.

Источник после DNAT не меняется. Пробы kubelet проходят по правилу kube-router
«from local node».

## Edge: nginx + lego

Один под с двумя контейнерами. Оба работают без root и без capabilities под
одним UID 101 (пользователь nginx в `nginx-unprivileged`), поэтому ключ
сертификата, который lego пишет с правами 0600, nginx читает без общих групп.

- **nginx** слушает 8080/8443 и публикуется на hostPort 80/443.
  - `:80` отдаёт только `/.well-known/acme-challenge/` и 301 на https для своих
    имён, остальное обрывает.
  - `:443` обслуживают два `server` по точному `server_name`, на чужой SNI
    отвечает `ssl_reject_handshake`.
- **Имя API.**
  - Клиентский `Authorization: Bearer <токен>` превращается через `map` в имя
    клиента. Пустое имя получает 401, запрос до API не доходит.
  - В API уходит общий tenant-ключ (`upstream-auth.conf` из Secret).
  - Права клиента — второй `map` по строке «клиент метод `$request_uri`»
    (`client_acl` в `deploy/config.yaml`, строки генерирует `render.py` из
    закрытого списка операций `BANK_OPS`). Чужой банк, список банков,
    `clone`/`transfer`/`aliases`/`import`, правка config и неоднозначные пути
    получают 403 до API. Проверяется исходный `$request_uri`, потому что
    именно его получает API. Инструменты MCP ограничивает сам API
    (`mcp_enabled_tools`), edge их не видит ([clients.md](clients.md)).
  - В лог пишется имя клиента, а не токен.
  - `/metrics`, `/docs`, `/redoc` и `/openapi.json` отдают 404.
  - Лимиты на IP: `limit_req` (`edge_rate`, `edge_burst`), `limit_conn`, тело
    запроса до `edge_max_body`.
  - `/mcp/` работает без буферизации, таймаут 1 ч.
- **Имя UI.**
  - Сначала `auth_basic` (bcrypt-строка из 1Password), затем вход по ключу CP
    на странице UI.
  - `/api/auth/login` принимает 5 попыток в минуту с одного адреса.
  - Пароль basic-auth в CP не передаётся.
  - `/api/health` открыт без пароля для пробы и отдаёт только статус.
- **Сертификаты.**
  - Путь в `ssl_certificate` содержит `$ssl_server_name`, поэтому nginx читает
    сертификат на каждом рукопожатии. Он стартует без сертификата
    (рукопожатие не проходит, пока lego его не выпустил) и подхватывает
    продление без reload.
  - Подставить в путь произвольное имя нельзя: сервер выбирается по точному
    `server_name`.
- **lego** (`lego run` в цикле раз в 12 ч, после ошибки через 20 мин).
  - Выпускает по сертификату на каждое имя через HTTP-01 webroot (общий
    emptyDir с nginx).
  - Аккаунт и сертификаты хранятся на PVC с политикой Retain.
  - При `acme_staging` используется сервер LE staging и свой каталог на томе,
    поэтому переключение на боевой сервер само выпускает новый сертификат.
- **Проверка без кластера.** `deploy/edge-test.sh` (запускается в CI) берёт
  образы nginx и lego из `config.yaml` по digest и отрендеренный с фикстурами
  конфиг: `nginx -t`, запросы к поднятому edge с самоподписанными
  сертификатами (401, 404, 413, 502 с токеном, ACME webroot) и прогон `lego.sh`
  до обращения к ACME-серверу.

## Ресурсы

Все поды Burstable (requests < limits). У них положительный `oom_score_adj`,
поэтому при нехватке памяти на хосте ядро убьёт наш под раньше соседних
процессов. PriorityClass ниже системных и без вытеснения.

| Под | requests | limits | ephemeral (req/lim) |
|---|---|---|---|
| hindsight-api | 250m / 1Gi | 2 / 2560Mi | 256Mi / 1Gi |
| hindsight-cp | 50m / 128Mi | 500m / 384Mi | 64Mi / 512Mi |
| hindsight-postgres | 100m / 384Mi | 1 / 1Gi (+ /dev/shm 128Mi) | 128Mi / 1Gi |
| hindsight-edge (nginx + lego) | 25m / 64Mi | 0.7 / 256Mi | 32Mi / 256Mi |
| **итого** | **~0.43 / ~1.6Gi** | **~4.2 / ~4.1Gi** | |

Диск:

- образы к загрузке: ≈ 0.55 GiB (pgvector) + ≈ 0.8 GiB (API, сжатый) +
  0.09 GiB (CP) + ≈ 0.05 GiB (nginx и lego);
- база: единицы ГБ в первый год;
- локальные дампы за 7 дней.

## Образ API

Официальные образы Hindsight намеренно не ставят ONNX Runtime. В full-образе
он есть транзитивно через `flashrank`, но вместе с ним идут torch и три модели:
1.83 GiB сжатым, около 4.5 GB на диске.

Поэтому образ собирается свой, из `docker/hindsight-api`:

- slim 1.3.1;
- зависимости extra `local-onnx` версиями из `uv.lock` тега;
- модели, закреплённые коммитом HF и sha256 (`models.txt`).

Сборку делает `.github/workflows/image.yml`, образ публикуется в
`ghcr.io/gistrec-cloud/hindsight-api-onnx`. Модели и их выбор описаны в
[models.md](models.md).

## Конфигурация

Все несекретные настройки с комментариями лежат в `deploy/config.yaml`.
Машинно-локальные переопределения кладут в `deploy/local.yaml` (gitignored).
Самое частое:

| Ключ | Смысл |
|---|---|
| `host`, `edge_dns_name`, `mesh_interface` | ssh-алиас хоста, имя, по которому ищется публичный адрес, и интерфейс меша |
| `api_image`, `cp_image`, `postgres_image`, `edge_image`, `lego_image` | образы, **только по digest** |
| `api_hostname`, `ui_hostname` | имена в сертификатах и `server_name` |
| `acme_staging` | сервер LE staging для первого выпуска |
| `llm_provider`, `llm_model`, `llm_ops` | общая модель и переопределения по операциям (`HINDSIGHT_API_<OP>_LLM_*`) |
| `api_extra_env` | прочее несекретное окружение API |
| `backup_*` | расписание, срок хранения, бакет |

`deploy/render.py` проверяет перед рендером:

- образы закреплены по digest;
- секреты нужной формы, клиентские токены разные;
- в `llm_ops` нет опечаток в именах операций и полей;
- получатель age корректен.

Значения секретов скрипт не печатает.
