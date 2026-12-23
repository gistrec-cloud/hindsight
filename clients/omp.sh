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
#                                set), в DIR/.omp/config.yml — memory.backend:
#                                hindsight и hindsight.retainContext "omp: <репо>".
#   clients/omp.sh check [DIR…]  что omp видит в DIR: memory.backend и hindsight.*
#
# Память включается по репозиториям, а не общим memory.backend: omp читает
# проектный .omp/config.yml только из каталога запуска, поэтому исключение в
# bug-hunt не закрыло бы склонированные туда чужие репозитории. Каталог без
# своего memory.backend остаётся на общем (mnemopi); hindsight.* в общем конфиге
# без него ни на что не влияют. Каталоги внутри UNTRUSTED и из UNTRUSTED_FILE
# (по абсолютному пути на строку) enable отвергает; без этого файла — отказ.
#
# retainContext с именем репозитория omp отправляет с каждым retain. Сервер
# кладёт его в промпт извлечения фактов и в колонку context документа и факта,
# так видно, из какого репозитория факт. Имя — путь репозитория относительно
# HINDSIGHT_PROJECTS_DIR (по умолчанию ~/Projects): edalle/backend, infra.
#
# Токен не печатается и не попадает в аргументы команд (printf — встроенная).
set -euo pipefail

ENV_FILE="$HOME/.omp/agent/.env"
PROJECTS_DIR="${HINDSIGHT_PROJECTS_DIR:-$HOME/Projects}"
SECRET="${AGENT_SECRET:-$HOME/Projects/agent-guard/agent-access/agent-secret}"
TOKEN_REF="op://Agent Access/hindsight-clients/omp-mac"
UNTRUSTED=("$HOME/Projects/bug-hunt")
UNTRUSTED_FILE="$HOME/.config/hindsight/untrusted"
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
  t="$(omp_token)" || exit 1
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

# repo_label DIR — имя репозитория для retainContext: путь основного checkout
# (у linked worktree — основного репозитория, вне git — самого DIR)
# относительно PROJECTS_DIR, в нижнем регистре: edalle/backend, mcp/mcp-vk-ads.
# Вне PROJECTS_DIR — имя каталога, как projectLabel в omp. Одного имени мало:
# backend, front, imports и telegram в edalle ничего не говорят о проекте.
repo_label() {
  local root base
  root="$(git -C "$1" worktree list --porcelain 2>/dev/null | sed -n '1s/^worktree //p')"
  # Явные проверки: внутри $(…) bash 3.2 не наследует set -e.
  root="$(cd "${root:-$1}" 2>/dev/null && pwd -P)" || return 1
  base="$(cd "$PROJECTS_DIR" 2>/dev/null && pwd -P)" || base=
  if [[ -n $base && $root == "$base"/* ]]; then
    root=${root#"$base"/}
  else
    root="$(basename "$root")"
  fi
  printf '%s' "$root" | tr '[:upper:]' '[:lower:]'
}

retain_context() {
  local label
  label="$(repo_label "$1")" || return 1
  printf 'omp: %s' "$label"
}

# plan_config FILE CONTEXT [OUT] — текст FILE с memory.backend: hindsight и
# hindsight.retainContext: CONTEXT; без OUT только проверка. Разбор
# структурный (PyYAML), всё непонятное — отказ без записи:
# - нет файла, пустой или только комментарии — блок дописывается;
# - уже включено с тем же CONTEXT — текст не меняется;
# - memory.backend: hindsight без hindsight (включено до retainContext) —
#   дописывается блок hindsight, остальное сохраняется;
# - файл только из своих ключей (memory.backend, hindsight.apiUrl/bankId/
#   scoping/globalScope/retainContext: старый блок Cloud или другой
#   retainContext) заменяется целиком, иначе его hindsight.* перекрыли бы
#   общий конфиг;
# - словарь без memory/hindsight — блок дописывается к тексту (комментарии и
#   формат сохраняются).
# Результат всегда разбирается заново и сравнивается с ожидаемым словарём.
plan_config() {
  python3 - "$@" <<'EOF'
import json
import sys
from pathlib import Path

import yaml

src, ctx = Path(sys.argv[1]), sys.argv[2]
out = sys.argv[3] if len(sys.argv) > 3 else None
MEMORY = {"backend": "hindsight"}
HS = {"retainContext": ctx}
WANT = {"memory": MEMORY, "hindsight": HS}
# Строка JSON — допустимый скаляр YAML в двойных кавычках.
HS_BLOCK = f"hindsight:\n  retainContext: {json.dumps(ctx)}\n"
BLOCK = "memory:\n  backend: hindsight\n" + HS_BLOCK
# Свои ключи: старый блок Cloud и блок этого скрипта.
OURS = {"memory": {"backend"}, "hindsight": {"apiUrl", "bankId", "scoping", "globalScope", "retainContext"}}


def fail(msg):
    sys.exit(f"omp.sh: {src}: {msg}, поправить вручную")


text = src.read_text() if src.exists() else ""
try:
    data = yaml.safe_load(text)
except yaml.YAMLError as e:
    fail(f"не разбирается как YAML ({type(e).__name__})")
sep = "" if not text or text.endswith("\n") else "\n"
if data is None:
    new, want = text + sep + BLOCK, WANT
elif not isinstance(data, dict):
    fail("верхний уровень не словарь")
elif data.get("memory") == MEMORY and data.get("hindsight") == HS:
    new, want = text, data  # уже включено
elif data.get("memory") == MEMORY and "hindsight" not in data:
    new, want = text + sep + HS_BLOCK, dict(data, hindsight=HS)  # включено до retainContext
elif set(data) <= set(OURS):
    for key, value in data.items():
        if not isinstance(value, dict) or not set(value) <= OURS[key]:
            fail(f"в {key} не только {', '.join(sorted(OURS[key]))}")
    new, want = BLOCK, WANT
elif "memory" in data or "hindsight" in data:
    fail("memory/hindsight вместе с другими ключами")
else:
    new, want = text + sep + BLOCK, dict(data, **WANT)
try:
    ok = yaml.safe_load(new) == want
except yaml.YAMLError:
    ok = False
if not ok:
    fail("после правки разбор не совпал с ожидаемым (flow-стиль или отступы?)")
if out:
    Path(out).write_text(new)
EOF
}

# Абсолютный путь DIR, если в него можно включить память; иначе выход.
check_dir() {
  local dir u ctx
  dir="$(cd "$1" 2>/dev/null && pwd -P)" || die "нет каталога $1"
  [[ -r $UNTRUSTED_FILE ]] || die "нет $UNTRUSTED_FILE (недоверенные каталоги, может быть пустым)"
  while IFS= read -r u; do
    u="$(cd "${u:-/nonexistent}" 2>/dev/null && pwd -P)" || continue
    [[ $dir == "$u" || $dir == "$u"/* ]] && die "$dir внутри недоверенной зоны $u"
  done < <(printf '%s\n' "${UNTRUSTED[@]}"; cat "$UNTRUSTED_FILE"; echo)
  # Явный exit: внутри $(…) bash 3.2 не наследует set -e.
  ctx="$(retain_context "$dir")" || exit 1
  plan_config "$dir/.omp/config.yml" "$ctx" || exit 1
  printf '%s' "$dir"
}

write_dir() {
  local dir=$1 f="$1/.omp/config.yml" tmp exclude ctx
  ctx="$(retain_context "$dir")" || exit 1
  mkdir -p "$dir/.omp"
  tmp="$(mktemp "$f.XXXXXX")"
  plan_config "$f" "$ctx" "$tmp" || { rm -f "$tmp"; exit 1; }
  if [[ -f $f ]] && cmp -s "$tmp" "$f"; then
    rm -f "$tmp"
    echo "    $f (без изменений)"
  else
    mv "$tmp" "$f"
    echo "    $f"
  fi
  if git -C "$dir" rev-parse --git-dir >/dev/null 2>&1 && ! git -C "$dir" check-ignore -q .omp/config.yml; then
    exclude="$(git -C "$dir" rev-parse --git-path info/exclude)"
    [[ $exclude == /* ]] || exclude="$dir/$exclude"
    mkdir -p "$(dirname "$exclude")"
    echo '.omp/' >>"$exclude"
  fi
}

cmd_enable() {
  local kv want have dirs=()
  (($#)) || die "нужен хотя бы один каталог: clients/omp.sh enable DIR…"
  # Отдельным присваиванием: отказ helper внутри $(…) иначе дал бы пустую строку,
  # а пустая строка совпала бы с пустым .env.
  want="$(omp_token)" || exit 1
  have="$(env_token)"
  [[ -n $have && $have == "$want" ]] || die "в $ENV_FILE не токен omp-mac: сначала clients/omp.sh token"
  python3 -c 'import yaml' 2>/dev/null || die "нужен python3 с PyYAML"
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
    for k in memory.backend hindsight.apiUrl hindsight.bankId hindsight.scoping hindsight.retainContext; do
      printf '   %-24s %s\n' "$k" "$(cd "$d" && omp config get "$k" 2>/dev/null)"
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
