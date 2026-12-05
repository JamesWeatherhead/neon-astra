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

For independent work, queue a turn and continue locally.

```sh
astra-bridge send --no-wait -d "$PWD" 'Check the README examples against the CLI.'
```

Retain the printed THREAD_ID and REPLY_FILE values as data. A queue receipt confirms submission. Read the matching file once its final line is exactly `<!--DONE-->`. Each send gets a unique path. Use separate chats and disjoint edits for parallel writers. A timeout (exit 2) leaves the queued work running. Inspect its reply path before resubmitting. Git status and diff describe the shared working tree and can include other people's changes.
