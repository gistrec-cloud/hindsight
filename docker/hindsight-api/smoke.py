#!/usr/bin/env python3
"""Проверка образа на этапе сборки: модели грузятся и считают, офлайн.

Не заменяет RU-eval: проверяет только, что рантайм ONNX, токенайзеры и файлы
моделей сочетаются и дают ожидаемые размерности.
"""
import sys

import onnxruntime as ort
from transformers import AutoTokenizer

import hindsight_api  # noqa: F401  venv приложения не сломан установкой extra


def run(model_path, tokenizer_path, *texts):
    tok = AutoTokenizer.from_pretrained(tokenizer_path)
    sess = ort.InferenceSession(model_path, providers=["CPUExecutionProvider"])
    enc = tok(*texts, return_tensors="np", padding=True, truncation=True)
    feeds = {i.name: enc[i.name].astype("int64") for i in sess.get_inputs() if i.name in enc}
    missing = [i.name for i in sess.get_inputs() if i.name not in enc]
    if missing:
        sys.exit(f"{model_path}: tokenizer gives no {missing}")
    return sess.run(None, feeds)[0]


emb = run(sys.argv[1], sys.argv[2], ["проверка памяти", "memory check"])
if emb.shape[0] != 2 or emb.shape[-1] != int(sys.argv[3]):
    sys.exit(f"embedding shape {emb.shape}, want (2, …, {sys.argv[3]})")
scores = run(sys.argv[4], sys.argv[5], ["что хранит память?"], ["Hindsight stores agent memories"])
if scores.shape[0] != 1:
    sys.exit(f"reranker output shape {scores.shape}")
print("onnxruntime", ort.__version__, "embedding", emb.shape, "rerank", scores.shape, "ok")
