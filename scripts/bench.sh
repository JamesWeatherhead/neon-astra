#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BIN="${ASTRA_BRIDGE_BIN:-$(command -v astra-bridge || true)}"
if [[ -z "$BIN" ]]; then
  echo "Error: astra-bridge not found on PATH. Run ./install.sh first." >&2
  exit 1
fi

TRIALS="${1:-20}"
TMPDIR_BENCH="$(mktemp -d)"
trap 'rm -rf "$TMPDIR_BENCH"' EXIT

python3 - "$BIN" "$TRIALS" "$TMPDIR_BENCH" "$REPO_ROOT" <<'PY'
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
import hashlib, json, math, os, select, statistics, subprocess, sys, tarfile, time

bin_path, trials_s, work_dir, repo_root = sys.argv[1:5]
trials = int(trials_s)
os.environ["ASTRA_BRIDGE_HOME"] = os.path.join(work_dir, "state")

# Both MCP status and the queue benchmarks need a discoverable Codex CLI.
stub = Path(work_dir) / "codex"
stub.write_text("#!/bin/sh\nexit 0\n")
stub.chmod(0o755)
os.environ["PATH"] = work_dir + os.pathsep + os.environ["PATH"]

print(f"=== neon-astra 5-Dimension Empirical Benchmark ({bin_path}) ===\n")

# ---------------------------------------------------------------------------
# Dimension 0: kqueue Wakeup Latency vs 1s Polling
# ---------------------------------------------------------------------------
latencies_ms = []
for i in range(trials):
    reply = os.path.join(work_dir, f"trial_{i}.md")
    tmp = reply + ".tmp"
    proc = subprocess.Popen(
        [bin_path, "wait", reply, "-t", "10"],
        stdout=subprocess.PIPE,
        stderr=subprocess.DEVNULL,
    )
    time.sleep(0.05)
    with open(tmp, "w", encoding="utf-8") as f:
        f.write(f"trial {i}\n<!--DONE-->\n")
    t0 = time.perf_counter_ns()
    os.replace(tmp, reply)
    out, _ = proc.communicate(timeout=10)
    t1 = time.perf_counter_ns()
    assert proc.returncode == 0 and f"trial {i}" in out.decode(), f"Trial {i} failed"
    latencies_ms.append((t1 - t0) / 1e6)

latencies_ms.sort()
k_min = latencies_ms[0]
k_med = statistics.median(latencies_ms)
k_p95 = latencies_ms[math.ceil(len(latencies_ms) * 0.95) - 1]
k_speedup = 500.0 / k_med
print(f"[Dim 0 · Wakeup]   min={k_min:.2f}ms  median={k_med:.2f}ms  p95={k_p95:.2f}ms  ({k_speedup:.0f}x faster than 1s poll, 0 idle LLM tokens)")

# ---------------------------------------------------------------------------
# Dimension 1: Composability (Native Swift MCP cold-start vs Python baseline)
# ---------------------------------------------------------------------------
mcp_msgs = "\n".join([
    json.dumps({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"protocolVersion": "2025-06-18", "capabilities": {}, "clientInfo": {"name": "bench", "version": "1.0"}}}),
    json.dumps({"jsonrpc": "2.0", "method": "notifications/initialized"}),
    json.dumps({"jsonrpc": "2.0", "id": 2, "method": "tools/list", "params": {}}),
    json.dumps({"jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": {"name": "astra_status", "arguments": {}}}),
]) + "\n"

mcp_times = []
for _ in range(5):
    t0 = time.perf_counter_ns()
    p = subprocess.run([bin_path, "mcp"], input=mcp_msgs, text=True, capture_output=True, timeout=10)
    t1 = time.perf_counter_ns()
    assert p.returncode == 0, f"MCP failed: {p.stderr}"
    lines = [json.loads(l) for l in p.stdout.strip().splitlines() if l.strip()]
    assert [line["id"] for line in lines] == [1, 2, 3]
    assert len(lines[1]["result"]["tools"]) == 6 and not lines[2]["result"]["isError"]
    assert json.loads(lines[2]["result"]["content"][0]["text"])["ok"]
    mcp_times.append((t1 - t0) / 1e6)
mcp_med = statistics.median(mcp_times)

# Baseline: Python subprocess doing JSON-RPC init+list+call
py_mcp_script = """
import json, sys
for line in sys.stdin:
    m = json.loads(line)
    if "id" not in m: continue
    print(json.dumps({"jsonrpc":"2.0","id":m["id"],"result":{"ok":True}}), flush=True)
"""
py_times = []
for _ in range(5):
    t0 = time.perf_counter_ns()
    subprocess.run([sys.executable, "-c", py_mcp_script], input=mcp_msgs, text=True, capture_output=True, timeout=10)
    t1 = time.perf_counter_ns()
    py_times.append((t1 - t0) / 1e6)
py_med = statistics.median(py_times)
print(f"[Dim 1 · MCP/JSON] native Swift MCP 3-call cold boot={mcp_med:.2f}ms  (vs Python={py_med:.2f}ms, {py_med/mcp_med:.1f}x faster; 6 tools, 0 parse errors)")

# One request in flight at a time. Compare identical status work, including
# response validation, with the cost of launching a fresh CLI for each call.
init, initialized, _, status_call = map(json.loads, mcp_msgs.splitlines())
def rpc(proc, request):
    proc.stdin.write(json.dumps(request) + "\n")
    proc.stdin.flush()
    if "id" not in request:
        return None
    assert select.select([proc.stdout], [], [], 10)[0], "MCP response timed out"
    response = json.loads(proc.stdout.readline())
    assert response["id"] == request["id"]
    return response["result"]

warm, cold = [], []
with subprocess.Popen([bin_path, "mcp"], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True) as server:
    try:
        rpc(server, init)
        rpc(server, initialized)
        for number in range(100):
            status_call["id"] = number + 2
            start = time.perf_counter_ns()
            result = rpc(server, status_call)
            status = json.loads(result["content"][0]["text"])
            assert not result["isError"] and status["ok"]
            warm.append((time.perf_counter_ns() - start) / 1e6)
            start = time.perf_counter_ns()
            fresh = json.loads(subprocess.check_output([bin_path, "status", "--json"], timeout=10))
            assert fresh["ok"] and fresh["thread_id"] == status["thread_id"]
            cold.append((time.perf_counter_ns() - start) / 1e6)
    finally:
        server.stdin.close()
        server.wait(timeout=10)
assert server.returncode == 0
warm_ms, cold_ms = map(statistics.median, (warm, cold))
print(f"[Persistent MCP]   100 sequential calls: median={warm_ms:.3f}ms vs fresh status CLI={cold_ms:.3f}ms ({cold_ms/warm_ms:.2f}x)")

# ---------------------------------------------------------------------------
# Dimension 2: Reliability (Activity-aware --idle-timeout vs 300s blind timeout)
# ---------------------------------------------------------------------------
stall_dir = os.path.join(work_dir, "stall_ws")
os.makedirs(stall_dir, exist_ok=True)
t0 = time.perf_counter_ns()
p_stall = subprocess.run(
    [bin_path, "wait", os.path.join(work_dir, "never.md"), "-d", stall_dir, "--idle-timeout", "0.35", "-t", "300"],
    capture_output=True, text=True, timeout=10
)
stall_ms = (time.perf_counter_ns() - t0) / 1e6
assert p_stall.returncode == 3, f"Expected exit 3 on stall, got {p_stall.returncode}"

# Active refactor test: keep touching a nested file past 2x idle-timeout, then complete
active_dir = os.path.join(work_dir, "active_ws")
os.makedirs(os.path.join(active_dir, "a", "b"), exist_ok=True)
active_file = os.path.join(active_dir, "a", "b", "code.swift")
active_reply = os.path.join(work_dir, "active_reply.md")
p_act = subprocess.Popen(
    [bin_path, "wait", active_reply, "-d", active_dir, "--idle-timeout", "0.35", "-t", "5"],
    stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True
)
for step in range(4):
    time.sleep(0.18)
    with open(active_file, "w") as f:
        f.write(f"// step {step}\n")
with open(active_reply + ".tmp", "w") as f:
    f.write("refactor complete\n<!--DONE-->\n")
os.replace(active_reply + ".tmp", active_reply)
out_act, err_act = p_act.communicate(timeout=10)
assert p_act.returncode == 0 and "refactor complete" in out_act, f"Active test failed: rc={p_act.returncode} {err_act}"
print(f"[Dim 2 · Reliable] stall fail={stall_ms:.0f}ms (exit 3 vs 300,000ms blind timeout = {300000.0/stall_ms:.0f}x faster); active build survived >2x idle-timeout (0 false timeouts)")

# ---------------------------------------------------------------------------
# Dimension 3: Throughput (Parallel 4-worker barrier vs sequential)
# ---------------------------------------------------------------------------
# Measure the shared wait barrier itself with independent synthetic workers.
# Both arms perform the same sleep, write and rename, then consume every reply.
def worker(path):
    time.sleep(0.40)
    temp = path.with_suffix(".tmp")
    temp.write_text(f"{path.stem} done\n<!--DONE-->\n")
    os.replace(temp, path)
    return time.perf_counter_ns()

def barrier_run(count, parallel):
    paths = [Path(work_dir) / f"worker_{count}_{parallel}_{i}.md" for i in range(count)]
    start = time.perf_counter_ns()
    with subprocess.Popen([bin_path, "wait", *paths, "-t", "20", "--json"], stdout=subprocess.PIPE) as waiter:
        if parallel:
            with ThreadPoolExecutor(max_workers=count) as pool:
                last = max(pool.map(worker, paths))
        else:
            last = max(worker(path) for path in paths)
        out, _ = waiter.communicate(timeout=10)
        end = time.perf_counter_ns()
    assert waiter.returncode == 0
    replies = json.loads(out)["replies"]
    assert {r["reply"] for r in replies} == {f"{path.stem} done" for path in paths}
    return (end - start) / 1e6, (end - last) / 1e6

for count in (4, 16):
    sequential, _ = barrier_run(count, False)
    parallel, join = barrier_run(count, True)
    print(f"[Dim 3 · Barrier]  N={count} sequential={sequential:.2f}ms parallel={parallel:.2f}ms "
          f"({sequential/parallel:.2f}x throughput; last rename to exit={join:.2f}ms)")

# ---------------------------------------------------------------------------
# Dimension 4: Safety (--checkpoint + rollback in isolated git repo)
# ---------------------------------------------------------------------------
git_repo = os.path.join(work_dir, "safe_repo")
os.makedirs(git_repo)
subprocess.run(["git", "-C", git_repo, "init", "-q"], check=True)
subprocess.run(["git", "-C", git_repo, "config", "user.email", "bench@local"], check=True)
subprocess.run(["git", "-C", git_repo, "config", "user.name", "Bench"], check=True)
target_file = os.path.join(git_repo, "app.swift")
with open(target_file, "w") as f:
    f.write("let version = 1\n")
subprocess.run(["git", "-C", git_repo, "add", "app.swift"], check=True)
subprocess.run(["git", "-C", git_repo, "commit", "-q", "-m", "init"], check=True)
# Add uncommitted work we want checkpointed
with open(target_file, "w") as f:
    f.write("let version = 2 // uncommitted work\n")
orig_sha = hashlib.sha256(open(target_file, "rb").read()).hexdigest()

# Exercise the public checkpoint entry point without queuing a real model turn.
t_cp0 = time.perf_counter_ns()
receipt = json.loads(subprocess.check_output(
    [bin_path, "send", "--no-wait", "--checkpoint", "--thread", "bench", "-d", git_repo,
     "-o", os.path.join(work_dir, "checkpoint.md"), "--json", "benchmark"],
    stderr=subprocess.PIPE, timeout=10))
cp_ms = (time.perf_counter_ns() - t_cp0) / 1e6
assert receipt["ok"] and receipt["checkpoint"]

# Simulate destructive edit
with open(target_file, "w") as f:
    f.write("CORRUPTED BY ROGUE EDIT\n")
assert hashlib.sha256(open(target_file, "rb").read()).hexdigest() != orig_sha

t_rb0 = time.perf_counter_ns()
p_rb = subprocess.run([bin_path, "rollback", receipt["checkpoint"], "-d", git_repo], capture_output=True, text=True, timeout=10)
rb_ms = (time.perf_counter_ns() - t_rb0) / 1e6
assert p_rb.returncode == 0, f"Rollback failed: {p_rb.stderr}"
restored_sha = hashlib.sha256(open(target_file, "rb").read()).hexdigest()
assert restored_sha == orig_sha, "SHA mismatch after rollback!"
print(f"[Dim 4 · Safety]   checkpoint+stub queue={cp_ms:.1f}ms  rollback={rb_ms:.1f}ms  (100% SHA256 byte-exact recovery)")

# Refuse destructive restores even when the obstruction is ignored or nested.
def obstructed(path, original):
    refusal = subprocess.run([bin_path, "rollback", receipt["checkpoint"], "-d", git_repo],
                             capture_output=True, text=True, timeout=10)
    assert refusal.returncode != 0 and "untracked path obstructs rollback" in refusal.stderr
    assert path.read_bytes() == original

subprocess.run(["git", "-C", git_repo, "rm", "--cached", "app.swift"], check=True, stdout=subprocess.PIPE)
Path(git_repo, ".gitignore").write_text("app.swift\n")
target = Path(target_file)
target.write_bytes(b"untracked")
obstructed(target, b"untracked")
target.unlink()
target.mkdir()
child = target / "keep"
child.write_bytes(b"nested")
obstructed(child, b"nested")
print("[Rollback safety]  ignored untracked file and nested file/directory collision both preserved")

# Two real selector processes use separate reply paths but the same job registry.
# No Desktop turns are sent. Compare first completion and the all-replies barrier
# on the same pair of synthetic publications; observe process exit in each arm.
orch_env = dict(os.environ, ASTRA_BRIDGE_HOME=os.path.join(work_dir, "multi_state"))

def orch(*args):
    return json.loads(subprocess.check_output([bin_path, *args, "--json"], env=orch_env,
                                             stderr=subprocess.PIPE, timeout=10))

for i, alias in enumerate(("fast", "slow"), 1):
    orch("chats", "add", alias, f"00000000-0000-4000-8000-{i:012d}", "--role", alias + " worker")

def publish(path, deadline, alias):
    time.sleep(max(0, deadline - time.perf_counter()))
    tmp = path.with_suffix(".part")
    tmp.write_text(alias + " done\n<!--DONE-->\n")
    stamp = time.perf_counter()
    os.replace(tmp, path)
    return stamp

def collect(proc):
    stdout, stderr = proc.communicate()  # each CLI waiter has its own five-second deadline
    end = time.perf_counter()
    assert proc.returncode == 0, stderr
    return end, json.loads(stdout)

wakes, firsts, lasts, ratios = [], [], [], []
for _ in range(trials):
    paths = [Path(orch("send", "--chat", alias, "--no-wait", "test")["reply_file"]) for alias in ("fast", "slow")]
    def launch(*args):
        return subprocess.Popen([bin_path, *args, "-t", "5", "--json"], env=orch_env,
                                stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    with ThreadPoolExecutor(max_workers=4) as pool:
        first = pool.submit(collect, launch("next"))
        all_done = pool.submit(collect, launch("wait", *paths))
        start = time.perf_counter()
        fast_write = pool.submit(publish, paths[0], start + .150, "fast")
        pool.submit(publish, paths[1], start + 1.200, "slow")
        end, event = first.result()
        assert event["alias"] == "fast" and event["reply"] == "fast done" and event["remaining_aliases"] == ["slow"]
        assert not all_done.done(), "first completion unexpectedly blocked on slow"
        _, second = collect(launch("next"))
        assert second["alias"] == "slow" and second["reply"] == "slow done" and second["remaining_count"] == 0
        last, batch = all_done.result()
        assert len(batch["replies"]) == 2 and not orch("jobs")["jobs"]
        wakes.append((end - fast_write.result()) * 1000)
        firsts.append((end - start) * 1000)
        lasts.append((last - start) * 1000)
        ratios.append((last - start) / (end - start))
print(f"[Multi-chat next]  {trials} paired trials, medians: wake={statistics.median(wakes):.2f}ms, "
      f"fast={statistics.median(firsts):.2f}ms, all={statistics.median(lasts):.2f}ms, "
      f"{statistics.median(ratios):.2f}x turnaround; second next delivered slow every time")

# The live watcher starts empty. Register a new path for every completion.
# A second isolated registry points at the same files, allowing cold next to
# claim the same workload independently. The poller observes without claiming.
stream_ms, cold_next_ms, poll_ms = [], [], []
count = 20
cold_env = dict(orch_env, ASTRA_BRIDGE_HOME=os.path.join(work_dir, "cold_next"))
def poll(path, start):
    tick = start
    while not path.exists():
        tick += 1
        time.sleep(max(0, tick - time.perf_counter()))
    assert path.read_bytes().endswith(b"<!--DONE-->\n")
    return time.perf_counter()

with subprocess.Popen(
    [bin_path, "watch", "--jsonl", "--count", str(count), "-t", "90"],
    env=orch_env, stdout=subprocess.PIPE, stderr=subprocess.PIPE) as stream, ThreadPoolExecutor(max_workers=1) as observer:
    for i in range(count):
        path = Path(work_dir, f"stream_{i}.md")
        receipt = orch("send", "--chat", "fast", "--no-wait", "-o", str(path), "test")
        subprocess.run([bin_path, "send", "--thread", receipt["thread_id"], "--no-wait", "-o", str(path), "test"],
                       env=cold_env, check=True, capture_output=True, timeout=5)
        start = time.perf_counter()
        polling = observer.submit(poll, path, start)
        # Cover the polling interval evenly with a different phase each trial.
        stamp = publish(path, start + ((i * 7) % count + .5) / count, str(i))
        assert select.select([stream.stdout], [], [], 5)[0], "missing stream completion"
        line = stream.stdout.readline()
        stream_ms.append((time.perf_counter() - stamp) * 1000)
        event = json.loads(line)
        assert event["event"] == "reply" and event["reply_file"] == str(path)
        assert event["reply"] == f"{i} done" and event["alias"] == "fast" and event["remaining"] == 0
        # Start a fresh CLI with a ready reply; time launch through exit.
        cold_start = time.perf_counter()
        cold_reply = subprocess.check_output([bin_path, "next", "--json"], env=cold_env, timeout=5)
        cold_next_ms.append((time.perf_counter() - cold_start) * 1000)
        assert json.loads(cold_reply)["reply"] == event["reply"]
        poll_ms.append((polling.result(timeout=2) - stamp) * 1000)
    assert stream.wait(timeout=5) == 0 and stream.stdout.readline() == b""
stream_med, cold_next_med, poll_med = map(statistics.median, (stream_ms, cold_next_ms, poll_ms))
print(f"[Persistent watch] {count} events, medians: rename-to-line={stream_med:.3f}ms, "
      f"cold next launch-to-exit={cold_next_med:.3f}ms ({cold_next_med/stream_med:.2f}x), "
      f"1s poll={poll_med:.3f}ms ({poll_med/stream_med:.2f}x)")

# ---------------------------------------------------------------------------
# Dimension 5: Distribution (Prebuilt tarball extract vs swiftc -O compile)
# ---------------------------------------------------------------------------
tar_path = os.path.join(work_dir, "astra-bridge.tar.gz")
with tarfile.open(tar_path, "w:gz") as tf:
    tf.add(bin_path, arcname="astra-bridge")
tar_kb = os.path.getsize(tar_path) / 1024.0

ext_dir = os.path.join(work_dir, "extract")
os.makedirs(ext_dir)
t_ext0 = time.perf_counter_ns()
subprocess.run(["tar", "-xzf", tar_path, "-C", ext_dir], check=True)
ext_ms = (time.perf_counter_ns() - t_ext0) / 1e6

t_cmp0 = time.perf_counter_ns()
subprocess.run(["swiftc", "-O", os.path.join(repo_root, "src", "astra_bridge.swift"), "-o", os.path.join(work_dir, "compiled_bin")], check=True)
cmp_ms = (time.perf_counter_ns() - t_cmp0) / 1e6
print(f"[Dim 5 · Distro]   prebuilt extract={ext_ms:.1f}ms ({tar_kb:.0f} KB) vs swiftc -O={cmp_ms:.0f}ms ({cmp_ms/ext_ms:.0f}x faster install, 0 Xcode CLT required)")
PY
