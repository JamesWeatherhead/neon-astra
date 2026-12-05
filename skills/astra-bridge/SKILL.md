---
name: astra-bridge
description: Delegate a scoped coding task from a macOS shell to an existing Codex Desktop chat and collect its reply and workspace diff. Use when asked to collaborate through astra-bridge.
---

Run `astra-bridge status` to see the selected chat. Pin a known chat with `--thread "$thread_id"` or `ASTRA_THREAD` when several are open. The receiver uses its own model, permissions and workspace access.

Send a self-contained prompt with the absolute shared checkout and a concrete completion condition. Use `-f prompt.txt` for multiline input.

```sh
astra-bridge send -d "$PWD" 'Review the staged changes. Identify any failing edge case.'
astra-bridge diff -d "$PWD" -m 10
```

## Zero-Token Reactive Wakeup

Never poll in a loop. For one turn, run blocking `send` as an orchestrator background task. For several, dispatch each with `--no-wait` and keep the printed reply paths.

```sh
astra-bridge send --no-wait -d "$PWD" 'Check the README examples against the CLI.'
```

Pass those paths to a single background task:

```sh
astra-bridge wait "$first_reply" "$second_reply" -d "$PWD" -t 420
```

Do other work or sleep. Let task exit wake the orchestrator automatically when the host supports completion notifications. Waiting consumes zero LLM tokens. Exit 0 means all replies were printed. On exit 2, resume with `wait` on the listed outstanding paths. Use separate chats and disjoint edits for parallel writers. Git status and diff describe the shared working tree and can include other people's changes.
