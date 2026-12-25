# Optimizer and schedule

## Muon
[Keller Jordan's post](https://kellerjordan.github.io/posts/muon/) (read this first)
- Takes momentum, makes it roughly orthogonal with a few Newton-Schulz steps, and uses that as the update for 2D hidden weights.
- Embeddings, output head and vectors stay on AdamW.

## Muon is Scalable (Moonshot, Feb 2025)
[arXiv](https://arxiv.org/abs/2502.16982) · [PDF](../pdfs/muon-scalable/paper.pdf)
- Plain Muon let weights grow too large in long runs. Adding AdamW-style **weight decay** fixed this.
- Scale the update by `0.2 * sqrt(max(rows, cols))` so AdamW's learning rate and weight decay carry over.
- 5 Newton-Schulz steps and momentum 0.95.
- Their appendix says weight decay on the RMSNorm scale was important for stability. Many codebases exclude it, so watch this.
- Authors claim about 2x compute efficiency over AdamW. Their own test of weight decay used an 800M model on 100B tokens.

## Settings other people used

| Source | Model | Learning rate | Batch (tokens) | Schedule |
|---|---|---|---|---|
| [HobbyLM](https://arxiv.org/abs/2610.34582) | 130M to 500M MoE | Muon 0.02, AdamW 3e-4 | 262k (scale LR by sqrt of batch ratio) | 100 warmup steps, stable, linear decay over last 40% to 0.1x |
| [SmolLM2](https://arxiv.org/abs/2502.02737) | 135M, 360M | 3e-3 | not stated | Warmup-stable-decay, 20% decay |
| [Olmicro](../pdfs/olmicro/paper.pdf) | 275M hybrid | AdamW 8e-3 | 2.6M | 2,000 warmup, cosine to 10%, then linear to 0 |

These differ by a lot because batch size, model and optimizer differ. **Sweep the learning rate yourself** on short runs.

Olmicro's other settings: AdamW betas 0.9 and 0.95, weight decay 0.1 (none on embeddings), gradient clipping at 1.0.

## Qwen3.8-Next on Muon (Aug 2026)
[arXiv](https://arxiv.org/abs/2608.30320) · [PDF](../pdfs/qwen3.8-next/paper.pdf)
- Keeps embeddings, output head and MoE router on AdamW.
- Splits fused matrices before orthogonalizing them. This matters if you fuse q, k, v into one layer.
- Uses 8 Newton-Schulz steps for stability.
- With Muon, its scaling-law fit preferred a larger batch and learning rate. Large model, so treat as a hint.
