# Data

## SmolLM2 (Feb 2025), the most relevant recipe
[arXiv](https://arxiv.org/abs/2502.02737) · [PDF](../pdfs/smollm2/paper.pdf)
- For 135M (2T tokens) and 360M (4T tokens), what worked best was DCLM filtered with the FineWeb-Edu classifier: drop score 0, downsample scores 1 and 2.
- Code and math (Stack-Edu, InfiMM-WebMath, FineMath) and Cosmopedia were mixed in from the start.
- **One stage** with consistently good data beat the multi-stage approach used for their 1.7B.
- Tokenizer: 49,152 entries.
- The public `stack-edu` release lists files without their text (checked 2026-12-25), so it can't be used directly.
- **For you:** copy this shape. Reusing their tokenizer is reasonable, but train your own once to learn how.

## FineWeb and FineWeb-Edu (2024)
[arXiv](https://arxiv.org/abs/2406.17557) · [PDF](../pdfs/fineweb/paper.pdf)
- Filtering and deduplication choices change model quality a lot.
- Deduplicating across all crawls at once backfired: it left more low-quality text in some crawls. Deduplicating each snapshot separately did better.
- The educational classifier gave a clear gain on knowledge and reasoning benchmarks.
- **For you:** start from their published data. Don't build your own crawl pipeline.

## DataDecide (Ai2, 2025)
[arXiv](https://arxiv.org/abs/2504.11393) · [PDF](../pdfs/datadecide/paper.pdf)
- Ranking datasets at about 150M picked the better one at 1B about 80% of the time.
- Likelihood-based scores (the probability of the right answer) predict better than accuracy at small scale.
- Some tasks are much harder to predict than others.
- **For you:** compare data mixes with short runs and likelihood metrics.
