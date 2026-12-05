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

struct SessionEntry: Decodable {
    let id: String, thread_name: String?, updated_at: String?
}

func recentSessions(limit: Int) throws -> [SessionEntry] {
    let home = ProcessInfo.processInfo.environment["CODEX_HOME"].map { URL(fileURLWithPath: $0) }
        ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex")
    let file: FileHandle
    do { file = try FileHandle(forReadingFrom: home.appendingPathComponent("session_index.jsonl")) }
    catch let error as CocoaError where error.code == .fileReadNoSuchFile { return [] }
    defer { file.closeFile() }
    var end = try file.seekToEnd()
    var carry = Data()
    var entries: [SessionEntry] = []
    let decoder = JSONDecoder()
    while end > 0 && entries.count < limit {
        let n = Int(min(end, 8192))
        end -= UInt64(n)
        try file.seek(toOffset: end)
        var chunk = try file.read(upToCount: n) ?? Data()
        chunk.append(carry)
        let lines = chunk.split(separator: 10, omittingEmptySubsequences: false)
        carry = end == 0 ? Data() : Data(lines.first ?? Data())
        for line in lines.dropFirst(end == 0 ? 0 : 1).reversed() {
            if let entry = try? decoder.decode(SessionEntry.self, from: line) { entries.append(entry) }
            if entries.count == limit { break }
        }
    }
    return entries
}

func latestThreadID() -> String? { try? recentSessions(limit: 1).first?.id }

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
    let bytes = try! JSONSerialization.data(withJSONObject: object, options: [.withoutEscapingSlashes])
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

enum Effort: String, Codable, CaseIterable {
    case low, medium, high, xhigh

    static func parse(_ value: String) throws -> Effort {
        guard let effort = Effort(rawValue: value) else { throw Failure("effort must be low, medium, high or xhigh") }
        return effort
    }
}

struct Options {
    var dir: String?
    var threads: [String] = []
    var tasks: [String] = []
    var operands: [String] = []
    var aliases: [String] = []
    var model: String?
    var effort: Effort?
    var role = ""
    var any = false
    var count: Int?
    var limit = 10
    var jsonl = false
    var promptFile: String?
    var replyFile: String?
    var timeout = 300.0
    var minutes = 15.0
    var idle: Double?
    var stream = false, noWait = false, checkpoint = false, worktree = false, asJSON = false

    init(_ command: String, _ args: [String]) throws {
        if command == "watch" { timeout = .infinity }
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
            case "--chat" where ["send","fanout"].contains(command): aliases.append(try value())
            case "--model" where ["send","fanout","chats"].contains(command): model = try value()
            case "--effort" where ["send","fanout","chats"].contains(command): effort = try Effort.parse(value())
            case "--role" where command == "chats": role = try value()
            case "--any" where command == "wait": any = true
            case "--jsonl" where command == "watch": jsonl = true
            case "--count" where command == "watch":
                guard let n = Int(try value()), n > 0 else { throw Failure("expected positive event count") }
                count = n
            case "-n" where command == "chats":
                guard let n = Int(try value()), n > 0 else { throw Failure("expected positive discovery limit") }
                limit = n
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
    let directOutput: Bool
    var emitted = false
    init(_ command: String, machine: Bool, directOutput: Bool = false) {
        self.machine = machine
        self.directOutput = directOutput
        data = ["ok": true, "command": command, "thread_id": null, "reply": null, "replies": [Object](),
                "queue_ms": null, "checkpoint": null, "workspace": null]
    }
    func line(_ s: @autoclosure () -> String) { if !machine { print(s()); fflush(stdout) } }
    func workspace(_ dir: String) {
        let w = Workspace(dir, since: since)
        data["workspace"] = w.object
        line("\n=== WORKSPACE CHANGES ===\n" + w.text)
    }
    func finish(_ error: Error? = nil) {
        if emitted && error == nil { return }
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
                    onReply: (String, String) throws -> Void) throws {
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
            guard let reply = cleanedReply(bytes) else { continue }
            try onReply(path, reply)
            if options.any { return }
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

// All registry writers share a stable lock inode. Atomic file replacement lets
// readers see complete JSON, including when several CLI processes finish together.
let bridgeHome = ProcessInfo.processInfo.environment["ASTRA_BRIDGE_HOME"].map {
    URL(fileURLWithPath: $0, isDirectory: true)
} ?? fm.homeDirectoryForCurrentUser.appendingPathComponent(".astra-bridge")

struct RegistryFile<Row: Codable> {
    let name: String
    let url: URL
    let lockPath: String
    init(name: String) {
        self.name = name
        url = bridgeHome.appendingPathComponent(name + ".json")
        lockPath = bridgeHome.appendingPathComponent("jobs.lock").path
    }

    // Create the replacement beside the registry so publication is one rename.
    // mkstemp creates a private inode. No reader can observe a partial encoding.
    func replace(with bytes: Data, at destination: String? = nil) throws {
        let target = destination ?? url.path
        var template = (target + ".XXXXXX").utf8CString
        let fd = template.withUnsafeMutableBufferPointer { mkstemp($0.baseAddress!) }
        guard fd >= 0 else { throw Failure("cannot create registry replacement") }
        let path = template.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
        defer { close(fd) }
        var published = false
        defer { if !published { unlink(path) } }
        try bytes.withUnsafeBytes { (buffer: UnsafeRawBufferPointer) in
            var offset = 0
            while offset < buffer.count {
                let n = Darwin.write(fd, buffer.baseAddress! + offset, buffer.count - offset)
                if n < 0 && errno == EINTR { continue }
                guard n > 0 else { throw Failure("cannot write registry replacement") }
                offset += n
            }
        }
        guard rename(path, target) == 0 else { throw Failure("cannot publish registry replacement") }
        published = true
    }

    func openLock() throws -> Int32 {
        var lock = open(lockPath, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        if lock < 0 && errno == ENOENT {
            try fm.createDirectory(at: bridgeHome, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            lock = open(lockPath, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        }
        guard lock >= 0 else { throw Failure("cannot open " + name + " lock") }
        return lock
    }

    func locked<T>(_ body: () throws -> T) throws -> T {
        let lock = try openLock()
        defer { close(lock) }
        return try locked(using: lock, body)
    }

    func locked<T>(using lock: Int32, _ body: () throws -> T) throws -> T {
        while flock(lock, LOCK_EX) != 0 {
            if errno != EINTR { throw Failure("cannot lock " + name) }
        }
        defer { _ = flock(lock, LOCK_UN) }
        try finishPendingRename()
        return try body()
    }

    func bytes() throws -> Data {
        do { return try Data(contentsOf: url) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { return Data("[]".utf8) }
    }

    func access<T>(_ body: (inout [Row]) throws -> (T, Bool)) throws -> T {
        try locked {
            var rows = try JSONDecoder().decode([Row].self, from: bytes())
            let (result, changed) = try body(&rows)
            if changed { try replace(with: JSONEncoder().encode(rows)) }
            return result
        }
    }
    func read() throws -> [Row] { try access { ($0, false) } }
}

struct NamedChat: Codable {
    var alias: String
    let thread_id: String, role: String, dir: String?, model: String?, effort: Effort?
}
struct TrackedJob: Codable {
    var alias: String?
    let id: String, thread_id: String, reply_file: String, dir: String?, started_at: Double
    var label: String { alias ?? thread_id }
}
let chatsFile = RegistryFile<NamedChat>(name: "chats")
let jobsFile = RegistryFile<TrackedJob>(name: "jobs")

// Both registries use the same writer lock. A rename intent is replayed before
// any subsequent registry operation if the process stops between replacements.
private struct RenameIntent: Codable {
    let chats: [NamedChat]
    let jobs: [TrackedJob]
}
private let renameJournal = RegistryFile<RenameIntent>(name: ".pending-rename")

private let renameJournalPath = renameJournal.url.path

private func finishPendingRename() throws {
    if access(renameJournalPath, F_OK) != 0 {
        guard errno == ENOENT else { throw Failure("cannot inspect pending rename") }
        return
    }
    let intent = try JSONDecoder().decode(RenameIntent.self, from: renameJournal.bytes())
    try chatsFile.replace(with: JSONEncoder().encode(intent.chats))
    try jobsFile.replace(with: JSONEncoder().encode(intent.jobs))
    try fm.removeItem(at: renameJournal.url)
}

private func renameChat(from old: String, to new: String) throws {
    guard !new.isEmpty, !new.contains(where: { $0.isWhitespace }) else { throw Failure("expected a single-word alias") }
    try chatsFile.locked {
        var chats = try JSONDecoder().decode([NamedChat].self, from: chatsFile.bytes())
        guard let i = chats.firstIndex(where: { $0.alias == old }) else { throw Failure("unknown alias: " + old) }
        if old == new { return }
        guard !chats.contains(where: { $0.alias == new }) else { throw Failure("alias already exists: " + new) }
        var jobs = try JSONDecoder().decode([TrackedJob].self, from: jobsFile.bytes())
        chats[i].alias = new
        for i in jobs.indices where jobs[i].alias == old { jobs[i].alias = new }
        let intent = RenameIntent(chats: chats, jobs: jobs)
        try renameJournal.replace(with: JSONEncoder().encode(intent))
        try finishPendingRename()
    }
}

func cleanedReply(_ bytes: Data) -> String? {
    guard let content = String(data: bytes, encoding: .utf8) else { return nil }
    var end = content.endIndex
    while end > content.startIndex {
        let prior = content.index(before: end)
        if !content[prior].isNewline { break }
        end = prior
    }
    let body = content[..<end]
    guard body.hasSuffix(doneSentinel) else { return nil }
    let reply = body.dropLast(doneSentinel.count)
    guard reply.isEmpty || reply.last!.isNewline else { return nil }
    var trimmed = reply
    while trimmed.last?.isWhitespace == true { trimmed.removeLast() }
    while trimmed.first?.isWhitespace == true { trimmed.removeFirst() }
    return String(trimmed)
}

func ready(_ path: String) -> Bool {
    let fd = open(path, O_RDONLY | O_NONBLOCK)
    guard fd >= 0 else { return false }
    let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    var info = stat()
    guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
          let bytes = try? handle.readToEnd() else { return false }
    return cleanedReply(bytes) != nil
}

func untrack(_ id: String) throws -> Bool {
    try jobsFile.access { rows in
        guard let i = rows.firstIndex(where: { $0.id == id }) else { return (false, false) }
        rows.remove(at: i)
        return (true, true)
    }
}

func manageChats(_ o: Options, report: Report) throws {
    let args = o.operands
    if (o.model != nil || o.effort != nil) && args.first != "add" {
        throw Failure("chat defaults belong on chats add")
    }
    switch args.first {
    case "rename" where args.count == 3:
        try renameChat(from: args[1], to: args[2])
        report.data["alias"] = args[2]
        report.line("Renamed " + args[1] + " to " + args[2])
    case "add" where args.count == 3:
        let alias = args[1]
        guard !alias.isEmpty, !alias.contains(where: { $0.isWhitespace || $0.isNewline }),
              UUID(uuidString: args[2]) != nil, !o.role.contains(where: \.isNewline) else {
            throw Failure("expected a single-word alias, thread UUID and one-line role")
        }
        if let dir = o.dir { _ = try requireDirectory(dir) }
        let chat = NamedChat(alias: alias, thread_id: args[2], role: o.role, dir: o.dir, model: o.model, effort: o.effort)
        try chatsFile.access { rows in
            rows.removeAll { $0.alias == alias }
            rows.append(chat)
            return ((), true)
        }
        report.data["alias"] = alias
        report.line("Registered " + alias)
    case "rm" where args.count == 2:
        try chatsFile.access { rows in
            guard let i = rows.firstIndex(where: { $0.alias == args[1] }) else { throw Failure("unknown alias: " + args[1]) }
            rows.remove(at: i)
            return ((), true)
        }
        report.line("Removed " + args[1])
    case "discover" where args.count == 1:
        let aliases = Dictionary(grouping: try chatsFile.read(), by: { $0.thread_id.lowercased() })
        report.data["chats"] = try recentSessions(limit: o.limit).map { item -> Object in
            let names = aliases[item.id.lowercased(), default: []].map(\.alias).sorted()
            report.line(([item.id, item.thread_name ?? "", item.updated_at ?? ""] + names).joined(separator: "\t"))
            return ["thread_id":item.id,"thread_name":item.thread_name as Any,"updated_at":item.updated_at as Any,
                    "alias":names.first as Any,"aliases":names]
        }
    case "list" where args.count == 1:
        let jobs = try jobsFile.read()
        let running = Set(jobs.filter { !ready($0.reply_file) }.map(\.thread_id))
        let tracked = Set(jobs.map(\.thread_id))
        report.data["chats"] = try chatsFile.read().sorted { $0.alias < $1.alias }.map { chat -> Object in
            let status = running.contains(chat.thread_id) ? "running" : tracked.contains(chat.thread_id) ? "done" : "idle"
            report.line([chat.alias, status, chat.role].filter { !$0.isEmpty }.joined(separator: "\t"))
            return ["alias":chat.alias, "thread_id":chat.thread_id, "role":chat.role, "dir":chat.dir as Any, "model":chat.model as Any, "effort":chat.effort?.rawValue as Any, "status":status]
        }
    default: throw Failure("use chats discover, chats list, chats add <alias> <thread_id> or chats rm <alias>")
    }
}

// Registry writers replace the inode under jobs.lock. Also compare timestamps
// and length for clients that update an existing inode between notifications.
private struct FileVersion: Equatable {
    let device: dev_t, inode: ino_t, size: off_t
    let modifiedSeconds: Int, modifiedNanos: Int, changedSeconds: Int, changedNanos: Int
    init?(_ path: String) {
        var st = stat()
        guard stat(path, &st) == 0 else { return nil }
        device = st.st_dev; inode = st.st_ino; size = st.st_size
        modifiedSeconds = st.st_mtimespec.tv_sec; modifiedNanos = st.st_mtimespec.tv_nsec
        changedSeconds = st.st_ctimespec.tv_sec; changedNanos = st.st_ctimespec.tv_nsec
    }
}

// Length in bytes of a UTF-8 newline immediately before end.
private func newlineWidth(_ bytes: UnsafeBufferPointer<UInt8>, _ end: Int) -> Int {
    guard end > 0 else { return 0 }
    switch bytes[end-1] {
    case 10...13: return 1
    case 0x85 where end >= 2 && bytes[end-2] == 0xc2: return 2
    case 0xa8, 0xa9:
        return end >= 3 && bytes[end-3] == 0xe2 && bytes[end-2] == 0x80 ? 3 : 0
    default: return 0
    }
}

private struct StreamLine {
    private var bytes: [UInt8] = []
    private static let hex = Array("0123456789abcdef".utf8)
    init() { bytes.reserveCapacity(4096) }

    private mutating func appendString(_ value: String?) {
        guard let value else { bytes.append(contentsOf: "null".utf8); return }
        bytes.append(34)
        for byte in value.utf8 {
            switch byte {
            case 34, 92: bytes.append(92); bytes.append(byte)
            case 0..<32:
                bytes.append(contentsOf: "\\u00".utf8)
                bytes.append(Self.hex[Int(byte >> 4)])
                bytes.append(Self.hex[Int(byte & 15)])
            default: bytes.append(byte)
            }
        }
        bytes.append(34)
    }

    private mutating func appendReply(_ job: TrackedJob, _ reply: String) {
        appendString(job.alias)
        bytes.append(contentsOf: #","thread_id":"#.utf8)
        appendString(job.thread_id)
        bytes.append(contentsOf: #","reply_file":"#.utf8)
        appendString(job.reply_file)
        bytes.append(contentsOf: #","reply":"#.utf8)
        appendString(reply)
    }

    mutating func emit(_ job: TrackedJob, reply: String, remaining: Int) throws {
        bytes.removeAll(keepingCapacity: true)
        bytes.append(contentsOf: #"{"event":"reply","alias":"#.utf8)
        appendReply(job, reply)
        bytes.append(contentsOf: #","remaining":"#.utf8)
        bytes.append(contentsOf: String(remaining).utf8)
        try finish()
    }

    mutating func emitNext(_ job: TrackedJob, reply: String, labels: [String], report: Report) throws {
        bytes.removeAll(keepingCapacity: true)
        bytes.append(contentsOf: #"{"ok":true,"command":"#.utf8)
        appendString(report.data["command"] as? String)
        bytes.append(contentsOf: #","alias":"#.utf8)
        appendReply(job, reply)
        bytes.append(contentsOf: #","remaining_count":"#.utf8)
        bytes.append(contentsOf: String(labels.count).utf8)
        bytes.append(contentsOf: #","remaining_aliases":["#.utf8)
        for (index, label) in labels.enumerated() {
            if index > 0 { bytes.append(44) }
            appendString(label)
        }
        bytes.append(contentsOf: #"],"elapsed_ms":"#.utf8)
        bytes.append(contentsOf: String((uptime() - report.start) * 1000).utf8)
        try finish()
        report.emitted = true
    }

    private mutating func finish() throws {
        bytes.append(contentsOf: "}\n".utf8)
        try bytes.withUnsafeBytes { raw in
            var offset = 0
            repeat {
                let n = Darwin.write(STDOUT_FILENO, raw.baseAddress! + offset, raw.count-offset)
                if n < 0 && errno == EINTR { continue }
                guard n > 0 else { throw Failure("cannot write reply to stdout") }
                offset += n
            } while offset < raw.count
        }
    }
}

// A directory event identifies a vnode, not the changed filename. Probe only
// registered paths in that directory. In-place writes to partial replies have
// their own vnode watch; register it before reading to close the append race.
final class TrackedReplies {
    let queue: Int32
    let lock: Int32
    let home = bridgeHome.path
    let registry = jobsFile.url.path
    let stage = bridgeHome.appendingPathComponent(".jobs-claim.tmp").path
    var descriptors: [String: Int32] = [:]
    var names: [Int32: String] = [:]
    var jobs: [TrackedJob] = []
    private var stagedVersion: FileVersion?
    private var version: FileVersion?
    private let scratch = UnsafeMutableBufferPointer<UInt8>.allocate(capacity: 8192)
    private let marker = Array(doneSentinel.utf8)
    private var output = StreamLine()
    var encodedRows: [String: Data] = [:]
    var groups: [String: [TrackedJob]] = [:]
    var partial: Set<String> = []
    var completed: [String: String] = [:]
    var candidates: [TrackedJob] = []
    var activity: Activity?
    var roots: Set<String> = []

    init() throws {
        lock = try jobsFile.openLock()
        queue = kqueue()
        guard queue >= 0 else { close(lock); throw Failure("cannot open selector kqueue") }
    }
    deinit {
        scratch.deallocate()
        close(lock)
        for fd in descriptors.values { close(fd) }
        close(queue)
    }

    func attach(_ path: String, flags: Int32, optional: Bool = false) throws -> Int32? {
        if let fd = descriptors[path] { return fd }
        let fd = open(path, flags | O_CLOEXEC | O_NONBLOCK)
        if optional && fd < 0 && errno == ENOENT { return nil }
        guard fd >= 0 else { throw Failure("watching " + path + ": " + String(cString: strerror(errno))) }
        do { try watchWrites(fd, queue: queue) } catch { close(fd); throw error }
        descriptors[path] = fd
        names[fd] = path
        return fd
    }
    func detach(_ path: String) {
        guard let fd = descriptors.removeValue(forKey: path) else { return }
        names.removeValue(forKey: fd)
        close(fd)
    }

    func registryReplaced() -> Bool {
        var live = stat(), watched = stat()
        guard stat(registry, &live) == 0 else { return descriptors[registry] != nil }
        guard let fd = descriptors[registry], fstat(fd, &watched) == 0 else { return true }
        return watched.st_ino != live.st_ino || watched.st_dev != live.st_dev
    }

    func reload(_ options: Options) throws {
        if registryReplaced() { detach(registry) }
        _ = try attach(registry, flags: O_EVTONLY, optional: true)
        let previous = Set(jobs.map(\.id))
        let snapshot = try jobsFile.locked(using: lock) {
            version = FileVersion(registry)
            let bytes = try jobsFile.bytes()
            let rows = try JSONDecoder().decode([TrackedJob].self, from: bytes)
            // Prepare the oldest pending job's successor registry before sleeping.
            // The fixed private slot is bounded even if a selector is killed.
            stagedVersion = nil
            if !rows.isEmpty {
                try jobsFile.replace(with: JSONEncoder().encode(Array(rows.dropFirst())), at: stage)
                stagedVersion = FileVersion(stage)
            }
            return rows
        }
        jobs = snapshot
        encodedRows = try Dictionary(uniqueKeysWithValues: jobs.map { ($0.id, try JSONEncoder().encode($0)) })
        let active = Set(jobs.map(\.reply_file))
        for path in partial.subtracting(active) { detach(path); partial.remove(path) }
        let ids = Set(jobs.map(\.id))
        completed = completed.filter { ids.contains($0.key) }
        groups = Dictionary(grouping: jobs) { ($0.reply_file as NSString).deletingLastPathComponent }
        for path in Array(descriptors.keys) where path != home && path != registry && groups[path] == nil && !partial.contains(path) {
            detach(path)
        }
        for dir in groups.keys { _ = try attach(dir, flags: O_EVTONLY | O_DIRECTORY) }
        // Directory subscriptions are live before the initial probe.
        candidates = jobs.filter { !previous.contains($0.id) }
        if options.idle != nil {
            let dirs = Set(jobs.compactMap { options.dir ?? $0.dir })
            if dirs != roots {
                activity = try dirs.isEmpty ? nil : Activity(dirs, queue: queue)
                roots = dirs
            }
        }
    }

    // Move Codable work off the wakeup path. Check the registry generation under
    // the writer lock; if another writer won, merge against its latest version.
    func claim(_ job: TrackedJob) throws -> (TrackedJob, [TrackedJob])? {
        try jobsFile.locked(using: lock) {
            let unchanged = version != nil && FileVersion(registry) == version
            var rows = try unchanged ? jobs : JSONDecoder().decode([TrackedJob].self, from: jobsFile.bytes())
            guard let i = rows.firstIndex(where: { $0.id == job.id }) else { return nil }
            let claimed = rows.remove(at: i)
            if unchanged, i == 0, let stagedVersion, FileVersion(stage) == stagedVersion,
               rename(stage, registry) == 0 {
                return (claimed, rows)
            }
            if unchanged {
                var data = Data([0x5b]) // [
                for (index, row) in rows.enumerated() {
                    if index > 0 { data.append(0x2c) }
                    data.append(encodedRows[row.id]!)
                }
                data.append(0x5d) // ]
                try jobsFile.replace(with: data)
            } else {
                try jobsFile.replace(with: JSONEncoder().encode(rows))
            }
            return (claimed, rows)
        }
    }

    // Most handoffs arrive by atomic rename. Read those without installing a
    // file-level subscription; only a partial handoff needs an append watcher.
    func readReply(_ fd: Int32, path: String) throws -> String? {
        let size = lseek(fd, 0, SEEK_END)
        guard size >= 0 else { throw Failure("expected a seekable reply: " + path) }
        let bytes = UnsafeBufferPointer(scratch)
        var end = Int(size)
        while end >= marker.count {
            let start = max(0, end - bytes.count)
            guard lseek(fd, off_t(start), SEEK_SET) >= 0 else { throw Failure("cannot seek reply: " + path) }
            let wanted = end - start
            var n = 0
            while n < wanted {
                let got = Darwin.read(fd, scratch.baseAddress! + n, wanted - n)
                if got < 0 && errno == EINTR { continue }
                guard got >= 0 else { throw Failure("cannot read reply: " + path) }
                if got == 0 { return nil }
                n += got
            }
            // Preserve enough overlap for the full marker and a multibyte newline.
            let overlap = marker.count + 3
            var stop = n
            while stop > 0 && (start == 0 || stop > overlap) {
                let width = newlineWidth(bytes, stop)
                if width == 0 { break }
                stop -= width
            }
            if start > 0 && stop <= overlap {
                end = start + stop
                continue
            }
            let at = stop - marker.count
            guard at >= 0, (at == 0 || newlineWidth(bytes, at) > 0),
                  marker.withUnsafeBytes({ memmem(bytes.baseAddress! + at, marker.count,
                                                   $0.baseAddress!, $0.count) }) != nil else { return nil }
            // Payload materialization begins only after the terminal marker is confirmed.
            if start == 0 {
                guard let text = String(validating: bytes.prefix(at), as: UTF8.self) else { return nil }
                return text.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            let payloadSize = start + at
            var data = Data(count: payloadSize)
            let readSize = try data.withUnsafeMutableBytes { (raw: UnsafeMutableRawBufferPointer) -> Int in
                var offset = 0
                while offset < payloadSize {
                    let got = pread(fd, raw.baseAddress! + offset, payloadSize-offset, off_t(offset))
                    if got < 0 && errno == EINTR { continue }
                    guard got >= 0 else { throw Failure("cannot read reply: " + path) }
                    if got == 0 { break }
                    offset += got
                }
                return offset
            }
            guard readSize == payloadSize, let text = String(data: data, encoding: .utf8) else { return nil }
            return text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return nil
    }

    func probe(_ job: TrackedJob) throws {
        guard completed[job.id] == nil else { return }
        let path = job.reply_file
        if let fd = descriptors[path], partial.contains(path) {
            if let reply = try readReply(fd, path: path) {
                completed[job.id] = reply
                partial.remove(path)
                detach(path)
            }
            return
        }
        let fd = open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
        if fd < 0 && errno == ENOENT { return }
        guard fd >= 0 else { throw Failure("opening reply: " + path) }
        defer { close(fd) }
        if let reply = try readReply(fd, path: path) {
            completed[job.id] = reply
        } else if let watched = try attach(path, flags: O_RDONLY, optional: true) {
            // Recheck after registration: a final append or replacement may
            // have landed between the first read and the watch.
            if let reply = try readReply(watched, path: path) {
                completed[job.id] = reply
                detach(path)
            } else { partial.insert(path) }
        }
    }

    func run(_ options: Options, report: Report, streaming: Bool) throws {
        try fm.createDirectory(at: bridgeHome, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        _ = try attach(home, flags: O_EVTONLY | O_DIRECTORY)
        try reload(options)
        let previousQoS = qos_class_self()
        let promoted = previousQoS.rawValue < QOS_CLASS_USER_INITIATED.rawValue &&
            pthread_set_qos_class_self_np(QOS_CLASS_USER_INITIATED, 0) == 0
        defer { if promoted { _ = pthread_set_qos_class_self_np(previousQoS, 0) } }
        let deadline = report.start + options.timeout
        var lastActivity = uptime(), heartbeat = uptime() + 10
        let period = min(0.25, (options.idle ?? 1) / 2)
        var sample = uptime() + period
        var delivered = 0
        while true {
            let changed = candidates
            candidates = []
            for job in changed { try probe(job) }
            for job in changed {
                guard let reply = completed.removeValue(forKey: job.id) else { continue }
                guard let (job, outstanding) = try claim(job) else { continue }
                if streaming {
                    try output.emit(job, reply: reply, remaining: outstanding.count)
                } else {
                    let labels = Set(outstanding.filter { completed[$0.id] == nil }.map(\.label)).sorted()
                    if report.directOutput && report.machine && options.dir == nil && job.dir == nil {
                        try output.emitNext(job, reply: reply, labels: labels, report: report)
                        return
                    }
                    report.data = ["command":report.data["command"] as Any,"ok":true,"alias":job.alias as Any,"thread_id":job.thread_id,
                                   "reply_file":job.reply_file,"reply":reply,"remaining_count":labels.count,"remaining_aliases":labels]
                    report.line(job.label + "\t" + job.thread_id + "\n" + reply)
                    if let dir = options.dir ?? job.dir {
                        let w = Workspace(dir, since: Date(timeIntervalSince1970: job.started_at))
                        report.data["workspace"] = w.object
                        report.line(w.text)
                    }
                    report.line("Running (\(labels.count)): " + labels.joined(separator: ", "))
                }
                delivered += 1
                if !streaming || delivered == options.count { return }
            }
            if !streaming && jobs.isEmpty { throw Failure("no pending jobs") }
            let now = uptime()
            if now >= deadline { throw Failure("Timed out waiting for tracked jobs", 2) }
            var wake = deadline
            if let idle = options.idle {
                if let activity, now >= sample {
                    if try activity.sample() { lastActivity = now }
                    sample = now + period
                }
                if now >= lastActivity + idle { throw Failure("Stall timeout waiting for tracked jobs", 3) }
                wake = min(wake, lastActivity + idle)
                if activity != nil { wake = min(wake, sample) }
            }
            if options.stream {
                if now >= heartbeat { fputs("[astra-bridge] Waiting for tracked jobs\n", stderr); heartbeat = now + 10 }
                wake = min(wake, heartbeat)
            }
            let interval = wake.isFinite ? max(0, wake - uptime()) : 0
            var timeout = timespec(tv_sec: Int(interval), tv_nsec: Int(interval.truncatingRemainder(dividingBy: 1) * 1e9))
            var event = kevent64_s()
            let n = wake.isFinite ? kevent64(queue, nil, 0, &event, 1, 0, &timeout) : kevent64(queue, nil, 0, &event, 1, 0, nil)
            if n < 0 && errno == EINTR { continue }
            guard n >= 0 else { throw Failure("selector kevent failed") }
            guard n > 0 else { continue }
            let fd = Int32(event.ident)
            if activity?.watches.values.contains(fd) == true { lastActivity = uptime() }
            guard let path = names[fd] else { continue }
            if fd == descriptors[registry] || (fd == descriptors[home] && registryReplaced()) { try reload(options) }
            if let group = groups[path] {
                for job in group where partial.contains(job.reply_file) {
                    // An atomic replacement changes the inode behind the path.
                    var current = stat(), prior = stat()
                    if let old = descriptors[job.reply_file], fstat(old, &prior) == 0,
                       stat(job.reply_file, &current) != 0 || current.st_ino != prior.st_ino {
                        detach(job.reply_file); partial.remove(job.reply_file)
                    }
                }
                if candidates.isEmpty { candidates = group } else { candidates.append(contentsOf: group) }
            } else if partial.contains(path), let job = jobs.first(where: { $0.reply_file == path }) {
                candidates.append(job)
            }
        }
    }
}

enum SelectorRetry: Error { case changed }

func selectReply(_ o: Options, report: Report) throws {
    if let dir = o.dir { _ = try requireDirectory(dir) }
    let explicit = o.operands.map(absolute)
    if explicit.isEmpty {
        try TrackedReplies().run(o, report: report, streaming: false)
        return
    }
    var lost: Set<String> = []
    while true {
        let jobs = try jobsFile.read()
        let byPath = Dictionary(uniqueKeysWithValues: jobs.map { ($0.reply_file, $0) })
        let paths = explicit.filter { !lost.contains($0) }
        guard !paths.isEmpty else { throw Failure("no pending jobs") }
        let dirs = paths.compactMap { o.dir ?? byPath[$0]?.dir }
        do {
            try waitForReplies(paths, dirs: Set(dirs), options: o, report: report) { path, reply in
                var job = byPath[path]
                let outstanding = try jobsFile.access { rows -> ([TrackedJob], Bool) in
                    guard let id = job?.id else { return (rows, false) }
                    guard let i = rows.firstIndex(where: { $0.id == id }) else {
                        lost.insert(path)
                        throw SelectorRetry.changed
                    }
                    job = rows.remove(at: i)
                    return (rows, true)
                }
                let remaining = outstanding.filter { !ready($0.reply_file) }
                var labels = Set(remaining.map(\.label))
                for other in explicit where other != path && byPath[other] == nil && !ready(other) { labels.insert(other) }
                report.data = ["ok":true, "command":report.data["command"] as Any, "alias":job?.alias as Any,
                               "thread_id":job?.thread_id as Any, "reply_file":path, "reply":reply,
                               "remaining_count":labels.count, "remaining_aliases":labels.sorted()]
                report.line([job?.label ?? path, job?.thread_id ?? ""].joined(separator: "\t") + "\n" + reply)
                if let dir = o.dir ?? job?.dir {
                    let since = job.map { Date(timeIntervalSince1970: $0.started_at) } ?? report.since
                    let w = Workspace(dir, since: since)
                    report.data["workspace"] = w.object
                    report.line(w.text)
                }
                report.line("Running (\(labels.count)): " + labels.sorted().joined(separator: ", "))
            }
            return
        } catch SelectorRetry.changed { continue }
    }
}

struct Job {
    let index: Int, id: String, thread: String, prompt: String, dir: String?, path: String
    let model: String?, effort: Effort?
    init(model: String?, effort: Effort?, index: Int, prompt: String, thread: String, dir: String?, path: String? = nil) throws {
        guard !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw Failure("empty prompt") }
        self.model = model
        self.effort = effort
        self.index = index
        self.id = UUID().uuidString
        self.thread = thread
        self.prompt = prompt
        self.dir = dir
        self.path = path ?? bridgeHome.appendingPathComponent("turns/turn_\(id)_reply.md").path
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
        var argv = ["queue","--thread",thread,"--message",message]
        if let model { argv += ["-m", model] }
        if let effort { argv += ["-c", "model_reasoning_effort=" + effort.rawValue] }
        let (rc, _, error) = runProcess(codex, argv, deadline: deadline)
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
    var targets: [NamedChat] = []
    if !o.aliases.isEmpty {
        guard o.threads.isEmpty else { throw Failure("choose either --chat or --thread") }
        guard command == "fanout" || o.aliases.count == 1 else { throw Failure("send takes one chat alias") }
        let registry = try chatsFile.read()
        targets = try o.aliases.map { alias in
            guard let chat = registry.first(where: { $0.alias == alias }) else { throw Failure("unknown chat: " + alias) }
            return chat
        }
    }
    let named = targets.first
    var threads = targets.isEmpty ? o.threads : targets.map(\.thread_id)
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
    var base = o.dir ?? named?.dir
    if fanout && base == nil { base = fm.currentDirectoryPath }
    if let base { _ = try requireDirectory(base) }
    var jobs: [Job] = []
    var workerNumber = 1
    var created: [(String, String)] = []
    do {
        for (i, task) in tasks.enumerated() {
            let target = targets.isEmpty ? nil : targets[i % targets.count]
            let workerBase = o.dir ?? target?.dir ?? (fanout ? fm.currentDirectoryPath : nil)
            if let workerBase { _ = try requireDirectory(workerBase) }
            var dir = workerBase
            if o.worktree, let base = workerBase {
                let parent = URL(fileURLWithPath: base).appendingPathComponent(".astra-worktrees")
                try fm.createDirectory(at: parent, withIntermediateDirectories: true)
                guard try parent.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true else { throw Failure("worktree parent is a symlink") }
                while fm.fileExists(atPath: parent.appendingPathComponent("worker_\(workerNumber)").path) { workerNumber += 1 }
                let path = parent.appendingPathComponent("worker_\(workerNumber)").path
                try _ = git(base, ["worktree","add","--detach",path,"HEAD"])
                created.append((base, path))
                dir = path
            }
            jobs.append(try Job(model: o.model ?? target?.model, effort: o.effort ?? target?.effort, index: i+1, prompt: task, thread: threads[i % threads.count], dir: dir, path: fanout ? nil : o.replyFile))
        }
    } catch {
        // No prompts have been submitted yet. Only remove clean worktrees created here.
        for (base, path) in created { _ = try? git(base, ["worktree","remove",path]) }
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
    let track = !fanout && o.noWait
    if track {
        try jobsFile.access { rows in
            guard !rows.contains(where: { $0.reply_file == job.path }), !fm.fileExists(atPath: job.path) else {
                throw Failure("reply file already in use: " + job.path)
            }
            if let named {
                let chats = try JSONDecoder().decode([NamedChat].self, from: chatsFile.bytes())
                guard chats.contains(where: { $0.alias == named.alias && $0.thread_id == named.thread_id }) else {
                    throw Failure("chat changed before submission; resolve the alias again")
                }
            }
            rows.append(TrackedJob(alias: named?.alias, id: job.id, thread_id: job.thread, reply_file: job.path,
                                   dir: job.dir, started_at: report.since.timeIntervalSince1970))
            return ((), true)
        }
    }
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
        if let error = firstError {
            // A queue timeout has ambiguous delivery. Preserve its reply path.
            if track, (error as? Failure)?.code != 2 { _ = try untrack(job.id) }
            throw error
        }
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
    case "watch":
        guard o.jsonl, !o.asJSON, o.operands.isEmpty else { throw Failure("use watch --jsonl [--count N] [-t seconds]") }
        try TrackedReplies().run(o, report: report, streaming: true)
    case "chats", "jobs", "next":
        report.data = ["ok":true, "command":command]
        if command == "chats" { try manageChats(o, report: report); return }
        guard o.operands.isEmpty else { throw Failure(command + " takes no paths") }
        if command == "next" {
            if let dir = o.dir { _ = try requireDirectory(dir) }
            try TrackedReplies().run(o, report: report, streaming: false)
        } else {
            report.data["jobs"] = try jobsFile.read().map { job -> Object in
                let status = ready(job.reply_file) ? "done" : "running"
                report.line(job.label + "\t" + status + "\t" + URL(fileURLWithPath: job.reply_file).lastPathComponent)
                return ["alias":job.alias as Any,"thread_id":job.thread_id,"reply_file":job.reply_file,
                        "dir":job.dir as Any,"started_at":job.started_at,"status":status]
            }
        }
    case "wait":
        if o.any { try selectReply(o, report: report); return }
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
        var properties: [String: Object] = fields.mapValues { type in
            type == "array" ? ["type": type, "items": ["type":"string"], "minItems": 1] : ["type": type]
        }
        if fields["effort"] != nil { properties["effort"] = ["type":"string","enum":Effort.allCases.map(\.rawValue)] }
        return ["name": "astra_" + name, "description": description,
                "inputSchema": ["type":"object","properties":properties,"required":required,"additionalProperties":false] as Object]
    }
    func options(_ args: Object) throws -> Options {
        guard required.allSatisfy({ args[$0] != nil }) else { throw Failure("missing required tool arguments") }
        var result = try Options(name, [])
        if name == "chats" {
            let action = args["action"] as? String ?? "list"
            result.operands = [action]
            if let alias = args["alias"] as? String { result.operands.append(alias) }
            if let target = args[action == "rename" ? "new_alias" : "thread_id"] as? String { result.operands.append(target) }
        }
        for (key, value) in args {
            guard let type = fields[key] else { throw Failure("unknown argument " + key) }
            switch type {
            case "string":
                guard let s = value as? String, !s.isEmpty else { throw Failure("expected nonempty string: " + key) }
                switch key {
                case "role": result.role = s
                case "chat": result.aliases = [s]
                case "model": result.model = s
                case "effort": result.effort = try Effort.parse(s)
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
        MCPTool(name:"chats", description:"List named chats (default), add or update an alias with thread_id, rename with new_alias, or rm an alias. List includes each role and live status.", fields:["model":"string","effort":"string","new_alias":"string","action":"string","alias":"string","thread_id":"string","role":"string","dir":"string"], required:[]),
        MCPTool(name:"next", description:"Consume the first completed tracked job.", fields:["timeout":"number","idle_timeout":"number"], required:[]),
        MCPTool(name:"status", description:"Inspect the selected Codex CLI and chat.", fields:[:], required:[]),
        MCPTool(name:"send", description:"Queue a prompt in an existing Codex chat.", fields:["model":"string","effort":"string","chat":"string","prompt":"string","thread_id":"string","dir":"string","timeout":"number","idle_timeout":"number","no_wait":"boolean","checkpoint":"boolean"], required:["prompt"]),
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
astra-bridge chats rename <old_alias> <new_alias>
astra-bridge chats add <alias> <thread_id> [--model model] [--effort level] [--role purpose] [-d dir] [--json]
astra-bridge chats list [--json] | chats discover [-n limit] [--json] | chats rm <alias>
astra-bridge watch --jsonl [--count n] [-t seconds]
astra-bridge jobs [--json]
astra-bridge next [-t seconds] [--idle-timeout seconds] [--stream] [--json]
astra-bridge send [--thread id | --chat alias] [--model model] [--effort level] [-d dir] [-f prompt_file] [-o reply_file] [--checkpoint] [--no-wait] [prompt]
astra-bridge wait [--any] <reply_file>... [-d dir]
astra-bridge fanout (--task prompt | --tasks-file tasks.jsonl)... [--thread id | --chat alias]... [--model model] [--effort level] [-d dir] [--worktree]
astra-bridge diff -d dir [-m minutes] [--json]
astra-bridge rollback <checkpoint_id> -d dir
astra-bridge mcp

Effort levels: low, medium, high, xhigh. Turn flags override each alias default independently.
send, wait and fanout accept -t/--timeout seconds (default 300), --idle-timeout seconds,
--stream and --json. A hard timeout exits 2. A stall exits 3. JSONL takes strings or {"prompt":"..."}.
"""
let arguments = Array(CommandLine.arguments.dropFirst())
guard let command = arguments.first else { print(usage); exit(1) }
if ["-h","--help"].contains(command) { print(usage); exit(0) }
if command == "mcp" { serveMCP(); exit(0) }
let cliArgs = Array(arguments.dropFirst())
let report = Report(command, machine: cliArgs.prefix(while: { $0 != "--" }).contains("--json"), directOutput: true)
do {
    try execute(command, Options(command, cliArgs), report)
    report.finish()
} catch {
    report.finish(error)
    exit((error as? Failure)?.code ?? 1)
}
