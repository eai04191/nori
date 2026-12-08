// Control socket for "nori query …" and "nori focus …": queries about Spaces and windows, and the same actions as the hotkeys.
// One request per connection: the arguments joined by tabs, one line. Reply: JSON for a query, nothing for an action
// that worked, "error: …" otherwise. Then the daemon closes the connection. runClient is the other end.
// "subscribe" keeps the connection: one compact line of "query spaces" JSON now and after every change (publish below).
// The socket path and this format are public API (README, CLI): bars talk to the socket directly.

import Cocoa
import ServiceManagement

let controlPath = "/tmp/nori-ctl_\(user).socket"
var controlSource: DispatchSourceRead?

let usage = """
    error: usage:
      nori                    run nori itself
      nori query spaces [--current]
      nori query windows [--space N] [--current] [--app NAME] [--id WID] [--focused]
      nori subscribe
      nori focus left|right|first|last
      nori focus column N
      nori focus space N|up|down
      nori focus window WID
      nori focus slot N       Desktop N of the display that has focus
      nori focus monitor left|right|up|down|next|previous
      (any focus takes --instant: no animation)
      nori move left|right
      nori move space N|up|down
      nori move slot N
      nori move monitor left|right|up|down|next|previous
      nori width grow|shrink|next|previous|toggle-full
      nori center
      nori overview
      nori space add          a new Desktop on the display that has focus
      nori space remove N     removes Desktop N, its windows go to the first one of its display
      nori show floating
      nori toggle floating
      nori reload             read the config again
      nori problems           what is wrong right now, for a bug report
      nori uninstall          quit, and remove what nori put on this Mac; your config stays

    """

// nori with arguments: send them to the running nori, print its reply, exit 1 on an error.
func runClient(_ args: [String]) -> Never {
    if ["help", "-h", "--help"].contains(args[0]) {
        print(usage.dropFirst("error: ".count), terminator: "")
        exit(0)
    }
    if args == ["uninstall"] { runUninstall() }
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0, withAddress(controlPath, { connect(fd, $0, $1) }) == 0 else {
        fputs("nori is not running\n", stderr)
        exit(1)
    }
    var request = Array((args.joined(separator: "\t") + "\n").utf8)[...]
    while !request.isEmpty {
        let n = request.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
        guard n > 0 else { break }
        request = request.dropFirst(n)
    }
    var reply: [UInt8] = []
    var buffer = [UInt8](repeating: 0, count: 65536)
    if args == ["subscribe"] {
        while case let n = read(fd, &buffer, buffer.count), n > 0 { FileHandle.standardOutput.write(Data(buffer[..<n])) }
        fputs("nori quit\n", stderr)
        exit(2)  // like OmniWM's subscribe: a lost connection is not the stream's normal end
    }
    while case let n = read(fd, &buffer, buffer.count), n > 0 { reply += buffer[..<n] }
    let text = String(decoding: reply, as: UTF8.self)
    if text.hasPrefix("error:") {
        fputs(text, stderr)
        exit(1)
    }
    print(text, terminator: "")
    exit(0)
}

// Requests run on the main queue, between polls, so they see the same state as the hotkeys.
func startControl() {
    unlink(controlPath)
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    let mask = umask(0o177)  // owner only: the socket moves and focuses windows
    let bound = fd >= 0 && withAddress(controlPath, { bind(fd, $0, $1) }) == 0 && listen(fd, 8) == 0
    umask(mask)
    guard bound else {
        report(Problem(key: "control", title: "`nori` commands can't reach nori", help: "nori could not open \(controlPath), so the command line and status bars won't work."))
        return
    }
    let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .main)
    source.setEventHandler {
        let client = accept(fd, nil, nil)
        guard client >= 0 else { return }
        var uid: uid_t = 0, gid: gid_t = 0
        guard getpeereid(client, &uid, &gid) == 0, uid == getuid() else { close(client); return }
        var on: Int32 = 1  // a client gone before its reply must not kill the daemon with SIGPIPE
        setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        var timeout = timeval(tv_sec: 1, tv_usec: 0)  // a stuck client must not stall the daemon
        setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(client, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        var request: [UInt8] = []
        var buffer = [UInt8](repeating: 0, count: 4096)
        while !request.contains(10), request.count < 65536 {
            let n = read(client, &buffer, buffer.count)
            guard n > 0 else { break }
            request += buffer[..<n]
        }
        let line = String(decoding: request.prefix { $0 != 10 }, as: UTF8.self)
        if line == "subscribe" { return subscribe(client) }
        defer { close(client) }
        var reply = Array(handle(line.components(separatedBy: "\t")).utf8)[...]
        while !reply.isEmpty {
            let n = reply.withUnsafeBytes { write(client, $0.baseAddress, $0.count) }
            guard n > 0 else { break }
            reply = reply.dropFirst(n)
        }
    }
    source.resume()
    controlSource = source
}

// Subscribers get each line whole or not at all: a full buffer means the client stopped reading, and it is dropped
// rather than stall the daemon. Disconnected ones drop out on the next write.
var subscribers: [Int32] = []
var lastPublished = ""
var publishQueued = false

func subscribe(_ client: Int32) {
    var size: Int32 = 1 << 20
    setsockopt(client, SOL_SOCKET, SO_SNDBUF, &size, socklen_t(MemoryLayout<Int32>.size))
    _ = fcntl(client, F_SETFL, fcntl(client, F_GETFL) | O_NONBLOCK)
    publish(to: client)
}

func sendLine(_ fd: Int32, _ line: String) -> Bool {
    let sent = line.utf8CString.withUnsafeBytes { write(fd, $0.baseAddress, $0.count - 1) } == line.utf8.count
    if !sent { close(fd) }
    return sent
}

// Sends the snapshot to every subscriber if it changed, and to a new one in any case.
func publish(to new: Int32? = nil) {
    guard !subscribers.isEmpty || new != nil else { return }
    // Which window has focus is asked of the frontmost app, which just after a switch is busy activating: ~30 ms.
    focusQueue.async {
        let front = focusedWindowID()
        DispatchQueue.main.async { publish(to: new, front: front) }
    }
}

func publish(to new: Int32?, front: UInt32?) {
    guard !subscribers.isEmpty || new != nil else { return }
    let line = json(querySpaces([:], front: front), pretty: false)
    if line != lastPublished {
        lastPublished = line
        subscribers.removeAll { !sendLine($0, line) }
    }
    if let new, sendLine(new, line) { subscribers.append(new) }
}

// Called wherever state may have changed (poll, layout, a Space switch starting); a burst sends one snapshot, a moment
// later: built right after each action it held up the next key press and the start of the animation.
func publishSoon() {
    guard !subscribers.isEmpty, !publishQueued else { return }
    publishQueued = true
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
        publishQueued = false
        publish()
    }
}

func handle(_ args: [String]) -> String {
    debugLog("control \(args.joined(separator: " "))")
    // --instant on any focus: Spaces switch without the slide, windows move without the ease.
    let instant = args.contains("--instant")
    let args = args.filter { $0 != "--instant" }
    instantMoves = instant
    defer { instantMoves = false }
    let number = args.count == 3 ? Int(args[2]) : nil
    if let name = cliActions[args.joined(separator: " ")] {  // the key bindings' actions, Actions.swift
        actions[name]!()
        return ""
    }
    switch (args.first ?? "", args.count > 1 ? args[1] : "") {
    case ("reload", "") where args.count == 1:
        reloadSettings()
        return ""
    case ("problems", "") where args.count == 1:
        return problemReport()
    case ("uninstall", "") where args.count == 1:  // from runUninstall, the login item is the app's to remove
        try? SMAppService.mainApp.unregister()
        menuActions.quit()
        return ""
    case ("query", "spaces"):
        guard let opts = options(args.dropFirst(2), values: [], flags: ["--current"]) else { break }
        return json(querySpaces(opts))
    case ("query", "windows"):
        guard let opts = options(args.dropFirst(2), values: ["--space", "--app", "--id"], flags: ["--current", "--focused"]) else { break }
        return json(queryWindows(opts))
    case ("move", "space"):
        guard let n = number else { break }
        guard spaces().contains(where: { $0.number == n }) else { return "error: no Desktop \(n)\n" }
        moveFocused(toDesktop: n)
        return ""
    case ("move", "slot"):
        guard let n = number else { break }
        guard let desktop = desktopHere(n) else { return "error: no Desktop \(n) on this display\n" }
        moveFocused(toDesktop: desktop)
        return ""
    case ("focus", "column"):
        guard let n = number else { break }
        guard columns.indices.contains(n - 1) else { return "error: no column \(n)\n" }
        focusColumn(at: n - 1)
        return ""
    case ("focus", "space"):
        guard let n = number else { break }
        return (instant ? switchSpaceInstant(to: n) : switchToSpace(n)) ? "" : "error: no Desktop \(n), or its shortcut is off in Keyboard Shortcuts → Mission Control\n"
    case ("focus", "slot"):
        guard let n = number else { break }
        guard let desktop = desktopHere(n) else { return "error: no Desktop \(n) on this display\n" }
        return (instant ? switchSpaceInstant(to: desktop) : switchToSpace(desktop)) ? "" : "error: the shortcut of Desktop \(desktop) is off in Keyboard Shortcuts → Mission Control\n"
    case ("space", "add"):
        guard desktopsEditable else { return "error: nori can't add Desktops on this macOS, use Mission Control\n" }
        addDesktop(on: focusedDisplay())
        return ""
    case ("space", "remove"):
        guard let n = number else { break }
        guard desktopsEditable else { return "error: nori can't remove Desktops on this macOS, use Mission Control\n" }
        guard let sid = spaces().first(where: { $0.number == n })?.id else { return "error: no Desktop \(n)\n" }
        refreshDisplays()
        guard display(of: sid).spaces.filter({ !isFullscreen($0) }).count > 1 else { return "error: the last Desktop of a display stays\n" }
        removeDesktop(sid)
        return ""
    // From the payload in Dock, see its header.
    case ("payload", "desktops") where args.count == 3:
        desktopsEditable = args[2] == "1"
        RunLoop.main.perform(offerShortcuts)  // not the main queue: nori's own work there would wait for the alert
        return ""
    case ("payload", "layout-done"):
        if let n = number { spaceLayoutDone(n) }
        return ""
    case ("payload", "resize-settled") where args.count == 4:
        if let window = UInt32(args[2]), let width = Double(args[3]) { resizeSettled(window, CGFloat(width)) }
        return ""
    case ("payload", "hooks") where args.count == 3:
        hooksReported(args[2])
        payloadAnswered()
        return ""
    case ("focus", "window"):
        guard let n = number else { break }
        guard let listed = listWindows([]).first(where: { $0.win.id == n }) else { return "error: no window \(n)\n" }
        focusWindow(listed, instant: instant)
        return ""
    default:
        break
    }
    return usage
}

// "--name value" pairs and bare "--flag"s. nil for an unknown option or a missing value.
func options(_ args: ArraySlice<String>, values: Set<String>, flags: Set<String>) -> [String: String]? {
    var result: [String: String] = [:]
    var rest = args.makeIterator()
    while let arg = rest.next() {
        if flags.contains(arg) {
            result[arg] = ""
        } else if values.contains(arg), let value = rest.next() {
            result[arg] = value
        } else {
            return nil
        }
    }
    return result
}

func json(_ value: Any, pretty: Bool = true) -> String {
    if (value as? [Any])?.isEmpty == true { return "[]\n" }  // JSONSerialization pretty-prints it as "[\n\n]"
    let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .withoutEscapingSlashes, pretty ? .prettyPrinted : []])
    return (data.map { String(decoding: $0, as: UTF8.self) } ?? "null") + "\n"
}

// The Space a switch nori started is going to, until Dock gets there (pressDesktop). The deadline covers a switch
// that never happens.
var pendingSpace: (id: UInt64, until: CFTimeInterval)?

// The Space that has focus, or is about to: a bar lights the target up on the key press, not after Dock's slide.
func focusedSpace() -> UInt64 {
    let active = CGSGetActiveSpace(cid)
    if let pending = pendingSpace, pending.id != active, CACurrentMediaTime() < pending.until { return pending.id }
    pendingSpace = nil
    return active
}

// Spaces of all displays in Mission Control order. Desktops are numbered from 1 across displays,
// like the "Switch to Desktop N" shortcuts; fullscreen Spaces get no number. displayNumber: the same within its display.
// visible: shown on its display ("Current Space" there), with the switch target counted as shown already.
func spaces() -> [(id: UInt64, number: Int?, displayNumber: Int?, display: String, fullscreen: Bool, visible: Bool)] {
    let displays = managedDisplaySpaces()
    let focused = focusedSpace()
    var desktops = 0
    return displays.flatMap { display in
        let list = display["Spaces"] as? [[String: Any]] ?? []
        let ids = list.map { ($0["id64"] as? NSNumber)?.uint64Value ?? 0 }
        let current = ((display["Current Space"] as? [String: Any])?["id64"] as? NSNumber)?.uint64Value
        let shown = ids.contains(focused) ? focused : current
        var own = 0
        return zip(ids, list).map { id, space in
            let fullscreen = space["type"] as? Int == 4
            if !fullscreen { desktops += 1; own += 1 }
            return (id, fullscreen ? nil : desktops, fullscreen ? nil : own, display["Display Identifier"] as? String ?? "", fullscreen, id == shown)
        }
    }
}

// Window ids left to right as the strip of that Space last saw them, closed ones left out. A Space nori hasn't shown
// yet gets the order its first sync will give it (syncColumns): ascending ids, floating windows left out.
func strip(of space: UInt64, _ listed: [Listed]) -> [UInt32] {
    let current = rules
    let here = listed.filter { $0.spaces.contains(space) && floatingByHand[$0.win.id] == nil && rule(for: $0, in: current)?.floating != true }.map(\.win.id)
    guard let saved = space == currentSpace ? columns : savedStrips[space]?.columns else { return here.sorted() }
    return saved.filter(here.contains)
}

// Focused window per Space. The current Space: the focused window of the frontmost app, from Accessibility, so a
// panel or popover on top doesn't count. Others: the frontmost window there, which is the one focused there last.
// ponytail: z-order guess for other Spaces; keep a per-Space focus history if it guesses wrong.
func focusedWindows(_ listed: [Listed], front: UInt32? = focusedWindowID()) -> [UInt64: UInt32] {
    let active = CGSGetActiveSpace(cid)
    var result: [UInt64: UInt32] = [:]
    for w in listed { for space in w.spaces where space != active && result[space] == nil { result[space] = w.win.id } }
    for space in otherStrips() { if let id = stripFocus[space], listed.contains(where: { $0.win.id == id }) { result[space] = id } }
    if let front, listed.contains(where: { $0.win.id == front && $0.spaces.contains(active) }) { result[active] = front }
    return result
}

func appName(_ listed: Listed) -> String {
    NSRunningApplication(processIdentifier: listed.win.pid)?.localizedName ?? listed.info[kCGWindowOwnerName as String] as? String ?? ""
}

// A Space's `type` in `query spaces`, and its window's `spaceType` in `query windows`.
func spaceType(_ fullscreen: Bool) -> String { fullscreen ? "fullscreen" : "desktop" }

// Windows as of the last listing outside a Space layout. While one runs, windows stay where they are, and listing them
// made WindowServer, busy with the transforms, keep the main thread (and the swipe's frames) waiting.
var listedBeforeLayout: [Listed] = []

func querySpaces(_ opts: [String: String], front: UInt32? = focusedWindowID()) -> [[String: Any]] {
    let all = spaces()
    let focused = focusedSpace()
    if !spaceLayoutBusy || listedBeforeLayout.isEmpty { listedBeforeLayout = listWindows([]) }
    let listed = listedBeforeLayout
    let focusedWins = focusedWindows(listed, front: front)
    return all.filter { opts["--current"] == nil || $0.id == focused }.map { space in
        let wins = listed.filter { $0.spaces.contains(space.id) }
        var pids: [pid_t] = []
        for w in wins where !pids.contains(w.win.pid) { pids.append(w.win.pid) }
        let apps: [[String: Any]] = pids.map { pid in
            let own = wins.filter { $0.win.pid == pid }
            return ["pid": pid, "name": appName(own[0]), "windows": own.map(\.win.id),
                    "bundleId": NSRunningApplication(processIdentifier: pid)?.bundleIdentifier as Any? ?? NSNull()]
        }
        let fields: [String: Any?] = [
            "id": space.id, "number": space.number, "displayNumber": space.displayNumber, "display": space.display,
            "type": spaceType(space.fullscreen), "isFocused": space.id == focused, "isVisible": space.visible,
            "isAnimating": spaceLayoutBusy && overviewSpaces.contains(space.id),
            "windows": wins.map(\.win.id), "columns": strip(of: space.id, listed), "apps": apps,
            "focusedWindow": focusedWins[space.id],
        ]
        return fields.compactMapValues { $0 }
    }
}

func queryWindows(_ opts: [String: String]) -> [[String: Any]] {
    let active = CGSGetActiveSpace(cid)
    let all = spaces()
    let numbers = Dictionary(all.compactMap { s in s.number.map { (s.id, $0) } }, uniquingKeysWith: { a, _ in a })
    let types = Dictionary(all.map { ($0.id, spaceType($0.fullscreen)) }, uniquingKeysWith: { a, _ in a })
    let shownOn = Dictionary(all.map { ($0.id, $0.display) }, uniquingKeysWith: { a, _ in a })
    let listed = listWindows([])
    let strips = Dictionary(all.map { ($0.id, strip(of: $0.id, listed)) }, uniquingKeysWith: { a, _ in a })
    let current = rules
    let focused = focusedWindows(listed)[active]
    // Titles CGWindowList doesn't give (no Screen Recording), from Accessibility: each app once, all apps at the same
    // time, so a slow one costs its own wait and not everyone's after it.
    let untitled = Array(Set(listed.filter { $0.spaces.contains(active) && listedTitle($0) == nil }.map(\.win.pid)))
    var read = [[UInt32: String]](repeating: [:], count: untitled.count)
    read.withUnsafeMutableBufferPointer { out in
        DispatchQueue.concurrentPerform(iterations: untitled.count) { out[$0] = axTitles(untitled[$0]) }
    }
    let titles = Dictionary(uniqueKeysWithValues: zip(untitled, read))
    func appTitles(_ pid: pid_t) -> [UInt32: String] { titles[pid] ?? [:] }
    return listed.compactMap { w in
        let id = w.win.id
        let space = w.spaces.contains(active) ? active : w.spaces[0]  // a window on all Spaces lists each of them
        let app = NSRunningApplication(processIdentifier: w.win.pid)
        if let n = opts["--space"], !w.spaces.contains(where: { numbers[$0].map(String.init) == n }) { return nil }
        if opts["--current"] != nil, space != active { return nil }
        if let name = opts["--app"], ![appName(w), app?.bundleIdentifier ?? ""].contains(where: { $0.caseInsensitiveCompare(name) == .orderedSame }) { return nil }
        if let wanted = opts["--id"], wanted != String(id) { return nil }
        if opts["--focused"] != nil, id != focused { return nil }
        let title = (w.info[kCGWindowName as String] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? (space == active ? appTitles(w.win.pid)[w.win.id] : nil)
        let frame = w.win.frame
        let fields: [String: Any?] = [
            "id": id, "pid": w.win.pid, "app": appName(w), "bundleId": app?.bundleIdentifier, "title": title,
            "space": numbers[space], "spaceId": space, "spaceType": types[space], "display": shownOn[space],  // a fullscreen Space has no number
            "column": strips[space]?.firstIndex(of: id).map { $0 + 1 },
            "isFocused": id == focused, "isOnScreen": w.info[kCGWindowIsOnscreen as String] as? Bool ?? false,
            "isFloating": floatingByHand[id] != nil || rule(for: w, in: current)?.floating == true,
            "frame": ["x": frame.minX, "y": frame.minY, "width": frame.width, "height": frame.height],
        ]
        return fields.compactMapValues { $0 }
    }
}

// Posts the system "Switch to Desktop N" shortcut (symbolic hotkeys 118…133), whatever keys it is bound to.
func postDesktopHotkey(_ number: Int) -> Bool {
    guard (1...16).contains(number), spaces().contains(where: { $0.number == number }) else { return false }
    return postSymbolicHotkey(117 + number)
}

// Numbers run across displays, so a Desktop added on one display moves the next one's past the shortcuts that are on.
// So a Desktop is reached through Dock, which runs the same code ("V"), with our slide on top. Where the payload didn't
// find that code the shortcut is posted, and the event tap starts the slide when it sees the press.
func switchToSpace(_ number: Int) -> Bool {
    guard desktopsEditable, let sid = spaces().first(where: { $0.number == number })?.id else { return postDesktopHotkey(number) }
    switchSpaceAnimated(to: sid)
    return true
}

// Posts a system shortcut by its com.apple.symbolichotkeys id, whatever keys it is bound to; false if it is off.
// Read each time, so turning one on in System Settings works without a restart.
func postSymbolicHotkey(_ id: Int, times: Int = 1) -> Bool {
    let hotkey = symbolicHotkey(id)
    guard hotkey.pressable else { return false }
    for _ in 0..<times {
        for down in [true, false] {
            let event = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(hotkey.keycode), keyDown: down)
            event?.flags = CGEventFlags(rawValue: UInt64(hotkey.flags))  // NSEvent modifier bits, same as CGEventFlags
            event?.post(tap: .cghidEventTap)
        }
    }
    return true
}

func focusWindow(_ listed: Listed, instant: Bool = false) {
    refreshDisplays()
    let active = CGSGetActiveSpace(cid)
    if let shown = displays.map(\.current).first(where: listed.spaces.contains) {
        onStrip(shown) {
            if let index = columns.firstIndex(of: listed.win.id) { focusColumn(at: index) } else { focus(listed.win) }
        }
        return
    }
    // Accessibility only sees windows of the current Space, so go there first, and focus once Dock has made it active
    // (the active Space id changes at the start of its slide). A fullscreen Space is its window's, so getting there
    // is enough (pressSpace); a Desktop without a shortcut: activating the app may switch Spaces by itself.
    if let number = spaces().first(where: { listed.spaces.contains($0.id) })?.number,
       instant ? switchSpaceInstant(to: number) : switchToSpace(number) {
        whenSpaceChanges(from: active) { focus(listed.win) }
    } else if let fullscreen = listed.spaces.first(where: isFullscreen) {
        pressSpace(fullscreen)
    } else {
        focus(listed.win)
    }
}

// Runs `then` once the active Space is no longer `space`, checked every 50 ms, or after a second regardless.
func whenSpaceChanges(from space: UInt64, tries: Int = 20, then: @escaping () -> Void) {
    guard CGSGetActiveSpace(cid) == space, tries > 0 else { return then() }
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { whenSpaceChanges(from: space, tries: tries - 1, then: then) }
}
