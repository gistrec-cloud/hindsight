#!/usr/bin/env bash
# Заводит в 1Password записи, которые читает deploy/deploy.sh (ссылки — в
# deploy/secrets.tpl.json; хранилище каждой записи берётся оттуда же: серверные
# секреты и админский токен hindsight-admin — «Gistrec Cloud» (Touch ID), токены
# клиентов-агентов hindsight-clients — «Agent Access», чтобы агенты читали их
# read-only service account'ом без Touch ID).
# Существующие записи не трогает: сообщает «уже есть». Сначала собирает и
# проверяет все входные данные, только потом создаёт записи.
#
#   deploy/init-1password.sh --ui-user gistrec --acme-email EMAIL --llm-key-ref op://…
#                                            hindsight, hindsight-clients, hindsight-admin и age-ключ бэкапа
#   deploy/init-1password.sh --s3 ~/Projects/infra
#                                            hindsight-backup-s3 из terraform output infra
#
# Ключ LLM берётся из другой записи 1P (`--llm-key-ref`, `op read` в pipe) или
# спрашивается со скрытым вводом; email — флагом или вопросом. Пароль UI
# генерируется и хранится в поле ui_password записи hindsight, bcrypt-строку
# делает `htpasswd -niB` с паролем на stdin; `--ask-ui-password` — ввести самому.
# Остальные ключи генерирует `openssl rand -hex 32`.
# Значения не печатаются и не попадают в аргументы команд: JSON записи уходит в
# `op item create` через pipe (stdin op принимает только как pipe, не редирект
# из файла). Identity age — файлом: `op document create <путь>`, путь не секрет;
# временный каталог 0700, файл 0600, удаляется по trap.
set -euo pipefail

# Хранилище документа с identity age (в secrets.tpl.json его нет).
VAULT="Gistrec Cloud"
AGE_DOC="hindsight-backup age identity"
here="$(cd "$(dirname "$0")" && pwd)"
tpl="$here/secrets.tpl.json"

usage() {
  sed -n '2,22p' "$0" | sed 's/^# \{0,1\}//'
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

# exists TITLE VAULT
exists() { op item get "$1" --vault "$2" >/dev/null 2>&1; }

# Поля и хранилище записи — из ссылок op://<vault>/<запись>/<поле> в secrets.tpl.json.
refs_of() {
  python3 - "$tpl" "$1" "$2" <<'EOF'
import re, sys
refs = re.findall(r"op://([^/]+)/([^/]+)/([^ }]+)", open(sys.argv[1]).read())
want = [(v, f) for v, item, f in refs if item == sys.argv[2]]
if sys.argv[3] == "vault":
    vaults = {v for v, _ in want}
    if len(vaults) != 1:
        sys.exit(f"{sys.argv[2]}: в secrets.tpl.json не одно хранилище: {sorted(vaults)}")
    print(vaults.pop())
else:
    print("\n".join(f for _, f in want))
EOF
}
fields_of() { refs_of "$1" fields; }
vault_of() { refs_of "$1" vault; }

# to_json TITLE: stdin — строки "поле<TAB>значение", stdout — JSON записи.
# python3 получает значения только через stdin. Пустое поле — отказ.
to_json() {
  python3 -c '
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
' "$1"
}

# create TITLE VAULT JSON: JSON уходит в op через pipe (проверено --dry-run, op 2.35).
create() {
  printf '%s\n' "$3" | op item create --vault "$2" >/dev/null
  log "создана запись «${1}» в «${2}»"
}

rand() { openssl rand -hex 32; }

# ── режим --s3: ключ storage бэкапа из terraform output infra ──
if [[ -n "$infra" ]]; then
  title=hindsight-backup-s3
  vault="$(vault_of "$title")"
  if exists "$title" "$vault"; then log "«${title}» уже есть"; exit 0; fi
  gcore="$infra/terraform/gcore"
  [[ -d "$gcore" ]] || die "нет каталога $gcore"
  command -v terraform >/dev/null || die "нет terraform"
  tf=(terraform "-chdir=$gcore")
  # Креды backend'а state infra держит в .envrc каталога (direnv).
  if command -v direnv >/dev/null && [[ -f "$gcore/.envrc" ]]; then tf=(direnv exec "$gcore" "${tf[@]}"); fi
  key_id="$("${tf[@]}" output -raw s3_hindsight_backups_access_key)"
  secret="$("${tf[@]}" output -raw s3_hindsight_backups_secret_key)"
  [[ -n "$key_id" && -n "$secret" ]] || die "terraform output пуст: storage ещё не создан?"
  json="$(printf 'access_key_id\t%s\nsecret_access_key\t%s\n' "$key_id" "$secret" | to_json "$title")"
  create "$title" "$vault" "$json"
  exit 0
fi

# ── Сначала всё собрать и проверить, потом создавать: неверная ссылка или
# пустой ключ не должны оставить ни одной созданной записи. ──
main_vault="$(vault_of hindsight)"
main_json="" age_new=0

# Записи только из случайных токенов: клиенты-агенты и админ. Тройки
# «запись, хранилище, JSON» — массив, а не ассоциативный: macOS bash 3.2.
token_items=()
for title in hindsight-clients hindsight-admin; do
  vault="$(vault_of "$title")"
  if exists "$title" "$vault"; then
    log "«${title}» уже есть"
  else
    json="$(while read -r name; do printf '%s\t%s\n' "$name" "$(rand)"; done < <(fields_of "$title") |
      to_json "$title")"
    token_items+=("$title" "$vault" "$json")
  fi
done

# Приватные клиенты и банки: пустой объект, заполняют в приложении 1Password.
title=hindsight-private-clients
vault="$(vault_of "$title")"
if exists "$title" "$vault"; then
  log "«${title}» уже есть"
else
  json="$(printf 'clients\t{}\n' | to_json "$title")"
  token_items+=("$title" "$vault" "$json")
fi

if exists hindsight "$main_vault"; then
  log "«hindsight» уже есть"
  exists "$AGE_DOC" "$VAULT" || log "внимание: нет документа «${AGE_DOC}» — бэкап не расшифровать"
else
  command -v htpasswd >/dev/null || die "нет htpasswd (на macOS: /usr/sbin/htpasswd)"
  command -v age-keygen >/dev/null || die "нет age-keygen: brew install age"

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

  # age: identity только во временном каталоге и в 1P; получатель — из identity.
  if exists "$AGE_DOC" "$VAULT"; then
    log "«${AGE_DOC}» уже есть: получатель берётся из него"
    op document get "$AGE_DOC" --vault "$VAULT" --out-file "$work/age.key" >/dev/null
  else
    age-keygen -o "$work/age.key" 2>/dev/null
    age_new=1
  fi
  recipient="$(age-keygen -y "$work/age.key")"
  [[ "$recipient" == age1* ]] || die "age-keygen не вернул получателя"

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
  done < <(fields_of hindsight)
  # Пароль UI deploy.sh не нужен (ему хватает bcrypt-строки), но человеку — да.
  [[ -z "$ui_password" ]] || lines+="$(printf 'ui_password\t%s' "$ui_password")"$'\n'
  main_json="$(printf '%s' "$lines" | to_json hindsight)"
fi

# ── Создание ──
if ((age_new)); then
  op document create "$work/age.key" --title "$AGE_DOC" --file-name hindsight-backup.key \
    --vault "$VAULT" >/dev/null
  log "создан документ «${AGE_DOC}» в «${VAULT}»"
fi
rm -f -- "$work/age.key"
[[ -z "$main_json" ]] || create hindsight "$main_vault" "$main_json"
i=0
while ((i < ${#token_items[@]})); do
  create "${token_items[i]}" "${token_items[i + 1]}" "${token_items[i + 2]}"
  i=$((i + 3))
done

log "дальше: deploy/init-1password.sh --s3 <путь к infra> (после terraform apply storage)"
