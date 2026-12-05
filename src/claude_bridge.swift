import AppKit
import ApplicationServices
import Foundation
import Darwin

let claudeBundleID = "com.anthropic.claudefordesktop"
let doneSentinel = "<!--DONE-->"

struct BridgeError: Error, CustomStringConvertible {
    let message: String
    var description: String { message }
}

func findClaudeApp() -> NSRunningApplication? {
    NSWorkspace.shared.runningApplications.first { $0.bundleIdentifier == claudeBundleID }
}

func axString(_ el: AXUIElement, _ attr: String) -> String {
    var val: AnyObject?
    if AXUIElementCopyAttributeValue(el, attr as CFString, &val) == .success, let s = val as? String {
        return s
    }
    return ""
}

func axInt(_ el: AXUIElement, _ attr: String) -> Int? {
    var val: AnyObject?
    if AXUIElementCopyAttributeValue(el, attr as CFString, &val) == .success {
        if let n = val as? NSNumber { return n.intValue }
        if let i = val as? Int { return i }
    }
    return nil
}

func getClaudeWindows(_ app: NSRunningApplication, allowActivate: Bool) -> (wins: [AXUIElement], prevApp: NSRunningApplication?) {
    let axApp = AXUIElementCreateApplication(app.processIdentifier)
    AXUIElementSetAttributeValue(axApp, "AXManualAccessibility" as CFString, kCFBooleanTrue)

    var winVal: AnyObject?
    AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &winVal)
    var wins = (winVal as? [AXUIElement]) ?? []
    if !wins.isEmpty || !allowActivate {
        return (wins, nil)
    }

    let prev = NSWorkspace.shared.frontmostApplication
    app.activate(options: [.activateAllWindows])
    for _ in 0..<80 {
        AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &winVal)
        wins = (winVal as? [AXUIElement]) ?? []
        if !wins.isEmpty { break }
        Thread.sleep(forTimeInterval: 0.01)
    }
    Thread.sleep(forTimeInterval: 0.12)
    return (wins, prev)
}

typealias Object = [String: Any]
let null = NSNull()
let tabNames = ["science", "new", "projects", "artifacts", "plugins"]
let runningTime = { ProcessInfo.processInfo.systemUptime }
func fail(_ message: String) -> BridgeError { BridgeError(message: message) }
struct DeadlineExpired: Error, CustomStringConvertible {
    let description: String
}

func values(_ el: AXUIElement, _ names: [String]) -> [Any] {
    var result: CFArray?
    guard AXUIElementCopyMultipleAttributeValues(el, names as CFArray, [], &result) == .success else { return [] }
    return result as? [Any] ?? []
}

struct DesktopTree {
    var box: AXUIElement?
    var send: AXUIElement?
    var science: AXUIElement?
    var model: String?
    var web: AXUIElement?
    var tabs: [String: AXUIElement] = [:]
    var chats: [(String, AXUIElement)] = []
    var sidebarFound = false

    init(_ roots: [AXUIElement], includeChats: Bool = false) {
        let attrs = [kAXRoleAttribute, kAXTitleAttribute, kAXDescriptionAttribute, "AXPlaceholderValue",
                     kAXSubroleAttribute, "AXDOMIdentifier", kAXURLAttribute, kAXChildrenAttribute] as [String]
        var stack = roots.reversed().map { ($0, false, false, Optional<AXUIElement>.none) }
        var visited = 0
        while let (el, inNav, inRecents, parentWeb) = stack.popLast(), visited < 10000 {
            visited += 1
            let v = values(el, attrs)
            guard v.count == attrs.count else { continue }
            let role = v[0] as? String ?? ""
            let label = [v[1], v[2]].compactMap { $0 as? String }.first { !$0.isEmpty } ?? ""
            let lower = label.lowercased()
            let subrole = v[4] as? String ?? ""
            let identifier = (v[5] as? String ?? "").lowercased()
            // Conversation messages cannot contain application navigation or a composer.
            if subrole == "AXDocumentArticle" { continue }
            let children = v[7] as? [AXUIElement] ?? []
            let container = ["AXGroup","AXList","AXOutline","AXScrollArea","AXSplitGroup"].contains(role)
            let recentLabels = ["recents","recent","recent chats","recent conversations","chats"]
            let recents = inRecents || (container && (recentLabels.contains(lower) || identifier.contains("recent-chat")))
            let nav = inNav || recents || role == "AXNavigation" || (subrole.contains("LandmarkNavigation") || subrole == "AXSidebar")
                || (container && (lower.contains("sidebar") || identifier.contains("sidebar") || lower == "navigation"))
            sidebarFound = sidebarFound || nav
            let currentWeb = role == "AXWebArea" ? el : parentWeb
            if role == "AXWebArea", web == nil { web = el }
            if role == "AXTextArea" && (lower.contains("prompt to claude") || (v[3] as? String)?.lowercased() == "reply") {
                box = el
                if let currentWeb { web = currentWeb }
            }
            if role == "AXCheckBox" && lower == "science mode" { science = el }
            if role == "AXPopUpButton" && lower.hasPrefix("model:") { model = String(label.dropFirst(6)).trimmingCharacters(in: .whitespaces) }
            if ["AXButton","AXLink","AXRadioButton","AXTab"].contains(role) {
                if role == "AXButton" && lower == "send message" { send = el }
                for name in tabNames where lower == name || lower == name + " tab" ||
                    (name == "science" && lower.hasPrefix("science beta")) || (name == "new" && lower == "new chat") {
                    if tabs[name] == nil || nav { tabs[name] = el }
                }
                let url = (v[6] as? URL) ?? (v[6] as? String).flatMap(URL.init(string:))
                let path = url?.pathComponents ?? []
                let chatLink = path.count >= 3 && path[path.count-2] == "chat" && UUID(uuidString: path.last!) != nil
                let namedChat = lower.hasPrefix("open chat: ") || lower.hasPrefix("open conversation: ")
                if includeChats && nav && !label.isEmpty && (chatLink || namedChat || (recents && ["AXButton","AXLink"].contains(role)
                    && !["more","more options","options","show all","all chats"].contains(lower)
                    && !recentLabels.contains(lower) && tabs[lower] == nil)) {
                    chats.append((label, el))
                }
            }
            // Claude wraps the Recents heading and its menu together. Subsequent
            // siblings of that header are chat rows, each with a separate menu.
            if includeChats, nav && !recents && container && children.count > 1 {
                var followingHeader = false
                var descendants: [(AXUIElement, Bool, Bool, AXUIElement?)] = []
                for child in children {
                    descendants.append((child, nav, followingHeader, currentWeb))
                    if !followingHeader {
                        let v = values(child, [kAXRoleAttribute, kAXTitleAttribute, kAXChildrenAttribute])
                        guard v.count == 3 else { continue }
                        var heading = v
                        if v[0] as? String == "AXGroup", let first = (v[2] as? [AXUIElement])?.first {
                            heading = values(first, [kAXRoleAttribute, kAXTitleAttribute])
                        }
                        if heading.count >= 2, heading[0] as? String == "AXHeading",
                           recentLabels.contains((heading[1] as? String ?? "").lowercased()) { followingHeader = true }
                    }
                }
                stack.append(contentsOf: descendants.reversed())
            } else {
                for child in children.reversed() { stack.append((child, nav, recents, currentWeb)) }
            }
        }
    }
}

func texts(_ roots: [AXUIElement]) -> [String] {
    var stack = Array(roots.reversed()), result: [String] = []
    var count = 0
    let attrs = [kAXRoleAttribute, kAXValueAttribute, kAXChildrenAttribute] as [String]
    while let el = stack.popLast(), count < 10000 {
        count += 1
        let v = values(el, attrs)
        guard v.count == 3 else { continue }
        if v[0] as? String == "AXStaticText", let text = v[1] as? String, !text.isEmpty { result.append(text) }
        if let children = v[2] as? [AXUIElement] { stack.append(contentsOf: children.reversed()) }
    }
    return result
}

func press(_ el: AXUIElement?, _ label: String) throws {
    guard let el else { throw fail("Could not find " + label) }
    let err = AXUIElementPerformAction(el, kAXPressAction as CFString)
    guard err == .success else { throw fail("AXPress failed for \(label) (\(err.rawValue))") }
}

func setScience(_ desired: Bool?, tree: DesktopTree) throws -> Bool {
    guard let cb = tree.science, let value = axInt(cb, kAXValueAttribute) else { throw fail("Science mode checkbox unavailable") }
    let current = value != 0
    guard let desired, desired != current else { return current }
    try press(cb, "Science mode")
    let until = runningTime() + 1
    repeat {
        if let value = axInt(cb, kAXValueAttribute), (value != 0) == desired { return desired }
        Thread.sleep(forTimeInterval: 0.025)
    } while runningTime() < until
    throw fail("Science mode change was not confirmed")
}

func inject(_ text: String, tree: DesktopTree, app: NSRunningApplication, allowActivate: Bool) throws -> String {
    guard let box = tree.box else { throw fail("Claude prompt box unavailable") }
    guard axString(box, kAXValueAttribute).isEmpty else { throw fail("Composer already contains a draft") }
    let set = AXUIElementSetAttributeValue(box, kAXValueAttribute as CFString, text as CFString)
    if set == .success {
        let until = runningTime() + 0.060
        var button = tree.send
        repeat {
            if axString(box, kAXValueAttribute) == text {
                if button == nil { button = DesktopTree(Array(getClaudeWindows(app, allowActivate: false).wins.prefix(1))).send }
                if let button, axInt(button, kAXEnabledAttribute) != 0 {
                    try press(button, "Send message")
                    return "ax-background"
                }
            }
            Thread.sleep(forTimeInterval: 0.002)
        } while runningTime() < until
    }
    guard allowActivate else { throw fail("Composer did not confirm the requested AXValue; message was not pressed") }
    let previous = NSWorkspace.shared.frontmostApplication
    defer { if let previous, previous.bundleIdentifier != claudeBundleID { previous.activate(options: []) } }
    app.activate(options: [.activateAllWindows])
    guard AXUIElementSetAttributeValue(box, kAXFocusedAttribute as CFString, kCFBooleanTrue) == .success else { throw fail("Composer focus unavailable") }
    // Target the application directly. Preserve the user's clipboard, even on failure.
    guard axString(box, kAXValueAttribute).isEmpty else { throw fail("Composer changed during send") }
    let pasteboard = NSPasteboard.general
    let saved = (pasteboard.pasteboardItems ?? []).map { item -> NSPasteboardItem in
        let copy = NSPasteboardItem()
        for type in item.types {
            if let data = item.data(forType: type) { copy.setData(data, forType: type) }
        }
        return copy
    }
    pasteboard.clearContents()
    guard pasteboard.setString(text, forType: .string) else {
        pasteboard.writeObjects(saved)
        throw fail("Cannot prepare focused paste")
    }
    let change = pasteboard.changeCount
    defer {
        if pasteboard.changeCount == change {
            pasteboard.clearContents()
            if !saved.isEmpty { pasteboard.writeObjects(saved) }
        }
    }
    let source = CGEventSource(stateID: .privateState)
    for down in [true, false] {
        guard let key = CGEvent(keyboardEventSource: source, virtualKey: 9, keyDown: down) else { throw fail("Cannot create paste event") }
        key.flags = .maskCommand
        key.postToPid(app.processIdentifier)
    }
    let until = runningTime() + 1
    while runningTime() < until {
        if axString(box, kAXValueAttribute) == text {
            try press(tree.send ?? DesktopTree(getClaudeWindows(app, allowActivate: false).wins).send, "Send message")
            return "ax-focus-paste"
        }
        Thread.sleep(forTimeInterval: 0.01)
    }
    throw fail("Focused composer did not confirm the pasted prompt")
}

func watchFD(_ fd: Int32, _ queue: Int32) throws {
    var change = kevent64_s()
    change.ident = UInt64(fd)
    change.filter = Int16(EVFILT_VNODE)
    change.flags = UInt16(EV_ADD | EV_CLEAR)
    change.fflags = UInt32(NOTE_WRITE | NOTE_EXTEND | NOTE_DELETE | NOTE_RENAME | NOTE_ATTRIB)
    guard kevent64(queue, &change, 1, nil, 0, 0, nil) == 0 else { throw fail("Cannot register vnode: " + String(cString: strerror(errno))) }
}

func waitFile(_ url: URL, timeout: Double, ready: Bool = false) throws -> String {
    let dir = open(url.deletingLastPathComponent().path, O_EVTONLY | O_DIRECTORY | O_CLOEXEC)
    guard dir >= 0 else { throw fail("Reply directory unavailable") }
    defer { close(dir) }
    let queue = kqueue()
    guard queue >= 0 else { throw fail("Cannot create kqueue") }
    defer { close(queue) }
    try watchFD(dir, queue)
    if ready { fputs("READY\n", stderr); fflush(stderr) }
    var file: Int32 = -1
    defer { if file >= 0 { close(file) } }
    let end = runningTime() + timeout
    while true {
        var current = stat(), watched = stat()
        if file >= 0 && (stat(url.path, &current) != 0 || fstat(file, &watched) != 0 ||
                          current.st_ino != watched.st_ino || current.st_dev != watched.st_dev) {
            close(file); file = -1
        }
        if file < 0 {
            file = open(url.path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
            if file >= 0 {
                guard fstat(file, &watched) == 0, watched.st_mode & S_IFMT == S_IFREG else { throw fail("Expected a regular reply file") }
                try watchFD(file, queue)
            } else if errno != ENOENT { throw fail("Cannot open reply file: " + String(cString: strerror(errno))) }
        }
        if file >= 0 {
            let handle = FileHandle(fileDescriptor: file, closeOnDealloc: false)
            try handle.seek(toOffset: 0)
            if let data = try handle.readToEnd(), let text = String(data: data, encoding: .utf8) {
                let body = text.trimmingCharacters(in: .newlines)
                if body == doneSentinel { return "" }
                if body.hasSuffix(doneSentinel), body.dropLast(doneSentinel.count).last?.isNewline == true {
                    return body.dropLast(doneSentinel.count).trimmingCharacters(in: .whitespacesAndNewlines)
                }
            }
        }
        let rem = end - runningTime()
        guard rem > 0 else { throw DeadlineExpired(description: "Timed out waiting for " + url.path) }
        var ts = timespec(tv_sec: Int(rem), tv_nsec: Int((rem - floor(rem)) * 1e9))
        var event = kevent64_s()
        let n = kevent64(queue, nil, 0, &event, 1, 0, &ts)
        if n < 0 && errno != EINTR { throw fail("kevent64 wait failed") }
    }
}

struct Request {
    let cmd: String
    var args: [String] = []
    var json = false, activate = false, new = false, science = false, noWait = false, ready = false
    var dir: String?, file: String?, output: String?
    var timeout: Double, lines = 25
    init(_ command: String) {
        cmd = command
        timeout = command == "chat" ? 90 : 300
    }
    init(_ argv: [String]) throws {
        guard let command = argv.first else { throw fail(usage) }
        self.init(command)
        var i = 1
        while i < argv.count {
            let key = argv[i]
            i += 1
            func value() throws -> String {
                guard i < argv.count else { throw fail("Missing value for " + key) }
                defer { i += 1 }
                return argv[i]
            }
            switch key {
            case "--": args += argv[i...]; return
            case "--allow-activate": activate = true
            case "--json": json = true
            case "--new" where ["chat","send"].contains(cmd): new = true
            case "--science" where ["chat","send"].contains(cmd): science = true
            case "--no-wait" where cmd == "send": noWait = true
            case "--ready" where cmd == "wait": ready = true
            case "-f", "--file", "-d", "--dir", "-o", "--reply-file":
                guard cmd == "send" else { throw fail("Unexpected option: " + key) }
                let v = try value()
                if ["-f","--file"].contains(key) { file = v }
                else if ["-d","--dir"].contains(key) { dir = v }
                else { output = v }
            case "-t", "--timeout":
                guard ["send","chat","wait"].contains(cmd), let n = Double(try value()), n.isFinite, n > 0, n <= Double(Int32.max) else { throw fail("Invalid timeout") }
                timeout = n
            case "-n" where cmd == "read":
                guard let n = Int(try value()), n >= 0 else { throw fail("Invalid line count") }
                lines = n
            default:
                guard !key.hasPrefix("-") else { throw fail("Unknown option: " + key) }
                args.append(key)
            }
        }
    }
}

let usage = """
claude-bridge status [--json]
claude-bridge chats list | chats switch <substring>
claude-bridge tab <science|new|projects|artifacts|plugins>
claude-bridge science <on|off|status>
claude-bridge chat [--new] [--science] [-t seconds] [--json] [prompt]
claude-bridge send [--new] [--science] [-d dir] [-o reply_file] [-f prompt_file] [-t seconds] [--no-wait] [--json] [prompt]
claude-bridge wait <reply_file> [-t seconds] [--ready] [--json]
claude-bridge read [-n lines]
claude-bridge mcp
Desktop commands use background accessibility by default. --allow-activate opts into foreground access.
"""

func run(_ r: Request) throws -> Object {
    let a = r.args
    if r.cmd == "wait" {
        guard a.count == 1 else { throw fail("wait requires a reply path") }
        return ["reply": try waitFile(URL(fileURLWithPath: a[0]), timeout: r.timeout, ready: r.ready)]
    }
    guard ["status","tab","science","chats","read","chat","send"].contains(r.cmd) else { throw fail(usage) }
    let app = findClaudeApp()
    let trusted = AXIsProcessTrusted()
    let (wins, prev) = app.flatMap { trusted ? getClaudeWindows($0, allowActivate: r.activate) : nil } ?? ([], nil)
    defer { if let prev, prev.bundleIdentifier != claudeBundleID { prev.activate(options: []) } }
    // Bind every action to a single window; never mix a composer and a button from different chats.
    let roots = Array(wins.prefix(1))
    var tree = DesktopTree(roots, includeChats: r.cmd == "chats")
    if r.cmd == "status" {
        guard a.isEmpty else { throw fail("status takes no arguments") }
        return ["claude_running": app != nil, "pid": app?.processIdentifier as Any,
                "windows_visible_without_activate": !wins.isEmpty && prev == nil,
                "accessibility_trusted": trusted, "model":tree.model as Any,
                "science_mode":tree.science.flatMap { axInt($0, kAXValueAttribute) }.map { $0 != 0 } as Any,
                "prompt_box_found":tree.box != nil, "send_button_found":tree.send != nil]
    }
    guard let app else { throw fail("Claude Desktop is not running") }
    guard trusted else { throw fail("Accessibility permission unavailable") }
    guard !roots.isEmpty else { throw fail("No Claude window exposed to background accessibility on this Space") }
    switch r.cmd {
    case "read":
        guard a.isEmpty else { throw fail("read takes only options") }
        return ["lines":Array(texts(roots).suffix(r.lines))]
    case "tab":
        guard a.count == 1, tabNames.contains(a[0]) else { throw fail("Expected tab: " + tabNames.joined(separator: ", ")) }
        try press(tree.tabs[a[0]], a[0])
        return ["tab":a[0]]
    case "science":
        let mode = a.first ?? "status"
        guard a.count <= 1, ["on","off","status"].contains(mode) else { throw fail("Expected science on, off, or status") }
        return ["science_mode":try setScience(mode == "status" ? nil : mode == "on", tree: tree)]
    case "chats":
        guard tree.sidebarFound else { throw fail("Claude sidebar unavailable") }
        if a == ["list"] { return ["chats":tree.chats.map { $0.0 }] }
        guard a.count >= 2, a[0] == "switch" else { throw fail("Expected chats list or chats switch <substring>") }
        let query = a.dropFirst().joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { throw fail("Chat substring is empty") }
        let exact = tree.chats.filter { $0.0.caseInsensitiveCompare(query) == .orderedSame }
        let matches = exact.isEmpty ? tree.chats.filter { $0.0.localizedCaseInsensitiveContains(query) } : exact
        guard matches.count == 1 else { throw fail(matches.isEmpty ? "No matching recent chat" : "Ambiguous chat name; use a longer substring") }
        try press(matches[0].1, matches[0].0)
        return ["chat":matches[0].0]
    default: break
    }
    guard r.file == nil || a.isEmpty else { throw fail("Choose a prompt file or prompt text") }
    let raw: String
    if let file = r.file { raw = try String(contentsOfFile: file, encoding: .utf8) }
    else if !a.isEmpty { raw = a.joined(separator: " ") }
    else { raw = String(decoding: FileHandle.standardInput.readDataToEndOfFile(), as: UTF8.self) }
    let prompt = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !prompt.isEmpty else { throw fail("Empty prompt") }
    let id = UUID().uuidString
    let startTag = "[[S_\(id)]]", endTag = "[[E_\(id)]]"
    var path: URL?
    let wrapped: String
    if r.cmd == "send" {
        let dir = r.dir.map { URL(fileURLWithPath: $0, isDirectory: true) } ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads")
        let dest = r.output.map { URL(fileURLWithPath: $0) } ?? dir.appendingPathComponent(".claude_reply_\(id).md")
        var isDirectory: ObjCBool = false
        guard !FileManager.default.fileExists(atPath: dest.path),
              FileManager.default.fileExists(atPath: dest.deletingLastPathComponent().path, isDirectory: &isDirectory),
              isDirectory.boolValue else { throw fail("Reply path must be unused in an existing directory") }
        path = dest
        wrapped = prompt + "\n[Handoff] Write the final reply beside " + dest.path + " in a temporary file. End with the exact line " + doneSentinel + ", then atomically rename the file to " + dest.path
    } else {
        wrapped = prompt + "\nWrap your reply in two marker lines. The final line is " + endTag + ". The first line is " + startTag + "."
    }
    if r.new {
        func route(_ web: AXUIElement?) -> URL? {
            guard let web, let raw = values(web, [kAXURLAttribute]).first else { return nil }
            return (raw as? URL) ?? (raw as? String).flatMap(URL.init(string:))
        }
        let original = route(tree.web)
        var ready = false
        try press(tree.tabs["new"], "New chat")
        let end = runningTime() + 2
        repeat {
            Thread.sleep(forTimeInterval: 0.025)
            tree = DesktopTree(Array(getClaudeWindows(app, allowActivate: false).wins.prefix(1)))
            if let box = tree.box, axString(box, kAXValueAttribute).isEmpty {
                if let original, original.path.contains("/chat/") {
                    guard let current = route(tree.web), current.path != original.path else { continue }
                }
                ready = true
                break
            }
        } while runningTime() < end
        guard ready else { throw fail("New conversation was not confirmed") }
    }
    if r.science {
        // In an explicitly new conversation, Claude may put the toggle behind Science Beta.
        if r.new && tree.science == nil {
            try press(tree.tabs["science"], "Science")
            let end = runningTime() + 2
            repeat {
                Thread.sleep(forTimeInterval: 0.025)
                tree = DesktopTree(Array(getClaudeWindows(app, allowActivate: false).wins.prefix(1)))
            } while tree.science == nil && runningTime() < end
        }
        _ = try setScience(true, tree: tree)
    }
    let started = runningTime()
    let method = try inject(wrapped, tree: tree, app: app, allowActivate: r.activate)
    var result: Object = ["method":method, "send_ms":(runningTime()-started)*1000]
    if let path {
        result["reply_file"] = path.path
        if !r.noWait { result["reply"] = try waitFile(path, timeout: r.timeout) }
    } else {
        let end = runningTime() + r.timeout
        var web = tree.web
        while runningTime() < end {
            let nextScan = runningTime() + 0.025
            if web == nil || axString(web!, kAXRoleAttribute) != "AXWebArea" {
                web = DesktopTree(Array(getClaudeWindows(app, allowActivate: false).wins.prefix(1))).web
            }
            if let web {
                let joined = texts([web]).joined(separator: "\n")
                if let s = joined.range(of: startTag, options: .backwards),
                   let e = joined.range(of: endTag, range: s.upperBound..<joined.endIndex) {
                    result["reply"] = joined[s.upperBound..<e.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
                    break
                }
            }
            let pause = min(nextScan, end) - runningTime()
            if pause > 0 { Thread.sleep(forTimeInterval: pause) }
        }
        guard result["reply"] != nil else { throw DeadlineExpired(description: "Timed out waiting for tagged Claude reply") }
    }
    result["elapsed_ms"] = (runningTime()-started)*1000
    return result
}

func encode(_ object: Object) throws -> String {
    String(decoding: try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes]), as: UTF8.self)
}
func emit(_ object: Object) throws {
    try FileHandle.standardOutput.write(contentsOf: Data((try encode(object) + "\n").utf8))
}

struct Tool {
    let command: String, description: String
    let properties: [String: Object]
    let required: [String]
    var name: String { "claude_" + command }
    var definition: Object {
        ["name":name, "description":description, "inputSchema":["type":"object","properties":properties,
            "required":required,"additionalProperties":false] as Object]
    }
    func request(_ args: Object) throws -> Request {
        guard required.allSatisfy({ args[$0] != nil }), args.keys.allSatisfy({ properties[$0] != nil }) else { throw fail("Missing or unknown tool arguments") }
        var r = Request(command)
        for (key, value) in args {
            switch properties[key]?["type"] as? String {
            case "string":
                guard let s = value as? String, !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                      (properties[key]?["enum"] as? [String])?.contains(s) != false else { throw fail("Invalid " + key) }
            case "boolean":
                guard let n = value as? NSNumber, CFGetTypeID(n) == CFBooleanGetTypeID() else { throw fail("Expected boolean " + key) }
            case "number":
                guard let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(), n.doubleValue > 0,
                      n.doubleValue <= Double(Int32.max) else { throw fail("Invalid " + key) }
            default: throw fail("Unknown property " + key)
            }
        }
        if command == "chats" {
            let op = args["action"] as? String ?? "list"
            r.args = [op]
            if op == "switch" {
                guard let q = args["substring"] as? String else { throw fail("switch requires substring") }
                r.args.append(q)
            } else if args["substring"] != nil { throw fail("substring requires switch") }
        } else if let argument = (args["prompt"] ?? args["tab"] ?? args["mode"]) as? String { r.args = [argument] }
        r.new = args["new"] as? Bool ?? false
        r.science = args["science"] as? Bool ?? false
        r.noWait = args["no_wait"] as? Bool ?? false
        r.dir = args["dir"] as? String
        r.output = args["reply_file"] as? String
        if let n = args["timeout"] as? NSNumber { r.timeout = n.doubleValue }
        return r
    }
}

let string: Object = ["type":"string"], boolean: Object = ["type":"boolean"]
let turnFields: [String:Object] = ["prompt":string,"new":boolean,"science":boolean,"timeout":["type":"number","exclusiveMinimum":0]]
let tools = [
    Tool(command:"status", description:"Inspect Claude Desktop through background accessibility.", properties:[:], required:[]),
    Tool(command:"chat", description:"Send a prompt and read a tagged reply from the conversation.", properties:turnFields, required:["prompt"]),
    Tool(command:"send", description:"Send a prompt with a file handoff in a Claude-mounted directory.", properties:turnFields.merging(["dir":string,"reply_file":string,"no_wait":boolean]) { a,_ in a }, required:["prompt"]),
    Tool(command:"tab", description:"Open a Claude Desktop tab.", properties:["tab":["type":"string","enum":tabNames]], required:["tab"]),
    Tool(command:"science", description:"Read or change Science mode.", properties:["mode":["type":"string","enum":["on","off","status"]]], required:["mode"]),
    Tool(command:"chats", description:"List recent sidebar chats or switch by a unique substring.", properties:["action":["type":"string","enum":["list","switch"]],"substring":string], required:[])
]

func serve() throws {
    while let line = readLine() {
        func rpcError(_ id: Any, _ code: Int, _ message: String) throws {
            try emit(["jsonrpc":"2.0","id":id,"error":["code":code,"message":message] as Object])
        }
        let parsed: Any
        do { parsed = try JSONSerialization.jsonObject(with: Data(line.utf8),options:.fragmentsAllowed) }
        catch { try rpcError(null, -32700, "Parse error"); continue }
        guard let msg = parsed as? Object, msg["jsonrpc"] as? String == "2.0", let method = msg["method"] as? String else {
            try rpcError(null, -32600, "Invalid Request"); continue
        }
        guard let id = msg["id"] else { continue } // Notifications have no response.
        let params = msg["params"] as? Object ?? [:]
        let result: Object
        switch method {
        case "initialize":
            result = ["protocolVersion":"2025-06-18","capabilities":["tools":Object()],"serverInfo":["name":"claude-bridge","version":"1.0"]]
        case "ping": result = [:]
        case "tools/list": result = ["tools":tools.map(\.definition)]
        case "tools/call":
            guard let tool = tools.first(where: { $0.name == params["name"] as? String }) else {
                try rpcError(id, -32602, "Unknown tool"); continue
            }
            let request: Request
            do {
                guard params["arguments"] == nil || params["arguments"] is Object else { throw fail("Expected arguments object") }
                request = try tool.request(params["arguments"] as? Object ?? [:])
            } catch let problem { try rpcError(id, -32602, String(describing: problem)); continue }
            do {
                let output = try run(request).merging(["ok":true]) { a,_ in a }
                result = ["isError":false,"content":[["type":"text","text":try encode(output)]]]
            } catch let problem {
                result = ["isError":true,"content":[["type":"text","text":String(describing: problem)]]]
            }
        default: try rpcError(id, -32601, "Method not found"); continue
        }
        try emit(["jsonrpc":"2.0","id":id,"result":result])
    }
}

let argv = Array(CommandLine.arguments.dropFirst())
do {
    if argv == ["mcp"] { try serve() }
    else if argv == ["--help"] || argv == ["-h"] { print(usage) }
    else {
        let request = try Request(argv)
        let object = try run(request)
        if request.json { try emit(object.merging(["ok":true]) { a,_ in a }) }
        else if let reply = object["reply"] as? String { print(reply) }
        else if let file = object["reply_file"] as? String { print("REPLY_FILE=" + file) }
        else if let rows = (object["chats"] ?? object["lines"]) as? [String] { for row in rows { print(row) } }
        else { for key in object.keys.sorted() { print("\(key): \(object[key]!)") } }
    }
} catch {
    let code: Int32 = error is DeadlineExpired ? 2 : 1
    if argv.contains("--json") { try? emit(["ok":false,"error":String(describing:error),"exit_code":code]) }
    else { fputs("Error: \(error)\n", stderr) }
    exit(code)
}
