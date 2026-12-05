![Antigravity sending a parser review to Codex Desktop over the native queue](assets/hero-bridge.svg)

# neon-astra

**Give your coding agent a second opinion without switching windows.** Gemini 4 Neon in Antigravity can send a prompt directly to GPT-6.2 Astra in an existing Codex Desktop chat, keep working, and pick up the reply alongside a Git diff. Claude Code, Cursor, or any agent with a macOS shell can be the sender.

One Swift executable calls `codex queue` and watches for the reply with `kqueue`. The bridge takes zero screenshots, spends zero vision tokens on screen captures, leaves the clipboard alone, and never activates either window.

## 1. Install from source

You'll need macOS, Apple's Swift compiler (`xcode-select --install`), and a signed-in Codex Desktop chat. Run `codex queue --help` to check that your local CLI supports the queue command.

```sh
git clone https://github.com/JamesWeatherhead/neon-astra && cd neon-astra && ./install.sh
```

The installer compiles with `swiftc -O` and places the binary in `~/.local/bin`. If that directory is outside your shell's search path, run `export PATH="$HOME/.local/bin:$PATH"`.

![Terminal showing the install command and selected lines of status output](assets/install-terminal.svg)

## 2. Pick a chat and send a turn

```sh
astra-bridge status
astra-bridge send -d "$PWD" 'Review the parser. Which input would you test first?'
```

By default, the bridge selects the last valid entry in the local Codex session index. Check the ID in `status` or pin a chat with `--thread <id>` or `ASTRA_THREAD`. The receiving chat supplies the model and permissions. Both agents need access to the shared directory.

The blocking call prints the reply, elapsed time, and workspace summary. Use `-f prompt.txt` for a longer handoff or pipe a prompt through stdin.

## 3. Keep working while Codex replies

```sh
astra-bridge send --no-wait -d "$PWD" 'Review the documentation examples against the CLI.'
astra-bridge diff -d "$PWD" -m 10
```

`--no-wait` prints the thread ID and a unique reply path under `~/.astra-bridge/turns/`. The receiving agent writes a temporary file ending with the line `<!--DONE-->` and renames it into place. Both blocking commands sleep in `kqueue` between filesystem events. A timeout (default 300 seconds, exit code 2) ends the local wait. The receiver can still finish.

![Finder and Terminal showing a shared checkout, the completed reply, and a Git diff stat](assets/workflow-handoff.svg)

With `-d`, a blocking send includes `git status --short`, unstaged `git diff --stat`, and up to 40 recently modified file paths. The report can include concurrent edits. Give parallel writers separate worktrees and separate chats.

## Zero-Token Reactive Wakeup

Run a blocking `send` as an orchestrator background task for one turn. For parallel turns, dispatch each with `send --no-wait`, keep its printed `REPLY_FILE`, and run one background task with all the paths:

```sh
astra-bridge wait "$review_reply" "$docs_reply" -d "$PWD" -t 420
```

Never poll in a loop. In an agent host with background-task completion notifications, let process exit wake the orchestrator automatically. The waiting agent spends zero LLM tokens while asleep. Each completed reply prints once, including replies already on disk. Exit 0 means all replies arrived. Exit 2 lists the outstanding paths so you can resume waiting without resending. Optional `--stream` writes a heartbeat to stderr every ten seconds.

## Drop into any agent

After setup, paste these five lines into `AGENTS.md`, `CLAUDE.md`, a Cursor rule, or Antigravity’s project instructions.

```text
When asked to delegate to Astra, use astra-bridge from the shared checkout.
Run `astra-bridge status` and check the target chat has GPT-6.2 Astra selected in Desktop.
Run `astra-bridge send -d "$PWD" 'Review the staged diff for regressions.'`, replacing the prompt with the task.
For background work, add `--no-wait` and keep the printed REPLY_FILE path.
Run `astra-bridge wait "$REPLY_FILE"` as a background task and let process exit wake you. Never poll in a loop.
```

Agents with skill discovery can also use the [drop-in skill](skills/astra-bridge/SKILL.md).

## What changed across four prototypes?

Recorded on the development Mac. Queue latency measures submission. Total time includes the model's turn. Wakeup measures detection once the reply is ready.

| Prototype | Send or queue | End to end | Reply detection | Desktop impact |
| --- | ---: | ---: | --- | --- |
| v0 · Python, 4 × osascript, two-file handoff | ~2,000 ms | 9.8–10.1 s | 1 s poll | Steals focus |
| v1 · Swift, 1 × osascript, one-file handoff | 1,007 ms | 4.34 s | 25 ms poll | Steals focus |
| v2 · Swift CGEvent + kqueue | 187 ms | 4.74 s | kqueue | Steals focus |
| **v3 · codex queue + kqueue** | **~536 ms** | **5.13 s** | **<1 ms wakeup** | **0 focus steals, 0 clipboard touches, 0 screenshots** |

The 5.13 s measurement was a single silent turn asking Astra to reply `OK`. Reproduce the `kqueue` wakeup and parallel barrier numbers locally with `./scripts/bench.sh 20` (20-trial reference run: **0.90 ms min**, **1.21 ms median**, **3.56 ms p95**, **3.32 ms** 3-worker parallel barrier — **413× faster detection** than a 1 s polling loop, with **0 idle LLM tokens** and **0.0% idle CPU**).

## Why not API, codex exec, or computer use?

- **Why not the API?** The target is a model selected from the Codex Desktop catalog. The bridge uses that signed-in chat even when the same model is unavailable to the caller through the API.
- **Why not `codex exec`?** Use it for headless jobs. Here the destination is an open Desktop conversation with its existing context and settings. One native Swift executable queues the turn and watches for the reply with `kqueue`, with no third-party libraries.
- **Why not computer use?** Screenshot-driven automation spends vision tokens reading the screen, and bringing a chat forward to type can steal focus. The queue and reply file let the foreground app keep keyboard input.

## Dogfooding: this repo built itself

Gemini 4 Neon ran this from the parent of the shared checkout:

```sh
astra-bridge send --stream -t 420 -d neon-astra -f prompt.txt
```

> Queued silently in 532ms -> total=203.36s, 9 files created, compiled, verified, and pushed while the user browsed HN undisturbed.

*Built, illustrated, and published autonomously by Gemini 4 Neon delegating in the background to GPT-6.2 Astra via this very bridge.*

[MIT License](LICENSE)
