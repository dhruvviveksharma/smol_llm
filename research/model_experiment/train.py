"""Train on the Shakespeare text, or on shards from prepare.py with --shards.

Run `python train.py --help` for the options.
"""

import argparse
import contextlib
import csv
import math
import os
import time
from dataclasses import asdict
from pathlib import Path

import torch

import data
from model import ModelConfig, Transformer
from optim import Muon

PRESETS = {
    # About 0.2M parameters. Quick enough to check the code on a laptop CPU.
    "tiny": dict(
        model=dict(n_layer=3, width=96, n_head=4, n_kv_head=2, ffn_hidden=256, block_size=128),
        train=dict(steps=1000, batch_size=32, warmup=50, eval_every=100),
    ),
    # About 10M parameters. Meant for the 3090.
    "shakespeare": dict(
        model=dict(n_layer=6, width=384, n_head=6, n_kv_head=2, ffn_hidden=1024,
                   block_size=256, dropout=0.2),
        train=dict(steps=5000, batch_size=64, warmup=200, eval_every=250),
    ),
    # About 59M parameters, for comparing choices on about 1B tokens of shards.
    "small": dict(
        model=dict(n_layer=12, width=512, n_head=8, n_kv_head=4, ffn_hidden=1344,
                   block_size=1024),
        train=dict(steps=15000, batch_size=64, warmup=500, eval_every=500),
    ),
}


def lr_factor(step, steps, warmup, decay_frac=0.2, floor=0.1):
    """Warmup, hold, then decay linearly over the last part of the run."""
    if step < warmup:
        return (step + 1) / warmup
    decay_start = steps * (1 - decay_frac)
    if step < decay_start:
        return 1.0
    progress = min(1.0, (step - decay_start) / max(1, steps - decay_start))
    return 1.0 - (1.0 - floor) * progress


def build_optimizers(model, args):
    matrices, others, biases = [], [], []
    for name, p in model.named_parameters():
        if p.ndim == 2 and not name.startswith("embed"):
            matrices.append(p)
        elif name.startswith("embed") or name.endswith("weight"):
            others.append(p)  # embedding and RMSNorm scales, both decayed
        else:
            biases.append(p)
    groups = [dict(params=others, weight_decay=args.weight_decay),
              dict(params=biases, weight_decay=0.0)]
    if args.optimizer == "adamw":
        groups.append(dict(params=matrices, weight_decay=args.weight_decay))
    optimizers = [torch.optim.AdamW(groups, lr=args.adamw_lr, betas=(0.9, 0.95))]
    if args.optimizer == "muon":
        optimizers.append(Muon(matrices, lr=args.muon_lr, weight_decay=args.weight_decay))
    for opt in optimizers:
        for group in opt.param_groups:
            group["base_lr"] = group["lr"]
    return optimizers


def autocast(device):
    if device.startswith("cuda") and torch.cuda.is_bf16_supported():
        return torch.autocast("cuda", dtype=torch.bfloat16)
    return contextlib.nullcontext()


class CharData:
    """The Shakespeare text, one token per character."""

    def __init__(self, path):
        tokenizer, train_ids, val_ids = data.load(path)
        self.ids = {"train": train_ids, "val": val_ids}
        self.vocab_size = tokenizer.vocab_size
        self.identity = {"chars": tokenizer.chars}
        self.description = f"{len(train_ids):,} training characters"

    def batch(self, split, batch_size, block_size, seed, device):
        return data.get_batch(self.ids[split], batch_size, block_size, seed, device)


class ShardData:
    """Tokenized shards made by prepare.py."""

    def __init__(self, root):
        from tokenizers import Tokenizer
        from shards import Shards
        self.shards = Shards(root)
        self.vocab_size = Tokenizer.from_str(self.shards.tokenizer_json).get_vocab_size()
        # Kept in the checkpoint, so sampling needs no other file.
        self.identity = {"tokenizer": self.shards.tokenizer_json}
        self.description = f"{self.shards.size():,} training tokens"
        self.batch = self.shards.batch


@torch.no_grad()
def evaluate(model, dataset, args, block_size):
    model.eval()
    losses = []
    for i in range(args.eval_batches):
        x, y = dataset.batch("val", args.batch_size, block_size, 10_000_000 + i, args.device)
        with autocast(args.device):
            losses.append(model(x, y)[1].item())
    model.train()
    return sum(losses) / len(losses)


def save(path, payload):
    """Write to a temporary file first, so a killed job can't leave half a checkpoint."""
    tmp = path.with_suffix(".tmp")
    torch.save(payload, tmp)
    os.replace(tmp, path)


def parse_args(argv=None):
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--preset", choices=PRESETS, default="tiny")
    p.add_argument("--out", help="run directory (default: runs/<preset>)")
    p.add_argument("--data", default=data.DEFAULT_TEXT, help="text file for character training")
    p.add_argument("--shards", help="directory made by prepare.py")
    p.add_argument("--device", default="cuda" if torch.cuda.is_available() else "cpu",
                   help="cuda (also for AMD ROCm), cpu or mps")
    p.add_argument("--optimizer", choices=["muon", "adamw"], default="muon")
    p.add_argument("--muon-lr", type=float, default=0.005)
    p.add_argument("--adamw-lr", type=float,
                   help="default: 3e-4 next to Muon, 1e-3 when AdamW does everything")
    p.add_argument("--weight-decay", type=float, default=0.1)
    p.add_argument("--steps", type=int)
    p.add_argument("--batch-size", type=int)
    p.add_argument("--warmup", type=int)
    p.add_argument("--eval-every", type=int)
    p.add_argument("--eval-batches", type=int, default=20)
    p.add_argument("--stop-after", type=int, help="stop early, keeping the schedule of --steps")
    p.add_argument("--seed", type=int, default=1337)
    p.add_argument("--resume", action="store_true", help="continue from <out>/last.pt")
    p.add_argument("--overfit-batch", action="store_true",
                   help="train on one batch; the loss should fall close to zero")
    args = p.parse_args(argv)
    for key, value in PRESETS[args.preset]["train"].items():
        if getattr(args, key) is None:
            setattr(args, key, value)
    if args.adamw_lr is None:
        args.adamw_lr = 3e-4 if args.optimizer == "muon" else 1e-3
    args.out = Path(args.out or Path(__file__).parent / "runs" / args.preset)
    return args


# Saved with the checkpoint and restored on resume, so a resumed run is the same run.
RUN_SETTINGS = ["optimizer", "muon_lr", "adamw_lr", "weight_decay", "steps", "batch_size",
                "warmup", "seed", "overfit_batch", "shards"]


def main(argv=None):
    args = parse_args(argv)
    torch.manual_seed(args.seed)
    last = args.out / "last.pt"
    if args.resume:
        checkpoint = torch.load(last, map_location="cpu", weights_only=True)
        config = ModelConfig(**checkpoint["config"])
        for key, value in checkpoint["run"].items():
            setattr(args, key, value)
    else:
        if last.exists():
            raise SystemExit(f"{last} exists: pass --resume, or choose another --out")
        config = None
    dataset = ShardData(args.shards) if args.shards else CharData(args.data)
    if config is None:
        config = ModelConfig(vocab_size=dataset.vocab_size, **PRESETS[args.preset]["model"])
    elif any(checkpoint.get(k) != v for k, v in dataset.identity.items()):
        raise SystemExit("the data's characters or tokenizer differ from the checkpoint's")
    args.out.mkdir(parents=True, exist_ok=True)

    model = Transformer(config).to(args.device)
    optimizers = build_optimizers(model, args)
    start, best = 0, float("inf")
    if args.resume:
        model.load_state_dict(checkpoint["model"])
        for opt, state in zip(optimizers, checkpoint["optimizers"]):
            opt.load_state_dict(state)
        start, best = checkpoint["step"], checkpoint["best"]

    print(f"{model.num_params() / 1e6:.2f}M parameters on {args.device}, "
          f"{dataset.description}, "
          f"expected starting loss about {math.log(dataset.vocab_size):.2f}")

    log_path = args.out / "log.csv"
    new_log = not log_path.exists()
    log_file = log_path.open("a", newline="")
    log = csv.writer(log_file)
    if new_log:
        log.writerow(["step", "train_loss", "val_loss", "grad_norm", "seconds"])

    end = min(args.steps, args.stop_after or args.steps)
    started = time.time()
    model.train()
    for step in range(start, end):
        factor = lr_factor(step, args.steps, args.warmup)
        for opt in optimizers:
            for group in opt.param_groups:
                group["lr"] = group["base_lr"] * factor
            opt.zero_grad(set_to_none=True)

        batch_seed = args.seed if args.overfit_batch else args.seed + step
        x, y = dataset.batch("train", args.batch_size, config.block_size, batch_seed, args.device)
        # Seeded per step, so dropout is the same whether or not the run was resumed.
        torch.manual_seed(args.seed + step)
        with autocast(args.device):
            loss = model(x, y)[1]
        loss.backward()
        grad_norm = torch.nn.utils.clip_grad_norm_(model.parameters(), 1.0)
        if not torch.isfinite(grad_norm):
            raise SystemExit(f"step {step}: the gradient is not finite; lower the learning rate")
        for opt in optimizers:
            opt.step()

        done = step + 1
        if step == 0 or done % args.eval_every == 0 or done == end:
            val = evaluate(model, dataset, args, config.block_size)
            elapsed = time.time() - started
            print(f"step {done:6d}  train {loss.item():.4f}  val {val:.4f}  "
                  f"grad {grad_norm.item():.2f}  {elapsed:.0f}s", flush=True)
            log.writerow([done, f"{loss.item():.4f}", f"{val:.4f}",
                          f"{grad_norm.item():.3f}", f"{elapsed:.1f}"])
            log_file.flush()
            improved = val < best
            best = min(best, val)
            payload = dict(
                model=model.state_dict(),
                optimizers=[o.state_dict() for o in optimizers],
                config=asdict(config),
                **dataset.identity,
                run={k: getattr(args, k) for k in RUN_SETTINGS},
                step=done,
                best=best,
            )
            save(last, payload)
            if improved:
                save(args.out / "best.pt", payload)
    log_file.close()


if __name__ == "__main__":
    main()
