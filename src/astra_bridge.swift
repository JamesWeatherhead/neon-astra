import Foundation

let doneSentinel = "<!--DONE-->"

func runProcess(_ exec: String, _ args: [String]) -> (Int32, String, String) {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: exec)
    p.arguments = args
    let outPipe = Pipe()
    p.standardOutput = outPipe
    p.standardError = outPipe
    do {
        try p.run()
        let bytes = outPipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        let output = String(decoding: bytes, as: UTF8.self)
            .trimmingCharacters(in: .newlines)
        return p.terminationStatus == 0 ? (0, output, "") : (p.terminationStatus, "", output)
    } catch {
        return (1, "", error.localizedDescription)
    }
}

func latestThreadID() -> String? {
    let indexURL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".codex/session_index.jsonl")
    guard let data = try? String(contentsOf: indexURL, encoding: .utf8) else { return nil }
    for line in data.split(separator: "\n").reversed() {
        guard let lineData = line.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any],
              let id = obj["id"] as? String else { continue }
        return id
    }
    return nil
}

func codexBinaryPath() -> String? {
    let fm = FileManager.default
    let dirs = (ProcessInfo.processInfo.environment["PATH"] ?? "").components(separatedBy: ":")
    for dir in dirs + [fm.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin").path] {
        let path = URL(fileURLWithPath: dir).appendingPathComponent("codex").path
        var isDir: ObjCBool = false
        if fm.fileExists(atPath: path, isDirectory: &isDir), !isDir.boolValue, fm.isExecutableFile(atPath: path) { return path }
    }
    return nil
}

func fail(_ message: String) -> Never {
    fputs("Error: " + message + "\n", stderr)
    exit(1)
}

func optionValue(_ index: inout Int) -> String {
    guard index + 1 < args.count else { fail("missing value for " + args[index]) }
    index += 1
    return args[index]
}

func seconds(_ value: String) -> Double {
    guard let result = Double(value), result.isFinite, result > 0, result <= 31536000 else {
        fail("expected a positive duration of at most one year")
    }
    return result
}

func workspaceSummary(dir: String, since: Date) -> String {
    let fm = FileManager.default
    var isDir: ObjCBool = false
    guard fm.fileExists(atPath: dir, isDirectory: &isDir), isDir.boolValue else {
        return "(working directory does not exist)"
    }

    var sections: [String] = []
    let (gitRC, gitOut, _) = runProcess("/usr/bin/env", ["git", "-C", dir, "rev-parse", "--is-inside-work-tree"])
    if gitRC == 0 && gitOut == "true" {
        let (_, status, _) = runProcess("/usr/bin/env", ["git", "-C", dir, "status", "--short"])
        if !status.isEmpty { sections.append("Git status:\n" + status) }
        let (_, diffStat, _) = runProcess("/usr/bin/env", ["git", "-C", dir, "diff", "--stat"])
        if !diffStat.isEmpty { sections.append("Git diff --stat:\n" + diffStat) }
    }

    let skipDirs: Set<String> = [".git", "node_modules", ".venv", "__pycache__", ".astra-bridge"]
    let rootURL = URL(fileURLWithPath: dir).standardizedFileURL
    var changed: [String] = []
    if let enumerator = fm.enumerator(
        at: rootURL,
        includingPropertiesForKeys: [.isDirectoryKey, .contentModificationDateKey],
        options: [.skipsPackageDescendants]
    ) {
        for case let fileURL as URL in enumerator {
            let name = fileURL.lastPathComponent
            if let vals = try? fileURL.resourceValues(forKeys: [.isDirectoryKey, .contentModificationDateKey]) {
                if vals.isDirectory == true {
                    if skipDirs.contains(name) { enumerator.skipDescendants() }
                    continue
                }
                if let mtime = vals.contentModificationDate, mtime >= since {
                    let rel = fileURL.path.replacingOccurrences(of: rootURL.path + "/", with: "")
                    changed.append(rel)
                    if changed.count >= 40 { break }
                }
            }
        }
    }

    if !changed.isEmpty {
        sections.append("Modified during turn:\n" + changed.sorted().map { "  - \($0)" }.joined(separator: "\n"))
    }
    return sections.isEmpty ? "(no file changes detected)" : sections.joined(separator: "\n\n")
}

// Register synchronously before reading so an atomic rename or a final append
// between the read and the blocking kevent call cannot be missed.
func watchWrites(_ fd: Int32, queue: Int32) {
    var change = kevent64_s()
    change.ident = UInt64(fd)
    change.filter = Int16(EVFILT_VNODE)
    change.flags = UInt16(EV_ADD | EV_CLEAR)
    change.fflags = UInt32(NOTE_WRITE | NOTE_RENAME | NOTE_DELETE | NOTE_EXTEND)
    guard kevent64(queue, &change, 1, nil, 0, 0, nil) == 0 else {
        fail("registering reply watcher: " + String(cString: strerror(errno)))
    }
}

func waitForReplies(_ paths: [String], timeout: Double, stream: Bool,
                    onReply: (String, String) -> Void) {
    let queue = kqueue()
    guard queue >= 0 else { fail("opening kqueue: " + String(cString: strerror(errno))) }
    defer { close(queue) }
    var directories: [Int32] = []
    defer { for fd in directories { close(fd) } }
    var pending = Set(paths)
    for parent in Set(paths.map({ URL(fileURLWithPath: $0).deletingLastPathComponent().path })) {
        let fd = open(parent, O_EVTONLY | O_DIRECTORY)
        guard fd >= 0 else { fail("watching " + parent + ": " + String(cString: strerror(errno))) }
        directories.append(fd)
        watchWrites(fd, queue: queue)
    }

    let start = ProcessInfo.processInfo.systemUptime
    let deadline = start + timeout
    var heartbeat = start + 10
    while true {
        var partialFiles: [FileHandle] = []
        defer { for file in partialFiles { file.closeFile() } }
        for path in paths where pending.contains(path) {
            let fd = open(path, O_RDONLY | O_NONBLOCK)
            if fd < 0 && errno == ENOENT { continue }
            guard fd >= 0 else { fail("opening " + path + ": " + String(cString: strerror(errno))) }
            let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            partialFiles.append(file)
            var info = stat()
            guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
                fail("expected a regular reply file: " + path)
            }
            watchWrites(fd, queue: queue)
            do {
                let data = try file.readToEnd() ?? Data()
                guard let content = String(data: data, encoding: .utf8) else { continue }
                let body = content.trimmingCharacters(in: .newlines)
                guard body.split(whereSeparator: \.isNewline).last == Substring(doneSentinel) else { continue }
                onReply(path, body.dropLast(doneSentinel.count).trimmingCharacters(in: .whitespacesAndNewlines))
                pending.remove(path)
            } catch { fail("reading " + path + ": " + error.localizedDescription) }
        }
        if pending.isEmpty { return }
        let now = ProcessInfo.processInfo.systemUptime
        if now >= deadline {
            fputs("[astra-bridge] Timed out waiting for " + pending.sorted().joined(separator: ", ") + "\n", stderr)
            exit(2)
        }
        if stream && now >= heartbeat {
            fputs("[astra-bridge] Waiting for \(pending.count) after \(Int(now - start))s\n", stderr)
            heartbeat = now + 10
        }
        let interval = (stream ? min(heartbeat, deadline) : deadline) - now
        var delay = timespec(tv_sec: Int(interval), tv_nsec: Int((interval - floor(interval)) * 1e9))
        var event = kevent64_s()
        if kevent64(queue, nil, 0, &event, 1, 0, &delay) < 0 && errno != EINTR {
            fail("waiting for reply: " + String(cString: strerror(errno)))
        }
    }
}

func printUsage() {
    print("""
    astra-bridge (silent native Swift) - Background, zero-screen-jump CLI bridge to GPT-6.2 Astra

    Usage:
      astra-bridge status
      astra-bridge send [options] [prompt]
      astra-bridge wait <reply_file>... [-d <dir>] [-t <sec>] [--stream]
      astra-bridge diff -d <dir> [-m <minutes>]

    Send options:
      --thread <id>             Target Codex Desktop thread UUID (default: ASTRA_THREAD or latest thread)
      -f, --file <path>         Read prompt from file
      -d, --dir <path>          Working directory (tracks live file changes & git diff)
      -o, --reply-file <path>   Explicit reply file path
      -t, --timeout <sec>       Timeout in seconds (default: 300)
      --no-wait                 Queue message and return immediately (for parallel work)
      --stream                  Emit progress heartbeats to stderr while waiting
    """)
}

let args = Array(CommandLine.arguments.dropFirst())
guard let cmd = args.first else { printUsage(); exit(1) }

switch cmd {
case "--help", "-h":
    printUsage()
    exit(0)

case "status":
    guard let codex = codexBinaryPath() else { fail("codex CLI missing") }
    let tid = ProcessInfo.processInfo.environment["ASTRA_THREAD"] ?? latestThreadID() ?? "(none)"
    print("mode: silent-background (codex queue + kqueue)")
    print("codex_cli: \(codex)")
    print("active_thread: \(tid)")
    exit(0)

case "diff":
    var dir = ""
    var minutes = 15.0
    var i = 1
    while i < args.count {
        switch args[i] {
        case "-d", "--dir":
            dir = optionValue(&i)
        case "-m", "--minutes":
            minutes = seconds(optionValue(&i))
        default: fail("unknown diff option " + args[i])
        }
        i += 1
    }
    guard !dir.isEmpty else { fputs("Error: -d/--dir is required\n", stderr); exit(1) }
    print(workspaceSummary(dir: URL(fileURLWithPath: dir).standardizedFileURL.path, since: Date().addingTimeInterval(-minutes * 60)))
    exit(0)

case "wait":
    var paths: [String] = []
    var workDir: String?
    var timeout = 300.0
    var stream = false
    var i = 1
    while i < args.count {
        switch args[i] {
        case "-d", "--dir": workDir = optionValue(&i)
        case "-t", "--timeout": timeout = seconds(optionValue(&i))
        case "--stream": stream = true
        default:
            guard !args[i].hasPrefix("-") else { fail("unknown wait option " + args[i]) }
            paths.append(URL(fileURLWithPath: args[i]).standardizedFileURL.path)
        }
        i += 1
    }
    guard !paths.isEmpty else { fail("wait requires at least one reply file") }
    let started = Date()
    waitForReplies(paths, timeout: timeout, stream: stream) { path, reply in
        print("=== ASTRA REPLY: \(path) ===")
        print(reply)
        fflush(stdout)
    }
    if let dir = workDir {
        print("\n=== WORKSPACE CHANGES ===")
        print(workspaceSummary(dir: dir, since: started))
    }

case "send":
    var promptParts: [String] = []
    var promptFile: String?
    var workDir: String?
    var replyFile: String?
    var threadID = ProcessInfo.processInfo.environment["ASTRA_THREAD"]
    var timeoutSec = 300.0
    var noWait = false
    var stream = false

    var i = 1
    while i < args.count {
        let a = args[i]
        switch a {
        case "--thread":
            threadID = optionValue(&i)
        case "-f", "--file":
            promptFile = optionValue(&i)
        case "-d", "--dir":
            workDir = optionValue(&i)
        case "-o", "--reply-file":
            replyFile = optionValue(&i)
        case "-t", "--timeout":
            timeoutSec = seconds(optionValue(&i))
        case "--no-wait":
            noWait = true
        case "--stream":
            stream = true
        default:
            promptParts.append(a)
        }
        i += 1
    }

    guard let tid = threadID ?? latestThreadID() else {
        fputs("Error: no Codex thread found. Open a GPT-6.2 Astra thread in Codex Desktop first.\n", stderr)
        exit(1)
    }

    let rawPrompt: String
    if let pf = promptFile {
        rawPrompt = (try? String(contentsOfFile: pf, encoding: .utf8)) ?? ""
    } else if !promptParts.isEmpty {
        rawPrompt = promptParts.joined(separator: " ")
    } else {
        rawPrompt = String(data: FileHandle.standardInput.readDataToEndOfFile(), encoding: .utf8) ?? ""
    }
    let prompt = rawPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !prompt.isEmpty else { fputs("Error: empty prompt\n", stderr); exit(1) }

    let fmt = DateFormatter()
    fmt.dateFormat = "yyyyMMdd_HHmmss_SSS"
    let turnID = fmt.string(from: Date()) + "_" + UUID().uuidString
    let handoffDir = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".astra-bridge/turns")
    let replyURL = replyFile.map { URL(fileURLWithPath: $0).standardizedFileURL }
        ?? handoffDir.appendingPathComponent("turn_\(turnID)_reply.md")
    let replyPath = replyURL.path
    do {
        try FileManager.default.createDirectory(at: replyURL.deletingLastPathComponent(), withIntermediateDirectories: true)
    } catch { fail(error.localizedDescription) }
    guard !FileManager.default.fileExists(atPath: replyPath) else { fail("reply file already exists: " + replyPath) }

    let dirLine = workDir.map { "\nWorking directory: \(URL(fileURLWithPath: $0).standardizedFileURL.path)" } ?? ""
    let wrapped = """
    \(prompt)\(dirLine)
    [Handoff] Write your final reply to a temporary file beside `\(replyPath)`. End the reply with the exact line `\(doneSentinel)`, then atomically rename the completed file to `\(replyPath)`.
    """

    let t0 = Date()
    guard let codex = codexBinaryPath() else { fail("codex CLI missing") }
    let cmdArgs = ["queue", "--thread", tid, "--message", wrapped]
    let (rc, out, err) = runProcess(codex, cmdArgs)
    let sendMs = Date().timeIntervalSince(t0) * 1000.0
    if rc != 0 {
        fputs("Error queuing to thread \(tid): \(err.isEmpty ? out : err)\n", stderr)
        exit(1)
    }
    fputs(String(format: "[astra-bridge] Queued silently in %.0fms -> thread=%@ reply=%@\n", sendMs, tid, replyPath), stderr)

    if noWait {
        print("THREAD_ID=\(tid)")
        print("REPLY_FILE=\(replyPath)")
        exit(0)
    }

    waitForReplies([replyPath], timeout: max(0, timeoutSec - Date().timeIntervalSince(t0)), stream: stream) { _, reply in
        let elapsed = Date().timeIntervalSince(t0)
        let astraSec = max(0.0, elapsed - (sendMs / 1000.0))
        print(String(format: "=== ASTRA REPLY (silent | total=%.2fs | queue=%.0fms | after_queue=%.2fs) ===", elapsed, sendMs, astraSec))
        print(reply)
    }

    if let wd = workDir {
        print("\n=== WORKSPACE CHANGES ===")
        print(workspaceSummary(dir: URL(fileURLWithPath: wd).standardizedFileURL.path, since: t0))
    }
    exit(0)

default:
    printUsage()
    exit(1)
}
