#!/usr/bin/env python3
"""Скачать модели из models.txt в /models и сверить sha256.

Только стандартная библиотека: запускается в slim-образе Hindsight на этапе
сборки, до того как в нём появится huggingface_hub. Любое расхождение хэша —
падение сборки, а не тихо подменённая модель.
"""
import hashlib
import os
import sys
import urllib.request

DEST = "/models"


def fetch(directory, repo, revision, path, sha256):
    target = os.path.join(DEST, directory, path)
    os.makedirs(os.path.dirname(target), exist_ok=True)
    url = f"https://huggingface.co/{repo}/resolve/{revision}/{path}"
    digest = hashlib.sha256()
    tmp = target + ".part"
    with urllib.request.urlopen(url, timeout=120) as resp, open(tmp, "wb") as out:
        while chunk := resp.read(1 << 20):
            digest.update(chunk)
            out.write(chunk)
    if digest.hexdigest() != sha256:
        os.unlink(tmp)
        sys.exit(f"sha256 mismatch for {repo}@{revision}/{path}: {digest.hexdigest()} != {sha256}")
    os.replace(tmp, target)
    print(f"{directory}/{path} ok")


def main(listing):
    with open(listing) as fh:
        for line in fh:
            line = line.strip()
            if line and not line.startswith("#"):
                fetch(*line.split())


if __name__ == "__main__":
    main(sys.argv[1])
