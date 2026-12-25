# model_experiment

## data/shakespeare
- `pg100.txt`: The Complete Works of William Shakespeare, Project Gutenberg eBook #100, as downloaded on 2026-12-25 from https://www.gutenberg.org/cache/epub/100/pg100.txt
- `input.txt`: the training text. Gutenberg's header, license and the table of contents are removed, as are the line numbers in the margin of the poems. Character names, stage directions and sonnet numbers are kept.

## The code

| File | What it does |
|---|---|
| `model.py` | Transformer: RMSNorm, RoPE, grouped-query attention, QK-norm, SwiGLU, tied embeddings |
| `optim.py` | Muon for the hidden matrices |
| `data.py` | Character tokenizer, train/validation split, batches |
| `train.py` | Training loop with warmup-stable-decay, checkpoints and resume |
| `sample.py` | Writes text from a checkpoint |

## Run it

From this directory, with the repo's `.venv` active (`uv pip install torch numpy`).

```bash
python train.py                        # tiny model, 0.31M parameters, fine on a laptop
python train.py --preset shakespeare   # about 9.5M parameters, meant for a GPU
python sample.py                       # text from runs/tiny/best.pt
python sample.py --checkpoint runs/shakespeare/best.pt
```

- Compare optimizers: add `--optimizer adamw --out runs/adamw`.
- Check that the model can memorize one batch: `--overfit-batch --out runs/overfit`.
- Continue a stopped run: repeat the command with `--resume`.

`best.pt` is the checkpoint with the lowest validation loss. The larger model has more parameters (9.5M) than the text has characters (5.4M), so expect validation loss to turn upward while training loss keeps falling.

## Checked so far (2026-12-25, Mac CPU)
- Changing later characters does not change earlier outputs.
- A 60-step run and the same run stopped at 30 and resumed gave identical weights.
- Starting loss 4.58 against an expected 4.61.
- One seed, 300 steps, tiny model: validation loss 1.85 with Muon and 1.91 with AdamW. Too short to decide between them.

Not tested: CUDA, ROCm and a full run of either preset.

## Not here yet
A real tokenizer, streaming data, a KV cache and multi-GPU training. The 252M model needs all four.
