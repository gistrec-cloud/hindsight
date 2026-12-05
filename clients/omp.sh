#!/usr/bin/env bash
# omp → этот Hindsight: один доверенный банк gistrec, scoping global
# (docs/clients.md#omp). Запускает пользователь: агенту закрыты
# ~/.omp/agent/.env и каталоги .omp/.
#
#   clients/omp.sh token         HINDSIGHT_API_TOKEN в ~/.omp/agent/.env — токен
#                                omp-mac из «Agent Access». Прежнее значение (ключ
#                                Cloud) остаётся как HINDSIGHT_CLOUD_API_TOKEN.
#   clients/omp.sh enable DIR…   память omp в репозиториях DIR → банк gistrec:
#                                настройки hindsight.* — в общий конфиг (omp config
#                                set), memory.backend: hindsight — в DIR/.omp/config.yml.
#   clients/omp.sh check [DIR…]  что omp видит в DIR: memory.backend и hindsight.*
#
# Память включается по репозиториям, а не общим memory.backend: omp читает
# проектный .omp/config.yml только из каталога запуска, поэтому исключение в
# bug-hunt не закрыло бы склонированные туда чужие репозитории. Каталог без
# своего memory.backend остаётся на общем (mnemopi); hindsight.* в общем конфиге
# без него ни на что не влияют. Каталоги внутри UNTRUSTED enable отвергает.
#
# Токен не печатается и не попадает в аргументы команд (printf — встроенная).
set -euo pipefail

ENV_FILE="$HOME/.omp/agent/.env"
SECRET="${AGENT_SECRET:-$HOME/Projects/agent-guard/agent-access/agent-secret}"
TOKEN_REF="op://Agent Access/hindsight-clients/omp-mac"
UNTRUSTED=("$HOME/Projects/bug-hunt")
SETTINGS=(
  "hindsight.apiUrl https://hindsight.gistrec.cloud"
  "hindsight.bankId gistrec"
  "hindsight.scoping global"
  "hindsight.retainMode full-session"
  "hindsight.retainEveryNTurns 3"
  "hindsight.recallBudget mid"
  "hindsight.recallMaxTokens 1024"
  "hindsight.recallTimeoutMs 30000"
  "hindsight.reflectTimeoutMs 120000"
  "hindsight.mentalModelsEnabled true"
  "hindsight.mentalModelAutoSeed false"
)

usage() { sed -n '2,/^set -euo/p' "$0" | sed '$d' | sed 's/^# \{0,1\}//'; }
die() { echo "omp.sh: $*" >&2; exit 1; }

# HINDSIGHT_API_TOKEN из .env без export и кавычек; пусто, если нет.
env_token() {
  [[ -r $ENV_FILE ]] || return 0
  local v
  v="$(sed -n 's/^\(export \)\{0,1\}HINDSIGHT_API_TOKEN=//p' "$ENV_FILE" | tail -n 1)"
  v="${v#[\"\']}"
  printf '%s' "${v%[\"\']}"
}

omp_token() {
  local t
  t="$("$SECRET" "$TOKEN_REF")" || die "agent-secret не отдал $TOKEN_REF"
  [[ -n $t ]] || die "agent-secret вернул пустой токен"
  printf '%s' "$t"
}

cmd_token() {
  local t cur tmp
  t="$(omp_token)"
  cur="$(env_token)"
  if [[ $cur == "$t" ]]; then
    echo "==> в $ENV_FILE уже токен omp-mac"
    return
  fi
  if [[ -n $cur ]] && grep -q '^HINDSIGHT_CLOUD_API_TOKEN=' "$ENV_FILE"; then
    die "в $ENV_FILE уже есть HINDSIGHT_CLOUD_API_TOKEN, а HINDSIGHT_API_TOKEN не omp-mac: разобрать вручную"
  fi
  mkdir -p "$(dirname "$ENV_FILE")"
  [[ -e $ENV_FILE ]] || (umask 077 && : >"$ENV_FILE")
  tmp="$(mktemp "$ENV_FILE.XXXXXX")"
  trap 'rm -f "$tmp"' EXIT
  sed -E 's/^(export )?HINDSIGHT_API_TOKEN=/HINDSIGHT_CLOUD_API_TOKEN=/' "$ENV_FILE" >"$tmp"
  printf '\nHINDSIGHT_API_TOKEN=%s\n' "$t" >>"$tmp"
  [[ $(grep -c '^HINDSIGHT_API_TOKEN=' "$tmp") == 1 ]] || die "в новом .env не одна строка HINDSIGHT_API_TOKEN, $ENV_FILE не изменён"
  if [[ -n $cur ]] && ! grep -q '^HINDSIGHT_CLOUD_API_TOKEN=' "$tmp"; then
    die "прежний токен не сохранился, $ENV_FILE не изменён"
  fi
  mv "$tmp" "$ENV_FILE"
  trap - EXIT
  echo "==> $ENV_FILE: HINDSIGHT_API_TOKEN = omp-mac${cur:+, прежнее значение — HINDSIGHT_CLOUD_API_TOKEN}"
}

top_keys() { { grep -E '^[A-Za-z_][A-Za-z0-9_]*:' "$1" || true; } | cut -d: -f1 | sort -u; }

# Абсолютный путь DIR, если в него можно включить память; иначе выход.
check_dir() {
  local dir u f keys other
  dir="$(cd "$1" 2>/dev/null && pwd -P)" || die "нет каталога $1"
  for u in "${UNTRUSTED[@]}"; do
    u="$(cd "$u" 2>/dev/null && pwd -P)" || continue
    [[ $dir == "$u" || $dir == "$u"/* ]] && die "$dir внутри недоверенной зоны $u"
  done
  f="$dir/.omp/config.yml"
  if [[ -e $f ]]; then
    keys="$(top_keys "$f")"
    other="$(grep -vxE 'memory|hindsight' <<<"$keys" || true)"
    if [[ -n $other ]] && grep -qxE 'memory|hindsight' <<<"$keys"; then
      die "$f: кроме memory/hindsight есть $(tr '\n' ' ' <<<"$other")— поправить вручную"
    fi
  fi
  printf '%s' "$dir"
}

write_dir() {
  local dir=$1 f="$1/.omp/config.yml" tmp exclude
  mkdir -p "$dir/.omp"
  tmp="$(mktemp "$f.XXXXXX")"
  # Файл только из memory/hindsight (старый блок Cloud) заменяется целиком, иначе
  # его hindsight.* перекрыли бы общий конфиг. С другими ключами — дописывается memory.
  if [[ -e $f ]] && grep -qvxE 'memory|hindsight' <<<"$(top_keys "$f")"; then
    cat "$f" >"$tmp"
    [[ -z $(tail -c 1 "$f") ]] || echo >>"$tmp"
  fi
  printf 'memory:\n  backend: hindsight\n' >>"$tmp"
  mv "$tmp" "$f"
  if git -C "$dir" rev-parse --git-dir >/dev/null 2>&1 && ! git -C "$dir" check-ignore -q .omp/config.yml; then
    exclude="$(git -C "$dir" rev-parse --git-path info/exclude)"
    [[ $exclude == /* ]] || exclude="$dir/$exclude"
    mkdir -p "$(dirname "$exclude")"
    echo '.omp/' >>"$exclude"
  fi
  echo "    $f"
}

cmd_enable() {
  local kv dirs=()
  (($#)) || die "нужен хотя бы один каталог: clients/omp.sh enable DIR…"
  [[ $(env_token) == "$(omp_token)" ]] || die "в $ENV_FILE не токен omp-mac: сначала clients/omp.sh token"
  # Сначала проверяются все каталоги: при отказе ничего не изменено.
  for kv; do dirs+=("$(check_dir "$kv")"); done
  echo "==> общий конфиг: hindsight.*"
  # Из /tmp: там нет .omp, и omp config set не спутает слой.
  for kv in "${SETTINGS[@]}"; do (cd /tmp && omp config set "${kv%% *}" "${kv#* }" >/dev/null); done
  (cd /tmp && omp config list --scope global --json) | python3 -c '
import json, sys
have = json.load(sys.stdin)
bad = []
for kv in sys.argv[1:]:
    k, want = kv.split(" ", 1)
    v = have.get(k, {}).get("value")
    got = str(v).lower() if isinstance(v, bool) else str(v)
    if got != want:
        bad.append(f"{k}: {got!r}, ожидалось {want!r}")
sys.exit("omp.sh: общий конфиг не тот:\n  " + "\n  ".join(bad) if bad else 0)
' "${SETTINGS[@]}"
  echo "==> memory.backend: hindsight"
  for kv in "${dirs[@]}"; do write_dir "$kv"; done
  cmd_check "${dirs[@]}"
}

cmd_check() {
  local d k
  (($#)) || set -- .
  for d; do
    echo "== $d"
    for k in memory.backend hindsight.apiUrl hindsight.bankId hindsight.scoping; do
      printf '   %-20s %s\n' "$k" "$(cd "$d" && omp config get "$k" 2>/dev/null)"
    done
  done
}

case "${1:-}" in
  token) cmd_token ;;
  enable) shift; cmd_enable "$@" ;;
  check) shift; cmd_check "$@" ;;
  -h | --help) usage ;;
  *) usage >&2; exit 2 ;;
esac
