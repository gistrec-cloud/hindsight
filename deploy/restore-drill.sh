#!/usr/bin/env bash
# Restore drill: последний офсайт-бэкап Hindsight расшифровывается и
# разворачивается во временную базу hindsight_drill на том же поде Postgres,
# затем число строк в основных таблицах сравнивается с живой базой, и
# hindsight_drill удаляется. Живая база и поды не трогаются. Инцидент — упавший
# pg_restore, нет таблицы или 0 строк там, где в живой базе они есть.
#
#   deploy/restore-drill.sh              последний объект в бакете
#   deploy/restore-drill.sh --object NAME конкретный объект (имя из rclone lsf)
#
# Запускает пользователь: identity age лежит в 1P (Document «hindsight-backup age
# identity», нужен Touch ID), агенту к ней доступа нет. Identity не покидает Mac:
# временный файл 0600 в каталоге 0700, удаляется по trap. Поток:
#   ssh host rclone cat <объект> | age -d -i <identity> | ssh host kubectl exec pg_restore
# Расшифрованный дамп на диск не пишется ни на Mac, ни на хосте.
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
VAULT="Gistrec Cloud"
AGE_DOC="hindsight-backup age identity"
DRILL_DB=hindsight_drill
TABLES=(banks documents chunks memory_units memory_links entities unit_entities mental_models)

usage() { sed -n '2,14p' "$0" | sed 's/^# \{0,1\}//'; }
object=""
while (($#)); do
  case "$1" in
    --object) object="${2:?--object NAME}"; shift ;;
    -h | --help) usage; exit 0 ;;
    *) echo "неизвестный аргумент: $1" >&2; usage >&2; exit 2 ;;
  esac
  shift
done

log() { printf '==> %s\n' "$*" >&2; }
die() { printf 'restore-drill: %s\n' "$*" >&2; exit 1; }

conf() { python3 "$here/render.py" get "$1"; }
host="$(conf host)"
ns="$(conf namespace)"
db="$(conf postgres_db)"
pod=hindsight-postgres-0

command -v op >/dev/null || die "нет 1Password CLI (op)"
command -v age >/dev/null || die "нет age: brew install age"

remote() { ssh -o BatchMode=yes "$host" "$@"; }
# rclone с inline-remote из /etc/hindsight-backup.env, как в юните бэкапа.
rclone_remote() { remote "sudo -n sh -c 'set -a; . /etc/hindsight-backup.env; rclone --s3-no-check-bucket $1'"; }
# psql/pg_* в поде под postgres; пароль раскрывается внутри пода.
pg() { remote "sudo -n k3s kubectl -n $ns exec -i $pod -c postgres -- sh -c 'PGPASSWORD=\"\$POSTGRES_PASSWORD\" exec \"\$@\" -h 127.0.0.1 -U postgres' sh $*"; }

umask 077
work="$(mktemp -d)"
drill_created=0
cleanup() {
  rm -rf -- "$work"
  if ((drill_created)); then
    pg dropdb --if-exists "$DRILL_DB" </dev/null || log "внимание: не удалить $DRILL_DB — dropdb вручную"
  fi
}
trap cleanup EXIT

if [[ -z "$object" ]]; then
  object="$(rclone_remote "lsjson offsite:\$S3_BUCKET/$host/" </dev/null |
    python3 -c 'import json,sys; o=[x for x in json.load(sys.stdin) if x["Name"].endswith(".age")]; print(max(o, key=lambda x: x["ModTime"])["Name"] if o else "")')"
  [[ -n "$object" ]] || die "в бакете нет объектов *.age под $host/"
fi
log "объект: $object"

log "identity age из 1P (Touch ID)"
op document get "$AGE_DOC" --vault "$VAULT" --out-file "$work/age.key" >/dev/null
[[ -s "$work/age.key" ]] || die "пустая identity"

# Остаток прошлого прогона — убрать до createdb.
pg dropdb --if-exists "$DRILL_DB" </dev/null
pg createdb "$DRILL_DB" </dev/null
drill_created=1

log "rclone cat | age -d | pg_restore в $DRILL_DB"
rclone_remote "cat offsite:\$S3_BUCKET/$host/$object" </dev/null |
  age -d -i "$work/age.key" |
  pg pg_restore -d "$DRILL_DB" --no-owner --no-privileges --exit-on-error ||
  die "восстановление упало (объект $object)"
rm -f -- "$work/age.key"

# SQL идёт в psql через stdin (не через строку команды ssh → sh → kubectl);
# вывод -A: «таблица|число».
count_sql=""
for t in "${TABLES[@]}"; do count_sql+="select '$t', count(*) from $t union all "; done
count_sql="${count_sql% union all };"
counts() { printf '%s\n' "$count_sql" | pg psql -d "$1" -Atq; }

live="$(counts "$db")"
drill="$(counts "$DRILL_DB")"

printf '%-16s %10s %10s\n' таблица live drill
fails=0
while IFS='|' read -r t n_live; do
  n_drill="$(awk -F'|' -v t="$t" '$1 == t {print $2}' <<<"$drill")"
  mark=""
  # Числа расходятся в обе стороны: после дампа строки и пишутся, и удаляются
  # (документы, банки, модели; консолидация заменяет наблюдения). Инцидент —
  # таблицы нет в drill или в ней 0 строк там, где в живой базе они есть.
  if [[ -z "$n_drill" ]] || { ((n_live > 0)) && ((n_drill == 0)); }; then
    mark="  ← расхождение"
    fails=$((fails + 1))
  fi
  printf '%-16s %10s %10s%s\n' "$t" "$n_live" "${n_drill:-нет}" "$mark"
done <<<"$live"

((fails == 0)) || die "$fails таблиц расходятся — копия неполная или нечитаемая (инцидент)"
log "drill пройден; $DRILL_DB удаляется"
