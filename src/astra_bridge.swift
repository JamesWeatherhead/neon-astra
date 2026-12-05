import Foundation

let doneSentinel = "<!--DONE-->"

func runProcess(_ exec: String, _ args: [String], deadline: Double? = nil) -> (Int32, String, String) {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: exec)
    p.arguments = args
    let outPipe = Pipe()
    p.standardOutput = outPipe
    p.standardError = outPipe
    p.standardInput = FileHandle.nullDevice
    let exited = DispatchSemaphore(value: 0)
    p.terminationHandler = { _ in exited.signal() }
    do {
        try p.run()
        let timer = DispatchWorkItem { if p.isRunning { kill(p.processIdentifier, SIGKILL) } }
        if let deadline {
            DispatchQueue.global().asyncAfter(deadline: .now() + max(0, deadline - uptime()), execute: timer)
        }
        defer { timer.cancel() }
        let bytes = outPipe.fileHandleForReading.readDataToEndOfFile()
        exited.wait()
        let decoded = String(decoding: bytes, as: UTF8.self)
        // NUL-delimited Git paths can start with a literal newline.
        let output = bytes.last == 0 ? decoded : decoded.trimmingCharacters(in: .newlines)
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

func executablePath(_ name: String, fallbackDirs: [String]) -> String? {
    let fm = FileManager.default
    let dirs = (ProcessInfo.processInfo.environment["PATH"] ?? "").components(separatedBy: ":")
    for dir in dirs + fallbackDirs {
        let path = URL(fileURLWithPath: dir).appendingPathComponent(name).path
        var isDir: ObjCBool = false
        if fm.fileExists(atPath: path, isDirectory: &isDir), !isDir.boolValue, fm.isExecutableFile(atPath: path) { return path }
    }
    return nil
}


func codexBinaryPath() -> String? {
    executablePath("codex", fallbackDirs: [FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin").path])
}

// Lazily resolved once per CLI or persistent MCP process.
let gitExecutable = executablePath("git", fallbackDirs: ["/usr/bin"])

typealias Object = [String: Any]
let fm = FileManager.default
let null = NSNull()
func uptime() -> Double { ProcessInfo.processInfo.systemUptime }
func absolute(_ path: String) -> String { URL(fileURLWithPath: path).standardizedFileURL.path }
func json(_ object: Object) -> String {
    let bytes = try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
    return String(decoding: bytes, as: UTF8.self)
}

struct Failure: Error, LocalizedError {
    let message: String
    let code: Int32
    init(_ message: String, _ code: Int32 = 1) { self.message = message; self.code = code }
    var errorDescription: String? { message }
}

func git(_ dir: String, _ args: [String]) throws -> String {
    guard let gitExecutable else { throw Failure("git executable not found") }
    let (code, output, error) = runProcess(gitExecutable, ["-C", dir] + args)
    guard code == 0 else { throw Failure(error) }
    return output
}

struct Options {
    var dir: String?
    var threads: [String] = []
    var tasks: [String] = []
    var operands: [String] = []
    var promptFile: String?
    var replyFile: String?
    var timeout = 300.0
    var minutes = 15.0
    var idle: Double?
    var stream = false, noWait = false, checkpoint = false, worktree = false, asJSON = false

    init(_ command: String, _ args: [String]) throws {
        var index = 0
        func value() throws -> String {
            index += 1
            guard index < args.count, !args[index].isEmpty else { throw Failure("missing option value") }
            return args[index]
        }
        func duration() throws -> Double {
            let text = try value()
            guard let n = Double(text), n.isFinite, n > 0, n <= 31536000 else { throw Failure("invalid duration: " + text) }
            return n
        }
        while index < args.count {
            let arg = args[index]
            switch arg {
            case "--": operands += args.dropFirst(index + 1); return
            case "--json": asJSON = true
            case "-d", "--dir": dir = absolute(try value())
            case "--thread" where ["send","fanout"].contains(command): threads.append(try value())
            case "--task" where command == "fanout": tasks.append(try value())
            case "--tasks-file" where command == "fanout":
                let input = try String(contentsOfFile: value(), encoding: .utf8)
                for (i, line) in input.components(separatedBy: .newlines).enumerated() where !line.trimmingCharacters(in: .whitespaces).isEmpty {
                    let obj = try JSONSerialization.jsonObject(with: Data(line.utf8), options: .fragmentsAllowed)
                    guard let task = obj as? String ?? (obj as? Object)?["prompt"] as? String else {
                        throw Failure("expected a string or a prompt object on JSONL line \(i + 1)")
                    }
                    tasks.append(task)
                }
            case "-f", "--file": promptFile = try value()
            case "-o", "--reply-file": replyFile = absolute(try value())
            case "-t", "--timeout": timeout = try duration()
            case "-m", "--minutes": minutes = try duration()
            case "--idle-timeout": idle = try duration()
            case "--no-wait": noWait = true
            case "--stream": stream = true
            case "--checkpoint" where command == "send": checkpoint = true
            case "--worktree" where command == "fanout": worktree = true
            default:
                guard !arg.hasPrefix("-") else { throw Failure("unknown option: " + arg) }
                operands.append(arg)
            }
            index += 1
        }
    }
}

let ignoredDirectories: Set<String> = [".git", ".astra-worktrees", ".astra-bridge"]
func visit(_ dir: String, skipping: Set<String>, _ body: (URL, URLResourceValues) -> Void) {
    let keys: Set<URLResourceKey> = [.isDirectoryKey, .contentModificationDateKey, .fileSizeKey]
    let root = URL(fileURLWithPath: dir)
    guard let items = fm.enumerator(atPath: dir) else { return }
    for case let relative as String in items {
        let url = root.appendingPathComponent(relative)
        if skipping.contains(url.lastPathComponent) { items.skipDescendants(); continue }
        if let values = try? url.resourceValues(forKeys: keys) { body(url, values) }
    }
}

struct Workspace {
    let status: String, stat: String, files: [String]
    init(_ dir: String, since: Date) {
        status = (try? git(dir, ["status", "--short"])) ?? ""
        stat = (try? git(dir, ["diff", "--stat"])) ?? ""
        var files: [String] = []
        visit(dir, skipping: ignoredDirectories.union(["node_modules",".venv","__pycache__"])) { url, values in
            if files.count < 40, values.isDirectory != true, let time = values.contentModificationDate, time >= since {
                files.append(String(url.path.dropFirst(dir == "/" ? 1 : dir.count + 1)))
            }
        }
        self.files = files.sorted()
    }
    var object: Object { ["git_status": status, "git_diff_stat": stat, "modified_files": files] }
    var text: String {
        let sections = [(status,"Git status:"), (stat,"Git diff --stat:"), (files.joined(separator: "\n"),"Modified during turn:")]
        let text = sections.filter { !$0.0.isEmpty }.map { $0.1 + "\n" + $0.0 }.joined(separator: "\n\n")
        return text.isEmpty ? "(no file changes detected)" : text
    }
}

final class Report {
    let start = uptime()
    let since = Date()
    var data: Object
    let machine: Bool
    init(_ command: String, machine: Bool) {
        self.machine = machine
        data = ["ok": true, "command": command, "thread_id": null, "reply": null, "replies": [Object](),
                "queue_ms": null, "checkpoint": null, "workspace": null]
    }
    func line(_ s: String) { if !machine { print(s); fflush(stdout) } }
    func workspace(_ dir: String) {
        let w = Workspace(dir, since: since)
        data["workspace"] = w.object
        line("\n=== WORKSPACE CHANGES ===\n" + w.text)
    }
    func finish(_ error: Error? = nil) {
        if let error {
            data["ok"] = false
            data["error"] = error.localizedDescription
            data["exit_code"] = (error as? Failure)?.code ?? 1
            fputs(error.localizedDescription + "\n", stderr)
        }
        data["elapsed_ms"] = (uptime() - start) * 1000
        if machine { print(json(data)); fflush(stdout) }
    }
}

func requireDirectory(_ path: String?) throws -> String {
    var isDir: ObjCBool = false
    guard let path, fm.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue else { throw Failure("expected an existing directory (-d)") }
    return path
}

func checkpoint(_ id: String, in dir: String) throws {
    let snapshot = try git(dir, ["stash", "create"])
    let commit = snapshot.isEmpty ? "HEAD" : snapshot
    try _ = git(dir, ["update-ref", "refs/astra-checkpoints/" + id, commit, ""])
}

func rollback(_ id: String, in dir: String) throws {
    guard !id.isEmpty, id.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || [45,95].contains($0) }) else {
        throw Failure("invalid checkpoint ID")
    }
    let ref = "refs/astra-checkpoints/" + id
    let resolved = try git(dir, ["rev-parse", "--show-toplevel", "--verify", ref + "^{commit}"])
    guard let separator = resolved.lastIndex(of: "\n") else { throw Failure("invalid git rev-parse response") }
    let root = String(resolved[..<separator])
    let commit = String(resolved[resolved.index(after: separator)...])

    // Both lists must succeed before read-tree. Include ignored untracked files.
    let commands = [["ls-tree", "-rz", "--name-only", commit], ["ls-files", "--others", "-z"]]
    let lock = NSLock()
    var lists = Array(repeating: Result<String, Error>.success(""), count: commands.count)
    DispatchQueue.concurrentPerform(iterations: commands.count) { i in
        let result = Result { try git(root, commands[i]) }
        lock.lock()
        lists[i] = result
        lock.unlock()
    }
    let target = Set(try lists[0].get().split(separator: "\0").map(String.init))
    var ancestors: Set<String> = []
    for path in target {
        var prefix = ""
        for part in path.split(separator: "/").dropLast() {
            prefix += (prefix.isEmpty ? "" : "/") + part
            ancestors.insert(prefix)
        }
    }
    for file in try lists[1].get().split(separator: "\0") {
        var path = String(file)
        if ancestors.contains(path) { throw Failure("untracked path obstructs rollback: " + path) }
        while !path.isEmpty {
            if target.contains(path) { throw Failure("untracked path obstructs rollback: " + String(file)) }
            guard let slash = path.lastIndex(of: "/") else { break }
            path = String(path[..<slash])
        }
    }
    try _ = git(root, ["read-tree","--reset","-u",commit])
}


func watchWrites(_ fd: Int32, queue: Int32) throws {
    var change = kevent64_s()
    change.ident = UInt64(fd)
    change.filter = Int16(EVFILT_VNODE)
    change.flags = UInt16(EV_ADD | EV_CLEAR)
    change.fflags = UInt32(NOTE_WRITE | NOTE_RENAME | NOTE_DELETE | NOTE_EXTEND)
    if kevent64(queue, &change, 1, nil, 0, 0, nil) < 0 { throw Failure("registering watcher: " + String(cString: strerror(errno))) }
}

struct Stamp: Equatable { let time: Date?; let size: Int? }

// Directory vnode events cover entries. Sampling metadata also catches in-place
// writes to existing files deeper in the tree without opening one fd per file.
final class Activity {
    let roots: Set<String>
    let queue: Int32
    var watches: [String: Int32] = [:]
    var stamps: [String: Stamp] = [:]
    init(_ roots: Set<String>, queue: Int32) throws {
        self.roots = roots
        self.queue = queue
        _ = try sample()
    }
    deinit { for fd in watches.values { close(fd) } }
    func sample() throws -> Bool {
        var next: [String: Stamp] = [:]
        var dirs = roots
        for dir in roots {
            visit(dir, skipping: ignoredDirectories) { url, values in
                next[url.path] = Stamp(time: values.contentModificationDate, size: values.fileSize)
                if values.isDirectory == true && url.deletingLastPathComponent().path == dir { dirs.insert(url.path) }
            }
        }
        for path in Array(watches.keys) where !dirs.contains(path) { if let fd = watches.removeValue(forKey: path) { close(fd) } }
        for path in dirs where watches[path] == nil {
            let fd = open(path, O_EVTONLY | O_DIRECTORY)
            if fd < 0 && errno == ENOENT && !roots.contains(path) { continue }
            guard fd >= 0 else { throw Failure("cannot watch workspace " + path) }
            watches[path] = fd
            try watchWrites(fd, queue: queue)
        }
        let changed = next != stamps
        stamps = next
        return changed
    }
}

func waitForReplies(_ paths: [String], dirs: Set<String>, options: Options, report: Report,
                    onReply: (String, String) -> Void) throws {
    let queue = kqueue()
    guard queue >= 0 else { throw Failure("opening kqueue: " + String(cString: strerror(errno))) }
    defer { close(queue) }
    var directories: [Int32] = []
    defer { for fd in directories { close(fd) } }
    var pending = Set(paths)
    for parent in Set(paths.map({ URL(fileURLWithPath: $0).deletingLastPathComponent().path })) {
        let fd = open(parent, O_EVTONLY | O_DIRECTORY)
        guard fd >= 0 else { throw Failure("cannot watch reply directory: " + parent) }
        directories.append(fd)
        try watchWrites(fd, queue: queue)
    }
    let activity = try options.idle != nil && !dirs.isEmpty ? Activity(dirs, queue: queue) : nil
    let deadline = report.start + options.timeout
    var lastActivity = uptime()
    let samplePeriod = min(0.25, (options.idle ?? 1) / 2)
    var nextSample = lastActivity + samplePeriod
    var heartbeat = lastActivity + 10
    while !pending.isEmpty {
        let now = uptime()
        let remaining = pending.sorted().joined(separator: ", ")
        report.data["pending"] = pending.sorted()
        if now >= deadline { throw Failure("Timed out waiting for " + remaining, 2) }
        if let activity, now >= nextSample {
            if try activity.sample() { lastActivity = now }
            nextSample = now + samplePeriod
        }
        var partial: [FileHandle] = []
        defer { for file in partial { file.closeFile() } }
        for path in paths where pending.contains(path) {
            let fd = open(path, O_RDONLY | O_NONBLOCK)
            if fd < 0 && errno == ENOENT { continue }
            guard fd >= 0 else { throw Failure("opening " + path + ": " + String(cString: strerror(errno))) }
            let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            partial.append(file)
            var info = stat()
            guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { throw Failure("expected a regular file: " + path) }
            try watchWrites(fd, queue: queue)
            let bytes = try file.readToEnd() ?? Data()
            guard let content = String(data: bytes, encoding: .utf8) else { continue }
            let body = content.trimmingCharacters(in: .newlines)
            guard body.split(whereSeparator: \.isNewline).last == Substring(doneSentinel) else { continue }
            onReply(path, body.dropLast(doneSentinel.count).trimmingCharacters(in: .whitespacesAndNewlines))
            pending.remove(path)
            lastActivity = uptime()
        }
        if pending.isEmpty { break }
        var wake = deadline
        if let idle = options.idle {
            if uptime() >= lastActivity + idle {
                if let activity, try activity.sample() { lastActivity = uptime() }
                else { throw Failure("Stall timeout waiting for " + remaining, 3) }
            }
            wake = min(wake, lastActivity + idle)
            if activity != nil { wake = min(wake, nextSample) }
        }
        if options.stream {
            if now >= heartbeat {
                fputs("[astra-bridge] Waiting for \(pending.count) after \(Int(now - report.start))s\n", stderr)
                heartbeat = now + 10
            }
            wake = min(wake, heartbeat)
        }
        let interval = max(0, wake - uptime())
        var delay = timespec(tv_sec: Int(interval), tv_nsec: Int((interval - floor(interval)) * 1e9))
        var event = kevent64_s()
        let count = kevent64(queue, nil, 0, &event, 1, 0, &delay)
        if count < 0 && errno != EINTR { throw Failure("waiting for reply: " + String(cString: strerror(errno))) }
        if count == 1, activity?.watches.values.contains(Int32(event.ident)) == true { lastActivity = uptime() }
    }
    report.data["pending"] = [String]()
}

struct Job {
    let index: Int, id: String, thread: String, prompt: String, dir: String?, path: String
    init(index: Int, prompt: String, thread: String, dir: String?, path: String? = nil) throws {
        guard !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw Failure("empty prompt") }
        self.index = index
        self.id = UUID().uuidString
        self.thread = thread
        self.prompt = prompt
        self.dir = dir
        self.path = path ?? fm.homeDirectoryForCurrentUser.appendingPathComponent(".astra-bridge/turns/turn_\(id)_reply.md").path
        try fm.createDirectory(at: URL(fileURLWithPath: self.path).deletingLastPathComponent(), withIntermediateDirectories: true)
        guard !fm.fileExists(atPath: self.path) else { throw Failure("reply file already exists: " + self.path) }
    }
    var object: Object {
        ["worker": index, "thread_id": thread, "reply_file": path, "dir": dir as Any, "reply": null, "workspace": null]
    }
    func dispatch(via codex: String, deadline: Double) throws -> Double {
        let dirLine = dir.map { "\nWorking directory: " + $0 } ?? ""
        let message = """
        \(prompt)\(dirLine)
        [Handoff] Write your final reply to a temporary file beside \u{60}\(path)\u{60}. End the reply with the exact line \u{60}\(doneSentinel)\u{60}, then atomically rename the completed file to \u{60}\(path)\u{60}.
        """
        let start = uptime()
        guard start < deadline else { throw Failure("Queue deadline expired", 2) }
        let (rc, _, error) = runProcess(codex, ["queue","--thread",thread,"--message",message], deadline: deadline)
        if uptime() >= deadline { throw Failure("Queue timed out; check reply file before retry: " + path, 2) }
        guard rc == 0 else { throw Failure("Queue failed: " + error) }
        return (uptime() - start) * 1000
    }
}

func dispatchJobs(_ jobs: [Job], codex: String, deadline: Double) -> [Result<Double, Error>] {
    let lock = NSLock()
    var results = Array<Result<Double, Error>?>(repeating: nil, count: jobs.count)
    DispatchQueue.concurrentPerform(iterations: jobs.count) { i in
        let result = Result { try jobs[i].dispatch(via: codex, deadline: deadline) }
        lock.lock()
        results[i] = result
        lock.unlock()
    }
    return results.map { $0! }
}

func runJobs(_ command: String, options o: Options, report: Report) throws {
    guard let codex = codexBinaryPath() else { throw Failure("codex CLI missing") }
    var threads = o.threads
    if threads.isEmpty {
        guard let id = ProcessInfo.processInfo.environment["ASTRA_THREAD"] ?? latestThreadID() else { throw Failure("no Codex thread found") }
        threads = [id]
    }
    let fanout = command == "fanout"
    var tasks = o.tasks
    if !fanout {
        if let file = o.promptFile { tasks = [try String(contentsOfFile: file, encoding: .utf8)] }
        else if !o.operands.isEmpty { tasks = [o.operands.joined(separator: " ")] }
        else { tasks = [String(decoding: FileHandle.standardInput.readDataToEndOfFile(), as: UTF8.self)] }
    }
    guard !tasks.isEmpty, tasks.allSatisfy({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else {
        throw Failure("expected one or more nonempty prompts")
    }
    var base = o.dir
    if fanout && base == nil { base = fm.currentDirectoryPath }
    if let base { _ = try requireDirectory(base) }
    var jobs: [Job] = []
    var workerNumber = 1
    var created: [String] = []
    do {
        for (i, task) in tasks.enumerated() {
            var dir = base
            if o.worktree, let base {
                let parent = URL(fileURLWithPath: base).appendingPathComponent(".astra-worktrees")
                try fm.createDirectory(at: parent, withIntermediateDirectories: true)
                guard try parent.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true else { throw Failure("worktree parent is a symlink") }
                while fm.fileExists(atPath: parent.appendingPathComponent("worker_\(workerNumber)").path) { workerNumber += 1 }
                let path = parent.appendingPathComponent("worker_\(workerNumber)").path
                try _ = git(base, ["worktree","add","--detach",path,"HEAD"])
                created.append(path)
                dir = path
            }
            jobs.append(try Job(index: i+1, prompt: task, thread: threads[i % threads.count], dir: dir, path: fanout ? nil : o.replyFile))
        }
    } catch {
        // No prompts have been submitted yet. Only remove clean worktrees created here.
        if let base { for path in created { _ = try? git(base, ["worktree","remove",path]) } }
        throw error
    }

    let job = jobs[0]
    if !fanout {
        report.data["thread_id"] = job.thread
        report.data["reply_file"] = job.path
        if o.checkpoint {
            try checkpoint(job.id, in: requireDirectory(base))
            report.data["checkpoint"] = job.id
            report.line("CHECKPOINT=" + job.id)
        }
    }
    let start = uptime()
    let receipts = dispatchJobs(jobs, codex: codex, deadline: report.start + o.timeout)
    let queueMS = (uptime() - start) * 1000
    report.data["queue_ms"] = queueMS
    var rows = jobs.map(\.object)
    var firstError: Error?
    var accepted: [String] = []
    for (i, receipt) in receipts.enumerated() {
        switch receipt {
        case .success(let ms):
            rows[i]["queue_ms"] = ms
            accepted.append(jobs[i].path)
            fputs(String(format: "[astra-bridge] Queued silently in %.0fms -> thread=%@ reply=%@\n", ms, jobs[i].thread, jobs[i].path), stderr)
        case .failure(let error):
            rows[i]["error"] = error.localizedDescription
            if firstError == nil { firstError = error }
        }
    }
    if fanout { report.data["replies"] = rows }
    if o.noWait {
        if let error = firstError { throw error }
        report.line("THREAD_ID=" + job.thread + "\nREPLY_FILE=" + job.path)
        return
    }
    let byPath = Dictionary(uniqueKeysWithValues: jobs.enumerated().map { ($0.element.path, $0.offset) })
    if !accepted.isEmpty {
        try waitForReplies(accepted, dirs: Set(jobs.compactMap(\.dir)), options: o, report: report) { path, reply in
            let i = byPath[path]!
            rows[i]["reply"] = reply
            if fanout {
                report.line("=== WORKER \(i+1): \(path) ===\n" + reply)
                if let dir = jobs[i].dir {
                    let w = Workspace(dir, since: report.since)
                    rows[i]["workspace"] = w.object
                    report.line(w.text)
                }
            } else {
                let elapsed = uptime() - report.start
                report.data["reply"] = reply
                report.line(String(format: "=== ASTRA REPLY (silent | total=%.2fs | queue=%.0fms | after_queue=%.2fs) ===", elapsed, queueMS, max(0, elapsed - queueMS/1000)) + "\n" + reply)
            }
            report.data["replies"] = rows
        }
    }
    if let error = firstError { throw error }
    if !fanout, let base { report.workspace(base) }
}


func execute(_ command: String, _ o: Options, _ report: Report) throws {
    switch command {
    case "status":
        guard let codex = codexBinaryPath() else { throw Failure("codex CLI missing") }
        let id = ProcessInfo.processInfo.environment["ASTRA_THREAD"] ?? latestThreadID()
        let mode = "silent-background (codex queue + kqueue)"
        report.data["thread_id"] = id as Any
        report.data["codex_cli"] = codex
        report.data["mode"] = mode
        report.line("mode: \(mode)\ncodex_cli: \(codex)\nactive_thread: \(id ?? "(none)")")
    case "diff":
        let w = try Workspace(requireDirectory(o.dir), since: Date().addingTimeInterval(-60 * o.minutes))
        report.data["workspace"] = w.object
        report.line(w.text)
    case "send", "fanout":
        try runJobs(command, options: o, report: report)
    case "wait":
        guard !o.operands.isEmpty else { throw Failure("wait requires at least one reply file") }
        if let dir = o.dir { _ = try requireDirectory(dir) }
        var replies: [Object] = []
        try waitForReplies(o.operands.map(absolute), dirs: Set([o.dir].compactMap { $0 }), options: o, report: report) { path, reply in
            replies.append(["reply_file": path, "reply": reply])
            report.data["replies"] = replies
            if o.operands.count == 1 { report.data["reply"] = reply }
            report.line("=== ASTRA REPLY: \(path) ===\n" + reply)
        }
        if let dir = o.dir { report.workspace(dir) }
    case "rollback":
        guard o.operands.count == 1 else { throw Failure("rollback requires one checkpoint ID") }
        try rollback(o.operands[0], in: requireDirectory(o.dir))
        report.data["checkpoint"] = o.operands[0]
        report.line("Restored tracked files from checkpoint " + o.operands[0])
    default: throw Failure("unknown command: " + command)
    }
}

struct MCPTool {
    let name: String, description: String
    let fields: [String: String], required: [String]
    var schema: Object {
        let properties: [String: Object] = fields.mapValues { type in
            type == "array" ? ["type": type, "items": ["type":"string"], "minItems": 1] : ["type": type]
        }
        return ["name": "astra_" + name, "description": description,
                "inputSchema": ["type":"object","properties":properties,"required":required,"additionalProperties":false] as Object]
    }
    func options(_ args: Object) throws -> Options {
        guard required.allSatisfy({ args[$0] != nil }) else { throw Failure("missing required tool arguments") }
        var result = try Options(name, [])
        for (key, value) in args {
            guard let type = fields[key] else { throw Failure("unknown argument " + key) }
            switch type {
            case "string":
                guard let s = value as? String, !s.isEmpty else { throw Failure("expected nonempty string: " + key) }
                switch key {
                case "prompt": result.operands = [s]
                case "dir": result.dir = absolute(s)
                case "thread_id": result.threads = [s]
                default: break
                }
            case "boolean":
                guard let n = value as? NSNumber, CFGetTypeID(n) == CFBooleanGetTypeID() else { throw Failure("expected boolean: " + key) }
                if key == "no_wait" { result.noWait = n.boolValue }
                if key == "checkpoint" { result.checkpoint = n.boolValue }
            case "array":
                guard let paths = value as? [String], !paths.isEmpty, paths.allSatisfy({ !$0.isEmpty }) else { throw Failure("expected reply file paths") }
                result.operands = paths
            default:
                guard let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(), n.doubleValue > 0, n.doubleValue <= 31536000 else { throw Failure("invalid duration: " + key) }
                switch key {
                case "minutes": result.minutes = n.doubleValue
                case "idle_timeout": result.idle = n.doubleValue
                default: result.timeout = n.doubleValue
                }
            }
        }
        return result
    }
}

func serveMCP() {
    let tools = [
        MCPTool(name:"status", description:"Inspect the selected Codex CLI and chat.", fields:[:], required:[]),
        MCPTool(name:"send", description:"Queue a prompt in an existing Codex chat.", fields:["prompt":"string","thread_id":"string","dir":"string","timeout":"number","idle_timeout":"number","no_wait":"boolean","checkpoint":"boolean"], required:["prompt"]),
        MCPTool(name:"wait", description:"Wait for every supplied reply file.", fields:["reply_files":"array","dir":"string","timeout":"number","idle_timeout":"number"], required:["reply_files"]),
        MCPTool(name:"diff", description:"Summarize Git and recent filesystem changes.", fields:["dir":"string","minutes":"number"], required:["dir"])
    ]
    var initialized = false
    while let line = readLine() {
        var id: Any = null
        func write(_ key: String, _ payload: Object) {
            print(json(["jsonrpc":"2.0","id":id,key:payload]))
            fflush(stdout)
        }
        func reject(_ code: Int, _ msg: String) { write("error", ["code":code,"message":msg]) }
        let raw: Any
        do { raw = try JSONSerialization.jsonObject(with: Data(line.utf8), options: .fragmentsAllowed) }
        catch { reject(-32700, "Parse error"); continue }
        guard let request = raw as? Object, request["jsonrpc"] as? String == "2.0", let method = request["method"] as? String else {
            reject(-32600, "Invalid Request"); continue
        }
        guard let requestID = request["id"] else { continue } // Notifications have no response.
        guard requestID is String || (requestID is NSNumber && CFGetTypeID(requestID as CFTypeRef) != CFBooleanGetTypeID()) else {
            reject(-32600, "Invalid request id"); continue
        }
        id = requestID
        let params = request["params"] as? Object ?? [:]
        if method == "initialize" {
            initialized = true
            let supported = ["2025-06-18","2025-03-26","2024-11-05"]
            let requested = params["protocolVersion"] as? String ?? ""
            write("result", ["protocolVersion":supported.contains(requested) ? requested : supported[0],
                             "capabilities":["tools": [:] as Object],
                             "serverInfo":["name":"astra-bridge","version":"1.0"]])
            continue
        }
        if method == "ping" { write("result", [:]); continue }
        guard initialized else { reject(-32002, "Initialize first"); continue }
        switch method {
        case "tools/list": write("result", ["tools":tools.map(\.schema)])
        case "tools/call":
            guard let tool = tools.first(where: { "astra_" + $0.name == params["name"] as? String }) else { reject(-32602,"Unknown tool"); continue }
            let options: Options
            do {
                guard let arguments = (params["arguments"] ?? Object()) as? Object else { throw Failure("expected an arguments object") }
                options = try tool.options(arguments)
            } catch { reject(-32602,error.localizedDescription); continue }
            let report = Report(tool.name, machine: true)
            do { try execute(tool.name, options, report) }
            catch {
                report.data["ok"] = false
                report.data["error"] = error.localizedDescription
                report.data["exit_code"] = (error as? Failure)?.code ?? 1
            }
            report.data["elapsed_ms"] = (uptime() - report.start) * 1000
            write("result", ["content":[["type":"text","text":json(report.data)]],
                             "isError":report.data["ok"] as? Bool == false])
        default: reject(-32601,"Method not found")
        }
    }
}

let usage = """
astra-bridge status [--json]
astra-bridge send [--thread id] [-d dir] [-f prompt_file] [-o reply_file] [--checkpoint] [--no-wait] [prompt]
astra-bridge wait <reply_file>... [-d dir]
astra-bridge fanout (--task prompt | --tasks-file tasks.jsonl)... [--thread id]... [-d dir] [--worktree]
astra-bridge diff -d dir [-m minutes] [--json]
astra-bridge rollback <checkpoint_id> -d dir
astra-bridge mcp

send, wait and fanout accept -t/--timeout seconds (default 300), --idle-timeout seconds,
--stream and --json. A hard timeout exits 2. A stall exits 3. JSONL takes strings or {"prompt":"..."}.
"""
let arguments = Array(CommandLine.arguments.dropFirst())
guard let command = arguments.first else { print(usage); exit(1) }
if ["-h","--help"].contains(command) { print(usage); exit(0) }
if command == "mcp" { serveMCP(); exit(0) }
let cliArgs = Array(arguments.dropFirst())
let report = Report(command, machine: cliArgs.prefix(while: { $0 != "--" }).contains("--json"))
do {
    try execute(command, Options(command, cliArgs), report)
    report.finish()
} catch {
    report.finish(error)
    exit((error as? Failure)?.code ?? 1)
}
