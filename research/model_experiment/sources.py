"""Where the text comes from: list, fetch and read the parquet files of each source."""

import fnmatch
import json
import random
from pathlib import Path

import pyarrow.parquet as pq

DEFAULT = Path(__file__).parent / "sources.json"


def load(path=DEFAULT, names=None):
    """The sources to use. Gated ones are only included when named."""
    every = json.loads(Path(path).read_text())
    if names:
        unknown = set(names) - every.keys()
        if unknown:
            raise SystemExit(f"unknown sources: {sorted(unknown)}")
        return {name: every[name] for name in names}
    return {name: s for name, s in every.items() if not s.get("gated")}


def list_files(source, seed=0):
    """File names in a fixed shuffled order. A "local" source reads from a directory."""
    if "local" in source:
        root = Path(source["local"])
        files = [str(p.relative_to(root)) for p in root.rglob("*.parquet")]
    else:
        from huggingface_hub import HfApi
        files = HfApi().list_repo_files(source["repo"], repo_type="dataset")
    files = sorted(f for f in files if fnmatch.fnmatch(f, source["files"]))
    if not files:
        raise SystemExit(f"no files match {source['files']}")
    random.Random(seed).shuffle(files)
    return files


def fetch(source, name, tmp):
    """Return the local path of a file, and whether it should be deleted afterwards."""
    if "local" in source:
        return Path(source["local"]) / name, False
    from huggingface_hub import hf_hub_download
    path = hf_hub_download(source["repo"], name, repo_type="dataset", local_dir=tmp)
    return Path(path), True


def documents(path, source, batch_rows=1000):
    """Yield lists of texts, a batch at a time."""
    file = pq.ParquetFile(path)
    text_column = next((c for c in source["columns"] if c in file.schema_arrow.names), None)
    if text_column is None:
        raise SystemExit(f"{path}: none of {source['columns']} in {file.schema_arrow.names}")
    score = source.get("min_score")
    columns = [text_column] + ([score[0]] if score else [])
    for batch in file.iter_batches(batch_size=batch_rows, columns=columns):
        texts = batch.column(text_column).to_pylist()
        if score:
            values = batch.column(score[0]).to_pylist()
            texts = [t for t, v in zip(texts, values) if v is not None and v >= score[1]]
        texts = [t for t in texts if t]
        if texts:
            yield texts
