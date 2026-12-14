# Smol (the app)

A menu-bar assistant that lives on your Mac. Press **⌃⌥Space** from any app, type a question, and a local model answers, with a screenshot of the window you were just in as context. Nothing leaves the machine.

## Run it

Needs macOS 14+, the Ollama app running, and the model pulled:

```bash
ollama pull gemma4:e4b-it-q4_K_M      # ~6.6 GB, one time
./build.sh && open build/Smol.app
```

A ✦ icon appears in the menu bar. It loads the model and keeps it warm (`keep_alive: -1`, about 4.3 GB resident); quitting the app unloads it.

### First run: two permissions

| Permission | Why | Required? |
|---|---|---|
| **Screen Recording** | screenshot of the frontmost window | for screen questions |
| **Accessibility** | read your *selected text* in the frontmost app | optional |

Use the menu-bar items or the "grant access…" chip in the panel. macOS may ask you to quit and reopen the app after granting.

The app is ad-hoc signed (no developer account). `build.sh` pins the signature's identity to the bundle id so a rebuild *should* keep your grant; if macOS forgets it after a rebuild, that's the cause, and a real signing identity fixes it.

## Using it

| Key | Action |
|---|---|
| ⌃⌥Space | open / close the panel (fresh screenshot each time) |
| ⏎ | ask |
| ⌘T | toggle **Fast** / **Think** |
| ⌘K | new conversation (keeps the same screenshot) |
| esc | close |

Follow-up questions keep the conversation and the original screenshot. Click the screen chip to turn the screenshot off for one question.

**Fast vs Think.** Fast answers in ~0.1 s after the screenshot is processed (about 1.5 s the first time for a new screenshot). Think reasons first (typically 2-8 s) and was more reliable on multi-step table questions in testing. The model decides how much to think, so simple questions barely think even in Think mode.

## How it works

`PanelController` (non-activating panel, so your app stays in front) → `ScreenCapturer` (ScreenCaptureKit window grab + Accessibility selection) → `ChatBuilder` (prompts + `<context>` block) → `OllamaClient` (Ollama's native `/api/chat`, streaming, `think`, `num_ctx` 8192).

Screen text is treated as **untrusted data**. In testing the model obeyed a planted "reply BANANA" line in thinking mode when the system prompt lacked an explicit instruction not to; `Prompts.swift` carries that instruction and `--selftest` checks it. The app is answer-only: it can't act on your machine.

## Privacy

- Screenshots go only to Ollama on `127.0.0.1` and are never written to disk.
- `~/Library/Application Support/Smol/interactions.jsonl` (owner-only) logs question, answer, app and window title, timing and your 👍/👎. This is the future fine-tuning dataset. Delete it any time (menu → Show interaction log in Finder).
- Don't summon it over a password manager or private window if the screen contents are sensitive: the screenshot is sent to the local model.

## Diagnostics

```bash
build/Smol.app/Contents/MacOS/Smol --selftest ../eval/synthetic/screen.png   # real request path vs Ollama
build/Smol.app/Contents/MacOS/Smol --snapshot out.png                        # render the panel headlessly
build/Smol.app/Contents/MacOS/Smol --panel-test                              # flash the real panel, print its state
```

Environment overrides: `SMOL_MODEL`, `SMOL_OLLAMA_URL`.

## Not done yet

- The hotkey is fixed at ⌃⌥Space (⌥Space is taken by Raycast on this machine).
- Context is the screenshot, window title and selected text. Full window text via Accessibility is not wired in.
- Phase 3 (recall: "what was I doing at 3pm?") is not started.
- No voice.
