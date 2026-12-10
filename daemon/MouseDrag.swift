// Option + left drag moves a window, Option + right drag resizes it, like niri's Mod+LMB / Mod+RMB.
// Move: the window follows the pointer and trades places with a neighbour once it passes that neighbour's center;
// on release it eases into its column and takes focus. Resize: the window under the pointer takes focus and its width
// follows the pointer: both edges at once when it is centered (and it stays so), else the right one, as its left edge
// stays put; the app resizes once the drag stops (Resize.swift).
// The clicks themselves don't reach the app. The modifier is `mouse-modifier` in the config, Option by default.
// While a passthrough app is in front (Rules.swift) they do, and nori doesn't drag.
// ponytail: an own event tap, so main.swift's stays as it is.
// Below them: focus-follows-mouse and mouse-follows-focus.

import Cocoa

typealias Drag = (id: UInt32, space: UInt64, grab: CGPoint, origin: CGPoint, width: CGFloat)
var drag: Drag?
var dragging = false  // the tap's own: this press was a grab, so its drag and release are ours too

// The strip window a click at the point reaches, on the Space its display shows. None when another window is in front
// of it there, a context menu or a floating window included (Hit.swift).
func stripWindow(at point: CGPoint) -> (win: Win, space: UInt64)? {
    refreshDisplays()
    let space = displays[displayIndex(at: point, in: displays.map(\.frame)) ?? 0].current
    let listing = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
    guard let front = frontWindow(at: point, in: listing) else { return nil }
    return onStrip(space) { windows(on: space).first { $0.id == front && columns.contains($0.id) } }.map { ($0, space) }
}

// Whether some process holds WindowServer's event capture: the clicks are its, not the window's under the pointer.
// A screenshot picking its window does (⇧⌘4 then Space: Option + click is its "without shadow"); /usr/sbin/screencapture
// asks the same before taking it. Looked up at run time: SkyLight isn't linked into the daemon.
private let areEventsCaptured: (@convention(c) (Int32, UnsafeMutablePointer<Bool>) -> Int32)? =
    dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY)
        .flatMap { dlsym($0, "SLSAreEventsCaptured") }
        .map { unsafeBitCast($0, to: (@convention(c) (Int32, UnsafeMutablePointer<Bool>) -> Int32).self) }
func eventsCaptured() -> Bool {
    var captured = false
    return areEventsCaptured?(cid, &captured) == 0 && captured
}

// A press with the modifier. False, and it goes on to the app, when no strip window is under it,
// or while another process captures the events.
func grab(_ type: CGEventType, at p: CGPoint) -> Bool {
    guard !eventsCaptured(), let hit = stripWindow(at: p) else { return false }
    let win = hit.win
    onStrip(hit.space) {
        if type == .rightMouseDown, let i = columns.firstIndex(of: win.id) { focusColumn(at: i) } else { focus(win) }
    }
    drag = (win.id, hit.space, p, win.frame.origin, win.frame.width)
    return true
}

func startMouseDrag() {
    let events: [CGEventType] = [.leftMouseDown, .leftMouseDragged, .leftMouseUp, .rightMouseDown, .rightMouseDragged, .rightMouseUp]
    guard let tap = CGEvent.tapCreate(
        tap: .cgSessionEventTap,
        place: .headInsertEventTap,
        options: .defaultTap,
        eventsOfInterest: events.reduce(0) { $0 | 1 << $1.rawValue },
        callback: { proxy, type, event, _ in
            if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                if let tap = mouseTap { CGEvent.tapEnable(tap: tap, enable: true) }
                return Unmanaged.passUnretained(event)
            }
            let p = event.location
            switch type {
            case .leftMouseDown, .rightMouseDown:
                let state = tapState
                guard !state.overviewOpen, state.passthrough == nil, event.flags.intersection(chordModifiers) == state.mouseModifier,
                      DispatchQueue.main.sync(execute: { grab(type, at: p) }) else { return Unmanaged.passUnretained(event) }
                dragging = true
                return nil
            case .leftMouseDragged:
                guard dragging else { return Unmanaged.passUnretained(event) }
                onMainLatest(p) { p in if let d = drag { moveDragged(d, to: p) } }
                return nil
            case .rightMouseDragged:
                guard dragging else { return Unmanaged.passUnretained(event) }
                onMainLatest(p) { p in if let d = drag { resizeDragged(d, to: p) } }
                return nil
            case .leftMouseUp, .rightMouseUp:
                guard dragging else { return Unmanaged.passUnretained(event) }
                dragging = false
                onMain {
                    guard let d = drag else { return }
                    drag = nil
                    if type == .leftMouseUp { dropDragged(d) }
                }
                return nil
            default:
                return Unmanaged.passUnretained(event)
            }
        },
        userInfo: nil
    ) else {
        fputs("mouse tap failed: modifier + drag disabled\n", stderr)
        return
    }
    mouseTap = tap
    CGEvent.tapEnable(tap: tap, enable: true)
    runTap(tap)
}
var mouseTap: CFMachPort?

func moveDragged(_ d: Drag, to p: CGPoint) {
    let x = d.origin.x + p.x - d.grab.x, y = d.origin.y + p.y - d.grab.y
    // Past a neighbour's center: swap columns; the neighbour eases into the freed slot, the strip doesn't scroll.
    onStrip(d.space) {
        let wins = syncColumns().wins
        if let i = wins.firstIndex(where: { $0.id == d.id }) {
            let centerX = stripArea().midX
            let onScreen = { (k: Int) in centerX + columnCenters[k] - stripOffset }
            let center = x + wins[i].frame.width / 2
            let j = i > 0 && center < onScreen(i - 1) ? i - 1 : i + 1 < wins.count && center > onScreen(i + 1) ? i + 1 : i
            if j != i, columnCenters.indices.contains(max(i, j)) {
                columns.swapAt(i, j)
                layout(immediate: false)
            }
        }
    }
    // After the layout: M drops the ease its S just started for this window. No limits: past the edge of its display
    // the window goes over to the next one, and joins that strip on the drop.
    send(["M \(d.id) \(x) \(y)"])
}

func resizeDragged(_ d: Drag, to p: CGPoint) {
    onStrip(d.space) {
        let wins = syncColumns().wins
        if let i = wins.firstIndex(where: { $0.id == d.id }) {
            resizeFocused(wins[i], at: i, to: d.width + (isCentered(i, in: wins) ? 2 : 1) * (p.x - d.grab.x))
        }
    }
}

func dropDragged(_ d: Drag) {
    onStrip(d.space) { if let i = columns.firstIndex(of: d.id) { focusColumn(at: i) } }
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { settleDrop() }
}

// focus-follows-mouse: the window the pointer stops on takes focus, and the strip scrolls for it as for any focus. The
// window that brings under the pointer takes focus only once the pointer has left it: a centered strip would bring the
// next one under it, and the next, on the slightest move.
// A monitor rather than the tap, and only while the setting is on: no tap has to see every move of the pointer.
private var pointerMonitor: Any?
private var pointerStopped: DispatchWorkItem?
private var broughtUnder: CGRect?  // where that window rests

func watchPointer() {
    if focusFollowsMouse, pointerMonitor == nil {
        pointerMonitor = NSEvent.addGlobalMonitorForEvents(matching: .mouseMoved) { _ in
            pointerStopped?.cancel()
            let work = DispatchWorkItem { focusWindowUnderPointer() }
            pointerStopped = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1, execute: work)
        }
    } else if !focusFollowsMouse, let monitor = pointerMonitor {
        NSEvent.removeMonitor(monitor)
        pointerMonitor = nil
    }
}

// What a click here would reach. CGWindowList can't tell: Dock keeps a window over the whole screen above every app's.
func windowAt(_ point: CGPoint) -> UInt32? {
    var at = point, inside = CGPoint.zero, id: UInt32 = 0, owner: Int32 = 0
    return SkyLight.findWindow?(cid, 0, 1, 0, &at, &inside, &id, &owner) == 0 && id != 0 ? id : nil
}

func focusWindowUnderPointer() {
    guard NSEvent.pressedMouseButtons == 0, !gestureActive, !spaceLayoutBusy, let point = CGEvent(source: nil)?.location else { return }
    if broughtUnder?.contains(point) == true { return }
    broughtUnder = nil
    guard let id = windowAt(point), id != focusedWindowID() else { return }
    let wins = syncColumns().wins
    if let i = wins.firstIndex(where: { $0.id == id }) {
        // Still under the pointer at rest: mid-ease the strip only carries a window past it.
        guard restFrame(wins, i).contains(point) else { return }
        focusColumn(at: i)
        let pointer = CGEvent(source: nil)?.location ?? point  // mouse-follows-focus may have moved it
        broughtUnder = wins.indices.map { restFrame(wins, $0) }.first { $0.contains(pointer) }
    } else if let win = listWindows(.optionOnScreenOnly).first(where: { $0.win.id == id })?.win {
        focus(win)
    }
}

// mouse-follows-focus: the pointer goes to the middle of column i's window as it comes to rest. Left alone only on that
// window now and where the window ends up: a strip that scrolls the window under the pointer doesn't count, or from the
// keyboard a centered strip would never move it. Not while a button is down, that is a click or a drag going on.
// No mouse event comes of the warp, so focus-follows-mouse stays quiet.
func warpMouse(to wins: [Win], _ i: Int) {
    guard mouseFollowsFocus, !overviewOpen, NSEvent.pressedMouseButtons == 0, let pointer = CGEvent(source: nil)?.location else { return }
    let rest = restFrame(wins, i)
    if windowAt(pointer) != wins[i].id || !rest.contains(pointer) { CGWarpMouseCursorPosition(CGPoint(x: rest.midX, y: rest.midY)) }
}
