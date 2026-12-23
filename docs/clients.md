# Клиенты: omp, Claude Code, curl

Как устроен доступ:

- API и MCP доступны по `https://hindsight.gistrec.cloud`. Авторизация на
  edge: строго `Authorization: Bearer <токен>`, с заглавной `B` и одним
  пробелом.
- У каждого клиента свой токен. Токены агентов лежат в записи `hindsight-clients`
  хранилища 1Password «Agent Access», админский `curl` — в `hindsight-admin`
  хранилища «Gistrec Cloud», поле = имя клиента
  ([operations.md](operations.md#секреты-1password)). Edge узнаёт клиента по
  токену и передаёт в API общий ключ.
- Неизвестный токен получает 401 без похода в API.
- Права задаёт `client_acl` в `deploy/config.yaml`, проверяет их edge: у
  API своих прав нет (`ApiKeyTenantExtension` даёт общему ключу всё).
  - Клиент без `admin` ходит только в свои банки и только в операции из
    закрытого списка `BANK_OPS` в `deploy/render.py`: retain, recall,
    reflect, ментальные модели, директивы, документы, операции, статистика,
    чтение config и profile. Плюс MCP `/mcp/<банк>/…`, `/health` и `/version`.
    Сам банк (путь без подпути) — только GET, PUT и PATCH; удалить целиком
    можно лишь банки с префиксом из `temp_prefixes` (у `agent` это `smoke-` и
    `bench-`).
  - Остальное — 403. Сюда входят:
    - операции, которые трогают другой банк или меняют, что стоит за именем
      банка: `clone`, `transfer`, `document-transfer`, `import`, `aliases`;
    - `webhooks`, правка и сброс `config` (в нём интервал refresh ментальных
      моделей и параллельность LLM), массовые `DELETE memories` и
      `DELETE observations`, knowledge-base, pages, audit-logs;
    - список банков, `/v1/default/chunks`, knowledge-banks, MCP без банка и
      `/mcp/kb/…`;
    - пути с %-кодами, `..`, `//` и `\`. Документ или модель с id, которому
      нужно %-кодирование, доступны только `admin` (у omp id вида
      `omp-retain-<hex>`).
  - Edge видит URL, но не вызов внутри MCP. Поэтому инструменты MCP режет
    сам сервер: `mcp_enabled_tools` в `deploy/config.yaml`
    (`HINDSIGHT_API_MCP_ENABLED_TOOLS`). Без `update_bank`, `delete_bank`,
    `clear_memories` и pages; smoke (пункт 7) проверяет, что лишних нет.
    Без списка API открывает все инструменты, поэтому рендер падает на пустом
    списке при клиентах без `admin` и на этой переменной или
    `HINDSIGHT_API_MCP_EXTENSION` в `api_extra_env`.
  - Алиас банка (`aliases`, только `admin`) с именем банка клиента или с его
    `temp_prefixes` отдаёт клиенту банк, на который указывает.
  - `admin` (`curl`) ходит везде. Поэтому его токен в «Gistrec Cloud» с Touch
    ID: токены одного хранилища видны всем, кто его читает, и токен админа в
    «Agent Access» обошёл бы права агентов.
  - Граница держится, пока у агента нет чужого токена. Агенты на одном
    пользователе macOS читают всё «Agent Access» (`agent-secret` принимает любую
    ссылку этого хранилища), поэтому разные зоны доверия разводятся по разным
    хранилищам и пользователям, а не только по токенам.
- Без токена закрыто всё, включая `/health` и `/v1/version` (401).
  `/metrics`, `/docs`, `/redoc` и `/openapi.json` снаружи отдают 404.
- UI (`https://hindsight-ui.gistrec.cloud`) защищён basic-auth и ключом CP,
  клиентские токены к нему не относятся.
- Отдельный банк нужен проекту, чьи факты не должны попадать в `gistrec`. Имён
  таких банков в этом публичном репозитории нет: права лежат в 1Password
  ([operations.md](operations.md#приватные-банки)). Банк задаёт
  `.omp/config.yml` проекта: `hindsight.bankId: <банк>`. `clients/omp.sh enable`
  подключает `gistrec`, поэтому такой каталог записывают в
  `~/.config/hindsight/untrusted`, и скрипты его отвергают. Если второй банк
  добавлен клиенту `omp-mac`, токен один на оба: это защита от смешивания
  знаний, а не от вредоносного кода на том же маке. На другой машине нужен
  отдельный клиент со своим токеном.
- Модель данных: один банк на зону доверия (`gistrec` — все доверенные проекты),
  тема проекта — дело recall, а не тегов каталога: инфру правят из разных
  репозиториев.

## Токены

Токены лежат в «Agent Access», откуда агенты читают их read-only service
account'ом без Touch ID. Это делают два скрипта пользователя (в
`~/Projects/agent-guard/agent-access/`, токен service account — в Keychain):

- `agent-secret 'op://Agent Access/hindsight-clients/<клиент>'` печатает один
  токен в stdout. Им пользуются `!`-значения конфигов omp и `headersHelper`
  Claude Code;
- `agent-op-run <команда> …` запускает MCP-сервер с `op://`-ссылками в
  окружении, раскрытыми из «Agent Access».

Токен нельзя передавать в аргументах команд: он виден в `ps`, в истории шелла
и в `claude mcp list`. Его нельзя класть в репозиторий и в общее окружение
шелла. omp читает `HINDSIGHT_API_TOKEN` из окружения, и токен другого клиента
под этим именем подменил бы токен omp.

| Клиент | Ссылка | Как клиент получает токен |
|---|---|---|
| `omp-mac` | `op://Agent Access/hindsight-clients/omp-mac` | `HINDSIGHT_API_TOKEN` в `~/.omp/agent/.env` (chmod 600); в MCP-конфиге omp — значение `!<…>/agent-secret '<ссылка>'` |
| `claude-code` | `op://Agent Access/hindsight-clients/claude-code` | MCP: `headersHelper` через `agent-secret`; плагин: `apiToken` в `~/.hindsight/coding-agent.json` (chmod 600) |
| `curl` | `op://Gistrec Cloud/hindsight-admin/curl` | админ, все банки: `op read` с Touch ID в текущий шелл, функция `hs` ниже |
| `agent` | `op://Agent Access/hindsight-clients/agent` | smoke-тесты и бенчмарки агентов: `agent-secret` или `agent-op-run` в момент запуска |

## omp

Что omp делает с сервером:

- На старте сессии (`memory.backend: hindsight`) отправляет
  `PUT /v1/default/banks/<bank>` с миссиями из настроек. Это create-or-update,
  то есть банк создаётся, если его нет.
  - Если задать `hindsight.retainMission`, omp будет перезаписывать
    `retain_mission` банка при каждом запуске. Миссию лучше задать на сервере
    один раз, а в omp не задавать.
- При `mentalModelAutoSeed` (по умолчанию включён) создаёт недостающие
  встроенные ментальные модели. В режиме `per-project-tagged` это
  `user-preferences` и по паре `project-conventions-<repo>` /
  `project-decisions-<repo>` на репозиторий. У них trigger
  `refresh_after_consolidation: true`, и это главный неочевидный источник
  расходов LLM.
- На первом ходе делает recall (на банке `gistrec` около 5,5 с), каждые
  `retainEveryNTurns` ходов — retain с `async: true`. Если сервер недоступен,
  записи ложатся в outbox `~/.omp/agent/hindsight-outbox/`, а `/memory enqueue`
  досылает их.
- На выходе из сессии делает retain оставшихся ходов, если есть хотя бы один
  ход, независимо от `retainEveryNTurns`. Так в банк попадают и разовые
  `omp -p`, и сессии, упавшие на ошибке модели. Subagent отдельно не
  сохраняются. Скриптовые и тестовые запуски в репозитории с памятью делают с
  `HINDSIGHT_AUTO_RETAIN=false` (это `hindsight.autoRetain`): recall
  остаётся, retain нет.

Настройку делает `clients/omp.sh`. Его запускает пользователь: агенту закрыты
`~/.omp/agent/.env` и каталоги `.omp/`.

```bash
clients/omp.sh token                       # токен omp-mac в ~/.omp/agent/.env
clients/omp.sh enable ~/Projects/infra …   # память в этих репозиториях → банк gistrec
clients/omp.sh check ~/Projects/infra      # что omp видит в каталоге
```

- **`token`** записывает в `~/.omp/agent/.env` (chmod 600)
  `HINDSIGHT_API_TOKEN` — токен клиента `omp-mac` из «Agent Access». Прежнее
  значение (ключ Cloud) остаётся как `HINDSIGHT_CLOUD_API_TOKEN`. Новый файл
  подменяет старый, только если проверки прошли. Повторный запуск ничего не
  меняет.
- **`enable DIR…`** сначала проверяет все каталоги и отказывает, ничего не
  меняя, если каталог лежит внутри недоверенной зоны (`UNTRUSTED` в скрипте и
  `~/.config/hindsight/untrusted`, по абсолютному пути на строку; без файла — отказ)
  или его `.omp/config.yml` нельзя безопасно поправить. Файл разбирается как
  YAML (PyYAML):
  - нет файла, пустой или только комментарии — блок дописывается;
  - уже включено (`memory.backend: hindsight` и тот же `retainContext`) —
    файл не трогается, повторный запуск ничего не меняет;
  - `memory.backend: hindsight` без `hindsight` (включено до
    `retainContext`) — дописывается блок `hindsight`, остальное сохраняется;
  - файл только из своих ключей (`memory.backend`, `hindsight.apiUrl`/
    `bankId`/`scoping`/`globalScope`/`retainContext`: старый блок Cloud или
    `retainContext` с другим именем) заменяется целиком, иначе его
    `hindsight.*` перекрыли бы общие;
  - словарь без `memory`/`hindsight` — блок дописывается к тексту, комментарии
    и формат сохраняются;
  - всё остальное — отказ: не YAML, несколько документов, не словарь,
    `memory`/`hindsight` вместе с другими ключами. Результат правки
    разбирается заново и сравнивается с ожидаемым, поэтому flow-стиль тоже
    даёт отказ, а не порчу файла.

  Потом пишет:
  - в общий `~/.omp/agent/config.yml` через `omp config set` настройки
    `hindsight.*` (банк `gistrec`, `scoping: global`, `mentalModelAutoSeed:
    false`, таймауты под реранкер на CPU; список — `SETTINGS` в скрипте);
  - в `DIR/.omp/config.yml` — `memory.backend: hindsight` и
    `hindsight.retainContext: "omp: <репозиторий>"`, а `.omp/` в
    `info/exclude` репозитория. Имя репозитория — путь основного checkout (у
    worktree — основного репозитория) относительно `~/Projects`, в нижнем
    регистре: `omp: edalle/backend`, `omp: infra`. Вне `~/Projects` — имя
    каталога. Корень меняет `HINDSIGHT_PROJECTS_DIR`. Одного имени каталога, как
    у omp в `per-project-tagged`, мало: `backend`, `front`, `imports` и
    `telegram` в `edalle` ничего не говорят о проекте. Если правило имени
    поменялось, повторный `enable` переписывает `retainContext`, когда в файле
    только свои ключи, и отказывает, когда рядом чужие.
- **`check [DIR…]`** печатает, что omp видит в каталоге: `memory.backend` и
  `hindsight.apiUrl`/`bankId`/`scoping`/`retainContext` через
  `omp config get`.

Почему по репозиториям, а не общим `memory.backend: hindsight` с исключением
для bug-hunt: omp читает проектный `.omp/config.yml` только из каталога запуска,
не поднимаясь к корню. Исключение в `bug-hunt/.omp/` не действует ни в его
подкаталогах, ни в склонированных туда чужих репозиториях, и сессия там писала
бы в доверенный банк. Включение по репозиториям ошибается в безопасную сторону:
каталог без своего `memory.backend` (подкаталог, worktree, незнакомый
репозиторий) остаётся на общем бэкенде (mnemopi). Токен доверенного банка в
`.env` от этого не изолирован (см. права в начале).

Зачем `retainContext`. В `global` omp сохраняет без тегов, в metadata документа
только `session_id`, поэтому без контекста не видно, из какого репозитория
факт. omp отправляет `retainContext` с каждым retain (автоматическим и из
инструментов `retain`/`learn`), значение из проектного `.omp/config.yml`
перекрывает общее `omp`. Сервер кладёт его строкой `Context:` в промпт
извлечения фактов и в колонку `context` документа (`retain_params`) и факта
(`memory_units`): по ней находится всё сохранённое из одного репозитория.
Recall выигрывает, только если модель впишет проект в текст факта: omp
показывает агенту текст, тип и дату без `context`, а консолидация context
исходных фактов не передаёт. Факты, сохранённые раньше, остаются с `omp`.

Если omp подключает Hindsight как MCP-сервер, токен не нужно хранить в файле:
значение заголовка задаётся командой
`"!/Users/<user>/Projects/agent-guard/agent-access/agent-secret 'op://Agent Access/hindsight-clients/omp-mac'"`,
и omp выполняет её при подключении.

В `.env` не должно быть `HINDSIGHT_API_URL`, `HINDSIGHT_BANK_ID` и
`HINDSIGHT_SCOPING`. Переменная окружения перекрывает `config.yml`, и все
репозитории разом уехали бы на один URL и банк.

Почему `global`, а не `per-project-tagged`:

- `per-project-tagged` ставит тег `project:` плюс имя каталога основного
  checkout, то есть по месту запуска сессии, а не по теме. Recall идёт с
  `tags_match: any`: свой репозиторий и нетегированное.
- Инфраструктуру правят из любых репозиториев. Факты такой сессии в
  `edalle-foodops` получили бы тег `project:edalle-foodops`, и из `infra` их не
  было бы видно.
- `global` пишет без тегов, recall ищет по всему банку, нужное отбирают
  эмбеддинги и реранкер по смыслу запроса.

### Стоимость: retainMode и ментальные модели

- **`full-session`** (по умолчанию):
  - один документ на сессию, `update_mode: replace`;
  - Hindsight извлекает факты только из новых и изменившихся чанков;
  - объём LLM-извлечения ≈ 1× от расшифровки.
- **`last-turn`** берёт окно в 5 ходов с перекрытием 2. Получается ≈ 1.7× от
  расшифровки плюс дубли, которые потом схлопывает консолидация.
- В транскрипт попадает только текст user и assistant, без вызовов
  инструментов и thinking. Главный рычаг экономии не режим, а `autoRetain`.
- **Ментальные модели.** Каждый refresh — это вызов уровня reflect. Сервер
  ограничивает refresh одним разом в 6 часов на модель
  (`HINDSIGHT_API_MENTAL_MODEL_MIN_REFRESH_INTERVAL_SECONDS=21600` в
  `deploy/config.yaml`). Ещё дешевле создать модели самим с cron-триггером:
  omp увидит их по `id` и не станет пересоздавать.
- **Какие модели видит omp.** При `scoping: global` omp создаёт только
  `user-preferences`, но в промпт каждой сессии кладёт все модели банка с
  содержимым: теги в этом режиме не фильтруются. Блок отсортирован по имени,
  у каждой модели заголовок — только её имя, а общий объём ограничен
  `hindsight.mentalModelMaxRenderChars` (16 000 символов), сверх него модели
  обрезаются. Поэтому в общем банке держат только модели, верные для всех
  репозиториев. Модели `project-conventions-<repo>` и
  `project-decisions-<repo>` уместны только при `per-project-tagged`. В
  `global` они попали бы в сессии чужих проектов под заголовком «Project
  Conventions» без имени проекта. Из `gistrec` их удалили 05.12, копия лежит
  в архиве миграции.

```bash
hs POST /v1/default/banks/gistrec/mental-models --json '{
  "id": "user-preferences",
  "name": "User Preferences",
  "source_query": "What does the user prefer in coding style, tooling, communication, and review? Capture only durable preferences expressed across sessions, not one-off requests.",
  "max_tokens": 4096,
  "trigger": {"mode": "delta", "refresh_after_consolidation": false, "refresh_cron": "0 4 * * *"}
}'
```

Существующую модель переводят на расписание через
`PATCH /v1/default/banks/<bank>/mental-models/<id>` с тем же `trigger`
(`deploy/migrate-from-cloud.sh` делает это для всех перенесённых моделей). Тик
cron без новых фактов сервер пропускает. Самый дешёвый вариант —
`mentalModelsEnabled: false`: recall при этом продолжает работать.

## Claude Code

### MCP

Hindsight отдаёт MCP по Streamable HTTP на `/mcp/<bank>/`, по одному банку на
подключение. Токен отдаёт `headersHelper`, поэтому он не лежит ни в одном
файле. Скрипт `hindsight-mcp-headers` лежит рядом с `agent-secret` в
`~/Projects/agent-guard/agent-access/`:

```sh
#!/bin/sh
set -eu
token=$("$(dirname "$0")/agent-secret" 'op://Agent Access/hindsight-clients/claude-code')
printf '{"Authorization":"Bearer %s"}\n' "$token"
```

Подключение — `--scope local` в каждом репозитории доверенной зоны.
`--scope user` открыл бы банк во всех проектах, включая bug-hunt, где агенты
читают чужой код. Это делает `clients/claude-code.sh`:

```bash
clients/claude-code.sh enable ~/Projects/infra ~/Projects/edalle/edalle-foodops
clients/claude-code.sh settings ~/Projects/askads   # только local settings, без токена
clients/claude-code.sh check ~/Projects/infra   # MCP, доверие, авто-память, хуки
```

`enable` сначала проверяет все каталоги (внутри `UNTRUSTED` — отказ) и что
сервер принимает `initialize` с токеном из helper, потом в каждом каталоге
делает `claude mcp add-json --scope local hindsight-gistrec` с
`{"type":"http","url":"https://hindsight.gistrec.cloud/mcp/gistrec/","headersHelper":"…/hindsight-mcp-headers"}`.
Совпадающая запись не трогается, запись с тем же именем и другим значением
заменяется. Путь к helper меняет `HINDSIGHT_MCP_HEADERS`.

Ещё `enable` пишет local settings: `.claude/settings.local.json` корня
репозитория (у worktree основного checkout, вне git самого каталога).
Claude Code читает этот файл при запуске из любого подкаталога репозитория,
но не из вложенного чужого репозитория. Туда идут
`"autoMemoryEnabled": false` (иначе Claude Code ведёт заметки в
`~/.claude/projects/<slug>/memory/` параллельно банку и сам грузит
`MEMORY.md`) и три хука плагина (ниже). Остальные ключи файла не меняются.
В каталогах, где MCP уже подключён, то же делает `settings`, без сервера и
токена.

`headersHelper` Claude Code запускает только в каталоге, где принят диалог
доверия к рабочей области (`projects[DIR].hasTrustDialogAccepted` в
`~/.claude.json`). Без него сервер в `claude mcp list` падает с 401 на
Dynamic Client Registration. Доверие принимают сами при первом интерактивном
запуске `claude` в каталоге; скрипт его не ставит и пишет, где оно не принято.

- Нельзя писать `--header "Authorization: Bearer $TOKEN"`: токен окажется в
  `ps`, в истории и открытым текстом в `~/.claude.json`.
- Теги не нужны. omp в `scoping: global` пишет без тегов, recall ищет по всему
  банку, и Claude Code делает так же.
- Набор инструментов задаёт сервер (`mcp_enabled_tools`): без `update_bank`,
  `delete_bank`, `clear_memories` и страниц.

### Плагин `@vectorize-io/hindsight-coding-agents`: recall и запись сессий

MCP сам ничего не пишет: за 37 сессий Claude Code в доверенных каталогах
(06.12–11.12) не было ни одного `retain`. Запись сессий и recall в начале
делают хуки плагина:

```bash
op read 'op://Agent Access/hindsight-clients/claude-code' | clients/claude-code.sh plugin
clients/claude-code.sh settings DIR…   # хуки и opt-in в каталогах, где MCP уже есть
```

`plugin` не запускает установщик пакета: тот вешает хуки на все проекты в
`~/.claude/settings.json`, регистрирует свой MCP в user scope и ставит скиллы.
Вместо этого `npm pack` нужной версии (`PLUGIN_VERSION`) распаковывается в
`~/.hindsight/coding-agents`, а хуки (`SessionStart`, `UserPromptSubmit`,
`Stop`) попадают только в local settings доверенных репозиториев. Плагин
сопоставляет `optInPaths` по префиксу, поэтому граница держится на local
settings: во вложенном чужом репозитории хуков нет.

Токен приходит одной строкой stdin, проверяется запросом к банку и только
потом пишется в `~/.hindsight/coding-agent.json` (chmod 600). Плагин не
умеет брать токен из helper, а имя `HINDSIGHT_API_TOKEN` занято omp. Конфиг:

- `apiUrl` явно: без него плагин шлёт токен в Hindsight Cloud;
- `bankId: gistrec`, `optInOnly`, `optInPaths` = корни каталогов с MCP
  `hindsight-gistrec` (`settings` дописывает новые);
- `autoInject: recall` (`budget: mid`, 1024 токена, как у omp), без LLM на
  первом промпте;
- `retainContext` начинается с `claude-code: {gitProject}` (имя корня
  репозитория), `retainMetadata` = `client`, `project`: так факты сессии
  привязаны к проекту, как `omp: <путь>` у omp;
- выключены `writeTools` (`hindsight_ingest_document` строит ID документа из
  заголовка, и одинаковые заголовки разных проектов затёрли бы друг друга),
  `autoSeed`, `gitIngest`, `codebaseSurvey`, страницы, `manageBankConfig`
  (hindsightai/hindsight#7020: меняет извлечение для всех клиентов банка) и
  `autoUpdate` (рантайм с токеном не обновляется из npm сам).

Особенности:

- Без `retainTags` и `recallTags` записи идут без тегов, как у omp в
  `scoping: global`.
- Каждый Stop пишет транскрипт сессии одним документом с заменой. Это тот же
  класс расходов, что `autoRetain` у omp.
- Worktree доверенного репозитория получает хуки и opt-in основного
  checkout, где бы он ни лежал.

### Файловая память

До банка Claude Code и omp вели заметки в `~/.claude/projects/<slug>/memory/`.
`clients/import-notes.py` переносит их в банк:

```bash
op read 'op://Agent Access/hindsight-clients/agent' | clients/import-notes.py            # отчёт, без записи
op read 'op://Agent Access/hindsight-clients/agent' | clients/import-notes.py --apply
```

Каждая заметка становится документом `claude-memory:<slug>:<файл>` с
`update_mode: replace`, временем файла и `metadata.sha256`, поэтому повторный
запуск пишет только изменившиеся заметки. Скрипт ничего не удаляет и не
трогает документы с другими ID. Заметку, чей текст уже лежит в банке под
другим ID (ранний импорт через omp `retain`), он пропускает, а похожие
документы перечисляет в отчёте для ручного разбора.

Обязательные правила (заметки `type: feedback` и `type: user`) остаются
файлами, и `MEMORY.md` индексирует только их: recall не гарантирует, что
правило попадёт в контекст, а индекс правил агент читает в начале каждой
сессии. Остальные заметки после импорта лежат в архиве
`memory.archived-<дата>/` рядом.

## curl

Токен передаётся через `--config` из stdin, поэтому не виден в `ps` и не
попадает в историю:

```bash
export HS=https://hindsight.gistrec.cloud
HS_TOKEN="$(op read 'op://Gistrec Cloud/hindsight-admin/curl')"   # Touch ID
hs() {
  local m=$1 p=$2; shift 2
  printf 'header = "Authorization: Bearer %s"\n' "$HS_TOKEN" |
    curl -sS --fail-with-body -X "$m" --config - "$HS$p" "$@"
}
```

```bash
hs GET /health; hs GET /v1/version
hs PUT /v1/default/banks/<bank> --json '{"retain_mission": "Факты о продукте: архитектура, решения, договорённости."}'
hs POST /v1/default/banks/<bank>/memories --json '{"items": [{"content": "...", "tags": ["project:<repo>"]}]}'
hs POST /v1/default/banks/<bank>/memories/recall --json '{"query": "...", "budget": "mid", "max_tokens": 1024, "tags": ["project:<repo>"], "tags_match": "any"}'
hs POST /v1/default/banks/<bank>/reflect --json '{"query": "...", "budget": "low", "tags": ["project:<repo>"], "tags_match": "any"}'
hs GET '/v1/default/banks/<bank>/operations?limit=20'
hs GET '/v1/default/banks/<bank>/llm-requests/stats?period=30d&split_by=operation'
hs GET /v1/default/banks/<bank>/stats
```

`tags_match: "any_strict"` даёт строгую изоляцию внутри банка: нетегированные
факты отбрасываются.
