#!/usr/bin/env bash
# Claude Code → этот Hindsight: MCP-сервер hindsight-gistrec (банк gistrec) в
# local scope каждого доверенного репозитория (docs/clients.md#claude-code).
#
#   clients/claude-code.sh enable DIR…   подключить hindsight-gistrec в DIR
#                                        (claude mcp add-json --scope local);
#                                        запись с тем же именем, но другим
#                                        значением заменяется.
#   clients/claude-code.sh check [DIR…]  что лежит под hindsight-gistrec в DIR
#                                        (same, other, absent) и принято ли там
#                                        доверие к рабочей области.
#
# Local, а не user scope: user открыл бы банк во всех проектах, включая
# bug-hunt, где агенты читают чужой код. Каталоги внутри UNTRUSTED enable
# отвергает. Токен claude-code отдаёт headersHelper (HELPER) при каждом
# подключении; в ~/.claude.json лежит только путь к нему. Перед записью enable
# проверяет, что сервер принимает initialize с токеном из helper. Токен не
# печатается и не попадает в аргументы команд (printf — встроенная).
#
# headersHelper Claude Code запускает только в каталоге, где принят диалог
# доверия (projects[DIR].hasTrustDialogAccepted); без него MCP получает 401.
# Доверие ставит пользователь при первом интерактивном запуске claude в DIR,
# скрипт его не трогает и только сообщает.
set -euo pipefail

NAME=hindsight-gistrec
URL=https://hindsight.gistrec.cloud/mcp/gistrec/
HELPER="${HINDSIGHT_MCP_HEADERS:-$HOME/Projects/agent-guard/agent-access/hindsight-mcp-headers}"
CONFIG="${CLAUDE_CONFIG_DIR:-$HOME}/.claude.json"
UNTRUSTED=("$HOME/Projects/bug-hunt")
WANT="{\"type\":\"http\",\"url\":\"$URL\",\"headersHelper\":\"$HELPER\"}"

usage() { sed -n '2,/^set -euo/p' "$0" | sed '$d' | sed 's/^# \{0,1\}//'; }
die() { echo "claude-code.sh: $*" >&2; exit 1; }

# «STATE TRUST»: что лежит под NAME в local scope каталога $1 (absent, same,
# other) и принято ли там доверие (trusted, untrusted).
state() {
  python3 - "$CONFIG" "$1" "$NAME" "$WANT" <<'EOF'
import json, os, sys
path, d, name, want = sys.argv[1:]
proj = {}
if os.path.exists(path):
    with open(path) as f:
        proj = (json.load(f).get("projects") or {}).get(d) or {}
cur = (proj.get("mcpServers") or {}).get(name)
print("absent" if cur is None else "same" if cur == json.loads(want) else "other",
      "trusted" if proj.get("hasTrustDialogAccepted") else "untrusted")
EOF
}

# Helper отдаёт заголовок Authorization, и сервер пускает его в /mcp/gistrec/.
probe_server() {
  local h code
  [[ -x $HELPER ]] || die "нет исполняемого $HELPER"
  h="$("$HELPER")" || die "$HELPER завершился с ошибкой"
  code="$(printf '%s' "$h" | python3 -c '
import json, sys, urllib.error, urllib.request
try:
    h = json.load(sys.stdin)
except ValueError:
    sys.exit(print("helper вернул не JSON"))
if not str(h.get("Authorization", "")).startswith("Bearer ") or len(h["Authorization"]) <= 7:
    sys.exit(print("helper не вернул Authorization: Bearer"))
h.update({"Content-Type": "application/json", "Accept": "application/json, text/event-stream"})
body = json.dumps({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {
    "protocolVersion": "2025-03-26", "capabilities": {},
    "clientInfo": {"name": "claude-code.sh", "version": "1"}}}).encode()
try:
    with urllib.request.urlopen(urllib.request.Request(sys.argv[1], body, h), timeout=30) as r:
        print(r.status)
except urllib.error.HTTPError as e:
    print(e.code)
except OSError as e:
    print(type(e).__name__)
' "$URL")"
  [[ $code == 200 ]] || die "initialize в $URL с токеном из helper: $code"
}

# Абсолютный путь DIR, если в него можно подключить банк; иначе выход.
check_dir() {
  local dir u
  dir="$(cd "$1" 2>/dev/null && pwd -P)" || die "нет каталога $1"
  for u in "${UNTRUSTED[@]}"; do
    u="$(cd "$u" 2>/dev/null && pwd -P)" || continue
    [[ $dir == "$u" || $dir == "$u"/* ]] && die "$dir внутри недоверенной зоны $u"
  done
  printf '%s' "$dir"
}

cmd_enable() {
  local d s note dirs=()
  (($#)) || die "нужен хотя бы один каталог: clients/claude-code.sh enable DIR…"
  command -v claude >/dev/null || die "нет claude в PATH"
  # Сначала проверяются все каталоги и сервер: при отказе ничего не изменено.
  for d; do dirs+=("$(check_dir "$d")"); done
  probe_server
  echo "==> $NAME: $URL"
  for d in "${dirs[@]}"; do
    s="$(state "$d")"
    note=""
    [[ ${s#* } == trusted ]] || note=" (доверие не принято: helper заработает после диалога при первом запуске claude здесь)"
    case "${s% *}" in
      same) echo "    $d: уже$note"; continue ;;
      other) (cd "$d" && claude mcp remove --scope local "$NAME" >/dev/null) ;;
    esac
    (cd "$d" && claude mcp add-json --scope local "$NAME" "$WANT" >/dev/null)
    s="$(state "$d")"
    [[ ${s% *} == same ]] || die "$d: после claude mcp add-json запись не совпала с ожидаемой"
    echo "    $d$note"
  done
}

cmd_check() {
  local d s
  (($#)) || set -- .
  for d; do
    d="$(cd "$d" 2>/dev/null && pwd -P)" || die "нет каталога $d"
    s="$(state "$d")"
    printf '   %-7s %-10s %s\n' "${s% *}" "${s#* }" "$d"
  done
}

case "${1:-}" in
  enable) shift; cmd_enable "$@" ;;
  check) shift; cmd_check "$@" ;;
  -h | --help) usage ;;
  *) usage >&2; exit 2 ;;
esac
