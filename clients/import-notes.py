#!/usr/bin/env python3
"""Файловая память Claude Code → банк gistrec (docs/clients.md#файловая-память).

  op read 'op://Agent Access/hindsight-clients/agent' | clients/import-notes.py [--apply] [DIR…]

Без DIR берутся каталоги, где банк подключён: memory.backend: hindsight в
DIR/.omp/config.yml (~/Projects на глубине 1–2) или MCP hindsight-gistrec в
~/.claude.json. Каталоги внутри UNTRUSTED и из UNTRUSTED_FILE отвергаются. Worktree сводятся к
основному checkout: его <slug> и его retainContext.

Заметка ~/.claude/projects/<slug>/memory/<file>.md (кроме MEMORY.md) становится
документом claude-memory:<slug>:<file> с update_mode replace, timestamp = mtime
файла и metadata.sha256 = sha256 текста. По умолчанию только чтение и отчёт:

  same     документ с этим ID и тем же sha256 уже есть, запись не нужна
  changed  документ с этим ID есть, текст другой: --apply заменит его
  legacy   документ с другим ID и тем же текстом (пробелы не считаются) уже
           есть: заметку импортировали раньше, --apply её не пишет
  new      --apply создаст документ

Документы скрипт не удаляет и не меняет чужие: пишет только claude-memory:*.
Повторный --apply пишет только изменившиеся заметки. В отчёт (--report, JSON)
попадают статусы, ID и похожие документы без стабильного ID (доля общих
5-словных фрагментов от 0.5): это кандидаты в дубли для ручного разбора.

Токен читается одной строкой из stdin, не из аргументов и окружения, и нигде
не печатается. Без токена в stdin (терминал) скрипт сразу выходит.
"""
import argparse
import concurrent.futures
import datetime as dt
import glob
import hashlib
import json
import os
import re
import subprocess
import sys
import time
import urllib.error
import urllib.parse
import urllib.request

URL = "https://hindsight.gistrec.cloud"
BANK = "gistrec"
HOME = os.path.expanduser("~")
PROJECTS = os.path.join(HOME, "Projects")
CLAUDE_DIR = os.path.join(HOME, ".claude")
CLAUDE_JSON = os.path.join(HOME, ".claude.json")
UNTRUSTED = [os.path.join(PROJECTS, "bug-hunt")]
UNTRUSTED_FILE = os.path.join(HOME, ".config", "hindsight", "untrusted")
PREFIX = "claude-memory:"
# Транскрипты сессий, а не импортированные заметки: omp пишет сессию документом
# с ID сессии (UUID, иногда с -<ms>), плагин Claude Code — conversation:<id>.
SESSION_ID = re.compile(r"^([0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}(-\d+)?|conversation:.*)$")
# Edge отвергает путь с %-кодами (deploy/render.py), поэтому документ читается
# по ID, только если тот целиком из допустимых в пути символов.
PATH_SAFE = re.compile(r"^[A-Za-z0-9._~:@!$&'()*+,;=-]+$")
BATCH_BYTES = 48_000
IN_FLIGHT = 3


def die(msg):
    sys.exit(f"import-notes.py: {msg}")


def real(path):
    return os.path.realpath(os.path.expanduser(path))


def main_root(d):
    """Корень основного checkout (первая запись git worktree list), вне git — сам d."""
    try:
        out = subprocess.run(["git", "-C", d, "worktree", "list", "--porcelain"],
                             capture_output=True, text=True, check=True).stdout
    except (subprocess.CalledProcessError, FileNotFoundError):
        return d
    return real(out.split("\n", 1)[0].removeprefix("worktree ")) if out.startswith("worktree ") else d


def slug(path):
    return re.sub(r"[^A-Za-z0-9]", "-", path)


def enabled_dirs():
    found = set()
    for f in glob.glob(os.path.join(PROJECTS, "*", ".omp", "config.yml")) + \
            glob.glob(os.path.join(PROJECTS, "*", "*", ".omp", "config.yml")):
        if (omp_config(os.path.dirname(os.path.dirname(f))).get("memory") or {}).get("backend") == "hindsight":
            found.add(real(os.path.dirname(os.path.dirname(f))))
    if os.path.exists(CLAUDE_JSON):
        with open(CLAUDE_JSON) as f:
            for d, proj in (json.load(f).get("projects") or {}).items():
                if "hindsight-gistrec" in ((proj or {}).get("mcpServers") or {}):
                    found.add(real(d))
    return sorted(d for d in found if os.path.isdir(d) and not untrusted(d))


def untrusted(d):
    """Недоверенная зона, в которой лежит d, или None."""
    try:
        with open(UNTRUSTED_FILE) as f:
            private = [line for line in f.read().splitlines() if line]
    except OSError:
        die(f"нет {UNTRUSTED_FILE} (недоверенные каталоги, может быть пустым)")
    for u in UNTRUSTED + private:
        u = real(u)
        if d == u or d.startswith(u + os.sep):
            return u
    return None


def omp_config(d):
    import yaml  # PyYAML, как clients/omp.sh
    p = os.path.join(d, ".omp", "config.yml")
    if not os.path.exists(p):
        return {}
    with open(p) as f:
        cfg = yaml.safe_load(f)
    return cfg if isinstance(cfg, dict) else {}


def context_for(root):
    ctx = (omp_config(root).get("hindsight") or {}).get("retainContext")
    if ctx:
        return ctx
    rel = os.path.relpath(root, PROJECTS)
    return "omp: " + (os.path.basename(root) if rel.startswith("..") else rel).lower()


def roots(dirs):
    """slug → (корень, context) без повторов: worktree дают корень основного checkout."""
    out = {}
    for d in dirs:
        d = real(d)
        if not os.path.isdir(d):
            die(f"нет каталога {d}")
        if untrusted(d):
            die(f"{d} внутри недоверенной зоны {untrusted(d)}")
        r = main_root(d)
        out.setdefault(slug(r), (r, context_for(r)))
    return out


def norm(text):
    return " ".join(text.split())


def shingles(text, n=5):
    w = norm(text).lower().split()
    return {" ".join(w[i:i + n]) for i in range(max(len(w) - n + 1, 1))}


def notes(roots_by_slug):
    out = []
    for s, (root, ctx) in sorted(roots_by_slug.items()):
        for path in sorted(glob.glob(os.path.join(CLAUDE_DIR, "projects", s, "memory", "*.md"))):
            name = os.path.basename(path)
            if name == "MEMORY.md":
                continue
            with open(path, encoding="utf-8") as f:
                text = f.read()
            if not text.strip():
                continue
            mtime = dt.datetime.fromtimestamp(os.path.getmtime(path), dt.timezone.utc)
            out.append({
                "id": f"{PREFIX}{s}:{name}", "path": path, "root": root, "text": text,
                "sha256": hashlib.sha256(text.encode()).hexdigest(),
                "context": f"{ctx}: заметка файловой памяти агента {name}, "
                           f"обновлена {mtime.date().isoformat()}",
                "timestamp": mtime.isoformat(),
            })
    return out


class Bank:
    def __init__(self, url, token):
        self.base = f"{url.rstrip('/')}/v1/default/banks/{BANK}"
        self.token = token

    def call(self, method, path, body=None, query=None):
        url = self.base + path + ("?" + urllib.parse.urlencode(query) if query else "")
        data = json.dumps(body).encode() if body is not None else None
        req = urllib.request.Request(url, data, method=method, headers={
            "Authorization": f"Bearer {self.token}", "Content-Type": "application/json"})
        for attempt in range(4):
            try:
                with urllib.request.urlopen(req, timeout=120) as r:
                    return json.loads(r.read() or b"null")
            except urllib.error.HTTPError as e:
                if e.code in (429, 502, 503, 504) and attempt < 3:
                    time.sleep(5 * (attempt + 1))
                    continue
                die(f"{method} {path}: HTTP {e.code} {e.read()[:300].decode(errors='replace')}")
            except OSError as e:
                if attempt < 3:
                    time.sleep(5 * (attempt + 1))
                    continue
                die(f"{method} {path}: {type(e).__name__}")

    def documents(self):
        docs, offset, cursor = {}, 0, None
        while True:
            q = {"limit": 1000}
            q.update({"cursor": cursor} if cursor else {"offset": offset})
            page = self.call("GET", "/documents", query=q)
            items = page.get("items") or []
            for it in items:
                docs[it["id"]] = it
            cursor = page.get("next_cursor")
            offset += len(items)
            if not items or (not cursor and offset >= page.get("total", 0)):
                return docs

    def text(self, doc_id):
        return (self.call("GET", "/documents/" + doc_id) or {}).get("original_text") or ""

    def wait(self, op_id):
        if not PATH_SAFE.match(op_id):
            die(f"ID операции с недопустимыми в пути символами: {op_id!r}")
        while True:
            st = self.call("GET", "/operations/" + op_id)
            if st.get("status") in ("completed", "failed", "cancelled"):
                return st
            time.sleep(5)


def plan(bank, all_notes):
    docs = bank.documents()
    others = [i for i in docs if not i.startswith(PREFIX) and not SESSION_ID.match(i)]
    candidates = [i for i in others if PATH_SAFE.match(i) and ".." not in i]
    unreadable = sorted(set(others) - set(candidates))
    with concurrent.futures.ThreadPoolExecutor(8) as ex:
        texts = dict(zip(candidates, ex.map(bank.text, candidates)))
    by_text = {}
    for i, t in texts.items():
        by_text.setdefault(norm(t), []).append(i)
    sh = {i: shingles(t) for i, t in texts.items() if t.strip()}
    for n in all_notes:
        doc = docs.get(n["id"])
        if doc:
            n["status"] = "same" if (doc.get("document_metadata") or {}).get("sha256") == n["sha256"] else "changed"
        elif by_text.get(norm(n["text"])):
            n["status"], n["legacy"] = "legacy", by_text[norm(n["text"])]
        else:
            n["status"] = "new"
        mine = shingles(n["text"])
        n["similar"] = sorted(
            ({"id": i, "share": round(len(s & mine) / len(s), 2)} for i, s in sh.items()
             if len(s & mine) / len(s) >= 0.5 and i not in n.get("legacy", [])),
            key=lambda x: -x["share"])[:5]
    return len(docs), len(candidates), unreadable


def batches(items):
    batch, size = [], 0
    for n in items:
        b = len(n["text"].encode())
        if batch and size + b > BATCH_BYTES:
            yield batch
            batch, size = [], 0
        batch.append(n)
        size += b
    if batch:
        yield batch


def apply(bank, todo):
    def one(batch):
        body = {"async": True, "items": [{
            "content": n["text"], "context": n["context"], "timestamp": n["timestamp"],
            "document_id": n["id"], "update_mode": "replace",
            "metadata": {"source": "claude-memory", "sha256": n["sha256"],
                         "path": os.path.relpath(n["path"], CLAUDE_DIR)},
        } for n in batch]}
        op = (bank.call("POST", "/memories", body) or {}).get("operation_id")
        st = bank.wait(op) if op else {"status": "completed"}
        for n in batch:
            n["result"] = st.get("status")
            if st.get("error_message"):
                n["error"] = st["error_message"][:300]
        print(f"    {st.get('status')}: {len(batch)} заметок, {sum(len(n['text']) for n in batch)} символов", flush=True)

    with concurrent.futures.ThreadPoolExecutor(IN_FLIGHT) as ex:
        list(ex.map(one, list(batches(todo))))
    after = bank.documents()
    for n in todo:
        doc = after.get(n["id"])
        if n.get("result") == "completed" and not (doc and (doc.get("document_metadata") or {}).get("sha256") == n["sha256"]):
            n["result"], n["error"] = "missing", "после записи документа с этим sha256 нет"
    return [n for n in todo if n.get("result") != "completed"]


def main():
    ap = argparse.ArgumentParser(description=__doc__.split("\n", 1)[0],
                                 formatter_class=argparse.RawDescriptionHelpFormatter,
                                 epilog=__doc__.split("\n", 2)[2])
    ap.add_argument("dirs", nargs="*", metavar="DIR")
    ap.add_argument("--apply", action="store_true", help="записать new и changed")
    ap.add_argument("--report", help="JSON-отчёт (по умолчанию /tmp/import-notes-<время>.json)")
    ap.add_argument("--url", default=URL, help=argparse.SUPPRESS)
    a = ap.parse_args()
    if sys.stdin.isatty():
        die("токен читается из stdin: op read '<ссылка>' | clients/import-notes.py …")
    token = sys.stdin.readline().strip()
    if not token:
        die("в stdin нет токена")

    by_slug = roots(a.dirs or enabled_dirs())
    all_notes = notes(by_slug)
    bank = Bank(a.url, token)
    total, cand, unreadable = plan(bank, all_notes)
    count = {}
    for n in all_notes:
        count[n["status"]] = count.get(n["status"], 0) + 1
    print(f"==> {BANK}: документов {total}, без стабильного ID и не сессий {cand}")
    print(f"    каталогов {len(by_slug)}, заметок {len(all_notes)}: "
          + ", ".join(f"{k} {v}" for k, v in sorted(count.items())))
    print(f"    похожи на документы без стабильного ID: {sum(1 for n in all_notes if n['similar'])}")
    if unreadable:
        print(f"    не сверены (ID нельзя передать в пути без %-кодов): {len(unreadable)}")

    failed = []
    if a.apply:
        todo = [n for n in all_notes if n["status"] in ("new", "changed")]
        print(f"==> запись: {len(todo)} заметок")
        failed = apply(bank, todo) if todo else []

    report = a.report or f"/tmp/import-notes-{dt.datetime.now().strftime('%Y%m%d-%H%M%S')}.json"
    with open(report, "w") as f:
        json.dump({"notes": [{k: v for k, v in n.items() if k != "text"} for n in all_notes],
                   "unreadable_documents": unreadable}, f, ensure_ascii=False, indent=1)
    print(f"    отчёт: {report}")
    if failed:
        die(f"не записано {len(failed)} заметок, см. result/error в отчёте")


if __name__ == "__main__":
    main()
