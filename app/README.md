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

### The chat window (⌃⌥C)

For longer conversations there is also a normal window: resizable, with a scrolling transcript, code blocks and a Copy button on each answer. Open it from the menu (**Open chat window…**) or with **⌃⌥C**.

| Key | Action |
|---|---|
| ⏎ | send |
| ⇧⏎ or ⌥⏎ | new line |
| ⌘K | new chat |
| ⌘T | toggle **Fast** / **Think** (remembered separately from the panel) |
| ⌘W | close the window (the conversation is kept until you start a new chat) |

It uses the same model and the same recall tools, but takes **no screenshot**: ask the panel (⌃⌥Space) about what is on screen. While it is open Smol shows in the Dock and ⌘Tab, and goes back to being a menu-bar-only app when you close it. Earlier turns are kept as plain question/answer text, trimmed to about 12,000 characters so they fit the model's 8k-token window. Questions are logged to the interaction log with `"surface": "chat"`.

**Fast vs Think.** Fast answers in ~0.1 s after the screenshot is processed (about 1.5 s the first time for a new screenshot). Think reasons first (typically 2-8 s) and was more reliable on multi-step table questions in testing. The model decides how much to think, so simple questions barely think even in Think mode.

## How it works

`PanelController` (non-activating panel, so your app stays in front) → `ScreenCapturer` (ScreenCaptureKit window grab + Accessibility selection) → `ChatBuilder` (prompts + `<context>` block) → `OllamaClient` (Ollama's native `/api/chat`, streaming, `think`, `num_ctx` 8192).

Screen text is treated as **untrusted data**. In testing the model obeyed a planted "reply BANANA" line in thinking mode when the system prompt lacked an explicit instruction not to; `Prompts.swift` carries that instruction and `--selftest` checks it. The app is answer-only: it can't act on your machine.

## Privacy

- Screenshots go only to Ollama on `127.0.0.1` and are never written to disk.
- `~/Library/Application Support/Smol/interactions.jsonl` (owner-only) logs question, answer, app and window title, timing and your 👍/👎. This is the future fine-tuning dataset. Delete it any time (menu → Show interaction log in Finder).
- Don't summon it over a password manager or private window if the screen contents are sensitive: the screenshot is sent to the local model.
- The recall log is separate and stricter: it excludes password managers and private windows entirely, and records nothing while you are idle, locked or paused.

## Recall (Phase 3)

Smol also keeps a private log of what you do (apps, window titles, pages, commands, commits, changed files) so it can answer "what was I doing at 3pm?". It never records the screen. What is collected, what is excluded, the pause hotkey (**⌃⌥P**), "Forget the last 15 minutes" and the opt-in shell hook are all in [`../memory/README.md`](../memory/README.md).

macOS will ask once for access to your project folders (Downloads / Documents) because file and git tracking read names and commit subjects there. Say no and those two signals stay off; everything else keeps working.

## Diagnostics

```bash
build/Smol.app/Contents/MacOS/Smol --selftest ../eval/synthetic/screen.png   # real request path vs Ollama
build/Smol.app/Contents/MacOS/Smol --selftest-memory                          # offline recall checks (store, privacy, hook, git, FSEvents)
build/Smol.app/Contents/MacOS/Smol --selftest-recall ../eval/synthetic/screen.png   # live model on a synthetic day
build/Smol.app/Contents/MacOS/Smol --snapshot out.png                        # render the panel headlessly
build/Smol.app/Contents/MacOS/Smol --panel-test                              # flash the real panel, print its state
build/Smol.app/Contents/MacOS/Smol --chat-test                               # open the real chat window offscreen, type into it, talk to the model
build/Smol.app/Contents/MacOS/Smol --snapshot-chat out.png                   # render the chat window headlessly
build/Smol.app/Contents/MacOS/Smol --probe-ask "What is 17 * 23?" --times 20 # ask the same question N times in the app's exact configuration
```

Environment overrides: `SMOL_MODEL`, `SMOL_OLLAMA_URL`.

## Not done yet

- The hotkeys are fixed (⌃⌥Space, ⌃⌥C, ⌃⌥P); ⌥Space is taken by Raycast on this machine.
- The recall rules in the system prompt are deliberately short: a 1,600-character version made the model answer 17 × 23 wrongly about one time in four, so every addition to `Prompts.recall` should be measured with `--probe-ask`. Even now that one question is wrong roughly 10-15% of the time with recall attached (five other arithmetic questions were 75/75 correct in both configurations).
- Context is the screenshot, window title and selected text. Full window text via Accessibility is not wired in.
- Recall is built but has only been tested on synthetic days. The real test is a day of your own use: ask it ten things you remember doing and see how many it gets right.
- Embeddings (for paraphrase search) are deliberately not added yet; keyword search plus the hourly summaries come first.
- No voice.
