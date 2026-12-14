# smol_llm

An always-on, fully local, screen-aware assistant for macOS. Summon it with a hotkey, ask about what's on screen or what you were doing earlier, and nothing leaves the machine.

Built by **assembling** a pretrained small open model with capture, memory and a thin app, not by training one. A from-scratch training track (`learn/`) comes later, purely for learning.

## Components

| Part | Job | Where |
|---|---|---|
| Eyes | on-summon screenshot (now); optional continuous capture later | `app/` (Screenpipe stays an optional later step) |
| Memory | activity log, search, hourly summaries, recall tools | `app/Sources/Smol/Activity/`, `memory/` |
| Brain | resident small model, vision on demand | `brain/` |
| Summon | menu-bar app, hotkey overlay | `app/` |

## Status

- [x] Phase 1 harness: `eval/` (model bake-off)
- [x] Phase 1: model chosen, provisional: Gemma 4 E4B (`eval/DECISION.md`)
- [x] Phase 2: "Ask" app built (`app/`, see `app/README.md`); needs real-world use
- [x] Phase 3: Recall built without screen recording (`memory/README.md`); needs a day of real use to judge
- [x] Files and this Mac: find and read files, disk/apps/memory/battery facts, saved chats with a sidebar (`app/README.md`)
- [ ] Phase 3b: optional Screenpipe adapter for on-screen text, only if recall misses show it is needed
- [ ] Phase 4: always-on polish

See `eval/README.md` to run the bake-off.

## Privacy rules

- v1 is answer-only: no actions on your machine. Screen text is untrusted input.
- Real screenshots, your questions and model outputs are gitignored. Do not send them to any external API.
