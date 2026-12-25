# Scaling and small models

## Chinchilla (2022)
[arXiv](https://arxiv.org/abs/2203.15556) · [PDF](../pdfs/chinchilla/paper.pdf)
- For a fixed compute budget, grow model size and tokens together. The often quoted rule is about 20 tokens per parameter.
- **For you:** 20 x 252M is about 5B tokens. That is *compute-optimal*, not *best for a fixed size*. Small chat models train far past it.

## Olmicro (Ai2, Nov 2026)
[Paper](https://allenai.org/papers/olmicro) · [PDF](../pdfs/olmicro/paper.pdf)
- Open models at 275M, 450M, 810M, 1.4B and 2.7B, with data, code and intermediate checkpoints.
- 275M: width 640, 10 layers, 275.5M total (211.3M without embeddings). Hybrid of Gated DeltaNet and attention.
- Pretrained on 2,000 tokens per non-embedding parameter (423B at 275M), then 100B mid-training and 100B long-context tokens.
- **For you:** the same ratio gives about 430B for your 214M non-embedding parameters. Use their released 275M as a yardstick for your results.

## HobbyLM (Oct 2026)
[arXiv](https://arxiv.org/abs/2610.34582) · [PDF](../pdfs/hobbylm/paper.pdf)
- Settled design choices with one-change-at-a-time runs at 130M, run in parallel.
- Keeps fp32 master weights with bf16 autocast, and borrows its data loading from modded-nanogpt.
- Its models score above some older ones that saw many more tokens.
- **For you:** a good model for how to run and report your ablations.

## Smol Training Playbook (Hugging Face, Oct 2025)
[Web](https://huggingfacetb-smol-training-playbook.hf.space/) (not a PDF)
- Change one thing at a time and keep parameter counts comparable.
- Judge a change by loss and downstream scores together.
- Pack documents end to end with end-of-text tokens. Don't waste compute on padding.
- **For you:** read this before your first real experiment.

## Olmo 3 (Ai2, Dec 2025)
[arXiv](https://arxiv.org/abs/2512.13961) · [PDF](../pdfs/olmo3/paper.pdf)
- The full pipeline in the open: data, pretraining, SFT, DPO, RL.
- **For you:** a checklist of what a complete release records. Its sizes are 7B and 32B.
