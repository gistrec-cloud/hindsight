# hindsight

Самостоятельно развёрнутый [Hindsight](https://github.com/hindsightai/hindsight):
долговременная память для агентов (omp, Claude Code) с API, MCP и UI.
Работает в одноузловом k3s: Postgres с pgvector, API со своими ONNX-моделями
эмбеддинга и реранкера, Control Plane (UI), edge на nginx с Let's Encrypt и
ночной бэкап. Клиенты ходят прямо на публичный адрес хоста по HTTPS, у каждого
свой токен.

Здесь всё уровня приложения: образ API, шаблоны манифестов, скрипт деплоя,
бэкап, алерты на метрики и документация. В репозитории `gistrec-cloud/infra`
остаются хост и платформа:
k3s, DNS, storage для бэкапа, пробы доступности и сбор метрик netdata.

## Архитектура

```
клиент ──HTTPS──► edge-адрес:443 ──► hindsight-edge ──► hindsight-api ──► hindsight-postgres
 Bearer <токен клиента>   nginx: токен → имя клиента,      │ эмбеддинг и реранк ONNX в процессе
                          Authorization := общий ключ      └──► LLM API (Anthropic)
браузер ──HTTPS──► edge-адрес:443 ──► edge (basic-auth) ──► hindsight-cp ──► hindsight-api
netdata ──меш──► адрес в меше:31888 (hostPort API: /health/ready, /metrics)
```

- Манифесты лежат в каталоге auto-deploy k3s (`/var/lib/rancher/k3s/server/manifests/`),
  kubeconfig не нужен. k3s применяет их сам при каждом изменении и на каждом старте.
- Порты публикуются через `hostPort` с `hostIP`: edge на `:80/:443` публичного адреса,
  API на `:31888` адреса в меше. NodePort не используется.
- Edge узнаёт клиента по его токену и передаёт в API общий tenant-ключ,
  который клиентам не выдаётся. Отзыв клиента перезапускает только edge.
- lego выпускает и продлевает сертификаты через HTTP-01. nginx читает их на
  каждом рукопожатии, поэтому reload не нужен.

Подробности: [docs/architecture.md](docs/architecture.md).

| Каталог | Что |
|---|---|
| `docker/hindsight-api/` | образ API: slim 1.3.1, ONNX Runtime, запечённые модели ([выбор моделей](docs/models.md)) |
| `k8s/` | шаблоны Jinja: Namespace, PriorityClass, StorageClass, Secret, Postgres, API, CP, edge, NetworkPolicy |
| `host/` | бэкап на хосте: скрипт, systemd service и timer, env |
| `deploy/` | `deploy.sh`, `render.py`, `check.py`, `config.yaml`, ссылки на секреты `secrets.tpl.json` |
| `ops/netdata/health.d/` | алерты на метрики API (подключаются из infra) |
| `docs/` | эксплуатация, клиенты, миграция из Cloud, модели, [A/B памяти omp](docs/memory-ab.md) |

## Быстрый старт

Нужны `ssh`-доступ к хосту с `sudo -n` (алиас `host` в `deploy/config.yaml`),
1Password CLI (`op`), `python3` с `jinja2` и `PyYAML`, `curl`.

```bash
# Проверить рендер без секретов и без хоста
deploy/deploy.sh --dry-run --secrets-file deploy/fixtures/secrets.json --local deploy/fixtures/local.yaml

# Деплой: секреты из 1Password, манифесты и таймер бэкапа на хост
deploy/deploy.sh
```

Образ API публикует `.github/workflows/image.yml` в
`ghcr.io/gistrec-cloud/hindsight-api-onnx`. Первую версию пакета опубликовал
infra, поэтому он приватный и привязан к `gistrec-cloud/infra`. До первой сборки
отсюда **один раз вручную** в Package settings: в Manage Actions access дать
`gistrec-cloud/hindsight` роль Write и переключить видимость в Public (иначе k3s
не скачает образ без imagePullSecret). После первой сборки здесь в `api_image`
вписывается новый digest.

Записи 1Password, которые читает деплой, заводит `deploy/init-1password.sh`.

Первый деплой (1Password, образ, DNS, staging-сертификаты) описан в
[docs/operations.md](docs/operations.md#первый-деплой). Подключение клиентов
описано в [docs/clients.md](docs/clients.md), перенос банка из Hindsight Cloud в
[docs/migration-from-cloud.md](docs/migration-from-cloud.md).

## Лицензия

MIT
