# Post-training

**Order:** pretrain, then SFT, then DPO. Leave RL for later. SmolLM2's small models used SFT on a filtered SmolTalk (no function calling, fewer very hard examples) and then DPO on UltraFeedback.

## InstructGPT (2022)
[arXiv](https://arxiv.org/abs/2203.02155) · [PDF](../pdfs/instructgpt/paper.pdf)
- Demonstrations, then human rankings, then RL against a reward model.
- A 1.3B tuned model was preferred over the 175B base model.
- **For you:** the reason post-training matters so much.

## DPO (2023)
[arXiv](https://arxiv.org/abs/2305.18290) · [PDF](../pdfs/dpo/paper.pdf)
- A simple loss on (prompt, better answer, worse answer). No reward model.
- Paper defaults: beta 0.1, learning rate 1e-6 with a short warmup.
- **For you:** implement this yourself. The loss is only a few lines of maths.

## Tulu 3 (Ai2, 2024)
[arXiv](https://arxiv.org/abs/2411.15124) · [PDF](../pdfs/tulu3/paper.pdf)
- Summed the loss over tokens instead of averaging per batch, which removed a multi-GPU weighting problem and helped. The learning rate must be re-tuned if you switch.
- SFT for 2 epochs; longer did not help.
- Learning rates were small: 5e-6 SFT for 8B, 2e-7 for final DPO. These are for large models, so sweep your own.
- **For you:** the best recipe reference for this stage.

## GRPO (DeepSeekMath, 2024) and DeepSeek-R1 (2025)
[GRPO](https://arxiv.org/abs/2402.03300) · [PDF](../pdfs/grpo-deepseekmath/paper.pdf) · [R1](https://arxiv.org/abs/2501.12948) · [PDF](../pdfs/deepseek-r1/paper.pdf)
- RL with rewards that can be checked, such as a correct maths answer. GRPO needs no value model.
- R1 also shows that reasoning traces can be distilled into smaller models.
- **For you:** a later experiment on arithmetic. Don't expect broad reasoning at 252M.
