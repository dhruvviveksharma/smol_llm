# Research notes for a ~252M model

Written 2026-12-25. PDFs are in `pdfs/<name>/paper.pdf` (git-ignored). Notes are summaries in my own words, from targeted reading of the sections that matter, not cover to cover. **No paper here reports a result at exactly 252M.** Check any number against the paper before you rely on it.

| Notes | Read it when |
|---|---|
| [1. Architecture](notes/01-architecture.md) | Writing `model.py` |
| [2. Optimizer and schedule](notes/02-optimizer.md) | Writing the training loop |
| [3. Data](notes/03-data.md) | Building the data pipeline |
| [4. Scaling and small models](notes/04-scaling-small-models.md) | Sizing runs and planning experiments |
| [5. Post-training](notes/05-post-training.md) | Turning the base model into a chatbot |
| [6. Evaluation](notes/06-evaluation.md) | Comparing runs |
| [7. Frontier reports](notes/07-frontier-reports.md) | Following the field |

## A starting recipe (my suggestion, to be tested)

| Choice | Start with | Why |
|---|---|---|
| Size | 34 layers, width 768, FFN 2048, about 251.7M total (214M without embeddings) | Deep and narrow |
| Attention | 12 query heads, 4 key/value heads, RoPE, QK-norm | Playbook, HobbyLM |
| Blocks | RMSNorm, SwiGLU, tied embeddings | GLU paper, Playbook |
| Optimizer | Muon for hidden matrices, AdamW for the rest | Muon papers; compare against AdamW alone |
| Schedule | Warmup, stable, decay | SmolLM2, HobbyLM |
| Data | Educationally filtered DCLM plus code and math, one stage | SmolLM2 |
| Tokens | Up to 500B, after a speed test | See scaling notes |
| Chat | SFT, then DPO | SmolLM2, Tulu 3 |

## Test these first, one at a time
1. QK-norm on and off.
2. Muon against AdamW.
3. Two data mixes.
4. Attention Residuals, only after the baseline is solid.
