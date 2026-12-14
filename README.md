# smol_llm

An always-on, fully local, screen-aware assistant for macOS. Summon it with a hotkey, ask about what's on screen or what you were doing earlier, and nothing leaves the machine.

Built by **assembling** a pretrained small open model with capture, memory and a thin app, not by training one. A from-scratch training track (`learn/`) comes later, purely for learning.

## Components

| Part | Job | Where |
|---|---|---|
| Eyes | screen/accessibility capture | Screenpipe first (Phase 3), own Swift capture later |
| Memory | search + activity summaries | `memory/` |
| Brain | resident small model, vision on demand | `brain/` |
| Summon | menu-bar app, hotkey overlay | `app/` |

## Status

- [x] Phase 1 harness: `eval/` (model bake-off)
- [x] Phase 1: model chosen, provisional: Gemma 4 E4B (`eval/DECISION.md`)
- [x] Phase 2: "Ask" app built (`app/`, see `app/README.md`); needs real-world use
- [ ] Phase 3: Recall
- [ ] Phase 4: always-on polish

See `eval/README.md` to run the bake-off.

## Privacy rules

- v1 is answer-only: no actions on your machine. Screen text is untrusted input.
- Real screenshots, your questions and model outputs are gitignored. Do not send them to any external API.
