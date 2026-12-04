# syntax=docker/dockerfile:1.7
# Hindsight API: официальный slim 1.3.1 + extra local-onnx (ONNX Runtime без
# torch) + запечённые модели эмбеддинга и реранкера.
#
# Почему не full-образ: в нём onnxruntime тоже есть (транзитивно через flashrank),
# но он весит 1.83 GiB сжатым (~4.5 GB на диске) из-за torch и трёх моделей, две
# из которых не нужны. Этот образ — около 0.8 GiB сжатым, офлайн (модели внутри)
# и воспроизводим (всё закреплено).
#
# Собирает .github/workflows/image.yml, digest итога — в api_image
# (deploy/config.yaml). Обновление Hindsight: новый digest базы ниже +
# constraints.txt по uv.lock нового тега (docs/operations.md, «Обновление»).

ARG BASE=ghcr.io/vectorize-io/hindsight-api:1.3.1-slim@sha256:a17b3b74d1daef8f74c09ec6b1e4a99b6b671106d7f296e06946982888972c93

FROM ${BASE} AS models
USER root
COPY models.txt fetch_models.py /tmp/
RUN /app/api/.venv/bin/python /tmp/fetch_models.py /tmp/models.txt

FROM ${BASE}
USER root
# uv уже в slim-образе (api-only ставит его pip'ом). --only-binary: без
# компилятора в рантайме сборка из исходников всё равно бы упала, пусть сразу.
COPY constraints.txt /tmp/constraints.txt
RUN uv pip install --python /app/api/.venv/bin/python --no-cache --only-binary :all: \
        --constraint /tmp/constraints.txt \
        onnxruntime transformers tokenizers huggingface-hub \
    && uv pip check --python /app/api/.venv/bin/python \
    && rm /tmp/constraints.txt

COPY --from=models --chown=hindsight:hindsight /models /models
COPY --chmod=0755 smoke.py /usr/local/bin/hindsight-onnx-smoke

USER hindsight
# Модели локальные: обращение к HF при старте было бы ошибкой конфигурации.
ENV HF_HUB_OFFLINE=1 \
    TRANSFORMERS_OFFLINE=1 \
    HF_HUB_DISABLE_TELEMETRY=1

RUN hindsight-onnx-smoke \
        /models/embed/onnx/model.onnx /models/embed 384 \
        /models/rerank/onnx/model_quint8_avx2.onnx /models/rerank

# source связывает пакет в ghcr с этим репозиторием (права, страница пакета).
LABEL org.opencontainers.image.source="https://github.com/gistrec-cloud/hindsight" \
      org.opencontainers.image.description="Hindsight API 1.3.1 slim + ONNX Runtime + hs-embed-1/mmarco-mMiniLMv2" \
      org.opencontainers.image.licenses="MIT"
