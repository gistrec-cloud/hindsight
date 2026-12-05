# Перенос банка из Hindsight Cloud

Банк переносится архивом: экспорт в Cloud, затем импорт в режиме `restore`.
LLM при импорте не вызывается.

Совместимость: архив несёт `manifest.json` с `schema_version`, а импорт требует
ровно `1`. В Hindsight 1.3.0 и 1.3.1 это `1`, поэтому архив Cloud 1.3.x
импортируется в 1.3.1.

Шаги 3–6 делает скрипт. Ключ Cloud он берёт из `~/.omp/agent/.env`, админский
токен сервера — через `op read` с Touch ID:

```bash
deploy/migrate-from-cloud.sh --from edalle --to gistrec
```

- Имя банка здесь может отличаться от имени в Cloud: `edalle` становится общим
  банком доверенной зоны `gistrec` ([clients.md](clients.md#omp)). В ручных
  командах ниже `<bank>` в шагах 3–4 — имя в Cloud, в шагах 5–6 — имя здесь.
- Архив, ответы Cloud и результаты сверки остаются в
  `~/hindsight-migration-<банк>-<время>/`.
- Ручные команды нужны, если скрипт остановился.

## 1. Подготовка

1. Сервер развёрнут ([operations.md](operations.md#первый-деплой)).
   Эмбеддинг выбирают до первой записи: смена потом требует
   `hindsight-admin reembed`.
2. `HINDSIGHT_API_ENABLE_DOCUMENT_IMPORT_API` оставить включённым (по умолчанию
   `true`).
3. **Банк на self-hosted не создавать.** Режим `restore` требует, чтобы
   целевого банка не было.
   - Любой запуск omp с новым `apiUrl` до импорта создаст пустой банк через
     `PUT /banks/<bank>`.
   - Если это случилось, удалить банк или импортировать в режиме `merge`.
4. Проверить доступ (функция `hs` из [clients.md](clients.md#curl)):

```bash
hs GET /v1/version            # document_import_api: true
hs GET /v1/default/banks      # пустой список
```

## 2. Заморозка записи в Cloud

1. Закрыть сессии omp, пишущие в банк.
2. В одной сессии выполнить `/memory enqueue`, чтобы outbox ушёл в Cloud.
   Ключ outbox включает URL, поэтому после смены URL старые записи сами не
   уйдут.
3. Дождаться пустой очереди Cloud: `operations?status=pending` и
   `status=processing` должны вернуть пустые списки.

## 3. Экспорт из Cloud

Используется та же функция `hs` с `HS=https://api.hindsight.ai` и ключом Cloud
в `HS_TOKEN`, только в этом шелле.

```bash
hs POST '/v1/default/banks/<bank>/transfer/export?include_data=true&include_bank_config=true&include_history=false'
hs GET /v1/default/banks/<bank>/operations/<operation_id>     # до completed; result_metadata.download_url
hs GET /v1/default/files/download/<key> -o <bank>-cloud-$(date +%F).zip
```

| Флаг | Что несёт |
|---|---|
| `include_data` | документы, факты, наблюдения и состояние консолидации, чанки, журнал операций |
| `include_bank_config` | конфиг банка (в т.ч. `retain_mission`), директивы, вебхуки, ментальные модели, страницы |
| `include_history` | `audit_log`, `llm_requests` (на Cloud они выключены) |

## 4. Проверка архива

```bash
unzip -p <bank>-cloud-*.zip manifest.json | jq '{schema_version, bank_id}'   # schema_version: 1
```

Рядом с архивом сохранить ответы Cloud `GET /v1/default/banks/<bank>/stats` и
`GET '/v1/default/banks/<bank>/mental-models?detail=metadata'`.

## 5. Импорт

Операция импорта записывается на банк из пути запроса, и он должен
существовать, иначе 404 `Bank '<bank>' not found`. Целевого банка ещё нет,
поэтому в путь ставится временный пустой банк, который после импорта удаляют.
`PUT` банка — create-or-update, поэтому имя уникальное:

```bash
tmp="migrate-$(uuidgen | tr '[:upper:]' '[:lower:]')"
hs PUT "/v1/default/banks/$tmp" --json '{}'
printf 'header = "Authorization: Bearer %s"\n' "$HS_TOKEN" |
  curl -sS --fail-with-body --config - -F "file=@<bank>-cloud-<date>.zip" \
    "$HS/v1/default/banks/$tmp/transfer/import?mode=restore&target_bank_id=<bank>"
hs GET "/v1/default/banks/$tmp/operations/<operation_id>"   # до completed
hs DELETE "/v1/default/banks/$tmp"
```

Что восстанавливается:

- факты (без LLM);
- наблюдения и состояние консолидации;
- конфиг банка;
- ментальные модели с содержимым и trigger.

Что пересчитывается:

- эмбеддинги, моделью этого сервера;
- сущности и связи.

Что не переносится:

- id в БД (новые UUID; `document_id` сохраняется);
- алиасы банка;
- ключи, организация и биллинг Cloud;
- незавершённые операции.

После импорта перевести ментальные модели на cron
([clients.md](clients.md#стоимость-retainmode-и-ментальные-модели)):

```bash
for id in $(hs GET '/v1/default/banks/<bank>/mental-models?detail=metadata' | jq -r '.items[].id'); do
  hs PATCH "/v1/default/banks/<bank>/mental-models/$id" \
    --json '{"trigger": {"mode": "delta", "refresh_after_consolidation": false, "refresh_cron": "0 4 * * *"}}'
done
```

## 6. Проверка

1. Операция импорта `completed`, `error_message` пуст.
2. `stats` совпадает с сохранённой статистикой Cloud по документам, фактам и
   наблюдениям. Сущности и связи могут отличаться, они пересчитаны.
3. Ментальные модели на месте: те же id, непустой `content`.
4. `GET /v1/default/banks/<bank>/config`: `retain_mission` совпадает с Cloud.
5. Несколько одинаковых запросов recall на оба сервера. Полного совпадения не
   будет (другие эмбеддер и реранкер), но ожидаемые заметки должны быть в топе.
6. `llm-requests/stats?period=1d`: после импорта LLM-вызовов нет.

## 7. Переключение клиентов

1. `~/.omp/agent/.env`: `HINDSIGHT_API_TOKEN` заменить на токен клиента
   `omp-mac`.
   - Переменная одна на все репозитории, поэтому все репо банка
     переключаются одним заходом.
2. Общие настройки omp лежат в `~/.omp/agent/config.yml`
   ([clients.md](clients.md#omp)). Из `<repo>/.omp/config.yml` нужно убрать
   `memory.backend` и блок `hindsight:` со старыми `apiUrl`, `bankId` и
   `scoping`: настройки репозитория перекрывают общие.
3. Первый запуск omp:
   - recall на первом ходе возвращает факты;
   - при `hindsight.debug: true` в логе нет `createMentalModel failed`;
   - `/memory enqueue` показывает пустой outbox.

Память недоступна от шага 2 до шага 7, это минуты. omp складывает записи в
outbox, потерь нет.

## 8. Откат на Cloud

Банк в Cloud не удалять минимум месяц.

1. Вернуть `apiUrl` и Cloud-токен.
2. Если на self-hosted появились новые факты:
   1. Экспорт отсюда с `include_bank_config=false`.
   2. Импорт в Cloud с `mode=merge&document_conflict=skip`.

   Cloud тарифицирует такой импорт как Import.

## Альтернатива: перезаливка исходных заметок

Если импорт не удался, можно создать банк заново и отправить исходные заметки
через retain. Факты будут извлечены моделью этого сервера, а наблюдения
построены заново. Всё, что Cloud накопил поверх заметок (наблюдения, история
моделей, факты из сессий), теряется.
