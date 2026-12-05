#!/usr/bin/env bash
# Перенос банка из Hindsight Cloud на этот сервер архивом, без вызовов LLM
# (docs/migration-from-cloud.md, шаги 3–6):
#
#   deploy/migrate-from-cloud.sh --from edalle --to gistrec
#
# 1. Проверки: на сервере включён импорт архивов и банка --to нет; в Cloud нет
#    незавершённых операций и консолидации.
# 2. Снимок Cloud (stats, config, ментальные модели) и экспорт архива в --out.
# 3. Импорт в режиме restore: банк --to создаётся из архива. Операция
#    записывается на банк из пути запроса, и он должен существовать, поэтому
#    импорт идёт через временный пустой банк migrate-…, который потом удаляется.
# 4. Ментальные модели переводятся на cron (--cron) без refresh после
#    консолидации, затем stats, retain_mission и модели сверяются с Cloud.
#
# Ключ Cloud — HINDSIGHT_API_TOKEN из --cloud-env (по умолчанию
# ~/.omp/agent/.env, куда его положил omp). Админский токен сервера — op read с
# Touch ID. Токены уходят в curl через stdin (--config -) и не попадают ни в
# аргументы, ни в вывод, ни в файлы. В Cloud скрипт только читает.
#
#   --out DIR      архив и ответы Cloud (по умолчанию ~/hindsight-migration-<from>-<время>)
#   --cron EXPR    расписание refresh ментальных моделей (по умолчанию "0 4 * * *")
#   --api URL      этот сервер (по умолчанию https://<api_hostname из config.yaml>)
#   --cloud-url URL                  (по умолчанию https://api.hindsight.ai)
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
ADMIN_REF="op://Gistrec Cloud/hindsight-admin/curl"

usage() { sed -n '2,/^set -euo/p' "$0" | sed '$d' | sed 's/^# \{0,1\}//'; }
die() { echo "migrate: $*" >&2; exit 1; }

from="" to="" out="" api="" cron="0 4 * * *"
cloud_url="https://api.hindsight.ai" cloud_env="$HOME/.omp/agent/.env"
while (($#)); do
  case "$1" in
    --from) from="${2:?--from BANK}"; shift ;;
    --to) to="${2:?--to BANK}"; shift ;;
    --out) out="${2:?--out DIR}"; shift ;;
    --cron) cron="${2:?--cron EXPR}"; shift ;;
    --api) api="${2:?--api URL}"; shift ;;
    --cloud-url) cloud_url="${2:?--cloud-url URL}"; shift ;;
    --cloud-env) cloud_env="${2:?--cloud-env FILE}"; shift ;;
    -h | --help) usage; exit 0 ;;
    *) echo "неизвестный аргумент: $1" >&2; usage >&2; exit 2 ;;
  esac
  shift
done
[[ $from =~ ^[A-Za-z0-9_-]+$ && $to =~ ^[A-Za-z0-9_-]+$ ]] || { usage >&2; exit 2; }
for c in curl jq op unzip uuidgen python3; do command -v "$c" >/dev/null || die "нет $c"; done
api="${api:-https://$(python3 "$here/render.py" get api_hostname)}"
max_body="$(python3 "$here/render.py" get edge_max_body)"
out="${out:-$HOME/hindsight-migration-$from-$(date +%Y%m%d-%H%M%S)}"
mkdir -p "$out" && chmod 700 "$out"

[[ -r $cloud_env ]] || die "нет $cloud_env"
cloud_token="$(sed -n 's/^\(export \)\{0,1\}HINDSIGHT_API_TOKEN=//p' "$cloud_env" | tail -n 1)"
cloud_token="${cloud_token#[\"\']}"
cloud_token="${cloud_token%[\"\']}"
[[ -n $cloud_token ]] || die "в $cloud_env нет HINDSIGHT_API_TOKEN"
echo "==> админский токен сервера из 1Password (Touch ID)"
admin_token="$(op read "$ADMIN_REF")"
[[ -n $admin_token ]] || die "пустой $ADMIN_REF"

# req ПЕРЕМЕННАЯ_ТОКЕНА МЕТОД URL [аргументы curl] — тело ответа в stdout.
# HTTP ≥ 400: тело ответа в stderr и выход.
req() {
  local tok=$1 m=$2 url=$3 body rc=0
  shift 3
  body="$(printf 'header = "Authorization: Bearer %s"\n' "${!tok}" |
    curl -sS --fail-with-body --max-time 120 -X "$m" --config - "$@" "$url")" || rc=$?
  if ((rc)); then
    printf '%s\n' "$body" | head -c 2000 >&2
    die "$m ${url%%\?*}: curl $rc"
  fi
  printf '%s\n' "$body"
}
cloud() { local m=$1 p=$2; shift 2; req cloud_token "$m" "$cloud_url$p" "$@"; }
srv() { local m=$1 p=$2; shift 2; req admin_token "$m" "$api$p" "$@"; }

# wait_op cloud|srv БАНК ID — JSON операции, когда она completed.
wait_op() {
  local fn=$1 bank=$2 id=$3 body status i
  [[ -n $id && $id != null ]] || die "API не вернул operation_id"
  for ((i = 0; i < 360; i++)); do
    body="$("$fn" GET "/v1/default/banks/$bank/operations/$id")"
    status="$(jq -r .status <<<"$body")"
    case "$status" in
      completed) printf '%s\n' "$body"; return ;;
      failed | cancelled) die "операция $id: $status: $(jq -r '.error_message // ""' <<<"$body")" ;;
    esac
    sleep 5
  done
  die "операция $id не завершилась за 30 минут"
}

# Наличие банка — только по списку: часть эндпоинтов банка создаёт его при обращении.
target_absent() {
  srv GET '/v1/default/banks?limit=1000' | jq -e --arg b "$to" 'all(.banks[]; .bank_id != $b)' >/dev/null
}

echo "==> проверки $api"
srv GET /version | jq -e '.features.document_import_api == true' >/dev/null ||
  die "на $api выключен импорт архивов (HINDSIGHT_API_ENABLE_DOCUMENT_IMPORT_API)"
target_absent || die "банк $to на $api уже есть, а restore пишет только в новый банк"

echo "==> снимок Cloud: банк $from → $out"
cloud GET "/v1/default/banks/$from/stats" >"$out/cloud-stats.json"
cloud GET "/v1/default/banks/$from/config" >"$out/cloud-config.json"
cloud GET "/v1/default/banks/$from/mental-models?detail=metadata&limit=1000" >"$out/cloud-mental-models.json"
jq -e '.pending_operations == 0 and .pending_consolidation == 0' "$out/cloud-stats.json" >/dev/null ||
  die "в Cloud не закончена обработка $(jq -c '{pending_operations, pending_consolidation}' "$out/cloud-stats.json"): дождаться и повторить"

echo "==> экспорт из Cloud"
op_id="$(cloud POST "/v1/default/banks/$from/transfer/export?include_data=true&include_bank_config=true&include_history=false" |
  jq -r .operation_id)"
op="$(wait_op cloud "$from" "$op_id")"
url="$(jq -r '.result_metadata.download_url // empty' <<<"$op")"
key="$(jq -r '.result_metadata.storage_key // empty' <<<"$op")"
zip="$out/$from-cloud.zip"
case "$url" in
  "$cloud_url"/*) cloud GET "${url#"$cloud_url"}" --max-time 900 -o "$zip" >/dev/null ;;
  # Presigned URL: свой Authorization сломал бы подпись.
  http*) curl -sS --fail --max-time 900 -o "$zip" "$url" ;;
  /*) cloud GET "$url" --max-time 900 -o "$zip" >/dev/null ;;
  *)
    [[ -n $key ]] || die "в операции экспорта нет ни download_url, ни storage_key"
    cloud GET "/v1/default/files/download/$key" --max-time 900 -o "$zip" >/dev/null
    ;;
esac
manifest="$(unzip -p "$zip" manifest.json)" || die "в $zip нет manifest.json"
jq -e '.schema_version == 1' <<<"$manifest" >/dev/null || die "manifest.json: schema_version не 1"
size="$(wc -c <"$zip" | tr -d ' ')"
limit="$(python3 -c 'import sys; v = sys.argv[1].lower(); print(int(v.rstrip("km")) * {"k": 1024, "m": 1048576}.get(v[-1], 1))' "$max_body")"
((size < limit)) || die "архив $size байт не пройдёт edge (edge_max_body $max_body)"
echo "    $zip: $size байт, банк в архиве $(jq -r .source_bank_id <<<"$manifest")"

echo "==> импорт в $to (restore)"
target_absent || die "банк $to появился, пока шёл экспорт"
# Операция импорта записывается на банк из пути, и он должен существовать, а
# банка $to ещё нет: путь — временный пустой банк. PUT — create-or-update,
# поэтому имя с UUID: параллельный прогон не возьмёт и не удалит тот же банк.
via="migrate-$to-$(uuidgen | tr '[:upper:]' '[:lower:]')"
srv PUT "/v1/default/banks/$via" -H 'Content-Type: application/json' --data-binary '{}' >/dev/null
trap 'echo "migrate: остался временный банк $via (DELETE /v1/default/banks/$via)" >&2' EXIT
echo "    операция записывается на временный банк $via"
op_id="$(srv POST "/v1/default/banks/$via/transfer/import?mode=restore&target_bank_id=$to" \
  --max-time 900 -F "file=@$zip" | jq -r .operation_id)"
wait_op srv "$via" "$op_id" | jq '.result_metadata' >"$out/import-result.json"
srv DELETE "/v1/default/banks/$via" >/dev/null
trap - EXIT

echo "==> ментальные модели на cron «${cron}»"
srv GET "/v1/default/banks/$to/mental-models?detail=full&limit=1000" >"$out/mental-models.json"
jq -c '.items[] | {id, trigger}' "$out/mental-models.json" | while read -r m; do
  id="$(jq -r .id <<<"$m")"
  body="$(jq -c --arg c "$cron" \
    '{trigger: ((.trigger // {mode: "delta"}) + {refresh_after_consolidation: false, refresh_cron: $c})}' <<<"$m")"
  srv PATCH "/v1/default/banks/$to/mental-models/$id" -H 'Content-Type: application/json' --data-binary "$body" >/dev/null
  echo "    $id"
done

echo "==> сверка с Cloud"
srv GET "/v1/default/banks/$to/stats" >"$out/stats.json"
srv GET "/v1/default/banks/$to/config" >"$out/config.json"
srv GET "/v1/default/banks/$to/mental-models?detail=full&limit=1000" >"$out/mental-models.json"
srv GET "/v1/default/banks/$to/llm-requests/stats?period=1d" >"$out/llm-stats.json"
python3 - "$out" <<'EOF'
import json, sys
from pathlib import Path

d = Path(sys.argv[1])
load = lambda name: json.loads((d / name).read_text())
cs, s = load("cloud-stats.json"), load("stats.json")
rows = [("документы", cs["total_documents"], s["total_documents"]),
        ("наблюдения", cs["total_observations"], s["total_observations"])]
rows += [(f"факты {k}", v, s["nodes_by_fact_type"].get(k, 0)) for k, v in sorted(cs["nodes_by_fact_type"].items())]
mission = lambda c: (c.get("config") or {}).get("retain_mission") or ""
rows.append(("retain_mission", mission(load("cloud-config.json")), mission(load("config.json"))))
cloud_ids = {m["id"] for m in load("cloud-mental-models.json")["items"]}
models = load("mental-models.json")["items"]
rows.append(("ментальные модели", sorted(cloud_ids), sorted(m["id"] for m in models if m["id"] in cloud_ids)))
empty = sorted(m["id"] for m in models if not (m.get("content") or "").strip())
rows.append(("модели с пустым content", [], empty))
untriggered = sorted(m["id"] for m in models if (m.get("trigger") or {}).get("refresh_after_consolidation"))
rows.append(("модели с refresh после консолидации", [], untriggered))
llm = sum(b.get("total", 0) for b in load("llm-stats.json").get("buckets", []))
rows.append(("LLM-вызовы банка за сутки", 0, llm))
bad = 0
for name, want, got in rows:
    ok = want == got
    bad += not ok
    shown = got if ok else f"{got} (ожидалось {want})"
    print(f"    {'ok  ' if ok else 'FAIL'} {name}: {shown if not isinstance(shown, str) or len(shown) < 160 else shown[:160] + '…'}")
sys.exit(1 if bad else 0)
EOF
echo "==> готово: банк $to на $api, архив и снимки в $out"
