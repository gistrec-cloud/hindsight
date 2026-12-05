#!/usr/bin/env bash
# Деплой Hindsight на k3s-хост (deploy/config.yaml): рендер манифестов, запись в
# каталог auto-deploy k3s по ssh, ожидание применения и rollout, таймер бэкапа.
# Идемпотентен: файл на хосте переписывается, только если изменился.
#
#   deploy/deploy.sh                         секреты из 1Password (op), деплой
#   deploy/deploy.sh --dry-run [--out DIR]   только рендер в DIR (по умолчанию out/)
#   deploy/deploy.sh --dry-run --secrets-file deploy/fixtures/secrets.json
#
# Секреты: `op inject` по deploy/secrets.tpl.json в файл 0600 во временном
# каталоге; значения не попадают ни в аргументы команд, ни в вывод. На хост они
# уходят через stdin ssh.
set -euo pipefail

usage() {
  sed -n '2,12p' "$0" | sed 's/^# \{0,1\}//'
  cat <<'EOF'
Флаги:
  --dry-run            только рендер и проверки, без ssh
  --out DIR            каталог рендера для --dry-run (по умолчанию out/)
  --secrets-file FILE  JSON секретов вместо op (формат deploy/secrets.tpl.json)
  --local FILE         переопределения config.yaml (по умолчанию deploy/local.yaml)
  --edge-ip IP         публичный адрес edge вместо A-записи edge_dns_name
  --mesh-ip IP         адрес в меше вместо адреса с mesh_interface на хосте
EOF
}

here="$(cd "$(dirname "$0")" && pwd)"
repo="$(dirname "$here")"
dry_run=0
out=""
secrets_file=""
local_file="$here/local.yaml"
edge_ip=""
mesh_ip=""
while (($#)); do
  case "$1" in
    --dry-run) dry_run=1 ;;
    --out) out="${2:?--out DIR}"; shift ;;
    --secrets-file) secrets_file="${2:?--secrets-file FILE}"; shift ;;
    --local) local_file="${2:?--local FILE}"; shift ;;
    --edge-ip) edge_ip="${2:?--edge-ip IP}"; shift ;;
    --mesh-ip) mesh_ip="${2:?--mesh-ip IP}"; shift ;;
    -h | --help) usage; exit 0 ;;
    *) echo "неизвестный аргумент: $1" >&2; usage >&2; exit 2 ;;
  esac
  shift
done

log() { printf '==> %s\n' "$*" >&2; }
die() { printf 'deploy: %s\n' "$*" >&2; exit 1; }

render=(python3 "$here/render.py" --local "$local_file")
conf() { "${render[@]}" get "$1"; }

umask 077
work="$(mktemp -d)"
trap 'rm -rf -- "$work"' EXIT

host="$(conf host)"
namespace="$(conf namespace)"

# ── Секреты ──
if [[ -n "$secrets_file" ]]; then
  cp -- "$secrets_file" "$work/secrets.json"
else
  command -v op >/dev/null || die "нет 1Password CLI (op); или --secrets-file"
  log "секреты из 1Password"
  op inject --in-file "$here/secrets.tpl.json" --out-file "$work/secrets.json" >/dev/null
fi

# ── Факты о хосте: публичный адрес edge и адрес в меше ──
# DoH, а не системный резолвер: локальный может подменять ответы. Первый
# ответивший провайдер; пусто, если A-записей не ровно одна.
resolve_a() {
  local url json
  for url in https://cloudflare-dns.com/dns-query https://dns.google/resolve; do
    json="$(curl -fsS --max-time 10 -H 'accept: application/dns-json' "$url?name=$1&type=A")" || continue
    python3 -c 'import json,sys; a=[r["data"] for r in json.load(sys.stdin).get("Answer",[]) if r["type"]==1]; print(a[0] if len(a)==1 else "")' <<<"$json"
    return
  done
}
# -n: команды не читают stdin (иначе ssh съел бы строки plan.tsv в цикле ниже).
remote() { ssh -n -o BatchMode=yes "$host" "$@"; }

if ((dry_run)); then
  # Без ssh: адреса из флагов или документационные из RFC 5737.
  edge_ip="${edge_ip:-203.0.113.10}"
  mesh_ip="${mesh_ip:-192.0.2.2}"
else
  if [[ -z "$edge_ip" ]]; then
    name="$(conf edge_dns_name)"
    edge_ip="$(resolve_a "$name")"
    [[ -n "$edge_ip" ]] || die "$name: нет ровно одной A-записи"
  fi
  addrs="$(remote ip -4 -o addr show)"
  grep -qw -- "inet $edge_ip" <<<"$addrs" || die "edge-адрес $edge_ip не найден на $host"
  if [[ -z "$mesh_ip" ]]; then
    iface="$(conf mesh_interface)"
    mesh_ip="$(awk -v i="$iface" '$2 == i { sub(/\/.*/, "", $4); print $4; exit }' <<<"$addrs")"
    [[ -n "$mesh_ip" ]] || die "на $host нет IPv4 на $iface"
  fi
fi
printf '{"edge_ip": "%s", "host_ip": "%s"}\n' "$edge_ip" "$mesh_ip" >"$work/facts.json"

# ── Рендер и проверки ──
if ((dry_run)); then
  dest="${out:-$repo/out}"
else
  dest="$work/out"
fi
"${render[@]}" render --secrets "$work/secrets.json" --facts "$work/facts.json" --out "$dest"
python3 "$here/check.py" "$dest/manifests" >&2
if ((dry_run)); then
  log "рендер в $dest (секреты внутри, каталог 0700)"
  exit 0
fi

# ── Запись на хост ──
# ssh склеивает аргументы в строку для удалённого шелла: экранируем каждый.
k() { remote "sudo -n /usr/local/bin/k3s kubectl $(printf '%q ' "$@")"; }

# put SRC DEST MODE: 0 — файл обновлён, 1 — уже совпадал. Пишется во временный
# DEST.tmp и переименовывается: k3s подхватывает только *.yaml, частичный файл
# он не увидит. Зовётся из `if`, где set -e не действует: каждый сбой — явный die,
# иначе упавшая запись выглядела бы как «обновлён».
put() {
  local src="$1" dest="$2" mode="$3" want have
  want="$(shasum -a 256 "$src" | cut -d' ' -f1)" && [[ -n "$want" ]] || die "не посчитать sha256 $src"
  # Пусто, если файла на хосте ещё нет: тогда пишем.
  have="$(remote "sudo -n sha256sum -- '$dest' 2>/dev/null | cut -d' ' -f1" || true)"
  [[ "$want" == "$have" ]] && return 1
  ssh -o BatchMode=yes "$host" "sudo -n sh -c 'umask 077; cat >\"\$1.tmp\" && chown root:root \"\$1.tmp\" && chmod $mode \"\$1.tmp\" && mv \"\$1.tmp\" \"\$1\"' sh '$dest'" <"$src" ||
    die "не записать $host:$dest"
  log "обновлён $host:$dest"
}

# applied FILE DEST: ждать, пока k3s применит именно записанную версию файла.
# Контроллер auto-deploy опрашивает каталог раз в ~15 с; AddOn (имя = имя файла
# без .yaml) он создаёт до применения, а sha256 файла в spec.checksum пишет
# только после успешного применения всех объектов (k3s pkg/deploy/controller.go).
# Без этого ожидания rollout status сразу после записи падал с NotFound.
applied() {
  local addon sum have start=$SECONDS
  addon="$(basename "$2" .yaml)"
  sum="$(shasum -a 256 "$1" | cut -d' ' -f1)"
  until have="$(k -n kube-system get addon "$addon" -o 'jsonpath={.spec.checksum}' 2>/dev/null)" && [[ "$have" == "$sum" ]]; do
    if ((SECONDS - start >= 180)); then
      k -n kube-system get events --field-selector "involvedObject.kind=Addon,involvedObject.name=$addon" >&2 || true
      die "k3s не применил $2 за 180 с (события AddOn выше)"
    fi
    sleep 3
  done
}

remote sudo -n test -d "$(conf k3s_manifests_dir)" || die "на $host нет каталога манифестов k3s (или sudo -n не работает)"

units_changed=0
while IFS=$'\t' read -r kind src dst mode <&3; do
  if put "$dest/$src" "$dst" "$mode" && [[ "$kind" == backup-unit ]]; then units_changed=1; fi
  case "$kind" in
    base | secrets)
      # Секреты — раньше подов: поды стартуют с аннотацией новой суммы.
      applied "$dest/$src" "$dst"
      ;;
    workloads)
      applied "$dest/$src" "$dst"
      log "ожидание rollout"
      k -n "$namespace" rollout status statefulset/hindsight-postgres --timeout=600s >&2
      for d in hindsight-api hindsight-cp hindsight-edge; do
        k -n "$namespace" rollout status "deployment/$d" --timeout=900s >&2
      done
      ;;
  esac
done 3<"$dest/plan.tsv"

# ── Бэкап на хосте ──
if [[ "$(conf backup_enabled)" == "true" ]]; then
  if [[ "$(conf backup_offsite_enabled)" == "true" ]]; then
    remote "command -v age >/dev/null && command -v rclone >/dev/null" ||
      remote "sudo -n sh -c 'apt-get update -q && DEBIAN_FRONTEND=noninteractive apt-get install -y -q age rclone'" >&2
  fi
  remote sudo -n install -d -m 0700 -o root -g root "$(conf backup_dir)"
  if ((units_changed)); then
    remote sudo -n systemctl daemon-reload
  fi
  remote sudo -n systemctl enable --now hindsight-backup.timer >&2
fi

log "готово: https://$(conf api_hostname) и https://$(conf ui_hostname)"
