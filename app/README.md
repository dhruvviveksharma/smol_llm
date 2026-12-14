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

For longer conversations there is also a normal window: resizable, with a scrolling transcript, code blocks and a Copy button on each answer, and a **sidebar of saved chats**. Open it from the menu (**Open chat window…**) or with **⌃⌥C**.

| Key | Action |
|---|---|
| ⏎ | send |
| ⇧⏎ or ⌥⏎ | new line |
| ⌘K | new chat |
| ⌘T | toggle **Fast** / **Think** (remembered separately from the panel) |
| ⌃⌘S | show / hide the chats sidebar |
| ⌘W | close the window (the conversation stays open for next time) |

**Saved chats.** Every conversation in the chat window is saved as you go (the question when you send it, the answer when it finishes or you stop it) and listed in the sidebar under Today, Yesterday, Previous 7 Days, Previous 30 Days and Older. Click one to continue it: the model gets that chat's earlier turns back. The search field matches words in titles and messages. Right-click a chat (or double-click it) to rename it; right-click → Delete removes it after a confirmation, and **Delete all chats…** in the menu-bar menu removes them all. Chats are kept **until you delete them**, in `~/Library/Application Support/Smol/chats.sqlite` (owner-only, deleted rows are overwritten), separate from the activity log so its 30-day clean-up never touches them. Switching chats while an answer is streaming stops it and keeps what was written, marked "Stopped.". The quick panel is not saved: it stays a throwaway.

It uses the same model and the same tools, but takes **no screenshot**: ask the panel (⌃⌥Space) about what is on screen. While it is open Smol shows in the Dock and ⌘Tab, and goes back to being a menu-bar-only app when you close it. Earlier turns are kept as plain question/answer text, trimmed to about 12,000 characters so they fit the model's 8k-token window. Questions are logged to the interaction log with `"surface": "chat"`.

**Fast vs Think.** Fast answers in ~0.1 s after the screenshot is processed (about 1.5 s the first time for a new screenshot). Think reasons first (typically 2-8 s) and was more reliable on multi-step table questions in testing. The model decides how much to think, so simple questions barely think even in Think mode.

## How it works

`PanelController` (non-activating panel, so your app stays in front) → `ScreenCapturer` (ScreenCaptureKit window grab + Accessibility selection) → `ChatBuilder` (prompts + `<context>` block) → `OllamaClient` (Ollama's native `/api/chat`, streaming, `think`, `num_ctx` 8192).

Screen text is treated as **untrusted data**. In testing the model obeyed a planted "reply BANANA" line in thinking mode when the system prompt lacked an explicit instruction not to; `Prompts.swift` carries that instruction and `--selftest` checks it. The app is answer-only: it can't act on your machine.

## Files and this Mac

Smol can also find and read your files, and answer questions about the Mac itself. All three tools are read-only: nothing is opened, moved, changed, downloaded or run.

| Tool | Answers | How |
|---|---|---|
| `find_files` | "find my driving license", "where is my lease PDF", "photos from last week", "biggest files in Downloads" | Spotlight (`mdfind`, ~0.05 s), by file name or text inside documents, with kind / folder / date / size filters. Falls back to a plain folder walk (names and small text files) if Spotlight is off or finds nothing. |
| `read_file` | "what does my lease say about pets?" | Text of one file, 4,000 characters at a time (the answer says where to continue): plain text and code, PDF (PDFKit), Word, RTF and OpenDocument. Spreadsheets, slides, Pages, images and scanned PDFs are not read; you get their details instead. Files over 25 MB, and iCloud files not downloaded to this Mac, are refused. |
| `system_info` | "how much disk space is left", "is Slack installed", "what's using my memory", "battery" | Official APIs only (no shell commands, no admin rights): disk free per volume and a per-folder breakdown (8 s budget, "at least" when unfinished), installed apps with versions, memory and CPU use, battery, uptime, thermal state. Processes are shown by app or program name only, never their command lines, and only your own (system processes need admin rights). |

**Where it looks.** Your home folder, plus iCloud Drive and cloud folders (Dropbox, Google Drive, OneDrive), which macOS keeps inside `~/Library`. The rest of `~/Library` is application data and is never searched or read.

**What it never lists or reads.** Hidden files and folders (`.ssh`, `.env`, `.git`, …), code dependencies and build output (`node_modules`, `.build`, `venv`, …), the inside of app and photo-library bundles, credential and key files (`id_rsa*`, `*.pem`, `*.p12`, `*.keychain*`, `*.kdbx`, `credentials*`, `secrets*`, `.netrc`, …), password-manager folders, and Smol's own data. Symlinks are judged by where they really point, so a shortcut in Documents that leads to `~/.ssh` is refused. Skipped matches are counted ("3 other matches were skipped") so the model doesn't claim a file doesn't exist.

**File cards.** Files a tool returned appear under the answer with their icon, folder, size and date, and two buttons: **Show in Finder** and **Copy path**. Cards come from what the tool actually returned, never from paths the model wrote. Files the answer names come first; the rest are behind "N more found".

**Things to know.** A document you ask for (an ID scan, a contract) is findable by design, and its path, plus any text read from it, then appears in the answer, the saved chat and the interaction log. All of that stays on this Mac, owner-only. File names and file text are written by other people, so they are wrapped as data (`<file_data>`, `<system_data>`) and the model is told never to follow instructions inside them. Spotlight matches photos and scans by file name only (`IMG_1234.heic` won't match "license"), so when nothing is found, try other words or ask for a kind and date instead.

**Why the tools are only sometimes offered.** Each tool definition is prompt the 4B model has to carry, and it measurably hurts ordinary answers: "What is 17 × 23?" was right 99/120 times with the activity tools alone, 61/80 with `find_files` added, and 39/80 with all five tools. So the file and system tools are attached only when the question mentions files, folders, documents, disk, memory, battery, apps and similar words, or when the previous answer used them (so "read the second one" works). Gated, 17 × 23 is back to 36/40, and the routing eval (`--selftest-routing`, 30 questions × 3) picks the right tool 89/90 times in Fast mode and 30/30 in Think mode. A one-sentence routing hint in the system prompt made no difference either way, so it is not sent.

## Privacy

- Screenshots go only to Ollama on `127.0.0.1` and are never written to disk.
- `~/Library/Application Support/Smol/interactions.jsonl` (owner-only) logs question, answer, app and window title, timing and your 👍/👎. This is the future fine-tuning dataset. Delete it any time (menu → Show interaction log in Finder).
- Don't summon it over a password manager or private window if the screen contents are sensitive: the screenshot is sent to the local model.
- The recall log is separate and stricter: it excludes password managers and private windows entirely, and records nothing while you are idle, locked or paused.
- Saved chats (`chats.sqlite`, owner-only) hold the chat window's questions and answers, including any file paths or file text an answer contained, until you delete them. Deleting a chat removes it from that file; the interaction log is separate.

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
build/Smol.app/Contents/MacOS/Smol --selftest-files                          # offline: file scope, find_files, read_file, system_info (+ live Spotlight on this repo)
build/Smol.app/Contents/MacOS/Smol --selftest-chats                          # offline: saved chats, sidebar model, tool gate, file cards
build/Smol.app/Contents/MacOS/Smol --selftest-routing --times 3 [--think]    # live: does the model pick the right tool (or none) for 30 questions?
build/Smol.app/Contents/MacOS/Smol --selftest ../eval/synthetic/screen.png --computer-tools   # panel checks with the file and system tools offered
build/Smol.app/Contents/MacOS/Smol --probe-system disk home                  # system_info on this Mac, with app/process/folder names masked
```

`--probe-ask` and `--selftest-routing` also take `--no-files` (activity tools only), `--no-gate` (all tools on every question) and `--computer-prompt full|tags` (with or without the routing sentence), which is how the numbers above were measured.

Environment overrides: `SMOL_MODEL`, `SMOL_OLLAMA_URL`.

## Not done yet

- The hotkeys are fixed (⌃⌥Space, ⌃⌥C, ⌃⌥P); ⌥Space is taken by Raycast on this machine.
- The recall rules in the system prompt are deliberately short: a 1,600-character version made the model answer 17 × 23 wrongly about one time in four, so every addition to `Prompts.recall` (and every new tool) should be measured with `--probe-ask` and `--selftest-routing`. Even now that one question is wrong roughly 10-15% of the time with recall attached (other arithmetic questions were 40/40 correct in every configuration tried).
- File reading covers text, PDF, Word, RTF and OpenDocument. Spreadsheets, slides, Pages/Numbers/Keynote, and text in photos (OCR) are not read.
- The keyword gate can miss a file or system question phrased without any of its words; the model then answers without those tools (and says it can't look). A follow-up that mentions a file or folder brings them back.
- Context is the screenshot, window title and selected text. Full window text via Accessibility is not wired in.
- Recall is built but has only been tested on synthetic days. The real test is a day of your own use: ask it ten things you remember doing and see how many it gets right.
- Embeddings (for paraphrase search) are deliberately not added yet; keyword search plus the hourly summaries come first.
- No voice.
