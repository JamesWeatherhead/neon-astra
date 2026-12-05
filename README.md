![Antigravity sends a prompt over codex queue and wakes on the reply through kqueue](assets/hero-bridge.svg)

# neon-astra

<p align="center">
  <img alt="macOS arm64 + x86_64" src="https://img.shields.io/badge/macOS-arm64%20%2B%20x86__64-31383c?style=flat-square&amp;labelColor=202426">
  <img alt="Swift · 85 KB" src="https://img.shields.io/badge/Swift-85%20KB-293c37?style=flat-square&amp;labelColor=202426">
  <a href="https://github.com/JamesWeatherhead/neon-astra/releases/tag/v1.0.0"><img alt="Release v1.0.0" src="https://img.shields.io/badge/Release-v1.0.0-293b50?style=flat-square&amp;labelColor=202426"></a>
  <a href="LICENSE"><img alt="MIT License" src="https://img.shields.io/badge/License-MIT-31383c?style=flat-square&amp;labelColor=202426"></a>
</p>

**Give your coding agent a second opinion without switching windows.** Gemini 4 Neon in Antigravity can send a prompt directly to GPT-6.2 Astra in an existing Codex Desktop chat, keep working, and pick up the reply alongside a Git diff. Claude Code, Cursor, or any agent with a macOS shell can be the sender.

One Swift executable calls `codex queue` and watches for the reply with `kqueue`. The bridge takes zero screenshots, spends zero vision tokens on screen captures, leaves the clipboard alone, and never activates either window.

## 1. Install on macOS

Open a signed-in Codex Desktop chat. Run `codex queue --help` to check that your local CLI supports the queue command.

```sh
git clone https://github.com/JamesWeatherhead/neon-astra && cd neon-astra && ./install.sh
```

The installer puts the prebuilt binary for your Mac in `~/.local/bin`. If the binary is unavailable, it falls back to `swiftc -O`. Use `./install.sh --from-source` to compile locally. If that directory is outside your shell's search path, run `export PATH="$HOME/.local/bin:$PATH"`.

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

> [!TIP]
> Run blocking `send` or `wait` as a background task. Let process exit wake the orchestrator automatically. Never poll in a loop: a host with completion notifications spends zero LLM tokens while the waiting agent sleeps.

For parallel turns, dispatch each with `send --no-wait`, keep its printed `REPLY_FILE`, and run one background task with all the paths:

```sh
astra-bridge wait "$review_reply" "$docs_reply" -d "$PWD" -t 420
```

Each completed reply prints once, including replies already on disk. Exit 0 means all replies arrived. Exit 2 lists the outstanding paths so you can resume waiting without resending. Optional `--stream` writes a heartbeat to stderr every ten seconds.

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

<details><summary>MCP server config (Antigravity / Claude Code / Cursor)</summary>

```json
{
  "mcpServers": {
    "astra-bridge": {
      "command": "astra-bridge",
      "args": ["mcp"]
    }
  }
}
```

If your desktop client cannot find the command, set `command` to the absolute path printed by `command -v astra-bridge`.

</details>

## What changed across four prototypes?

Recorded on the development Mac. Queue latency measures submission. Total time includes the model's turn. Wakeup measures detection once the reply is ready.

| Prototype | Send or queue | End to end | Reply detection | Desktop impact |
| --- | ---: | ---: | --- | --- |
| v0 · Python, 4 × osascript, two-file handoff | ~2,000 ms | 9.8–10.1 s | 1 s poll | Steals focus |
| v1 · Swift, 1 × osascript, one-file handoff | 1,007 ms | 4.34 s | 25 ms poll | Steals focus |
| v2 · Swift CGEvent + kqueue | 187 ms | 4.74 s | kqueue | Steals focus |
| **v3 · codex queue + kqueue** | **~536 ms** | **5.13 s** | **<1 ms wakeup** | **0 focus steals, 0 clipboard touches, 0 screenshots** |

The 5.13 s measurement was a single silent turn asking Astra to reply `OK`.

## Five-dimension empirical benchmark (`./scripts/bench.sh 20`)

![Benchmark timings on a shared log scale for wakeup detection, stall detection, archive extraction, and four-worker fanout](assets/benchmark-chart.svg)

| Dimension | Capability | Measured Result | Baseline Comparison |
| --- | --- | --- | --- |
| **Wakeup** | `kqueue` event watcher | **0.89 ms min · 1.17 ms median · 2.49 ms p95** | **428× faster** than 1 s poll · 0 idle LLM tokens · 0.0% idle CPU |
| **Composability** | `--json` + native `astra-bridge mcp` (stdio JSON-RPC 2.0) | **9.32 ms** 3-call MCP cold boot (4 tools) | **2.8× faster** than minimal Python JSON-RPC · 0 parse errors |
| **Reliability** | Activity-aware `--idle-timeout` | **360 ms** stall fail (exit `3`) · **0 false timeouts** on active edits | **834× faster** than 300 s blind timeout |
| **Throughput** | `astra-bridge fanout --worktree` | **414 ms** for 4 concurrent workers (**6.70 ms** barrier join) | **3.87×** wall-clock throughput vs 1,600 ms sequential |
| **Safety** | `--checkpoint` + `astra-bridge rollback` | **35.5 ms** snapshot · **400.3 ms** rollback | **100% SHA256 byte-exact** recovery of tracked + uncommitted edits |
| **Distribution** | Prebuilt release tarball (`85 KB`) in `install.sh` | **15.0 ms** extract | **298× faster** than 4,463 ms `swiftc -O` compile · no Xcode CLT needed |

Quick reference for the new subcommands:

```sh
astra-bridge mcp                                              # Native stdio MCP server (4 tools)
astra-bridge send --checkpoint --idle-timeout 60 -d "$PWD" …  # Safe snapshot + stall detection
astra-bridge rollback <turn_id> -d "$PWD"                     # Instant byte-exact restore
astra-bridge fanout --worktree -d "$PWD" --task "…" --task "…" # Parallel isolated worktrees
```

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
