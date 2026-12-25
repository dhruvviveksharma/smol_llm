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

## Data pipeline

| File | What it does |
|---|---|
| `sources.json` | The datasets, their weights and filters |
| `sources.py` | Lists, downloads and reads their parquet files |
| `bpe.py` | Trains a byte-level BPE tokenizer (49,152 tokens, digits split), or compares tokenizers |
| `prepare.py` | Tokenizes one file at a time into 2-byte shards, then deletes the download. Can be rerun |
| `shards.py` | Draws batches from the shards, mixing sources by weight |

Install with `uv pip install -r requirements.txt`. `tokenizers` is held below 1.0 because 1.0.1 has no trainer.

```bash
python bpe.py train --out tokenizer/tokenizer.json --tmp $DATA/tmp
python prepare.py --out $DATA/shards-1b --tmp $DATA/tmp --total-tokens 1e9 --workers 2
python train.py --preset small --shards $DATA/shards-1b --device cuda
```

- On COSMOS, point `HF_HOME` and `$DATA` at scratch, so downloads don't fill the home folder.
- `--total-tokens` is a floor: files already started are finished, so a source can overshoot.
- The first file of each source is held out for validation.
- Code is off by default. `bigcode/starcoderdata` needs its terms accepted on Hugging Face and `hf auth login`; then pass `--sources web math textbooks code`. Its column names are unverified.
- `stack-edu` lists files without their text, so it is not used.

Tested on 2026-12-25 with small local parquet files only, not with the real datasets: the score filter and text survive tokenizing, rerunning adds nothing, and a resumed shard run matches an uninterrupted one.

## Not here yet
A KV cache and multi-GPU training. The 252M model needs both.

### Try the pipeline on Shakespeare
Small enough for a laptop CPU.

```bash
python make_shakespeare_source.py
python bpe.py train --out tokenizer/shakespeare.json --vocab-size 4096 --tmp /tmp/bpe --sources-file sources-shakespeare.json
python prepare.py --out runs/shakespeare-shards --tmp /tmp/bpe --tokenizer tokenizer/shakespeare.json --total-tokens 1e7 --val-tokens 200000 --sources-file sources-shakespeare.json
python train.py --preset tiny --shards runs/shakespeare-shards --out runs/tiny-bpe
python sample.py --checkpoint runs/tiny-bpe/best.pt --prompt "HAMLET."
```

It ends with "ran out of files", which is expected: the whole text is far below the token target.
