"""Write text with a trained checkpoint."""

import argparse
from pathlib import Path

import torch

from data import CharTokenizer
from model import ModelConfig, Transformer


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--checkpoint", default=Path(__file__).parent / "runs" / "tiny" / "best.pt")
    p.add_argument("--prompt", default="ROMEO.\n")
    p.add_argument("--tokens", type=int, default=500)
    p.add_argument("--temperature", type=float, default=0.8)
    p.add_argument("--top-k", type=int, default=40)
    p.add_argument("--seed", type=int, default=1)
    p.add_argument("--device", default="cuda" if torch.cuda.is_available() else "cpu")
    args = p.parse_args()

    checkpoint = torch.load(args.checkpoint, map_location="cpu", weights_only=True)
    tokenizer = CharTokenizer(checkpoint["chars"])
    model = Transformer(ModelConfig(**checkpoint["config"]))
    model.load_state_dict(checkpoint["model"])
    model.to(args.device).eval()

    idx = torch.tensor([tokenizer.encode(args.prompt)], device=args.device)
    generator = torch.Generator().manual_seed(args.seed)
    out = model.generate(idx, args.tokens, args.temperature, args.top_k, generator)
    print(tokenizer.decode(out[0].tolist()))


if __name__ == "__main__":
    main()
