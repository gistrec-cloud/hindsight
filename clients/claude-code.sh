#!/usr/bin/env bash
# Claude Code → этот Hindsight (банк gistrec) в каждом доверенном репозитории
# (docs/clients.md#claude-code).
#
#   clients/claude-code.sh enable DIR…    подключить MCP hindsight-gistrec в DIR
#                                         (claude mcp add-json --scope local) и
#                                         записать там local settings (ниже);
#                                         запись MCP с тем же именем, но другим
#                                         значением заменяется.
#   clients/claude-code.sh settings DIR…  только local settings, без MCP,
#                                         сервера и токена.
#   op read 'op://Agent Access/hindsight-clients/claude-code' |
#     clients/claude-code.sh plugin       поставить рантайм плагина
#                                         hindsight-coding-agents и его конфиг.
#   clients/claude-code.sh check [DIR…]   MCP (same, other, absent), доверие к
#                                         рабочей области, авто-память
#                                         (memory-on, memory-off) и хуки плагина
#                                         (hooks, no-hooks, no-opt-in).
#
# Local, а не user scope: user открыл бы банк во всех проектах, включая
# bug-hunt, где агенты читают чужой код. Каталоги внутри UNTRUSTED и из
# UNTRUSTED_FILE (по абсолютному пути на строку) скрипт отвергает, без этого
# файла — отказ. Токен MCP отдаёт headersHelper (HELPER) при каждом подключении; в
# ~/.claude.json лежит только путь к нему. Перед записью enable проверяет, что
# сервер принимает initialize с токеном из helper. Токены не печатаются и не
# попадают в аргументы команд (printf — встроенная).
#
# headersHelper Claude Code запускает только в каталоге, где принят диалог
# доверия (projects[DIR].hasTrustDialogAccepted); без него MCP получает 401.
# Доверие ставит пользователь при первом интерактивном запуске claude в DIR,
# скрипт его не трогает и только сообщает.
#
# Local settings — .claude/settings.local.json корня репозитория (у worktree
# основного checkout, вне git самого DIR): Claude Code читает его при запуске
# из любого подкаталога этого репозитория, но не из вложенного чужого
# репозитория. Туда пишется autoMemoryEnabled: false (авто-память
# ~/.claude/projects/<slug>/memory/ дублировала бы банк) и три хука плагина
# (SessionStart, UserPromptSubmit, Stop): recall в начале сессии и запись
# транскрипта на каждом Stop. Остальные ключи файла не меняются. Корень
# добавляется в optInPaths конфига плагина, если конфиг уже есть.
#
# plugin ставит рантайм PLUGIN_VERSION в RUNTIME (npm pack, без установщика:
# тот пишет хуки в ~/.claude/settings.json для всех проектов, MCP в user scope
# и скиллы) и пишет PLUGIN_CONFIG (chmod 600) с токеном клиента claude-code из
# stdin, явным apiUrl, банком gistrec, optInPaths из каталогов с
# hindsight-gistrec и выключенными записью из инструментов, сидированием,
# обзором кода, страницами, правкой конфига банка и автообновлением. Перед
# записью конфига токен проверяется запросом к банку.
set -euo pipefail

NAME=hindsight-gistrec
API=https://hindsight.gistrec.cloud
URL=$API/mcp/gistrec/
HELPER="${HINDSIGHT_MCP_HEADERS:-$HOME/Projects/agent-guard/agent-access/hindsight-mcp-headers}"
CONFIG="${CLAUDE_CONFIG_DIR:-$HOME}/.claude.json"
UNTRUSTED=("$HOME/Projects/bug-hunt")
UNTRUSTED_FILE="$HOME/.config/hindsight/untrusted"
WANT="{\"type\":\"http\",\"url\":\"$URL\",\"headersHelper\":\"$HELPER\"}"
PLUGIN_PKG=@vectorize-io/hindsight-coding-agents
PLUGIN_VERSION=0.9.1
RUNTIME="$HOME/.hindsight/coding-agents"
PLUGIN_CONFIG="$HOME/.hindsight/coding-agent.json"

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
  [[ -r $UNTRUSTED_FILE ]] || die "нет $UNTRUSTED_FILE (недоверенные каталоги, может быть пустым)"
  while IFS= read -r u; do
    u="$(cd "${u:-/nonexistent}" 2>/dev/null && pwd -P)" || continue
    [[ $dir == "$u" || $dir == "$u"/* ]] && die "$dir внутри недоверенной зоны $u"
  done < <(printf '%s\n' "${UNTRUSTED[@]}"; cat "$UNTRUSTED_FILE"; echo)
  printf '%s' "$dir"
}

# Каталог, чей .claude/settings.local.json Claude Code читает в $1: корень
# основного checkout (первая запись git worktree list), вне git — сам $1.
settings_root() {
  local root
  if root="$(git -C "$1" worktree list --porcelain 2>/dev/null)"; then
    root="${root%%$'\n'*}"
    printf '%s' "${root#worktree }"
  else
    printf '%s' "$1"
  fi
}

# «MEMORY HOOKS» для каталога $1: memory-off, если в local settings стоит
# autoMemoryEnabled: false (иначе memory-on); hooks, если там все три хука
# плагина и корень в optInPaths, no-opt-in без последнего, иначе no-hooks.
# С «set» вторым аргументом сначала записывает всё это.
local_settings() {
  python3 - "$(settings_root "$1")" "${2:-}" "$RUNTIME" "$PLUGIN_CONFIG" <<'EOF'
import json, os, sys
root, op, runtime, plugin_config = sys.argv[1:]
path = os.path.join(root, ".claude", "settings.local.json")
hooks = {"SessionStart": ("claude-sessionstart-hook.js", 30),
         "UserPromptSubmit": ("claude-hook.js", 30),
         "Stop": ("claude-stop-hook.js", 60)}
command = lambda f: f'node "{runtime}/dist/{f}"'

def load(p):
    if not os.path.exists(p):
        return {}
    with open(p) as f:
        return json.load(f)

def save(p, data, mode):
    os.makedirs(os.path.dirname(p), exist_ok=True)
    fd = os.open(p + ".tmp", os.O_WRONLY | os.O_CREAT | os.O_TRUNC, mode)
    with os.fdopen(fd, "w") as f:
        json.dump(data, f, indent=2, ensure_ascii=False)
        f.write("\n")
    os.chmod(p + ".tmp", mode)
    os.replace(p + ".tmp", p)

def has_hook(cfg, event, f):
    return any(h.get("command") == command(f) for e in (cfg.get("hooks") or {}).get(event) or []
               for h in e.get("hooks") or [])

cfg, plugin = load(path), load(plugin_config)
if op == "set":
    changed = cfg.get("autoMemoryEnabled") is not False
    cfg["autoMemoryEnabled"] = False
    for event, (f, timeout) in hooks.items():
        if not has_hook(cfg, event, f):
            cfg.setdefault("hooks", {}).setdefault(event, []).append(
                {"hooks": [{"type": "command", "command": command(f), "timeout": timeout}]})
            changed = True
    if changed:
        save(path, cfg, 0o644)
    if plugin and root not in plugin.get("optInPaths", []):
        plugin["optInPaths"] = sorted(set(plugin.get("optInPaths", [])) | {root})
        save(plugin_config, plugin, 0o600)
memory = "memory-off" if cfg.get("autoMemoryEnabled") is False else "memory-on"
if not all(has_hook(cfg, e, f) for e, (f, _) in hooks.items()):
    print(memory, "no-hooks")
else:
    print(memory, "hooks" if root in plugin.get("optInPaths", []) else "no-opt-in")
EOF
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
    if [[ ${s% *} == same ]]; then
      note=": уже$note"
    else
      if [[ ${s% *} == other ]]; then
        (cd "$d" && claude mcp remove --scope local "$NAME" >/dev/null)
      fi
      (cd "$d" && claude mcp add-json --scope local "$NAME" "$WANT" >/dev/null)
      s="$(state "$d")"
      [[ ${s% *} == same ]] || die "$d: после claude mcp add-json запись не совпала с ожидаемой"
    fi
    local_settings "$d" set >/dev/null
    echo "    $d$note"
  done
}

cmd_settings() {
  local d dirs=()
  (($#)) || die "нужен хотя бы один каталог: clients/claude-code.sh settings DIR…"
  for d; do dirs+=("$(check_dir "$d")"); done
  for d in "${dirs[@]}"; do
    echo "    $d: $(local_settings "$d" set) ($(settings_root "$d")/.claude/settings.local.json)"
  done
}

cmd_plugin() {
  local tmp roots=() d token script
  [[ -t 0 ]] && die "токен читается из stdin: op read 'op://Agent Access/hindsight-clients/claude-code' | clients/claude-code.sh plugin"
  IFS= read -r token || true
  [[ -n $token ]] || die "в stdin нет токена"
  command -v node >/dev/null || die "нет node в PATH"
  # optInPaths: корни каталогов, где уже подключён hindsight-gistrec.
  while IFS= read -r d; do
    [[ -d $d ]] || continue
    d="$(check_dir "$d" 2>/dev/null)" || continue
    roots+=("$(settings_root "$d")")
  done < <(python3 -c '
import json, sys
for d, p in (json.load(open(sys.argv[1])).get("projects") or {}).items():
    if sys.argv[2] in ((p or {}).get("mcpServers") or {}):
        print(d)' "$CONFIG" "$NAME")
  ((${#roots[@]})) || die "нет каталогов с $NAME: сначала clients/claude-code.sh enable DIR…"
  tmp="$(mktemp -d)"
  trap 'rm -rf "$tmp"' RETURN
  (cd "$tmp" && npm pack --silent "$PLUGIN_PKG@$PLUGIN_VERSION" >/dev/null) || die "npm pack $PLUGIN_PKG@$PLUGIN_VERSION"
  tar -xzf "$tmp"/*.tgz -C "$tmp"
  [[ "$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["version"])' "$tmp/package/package.json")" == "$PLUGIN_VERSION" ]] \
    || die "в пакете не версия $PLUGIN_VERSION"
  # Токен идёт в python через stdin (printf — встроенная): проверка запросом к
  # банку, потом конфиг; рантайм ставится только после этого.
  IFS= read -r -d '' script <<'EOF' || true
import json, os, sys, urllib.error, urllib.request
api, path, *roots = sys.argv[1:]
token = sys.stdin.readline().strip()
req = urllib.request.Request(f"{api}/v1/default/banks/gistrec/documents?limit=1",
                             headers={"Authorization": f"Bearer {token}"})
try:
    urllib.request.urlopen(req, timeout=30).close()
except urllib.error.HTTPError as e:
    sys.exit(f"claude-code.sh: токен не принят банком gistrec: HTTP {e.code}")
except OSError as e:
    sys.exit(f"claude-code.sh: {api}: {type(e).__name__}")
old = {}
if os.path.exists(path):
    with open(path) as f:
        old = json.load(f)
cfg = {
    "serverMode": "self-hosted",
    "apiUrl": api,
    "apiToken": token,
    "bankId": "gistrec",
    "optInOnly": True,
    "optInPaths": sorted(set(old.get("optInPaths", [])) | set(roots)),
    "autoInject": "recall",
    "recallOptions": {"budget": "mid", "max_tokens": 1024},
    "retainSessions": True,
    "retainContext": (
        "claude-code: {gitProject}. Conversation between the user and you (the coding agent): "
        "user turns are the user's words and decisions, assistant turns are yours. When an "
        "assistant turn says something is fixed, passes or works, record it as the agent's "
        "claim (\"the agent reported X fixed\"), not as an established fact."),
    "retainMetadata": {"client": "claude-code", "project": "{gitProject}"},
    "writeTools": False,
    "autoSeed": False,
    "gitIngest": "none",
    "codebaseSurvey": False,
    "pages": {p: False for p in ("Component map", "Core concepts", "Conventions and patterns",
                                 "Key decisions and rationale", "Initiatives and enhancements")},
    "manageBankConfig": False,
    "autoUpdate": False,
}
os.makedirs(os.path.dirname(path), mode=0o700, exist_ok=True)
fd = os.open(path + ".tmp", os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
with os.fdopen(fd, "w") as f:
    json.dump(cfg, f, indent=2, ensure_ascii=False)
    f.write("\n")
os.chmod(path + ".tmp", 0o600)
os.replace(path + ".tmp", path)
EOF
  printf '%s\n' "$token" | python3 -c "$script" "$API" "$PLUGIN_CONFIG" "${roots[@]}" || exit 1
  rm -rf "$RUNTIME.new"
  mv "$tmp/package" "$RUNTIME.new"
  rm -rf "$RUNTIME"
  mv "$RUNTIME.new" "$RUNTIME"
  echo "==> $PLUGIN_PKG@$PLUGIN_VERSION: $RUNTIME, конфиг $PLUGIN_CONFIG (optInPaths: ${#roots[@]})"
}

cmd_check() {
  local d s m h
  (($#)) || set -- .
  for d; do
    d="$(cd "$d" 2>/dev/null && pwd -P)" || die "нет каталога $d"
    s="$(state "$d")"
    read -r m h < <(local_settings "$d")
    printf '   %-7s %-10s %-10s %-9s %s\n' "${s% *}" "${s#* }" "$m" "$h" "$d"
  done
}

case "${1:-}" in
  enable) shift; cmd_enable "$@" ;;
  settings) shift; cmd_settings "$@" ;;
  plugin) shift; cmd_plugin "$@" ;;
  check) shift; cmd_check "$@" ;;
  -h | --help) usage ;;
  *) usage >&2; exit 2 ;;
esac
