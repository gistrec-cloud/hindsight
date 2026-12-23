# Эксплуатация

Хост указан в `deploy/config.yaml` (`host`, ssh-алиас; сейчас `germany-02`).
kubectl на нём вызывается так:

```bash
ssh germany-02 sudo k3s kubectl -n hindsight …
```

Что лежит в репозитории `gistrec-cloud/infra`, а не здесь:

- k3s и `nodeport-addresses`;
- DNS-записи `hindsight` и `hindsight-ui`;
- storage и бакет бэкапа в Gcore;
- пробы доступности у парента netdata (httpcheck, x509check) и сбор метрик;
- подключение `ops/netdata/health.d` этого репо.

## Что где

| | где | имя |
|---|---|---|
| API (+ `/mcp`) | под `hindsight-api` | `https://hindsight.gistrec.cloud`; по мешу `:31888`, только health и метрики |
| UI (Control Plane) | под `hindsight-cp` | `https://hindsight-ui.gistrec.cloud` (basic-auth, затем ключ CP) |
| TLS, токены клиентов, лимиты | под `hindsight-edge` (nginx + lego) | `:80/:443` edge-адреса, сертификаты на PVC `hindsight-edge-certs` |
| Postgres 17 + pgvector 0.8.7 | `hindsight-postgres-0`, PVC `data-hindsight-postgres-0` (класс `hindsight-local-retain`) | Service `hindsight-postgres` внутри кластера |
| Бэкап | `hindsight-backup.timer`, 02:40 | `/var/backups/hindsight`, бакет `hindsight-backup`, каталог `<host>/` |
| Образ API | `ghcr.io/gistrec-cloud/hindsight-api-onnx` | `docker/hindsight-api`, `.github/workflows/image.yml` |
| Алерты на метрики | парент netdata | `ops/netdata/health.d/hindsight_metrics.conf` |

## Секреты: 1Password

`deploy.sh` читает секреты одним вызовом `op inject` по ссылкам из
`deploy/secrets.tpl.json`:

- значения пишутся во временный файл 0600 и удаляются при выходе;
- в аргументы команд и в вывод значения не попадают;
- на хост они уходят через stdin ssh.

Серверные секреты и админский токен (`hindsight-admin`) лежат в хранилище
**Gistrec Cloud**. Токены агентов (`hindsight-clients`) лежат в **Agent Access**:
агенты (smoke-тесты, бенчмарки, MCP-конфиги) читают их read-only service
account'ом без Touch ID. Права токенов — `client_acl` в `deploy/config.yaml`
([clients.md](clients.md)). Заводит все
записи `deploy/init-1password.sh`, ключ LLM он спрашивает со скрытым вводом
(или берёт по `--llm-key-ref`). Записи создаются только после того, как
собраны и проверены все входные данные:

```bash
# hindsight, hindsight-clients, hindsight-admin, документ с identity age
deploy/init-1password.sh --ui-user <user> --acme-email <email> --llm-key-ref 'op://<vault>/<запись>/<поле>'
# hindsight-backup-s3 (после terraform apply storage)
deploy/init-1password.sh --s3 <путь к infra>
```

Что делает скрипт:

- генерирует ключи и токены клиентов (`openssl rand -hex 32`);
- ключ LLM берёт из другой записи 1P по `--llm-key-ref` (`op read` в pipe), а
  без флага спрашивает со скрытым вводом; без флага и без терминала — ошибка;
- email для Let's Encrypt берёт из `--acme-email` или спрашивает;
- пароль UI генерирует (`openssl rand -base64 24` без `/+=`) и кладёт в поле
  `ui_password`, bcrypt-строку делает `htpasswd -niB` с паролем на stdin; с
  `--ask-ui-password` пароль спрашивает `htpasswd -nB`;
- создаёт identity age (`age-keygen`, нужен `brew install age`), кладёт её в
  Document и записывает публичную часть в `backup_age_recipient`;
- в режиме `--s3` берёт ключ storage из `terraform output` infra;
- список полей берёт из `deploy/secrets.tpl.json`, существующие записи не
  трогает (сообщает «уже есть»);
- значения не печатает и не передаёт в аргументах: JSON записи уходит в `op`
  через pipe, identity age — файлом из временного каталога 0700 (в аргументе
  только путь), который удаляется при выходе.

Справка по полям (что скрипт заводит и как получить значение вручную):

| Запись | Поле | Что | Как получить |
|---|---|---|---|
| `hindsight` | `tenant_api_key` | общий ключ API: его знают edge, CP и API, клиентам он не выдаётся | `openssl rand -hex 32` |
| | `cp_access_key` | ключ входа в UI | `openssl rand -hex 32` |
| | `db_password` | пароль роли `hindsight` в Postgres | `openssl rand -hex 32` |
| | `pg_superuser_password` | пароль `postgres` (нужен initdb и дампу) | `openssl rand -hex 32` |
| | `llm_api_key` | ключ Anthropic API, лучше с лимитом расходов | консоль Anthropic |
| | `ui_htpasswd` | строка basic-auth UI `user:$2y$…` | `htpasswd -nB <user>` (пароль вводится интерактивно) |
| | `ui_password` | пароль basic-auth UI для человека; `deploy.sh` его не читает | генерирует скрипт |
| | `acme_email` | email аккаунта Let's Encrypt | |
| | `backup_age_recipient` | публичный ключ age `age1…` | `age-keygen`, см. ниже |
| `hindsight-backup-s3` | `access_key_id`, `secret_access_key` | ключ storage бэкапа | output terraform в infra: `s3_hindsight_backups_access_key` / `_secret_key` |
| `hindsight-clients` (хранилище **Agent Access**) | `omp-mac`, `claude-code`, `agent` | токены агентов, имя поля = имя клиента; агенты читают их read-only service account'ом (`agent-secret`, [clients.md](clients.md#токены)) | `openssl rand -hex 32` на каждого |
| `hindsight-admin` | `curl` | админский токен, все банки; человек читает его `op read` с Touch ID | `openssl rand -hex 32` |
| `hindsight-private-clients` | `clients` | приватные банки и клиенты, JSON ([ниже](#приватные-банки)) | скрипт создаёт `{}` |
| `hindsight-backup age identity` (Document) | | приватный ключ age; `deploy.sh` его не читает | файл `age-keygen` целиком |

Правила для ручной правки:

- Значения вставляют в приложении 1Password, а не через `op item create` с
  аргументами (аргументы видны в `ps` и истории шелла).
- Для генерации: `openssl rand -hex 32 | pbcopy`, затем вставить в поле.
- Новый клиент добавляется тремя шагами: поле в `hindsight-clients` (агент) или
  `hindsight-admin` (админ), строка в `client_tokens` в `deploy/secrets.tpl.json`
  и права в `client_acl` в `deploy/config.yaml` (без них `render.py` откажет).
- Секретное окружение API сверх перечисленного (ключ другого провайдера для
  операции, `CLAUDE_CODE_OAUTH_TOKEN`) задаётся ключом `llm_secret_env` в
  `secrets.tpl.json` и попадает в Secret `hindsight-api`.

### Приватные банки

`deploy/config.yaml` публичный, поэтому банки кроме `gistrec` и клиенты для
других машин лежат в поле `clients` записи `hindsight-private-clients`
(хранилище **Gistrec Cloud**). `render.py` добавляет их к `client_acl` и
`client_tokens`:

```json
{
  "omp-mac": {"banks": ["<банк>"]},
  "<новый клиент>": {"token": "<openssl rand -hex 32>", "banks": ["<банк>"]}
}
```

- Клиенту из `config.yaml` добавляются банки, новому клиенту нужен `token`.
- Без записи или с неверным JSON деплой останавливается до изменений на хосте.
- После правки — `deploy/deploy.sh`, перезапускается только edge. Сам банк
  создаёт omp при первой сессии.

## Первый деплой

Порядок важен. **DNS должен появиться раньше первого выпуска сертификата.**
lego проверяет HTTP-01 по публичному имени. Без записи будет ошибка и повтор
через 20 минут, а LE разрешает только 5 неудачных проверок в час на имя.

1. **Infra.** Storage бэкапа (terraform gcore), k3s с `nodeport-addresses`,
   DNS-записи `hindsight` и `hindsight-ui` на хост. Проверить через DoH:
   `curl -s 'https://dns.google/resolve?name=hindsight.gistrec.cloud&type=A'`.
2. **1Password.** `deploy/init-1password.sh --ui-user <user> --acme-email <email> --llm-key-ref op://…`,
   а после apply storage ещё `deploy/init-1password.sh --s3 <путь к infra>`.
3. **Образ.** Первую версию пакета `hindsight-api-onnx` опубликовал infra
   (до переноса сборки сюда). Поэтому пакет приватный и привязан к
   `gistrec-cloud/infra`, а в `api_image` сейчас закреплена именно та сборка
   (тот же Dockerfile).
   1. **До первой сборки из этого репо, один раз:**
      github.com/orgs/gistrec-cloud/packages → `hindsight-api-onnx` → Package
      settings.
      - Manage Actions access: добавить `gistrec-cloud/hindsight` с ролью
        Write, иначе `image.yml` не сможет публиковать.
      - Change visibility → Public, иначе k3s нужен imagePullSecret.
   2. После первой сборки здесь (merge в main запускает `image.yml`) взять
      digest из итога прогона и вписать в `api_image` отдельным PR.
4. **Диск.** Свободного места на хосте должно быть заведомо больше 15% (порог
   выселения образов kubelet) плюс ~5 ГБ.
5. **Деплой.** На новом хосте сначала `acme_staging: true` (в `config.yaml`
   или `deploy/local.yaml`): неудачные проверки HTTP-01 не тратят лимиты LE.
   1. Запустить `deploy/deploy.sh`.
   2. Скрипт ждёт применения манифестов и rollout. Первый старт с пуллом
      образов и всеми миграциями занимает до 15 минут.
   3. Edge готов сразу, сертификаты lego выпускает в фоне:
      `ssh germany-02 sudo k3s kubectl -n hindsight logs deploy/hindsight-edge -c lego --tail=30`.
6. **Переход со staging на боевые сертификаты.**
   1. Дождаться, когда `echo | openssl s_client -connect hindsight.gistrec.cloud:443 -servername hindsight.gistrec.cloud 2>/dev/null | openssl x509 -noout -issuer`
      покажет `(STAGING)`; то же для имени UI.
   2. Вернуть `acme_staging: false`.
   3. Снова запустить `deploy.sh`. Edge пересоздастся, lego выпустит боевые
      сертификаты в свой каталог на томе.
7. **Мониторинг** включается в infra: пробы, prometheus-джоба `hindsight`,
   `ops/netdata/health.d` этого репо на паренте.

Проверка:

```bash
curl -s -o /dev/null -w '%{http_code}\n' https://hindsight.gistrec.cloud/health   # 401: токена нет
printf 'header = "Authorization: Bearer %s"\n' "$(op read 'op://Gistrec Cloud/hindsight-admin/curl')" |
  curl -s -o /dev/null -w '%{http_code}\n' --config - https://hindsight.gistrec.cloud/health   # 200 (503: Postgres недоступен)
curl -s -o /dev/null -w '%{http_code}\n' https://hindsight.gistrec.cloud/metrics  # 404
curl -s -o /dev/null -w '%{http_code}\n' https://hindsight-ui.gistrec.cloud/      # 401: basic-auth
curl -s -o /dev/null -w '%{http_code}\n' http://hindsight.gistrec.cloud/health    # 301 на https
ssh germany-02 sudo systemctl start hindsight-backup.service && ssh germany-02 sudo ls -l /var/backups/hindsight
```

## Деплой

```bash
deploy/deploy.sh                 # секреты из 1Password, деплой на host из config.yaml
deploy/deploy.sh --dry-run       # то же, но только рендер в out/ (там будут секреты; каталог 0700)
deploy/deploy.sh --dry-run --secrets-file deploy/fixtures/secrets.json --local deploy/fixtures/local.yaml
```

Что делает скрипт:

1. Находит адрес edge: A-запись `edge_dns_name` через DoH. Проверяет, что
   этот адрес есть на хосте, и берёт адрес меша с `mesh_interface`.
2. Рендерит манифесты и файлы бэкапа (`render.py`) и проверяет их (`check.py`).
3. Пишет на хост только изменившиеся файлы.
4. Ждёт неймспейс, затем суммы секретов, затем rollout.
5. Ставит `age` и `rclone`, если их нет, кладёт скрипт, env и юниты бэкапа и
   включает таймер.

Повторный запуск без изменений ничего не перезаписывает. Адреса можно задать
явно: `--edge-ip`, `--mesh-ip`.

## Обновление версии

Релизы Hindsight частые, а отката схемы нет: миграции идут при старте API.

1. Прочитать release notes между версиями: миграции, смена переменных.
2. Обновить образ API (PR):
   1. В `docker/hindsight-api/Dockerfile` поставить новый digest slim-образа
      (`ghcr.io/vectorize-io/hindsight-api:<ver>-slim`).
   2. Поправить `HINDSIGHT_VERSION` в `image.yml`.
   3. В `constraints.txt` перенести версии из `uv.lock` нового тега.
   4. CI собирает образ и прогоняет smoke, после merge digest появится в итоге
      прогона.
3. Взять digest CP (`ghcr.io/vectorize-io/hindsight-control-plane:<ver>`) и
   записать в `cp_image`.
4. **Дамп перед апгрейдом:**
   1. `ssh germany-02 sudo systemctl start hindsight-backup.service`.
   2. Убедиться, что свежий файл есть и офсайт ушёл.
   3. Записать имя файла.
5. Новые `api_image` / `cp_image` в `deploy/config.yaml` (PR), затем
   `deploy/deploy.sh`. Поды пересоздаются (Recreate), идут миграции и rollout.
6. Проверить:
   - `/health` и UI;
   - `recall` из omp;
   - алерты netdata чистые.

Postgres:

- minor pgvector/PG: новый digest того же мажора, порядок как выше;
- мажор PG (17 → 18): только через dump/restore в новый том.

## Откат

Downgrade схемы не документирован, поэтому откат — это старый образ плюс дамп,
снятый до апгрейда:

1. `ssh germany-02 sudo k3s kubectl -n hindsight scale deploy/hindsight-api deploy/hindsight-cp --replicas=0`.
   Edge остаётся, клиенты получают 502 вместо таймаутов.
2. Восстановить дамп из шага 4 обновления (раздел «Восстановление»).
3. Вернуть старые `api_image` и `cp_image`, затем `deploy/deploy.sh` (он вернёт и `replicas: 1`).

Всё, что записано между апгрейдом и откатом, теряется.

## Ротация ключей

Каждая строка заканчивается запуском `deploy/deploy.sh`.

| Что | Шаги | Что перезапускается |
|---|---|---|
| Токен клиента (или отзыв) | поле в `hindsight-clients` или `hindsight-admin` (отзыв: убрать поле, строку из `secrets.tpl.json` и из `client_acl`), новый токен клиенту | только edge (секунды) |
| `tenant_api_key` | новое значение в 1P | API, CP и edge, клиенты не меняются |
| `cp_access_key` | новое значение в 1P | CP, сессии UI сбрасываются |
| `ui_htpasswd` | `htpasswd -nB <user>`, строку в 1P | только edge |
| `llm_api_key` | новое значение в 1P | API |
| `db_password` | см. ниже | API |
| `pg_superuser_password` | так же, `\password postgres` | ничего |
| Ключ S3 бэкапа | новый ключ storage в infra, затем в 1P | ничего |

Пароли Postgres меняются сначала в базе:

```bash
ssh -t germany-02 sudo k3s kubectl -n hindsight exec -it hindsight-postgres-0 -- psql -U postgres -c '\password hindsight'
```

Ввод интерактивный, в аргументы пароль не попадает. Тот же пароль затем
записать в 1P.

## Бэкап и восстановление

Каждую ночь в 02:40, вне окна перезагрузки хоста в 04:15:

1. `pg_dump -Fc` в поде Postgres;
2. проверка полным чтением `pg_restore -f /dev/null` (падает на обрезанном
   файле; `pg_restore -l` читает только оглавление и обрезанный дамп
   пропускает);
3. запись в `/var/backups/hindsight/hindsight-<ts>.dump`;
4. шифрование age;
5. выгрузка в `hindsight-backup/<host>/`.

Локально дампы хранятся 7 дней, офсайт по lifecycle бакета. Маркер
`.last-success` ставится только при чистом прогоне, его свежесть проверяет
netdata (filecheck в infra).

Лог: `ssh germany-02 sudo journalctl -u hindsight-backup.service -n 50`.
Прогон ограничен `TimeoutStartSec=30min`: зависший юнит иначе остался бы в
`activating`, и таймер не запускал бы новые прогоны до перезагрузки хоста.

### Восстановление

```bash
# 1. Дамп: локальный с хоста или офсайт
ssh germany-02 'sudo bash -c "set -a; . /etc/hindsight-backup.env; rclone --s3-no-check-bucket lsf offsite:\$S3_BUCKET/germany-02/"'
ssh germany-02 'sudo bash -c "set -a; . /etc/hindsight-backup.env; rclone --s3-no-check-bucket copyto offsite:\$S3_BUCKET/germany-02/<файл>.age /root/restore.age"'
# 2. Расшифровать (identity хранится только в 1P; на хосте её не держать)
op document get "hindsight-backup age identity" --vault "Gistrec Cloud" --out-file /tmp/hs.key
ssh germany-02 sudo cat /root/restore.age > restore.age && age -d -i /tmp/hs.key -o restore.dump restore.age && rm /tmp/hs.key
scp restore.dump germany-02:/tmp/restore.dump
# 3. Остановить приложение и восстановить
ssh germany-02 sudo k3s kubectl -n hindsight scale deploy/hindsight-api deploy/hindsight-cp --replicas=0
ssh germany-02 'sudo k3s kubectl -n hindsight exec -i hindsight-postgres-0 -c postgres -- \
  sh -c "PGPASSWORD=\"\$POSTGRES_PASSWORD\" pg_restore -h 127.0.0.1 -U postgres -d hindsight --clean --if-exists" < /tmp/restore.dump'
# 4. Вернуть поды (или deploy.sh: он выставит replicas: 1)
ssh germany-02 sudo k3s kubectl -n hindsight scale deploy/hindsight-api deploy/hindsight-cp --replicas=1
ssh germany-02 sudo rm -f /tmp/restore.dump /root/restore.age
rm -f restore.age restore.dump
```

`scale` держится до ближайшего применения манифеста. Перезагрузка хоста в 04:15
сама вернёт `replicas: 1`, поэтому восстановление в это окно не начинать.

### Restore-drill (раз в квартал и после каждого апгрейда)

Цель — доказать, что офсайт-копия расшифровывается и разворачивается, а не
только что файл существует. Запускает пользователь (identity age читается из
1P, нужен Touch ID):

```bash
deploy/restore-drill.sh                 # последний объект в бакете
deploy/restore-drill.sh --object <имя>  # конкретный
```

Скрипт:

1. находит последний `*.age` в `hindsight-backup/<host>/` (rclone на хосте с
   конфигом из `/etc/hindsight-backup.env`, как у юнита бэкапа);
2. берёт identity из Document `hindsight-backup age identity` во временный
   файл 0600 на Mac; на хост она не попадает;
3. `rclone cat | age -d | pg_restore` в новую базу `hindsight_drill` того же пода:
   расшифрованный дамп не пишется на диск ни на Mac, ни на хосте;
4. сравнивает число строк в `banks`, `documents`, `chunks`, `memory_units`,
   `memory_links`, `entities`, `unit_entities`, `mental_models` живой базы и drill;
5. удаляет `hindsight_drill` (и при сбое тоже).

Расхождение в числах — норма в обе стороны: после дампа строки и
добавляются, и удаляются (документы, банки, ментальные модели, консолидация
заменяет наблюдения). Инцидент, при котором скрипт выходит с ошибкой: упавший
`pg_restore`, таблицы нет в drill или в ней 0 строк там, где в живой базе они
есть.

## Smoke-тесты

`deploy/smoke.sh` запускается с Mac агентом или пользователем. Токен клиента
`agent` он читает через `agent-secret` из «Agent Access» и передаёт curl только
через конфиг во временном каталоге. Каждая проверка печатает
`PASS|FAIL|WARN <№> <описание> <факт>`, код выхода — число FAIL.

| № | Что проверяет |
|---|---|
| 1 | `--snapshot FILE` / `--compare FILE [--allow-restarts]`: UID и restartCount подов; повторный `deploy.sh` не пересоздаёт поды, после перезагрузки хоста UID те же |
| 2 | 401 без токена, с неверным токеном и на `/mcp/`; 200 на `GET /version` с токеном; ACL токена `agent` (`client_acl`): 403 на список банков, на чужой банк и на clone своего банка; 401 на UI без basic-auth |
| 3 | 404 на `/metrics`, `/docs`, `/openapi.json`, `/redoc` |
| 4 | на всех публичных адресах хоста закрыты 31888 и 5432 (FAIL), 6443 и 10250 — WARN (k3s, были до Hindsight) |
| 5 | банк `smoke-<время>`: async retain двух русских фактов, recall по-русски и по-английски находит факт в top-3; банк удаляется перед 9 (проверка 9.0), чтобы не попасть в бэкап, иначе в конце |
| 6 | reflect даёт непустой ответ, `llm-requests/stats` банка показывает рост запросов и входных токенов |
| 7 | MCP `tools/list` на `/mcp/<банк>/` непустой |
| 8 | POST 40 MB → 413; 250 параллельных запросов с токеном → есть 429; после паузы снова 200 |
| 9 | удаляет банк smoke (9.0), запускает `hindsight-backup.service`: свежий `.last-success`, свежий объект в Gcore с размером > 0. Банк не удалился — бэкап не запускается (FAIL 9.1), банк удаляет повторный DELETE на выходе (`--skip-backup` — пропустить бэкап) |
| 10 | сертификаты обоих имён: issuer (staging/prod), SAN, дней до конца, совпадение с режимом. TLS проверяется всегда: без флага — системное доверие, с `--staging` — только корни LE staging (скачиваются, sha256 закреплён). Без `--staging` сервер на staging даёт FAIL с ошибкой TLS в 2, 3, 5–8 и подсказку в 10; `--expect-prod` делает staging FAIL и несовместим с `--staging` |

429 появляется только с токеном: `return 401` в nginx срабатывает в фазе
rewrite, раньше `limit_req`, поэтому запросы без токена лимит не считает.

Идемпотентность деплоя и переживание перезагрузки:

```bash
deploy/smoke.sh --snapshot /tmp/pods.txt
deploy/deploy.sh                                   # повтор без изменений
deploy/smoke.sh --compare /tmp/pods.txt
# после ночной перезагрузки хоста (04:16):
deploy/smoke.sh --compare /tmp/pods.txt --allow-restarts
```

## Мониторинг

Алерты на метрики описаны здесь (`ops/netdata/health.d/hindsight_metrics.conf`),
пробы доступности и их алерт — в infra.

| Аларм | Что значит | Куда смотреть |
|---|---|---|
| `hindsight_health_down` (infra) | не отвечают ≥ 5 мин: API по мешу (вместе с Postgres), edge снаружи (ждём 401) или UI | `get pods`, `describe`, `logs`; если не отвечает только API по мешу, проверить линк меша; если только edge/UI, проверить DNS, сертификат и `logs deploy/hindsight-edge -c nginx` |
| `x509check_days_until_expiration` (infra) | сертификат edge не продлевается | `logs deploy/hindsight-edge -c lego`, `:80` снаружи, DNS |
| `hindsight_llm_errors` | вызовы LLM падают после ретраев | ключ, квота, статус провайдера |
| `hindsight_consolidation_fail_fast` | модель ломает схему consolidation | другая модель только для consolidation: `llm_ops.consolidation.model` |
| `hindsight_worker_failures` | фоновые операции падают | UI → Operations, логи API |
| `hindsight_llm_tokens_runaway` | расход токенов в разы выше обычного | петля ретейна клиента, refresh mental models |
| `backup_marker_stale` (infra) | ночной дамп не проходит | `journalctl -u hindsight-backup.service` |

Пока сертификаты staging, публичные пробы красные: go.d проверяет цепочку.
Расход токенов по дням: `GET /v1/default/banks/<bank>/llm-requests/stats` с
клиентским токеном.

## Снос

```bash
ssh germany-02 sudo rm /var/lib/rancher/k3s/server/manifests/hindsight{,-secrets,-base}.yaml
ssh germany-02 sudo k3s kubectl delete ns hindsight
ssh germany-02 sudo k3s kubectl delete priorityclass hindsight
ssh germany-02 sudo k3s kubectl delete storageclass hindsight-local-retain
ssh germany-02 sudo systemctl disable --now hindsight-backup.timer
```

Класс Retain: PV и каталоги `/var/lib/rancher/k3s/storage/pvc-*` остаются
вместе с данными, пока их не удалить вручную.

## Известные риски

- **Хост с чужим root.** Владелец VPS может прочитать базу памяти, ключ LLM и
  общий ключ API, шифрование на диске от этого не защищает. Поэтому:
  - секреты в память не класть;
  - ключ LLM держать с лимитом расходов у провайдера.
- **Ежедневная перезагрузка хоста** около 04:16 даёт 1–3 минуты простоя.
  Retain и consolidation, попавшие в окно, воркер перезапускает (стабильный
  `WORKER_ID`, grace 90 с), а omp досылает записи из outbox.
- **Диск.**
  - Меньше 15% свободного: kubelet удаляет образы.
  - Меньше 10%: kubelet выселяет поды.
  - Postgres на полном диске падает.
- **Один ключ на всё.** Любой клиент может удалить любой банк. Отозвать можно
  только токен клиента на edge, разграничения прав нет.
- **CPU.** Соседние нагрузки на хосте могут занять все ядра, тогда recall
  (реранкер) замедляется. Лимит API — 2 CPU.
- **TLS на чужом хосте.** Ключи сертификатов лежат на томе хоста, по одному на
  имя, не wildcard. При компрометации отзывать через
  `lego certificates revoke` из пода.
- **Шейпинг исходящего трафика из сетей РФ.** Retain из omp отправляет
  транскрипт сессии, это десятки и сотни КБ вверх. Прямой путь до хоста
  проверялся с одной домашней сети: 8 КБ–1 МБ вверх прошли целиком.
  - Признак проблемы: retain/recall зависают или падают по таймауту, а проба
    `hindsight_edge` у парента зелёная.
  - Что делать: увести имена `hindsight*.gistrec.cloud` в свой тоннель.
