// Windows come from CGWindowList, moves go through the payload, resizes through Accessibility.

import Cocoa

typealias Win = (id: UInt32, pid: pid_t, frame: CGRect)
typealias Listed = (win: Win, spaces: [UInt64], info: [String: Any])

@_silgen_name("CGSMainConnectionID") func CGSMainConnectionID() -> Int32
@_silgen_name("CGSGetActiveSpace") func CGSGetActiveSpace(_ cid: Int32) -> UInt64
@_silgen_name("CGSCopySpacesForWindows") func CGSCopySpacesForWindows(_ cid: Int32, _ mask: Int32, _ wids: CFArray) -> Unmanaged<CFArray>?
let cid = CGSMainConnectionID()

// The rule for a window (Rules.swift). The title comes from CGWindowList where macOS gives it (Screen Recording), else
// from Accessibility, which reaches the current Space only.
// ponytail: a title rule costs an AX round trip per window of that app and poll; cache titles by id if that shows.
func rule(for listed: Listed, in rules: [Rule]) -> Rule? {
    ruleMatching(appNames(listed.win.pid), title: { listedTitle(listed) ?? axTitle(listed.win) }, in: rules)
}

func rule(for win: Win, in rules: [Rule]) -> Rule? {
    ruleMatching(appNames(win.pid), title: { axTitle(win) }, in: rules)
}

// Name and bundle id by pid, looked up once per app: every window goes through the rules on every poll.
// Dropped when the app quits (Events.swift), since macOS reuses pids.
var appNamesCache: [pid_t: [String]] = [:]

func appNames(_ pid: pid_t) -> [String] {
    if let names = appNamesCache[pid] { return names }
    guard let app = NSRunningApplication(processIdentifier: pid) else { return [] }
    let names = [app.localizedName, app.bundleIdentifier].compactMap { $0 }
    if !names.isEmpty { appNamesCache[pid] = names }
    return names
}

func listedTitle(_ listed: Listed) -> String? {
    (listed.info[kCGWindowName as String] as? String).flatMap { $0.isEmpty ? nil : $0 }
}

// Windows from other apps that are on some Space, front to back, normal layer only, with their Spaces.
// Skips invisible and tiny helper windows, and windows with an ignore rule.
func listWindows(_ options: CGWindowListOption) -> [Listed] {
    let list = CGWindowListCopyWindowInfo(options.union(.excludeDesktopElements), kCGNullWindowID) as? [[String: Any]] ?? []
    let current = rules
    return list.compactMap { info in
        guard info[kCGWindowLayer as String] as? Int == 0,
              (info[kCGWindowAlpha as String] as? Double ?? 1) > 0,
              let id = info[kCGWindowNumber as String] as? UInt32,
              let pid = info[kCGWindowOwnerPID as String] as? pid_t, pid != getpid(),  // the Settings window
              info[kCGWindowOwnerName as String] as? String != "Dock",  // the payload's borders are Dock's windows, at the target's level
              let bounds = info[kCGWindowBounds as String] as? [String: CGFloat],
              let frame = CGRect(dictionaryRepresentation: bounds as CFDictionary),
              frame.width >= 50, frame.height >= 50,
              let spaces = CGSCopySpacesForWindows(cid, 7, [id] as CFArray)?.takeRetainedValue() as? [UInt64],
              !spaces.isEmpty
        else { return nil }
        let listed: Listed = ((id, pid, frame), spaces, info)
        return rule(for: listed, in: current)?.ignore == true ? nil : listed
    }
}

// On-screen windows of one Space that belong in the strip: floating rules and non-standard windows keep theirs out.
// The Space check matters during a Space switch, when both Spaces' windows are on screen.
// A fullscreen Space has no strip: its window already fills the screen, and laid out as a column it slid down below
// padding-top and was resized to the strip's height.
func windows(on space: UInt64) -> [Win] {
    guard !isFullscreen(space) else { return [] }
    let current = rules
    return listWindows(.optionOnScreenOnly)
        .filter { $0.spaces.contains(space) && inStripArea($0.win) && floatingByHand[$0.win.id] == nil && rule(for: $0, in: current)?.floating != true && isStandard($0.win) }
        .map(\.win)
}

// "Displays have separate Spaces" off: one Space over all displays, and the strip stays on the main one. A window on
// another display is left alone, unless it is in the strip already: scrolled past the edge, that is where it goes.
// With them on, a Space is on one display, and that settles it.
func inStripArea(_ win: Win) -> Bool {
    separateSpaces || columns.contains(win.id) || CGDisplayBounds(CGMainDisplayID()).contains(CGPoint(x: win.frame.midX, y: win.frame.midY))
}

// Mission Control shows every window scaled down, and CGWindowList gives the scaled frames then: Claude's 2069 wide
// window was listed 793 wide, while Accessibility still gave its real size. A strip synced then took those widths, laid
// the columns out over each other and sized windows to them (a click on a window there runs settleDrop and poll).
// So when two or more windows already in the strip changed size in one listing, one of them is asked through
// Accessibility: still its last size there means the list is scaled, and the strip keeps what it saw last.
// No sign from Dock was found on macOS 27.2.1: Dock's AXExpose* notifications (yabai's way) registered but never
// came, and Dock's full-screen window at layer 20 is there all along, only on screen with Mission Control or the Dock
// shown. Not covered: nori started while Mission Control is open has no sizes to compare yet and takes the scaled ones.
func framesScaled(_ live: [Win]) -> Bool {
    let changed = live.filter { win in lastSeen[win.id].map { !sameSize($0.frame.size, win.frame.size) } ?? false }
    guard changed.count >= 2, let win = changed.first, let last = lastSeen[win.id], let real = axSize(win) else { return false }
    return sameSize(real, last.frame.size)
}

private func sameSize(_ a: CGSize, _ b: CGSize) -> Bool { abs(a.width - b.width) < 1 && abs(a.height - b.height) < 1 }

func axSize(_ win: Win) -> CGSize? {
    var value: CFTypeRef?, size = CGSize.zero
    guard let element = axElement(win),
          AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &value) == .success, let value,
          AXValueGetValue(value as! AXValue, .cgSize, &size) else { return nil }
    return size
}

// Only an app's standard windows go in the strip, as in OmniWM: dialogs, floating panels, and what isn't among the
// app's windows at all (sheets, browser popups and bubbles, permission prompts) stay where the app puts them.
// Asked once per window. An app that doesn't answer keeps the windows already in the strip, so a hung app doesn't lose
// its columns; a new window waits for an answer, asked again each poll. An app busy opening a dialog (BetterShot) may
// not answer at once, and taken as standard then, the dialog joined the strip and the strip scrolled to it.
// An app that never answers Accessibility at all keeps its new windows out of the strip for good: none seen so far,
// and a window that never says what it is can't be told from a dialog.
// ponytail: the cache keeps one entry per window ever seen; prune by the live list if that ever shows.
private var standardWindows: [UInt32: Bool] = [:]

func isStandard(_ win: Win) -> Bool {
    if let known = standardWindows[win.id] { return known }
    // In a strip already: seen in one this run, or restored from strips.json after a restart (lastSeen still empty).
    let known = lastSeen[win.id] != nil || columns.contains(win.id) || savedStrips.values.contains { $0.columns.contains(win.id) }
    guard let axWindows = axWindows(win.pid) else {
        debugLog("isStandard \(win.id): no AX answer, \(known ? "kept" : "waits")")
        return known
    }
    guard let element = axWindows.first(where: { axID($0) == win.id }) else { return false }  // asked again while it lasts
    var subrole: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, kAXSubroleAttribute as CFString, &subrole) == .success else {
        debugLog("isStandard \(win.id): no subrole, \(known ? "kept" : "waits")")
        return known
    }
    let standard = [kAXStandardWindowSubrole, "AXFullScreenWindow"].contains(subrole as? String) && canGrow(element)
    standardWindows[win.id] = standard
    return standard
}

// Settings, About and other fixed-size windows call themselves standard too, but their zoom button is off and they
// have no working fullscreen one (as AeroSpace tells dialogs). A window without a zoom button at all (custom chrome,
// frameless Electron) stays in.
private func canGrow(_ window: AXUIElement) -> Bool {
    func button(_ name: String) -> Bool? {
        var value: CFTypeRef?, enabled: CFTypeRef?
        guard AXUIElementCopyAttributeValue(window, name as CFString, &value) == .success, let value,
              CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return AXUIElementCopyAttributeValue(value as! AXUIElement, kAXEnabledAttribute as CFString, &enabled) == .success && enabled as? Bool == true
    }
    guard let zoom = button(kAXZoomButtonAttribute) else { return true }
    return zoom || button(kAXFullScreenButtonAttribute) == true
}

// Resize goes through Accessibility: SLS in Dock can move a window, but an app only relayouts when it resizes itself.
@_silgen_name("_AXUIElementGetWindow")
func axWindowID(_ element: AXUIElement, _ id: inout CGWindowID) -> AXError

// Apps list only their windows of the current Space here, and no sheets or child windows.
func axWindows(_ pid: pid_t) -> [AXUIElement]? {
    let app = AXUIElementCreateApplication(pid)
    AXUIElementSetMessagingTimeout(app, 0.25)  // a hung app must not stall the daemon
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &value) == .success else { return nil }
    return value as? [AXUIElement]
}

func axID(_ element: AXUIElement) -> CGWindowID? {
    var id: CGWindowID = 0
    return axWindowID(element, &id) == .success ? id : nil
}

func axElement(_ win: Win) -> AXUIElement? { axWindows(win.pid)?.first { axID($0) == win.id } }

// Left of the displays, macOS keeps a window's right edge on screen: a position further left stops there. Narrowed from
// there, keeping its left edge, the window would take that edge off the screen, so macOS keeps it wider (a 1977 pt Firefox
// asked for 1001 took 1961) and the strip would take that for the app's minimum. Such a window is narrowed with its right
// edge where macOS keeps it; the position after the size moves it on. Each step waits for the app to take the one before:
// Firefox applies a frame later than AX reads it back, and works from the frame it last applied. Asked at once, a 1865 pt
// Firefox took 1849 and went back to 1865; a position right after the size took it back to 2057. With 0.25 s after the
// position and after the size, it took 1001 each time. The waits are on the AX queue and only for such a window, so a
// strip whose room shrinks waits 0.5 s for each column left of the screen. Returns whether it waits after the size too.
private func narrowOffLeft(_ element: AXUIElement, to width: CGFloat, target: CGRect) -> Bool {
    var value: CFTypeRef?, origin = CGPoint.zero, size = CGSize.zero
    guard target.maxX <= displaysMinX(),
          AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &value) == .success, let position = value,
          AXValueGetValue(position as! AXValue, .cgPoint, &origin),
          AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &value) == .success, let current = value,
          AXValueGetValue(current as! AXValue, .cgSize, &size),
          width < size.width - 1, origin.x + size.width > target.maxX + 1 else { return false }
    var kept = CGPoint(x: origin.x + size.width - width, y: target.minY)
    guard let keptValue = AXValueCreate(.cgPoint, &kept) else { return false }
    AXUIElementSetAttributeValue(element, kAXPositionAttribute as CFString, keptValue)
    usleep(narrowSettle)
    return true
}
private let narrowSettle: UInt32 = 250_000  // µs

// The left edge of the leftmost display, in CG coordinates. Read off the main thread too, so not from `displays`.
func displaysMinX() -> CGFloat {
    var count: UInt32 = 0
    guard CGGetActiveDisplayList(0, nil, &count) == .success, count > 0 else { return 0 }
    var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
    guard CGGetActiveDisplayList(count, &ids, &count) == .success else { return 0 }
    return ids.prefix(Int(count)).map { CGDisplayBounds($0).minX }.min() ?? 0
}

// Position first: macOS stops a growing window at the right and bottom of the screen, going by where the app thinks the
// window is, and the payload's moves don't tell it. Position again last: an app may keep a window on screen by moving it as it grows.
// The last position waits for the app to take the size: Firefox applies a frame some 0.25 s after AX returns, and works from
// the frame it last applied, so a position asked before that took it back to its old size (a 1023 pt Firefox asked for 811
// stayed 1023; waiting, it took 811). AX reads back the size asked at once, so the wait goes by WindowServer's frame.
// Returns the size the app took (it may clamp), or nil if it didn't answer.
@discardableResult
func setFrame(_ win: Win, _ frame: CGRect) -> CGSize? {
    guard let element = axElement(win) else { return nil }
    var size = frame.size, origin = CGPoint(x: frame.minX, y: frame.minY + axOffsetY)
    guard let position = AXValueCreate(.cgPoint, &origin), let axSize = AXValueCreate(.cgSize, &size) else { return nil }
    AXUIElementSetAttributeValue(element, kAXPositionAttribute as CFString, position)
    let narrowed = narrowOffLeft(element, to: size.width, target: CGRect(origin: origin, size: size))
    AXUIElementSetAttributeValue(element, kAXSizeAttribute as CFString, axSize)
    if narrowed { usleep(narrowSettle) } else { awaitSize(win.id, size) }
    AXUIElementSetAttributeValue(element, kAXPositionAttribute as CFString, position)
    var taken: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &taken) == .success, let taken,
          AXValueGetValue(taken as! AXValue, .cgSize, &size) else { return nil }
    return size
}

// Until WindowServer has the window at `size`, for at most narrowSettle: an app that clamps the size (its minimum) waits it out.
private func awaitSize(_ id: UInt32, _ size: CGSize) {
    let end = CACurrentMediaTime() + Double(narrowSettle) / 1_000_000
    var frame = CGRect.zero
    while CGSGetWindowBounds(cid, id, &frame) == 0, abs(frame.width - size.width) >= 1 || abs(frame.height - size.height) >= 1,
          CACurrentMediaTime() < end {
        usleep(10_000)
    }
}

// When focus() last ran. Activating an app reaches poll() at once, but CGWindowList puts the app's window in front
// some 30-80 ms later, so a poll() in between sees the window that was in front before and took it for a new focus.
var lastOwnFocus: CFTimeInterval = 0
let ownFocusSettle: CFTimeInterval = 0.3

// Raises this window, then activates its app: activating alone brings up the app's last used window instead.
func focus(_ win: Win) {
    debugLog("focus \(win.id) pid=\(win.pid)")
    lastOwnFocus = CACurrentMediaTime()
    keepRuleFloatingAboveSoon()
    if let element = axElement(win) { AXUIElementPerformAction(element, kAXRaiseAction as CFString) }
    NSRunningApplication(processIdentifier: win.pid)?.activate()
}

// Brings the app of a window on another Space to the front with all its windows, and Dock switches to the Space of
// the app's front window: pressSpace's way to a fullscreen Space when "Move left/right a space" is off.
// NSRunningApplication.activate() doesn't switch Spaces (macOS 27: the app came to the front, the Space stayed), and
// does nothing when the app is frontmost already; _SLPSSetFrontProcessWithOptions(psn, 0, kCPSAllWindows) switched
// every time. But to the app's front window: one with a window on a Desktop too (Finder) may go there instead.
// Raising the window first doesn't help: Accessibility lists only the current Space's windows, and the remote-token
// search (AltTab's) found the window in 2 of 6 tries; ordering it front from Dock or making it key changed nothing.
func bringAppFront(_ win: Win) {
    var psn = ProcessSerialNumber()
    guard let setFront = SkyLight.setFrontProcess, GetProcessForPID(win.pid, &psn) == noErr else { return focus(win) }
    _ = setFront(&psn, 0, 0x100)  // 0x100: kCPSAllWindows
    makeKey(win, &psn)
}

@_silgen_name("GetProcessForPID") func GetProcessForPID(_ pid: pid_t, _ psn: inout ProcessSerialNumber) -> OSStatus

// SkyLight's process calls, looked up at run time: the daemon doesn't link SkyLight, AppKit has it loaded.
enum SkyLight {
    typealias SetFront = @convention(c) (UnsafeMutablePointer<ProcessSerialNumber>, UInt32, UInt32) -> Int32
    typealias PostEvent = @convention(c) (UnsafeMutablePointer<ProcessSerialNumber>, UnsafeMutablePointer<UInt8>) -> Int32
    typealias FindWindow = @convention(c) (Int32, Int32, Int32, Int32, UnsafeMutablePointer<CGPoint>, UnsafeMutablePointer<CGPoint>, UnsafeMutablePointer<UInt32>, UnsafeMutablePointer<Int32>) -> Int32
    typealias NotifyProc = @convention(c) (UInt32, UnsafeMutableRawPointer?, Int, UnsafeMutableRawPointer?) -> Void
    typealias RegisterNotify = @convention(c) (Int32, NotifyProc, UInt32, UnsafeMutableRawPointer?) -> Int32
    typealias WindowLevel = @convention(c) (Int32, UInt32, UnsafeMutablePointer<Int32>) -> Int32
    static let setFrontProcess = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "_SLPSSetFrontProcessWithOptions")
        .map { unsafeBitCast($0, to: SetFront.self) }  // -2: RTLD_DEFAULT
    static let postEventRecord = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "SLPSPostEventRecordTo")
        .map { unsafeBitCast($0, to: PostEvent.self) }
    static let findWindow = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "SLSFindWindowAndOwner")
        .map { unsafeBitCast($0, to: FindWindow.self) }
    static let registerNotify = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "SLSRegisterConnectionNotifyProc")
        .map { unsafeBitCast($0, to: RegisterNotify.self) }
    static let windowLevel = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "SLSGetWindowLevel")
        .map { unsafeBitCast($0, to: WindowLevel.self) }
}

// The event records that make a window its app's key window (as yabai and AltTab send them).
private func makeKey(_ win: Win, _ psn: inout ProcessSerialNumber) {
    guard let post = SkyLight.postEventRecord else { return }
    var bytes = [UInt8](repeating: 0, count: 0xf8)
    bytes[0x04] = 0xf8
    bytes[0x3a] = 0x10
    withUnsafeBytes(of: win.id) { for i in 0..<4 { bytes[0x3c + i] = $0[i] } }
    for i in 0x20..<0x30 { bytes[i] = 0xff }
    for kind: UInt8 in [1, 2] {
        bytes[0x08] = kind
        _ = post(&psn, &bytes)
    }
}

// Every window of the current Space outside the strip (floating rules, dialogs, panels, PiP) above the strip's, in the
// order they had among themselves. Through the payload: Dock may order any app's window, and focus stays put.
func showFloating() {
    let space = CGSGetActiveSpace(cid)
    let floating = listWindows(.optionOnScreenOnly).filter { $0.spaces.contains(space) && !columns.contains($0.win.id) }
    send(floating.reversed().map { "O \($0.win.id) 1 0" })  // back to front, each above all: the frontmost ends on top
}

// Windows a `floating = true` rule keeps out of the strip, above the strip's columns, so a column running into the
// padding beside them doesn't cover them. Moving a window doesn't change the order, but activating an app brings its
// windows up, some tens of ms after nori's focus() or later (Electron), and a column slid across the padding then
// covers them. So while the strip moves and for a while after a focus, this checks every 10 ms, and orders them up
// whenever a column is in front of one, before it slides over. Dialogs and other windows nori keeps out on its own
// stay where their app puts them, and so does another app's window put over them by hand.
// The check reads CGWindowList only: which windows a rule floats comes from poll() (rulePinned), as a title rule
// may cost an Accessibility call per window, too slow for a 10 ms timer during a gesture. A window a rule floats
// shows up here at the first poll after it opens.
var rulePinned: Set<UInt32> = []

func updateRulePinned(_ listed: [Listed]) {
    let current = rules
    rulePinned = Set(listed.filter { !columns.contains($0.win.id) && rule(for: $0, in: current)?.floating == true }.map(\.win.id))
}

func keepRuleFloatingAbove() {
    guard !rulePinned.isEmpty else { return }
    let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
    let order = list.compactMap { info -> UInt32? in
        info[kCGWindowLayer as String] as? Int == 0 ? info[kCGWindowNumber as String] as? UInt32 : nil
    }
    let strip = Set(columns)
    guard let lastPinned = order.lastIndex(where: rulePinned.contains),
          order[..<lastPinned].contains(where: strip.contains) else { return }
    send(order.filter(rulePinned.contains).reversed().map { "O \($0) 1 0" })
}

// Checks now, then every 10 ms until `seconds` from now; a later call checks now too and moves the end out.
// ponytail: a CGWindowList read per tick while it runs; nothing while the strip is still.
private var keepAboveUntil: CFTimeInterval = 0
private var keepAboveTimer: Timer?

func keepRuleFloatingAboveSoon(for seconds: CFTimeInterval = 1) {
    keepAboveUntil = max(keepAboveUntil, CACurrentMediaTime() + seconds)
    keepRuleFloatingAbove()
    guard keepAboveTimer == nil else { return }
    keepAboveTimer = Timer.scheduledTimer(withTimeInterval: 0.01, repeats: true) { timer in
        keepRuleFloatingAbove()
        if CACurrentMediaTime() >= keepAboveUntil { timer.invalidate(); keepAboveTimer = nil }
    }
}

// Windows of a `dock` rule on the current Space, to their place in the padding (dockedFrame). Per window, like sizedTo
// for the strip: the frame last asked for, and the frame it had at the first poll after the app answered. A window
// elsewhere is asked again, so one moved by hand goes back; one that refuses or clamps (a minimum width wider than the
// padding) stays at what it took and isn't asked on every poll. Not while a mouse button is down: a window being dragged
// would be pulled back under the pointer; it goes back at the first poll after the drop. Off the main thread, as layout()
// does: a hung app must not stall the daemon.
// Only the current Space's display: with "Displays have separate Spaces" on and two displays, a docked window on the
// other one is placed when that display's Space becomes current, not before. One display here, so not worth a loop over
// otherStrips() that would need stripArea() for each display.
// ponytail: entries of closed windows stay, like sizedTo's; window ids are not reused within a session.
var dockedTo: [UInt32: (asked: CGRect, answered: Bool, took: CGRect?)] = [:]

// Also refreshes rulePinned from the same listing, every poll.
func placeDocked() {
    let space = CGSGetActiveSpace(cid)
    let current = rules
    let listed = listWindows(.optionOnScreenOnly).filter { $0.spaces.contains(space) }
    updateRulePinned(listed)
    guard NSEvent.pressedMouseButtons == 0 else { return }
    let docked = listed.compactMap { listed -> (Win, String)? in
        guard !columns.contains(listed.win.id), let side = rule(for: listed, in: current)?.dock else { return nil }
        return (listed.win, side)
    }
    guard !docked.isEmpty else { return }
    let area = stripArea(), screen = display(of: currentSpace).frame
    func near(_ a: CGRect, _ b: CGRect) -> Bool {
        max(abs(a.minX - b.minX), abs(a.minY - b.minY), abs(a.width - b.width), abs(a.height - b.height)) < 1
    }
    for (win, side) in docked {
        guard let target = dockedFrame(side, area: area, screen: screen, gap: gap) else { continue }
        if near(win.frame, target) {  // in place: what it took is the target, so a move by hand later is asked back
            if dockedTo[win.id]?.asked == target { dockedTo[win.id]?.took = target }
            continue
        }
        if let asked = dockedTo[win.id], asked.asked == target {
            guard asked.answered else { continue }  // the app hasn't answered yet
            guard let took = asked.took else { dockedTo[win.id]?.took = win.frame; continue }
            if near(win.frame, took) { continue }
        }
        dockedTo[win.id] = (target, false, nil)
        axQueue.async {
            setFrame(win, target)
            DispatchQueue.main.async { if dockedTo[win.id]?.asked == target { dockedTo[win.id]?.answered = true } }
        }
    }
}


// Title without Screen Recording permission, which CGWindowList needs for kCGWindowName. Current Space only.
func axTitle(_ win: Win) -> String? {
    var value: CFTypeRef?
    guard let element = axElement(win),
          AXUIElementCopyAttributeValue(element, kAXTitleAttribute as CFString, &value) == .success else { return nil }
    return value as? String
}

// The focused window of the frontmost app. A non-activating panel (Raycast, Spotlight) leaves it as it was.
func focusedWindowID() -> UInt32? {
    guard let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier else { return nil }
    let app = AXUIElementCreateApplication(pid)
    AXUIElementSetMessagingTimeout(app, 0.25)
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(app, kAXFocusedWindowAttribute as CFString, &value) == .success,
          let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
    return axID(value as! AXUIElement)
}

