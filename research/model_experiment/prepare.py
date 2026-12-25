"""Turn the sources into tokenized shards, one input file per shard.

    python prepare.py --out /path/shards --tmp /path/tmp --total-tokens 1e9 --workers 16

Each input file is downloaded, tokenized and deleted. Run it again with the same
arguments to continue, or with a larger --total-tokens to add more.
"""

import argparse
import hashlib
import json
import os
from concurrent.futures import FIRST_COMPLETED, ProcessPoolExecutor, wait
from pathlib import Path

import numpy as np
from tokenizers import Tokenizer

import sources
from bpe import END_OF_TEXT

_tokenizer = None


def _start_worker(tokenizer_path):
    global _tokenizer
    os.environ["TOKENIZERS_PARALLELISM"] = "false"  # one process per file is enough
    _tokenizer = Tokenizer.from_file(tokenizer_path)


def make_shard(source, name, tmp, out, limit=None):
    """Tokenize one file into <out>.bin, with its counts in <out>.json."""
    path, temporary = sources.fetch(source, name, tmp)
    end = _tokenizer.token_to_id(END_OF_TEXT)
    tokens = docs = 0
    partial = out.with_suffix(".partial")
    with partial.open("wb") as f:
        for texts in sources.documents(path, source):
            ids = []
            for encoding in _tokenizer.encode_batch(texts, add_special_tokens=False):
                ids.extend(encoding.ids)
                ids.append(end)
                docs += 1
            np.asarray(ids, dtype=np.uint16).tofile(f)
            tokens += len(ids)
            if limit and tokens >= limit:
                break
    os.replace(partial, out.with_suffix(".bin"))
    out.with_suffix(".json").write_text(json.dumps({"file": name, "tokens": tokens, "docs": docs}))
    if temporary:
        os.remove(path)
    return tokens


def done_tokens(folder):
    return sum(json.loads(p.read_text())["tokens"] for p in folder.glob("*.json"))


def shard_path(folder, name):
    return folder / name.replace("/", "__").removesuffix(".parquet")


def prepare(pool, name, source, args):
    files = sources.list_files(source)
    target = args.total_tokens * source["weight"]
    val_dir, train_dir = args.out / "val" / name, args.out / "train" / name
    for folder in (val_dir, train_dir):
        folder.mkdir(parents=True, exist_ok=True)

    # The first file is held out: no training shard is ever made from it.
    held_out = shard_path(val_dir, files[0])
    if not held_out.with_suffix(".json").exists():
        pool.submit(make_shard, source, files[0], args.tmp / name, held_out,
                    args.val_tokens).result()

    total = done_tokens(train_dir)
    todo = [f for f in files[1:] if not shard_path(train_dir, f).with_suffix(".json").exists()]
    running = set()
    while running or (todo and total < target):
        while todo and total < target and len(running) < args.workers:
            f = todo.pop(0)
            running.add(pool.submit(make_shard, source, f, args.tmp / name,
                                    shard_path(train_dir, f)))
        finished, running = wait(running, return_when=FIRST_COMPLETED)
        for job in finished:
            total += job.result()
            print(f"{name}: {total / 1e9:.3f}B of {target / 1e9:.3f}B tokens", flush=True)
    if total < target:
        print(f"{name}: ran out of files at {total / 1e9:.3f}B tokens")


def main():
    p = argparse.ArgumentParser(description=__doc__,
                                formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--out", type=Path, required=True)
    p.add_argument("--tmp", type=Path, required=True)
    p.add_argument("--tokenizer", default="tokenizer/tokenizer.json")
    p.add_argument("--total-tokens", type=float, required=True)
    p.add_argument("--val-tokens", type=int, default=2_000_000, help="per source")
    p.add_argument("--workers", type=int, default=8)
    p.add_argument("--sources-file", default=sources.DEFAULT)
    p.add_argument("--sources", nargs="+")
    args = p.parse_args()
    chosen = sources.load(args.sources_file, args.sources)
    weight = sum(s["weight"] for s in chosen.values())
    for source in chosen.values():
        source["weight"] /= weight

    tokenizer_bytes = Path(args.tokenizer).read_bytes()
    if Tokenizer.from_file(args.tokenizer).get_vocab_size() > 65536:
        raise SystemExit("shards store 2 bytes per token: the vocabulary is too large")
    meta = {"tokenizer_sha256": hashlib.sha256(tokenizer_bytes).hexdigest(),
            "weights": {n: s["weight"] for n, s in chosen.items()}}
    args.out.mkdir(parents=True, exist_ok=True)
    meta_path = args.out / "meta.json"
    if meta_path.exists():
        old = json.loads(meta_path.read_text())
        if old["tokenizer_sha256"] != meta["tokenizer_sha256"]:
            raise SystemExit(f"{args.out} was made with a different tokenizer")
    meta_path.write_text(json.dumps(meta, indent=2))
    (args.out / "tokenizer.json").write_bytes(tokenizer_bytes)

    with ProcessPoolExecutor(args.workers, initializer=_start_worker,
                             initargs=(args.tokenizer,)) as pool:
        for name, source in chosen.items():
            prepare(pool, name, source, args)


if __name__ == "__main__":
    main()
