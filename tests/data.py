"""The vectors tests/once.py runs on, from a public file: 100,000 of Cohere's embeddings of Wikipedia (768 dimensions) and 1,000 queries,
as VectorDBBench publishes them. It needs numpy and pyarrow, 320 MB for the download and 310 MB for the result.

    python tests/data.py DIR      then: ONCE_DATA=DIR python tests/once.py
"""
import hashlib, sys, urllib.request
from pathlib import Path

import numpy as np
import pyarrow.parquet as pq

SOURCE = "https://assets.zilliz.com/benchmark/cohere_small_100k/"
FILES = {"shuffle_train.parquet": ("base.f32", "9590e29f947e21cea6caae8a40e5a8f656937cbecd47859492bfae3fd9806540"),
         "test.parquet": ("queries.f32", "252a25003060713a268cd2bf5c5f8fab6159f13772924859487907bef64f1391")}

out = Path(sys.argv[1]) / "cohere-100k"
out.mkdir(parents=True, exist_ok=True)
for name, (to, want) in FILES.items():
    if (out / to).exists():
        continue
    raw = out / name
    if not raw.exists():
        urllib.request.urlretrieve(SOURCE + name, raw)
    with open(raw, "rb") as f:
        got = hashlib.file_digest(f, "sha256").hexdigest()
    if got != want:
        raw.unlink()
        sys.exit(f"{SOURCE}{name} has the checksum {got}, not {want}")
    with open(out / (to + ".part"), "wb") as f:
        for batch in pq.ParquetFile(raw).iter_batches(batch_size=20_000, columns=["emb"]):
            v = batch.column(0).flatten().to_numpy(zero_copy_only=False).reshape(len(batch), -1).astype(np.float64)
            f.write((v / np.linalg.norm(v, axis=1, keepdims=True)).astype(np.float32).tobytes())
    (out / (to + ".part")).rename(out / to)
    raw.unlink()
    print(out / to, (out / to).stat().st_size, "bytes")
