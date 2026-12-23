#!/usr/bin/env bash
# Edge в настоящих образах (docker), без кластера и без сети наружу. Рендер с
# фикстурами, затем:
#   nginx — `nginx -t` и запуск с конфигом и файлами секретов из манифестов,
#     самоподписанные сертификаты по путям lego: /healthz, ACME webroot, 401 без
#     токена и с чужим, 502 с токеном фикстур (апстрима нет, значит токен принят),
#     404 на закрытых путях, 413 на большом теле, обрыв на чужом SNI, basic-auth UI;
#   lego — lego.sh в образе lego доходит до запроса к ACME-серверу (бинарь и
#     флаги на месте).
# Нужны docker, curl, openssl и python3 с jinja2 и pyyaml. Запуск: deploy/edge-test.sh
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
fixtures="$here/fixtures"
conf() { python3 "$here/render.py" --local "$fixtures/local.yaml" get "$1"; }

work="$(mktemp -d)"
run="edge-test-$$"
trap 'docker rm -f "$run-nginx" "$run-lego" >/dev/null 2>&1 || true; rm -rf -- "$work"' EXIT

"$here/deploy.sh" --dry-run --out "$work/out" --secrets-file "$fixtures/secrets.json" \
  --local "$fixtures/local.yaml" >/dev/null 2>&1 || { echo "edge-test: рендер не прошёл" >&2; exit 1; }

# Файлы пода: ConfigMap → /etc/edge, Secret hindsight-edge → /etc/nginx/secret.
python3 - "$work/out/manifests" "$work/edge" <<'EOF'
import pathlib, sys, yaml
src, dst = map(pathlib.Path, sys.argv[1:])
def find(path, kind):
    return next(d for d in yaml.safe_load_all(open(src / path))
                if d and d["kind"] == kind and d["metadata"]["name"] == "hindsight-edge")
for sub, data in (("config", find("hindsight.yaml", "ConfigMap")["data"]),
                  ("secret", find("hindsight-secrets.yaml", "Secret")["stringData"])):
    (dst / sub).mkdir(parents=True)
    for name, text in data.items():
        (dst / sub / name).write_text(text)
EOF

api="$(conf api_hostname)"
ui="$(conf ui_hostname)"
env_dir=production
[[ "$(conf acme_staging)" == true ]] && env_dir=staging
certs="$work/edge/certs/$env_dir/certificates"
mkdir -p "$certs" "$work/edge/acme/.well-known/acme-challenge"
for h in "$api" "$ui"; do
  openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days 1 -subj "/CN=$h" \
    -addext "subjectAltName=DNS:$h" -keyout "$certs/$h.key" -out "$certs/$h.crt" 2>/dev/null
done
# В поде nginx и lego под одним uid; здесь владелец — пользователь раннера.
chmod -R a+rX "$work/edge"
echo challenge-ok >"$work/edge/acme/.well-known/acme-challenge/probe"
chmod a+r "$work/edge/acme/.well-known/acme-challenge/probe"

# Как в поде: uid 101, без capabilities и повышения привилегий, /tmp — отдельный том.
hardening=(--user 101:101 --tmpfs /tmp --cap-drop ALL --security-opt no-new-privileges)
edge_image="$(conf edge_image)"
lego_image="$(conf lego_image)"
mounts=(-v "$work/edge/config:/etc/edge:ro" -v "$work/edge/secret:/etc/nginx/secret:ro"
  -v "$work/edge/certs:/certs:ro" -v "$work/edge/acme:/acme:ro")
# Имена апстримов nginx разрешает при загрузке конфига.
hosts=(--add-host hindsight-api:127.0.0.1 --add-host hindsight-cp:127.0.0.1)

fails=0
check() { # описание ожидание факт
  if [[ "$3" == "$2" ]]; then
    printf 'ok    %s (%s)\n' "$1" "$3"
  else
    printf 'FAIL  %s: ждали %s, получили %s\n' "$1" "$2" "$3"
    fails=$((fails + 1))
  fi
}

# ── nginx ── `command:` пода заменяет entrypoint образа: docker-entrypoint.sh не запускается.
docker run --rm "${hardening[@]}" "${hosts[@]}" "${mounts[@]}" --entrypoint nginx "$edge_image" -t -c /etc/edge/nginx.conf
docker run -d --name "$run-nginx" "${hardening[@]}" "${hosts[@]}" "${mounts[@]}" -p 127.0.0.1::8080 -p 127.0.0.1::8443 \
  --entrypoint nginx "$edge_image" -c /etc/edge/nginx.conf -g 'daemon off;' >/dev/null
p80="$(docker port "$run-nginx" 8080/tcp | head -1)"
p443="$(docker port "$run-nginx" 8443/tcp | head -1)"
p80="${p80##*:}" p443="${p443##*:}"
for _ in $(seq 30); do
  curl -fsS -o /dev/null --max-time 2 "http://127.0.0.1:$p80/healthz" 2>/dev/null && break
  sleep 1
done

code() { curl -s -o /dev/null -w '%{http_code}' --max-time 20 "$@" || true; }
https() { # имя путь [curl-флаги...]
  local h="$1" p="$2"
  shift 2
  code --resolve "$h:$p443:127.0.0.1" --cacert "$certs/$h.crt" "$@" "https://$h:$p443$p"
}
# Токены фикстур (не секрет) по имени клиента; права — client_acl из config.yaml.
tok() { python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["client_tokens"][sys.argv[2]])' "$fixtures/secrets.json" "$1"; }
good=(-H "Authorization: Bearer $(tok agent)")
omp=(-H "Authorization: Bearer $(tok omp-mac)")
admin=(-H "Authorization: Bearer $(tok curl)")
bad=(-H "Authorization: Bearer $(printf '0%.0s' $(seq 64))")
bank="$(python3 "$here/render.py" --local "$fixtures/local.yaml" get client_acl | python3 -c 'import json,sys; print(json.load(sys.stdin)["agent"]["banks"][0])')"

check "/healthz" 200 "$(code "http://127.0.0.1:$p80/healthz")"
check "ACME webroot на :80" challenge-ok \
  "$(curl -s --max-time 10 -H "Host: $api" "http://127.0.0.1:$p80/.well-known/acme-challenge/probe" || true)"
check ":80 своё имя → https" 301 "$(code -H "Host: $api" "http://127.0.0.1:$p80/")"
check ":80 чужое имя → обрыв" 000 "$(code -H 'Host: other.example' "http://127.0.0.1:$p80/")"
check "API без токена" 401 "$(https "$api" /health)"
check "API с чужим токеном" 401 "$(https "$api" /health "${bad[@]}")"
check "MCP без токена" 401 "$(https "$api" /mcp/x/ -X POST)"
check "API с токеном → апстрим" 502 "$(https "$api" /health "${good[@]}")"
check "MCP своего банка → апстрим" 502 "$(https "$api" "/mcp/$bank/" -X POST "${good[@]}")"
for p in /metrics /docs /redoc /openapi.json; do
  check "$p закрыт" 404 "$(https "$api" "$p" "${good[@]}")"
done
check "тело 40 MB" 413 "$(head -c 41943040 /dev/zero | https "$api" "/v1/default/banks/$bank/memories" -X POST --data-binary @- "${good[@]}")"

# ── права клиентов: свой банк → апстрим (502), чужое → 403 ──
check "ACL: свой банк" 502 "$(https "$api" "/v1/default/banks/$bank/memories/list" "${good[@]}")"
check "ACL: свой банк PUT" 502 "$(https "$api" "/v1/default/banks/$bank" -X PUT "${good[@]}")"
check "ACL: удалить свой банк" 403 "$(https "$api" "/v1/default/banks/$bank" -X DELETE "${good[@]}")"
check "ACL: чужой банк" 403 "$(https "$api" /v1/default/banks/other/memories/list "${good[@]}")"
check "ACL: имя банка с префиксом своего" 403 "$(https "$api" "/v1/default/banks/${bank}x/memories/list" "${good[@]}")"
check "ACL: список банков" 403 "$(https "$api" /v1/default/banks "${good[@]}")"
check "ACL: chunks вне банка" 403 "$(https "$api" /v1/default/chunks/x "${good[@]}")"
check "ACL: MCP чужого банка" 403 "$(https "$api" /mcp/other/ -X POST "${good[@]}")"
check "ACL: MCP без банка" 403 "$(https "$api" /mcp/ -X POST "${good[@]}")"
check "ACL: .. в пути" 403 "$(https "$api" "/v1/default/banks/$bank/../other/memories" --path-as-is "${good[@]}")"
check "ACL: %2F в пути" 403 "$(https "$api" "/v1/default/banks/$bank%2F..%2Fother/memories" "${good[@]}")"
check "ACL: // в пути" 403 "$(https "$api" "//v1/default/banks/$bank/memories" --path-as-is "${good[@]}")"
check "ACL: /version" 502 "$(https "$api" /v1/version "${good[@]}")"
check "ACL: временный банк agent" 502 "$(https "$api" /v1/default/banks/bench-20261205-1 -X DELETE "${good[@]}")"
check "ACL: временный банк не для omp-mac" 403 "$(https "$api" /v1/default/banks/bench-20261205-1 -X DELETE "${omp[@]}")"
check "ACL: omp-mac в своём банке" 502 "$(https "$api" "/v1/default/banks/$bank/memories/recall" -X POST "${omp[@]}")"
# private_clients фикстур: private-a добавлен omp-mac, private-b — банк нового клиента laptop.
laptop=(-H "Authorization: Bearer $(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["private_clients"]["laptop"]["token"])' "$fixtures/secrets.json")")
check "ACL: omp-mac в приватном банке" 502 "$(https "$api" /v1/default/banks/private-a/memories/recall -X POST "${omp[@]}")"
check "ACL: omp-mac создаёт приватный банк" 502 "$(https "$api" /v1/default/banks/private-a -X PUT "${omp[@]}")"
check "ACL: omp-mac удаляет приватный банк" 403 "$(https "$api" /v1/default/banks/private-a -X DELETE "${omp[@]}")"
check "ACL: приватный банк не для agent" 403 "$(https "$api" /v1/default/banks/private-a/memories/list "${good[@]}")"
check "ACL: приватный клиент создаёт свой банк" 502 "$(https "$api" /v1/default/banks/private-b -X PUT "${laptop[@]}")"
check "ACL: приватный клиент не в общем банке" 403 "$(https "$api" "/v1/default/banks/$bank/memories/recall" -X POST "${laptop[@]}")"
check "ACL: приватный клиент не в банке omp-mac" 403 "$(https "$api" /v1/default/banks/private-a/memories/recall -X POST "${laptop[@]}")"
check "ACL: omp-mac не в банке приватного клиента" 403 "$(https "$api" /v1/default/banks/private-b/memories/recall -X POST "${omp[@]}")"
check "ACL: admin, список банков" 502 "$(https "$api" /v1/default/banks "${admin[@]}")"
# Операции своего банка, которые затрагивают другой банк или всё сразу, — только admin.
for op in "POST clone" "POST aliases" "GET aliases" "POST transfer/import" "POST transfer/export" \
  "POST document-transfer" "POST import" "POST webhooks" "PATCH config" "DELETE config" \
  "DELETE memories" "DELETE observations" "GET knowledge-base/tree" "POST pages" "POST background" \
  "GET audit-logs"; do
  check "ACL: ${op% *} /$bank/${op#* } только admin" 403 \
    "$(https "$api" "/v1/default/banks/$bank/${op#* }" -X "${op% *}" "${good[@]}")"
done
check "ACL: admin, clone" 502 "$(https "$api" "/v1/default/banks/$bank/clone" -X POST "${admin[@]}")"
check "ACL: MCP knowledge bank" 403 "$(https "$api" "/mcp/kb/$bank/" -X POST "${good[@]}")"
for op in "POST memories" "POST memories/recall" "POST reflect" "GET operations" "GET config" \
  "GET llm-requests/stats" "PATCH mental-models/m1" "POST mental-models/m1/refresh" "DELETE documents/d1"; do
  check "ACL: ${op% *} /$bank/${op#* }" 502 "$(https "$api" "/v1/default/banks/$bank/${op#* }" -X "${op% *}" "${good[@]}")"
done
check "UI без basic-auth" 401 "$(https "$ui" /)"
check "UI /api/health без пароля → апстрим" 502 "$(https "$ui" /api/health)"
check "чужой SNI → обрыв рукопожатия" 000 \
  "$(code --resolve "other.example:$p443:127.0.0.1" -k "https://other.example:$p443/")"
if [[ "$(docker inspect -f '{{.State.Running}}' "$run-nginx")" != true ]]; then
  docker logs "$run-nginx" 2>&1 | tail -20
  check "nginx работает" true false
fi

# ── lego: ACME-сервер — закрытый порт; lego.sh должен дойти до запроса к нему ──
acme=https://127.0.0.1:9/directory
docker run -d --name "$run-lego" "${hardening[@]}" -v "$work/edge/config:/etc/edge:ro" \
  -e ACME_EMAIL=ops@example.com -e ACME_SERVER="$acme" -e LEGO_PATH=/tmp/certs -e HOME=/tmp \
  --entrypoint /bin/sh "$lego_image" /etc/edge/lego.sh >/dev/null
lego_log=""
for _ in $(seq 60); do
  lego_log="$(docker logs "$run-lego" 2>&1 || true)"
  [[ "$lego_log" == *127.0.0.1:9* ]] && break
  sleep 1
done
reached=no
[[ "$lego_log" == *127.0.0.1:9* ]] && reached=yes
check "lego.sh дошёл до ACME-сервера" yes "$reached"
usage=no
grep -qiE 'not found|flag provided but not defined|incorrect usage|unknown flag' <<<"$lego_log" && usage=yes
check "lego: бинарь и флаги на месте" no "$usage"
[[ "$reached" == yes && "$usage" == no ]] || printf '%s\n' "$lego_log" | tail -20

exit "$fails"
