#!/usr/bin/env python3
"""Рендер манифестов k3s и файлов бэкапа Hindsight из deploy/config.yaml.

  render.py get KEY                  — значение несекретной настройки (для deploy.sh)
  render.py render --secrets F --facts F --out DIR

Секреты читаются из JSON-файла (deploy.sh получает его через `op inject`) и
никогда не печатаются: сообщения проверок называют поле, но не значение.
Зависимости: python3, jinja2, PyYAML.
"""
import argparse
import hashlib
import ipaddress
import json
import os
import re
import shlex
import sys
from pathlib import Path
from urllib.parse import quote

import jinja2
import yaml

REPO = Path(__file__).resolve().parent.parent
DEPLOY = REPO / "deploy"
GENERATED_BY = "Сгенерировано deploy/render.py (github.com/gistrec-cloud/hindsight) — не править на хосте"

LLM_OPS = ("retain", "reflect", "consolidation", "mental_model_refresh")
LLM_OP_FIELDS = ("provider", "model", "base_url", "reasoning_effort", "max_concurrent", "max_retries", "timeout")
DIGEST = re.compile(r"^[^@\s]+@sha256:[0-9a-f]{64}$")
KEY = re.compile(r"^[A-Za-z0-9_-]{32,}$")
CLIENT = re.compile(r"^[a-z0-9][a-z0-9-]*$")
HTPASSWD = re.compile(r"^[A-Za-z0-9._-]+:\$2[aby]\$\d\d\$[./A-Za-z0-9]{53}$")
AGE = re.compile(r"^age1[02-9ac-hj-np-z]{58}$")
EMAIL = re.compile(r"^[^@\s]+@[^@\s]+$")
ENV_NAME = re.compile(r"^[A-Z_][A-Z0-9_]*$")
BANK = re.compile(r"^[A-Za-z0-9_-]+$")
TOOL = re.compile(r"^[a-z_]+$")
# Набор инструментов MCP задаёт только mcp_enabled_tools: без переменной API
# 1.3.1 регистрирует все инструменты, а инструменты расширения её не проходят.
MCP_TOOLS_ENV = {
    "HINDSIGHT_API_MCP_ENABLED_TOOLS": "задаётся только через mcp_enabled_tools",
    "HINDSIGHT_API_MCP_EXTENSION": "инструменты расширения не проходят mcp_enabled_tools",
}

# Операции клиента без admin в своём банке: (методы, подпуть-regex после
# /v1/default/banks/<банк>). Список закрытый: остальное — только admin. Так за
# 403 остаются операции с другим банком в теле или с побочным эффектом вне
# банка (clone, transfer, document-transfer, import, aliases — алиас меняет,
# какой банк стоит за именем), webhooks, PATCH/DELETE config (в нём
# mental_model_min_refresh_interval и параллельность LLM), массовые DELETE,
# knowledge-base, pages. Новую операцию для клиента добавляют сюда.
_ID = "[^/?]+"
BANK_OPS = (
    ("GET|PUT|PATCH", ""),
    ("POST", "/memories"),
    ("GET", "/memories/list"),
    ("POST", "/memories/recall"),
    ("GET|PATCH", f"/memories/{_ID}"),
    ("GET", f"/memories/{_ID}/history"),
    ("POST", "/reflect"),
    ("GET|POST", "/mental-models"),
    ("GET|PATCH|DELETE", f"/mental-models/{_ID}"),
    ("POST", f"/mental-models/{_ID}/(refresh|clear|dry-run-refresh)"),
    ("GET", f"/mental-models/{_ID}/history"),
    ("GET|POST", "/directives"),
    ("GET|PATCH|DELETE", f"/directives/{_ID}"),
    ("GET", "/documents"),
    ("GET|PATCH|DELETE", f"/documents/{_ID}"),
    ("GET", f"/documents/{_ID}/(chunks|history)"),
    ("POST", f"/documents/{_ID}/reprocess"),
    ("GET", "/operations"),
    ("GET|DELETE", f"/operations/{_ID}"),
    ("POST", f"/operations/{_ID}/retry"),
    ("GET", "/(llm-requests|llm-requests/stats|stats|stats/summary|stats/memories-timeseries|tags"
            "|entities|entities/graph|graph|observations/scopes|observations/tree|profile|config)"),
    ("GET", f"/entities/{_ID}"),
    ("PUT", "/profile"),
)


def load_config(config, local):
    cfg = yaml.safe_load(Path(config).read_text())
    if local and Path(local).exists():
        cfg.update(yaml.safe_load(Path(local).read_text()) or {})
    return cfg


def fail(errors):
    for e in errors:
        print(f"render: {e}", file=sys.stderr)
    sys.exit(1)


def merge_private(v):
    """private_clients из секретов → client_acl и client_tokens. Клиенту из
    config.yaml добавляет банки, новому клиенту нужен ещё token. Нет ключа —
    отказ: иначе деплой молча отнял бы доступ к приватным банкам."""
    private = v.pop("private_clients", None)
    if not isinstance(private, dict):
        fail(["private_clients: нужен JSON-объект {клиент: {banks: [...], token}}, пустой — {}"])
    acl, tokens, errors = dict(v["client_acl"]), dict(v["client_tokens"]), []
    for name, rule in private.items():
        if not isinstance(rule, dict) or set(rule) - {"banks", "token"}:
            errors.append(f"private_clients.{name}: ключи — banks, token")
        elif not isinstance(rule.get("banks"), list) or not rule["banks"]:
            errors.append(f"private_clients.{name}: banks — непустой список")
        elif name in acl:
            if "token" in rule:
                errors.append(f"private_clients.{name}: token уже задан в client_tokens")
            acl[name] = {**acl[name], "banks": (acl[name].get("banks") or []) + rule["banks"]}
        elif not isinstance(rule.get("token"), str):
            errors.append(f"private_clients.{name}: новому клиенту нужен token")
        else:
            acl[name], tokens[name] = {"banks": rule["banks"]}, rule["token"]
    if errors:
        fail(errors)
    v["client_acl"], v["client_tokens"] = acl, tokens


def validate(v):
    """Форма настроек и секретов: лучше упасть здесь, чем на хосте."""
    errors = []
    for name in ("api_image", "cp_image", "postgres_image", "edge_image", "lego_image"):
        if not DIGEST.match(v.get(name) or ""):
            errors.append(f"{name}: нужен образ по digest (…@sha256:<64 hex>)")
    try:
        edge = ipaddress.ip_address(v["edge_ip"])
        mesh = ipaddress.ip_address(v["host_ip"])
        if edge.version != 4 or edge == mesh:
            errors.append("edge_ip: нужен IPv4, отличный от адреса в меше")
    except ValueError:
        errors.append("edge_ip / host_ip: не IP-адреса")
    for name in ("api_hostname", "ui_hostname"):
        if not v.get(name):
            errors.append(f"{name}: пусто")
    if not EMAIL.match(v.get("acme_email") or ""):
        errors.append("acme_email: нужен email аккаунта Let's Encrypt")
    if not KEY.match(v.get("tenant_api_key") or ""):
        errors.append("tenant_api_key: [A-Za-z0-9_-], не короче 32 (openssl rand -hex 32)")
    for name in ("cp_access_key", "db_password", "postgres_superuser_password"):
        if len(v.get(name) or "") < 32:
            errors.append(f"{name}: не короче 32 символов")
    if not v.get("llm_api_key") and not v.get("llm_secret_env"):
        errors.append("llm_api_key: пусто, и llm_secret_env тоже пуст")
    if not v.get("llm_model"):
        errors.append("llm_model: пусто")
    tokens = v.get("client_tokens") or {}
    if not tokens:
        errors.append("client_tokens: нет ни одного клиента")
    for name, token in tokens.items():
        if not CLIENT.match(name):
            errors.append(f"client_tokens: имя клиента {name!r} — только [a-z0-9-]")
        if not KEY.match(token or ""):
            errors.append(f"client_tokens.{name}: [A-Za-z0-9_-], не короче 32")
    if len(set(tokens.values())) != len(tokens):
        errors.append("client_tokens: токены клиентов должны различаться")
    acl = v.get("client_acl") or {}
    for name in sorted(set(tokens) ^ set(acl)):
        errors.append(f"client_acl / client_tokens: клиент {name!r} есть только в одном из них")
    for name, rule in acl.items():
        rule = rule or {}
        if set(rule) - {"admin", "banks", "temp_prefixes"}:
            errors.append(f"client_acl.{name}: ключи — admin, banks, temp_prefixes")
        if not rule.get("admin") and not rule.get("banks") and not rule.get("temp_prefixes"):
            errors.append(f"client_acl.{name}: ни admin, ни банков")
        for bank in (rule.get("banks") or []) + (rule.get("temp_prefixes") or []):
            if not BANK.match(str(bank)) or str(bank) == "kb":
                errors.append(f"client_acl.{name}: банк или префикс {bank!r} — только [A-Za-z0-9_-], "
                              "не kb (/mcp/kb/… закрыт: это knowledge bank)")
    scoped = sorted(n for n, r in acl.items() if not (r or {}).get("admin"))
    tools = v.get("mcp_enabled_tools")
    if tools is not None and not isinstance(tools, list):
        errors.append("mcp_enabled_tools: нужен список имён инструментов")
    elif scoped and not tools:
        errors.append(f"mcp_enabled_tools: пусто при клиентах без admin ({', '.join(scoped)}); "
                      "без списка API открывает все инструменты MCP, включая delete_bank")
    for tool in tools if isinstance(tools, list) else []:
        if not TOOL.match(str(tool)):
            errors.append(f"mcp_enabled_tools: имя инструмента {tool!r} — только [a-z_]")
    for name in sorted(set(v.get("api_extra_env") or {}) & set(MCP_TOOLS_ENV)):
        errors.append(f"api_extra_env.{name}: нельзя, {MCP_TOOLS_ENV[name]}")
    if not HTPASSWD.match(v.get("ui_htpasswd") or ""):
        errors.append("ui_htpasswd: одна bcrypt-строка `htpasswd -nB <user>`")
    for op, fields in (v.get("llm_ops") or {}).items():
        if op not in LLM_OPS:
            errors.append(f"llm_ops.{op}: операции — {', '.join(LLM_OPS)}")
        for field in fields or {}:
            if field not in LLM_OP_FIELDS:
                errors.append(f"llm_ops.{op}.{field}: поля — {', '.join(LLM_OP_FIELDS)}")
    for name in v.get("llm_secret_env") or {}:
        if not ENV_NAME.match(name):
            errors.append(f"llm_secret_env.{name}: имя переменной окружения [A-Z0-9_]")
    if v.get("backup_enabled") and v.get("backup_offsite_enabled"):
        if not AGE.match(v.get("backup_age_recipient") or ""):
            errors.append("backup_age_recipient: нужен получатель age1…")
        if not v.get("backup_s3_key_id") or not v.get("backup_s3_secret"):
            errors.append("backup_s3_key_id / backup_s3_secret: пусто")
    if errors:
        fail(errors)


def edge_acl(v):
    """Строки map nginx edge: regex по "<клиент> <метод> <путь запроса>" → 1 (пустить)
    или 0. nginx берёт первое совпавшее regex, поэтому порядок — admin, отказ на
    неоднозначные пути, затем разрешения. Путь — $request_uri: в API уходит он,
    а не нормализованный $uri. Обратная косая — \\x5c: nginx в кавычках
    превращает \\\\ в одну косую."""
    acl = v["client_acl"]
    admins = sorted(n for n, r in acl.items() if r.get("admin"))
    scoped = sorted(n for n, r in acl.items() if not r.get("admin"))
    lines = []
    if admins:
        lines.append((f"^({'|'.join(admins)}) ", 1))
    # %-коды, .., // и \ в пути edge и API разбирают по-разному: не пускаем.
    # /mcp/kb/<банк>/ — MCP knowledge bank любого банка; префикс «k» совпал бы с «kb».
    lines += [(r"^[^ ]+ [A-Z]+ [^?]*(%|\.\.|//|\x5c)", 0), (r"^[^ ]+ [A-Z]+ /mcp/kb/", 0)]
    if scoped:
        lines.append((rf"^({'|'.join(scoped)}) GET /(health|version|v1/version)(\?|$)", 1))

    def ops(bank, deletable):
        alts = [f"({methods}) /v1/default/banks/{bank}{sub}" for methods, sub in BANK_OPS]
        if deletable:
            alts.append(f"DELETE /v1/default/banks/{bank}")
        return "(" + "|".join(alts) + r")(\?|$)"

    for name in scoped:
        rule = acl[name]
        banks = [(b, False) for b in rule.get("banks") or []]
        banks += [(p + "[A-Za-z0-9_-]+", True) for p in rule.get("temp_prefixes") or []]
        for bank, deletable in banks:
            lines += [(f"^{name} {ops(bank, deletable)}", 1),
                      (rf"^{name} [A-Z]+ /mcp/{bank}(/|\?|$)", 1)]
    return lines


def api_env(v):
    """Окружение API: база + общая LLM + переопределения по операциям + extra."""
    emb, rr = v["embeddings_onnx"], v["reranker_onnx"]
    env = {
        "HINDSIGHT_API_HOST": "0.0.0.0",
        "HINDSIGHT_API_PORT": "8888",
        "HINDSIGHT_API_TENANT_EXTENSION": "hindsight_api.extensions.builtin.tenant:ApiKeyTenantExtension",
        "HINDSIGHT_API_LLM_PROVIDER": v["llm_provider"],
        "HINDSIGHT_API_LLM_MODEL": v["llm_model"],
        "HINDSIGHT_API_LLM_MAX_CONCURRENT": v["llm_max_concurrent"],
        "HINDSIGHT_API_EMBEDDINGS_PROVIDER": "onnx",
        "HINDSIGHT_API_EMBEDDINGS_ONNX_MODEL_PATH": emb["model_path"],
        "HINDSIGHT_API_EMBEDDINGS_ONNX_TOKENIZER_NAME_OR_PATH": emb["tokenizer_path"],
        "HINDSIGHT_API_EMBEDDINGS_ONNX_DIMENSIONS": emb["dimensions"],
        "HINDSIGHT_API_EMBEDDINGS_ONNX_POOLING": emb["pooling"],
        "HINDSIGHT_API_EMBEDDINGS_ONNX_BATCH_SIZE": emb["batch_size"],
        # Пустые префиксы выставляются явно: пустая переменная отключает дефолтные
        # "query: "/"passage: " Hindsight (os.getenv(name, default) вернёт "").
        "HINDSIGHT_API_EMBEDDINGS_ONNX_QUERY_PREFIX": emb["query_prefix"],
        "HINDSIGHT_API_EMBEDDINGS_ONNX_PASSAGE_PREFIX": emb["passage_prefix"],
        "HINDSIGHT_API_RERANKER_PROVIDER": "onnx",
        "HINDSIGHT_API_RERANKER_ONNX_MODEL_PATH": rr["model_path"],
        "HINDSIGHT_API_RERANKER_ONNX_TOKENIZER_NAME_OR_PATH": rr["tokenizer_path"],
        "HINDSIGHT_API_RERANKER_ONNX_THREADS": rr["threads"],
        "HINDSIGHT_API_RERANKER_ONNX_BATCH_SIZE": rr["batch_size"],
        "HINDSIGHT_API_RERANKER_MAX_CANDIDATES": rr["max_candidates"],
        "HINDSIGHT_API_MODEL_INIT_TIMEOUT": 300,
        "HINDSIGHT_API_TEXT_SEARCH_EXTENSION_NATIVE_LANGUAGE": "simple",
        "HINDSIGHT_API_ENABLE_KB": "false",
        "HINDSIGHT_API_ENABLE_FILE_UPLOAD_API": "false",
        "HINDSIGHT_API_DB_POOL_MIN_SIZE": 2,
        "HINDSIGHT_API_DB_POOL_MAX_SIZE": 20,
        "HINDSIGHT_API_WORKER_ID": v["worker_id"],
        "HINDSIGHT_API_OPERATION_RETENTION_DAYS": 30,
        "HINDSIGHT_API_MENTAL_MODEL_MIN_REFRESH_INTERVAL_SECONDS": v["mm_min_refresh_interval"],
        "HINDSIGHT_API_LLM_TRACE_MAX_CHARS": 4000,
        "HINDSIGHT_API_LOG_FORMAT": "json",
        "HF_HUB_OFFLINE": "1",
        "OMP_NUM_THREADS": 2,
    }
    if v.get("llm_base_url"):
        env["HINDSIGHT_API_LLM_BASE_URL"] = v["llm_base_url"]
    if v.get("llm_reasoning_effort"):
        env["HINDSIGHT_API_LLM_REASONING_EFFORT"] = v["llm_reasoning_effort"]
    # Пустое поле операции не выставляется: операция наследует общее значение.
    for op, fields in (v.get("llm_ops") or {}).items():
        for field, value in (fields or {}).items():
            if str(value) != "":
                env[f"HINDSIGHT_API_{op.upper()}_LLM_{field.upper()}"] = str(value)
    if v.get("mcp_enabled_tools"):
        env["HINDSIGHT_API_MCP_ENABLED_TOOLS"] = ",".join(v["mcp_enabled_tools"])
    env.update(v.get("api_extra_env") or {})
    return env


def secret_sets(v):
    """Наборы Secret: у каждого своя контрольная сумма — смена ключа перезапускает
    только поды, которые его читают."""
    api = {
        "HINDSIGHT_API_DATABASE_URL": "postgresql://{}:{}@hindsight-postgres:5432/{}".format(
            v["postgres_user"], quote(v["db_password"], safe=""), v["postgres_db"]),
        "HINDSIGHT_API_TENANT_API_KEY": v["tenant_api_key"],
    }
    if v.get("llm_api_key"):
        api["HINDSIGHT_API_LLM_API_KEY"] = v["llm_api_key"]
    api.update(v.get("llm_secret_env") or {})
    clients = "".join(f'"Bearer {token}" "{name}";\n'
                      for name, token in sorted(v["client_tokens"].items()))
    return {
        "hindsight-postgres": {
            "POSTGRES_PASSWORD": v["postgres_superuser_password"],
            "HINDSIGHT_DB_PASSWORD": v["db_password"],
        },
        "hindsight-api": api,
        "hindsight-cp": {
            "HINDSIGHT_CP_DATAPLANE_API_KEY": v["tenant_api_key"],
            "HINDSIGHT_CP_ACCESS_KEY": v["cp_access_key"],
        },
        # Файлы для nginx edge: карта токенов (include внутри map), подмена
        # Authorization на общий ключ, htpasswd UI.
        "hindsight-edge": {
            "clients.map": clients,
            "upstream-auth.conf": f'proxy_set_header Authorization "Bearer {v["tenant_api_key"]}";\n',
            "htpasswd": v["ui_htpasswd"] + "\n",
        },
    }


def combine(a, *others):
    out = dict(a)
    for o in others:
        out.update(o)
    return out


def environment(searchpath):
    env = jinja2.Environment(loader=jinja2.FileSystemLoader(str(searchpath)), trim_blocks=True,
                             lstrip_blocks=True, keep_trailing_newline=True,
                             undefined=jinja2.StrictUndefined)
    env.filters.update(
        to_json=lambda x: json.dumps(x, ensure_ascii=False),
        combine=combine,
        hash=lambda s, algo="sha256": hashlib.new(algo, s.encode()).hexdigest(),
        quote=lambda s: shlex.quote(str(s)),
    )
    return env


def write(path, text, mode):
    path.parent.mkdir(parents=True, exist_ok=True)
    fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, mode)
    with os.fdopen(fd, "w") as fh:
        fh.write(text)
    os.chmod(path, mode)


def render(args):
    v = load_config(args.config, args.local)
    secrets = json.loads(Path(args.secrets).read_text())
    facts = json.loads(Path(args.facts).read_text())
    v.update(secrets)
    v.update(facts)
    merge_private(v)
    validate(v)

    v["generated_by"] = GENERATED_BY
    v["api_env"] = api_env(v)
    v["secret_sets"] = secret_sets(v)
    v["edge_acl"] = edge_acl(v)
    v["secret_checksums"] = {name: hashlib.sha256(json.dumps(data, sort_keys=True).encode()).hexdigest()
                             for name, data in v["secret_sets"].items()}
    v["backup_s3_prefix"] = f'{v["host"]}/'

    out = Path(args.out)
    out.mkdir(parents=True, exist_ok=True)
    os.chmod(out, 0o700)
    k8s, host = environment(REPO / "k8s"), environment(REPO / "host")
    plan = []
    manifests = v["k3s_manifests_dir"]
    # Порядок применения: неймспейс и классы → секреты → поды.
    for name, src, dest in (("base", "base.yaml.j2", "hindsight-base.yaml"),
                            ("secrets", "secrets.yaml.j2", "hindsight-secrets.yaml"),
                            ("workloads", "hindsight.yaml.j2", "hindsight.yaml")):
        write(out / "manifests" / dest, k8s.get_template(src).render(v), 0o600)
        plan.append((name, f"manifests/{dest}", f"{manifests}/{dest}", "0600"))
    if v["backup_enabled"]:
        files = [("backup-script", "hindsight-backup.sh", "/usr/local/bin/hindsight-backup.sh", "0755"),
                 ("backup-unit", "hindsight-backup.service", "/etc/systemd/system/hindsight-backup.service", "0644"),
                 ("backup-unit", "hindsight-backup.timer", "/etc/systemd/system/hindsight-backup.timer", "0644")]
        if v["backup_offsite_enabled"]:
            files.append(("backup-env", "hindsight-backup.env", "/etc/hindsight-backup.env", "0600"))
        for kind, name, dest, mode in files:
            write(out / "host" / name, host.get_template(name + ".j2").render(v), int(mode, 8))
            plan.append((kind, f"host/{name}", dest, mode))
    write(out / "plan.tsv", "".join("\t".join(p) + "\n" for p in plan), 0o600)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--config", default=str(DEPLOY / "config.yaml"))
    ap.add_argument("--local", default=str(DEPLOY / "local.yaml"))
    sub = ap.add_subparsers(dest="cmd", required=True)
    get = sub.add_parser("get")
    get.add_argument("key")
    r = sub.add_parser("render")
    r.add_argument("--secrets", required=True)
    r.add_argument("--facts", required=True)
    r.add_argument("--out", required=True)
    args = ap.parse_args()
    if args.cmd == "get":
        value = load_config(args.config, args.local)[args.key]
        print(json.dumps(value) if isinstance(value, (dict, list, bool)) else value)
    else:
        render(args)


if __name__ == "__main__":
    main()
