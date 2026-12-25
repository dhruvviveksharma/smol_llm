# Architecture

## Attention Is All You Need (2017)
[arXiv](https://arxiv.org/abs/1706.03762) · [PDF](../pdfs/transformer/paper.pdf)
- Scaled dot-product attention, multiple heads, residual connections, feed-forward blocks.
- **For you:** learn the shapes. You will build a decoder only, with pre-normalization, not the original encoder-decoder.

## RoPE (2021)
[arXiv](https://arxiv.org/abs/2104.09864) · [PDF](../pdfs/rope/paper.pdf)
- Rotates queries and keys by a position-dependent angle, so attention sees relative position.
- **For you:** replaces nanoGPT's learned position table.

## GLU variants (2020)
[arXiv](https://arxiv.org/abs/2002.05202) · [PDF](../pdfs/glu-variants/paper.pdf)
- Gated feed-forward layers beat plain ReLU and GELU. SwiGLU and GEGLU were the best in its perplexity table.
- **For you:** use SwiGLU. It has three matrices instead of two, so shrink the hidden size to keep the parameter count.

## GQA (2023)
[arXiv](https://arxiv.org/abs/2305.13245) · [PDF](../pdfs/gqa/paper.pdf)
- Several query heads share one key/value head, giving a much smaller KV cache.
- The [Smol Training Playbook](https://huggingfacetb-smol-training-playbook.hf.space/) tested this at about 1.2B: 2 to 8 queries per KV head roughly matched full attention, while 16 or a single shared head did clearly worse.
- **For you:** 12 query heads with 4 KV heads.

## QK-norm (from HobbyLM's ablations, 2026)
[arXiv](https://arxiv.org/abs/2610.34582) · [PDF](../pdfs/hobbylm/paper.pdf)
- Apply RMSNorm per head to queries and keys before RoPE.
- At 130M over 3,000 steps, removing it raised validation loss by 0.80. Every other change tested moved it by 0.05 or less.
- **Caveats:** a sparse MoE model, trained with Muon, one run per variant. Test it in your dense model.

## Tied embeddings (Playbook)
- At about 1.2B, tied embeddings matched a larger untied model on most benchmarks. Spending the same parameters on untying and fewer layers did worse.
- **For you:** tie them, and keep the depth.

## Attention Residuals (Kimi, 2026)
[arXiv](https://arxiv.org/abs/2603.15031) · [PDF](../pdfs/attention-residuals/paper.pdf)
- Instead of adding every layer's output with weight 1, a layer attends over earlier layers' outputs. A block-wise version saves memory.
- Authors report lower loss than the baseline across their scaling sweep. The final model is 48B.
- **For you:** an optional experiment, later. It needs custom inference code.

## mHC (DeepSeek, Dec 2025)
[arXiv](https://arxiv.org/abs/2512.24880) · [PDF](../pdfs/mhc/paper.pdf)
- Widens the residual stream but constrains how streams mix, to keep training stable at scale.
- **For you:** skip for now. It targets large-scale training.
