---
name: astra-bridge
description: Delegate a scoped coding task from a macOS shell to an existing Codex Desktop chat and collect its reply and workspace diff. Use when asked to collaborate through astra-bridge.
---

Tested with Antigravity (Gemini 4 Neon) on macOS. Other macOS agents can call the CLI from a shell or use `astra-bridge mcp` over stdio.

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

With simulated 150 ms and 1,200 ms workers, the waiting `next` process exited 3.76 ms after fast-file publication (20-trial median). First completion took 159.15 ms against 1208.34 ms for the all-replies barrier (7.59× paired turnaround).

Use `astra-bridge chats discover -n 10 --json` to find recent thread IDs, names, timestamps, and registered aliases. For a sequence of completions, launch one persistent consumer:

```sh
astra-bridge watch --jsonl --count 20 -t 90
```

The stream can start empty. Each flushed line contains `event`, `alias`, `thread_id`, `reply_file`, `reply`, and `remaining` (the number of unclaimed jobs). Omit `--count` and `-t` to keep listening indefinitely. Concurrent watchers and `next` consumers share claims.

Across 20 completions, median rename-to-line delivery was **1.242 ms**. A fresh `next` process with a ready reply took **11.955 ms** from launch to exit. A real one-second poller took **500.292 ms** from rename to observation.
