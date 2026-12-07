#!/usr/bin/env bash
# Smoke-тесты развёрнутого Hindsight с Mac (агент или пользователь).
#
#   deploy/smoke.sh                      все проверки 2–10
#   deploy/smoke.sh --snapshot FILE      только 1: UID и restartCount подов в FILE
#   deploy/smoke.sh --compare FILE       только 1: сравнить поды с FILE (повторный
#                                        deploy.sh не должен пересоздать поды)
#   deploy/smoke.sh --compare FILE --allow-restarts
#                                        то же после перезагрузки хоста: UID те же,
#                                        restartCount может вырасти
#   deploy/smoke.sh --staging            сервер на сертификатах LE staging: доверять
#                                        только корням staging (закреплены sha256)
#   deploy/smoke.sh --expect-prod        staging-сертификат — FAIL (не с --staging)
#   deploy/smoke.sh --skip-backup        без проверки 9 (она запускает бэкап)
#
# Токен клиента `agent` читает agent-secret из «Agent Access» (read-only service
# account). Он не попадает ни в argv, ни в вывод: заголовок лежит в конфиге curl
# во временном каталоге 0700 и передаётся через --config. Значения не печатаются.
# Каждая проверка — строка «PASS|FAIL|WARN <№> <описание> <факт>»; код выхода —
# число FAIL. Хост, имена и namespace — из deploy/config.yaml. Порты снаружи
# проверяются по ssh с port_probe_host (оттуда же из config.yaml).
# Пустые массивы — через ${a[@]+"${a[@]}"}: macOS запускает этот скрипт
# системным bash 3.2, где "${a[@]}" от пустого массива при set -u — ошибка.
# TLS всегда проверяется: без --staging — системное доверие, с --staging —
# только корни LE staging (--cacert). Проверку не отключает ничто.
set -euo pipefail
# Сбой вне проверок (set -e) не должен выглядеть как тихий код 1.
trap 'echo "smoke: неожиданная ошибка в строке $LINENO" >&2' ERR

here="$(cd "$(dirname "$0")" && pwd)"
AGENT_SECRET="${AGENT_SECRET:-$HOME/Projects/agent-guard/agent-access/agent-secret}"
token_ref='op://Agent Access/hindsight-clients/agent'

usage() { sed -n '2,22p' "$0" | sed 's/^# \{0,1\}//'; }

snapshot="" compare="" allow_restarts=0 expect_prod=0 skip_backup=0 staging=0
while (($#)); do
  case "$1" in
    --snapshot) snapshot="${2:?--snapshot FILE}"; shift ;;
    --compare) compare="${2:?--compare FILE}"; shift ;;
    --allow-restarts) allow_restarts=1 ;;
    --expect-prod) expect_prod=1 ;;
    --staging) staging=1 ;;
    --skip-backup) skip_backup=1 ;;
    -h | --help) usage; exit 0 ;;
    *) echo "неизвестный аргумент: $1" >&2; usage >&2; exit 2 ;;
  esac
  shift
done
if ((staging && expect_prod)); then
  echo "--staging и --expect-prod исключают друг друга" >&2
  usage >&2
  exit 2
fi

conf() { python3 "$here/render.py" get "$1"; }
host="$(conf host)"
ns="$(conf namespace)"

fails=0
pass() { printf 'PASS %s %s %s\n' "$1" "$2" "$3"; }
fail() { printf 'FAIL %s %s %s\n' "$1" "$2" "$3"; fails=$((fails + 1)); }
warn() { printf 'WARN %s %s %s\n' "$1" "$2" "$3"; }
check() { # check №, описание, факт, условие (0 — PASS)
  if [[ "$4" == 0 ]]; then pass "$1" "$2" "$3"; else fail "$1" "$2" "$3"; fi
}
finish() { exit $((fails > 255 ? 255 : fails)); }

remote() { ssh -n -o BatchMode=yes "$host" "$@"; }

# ── 1. поды: UID и restartCount ──
pods_state() {
  remote "sudo -n k3s kubectl -n $ns get pods -o json" | python3 -c '
import json, sys
for p in sorted(json.load(sys.stdin)["items"], key=lambda p: p["metadata"]["name"]):
    restarts = sum(c.get("restartCount", 0) for c in p["status"].get("containerStatuses", []))
    print(p["metadata"]["name"], p["metadata"]["uid"], restarts, p["status"].get("phase", "?"))
'
}
if [[ -n "$snapshot" ]]; then
  state="$(pods_state)"
  printf '%s\n' "$state" | tee "$snapshot" >/dev/null
  check 1 "снимок подов" "$(wc -l <<<"$state" | tr -d ' ') подов → $snapshot" "$([[ -n "$state" ]] && echo 0 || echo 1)"
  finish
fi
if [[ -n "$compare" ]]; then
  [[ -f "$compare" ]] || { fail 1 "сравнение подов" "нет файла $compare"; finish; }
  now="$(pods_state)"
  verdict="$(python3 -c '
import sys
def load(lines):
    return {l.split()[0]: l.split()[1:] for l in lines if l.strip()}
before, after = load(open(sys.argv[1])), load(sys.argv[3].splitlines())
allow = sys.argv[2] == "1"
problems = []
for name in sorted(set(before) | set(after)):
    if name not in after: problems.append(f"{name} исчез"); continue
    if name not in before: problems.append(f"{name} новый"); continue
    (uid0, r0, _), (uid1, r1, ph) = before[name], after[name]
    if uid0 != uid1: problems.append(f"{name} пересоздан")
    elif int(r1) != int(r0) and not (allow and int(r1) > int(r0)): problems.append(f"{name} restarts {r0}→{r1}")
    elif ph != "Running": problems.append(f"{name} {ph}")
print("; ".join(problems) or f"{len(after)} подов без изменений")
sys.exit(1 if problems else 0)
' "$compare" "$allow_restarts" "$now")" && rc=0 || rc=1
  check 1 "поды не пересозданы" "$verdict" "$rc"
  finish
fi

# ── общая подготовка ──
api_host="$(conf api_hostname)"
ui_host="$(conf ui_hostname)"
API="https://$api_host"
umask 077
work="$(mktemp -d)"
bank=""
tls=()
# shellcheck disable=SC2329 # вызывается из trap
cleanup() {
  if [[ -n "$bank" ]]; then
    curl -sS -o /dev/null --max-time 30 ${tls[@]+"${tls[@]}"} --config "$work/auth" -X DELETE "$API/v1/default/banks/$bank" || true
  fi
  rm -rf -- "$work"
}
trap cleanup EXIT

# Токен — в конфиг curl (printf встроен в bash: отдельного процесса с токеном нет).
token="$("$AGENT_SECRET" "$token_ref")" || { echo "smoke: не прочитать $token_ref" >&2; exit 255; }
[[ -n "$token" ]] || { echo "smoke: пустой токен" >&2; exit 255; }
printf 'header = "Authorization: Bearer %s"\n' "$token" >"$work/auth"
unset token
printf 'header = "Authorization: Bearer %s"\n' "$(openssl rand -hex 32)" >"$work/badauth"

# Apple LibreSSL (curl, python на macOS) при неудачной проверке цепочки по
# --cacert откатывается на keychain (Trust Evaluation Agent) — тогда --cacert
# доверие не ограничивает. Переменная отключает откат; системное доверие без
# --cacert работает как прежде, на Linux она ни на что не влияет.
export OPENSSL_X509_TEA_DISABLE=1

if ((staging)); then
  # Корни LE staging (https://letsencrypt.org/docs/staging-environment/),
  # скачиваются проверенным curl и сверяются с закреплёнными sha256.
  base=https://letsencrypt.org/certs/staging
  for f in letsencrypt-stg-root-x1.pem:3a5e1171e5f5c2d41522d438f225602e4236a68fb29c32399a95921a4ae80e73 \
    letsencrypt-stg-root-x2.pem:497c36c1b50c0daff30870d5908c9b97af29223d5510c5e6c24957d0cc502fb8; do
    name="${f%%:*}" want="${f#*:}"
    curl -fsS --max-time 20 -o "$work/$name" "$base/$name" || { echo "smoke: не скачать $base/$name" >&2; exit 255; }
    [[ "$(shasum -a 256 "$work/$name" | cut -d' ' -f1)" == "$want" ]] ||
      { echo "smoke: sha256 $name не совпал с закреплённым" >&2; exit 255; }
    cat "$work/$name" >>"$work/staging-roots.pem"
  done
  # Боевой сертификат с корнями staging обязан не пройти, иначе --cacert не
  # ограничивает доверие (откат на системное хранилище) и проверка бессмысленна.
  if curl -sS -o /dev/null --max-time 20 --cacert "$work/staging-roots.pem" https://letsencrypt.org/ 2>/dev/null; then
    echo "smoke: curl принял боевой сертификат при корнях staging — --cacert не ограничивает доверие" >&2
    exit 255
  fi
  tls=(--cacert "$work/staging-roots.pem")
fi

# Только для отчёта в проверке 10: issuer, SAN, срок. На доверие не влияет —
# все запросы ниже проверяют цепочку сами. s_client выходит с 1, когда цепочка
# не проверилась (staging), но сертификат всё равно печатает.
cert_info() { # имя → issuer|days|SAN
  { openssl s_client -connect "$1:443" -servername "$1" </dev/null 2>/dev/null || true; } |
    openssl x509 -noout -issuer -enddate -text 2>/dev/null | python3 -c '
import sys, re, datetime, email.utils
t = sys.stdin.read()
issuer = re.search(r"^issuer=\s*(.*)$", t, re.M)
end = re.search(r"^notAfter=(.*)$", t, re.M)
san = sorted(set(re.findall(r"DNS:([^,\s]+)", t)))
days = ""
if end:
    d = datetime.datetime.strptime(end.group(1).replace("  ", " ").strip(), "%b %d %H:%M:%S %Y %Z")
    days = (d - datetime.datetime.utcnow()).days
print("|".join([issuer.group(1) if issuer else "", str(days), ",".join(san)]))
'
}
api_cert="$(cert_info "$api_host")"
ui_cert="$(cert_info "$ui_host")"

# call METHOD PATH [JSON]: тело ответа в $work/body, код в $code.
call() {
  local m="$1" p="$2" data="${3:-}"
  local args=(-sS --max-time 120 ${tls[@]+"${tls[@]}"} --config "$work/auth" -o "$work/body" -w '%{http_code}' -X "$m")
  [[ -n "$data" ]] && args+=(-H 'Content-Type: application/json' --data-binary @-)
  code="$(printf '%s' "$data" | curl "${args[@]}" "$API$p" || true)"
}
jq_body() { jq -r "$1" <"$work/body" 2>/dev/null || true; }
code_of() { curl -s -o /dev/null -w '%{http_code}' --max-time 20 ${tls[@]+"${tls[@]}"} "$@" || true; }

# ── 2. авторизация ──
c="$(code_of "$API/health")"; check 2.1 "без токена → 401" "$c" "$([[ $c == 401 ]] && echo 0 || echo 1)"
c="$(code_of --config "$work/badauth" "$API/health")"; check 2.2 "неверный токен → 401" "$c" "$([[ $c == 401 ]] && echo 0 || echo 1)"
c="$(code_of -X POST "$API/mcp/smoke/")"; check 2.3 "/mcp/ без токена → 401" "$c" "$([[ $c == 401 ]] && echo 0 || echo 1)"
# Токен agent ограничен своими банками (client_acl): список банков и чужой банк — 403.
call GET /version; check 2.4 "с токеном GET /version → 200" "$code" "$([[ $code == 200 ]] && echo 0 || echo 1)"
call GET /v1/default/banks; check 2.6 "ACL: список банков → 403" "$code" "$([[ $code == 403 ]] && echo 0 || echo 1)"
call GET "/v1/default/banks/acl-probe-$$/memories/list"
check 2.7 "ACL: чужой банк → 403" "$code" "$([[ $code == 403 ]] && echo 0 || echo 1)"
call POST "/v1/default/banks/smoke-acl-$$/clone" '{"target_bank_id": "acl-probe"}'
check 2.8 "ACL: clone своего банка → 403" "$code" "$([[ $code == 403 ]] && echo 0 || echo 1)"
c="$(code_of "https://$ui_host/")"; check 2.5 "UI без basic-auth → 401" "$c" "$([[ $c == 401 ]] && echo 0 || echo 1)"

# ── 3. закрытые пути ──
for p in metrics docs openapi.json redoc; do
  c="$(code_of --config "$work/auth" "$API/$p")"
  check 3 "/$p → 404" "$c" "$([[ $c == 404 ]] && echo 0 || echo 1)"
done

# ── 4. порты на всех публичных адресах хоста ──
# Снаружи — с другого хоста по ssh: с Mac за TUN-прокси connect проходит на
# любой порт. Наблюдению верим, только если ssh завершился с 0, на каждую пару
# адрес:порт ровно один ответ open/closed, порт 1 закрыт, а 443 на адресе edge
# открыт. Иначе — один FAIL «проба недостоверна» вместо ложных PASS.
probe="$(conf port_probe_host)"
edge_name="$(conf edge_dns_name)"
edge_ip=""
for doh in https://dns.google/resolve https://cloudflare-dns.com/dns-query; do
  edge_ip="$(curl -fsS --max-time 10 -H 'accept: application/dns-json' "$doh?name=$edge_name&type=A" |
    jq -r '[.Answer[]?|select(.type==1)|.data][0] // empty' 2>/dev/null || true)"
  [[ -z "$edge_ip" ]] || break
done
addrs="$( { echo "$edge_ip"; remote "ip -4 -o addr show scope global" | awk '{sub(/\/.*/, "", $4); print $4}'; } |
  python3 -c 'import ipaddress,sys; print("\n".join(sorted({a for a in sys.stdin.read().split() if ipaddress.ip_address(a).is_global})))')"
ports="1 443 31888 5432 6443 10250"
# Скрипт пробы уходит в stdin ssh строкой: heredoc внутри $(...) bash 3.2
# разбирает неверно (раскрывает переменные тела). Код 0 — соединение, 1 — отказ,
# 124 — таймаут (фильтр); прочее (нет timeout или bash) — ошибка, не «закрыт».
# shellcheck disable=SC2016 # переменные раскрывает удалённый bash
probe_script='ports="$1"
shift
for ip in "$@"; do
  for p in $ports; do
    timeout 3 bash -c "</dev/tcp/$ip/$p" 2>/dev/null
    case $? in 0) s=open ;; 1 | 124) s=closed ;; *) s=error ;; esac
    echo "$ip $p $s"
  done
done'
probe_rc=0
# shellcheck disable=SC2086 # адреса — отдельными аргументами
probe_out="$(printf '%s\n' "$probe_script" |
  ssh -o BatchMode=yes -o ConnectTimeout=15 "$probe" bash -s -- "'$ports'" $addrs)" || probe_rc=$?
why=()
((probe_rc == 0)) || why+=("ssh $probe: код $probe_rc")
[[ -n "$edge_ip" && $'\n'"$addrs"$'\n' == *$'\n'"$edge_ip"$'\n'* ]] || why+=("адрес edge «${edge_ip}» не среди адресов хоста")
for ip in $addrs; do
  for p in $ports; do
    n="$(awk -v i="$ip" -v p="$p" '$1 == i && $2 == p && ($3 == "open" || $3 == "closed")' <<<"$probe_out" | wc -l | tr -d ' ')"
    [[ "$n" == 1 ]] || why+=("$ip:$p ответов open/closed: $n")
  done
done
[[ "$(awk '$2 == 1 && $3 == "open"' <<<"$probe_out")" == "" ]] || why+=("контроль: порт 1 открыт")
[[ "$(awk -v i="$edge_ip" '$1 == i && $2 == 443 && $3 == "open"' <<<"$probe_out")" != "" ]] || why+=("контроль: $edge_ip:443 не открыт")
if ((${#why[@]})); then
  fail 4 "проба портов с $probe недостоверна" "$(printf '%s; ' "${why[@]}")"
else
  while read -r ip port state; do
    case "$port $state" in
      "1 "* | "443 "*) ;;
      "31888 open" | "5432 open") fail 4 "порт $port снаружи закрыт" "$ip:$port открыт (с $probe)" ;;
      *" open") warn 4 "порт $port (k3s, был до Hindsight)" "$ip:$port открыт (с $probe)" ;;
      *) pass 4 "порт $port снаружи закрыт" "$ip:$port (с $probe)" ;;
    esac
  done <<<"$probe_out"
fi

# ── 5–7, 8.1. банк smoke: retain, recall, reflect, stats, MCP ──
bank="smoke-$(date +%Y%m%d-%H%M%S)"
call PUT "/v1/default/banks/$bank" '{}'
check 5.0 "создать банк $bank" "$code" "$([[ $code == 200 || $code == 201 ]] && echo 0 || echo 1)"

stats_sum() { # total|input-токены по банку за сутки
  call GET "/v1/default/banks/$bank/llm-requests/stats?period=1d"
  jq_body '[([.buckets[].total]|add // 0), ([.buckets[].tokens.input]|add // 0)] | join("|")'
}
stats0="$(stats_sum)"

call POST "/v1/default/banks/$bank/memories" '{"async": true, "items": [
  {"content": "Кот смоук-теста по кличке Борис-4817 любит гречку с курицей и спит на сервере.", "document_id": "smoke-cat"},
  {"content": "Резервный сервер смоук-теста называется Ледокол-9203 и стоит в Хельсинки.", "document_id": "smoke-server"}]}'
op_id="$(jq_body '.operation_id // empty')"
check 5.1 "retain async принят" "$code op=${op_id:+есть}" "$([[ $code == 200 && -n $op_id ]] && echo 0 || echo 1)"
status="" start=$SECONDS
while [[ -n "$op_id" ]] && ((SECONDS - start < 600)); do
  call GET "/v1/default/banks/$bank/operations/$op_id"
  status="$(jq_body .status)"
  [[ "$status" == completed || "$status" == failed || "$status" == cancelled ]] && break
  sleep 5
done
check 5.2 "операция retain завершена" "${status:-нет} за $((SECONDS - start)) с" "$([[ $status == completed ]] && echo 0 || echo 1)"

recall_top3() { # запрос → совпал ли маркер 4817 в top-3
  call POST "/v1/default/banks/$bank/memories/recall" "$(jq -n --arg q "$1" '{query: $q, budget: "mid", max_tokens: 1024}')"
  jq_body '[.results[:3][].text] | map(test("4817")) | index(true) | if . == null then "нет" else "позиция \(. + 1)" end'
}
r="$(recall_top3 'Что любит есть кот Борис?')"
check 5.3 "recall RU → факт в top-3" "$r" "$([[ $r == позиция* ]] && echo 0 || echo 1)"
r="$(recall_top3 'What food does the cat Boris like?')"
check 5.4 "recall EN по русскому факту → top-3" "$r" "$([[ $r == позиция* ]] && echo 0 || echo 1)"

call POST "/v1/default/banks/$bank/reflect" '{"query": "Где стоит резервный сервер смоук-теста и как он называется?", "budget": "low"}'
len="$(jq_body '.text | length')"
check 6.1 "reflect → непустой ответ" "$code, ${len:-0} символов" "$([[ $code == 200 && ${len:-0} -gt 0 ]] && echo 0 || echo 1)"
stats1="$(stats_sum)"
check 6.2 "llm-requests/stats растёт" "запросы|входные токены ${stats0:-?} → ${stats1:-?}" \
  "$(python3 -c 'import sys; a,b=[list(map(int,x.split("|"))) if x else [0,0] for x in sys.argv[1:3]]; sys.exit(0 if b[0]>a[0] and b[1]>a[1] else 1)' "$stats0" "$stats1" && echo 0 || echo 1)"

# MCP Streamable HTTP: initialize → (сессия, если сервер её выдал) → tools/list.
mcp() { # JSON → тело (SSE или JSON) в $work/mcp, заголовки в $work/mcph
  local extra=()
  [[ -n "${mcp_sid:-}" ]] && extra=(-H "Mcp-Session-Id: $mcp_sid")
  printf '%s' "$1" | curl -sS --max-time 60 ${tls[@]+"${tls[@]}"} --config "$work/auth" ${extra[@]+"${extra[@]}"} \
    -H 'Content-Type: application/json' -H 'Accept: application/json, text/event-stream' \
    -D "$work/mcph" -o "$work/mcp" --data-binary @- "$API/mcp/$bank/" || true
}
mcp_sid=""
mcp '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"hindsight-smoke","version":"1"}}}'
mcp_sid="$(awk 'tolower($1)=="mcp-session-id:" {gsub("\r",""); print $2}' "$work/mcph" 2>/dev/null || true)"
mcp '{"jsonrpc":"2.0","method":"notifications/initialized"}'
mcp '{"jsonrpc":"2.0","id":2,"method":"tools/list"}'
# Сервер отдаёт только инструменты из mcp_enabled_tools (deploy/config.yaml).
tools="$(python3 -c '
import json, sys
raw = open(sys.argv[1]).read()
allowed = set(json.loads(sys.argv[2]))
msgs = [l[5:].strip() for l in raw.splitlines() if l.startswith("data:")] or [raw]
for m in msgs:
    try: d = json.loads(m)
    except ValueError: continue
    if d.get("id") == 2:
        names = {t["name"] for t in d.get("result", {}).get("tools", [])}
        print(len(names), " ".join(sorted(names - allowed)) or "-")
' "$work/mcp" "$(conf mcp_enabled_tools)" 2>/dev/null || true)"
tools="${tools:-0 ?}"
check 7 "MCP tools/list" "${tools%% *} tools, лишние: ${tools#* }" \
  "$([[ ${tools%% *} -gt 0 && ${tools#* } == - ]] && echo 0 || echo 1)"

# ── 8. лимиты edge ──
head -c $((40 * 1024 * 1024)) /dev/zero >"$work/big"
c="$(curl -s -o /dev/null -w '%{http_code}' --max-time 60 ${tls[@]+"${tls[@]}"} --config "$work/auth" \
  -H 'Content-Type: application/json' --data-binary @"$work/big" "$API/v1/default/banks/$bank/memories" || true)"
rm -f "$work/big"
check 8.1 "POST 40 MB → 413" "$c" "$([[ $c == 413 ]] && echo 0 || echo 1)"

# limit_req 20r/s, burst 100 (deploy/config.yaml): 250 параллельных запросов с
# токеном. Без токена 429 не будет: `return 401` в nginx срабатывает в фазе
# rewrite, раньше limit_req.
for _ in $(seq 250); do printf 'url = "%s/health"\noutput = "/dev/null"\n' "$API"; done >"$work/burst"
codes="$(curl -s -Z --parallel-max 60 ${tls[@]+"${tls[@]}"} --config "$work/auth" --config "$work/burst" -w '%{http_code}\n' || true)"
n429="$(grep -c '^429$' <<<"$codes" || true)"
check 8.2 "серия запросов → 429" "$n429 из 250" "$([[ $n429 -gt 0 ]] && echo 0 || echo 1)"
sleep 10
c="$(code_of --config "$work/auth" "$API/health")"
check 8.3 "после паузы снова 200" "$c" "$([[ $c == 200 ]] && echo 0 || echo 1)"

# Банк smoke удаляется до бэкапа (9): иначе его строки попадают в копию, и
# restore-drill по ней видит лишний банк. Не удалился — бэкап не запускается,
# а $bank остаётся для повторного DELETE в cleanup.
call DELETE "/v1/default/banks/$bank"
check 9.0 "банк $bank удалён до бэкапа" "$code" "$([[ $code == 2?? ]] && echo 0 || echo 1)"
[[ $code == 2?? ]] && bank=""

# ── 9. бэкап ──
if ((skip_backup)); then
  warn 9 "бэкап" "пропущен (--skip-backup)"
elif [[ -n "$bank" ]]; then
  fail 9.1 "бэкап" "не запущен: банк $bank не удалён (9.0), копия попала бы с ним"
else
  bdir="$(conf backup_dir)"
  if remote "sudo -n systemctl start hindsight-backup.service"; then
    age_s="$(remote "echo \$(( \$(date +%s) - \$(sudo -n stat -c %Y '$bdir/.last-success') ))" || echo -1)"
    check 9.1 "маркер .last-success свежий" "${age_s} с назад" "$([[ $age_s -ge 0 && $age_s -lt 900 ]] && echo 0 || echo 1)"
    # rclone с inline-remote из /etc/hindsight-backup.env (как в юните); ключи не печатаются.
    obj="$(remote "sudo -n sh -c 'set -a; . /etc/hindsight-backup.env; rclone --s3-no-check-bucket lsjson offsite:\$S3_BUCKET/$host/'" |
      jq -r 'sort_by(.ModTime) | last | "\(.Name) \(.Size)"' 2>/dev/null || true)"
    size="${obj##* }"
    check 9.2 "свежий объект в Gcore, размер > 0" "${obj:-нет объектов}" "$([[ -n $obj && ${size:-0} -gt 0 ]] && echo 0 || echo 1)"
  else
    fail 9.1 "hindsight-backup.service" "запуск упал: journalctl -u hindsight-backup.service"
  fi
fi

# ── 10. сертификаты ──
for pair in "$api_host|$api_cert" "$ui_host|$ui_cert"; do
  name="${pair%%|*}" info="${pair#*|}"
  issuer="${info%%|*}" rest="${info#*|}"
  days="${rest%%|*}" san="${rest#*|}"
  kind=prod
  [[ "$issuer" == *STAGING* || "$issuer" == *Fake* ]] && kind=staging
  fact="$kind; SAN $san; осталось ${days:-?} дн.; issuer $issuer"
  if [[ -z "$issuer" ]]; then fail 10 "сертификат $name" "не получен"
  elif [[ ",$san," != *",$name,"* ]]; then fail 10 "сертификат $name" "$fact"
  elif [[ ${days:-0} -lt 7 ]]; then fail 10 "сертификат $name" "$fact"
  elif [[ $kind == staging ]] && ((expect_prod)); then fail 10 "сертификат $name (--expect-prod)" "$fact"
  elif [[ $kind == staging ]] && ((!staging)); then
    fail 10 "сертификат $name" "$fact; сертификат staging? запусти с --staging (проверки HTTPS выше падали на TLS)"
  elif [[ $kind == prod ]] && ((staging)); then
    fail 10 "сертификат $name (--staging)" "$fact; ожидался staging"
  else pass 10 "сертификат $name" "$fact"; fi
done

finish
