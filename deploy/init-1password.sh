#!/usr/bin/env bash
# Заводит в 1Password записи, которые читает deploy/deploy.sh (ссылки — в
# deploy/secrets.tpl.json). Существующие записи не трогает: сообщает «уже есть».
#
#   deploy/init-1password.sh --ui-user gistrec --acme-email EMAIL --llm-key-ref op://…
#                                            hindsight, hindsight-clients и age-ключ бэкапа
#   deploy/init-1password.sh --s3 ~/Projects/infra
#                                            hindsight-backup-s3 из terraform output infra
#
# Ключ LLM берётся из другой записи 1P (`--llm-key-ref`, `op read` в pipe) или
# спрашивается со скрытым вводом; email — флагом или вопросом. Пароль UI
# генерируется и хранится в поле ui_password записи hindsight, bcrypt-строку
# делает `htpasswd -niB` с паролем на stdin; `--ask-ui-password` — ввести самому.
# Остальные ключи генерирует `openssl rand -hex 32`.
# Значения не печатаются и не попадают в аргументы команд: JSON записи собирается
# из stdin и уходит в `op item create -` через pipe, identity age — через stdin
# `op document create -`; временный файл identity — 0600 и удаляется по trap.
set -euo pipefail

VAULT="Gistrec Cloud"
AGE_DOC="hindsight-backup age identity"
here="$(cd "$(dirname "$0")" && pwd)"
tpl="$here/secrets.tpl.json"

usage() {
  sed -n '2,13p' "$0" | sed 's/^# \{0,1\}//'
  cat <<'EOF'
Флаги:
  --ui-user NAME        пользователь basic-auth UI (по умолчанию $USER)
  --acme-email EMAIL    email аккаунта Let's Encrypt (иначе вопрос)
  --llm-key-ref REF     ссылка op://… на ключ LLM (иначе вопрос со скрытым вводом)
  --ask-ui-password     спросить пароль UI (htpasswd -nB), а не генерировать
  --s3 INFRA_DIR        только запись hindsight-backup-s3 из INFRA_DIR/terraform/gcore
  -h, --help            эта справка
EOF
}

ui_user="${USER:-admin}"
infra=""
acme_email=""
llm_ref=""
ask_ui=0
while (($#)); do
  case "$1" in
    --ui-user) ui_user="${2:?--ui-user NAME}"; shift ;;
    --s3) infra="${2:?--s3 INFRA_DIR}"; shift ;;
    --acme-email) acme_email="${2:?--acme-email EMAIL}"; shift ;;
    --llm-key-ref) llm_ref="${2:?--llm-key-ref op://…}"; shift ;;
    --ask-ui-password) ask_ui=1 ;;
    -h | --help) usage; exit 0 ;;
    *) echo "неизвестный аргумент: $1" >&2; usage >&2; exit 2 ;;
  esac
  shift
done

log() { printf '==> %s\n' "$*" >&2; }
die() { printf 'init-1password: %s\n' "$*" >&2; exit 1; }

command -v op >/dev/null || die "нет 1Password CLI (op)"
op whoami >/dev/null 2>&1 || die "op не авторизован: op signin"

umask 077
# Ответы — с терминала, а без него (CI, тесты) — со stdin.
if { exec 3</dev/tty; } 2>/dev/null; then :; else exec 3<&0; fi
work="$(mktemp -d)"
trap 'rm -rf -- "$work"' EXIT

exists() { op item get "$1" --vault "$VAULT" >/dev/null 2>&1; }

# Поля записи из deploy/secrets.tpl.json: ссылки op://<vault>/<запись>/<поле>.
fields_of() {
  python3 - "$tpl" "$1" <<'EOF'
import re, sys
refs = re.findall(r"op://([^/]+)/([^/]+)/([^ }]+)", open(sys.argv[1]).read())
print("\n".join(f for _, item, f in refs if item == sys.argv[2]))
EOF
}

# create TITLE: stdin — строки "поле<TAB>значение"; уходит в op одним pipe.
# python3 получает значения только через stdin, op — только JSON через stdin.
create() {
  local json
  # JSON целиком в памяти до вызова op: пустое поле — отказ, без записи с дырой.
  json="$(python3 -c '
import json, sys
title = sys.argv[1]
fields = []
for line in sys.stdin.read().splitlines():
    name, _, value = line.partition("\t")
    if not name or not value:
        sys.exit(f"{title}: пустое поле {name or line!r}")
    fields.append({"id": name, "label": name, "type": "CONCEALED", "value": value})
if not fields:
    sys.exit(f"{title}: нет полей")
print(json.dumps({"title": title, "category": "SECURE_NOTE", "fields": fields}))
' "$1")"
  printf '%s\n' "$json" | op item create --vault "$VAULT" - >/dev/null
  log "создана запись «$1»"
}

rand() { openssl rand -hex 32; }

# ── режим --s3: ключ storage бэкапа из terraform output infra ──
if [[ -n "$infra" ]]; then
  title=hindsight-backup-s3
  if exists "$title"; then log "«${title}» уже есть"; exit 0; fi
  gcore="$infra/terraform/gcore"
  [[ -d "$gcore" ]] || die "нет каталога $gcore"
  command -v terraform >/dev/null || die "нет terraform"
  tf=(terraform "-chdir=$gcore")
  # Креды backend'а state infra держит в .envrc каталога (direnv).
  if command -v direnv >/dev/null && [[ -f "$gcore/.envrc" ]]; then tf=(direnv exec "$gcore" "${tf[@]}"); fi
  key_id="$("${tf[@]}" output -raw s3_hindsight_backups_access_key)"
  secret="$("${tf[@]}" output -raw s3_hindsight_backups_secret_key)"
  [[ -n "$key_id" && -n "$secret" ]] || die "terraform output пуст: storage ещё не создан?"
  printf 'access_key_id\t%s\nsecret_access_key\t%s\n' "$key_id" "$secret" | create "$title"
  exit 0
fi

# ── hindsight-clients: токен на клиента ──
title=hindsight-clients
if exists "$title"; then
  log "«${title}» уже есть"
else
  # Сначала все строки в память, потом один pipe: сбой посреди сборки не должен
  # создать запись с частью полей.
  lines="$(while read -r name; do printf '%s\t%s\n' "$name" "$(rand)"; done < <(fields_of "$title"))"
  printf '%s\n' "$lines" | create "$title"
fi

# ── hindsight: ключи, LLM, ACME, UI, получатель age ──
title=hindsight
if exists "$title"; then
  log "«${title}» уже есть"
  exists "$AGE_DOC" || log "внимание: нет документа «${AGE_DOC}» — бэкап не расшифровать"
  exit 0
fi

command -v htpasswd >/dev/null || die "нет htpasswd (на macOS: /usr/sbin/htpasswd)"
command -v age-keygen >/dev/null || die "нет age-keygen: brew install age"

# Сначала все ответы и ключ LLM: отказ на них не должен оставить документ age
# без записи hindsight.
if [[ -n "$llm_ref" ]]; then
  [[ "$llm_ref" == op://* ]] || die "--llm-key-ref: нужна ссылка op://<vault>/<запись>/<поле>"
  llm_key="$(op read "$llm_ref")" || die "не прочитать $llm_ref"
else
  read -rsp "Ключ LLM API (ввод скрыт): " llm_key <&3 || true
  echo >&2
fi
[[ -n "$llm_key" ]] || die "пустой ключ LLM"
if [[ -z "$acme_email" ]]; then
  read -rp "Email для Let's Encrypt: " acme_email <&3 || true
fi
[[ "$acme_email" == *@* ]] || die "это не email"
ui_password=""
if ((ask_ui)); then
  log "пароль basic-auth UI для «${ui_user}» (спрашивает htpasswd)"
  htline="$(htpasswd -nB "$ui_user" <&3)"
else
  # Без /+= : пароль вводят руками в браузере.
  ui_password="$(openssl rand -base64 24 | tr -d '/+=\n')"
  htline="$(printf '%s\n' "$ui_password" | htpasswd -niB "$ui_user")"
fi
htline="${htline%%$'\n'*}"
[[ "$htline" == "$ui_user":* ]] || die "htpasswd не вернул строку"

# age: identity только во временном файле и в 1P; получатель — из identity.
if exists "$AGE_DOC"; then
  log "«${AGE_DOC}» уже есть: получатель берётся из него"
  op document get "$AGE_DOC" --vault "$VAULT" --out-file "$work/age.key" >/dev/null
else
  age-keygen -o "$work/age.key" 2>/dev/null
  op document create - --title "$AGE_DOC" --file-name hindsight-backup.key \
    --vault "$VAULT" <"$work/age.key" >/dev/null
  log "создан документ «${AGE_DOC}»"
fi
recipient="$(age-keygen -y "$work/age.key")"
rm -f -- "$work/age.key"

lines=""
while read -r name; do
  case "$name" in
    llm_api_key) value="$llm_key" ;;
    acme_email) value="$acme_email" ;;
    ui_htpasswd) value="$htline" ;;
    backup_age_recipient) value="$recipient" ;;
    tenant_api_key | cp_access_key | db_password | pg_superuser_password) value="$(rand)" ;;
    *) die "поле $name в secrets.tpl.json неизвестно этому скрипту" ;;
  esac
  lines+="$(printf '%s\t%s' "$name" "$value")"$'\n'
done < <(fields_of "$title")
# Пароль UI deploy.sh не нужен (ему хватает bcrypt-строки), но человеку — да.
[[ -z "$ui_password" ]] || lines+="$(printf 'ui_password\t%s' "$ui_password")"$'\n'
printf '%s' "$lines" | create "$title"

log "дальше: deploy/init-1password.sh --s3 <путь к infra> (после terraform apply storage)"
