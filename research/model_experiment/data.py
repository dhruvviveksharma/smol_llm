"""Character-level data for the Shakespeare run."""

from pathlib import Path

import torch

DEFAULT_TEXT = Path(__file__).parent / "data" / "shakespeare" / "input.txt"


class CharTokenizer:
    def __init__(self, chars):
        self.chars = list(chars)
        self.to_id = {c: i for i, c in enumerate(self.chars)}

    @property
    def vocab_size(self):
        return len(self.chars)

    def encode(self, text):
        unknown = sorted(set(text) - self.to_id.keys())
        if unknown:
            raise ValueError(f"characters not in the vocabulary: {unknown}")
        return [self.to_id[c] for c in text]

    def decode(self, ids):
        return "".join(self.chars[i] for i in ids)


def load(path=DEFAULT_TEXT, chunks=100):
    """Return the tokenizer and the training and validation ids.

    The text is cut into equal chunks and every tenth one is held out. Holding
    out only the end of the file would validate on the poems alone.
    """
    text = Path(path).read_text(encoding="utf-8")
    tokenizer = CharTokenizer(sorted(set(text)))
    ids = torch.tensor(tokenizer.encode(text), dtype=torch.long)
    parts = ids.tensor_split(chunks)
    train = torch.cat([p for i, p in enumerate(parts) if i % 10 != 5])
    val = torch.cat([p for i, p in enumerate(parts) if i % 10 == 5])
    return tokenizer, train, val


def get_batch(ids, batch_size, block_size, seed, device):
    """Random windows. The same seed always gives the same batch."""
    generator = torch.Generator().manual_seed(seed)
    starts = torch.randint(len(ids) - block_size - 1, (batch_size,), generator=generator)
    x = torch.stack([ids[s : s + block_size] for s in starts.tolist()])
    y = torch.stack([ids[s + 1 : s + block_size + 1] for s in starts.tolist()])
    return x.to(device), y.to(device)
