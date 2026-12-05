#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.9"
# dependencies = ["tiktoken>=0.8"]
# ///
"""Бенчмарк self-hosted Hindsight: холодный старт, retain, recall, reflect, ресурсы.

Запуск: `uv run bench/bench.py` (с tiktoken для подсчёта токенов) или
`python3 bench/bench.py` (stdlib, токены по эвристике). Подробности — bench/README.md.

Токен клиента `agent` читается из 1Password скриптом пользователя через
subprocess, хранится только в памяти процесса и уходит в заголовок
Authorization. В вывод, файлы и argv дочерних процессов он не попадает.
"""
from __future__ import annotations

import argparse
import concurrent.futures
import http.client
import json
import os
import random
import re
import shlex
import ssl
import statistics
import subprocess
import sys
import threading
import time
import urllib.parse
import urllib.request
import uuid
from datetime import datetime, timezone
from pathlib import Path

HERE = Path(__file__).resolve().parent
CACHE = HERE / ".cache"
RESULTS = HERE / "results"

DEFAULT_API = "https://hindsight.gistrec.cloud"
DEFAULT_SECRET_HELPER = "~/Projects/agent-guard/agent-access/agent-secret"
DEFAULT_SECRET_REF = "op://Agent Access/hindsight-clients/agent"
USER_AGENT = "hindsight-bench/1.0 (https://github.com/gistrec-cloud/hindsight)"

# Цены claude-haiku-5-5, $ за 1M токенов: platform.claude.com/docs/en/about-claude/pricing,
# строка «Claude Haiku 5.5 (for prompts up to 100,000 tokens)», прочитано 2026-12-05.
HAIKU_PRICE = {"input": 0.10, "output": 0.50, "cache_read": 0.01, "cache_write": 0.125}

# Прогноз для --dry-run: LLM-токены на 1k исходных (retain-извлечение + consolidation)
# и на один reflect. Взято из бенчмарка Hindsight (benchmarks.hindsight.ai, 1.2.0):
# у gpt-6-luna retain ~4.3k/1.3k и consolidation ~15k/1.8k на 1k источника; у Haiku 5.5
# объём на ~60% больше. Reflect Haiku: ~56k входа и ~1k выхода на вызов. Без кэша.
FORECAST_IN_PER_1K = 31_000
FORECAST_OUT_PER_1K = 5_000
FORECAST_REFLECT_IN = 56_000
FORECAST_REFLECT_OUT = 1_000

# Публичные статьи Википедии без персональных данных: география, природа, техника.
# Темы RU и EN разные, чтобы кросс-языковой запрос находил только «чужой» язык.
TOPICS = {
    "ru": [
        "Байкал", "Волга", "Камчатка", "Транссибирская магистраль", "Эрмитаж", "Кижи",
        "Московский метрополитен", "Северный Ледовитый океан", "Тайга", "Енисей",
        "Уральские горы", "Сахалин", "Кольский полуостров", "Байкало-Амурская магистраль",
        "Ладожское озеро", "Многолетняя мерзлота", "Чёрное море", "Онежское озеро",
        "Алтай", "Каспийское море", "Обь", "Лена (река)", "Кавказ", "Таймыр (полуостров)",
    ],
    "en": [
        "Amazon River", "Great Barrier Reef", "Panama Canal", "Sahara", "Mount Everest",
        "Plate tectonics", "Yellowstone National Park", "Hubble Space Telescope",
        "Large Hadron Collider", "Golden Gate Bridge", "Rhine", "Iceland", "Antarctica",
        "Monsoon", "Mangrove", "Tornado", "Glacier", "Danube", "Great Lakes",
        "Suez Canal", "Grand Canyon", "Mississippi River", "Andes", "Coral reef",
    ],
}
SKIP_SECTIONS = {
    "ru": {"примечания", "литература", "ссылки", "см. также", "источники", "галерея"},
    "en": {"references", "external links", "see also", "further reading", "notes",
           "bibliography", "sources", "citations", "gallery"},
}
OTHER = {"ru": "en", "en": "ru"}

CHUNK_TOKENS = 500
ARTICLE_TOKENS = 6_000  # не больше с одной статьи: больше тем, разнообразнее запросы
PORTIONS = (1_000, 10_000, 100_000)
MIN_CORPUS_TOKENS = 115_000


# ── токены ────────────────────────────────────────────────────────────────────

class Tokenizer:
    """o200k_base через tiktoken, если он есть, иначе эвристика.

    Эвристика откалибрована по o200k_base на этом корпусе (bench/README.md):
    кириллица ≈ 2.8 символа на токен, остальное ≈ 3.9 символа, пробелы не считаются.
    Расхождение с tiktoken на корпусе — в пределах нескольких процентов.
    """

    def __init__(self):
        self.enc = None
        try:
            os.environ.setdefault("TIKTOKEN_CACHE_DIR", str(CACHE / "tiktoken"))
            import tiktoken  # noqa: PLC0415

            self.enc = tiktoken.get_encoding("o200k_base")
            self.method = "tiktoken o200k_base"
        except Exception:  # нет пакета или нет сети для словаря
            self.method = "эвристика: кириллица/2.8 + прочие непробельные/3.9"

    def count(self, text: str) -> int:
        if self.enc is not None:
            return len(self.enc.encode(text, disallowed_special=()))
        cyr = len(re.findall(r"[\u0400-\u04FF]", text))
        other = len(re.findall(r"\S", text)) - cyr
        return max(1, round(cyr / 2.8 + other / 3.9))


# ── корпус ────────────────────────────────────────────────────────────────────

def wiki_fetch(lang: str, title: str) -> dict:
    """Полный текст статьи и межъязыковая ссылка; кэш в bench/.cache/wiki/."""
    safe = re.sub(r"[^\w.-]+", "_", title)
    path = CACHE / "wiki" / f"{lang}-{safe}.json"
    if path.exists():
        return json.loads(path.read_text(encoding="utf-8"))
    params = {
        "action": "query", "format": "json", "formatversion": "2", "redirects": "1",
        "prop": "extracts|langlinks", "explaintext": "1", "exsectionformat": "wiki",
        "lllang": OTHER[lang], "titles": title,
    }
    url = f"https://{lang}.wikipedia.org/w/api.php?" + urllib.parse.urlencode(params)
    req = urllib.request.Request(url, headers={"User-Agent": USER_AGENT})
    with urllib.request.urlopen(req, timeout=60) as resp:
        data = json.load(resp)
    page = data["query"]["pages"][0]
    if page.get("missing"):
        raise RuntimeError(f"нет статьи {lang}:{title}")
    links = page.get("langlinks") or []
    art = {
        "lang": lang, "title": page["title"], "pageid": page["pageid"],
        "alt_title": links[0]["title"] if links else None,
        "text": page.get("extract") or "",
    }
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(art, ensure_ascii=False), encoding="utf-8")
    time.sleep(0.2)
    return art


def split_article(art: dict, tok: Tokenizer) -> list[dict]:
    """Абзацы по разделам → чанки ~CHUNK_TOKENS токенов, служебные разделы выкинуты."""
    lang = art["lang"]
    chunks, section, buf, buf_tokens = [], None, [], 0

    def flush():
        nonlocal buf, buf_tokens
        if buf:
            n = len(chunks)
            chunks.append({
                "lang": lang, "title": art["title"], "alt_title": art["alt_title"],
                "section": section, "text": "\n\n".join(buf), "tokens": buf_tokens,
                "doc_id": f"wiki-{lang}-{art['pageid']}-{n:03d}",
                "doc_prefix": f"wiki-{lang}-{art['pageid']}-",
            })
        buf, buf_tokens = [], 0

    skip = False
    for para in re.split(r"\n\s*\n|\n(?==)", art["text"]):
        para = para.strip()
        if not para:
            continue
        m = re.match(r"^(=+)\s*(.+?)\s*\1$", para)
        if m:
            flush()
            if len(m.group(1)) == 2:  # раздел верхнего уровня
                section = m.group(2)
                skip = section.lower() in SKIP_SECTIONS[lang]
            continue
        if skip or len(para) < 80:
            continue
        for piece in split_long(para, tok):
            n = tok.count(piece)
            if buf and buf_tokens + n > CHUNK_TOKENS:
                flush()
            buf.append(piece)
            buf_tokens += n
        if sum(c["tokens"] for c in chunks) + buf_tokens >= ARTICLE_TOKENS:
            break
    flush()
    return chunks


def split_long(para: str, tok: Tokenizer) -> list[str]:
    """Абзац длиннее CHUNK_TOKENS режется по предложениям."""
    if tok.count(para) <= CHUNK_TOKENS:
        return [para]
    pieces, cur = [], ""
    for sent in re.split(r"(?<=[.!?])\s+", para):
        if cur and tok.count(cur + " " + sent) > CHUNK_TOKENS:
            pieces.append(cur)
            cur = sent
        else:
            cur = f"{cur} {sent}".strip()
    if cur:
        pieces.append(cur)
    return pieces


def build_corpus(tok: Tokenizer, per_lang: int) -> dict[str, list[dict]]:
    pool = {}
    for lang, titles in TOPICS.items():
        chunks = []
        for title in titles:
            if sum(c["tokens"] for c in chunks) >= per_lang:
                break
            chunks.extend(split_article(wiki_fetch(lang, title), tok))
        total = sum(c["tokens"] for c in chunks)
        if total < per_lang:
            sys.exit(f"корпус {lang}: {total} токенов < {per_lang}; добавьте темы в TOPICS")
        pool[lang] = chunks
    return pool


def take_portions(pool: dict[str, list[dict]], sizes) -> list[list[dict]]:
    """Порции нужного размера, пополам RU и EN; чанки из разных статей вперемешку."""
    rng = random.Random(42)
    queues = {}
    for lang, chunks in pool.items():
        by_title: dict[str, list[dict]] = {}
        for c in chunks:
            by_title.setdefault(c["title"], []).append(c)
        order = []
        while any(by_title.values()):  # по чанку из каждой статьи по кругу
            for title in list(by_title):
                if by_title[title]:
                    order.append(by_title[title].pop(0))
        queues[lang] = order
    portions = []
    for size in sizes:
        portion = []
        for lang in ("ru", "en"):
            need = size / 2
            while need > CHUNK_TOKENS / 10:
                q = queues[lang]
                if not q:
                    sys.exit(f"корпус {lang} закончился на порции {size}")
                # хвост порции — чанк, ближайший к остатку, чтобы размер был близок к заданному
                i = 0 if need >= CHUNK_TOKENS else min(range(min(len(q), 60)), key=lambda j: abs(q[j]["tokens"] - need))
                c = q.pop(i)
                portion.append(c)
                need -= c["tokens"]
        rng.shuffle(portion)
        portions.append(portion)
    return portions


def steps(portion: list[dict], limit: int) -> list[list[dict]]:
    """Чанки порции подряд, шагами не больше limit исходных токенов (минимум чанк на шаг)."""
    out, cur, n = [], [], 0
    for c in portion:
        if cur and n + c["tokens"] > limit:
            out.append(cur)
            cur, n = [], 0
        cur.append(c)
        n += c["tokens"]
    if cur:
        out.append(cur)
    return out


def make_queries(ingested: list[dict], n: int) -> list[dict]:
    """Вопросы по загруженным чанкам: ~35% RU, ~35% EN, ~30% кросс-языковые."""
    rng = random.Random(7)
    ru = [c for c in ingested if c["lang"] == "ru" and c["section"]]
    en = [c for c in ingested if c["lang"] == "en" and c["section"]]
    cross_src = [c for c in ingested if c["alt_title"]]
    n_cross = round(n * 0.3)
    n_ru = (n - n_cross) // 2
    n_en = n - n_cross - n_ru
    qs = []
    for c in rng.sample(ru, min(n_ru, len(ru))):
        qs.append({"kind": "ru", "q": f"Что сказано про «{c['section']}» в статье «{c['title']}»?",
                   "doc_prefix": c["doc_prefix"]})
    for c in rng.sample(en, min(n_en, len(en))):
        qs.append({"kind": "en", "q": f"What does the article on {c['title']} say about {c['section'].lower()}?",
                   "doc_prefix": c["doc_prefix"]})
    for c in rng.sample(cross_src, min(n_cross, len(cross_src))):
        q = (f"What is known about {c['alt_title']}?" if c["lang"] == "ru"
             else f"Что известно о теме «{c['alt_title']}»?")
        qs.append({"kind": f"cross {OTHER[c['lang']]}→{c['lang']}", "q": q, "doc_prefix": c["doc_prefix"]})
    while len(qs) < n:  # мало разделов в маленьком корпусе — повторяем
        qs.append(dict(rng.choice(qs)))
    rng.shuffle(qs)
    return qs[:n]


# ── HTTP ──────────────────────────────────────────────────────────────────────

class ApiError(RuntimeError):
    pass


class Api:
    """HTTP/1.1 keep-alive, по соединению на поток. Токен — только в заголовке."""

    def __init__(self, base: str, token: str | None, cafile: str | None, timeout: float):
        u = urllib.parse.urlsplit(base.rstrip("/"))
        self.https = u.scheme == "https"
        self.host, self.port, self.prefix = u.hostname, u.port or (443 if self.https else 80), u.path
        self.ctx = ssl.create_default_context(cafile=cafile)
        self.timeout = timeout
        self._token = token
        self._local = threading.local()

    def _conn(self) -> http.client.HTTPSConnection:
        c = getattr(self._local, "conn", None)
        if c is None:
            if self.https:
                c = http.client.HTTPSConnection(self.host, self.port, context=self.ctx, timeout=self.timeout)
            else:  # только для локального прогона против мока или port-forward
                c = http.client.HTTPConnection(self.host, self.port, timeout=self.timeout)
            self._local.conn = c
        return c

    def request(self, method: str, path: str, body=None, timeout: float | None = None):
        headers = {"User-Agent": USER_AGENT, "Accept": "application/json"}
        if self._token:
            headers["Authorization"] = f"Bearer {self._token}"
        data = None
        if body is not None:
            data = json.dumps(body, ensure_ascii=False).encode()
            headers["Content-Type"] = "application/json"
        for attempt in (1, 2):
            conn = self._conn()
            reused = conn.sock is not None
            t = self.timeout if timeout is None else timeout
            conn.timeout = t
            if conn.sock:
                conn.sock.settimeout(t)
            try:
                conn.request(method, self.prefix + path, body=data, headers=headers)
                resp = conn.getresponse()
                raw = resp.read()
                break
            except (http.client.HTTPException, OSError) as e:
                conn.close()
                self._local.conn = None
                # Повтор только если сервер закрыл простаивавшее keep-alive-соединение:
                # запрос тогда до API не дошёл. Таймаут или обрыв нового соединения не
                # повторяем, чтобы не задвоить retain.
                stale = reused and isinstance(e, (http.client.RemoteDisconnected, BrokenPipeError,
                                                  ConnectionResetError))
                if attempt == 2 or not stale:
                    raise ApiError(f"{method} {path}: {type(e).__name__}: {e}") from None
        if resp.status >= 400:
            raise ApiError(f"{method} {path}: HTTP {resp.status}: {raw[:300].decode(errors='replace')}")
        return json.loads(raw) if raw else None

    def get(self, path, **kw):
        return self.request("GET", path, **kw)

    def post(self, path, body, **kw):
        return self.request("POST", path, body, **kw)


def read_token(helper: str, ref: str) -> str:
    """Токен из 1Password скриптом пользователя: stdout в память, ничего не печатаем."""
    exe = os.path.expanduser(helper)
    p = subprocess.run([exe, ref], capture_output=True, text=True, timeout=60)
    token = p.stdout.strip()
    if p.returncode != 0 or not token:
        sys.exit(f"не удалось прочитать токен ({os.path.basename(exe)}, код {p.returncode})")
    return token


# ── статистика LLM и стоимость ────────────────────────────────────────────────

ZERO = {"calls": 0, "errors": 0, "input": 0, "output": 0, "cached": 0}


def _sum_buckets(resp: dict) -> dict:
    s = dict(ZERO)
    for b in resp.get("buckets") or []:
        s["calls"] += b.get("total", 0)
        s["errors"] += (b.get("statuses") or {}).get("error", 0)
        t = b.get("tokens") or {}
        s["input"] += t.get("input", 0)
        s["output"] += t.get("output", 0)
        s["cached"] += t.get("cached", 0)
    return s


def llm_snapshot(api: Api, bank: str) -> dict:
    """Накопленные LLM-вызовы банка из GET /v1/default/banks/{bank}/llm-requests/stats.

    split_by=operation даёт имена операций (только суммарные токены), поэтому
    вход/выход по каждой операции — отдельным запросом с ?operation=.
    """
    base = f"/v1/default/banks/{bank}/llm-requests/stats?period=1d&call_type=llm"
    split = api.get(base + "&split_by=operation")
    total = _sum_buckets(split)
    names = sorted({k for b in split.get("buckets") or [] for k in (b.get("series") or {})})
    ops, rest = {}, dict(total)
    for name in names:
        if name == "unknown":
            continue
        s = _sum_buckets(api.get(base + "&operation=" + urllib.parse.quote(name)))
        ops[name] = s
        for k in rest:
            rest[k] -= s[k]
    if any(rest.values()):
        ops["(без операции)"] = rest
    return {"total": total, "ops": ops}


def snap_diff(a: dict, b: dict) -> dict:
    def d(x, y):
        return {k: y.get(k, 0) - x.get(k, 0) for k in ZERO}
    ops = {}
    for name in set(a["ops"]) | set(b["ops"]):
        diff = d(a["ops"].get(name, ZERO), b["ops"].get(name, ZERO))
        if any(diff.values()):
            ops[name] = diff
    return {"total": d(a["total"], b["total"]), "ops": ops}


def cost(t: dict, price: dict) -> float:
    """$ по токенам stats. В input Hindsight включает чтение и запись кэша; запись
    отдельно не видна и считается по цене обычного входа (занижение ≤25% на ней)."""
    fresh = t["input"] - t["cached"]
    return (fresh * price["input"] + t["cached"] * price["cache_read"] + t["output"] * price["output"]) / 1e6


class BudgetExceeded(RuntimeError):
    pass


# ── ресурсы подов ─────────────────────────────────────────────────────────────

class TopSampler(threading.Thread):
    """`kubectl top pods` раз в N секунд одной ssh-сессией; образец относится к текущей фазе."""

    def __init__(self, host: str, ns: str, interval: int):
        super().__init__(daemon=True)
        remote = (f"while :; do sudo -n k3s kubectl -n {shlex.quote(ns)} top pods --no-headers 2>&1; "
                  f"echo ---; sleep {int(interval)}; done")
        self.cmd = ["ssh", "-o", "BatchMode=yes", host, remote]
        self.phase = "idle"
        self.samples: list[tuple[str, str, int, int]] = []  # phase, pod, cpu m, mem Mi
        self.error = None
        self.proc = None

    def run(self):
        try:
            self.proc = subprocess.Popen(self.cmd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
            for line in self.proc.stdout:
                parts = line.split()
                if len(parts) >= 3 and parts[1].endswith("m") and parts[2].endswith(("Mi", "Gi", "Ki")):
                    mem = parts[2]
                    mi = int(mem[:-2]) * (1024 if mem.endswith("Gi") else 1) // (1024 if mem.endswith("Ki") else 1)
                    self.samples.append((self.phase, parts[0], int(parts[1][:-1]), mi))
                elif line.strip() and line.strip() != "---" and not self.samples:
                    self.error = line.strip()[:200]
        except Exception as e:  # ssh нет — фаза ресурсов будет пустой
            self.error = str(e)

    def stop(self):
        if self.proc and self.proc.poll() is None:
            self.proc.terminate()

    def table(self) -> list[list]:
        rows = []
        groups: dict[tuple[str, str], list] = {}
        for phase, pod, cpu, mem in self.samples:
            groups.setdefault((phase, re.sub(r"-[a-z0-9]{8,10}-[a-z0-9]{5}$", "", pod)), []).append((cpu, mem))
        for (phase, pod), vals in groups.items():
            cpus, mems = [v[0] for v in vals], [v[1] for v in vals]
            rows.append([phase, pod, len(vals), f"{statistics.mean(cpus):.0f}", max(cpus),
                         f"{statistics.mean(mems):.0f}", max(mems)])
        return rows


def ssh_json(host: str, remote: str) -> dict:
    p = subprocess.run(["ssh", "-o", "BatchMode=yes", host, remote], capture_output=True, text=True, timeout=60)
    if p.returncode != 0:
        raise RuntimeError(p.stderr.strip()[:200] or f"ssh код {p.returncode}")
    return json.loads(p.stdout)


def parse_ts(s: str) -> datetime:
    return datetime.strptime(s, "%Y-%m-%dT%H:%M:%SZ").replace(tzinfo=timezone.utc)


def cold_start(host: str, ns: str) -> list[list]:
    """Под API: создание → старт контейнера → Ready (по status пода)."""
    data = ssh_json(host, f"sudo -n k3s kubectl -n {shlex.quote(ns)} get pod "
                          "-l app.kubernetes.io/name=hindsight-api -o json")
    rows = []
    for pod in data.get("items", []):
        st = pod["status"]
        created = parse_ts(pod["metadata"]["creationTimestamp"])
        started = parse_ts(st["startTime"]) if st.get("startTime") else None
        ready = next((c for c in st.get("conditions", []) if c["type"] == "Ready"), None)
        cs = (st.get("containerStatuses") or [{}])[0]
        running = (cs.get("state") or {}).get("running", {}).get("startedAt")
        ready_at = parse_ts(ready["lastTransitionTime"]) if ready and ready["status"] == "True" else None
        rows.append([
            pod["metadata"]["name"], created.isoformat(timespec="seconds"),
            f"{(ready_at - created).total_seconds():.0f}" if ready_at else "не Ready",
            f"{(ready_at - started).total_seconds():.0f}" if ready_at and started else "—",
            f"{(ready_at - parse_ts(running)).total_seconds():.0f}" if ready_at and running else "—",
            cs.get("restartCount", "—"),
        ])
    return rows


# ── фазы ──────────────────────────────────────────────────────────────────────

def pct(values: list[float], p: int) -> float:
    if not values:
        return float("nan")
    if len(values) == 1:
        return values[0]
    return statistics.quantiles(values, n=100, method="inclusive")[p - 1]


def ms(x: float) -> str:
    return "—" if x != x else f"{x * 1000:.0f}"


def md_table(header: list[str], rows: list[list]) -> str:
    out = ["| " + " | ".join(header) + " |", "|" + "---|" * len(header)]
    out += ["| " + " | ".join(str(c) for c in r) + " |" for r in rows]
    return "\n".join(out)


class Bench:
    def __init__(self, args, api: Api, tok: Tokenizer, price: dict):
        self.a, self.api, self.tok, self.price = args, api, tok, price
        self.ts = datetime.now(timezone.utc).strftime("%Y%m%d-%H%M%S")
        self.bank = f"bench-{self.ts}"
        self.bp = f"/v1/default/banks/{self.bank}"
        self.sections: list[str] = []
        self.spent = 0.0
        self.retain_rows: list[list] = []
        self.op_rows: list[list] = []

    def retain_md(self) -> list[str]:
        if not self.retain_rows:
            return []
        return ["## 2. Retain", "",
                f"Исходные токены: {self.tok.method}. Порция уходит шагами не больше "
                f"{self.a.step_tokens:,} исходных токенов: шаг отправлен → очередь пуста → stats перестали "
                "меняться → бюджет. Следующий шаг идёт, только если потраченное плюс его прогноз "
                f"(большая из прогнозной и фактической цены) ×{self.a.gate_margin:g} укладывается в бюджет. "
                "«До пустой очереди» — сумма по шагам от отправки до пустой очереди (retain и "
                "consolidation), без ожидания stats; stats — разница до и после порции.", "",
                md_table(["исходных токенов", "документов", "отправка, с", "до пустой очереди, с",
                          "LLM-вызовов", "ошибок", "input", "из них cached", "output", "$",
                          "$ на 1k исходных", "failed ops (всего)"], self.retain_rows), "",
                "По операциям (`operation` в llm_requests: retain — извлечение фактов, consolidation — "
                "наблюдения):", "",
                md_table(["порция", "операция", "вызовов", "input", "cached", "output", "$"], self.op_rows)]

    # бюджет — по накопленной статистике банка
    def check_budget(self):
        snap = llm_snapshot(self.api, self.bank)
        self.spent = cost(snap["total"], self.price)
        if self.spent > self.a.budget:
            raise BudgetExceeded(f"оценка по stats ${self.spent:.3f} > бюджета ${self.a.budget:g}")
        return snap

    def gate(self, step: list[dict], done_src: int):
        """Шаг retain идёт, только если потраченное плюс его прогноз ×gate_margin
        укладывается в бюджет. Цена за исходный токен — большая из прогнозной и
        фактической по прошлым шагам (retain и consolidation вместе): запоздавшие
        или нулевые stats не должны превращать прогноз в ноль."""
        src = sum(c["tokens"] for c in step)
        per_token = cost({"input": FORECAST_IN_PER_1K / 1000, "output": FORECAST_OUT_PER_1K / 1000,
                          "cached": 0}, self.price)
        if done_src:
            per_token = max(per_token, (self.spent - self.retain_start_spent) / done_src)
        est = per_token * src * self.a.gate_margin
        if self.spent + est > self.a.budget:
            raise BudgetExceeded(f"потрачено ${self.spent:.3f}, прогноз шага {src:,} токенов ${est:.3f} "
                                 f"(×{self.a.gate_margin:g}) не укладывается в бюджет ${self.a.budget:g}")

    def ops_count(self, status: str) -> int:
        return self.api.get(f"{self.bp}/operations?status={status}&limit=1")["total"]

    def wait_idle(self) -> float:
        """Ждём, пока в очереди банка нет pending/processing (retain и consolidation)."""
        t0, idle, last_budget = time.perf_counter(), 0, 0.0
        while True:
            busy = self.ops_count("pending") + self.ops_count("processing")
            idle = idle + 1 if busy == 0 else 0
            if idle >= 3:
                return time.perf_counter() - t0
            if time.perf_counter() - last_budget > 15:
                self.check_budget()
                last_budget = time.perf_counter()
            if time.perf_counter() - t0 > self.a.op_timeout:
                raise RuntimeError(f"очередь не опустела за {self.a.op_timeout} с")
            time.sleep(3)

    def stable_snapshot(self) -> dict:
        """Строки llm_requests пишутся пачками: ждём, пока stats перестанут меняться."""
        prev = llm_snapshot(self.api, self.bank)
        for _ in range(12):
            time.sleep(5)
            cur = llm_snapshot(self.api, self.bank)
            if cur == prev:
                return cur
            prev = cur
        return prev

    def recall_once(self, q: dict) -> tuple[float, bool, bool]:
        t = time.perf_counter()
        try:
            r = self.api.post(f"{self.bp}/memories/recall",
                              {"query": q["q"], "budget": "mid", "max_tokens": 1024}, timeout=120)
        except ApiError:
            return time.perf_counter() - t, False, False
        dt = time.perf_counter() - t
        hit = any((x.get("document_id") or "").startswith(q["doc_prefix"])
                  for x in (r.get("results") or [])[:10]) if q.get("doc_prefix") else False
        return dt, True, hit

    def cancel_active(self):
        for status in ("pending", "processing"):
            try:
                ops = self.api.get(f"{self.bp}/operations?status={status}&limit=100")["operations"]
                for op in ops:
                    self.api.request("DELETE", f"{self.bp}/operations/{op['id']}")
            except ApiError:
                pass

    def run(self, portions: list[list[dict]], queries: list[dict], sampler: TopSampler | None):
        a, api = self.a, self.api
        info = api.get("/v1/version")
        self.sections.append(f"Сервер: `{a.api}`, Hindsight API {info.get('api_version')}. Банк: `{self.bank}`.")

        if sampler:
            sampler.phase = "idle"
            time.sleep(a.idle_seconds)

        # 1. холодный старт
        rows = []
        if not a.no_ssh:
            try:
                rows = cold_start(a.host, a.namespace)
            except Exception as e:
                self.sections.append(f"Холодный старт пода: нет данных ({e}).")
        api.request("PUT", self.bp, {})
        empty_lat = self.recall_once({"q": "Байкал", "doc_prefix": None})[0]
        rec = ["## 1. Холодный старт", ""]
        if rows:
            rec += [md_table(["под API", "создан (UTC)", "создан → Ready, с", "startTime → Ready, с",
                              "старт контейнера → Ready, с", "рестартов"], rows), ""]
        rec.append(f"Первый recall на пустом банке: {ms(empty_lat)} мс.")
        self.cold = rec

        # 2. retain порциями
        if sampler:
            sampler.phase = "retain"
        retain_rows, op_rows, fresh_lat = self.retain_rows, self.op_rows, None
        self.check_budget()
        self.retain_start_spent = self.spent
        retain_src = 0
        for portion in portions:
            src = sum(c["tokens"] for c in portion)
            before = self.stable_snapshot()
            submit = wall = 0.0
            for step in steps(portion, a.step_tokens):
                self.gate(step, retain_src)
                t0 = time.perf_counter()
                for i in range(0, len(step), 20):
                    items = [{
                        "content": c["text"], "document_id": c["doc_id"],
                        "context": f"Wikipedia ({c['lang']}): {c['title']} — {c['section'] or 'введение'}",
                        "tags": [f"lang:{c['lang']}", "bench"],
                        "metadata": {"source": "wikipedia", "title": c["title"]},
                    } for c in step[i:i + 20]]
                    # operation_id делает повтор той же пачки безопасным: сервер не создаст вторую операцию.
                    api.post(f"{self.bp}/memories",
                             {"items": items, "async": True, "operation_id": str(uuid.uuid4())}, timeout=120)
                submit += time.perf_counter() - t0
                self.wait_idle()
                wall += time.perf_counter() - t0
                # stats пишутся с запаздыванием: бюджет — только по устоявшимся.
                after = self.stable_snapshot()
                self.spent = cost(after["total"], self.price)
                retain_src += sum(c["tokens"] for c in step)
                if self.spent > a.budget:
                    raise BudgetExceeded(f"оценка по stats ${self.spent:.3f} > бюджета ${a.budget:g}")
            d = snap_diff(before, after)
            c_ = cost(d["total"], self.price)
            failed = self.ops_count("failed")
            t = d["total"]
            retain_rows.append([f"{src:,}", len(portion), f"{submit:.1f}", f"{wall:.0f}", t["calls"], t["errors"],
                                f"{t['input']:,}", f"{t['cached']:,}", f"{t['output']:,}",
                                f"{c_:.4f}", f"{c_ / src * 1000:.5f}", failed])
            for name, s in sorted(d["ops"].items()):
                op_rows.append([f"{src:,}", name, s["calls"], f"{s['input']:,}", f"{s['cached']:,}",
                                f"{s['output']:,}", f"{cost(s, self.price):.4f}"])
            if fresh_lat is None:
                fresh_lat = self.recall_once(queries[0])[0]
                self.cold.append(f"Первый recall на свежем банке (после порции {src:,} токенов): "
                                 f"{ms(fresh_lat)} мс.")

        # 3. recall
        if sampler:
            sampler.phase = "recall"
        health = []
        for _ in range(30):
            t = time.perf_counter()
            api.get("/health")
            health.append(time.perf_counter() - t)
        base = pct(health, 50)
        recall_rows, hit_rows = [], []
        for label, conc in (("последовательно", 1), (f"параллельно {a.concurrency}", a.concurrency)):
            t0 = time.perf_counter()
            if conc == 1:
                res = [self.recall_once(q) for q in queries]
            else:
                with concurrent.futures.ThreadPoolExecutor(conc) as ex:
                    res = list(ex.map(self.recall_once, queries))
            wall = time.perf_counter() - t0
            lat = [r[0] for r in res if r[1]]
            errors = sum(1 for r in res if not r[1])
            recall_rows.append([label, len(queries), errors, ms(pct(lat, 50)), ms(pct(lat, 95)), ms(pct(lat, 99)),
                                f"{len(queries) / wall:.2f}", ms(pct(lat, 50) - base)])
            if conc == 1:
                kinds = sorted({q["kind"] for q in queries})
                for k in kinds:
                    sel = [r for q, r in zip(queries, res) if q["kind"] == k and r[1]]
                    hit_rows.append([k, len(sel), f"{sum(r[2] for r in sel) / max(1, len(sel)):.2f}"])
            self.check_budget()
        self.recall = ["## 3. Recall", "",
                       f"`/health` (сетевая база Mac → edge → API), 30 запросов: p50 {ms(base)} мс, "
                       f"p95 {ms(pct(health, 95))} мс. Recall: budget mid, max_tokens 1024, keep-alive.", "",
                       md_table(["режим", "запросов", "ошибок", "p50, мс", "p95, мс", "p99, мс", "RPS",
                                 "p50 минус сеть, мс"], recall_rows), "",
                       "Доля запросов, где среди первых 10 результатов есть факт из нужной статьи "
                       "(грубая проверка, не метрика качества):", "",
                       md_table(["запросы", "n", "hit@10"], hit_rows)]

        # 4. reflect
        if sampler:
            sampler.phase = "reflect"
        before = self.check_budget()
        ru_q = [q for q in queries if q["kind"] == "ru"]
        en_q = [q for q in queries if q["kind"] == "en"]
        picks = [q for pair in zip(ru_q, en_q) for q in pair]  # RU и EN поочерёдно
        refl_rows, lat = [], []
        for q in picks[:a.reflect_n]:
            t = time.perf_counter()
            try:
                r = api.post(f"{self.bp}/reflect", {"query": q["q"], "budget": "low"}, timeout=330)
                dt = time.perf_counter() - t
                u = r.get("usage") or {}
                refl_rows.append([q["kind"], f"{dt:.1f}", u.get("input_tokens", "—"), u.get("output_tokens", "—")])
                lat.append(dt)
            except ApiError as e:
                refl_rows.append([q["kind"], "ошибка", str(e)[:60], ""])
            self.check_budget()
        after = self.stable_snapshot()
        d = snap_diff(before, after)
        self.spent = cost(after["total"], self.price)
        self.reflect = ["## 4. Reflect", "",
                        f"budget low, {len(refl_rows)} запросов. Латентность: p50 {pct(lat, 50):.1f} с, "
                        f"max {max(lat) if lat else float('nan'):.1f} с. По stats за фазу: "
                        f"{d['total']['calls']} LLM-вызовов, input {d['total']['input']:,} "
                        f"(cached {d['total']['cached']:,}), output {d['total']['output']:,}, "
                        f"${cost(d['total'], self.price):.4f}.", "",
                        md_table(["запрос", "латентность, с", "input (usage)", "output (usage)"], refl_rows)]


def forecast(portions: list[list[dict]], reflect_n: int, price: dict) -> tuple[list[list], float]:
    rows, total = [], 0.0
    for p in portions:
        src = sum(c["tokens"] for c in p)
        t = {"input": src / 1000 * FORECAST_IN_PER_1K, "output": src / 1000 * FORECAST_OUT_PER_1K, "cached": 0}
        c_ = cost(t, price)
        total += c_
        rows.append([f"retain {src:,}", f"{t['input']:,.0f}", f"{t['output']:,.0f}", f"{c_:.3f}"])
    t = {"input": reflect_n * FORECAST_REFLECT_IN, "output": reflect_n * FORECAST_REFLECT_OUT, "cached": 0}
    c_ = cost(t, price)
    total += c_
    rows.append([f"reflect × {reflect_n}", f"{t['input']:,.0f}", f"{t['output']:,.0f}", f"{c_:.3f}"])
    rows.append(["recall × 2 прогона", "0", "0", "0 (без LLM: эмбеддинг и реранк локально)"])
    rows.append(["**итого**", "", "", f"**{total:.2f}**"])
    return rows, total


def main():
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0],
                                 formatter_class=argparse.ArgumentDefaultsHelpFormatter)
    ap.add_argument("--api", default=DEFAULT_API, help="URL API Hindsight")
    ap.add_argument("--host", default="germany-02", help="ssh-алиас хоста k3s (kubectl get pod / top)")
    ap.add_argument("--namespace", default="hindsight")
    ap.add_argument("--no-ssh", action="store_true", help="без ssh: нет холодного старта и ресурсов подов")
    ap.add_argument("--secret-helper", default=DEFAULT_SECRET_HELPER, help="скрипт, печатающий токен по ссылке")
    ap.add_argument("--secret-ref", default=DEFAULT_SECRET_REF, help="ссылка 1Password на токен клиента")
    ap.add_argument("--cafile", help="CA для TLS (например, корни LE staging, пока сертификат staging)")
    ap.add_argument("--budget", type=float, default=4.0, help="стоп, $ по llm-requests/stats (см. --gate-margin)")
    ap.add_argument("--step-tokens", type=int, default=10_000,
                    help="шаг retain, исходных токенов: после шага — пустая очередь, stats, бюджет")
    ap.add_argument("--gate-margin", type=float, default=2.0,
                    help="запас к прогнозу шага (большая из прогнозной и фактической цены прошлых шагов)")
    ap.add_argument("--force", action="store_true", help="запускать, даже если прогноз выше бюджета")
    ap.add_argument("--price-input", type=float, default=HAIKU_PRICE["input"], help="$ / 1M input")
    ap.add_argument("--price-output", type=float, default=HAIKU_PRICE["output"], help="$ / 1M output")
    ap.add_argument("--price-cache-read", type=float, default=HAIKU_PRICE["cache_read"], help="$ / 1M cached input")
    ap.add_argument("--sizes", default=",".join(str(s) for s in PORTIONS), help="порции retain, исходных токенов")
    ap.add_argument("--recall-n", type=int, default=200)
    ap.add_argument("--concurrency", type=int, default=4, help="параллельность второго прогона recall")
    ap.add_argument("--reflect-n", type=int, default=10)
    ap.add_argument("--idle-seconds", type=int, default=30, help="замер ресурсов до нагрузки")
    ap.add_argument("--top-interval", type=int, default=5, help="период kubectl top, с")
    ap.add_argument("--op-timeout", type=int, default=3600, help="ожидание очереди на порцию, с")
    ap.add_argument("--keep", action="store_true", help="не удалять банк в конце")
    ap.add_argument("--dry-run", action="store_true", help="только корпус, токены и прогноз; без API")
    a = ap.parse_args()

    price = {"input": a.price_input, "output": a.price_output, "cache_read": a.price_cache_read}
    sizes = [int(s) for s in a.sizes.split(",")]
    tok = Tokenizer()
    per_lang = max(sum(sizes), MIN_CORPUS_TOKENS) // 2 + CHUNK_TOKENS
    pool = build_corpus(tok, per_lang)
    portions = take_portions(pool, sizes)
    ingested = [c for p in portions for c in p]
    queries = make_queries(ingested, a.recall_n)
    fc_rows, fc_total = forecast(portions, a.reflect_n, price)

    ts = datetime.now(timezone.utc).strftime("%Y%m%d-%H%M%S")
    corpus_rows = []
    for lang, chunks in pool.items():
        arts = sorted({c["title"] for c in chunks})
        corpus_rows.append([lang, len(arts), len(chunks), f"{sum(c['tokens'] for c in chunks):,}",
                            f"{sum(len(c['text']) for c in chunks):,}"])
    portion_rows = [[f"{sum(c['tokens'] for c in p):,}", len(p),
                     f"{sum(c['tokens'] for c in p if c['lang'] == 'ru'):,}",
                     f"{sum(c['tokens'] for c in p if c['lang'] == 'en'):,}"] for p in portions]
    kinds: dict[str, int] = {}
    for q in queries:
        kinds[q["kind"]] = kinds.get(q["kind"], 0) + 1
    head = [
        f"# Hindsight bench {ts}", "",
        f"Цены ($/1M): input {price['input']}, cached input {price['cache_read']}, output {price['output']} "
        "(claude-haiku-5-5, prompts ≤ 100k, platform.claude.com pricing). Токены корпуса: " + tok.method + ".", "",
        "## Корпус (Википедия, кэш bench/.cache/wiki)", "",
        md_table(["язык", "статей", "чанков", "токенов", "символов"], corpus_rows), "",
        md_table(["порция", "чанков", "RU токенов", "EN токенов"], portion_rows), "",
        "Запросы recall: " + ", ".join(f"{k} {v}" for k, v in sorted(kinds.items())) + ".", "",
        "## Прогноз стоимости (без кэша, верхняя оценка)", "",
        md_table(["что", "LLM input", "LLM output", "$"], fc_rows), "",
    ]
    RESULTS.mkdir(parents=True, exist_ok=True)

    if a.dry_run:
        report = "\n".join(head + ["Сухой режим: запросов к API не было."])
        print(report)
        (RESULTS / f"{ts}-dry-run.md").write_text(report + "\n", encoding="utf-8")
        return 0
    if fc_total > a.budget and not a.force:
        sys.exit(f"прогноз ${fc_total:.2f} > бюджета ${a.budget:g}; --budget или --force")

    token = read_token(a.secret_helper, a.secret_ref)
    api = Api(a.api, token, a.cafile, timeout=60)
    del token
    sampler = None
    if not a.no_ssh:
        sampler = TopSampler(a.host, a.namespace, a.top_interval)
        sampler.start()
    b = Bench(a, api, tok, price)
    status, code = "завершён", 0
    try:
        b.run(portions, queries, sampler)
    except BudgetExceeded as e:
        status, code = f"**остановлен по бюджету**: {e}", 3
        b.cancel_active()
    except KeyboardInterrupt:
        status, code = "прерван (Ctrl-C)", 130
        b.cancel_active()
    except Exception as e:
        status, code = f"ошибка: {type(e).__name__}: {e}", 1
        b.cancel_active()
    finally:
        if sampler:
            sampler.stop()
        try:
            final = llm_snapshot(api, b.bank)
            b.spent = cost(final["total"], price)
        except ApiError:
            pass
        deleted = "оставлен (--keep)"
        if not a.keep:
            try:
                api.request("DELETE", b.bp, timeout=300)
                deleted = "удалён"
            except ApiError as e:
                deleted = f"не удалён: {e}"

    body = list(head) + b.sections + [""]
    body += getattr(b, "cold", []) + [""]
    body += b.retain_md() + [""]
    for part in ("recall", "reflect"):
        body += getattr(b, part, []) + [""]
    if sampler:
        body += ["## 5. Ресурсы подов (`kubectl top`, раз в {} с)".format(a.top_interval), ""]
        rows = sampler.table()
        body += [md_table(["фаза", "под", "образцов", "CPU ср., m", "CPU пик, m", "RAM ср., Mi", "RAM пик, Mi"],
                          rows) if rows else f"Нет данных ({sampler.error or 'metrics-server не ответил'}).", ""]
    body += ["## Итог", "", f"Прогон {status}. Потрачено по stats: ${b.spent:.3f} из ${a.budget:g}. "
             f"Банк `{b.bank}` {deleted}."]
    report = "\n".join(body)
    print(report)
    (RESULTS / f"{b.ts}.md").write_text(report + "\n", encoding="utf-8")
    return code


if __name__ == "__main__":
    sys.exit(main())
