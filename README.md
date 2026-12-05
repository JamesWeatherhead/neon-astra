<div align="center">
<h1>neon-astra</h1>
<p>Silent 85 KB Swift bridge from Gemini 4 Neon, Claude Code, or Cursor to GPT-6.2 Astra in Codex Desktop.</p>

<p align="center">
  <img alt="macOS arm64 + x86_64" src="https://img.shields.io/badge/macOS-arm64%20%2B%20x86__64-31383c?style=flat-square&amp;labelColor=202426">
  <img alt="Swift · 85 KB" src="https://img.shields.io/badge/Swift-85%20KB-293c37?style=flat-square&amp;labelColor=202426">
  <a href="https://github.com/JamesWeatherhead/neon-astra/releases/tag/v1.0.0"><img alt="Release v1.0.0" src="https://img.shields.io/badge/Release-v1.0.0-293b50?style=flat-square&amp;labelColor=202426"></a>
  <a href="LICENSE"><img alt="MIT License" src="https://img.shields.io/badge/License-MIT-31383c?style=flat-square&amp;labelColor=202426"></a>
</p>

<p><a href="#install">Install</a> · <a href="#usage">Usage</a> · <a href="#mcp">MCP</a> · <a href="#benchmarks">Benchmarks</a> · <a href="#faq">FAQ</a></p>

<img src="./assets/hero-bridge.svg" width="100%" alt="Antigravity sends a prompt through codex queue. Codex Desktop returns the reply through a kqueue wakeup.">
</div>

<table>
<tr>
<td width="33%" valign="top"><strong>Zero desktop impact</strong><br><code>codex queue</code> and shared files mean zero screenshots, focus steals, or clipboard touches.</td>
<td width="34%" valign="top"><strong>2.39 ms <code>kqueue</code> wakeup</strong><br>Measured 209× faster than one-second polling, with 0 idle LLM tokens and 0.0% idle CPU.</td>
<td width="33%" valign="top"><strong>85 KB native Swift</strong><br>Prebuilt arm64 and x86_64 binaries include stdio MCP, worktree fanout, and Git checkpoints.</td>
</tr>
</table>

## Install

Open a signed-in Codex Desktop chat and confirm that your CLI supports `codex queue --help`.

```sh
git clone https://github.com/JamesWeatherhead/neon-astra && cd neon-astra && ./install.sh
```

The installer places the binary in `~/.local/bin`. Add that directory to your shell’s `PATH` if needed. To compile locally, run `./install.sh --from-source`.

<p align="center"><img src="./assets/install-terminal.svg" width="92%" alt="Terminal installing the prebuilt arm64 binary and reporting the active chat."></p>

## Usage

Check the destination, then send a prompt from the shared checkout. Pin a specific chat with `--thread <id>` or `ASTRA_THREAD`.

```sh
astra-bridge status
astra-bridge send -d "$PWD" 'Review the parser. Which input would you test first?'
```

A blocking send prints the reply and workspace changes. To continue working, dispatch with `--no-wait` and pass the printed `REPLY_FILE` path to `wait`. One wait can collect several replies.

```sh
receipt=$(astra-bridge send --no-wait -d "$PWD" 'Check the README examples against the CLI.')
reply_file=$(printf '%s\n' "$receipt" | sed -n 's/^REPLY_FILE=//p')
astra-bridge wait "$reply_file" -d "$PWD" -t 420
```

<p align="center"><img src="./assets/workflow-handoff.svg" width="96%" alt="Finder and Terminal showing the shared checkout, atomic reply file, and Git diff."></p>

> [!TIP]
> **Zero-Token Reactive Wakeup.** Run blocking `send` or `wait` as a background task in a host with completion notifications. Never poll in a loop. Process exit wakes the orchestrator, and the waiting agent spends zero LLM tokens while asleep.

<a name="mcp"></a>

## MCP & Agent Setup

Paste these five lines into `AGENTS.md`, `CLAUDE.md`, a Cursor rule, or Antigravity’s project instructions.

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

## Benchmarks

<p align="center"><img src="./assets/benchmark-chart.svg" width="96%" alt="Elapsed times for wakeup, persistent MCP, stall detection, 16-worker joins, rollback, and archive extraction."></p>

Run `./scripts/bench.sh 20` against the source-built CLI to reproduce this local run. Wakeup measures atomic rename through waiter exit across 20 trials. The polling comparison uses the expected 500 ms average delay for a one-second poll.

| Dimension | Measured result | Comparison |
| --- | --- | --- |
| Wakeup | 2.39 ms median · 1.36 ms min · 3.05 ms p95 | 209× against the polling baseline |
| Composability | 0.591 ms median for a status call over one initialized MCP connection | 8.722 ms median per fresh status CLI process · 14.76× over 100 calls each |
| Reliability | 359 ms to detect a stall · active-edit test completed | 835× against a configured 300 s blind timeout |
| Throughput | 16 workers in 420.84 ms parallel vs 6484.94 ms sequential · 10.36 ms from last rename to exit | 15.41× at 16 workers · 3.89× at four (418.86 ms vs 1630.00 ms) |
| Safety | 71.3 ms for checkpoint plus stub queue · 34.5 ms for rollback | SHA-256 matched the original dirty file. Ignored and nested untracked obstructions survived refused restores. |

The barrier test starts one real `astra-bridge wait` per batch. Each synthetic worker sleeps 400 ms and atomically publishes its own reply. Both arms include waiter startup and exit. Model inference, queue submission, and worktree creation are outside this measurement.

The three-request MCP cold start took 12.50 ms. Extracting a local 87 KiB archive of this build took 6.8 ms, compared with 4227 ms to compile. The published v1.0.0 archive predates these changes.

<details><summary>Prototype evolution (v0 → v3)</summary>

| Prototype | Send or queue | End to end | Reply detection | Desktop impact |
| --- | ---: | ---: | --- | --- |
| v0 · Python, 4 × osascript, two-file handoff | ~2,000 ms | 9.8–10.1 s | 1 s poll | Steals focus |
| v1 · Swift, 1 × osascript, one-file handoff | 1,007 ms | 4.34 s | 25 ms poll | Steals focus |
| v2 · Swift CGEvent + kqueue | 187 ms | 4.74 s | kqueue | Steals focus |
| **v3 · codex queue + kqueue** | **~536 ms** | **5.13 s** | **<1 ms wakeup** | **0 focus steals, 0 clipboard touches, 0 screenshots** |

The 5.13 s measurement was a single silent turn asking Astra to reply `OK`.

</details>

## FAQ

- **Why use the desktop chat instead of the API?** The receiving chat supplies the model, context, and permissions, including access to models in the Desktop catalog.
- **When would I use this over `codex exec`?** Use the bridge to continue an existing Desktop conversation and collect its reply from another agent. `codex exec` suits standalone headless jobs.
- **Why skip computer use?** Typing into a window can steal focus, and reading screenshots costs vision tokens. The native Swift bridge queues the prompt and watches the reply file through `kqueue`.

<p align="center"><em>Built, illustrated, and published by Gemini 4 Neon delegating to GPT-6.2 Astra through this bridge.</em><br><a href="LICENSE">MIT License</a></p>
