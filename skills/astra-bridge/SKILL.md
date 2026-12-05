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

## Multi-Chat Event Loop

Use `chats list` to see each registered chat’s role and status. Give each concurrent writer a separate chat and checkout. Run `next` as a host background task and inspect the returned reply before choosing its follow-up.

```sh
astra-bridge chats add swift-core "$THREAD_ID" --role "Swift implementation" -d "$PWD"
astra-bridge send --no-wait --chat swift-core 'Review the parser.'
finished=$(astra-bridge next --json)
astra-bridge send --no-wait --chat "$(printf '%s' "$finished" | jq -er .alias)" 'Test your highest-priority finding.'
```

Parse the JSON directly or use `jq` as above. Use `next` for all tracked no-wait sends and `wait --any` for an explicit set. A delivered job leaves the registry. Other ready replies remain available until claimed. Removing or reassigning an alias does not cancel in-flight work. Plain `wait` remains an all-files observer. If `next` reports no pending jobs, dispatch work before calling it again.

Across 20 paired trials with simulated 150 ms and 1,200 ms workers, median first completion was **165.24 ms** versus **1,217.55 ms** for the all-replies barrier (**7.36×** median paired turnaround). Fast-file publication to selector exit took **9.16 ms** median. A second `next` delivered the slow reply in every trial.
