"""Batches drawn from tokenized shards, mixed between sources by weight."""

import json
from pathlib import Path

import numpy as np
import torch


class Shards:
    def __init__(self, root, weights=None):
        root = Path(root)
        meta = json.loads((root / "meta.json").read_text())
        self.tokenizer_json = (root / "tokenizer.json").read_text(encoding="utf-8")
        self.sha256 = meta["tokenizer_sha256"]
        self.weights = dict(weights or meta["weights"])
        self.splits = {}
        for split in ("train", "val"):
            self.splits[split] = {}
            for name in self.weights:
                # Only shards with a .json beside them are complete.
                files = sorted(p.with_suffix(".bin") for p in (root / split / name).glob("*.json"))
                arrays = [np.memmap(f, dtype=np.uint16, mode="r")
                          for f in files if f.stat().st_size]
                if not arrays:
                    raise SystemExit(f"no {split} shards for {name} in {root}")
                self.splits[split][name] = arrays

    def size(self, split="train"):
        return sum(len(a) for arrays in self.splits[split].values() for a in arrays)

    def batch(self, split, batch_size, block_size, seed, device):
        """Random windows. The same seed and shards always give the same batch."""
        generator = torch.Generator().manual_seed(seed)
        names = list(self.weights)
        chosen = torch.multinomial(torch.tensor([self.weights[n] for n in names]),
                                   batch_size, replacement=True, generator=generator)
        rows = np.empty((batch_size, block_size + 1), dtype=np.int64)
        for row, source in enumerate(chosen.tolist()):
            arrays = self.splits[split][names[source]]
            lengths = torch.tensor([max(len(a) - block_size, 0) for a in arrays],
                                   dtype=torch.float)
            array = arrays[torch.multinomial(lengths, 1, generator=generator).item()]
            start = torch.randint(len(array) - block_size, (1,), generator=generator).item()
            rows[row] = array[start : start + block_size + 1]
        rows = torch.from_numpy(rows)
        return rows[:, :-1].to(device), rows[:, 1:].to(device)
