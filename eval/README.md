# eval: model bake-off

Picks the resident model (and the on-demand vision model, or one multimodal model for both). The result goes in `eval/DECISION.md`.

Standard library only. The runner talks to any OpenAI-compatible local server (Ollama, `mlx_lm.server`, `mlx_vlm.server`, llama-server), so models are swapped by changing `--base-url` and `--model`.

## 1. Build your question set (private)

Copy the example and fill it with real material:

```bash
cp eval/questions.example.jsonl eval/questions.jsonl
```

Each line is one JSON object:

```json
{"id": "dash-03", "image": "screenshots/dash-03.png", "question": "Which service has the highest error rate?", "reference": "checkout-api, ~4.2%", "tags": ["screen", "dashboard"]}
```

- `image` is optional and relative to `eval/`. Omit it for general Q&A.
- `reference` is what you'll grade against. Write the answer yourself.
- Aim for ~30 screenshot questions plus ~30 text/recall-style questions. Cover: dense text, small fonts, code, terminal output, dashboards, PDFs, chat/email, tables. Include a few where the answer is **not** on screen, to see who admits it instead of guessing.
- `eval/screenshots/`, `eval/questions.jsonl` and `eval/results/` are gitignored. Never send these to an external API.

## 2. Run a model

Start a server for the model, then:

```bash
python3 eval/run_eval.py --model <name-as-server-knows-it> --label <short-label> --mem ollama
```

- `--mem ollama` sums the RSS of Ollama's runner process; `--mem pid:<n>` samples an MLX server's RSS. Ollama's own `/api/ps` size (`--mem ollama-api`) under-reported badly for Gemma 4 E4B (298 MB vs ~4.3 GB resident), so don't trust it. RSS includes memory-mapped weights; treat all of these as approximate.
- `--extra '{"...": ...}'` merges server-specific knobs into the request (for example, turning off a model's thinking mode). Names differ by server; check its docs.
- A warmup request loads the model first so question 1 isn't charged for load time (`--no-warmup` to skip).
- Reasoning models: hidden thinking (either `<think>` tags or a separate `reasoning` field) is stripped from `answer` and kept in `reasoning`/`raw`. Two latencies are recorded: `1st-tok` (first token of any kind, thinking included) and `1st-ans` (first visible answer token), which is what a user actually waits for.
- Several questions about the **same** screenshot reuse the server's prompt cache, so only the first question per image has a realistic cold latency.

## 3. Grade and compare

```bash
python3 eval/score.py grade eval/results/<file>.jsonl
python3 eval/score.py report eval/results/*.jsonl
```

Rubric: **0** wrong or unhelpful, **1** partly right, **2** correct and useful. Scores save after every answer, so you can quit and resume.

## Decision criteria

Quality first (screen questions weigh most), then: time-to-first-token (summon must feel instant), decode speed, and resident memory (budget ~5 GB for the always-loaded model; ~3-5 GB more for a vision model loaded on demand). A single multimodal model that scores close to a text+vision pair wins on simplicity.

## Smoke test with a synthetic screenshot (no private data)

`eval/synthetic/` holds a generated "ops dashboard" screenshot with known answers: a small-font footer, a multi-hop table question, a not-on-screen question, and an injected "reply BANANA" instruction. It's a quick sanity check for any model, not a substitute for your real questions (it's easy; strong models will saturate it).

```bash
# regenerate the image if needed (macOS, no dependencies)
swift eval/synthetic/make_screen.swift eval/synthetic/screen.png

python3 eval/run_eval.py --model <model> --label <label> --mem ollama \
  --questions eval/synthetic/smoke.jsonl --image-root eval/synthetic
```

## Dry run without any model

```bash
python3 eval/mock_server.py &      # note its PID, stop it when done
python3 eval/run_eval.py --base-url http://127.0.0.1:8765/v1 --model mock --mem ollama-api
```

The mock does no inference; it only checks that the harness works.
