#!/usr/bin/env bash
set -euo pipefail

BIN="${ASTRA_BRIDGE_BIN:-$(command -v astra-bridge || true)}"
if [[ -z "$BIN" ]]; then
  echo "Error: astra-bridge not found on PATH. Run ./install.sh first." >&2
  exit 1
fi

TRIALS="${1:-20}"
TMPDIR_BENCH="$(mktemp -d)"
trap 'rm -rf "$TMPDIR_BENCH"' EXIT

python3 - "$BIN" "$TRIALS" "$TMPDIR_BENCH" <<'PY'
import os, statistics, subprocess, sys, time

bin_path, trials_s, work_dir = sys.argv[1], sys.argv[2], sys.argv[3]
trials = int(trials_s)

print(f"Benchmarking {bin_path} (kqueue wakeup latency, {trials} trials)...")
latencies_ms = []

for i in range(trials):
    reply = os.path.join(work_dir, f"trial_{i}.md")
    tmp = reply + ".tmp"
    proc = subprocess.Popen(
        [bin_path, "wait", reply, "-t", "10"],
        stdout=subprocess.PIPE,
        stderr=subprocess.DEVNULL,
    )
    # Give kqueue watcher time to arm on directory
    time.sleep(0.06)
    with open(tmp, "w", encoding="utf-8") as f:
        f.write(f"trial {i}\n<!--DONE-->\n")
    t0 = time.perf_counter_ns()
    os.replace(tmp, reply)
    out, _ = proc.communicate(timeout=10)
    t1 = time.perf_counter_ns()
    if proc.returncode != 0 or f"trial {i}" not in out.decode("utf-8", "replace"):
        raise RuntimeError(f"Trial {i} failed: rc={proc.returncode}")
    latencies_ms.append((t1 - t0) / 1e6)

latencies_ms.sort()
med = statistics.median(latencies_ms)
p95 = latencies_ms[min(len(latencies_ms) - 1, int(len(latencies_ms) * 0.95))]
mn, mx = latencies_ms[0], latencies_ms[-1]
speedup_vs_1s_poll = 500.0 / med

# Parallel 3-file barrier test
replies = [os.path.join(work_dir, f"par_{j}.md") for j in range(3)]
p_par = subprocess.Popen(
    [bin_path, "wait", *replies, "-t", "10"],
    stdout=subprocess.PIPE,
    stderr=subprocess.DEVNULL,
)
time.sleep(0.08)
for j, r in enumerate(replies):
    with open(r + ".tmp", "w", encoding="utf-8") as f:
        f.write(f"worker {j}\n<!--DONE-->\n")
    if j == len(replies) - 1:
        t_par0 = time.perf_counter_ns()
    os.replace(r + ".tmp", r)
    if j < len(replies) - 1:
        time.sleep(0.02)
out_par, _ = p_par.communicate(timeout=10)
t_par1 = time.perf_counter_ns()
par_ms = (t_par1 - t_par0) / 1e6
assert p_par.returncode == 0, "Parallel barrier failed"
decoded = out_par.decode("utf-8", "replace")
for j in range(3):
    assert f"worker {j}" in decoded, f"Missing worker {j}"

print("\n=== Empirical Results (rename -> process exit) ===")
print(f"  Trials:            {trials}")
print(f"  Min:               {mn:.2f} ms")
print(f"  Median:            {med:.2f} ms")
print(f"  p95:               {p95:.2f} ms")
print(f"  Max:               {mx:.2f} ms")
print(f"  3-worker barrier:  {par_ms:.2f} ms (final rename -> exit)")
print(f"  vs 1s poll (500ms avg): {speedup_vs_1s_poll:.0f}x faster detection")
print("  Idle LLM polling tokens: 0")
PY
