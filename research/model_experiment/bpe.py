"""Train a byte-level BPE tokenizer, or compare tokenizers.

    python bpe.py train --out tokenizer/tokenizer.json --tmp /path/to/scratch
    python bpe.py compare tokenizer/tokenizer.json other/tokenizer.json --tmp /path/to/scratch
"""

import argparse
import os
from pathlib import Path

from tokenizers import Tokenizer, decoders, models, pre_tokenizers, trainers

import sources

END_OF_TEXT = "<|endoftext|>"
SPECIAL = [END_OF_TEXT, "<|im_start|>", "<|im_end|>"]


def sample_text(chosen, mb, tmp, first_file):
    """About `mb` megabytes of text, shared between sources by their weights.

    Training reads every other file from the second, and comparing every other
    file from the third, so a tokenizer is never measured on the text it learned
    from. The first file is left alone: it is the validation split.
    """
    total = sum(s["weight"] for s in chosen.values())
    for name, source in chosen.items():
        budget = mb * 1e6 * source["weight"] / total
        used = 0
        for filename in sources.list_files(source)[first_file::2]:
            path, temporary = sources.fetch(source, filename, tmp)
            for texts in sources.documents(path, source):
                for text in texts:
                    if used >= budget:
                        break
                    used += len(text.encode("utf-8", "ignore"))
                    yield text
                if used >= budget:
                    break
            if temporary:
                os.remove(path)
            if used >= budget:
                break
        print(f"{name}: {used / 1e6:.1f} MB of text")


def train(texts, vocab_size):
    tokenizer = Tokenizer(models.BPE())
    # Every digit is its own token, which helps with arithmetic.
    tokenizer.pre_tokenizer = pre_tokenizers.Sequence([
        pre_tokenizers.Digits(individual_digits=True),
        pre_tokenizers.ByteLevel(add_prefix_space=False),
    ])
    tokenizer.decoder = decoders.ByteLevel()
    trainer = trainers.BpeTrainer(
        vocab_size=vocab_size,
        special_tokens=SPECIAL,
        initial_alphabet=pre_tokenizers.ByteLevel.alphabet(),
        min_frequency=2,
    )
    tokenizer.train_from_iterator(texts, trainer)
    return tokenizer


def bytes_per_token(tokenizer, texts):
    """Higher is better: the same text takes fewer tokens."""
    size = tokens = 0
    for i in range(0, len(texts), 1000):
        batch = texts[i : i + 1000]
        size += sum(len(t.encode("utf-8")) for t in batch)
        tokens += sum(len(e.ids) for e in tokenizer.encode_batch(batch, add_special_tokens=False))
    return size / tokens


def main():
    p = argparse.ArgumentParser(description=__doc__,
                                formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = p.add_subparsers(dest="command", required=True)
    t = sub.add_parser("train")
    t.add_argument("--out", default="tokenizer/tokenizer.json")
    t.add_argument("--vocab-size", type=int, default=49152)
    t.add_argument("--mb", type=float, default=2000, help="megabytes of text to learn from")
    c = sub.add_parser("compare")
    c.add_argument("tokenizers", nargs="+")
    c.add_argument("--mb", type=float, default=50)
    for s in (t, c):
        s.add_argument("--tmp", required=True, help="where downloads go while in use")
        s.add_argument("--sources-file", default=sources.DEFAULT)
        s.add_argument("--sources", nargs="+")
    args = p.parse_args()
    chosen = sources.load(args.sources_file, args.sources)

    if args.command == "train":
        tokenizer = train(sample_text(chosen, args.mb, args.tmp, 1), args.vocab_size)
        Path(args.out).parent.mkdir(parents=True, exist_ok=True)
        tokenizer.save(str(args.out))
        print(f"saved {args.out} with {tokenizer.get_vocab_size()} tokens")
    else:
        texts = list(sample_text(chosen, args.mb, args.tmp, 2))
        for path in args.tokenizers:
            tokenizer = Tokenizer.from_file(path)
            print(f"{path}: {tokenizer.get_vocab_size()} tokens, "
                  f"{bytes_per_token(tokenizer, texts):.3f} bytes per token")


if __name__ == "__main__":
    main()
