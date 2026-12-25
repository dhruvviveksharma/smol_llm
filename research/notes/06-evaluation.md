# Evaluation

## During pretraining
- Watch validation loss, plus a few likelihood-scored benchmarks (DataDecide).
- Score multiple-choice questions by comparing the probability of each full answer ("cloze"), normalized by answer length in characters. The Smol Training Playbook uses this for small ablations because the lettered A/B/C/D format stays near random until much later in training.
- Keep a fixed set of prompts and read the outputs yourself after each run.

## For the chatbot
### How to report LLM-judge scores (2025)
[arXiv](https://arxiv.org/abs/2511.21140) · [PDF](../pdfs/judge-reporting/paper.pdf)
- An AI judge makes errors in a consistent direction, so raw win rates are biased.
- Label a small set by hand, measure how often the judge is right in each direction, correct the score and report a confidence interval.
- **For you:** label around 100 pairs yourself before trusting any judge (the number is my suggestion).
