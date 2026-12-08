// The strip: windows of the current Space as columns left to right, the focused one centered on screen, or just
// on screen whole (center-focused-column, Scroll.swift).
// New windows open right of the focused column, like niri. Closed ones drop out. Every Space has its own strip.
// ponytail: one window per column.

import Cocoa

// How far the strip is scrolled, in points. Column i is centered on screen when stripOffset == columnCenters[i].
var stripOffset: CGFloat = 0

// Column geometry and rest points of these windows with the current settings, see Scroll.swift.
func scroll(_ wins: [Win]) -> Scroll {
    Scroll(widths: wins.map(\.frame.width), view: usableWidth, gap: gap, mode: centerFocusedColumn, centerSingle: alwaysCenterSingleColumn)
}

// Window ids left to right, and their centers as of the last layout.
var columns: [UInt32] = []
var columnCenters: [CGFloat] = []

// The window focus last went to on each Space's strip. Off center unless center-focused-column is "always".
var stripFocus: [UInt64: UInt32] = [:]

// Its column, or the one nearest the center when it is gone.
func focusedIndex() -> Int {
    if let id = stripFocus[currentSpace], let i = columns.firstIndex(of: id) { return i }
    return columnCenters.indices.min { abs(columnCenters[$0] - stripOffset) < abs(columnCenters[$1] - stripOffset) } ?? 0
}

// Each Space keeps its own strip; the one in use lives in the globals above. That is the focused display's, unless
// onStrip has put another one there.
var currentSpace: UInt64 = 0
var savedStrips: [UInt64: (columns: [UInt32], centers: [CGFloat], offset: CGFloat)] = [:]
var stripSpace: UInt64?  // set by onStrip

func swapStrip(to space: UInt64) {
    guard space != currentSpace else { return }
    savedStrips[currentSpace] = (columns, columnCenters, stripOffset)
    (columns, columnCenters, stripOffset) = savedStrips.removeValue(forKey: space) ?? ([], [], 0)  // left behind, a copy would pass for another strip
    currentSpace = space
}

// Runs body with the strip of a Space on another display in use. It must be on screen: syncColumns goes by the
// on-screen windows, and would empty a strip that isn't.
func onStrip<T>(_ space: UInt64, _ body: () -> T) -> T {
    let outer = stripSpace
    stripSpace = space
    swapStrip(to: space)
    defer {
        stripSpace = outer
        swapStrip(to: outer ?? CGSGetActiveSpace(cid))
    }
    return body()
}

// What the displays without focus show.
func otherStrips() -> [UInt64] {
    guard displays.count > 1 else { return [] }
    let active = CGSGetActiveSpace(cid)
    return displays.map(\.current).filter { $0 != active }
}

// Every strip on screen, after something that may have moved windows on any display.
func layoutAll() {
    refreshDisplays()
    layout(immediate: false)
    for space in otherStrips() { onStrip(space) { layout(immediate: false) } }
}

// After a drop, which may have landed the window on another display: first poll, which scrolls that strip to it. Only
// poll takes a new window as such, and the layout would have swallowed it.
func settleDrop() {
    if displays.count > 1 { poll() }
    layoutAll()
}

// Animations run on the vsync of one display ("L"): the one a Space layout is on, or else the one that has focus.
var timedTo: CGDirectDisplayID = 0

func timeAnimations(to display: CGDirectDisplayID) {
    guard display != timedTo else { return }
    timedTo = display
    send(["L \(display)"])
}

// animation-speed ("J") goes along every time, so a restarted Dock has it too. The rest only with separate Spaces on:
// off, Dock keeps its own slide, as its hooks only know one display at a time. Each "P" it takes is answered
// (watchPayload, Payload.swift).
func tellPayload() {
    guard send(["J \(animationSpeed)"] + (separateSpaces ? ["P \(getpid())", "L \(timedTo)"] + displayLines() : [])),
          separateSpaces else { return }
    payloadAnswers.sent(at: ProcessInfo.processInfo.systemUptime)
}

// Windows that came or went on the displays without focus. Nothing takes focus there: a new window is just shown.
func pollDisplays() {
    refreshDisplays()
    timeAnimations(to: display(of: CGSGetActiveSpace(cid)).id)
    for space in otherStrips() {
        onStrip(space) {
            let before = columns
            let sync = syncColumns()
            if let index = sync.inserted {
                stripFocus[space] = sync.wins[index].id
                stripOffset = scroll(sync.wins).rest(index, from: stripOffset, previous: nil)
            }
            if columns != before { layout(immediate: false) }
        }
    }
}

// Windows of every Space as of the last real look at them, for while a Space layout runs.
// Entries of closed windows go in pruneClosedWindows (Windows.swift).
var lastSeen: [UInt32: Win] = [:]

// Frame of each strip window when nori first saw it, for restoreWindows. Kept in strips.json (Persist.swift), so a
// nori started after a crash still knows where the windows were before nori.
// Entries of closed windows go in pruneClosedWindows (Windows.swift).
var originalFrames: [UInt32: CGRect] = [:]

// Drops closed windows and inserts new ones right of the focused column.
// Returns live windows in column order, where the last new window went, and the frontmost window.
// While the overview or a Space slide is on, CGWindowList reports frames after the Space transform (scaled,
// moved, other Spaces' windows on screen), so the strip keeps the frames it saw last and changes nothing. A swipe
// does the same after its first frame (Trackpad.swift): listing the windows and their Spaces cost 2–3 ms a frame.
func syncColumns() -> (wins: [Win], inserted: Int?, front: UInt32?) {
    // The Space id is right even mid-slide, so the strip follows it first: keeping the old Space's strip there made
    // Option+H/L focus a window of the old Space, and macOS switched back to it.
    let space = stripSpace ?? CGSGetActiveSpace(cid)
    swapStrip(to: space)
    let cached = { (withPendingWidths(columns.compactMap { lastSeen[$0] }), nil as Int?, nil as UInt32?) }
    guard !spaceLayoutBusy, !gestureActive else { return cached() }
    let live = placeByRules(windows(on: space), on: space).filter { !movedAway.contains($0.id) }
    guard !framesScaled(live) else { return cached() }
    let byId = Dictionary(live.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
    lastSeen.merge(byId) { _, new in new }
    for win in live where originalFrames[win.id] == nil {
        originalFrames[win.id] = win.frame
        readTitle(win)
    }
    // A native tab takes the column of the tab shown before it (Tabs.swift).
    var gone = columns.indices.filter { byId[columns[$0]] == nil && lastSeen[columns[$0]] != nil }
    for id in byId.keys.sorted() where !columns.contains(id) {
        let win = byId[id]!
        let shown = gone.map { lastSeen[columns[$0]]! }.map { (pid: $0.pid, frame: $0.frame) }
        guard let i = tabReplacing(pid: win.pid, frame: win.frame, removed: shown) else { continue }
        if stripFocus[currentSpace] == columns[gone[i]] { stripFocus[currentSpace] = id }
        readTitle(win)  // focusColumn reads it for a window it focuses, but a tab takes the focus without one
        columns[gone[i]] = id
        gone.remove(at: i)
    }
    columns.removeAll { byId[$0] == nil }
    // After a reboot: what was here before goes back to its place, and takes no focus.
    for id in byId.keys.sorted() where !columns.contains(id) {
        if let rank = restoreRank(byId[id]!, on: space) {
            columns.insert(id, at: restoredIndex(rank: rank, ranks: columns.map { restoreRanks[$0] }))
        }
    }
    var at = min(focusedIndex() + 1, columns.count)
    var inserted: Int?
    for id in byId.keys.sorted() where !columns.contains(id) {
        columns.insert(id, at: at)
        inserted = at
        at += 1
    }
    // CGWindowList is ordered front to back, so the first window is the focused one.
    return (withPendingWidths(columns.compactMap { byId[$0] }), inserted, live.first?.id)
}

// Mission Control open: CGWindowList gives its scaled-down frames, and the layout resized windows to them. Neither its
// opening nor closing is told (Dock's AXExpose notifications never came), so: when several strip windows change size
// in one look, Accessibility is asked for one of them. Still the size the strip saw last, the frames are scaled, and the
// strip keeps what it saw last. ponytail: a nori started with Mission Control open has nothing to compare with yet.
func framesScaled(_ live: [Win]) -> Bool {
    let changed = live.filter { win in
        lastSeen[win.id].map { abs($0.frame.width - win.frame.width) >= 1 || abs($0.frame.height - win.frame.height) >= 1 } ?? false
    }
    guard changed.count >= 2, let win = changed.first, let last = lastSeen[win.id], let real = axSize(win) else { return false }
    return abs(real.width - last.frame.width) < 1 && abs(real.height - last.frame.height) < 1
}

// Strip windows keep the strip's height. Per window: the height it was last asked for, and the height it took then
// (read back; nil until the app answers). A window at another height is asked again, so one resized by hand goes
// back; one that refuses or clamps (fixed size, min/max limits, a terminal's cell steps) stays at what it took and
// isn't asked over and over. The first ask also sets the width a `width` rule asks for, counted like the presets
// so 50 + 50 fill the usable width exactly.
// Entries of closed windows go in pruneClosedWindows (Windows.swift).
var sizedTo: [UInt32: (height: CGFloat, took: CGFloat?)] = [:]

func needsHeight(_ win: Win, _ height: CGFloat) -> Bool {
    guard let asked = sizedTo[win.id], asked.height == height else { return true }
    guard let took = asked.took else { return false }  // the app hasn't answered yet
    return abs(win.frame.height - height) >= 1 && abs(win.frame.height - took) >= 1
}

func ruleWidth(_ win: Win) -> CGFloat? {
    let current = rules
    guard current.contains(where: { $0.width != nil }), let percent = rule(for: win, in: current)?.width else { return nil }
    return (usableWidth + gap) * percent / 100 - gap
}

// How far the strip shows when dragged `over` points past its end: the further, the less it moves (UIScrollView's curve).
func rubberBand(_ over: CGFloat, _ dimension: CGFloat) -> CGFloat {
    let pulled = dimension * (1 - 1 / (abs(over) / dimension * 0.55 + 1))
    return over < 0 ? -pulled : pulled
}

var instantMoves = false  // a `--instant` request is being handled: "M" instead of "S", with the usual bookkeeping

// With another display around, a window must not really cross the edge of its own (keptOn in Scroll.swift): " lo hi"
// for "S" and "M" says how far it may go, and the payload draws the rest. Nothing with one display: no limit.
func moveLimits(_ width: CGFloat, on frame: CGRect? = nil) -> String {
    guard displays.count > 1 else { return "" }
    let range = keptOn(frame ?? display(of: currentSpace).frame, width: width)
    return " \(range.lowerBound) \(range.upperBound)"
}

// Where a window drawn at x really is. CGWindowList gives the drawn x, Accessibility moves the real window.
func realX(_ x: CGFloat, width: CGFloat) -> CGFloat {
    guard displays.count > 1 else { return x }
    let range = keptOn(display(of: currentSpace).frame, width: width)
    return min(max(x, range.lowerBound), range.upperBound)
}

// Between the menu bar and the Dock, minus padding, on the strip's display. Each display has its own menu bar, the
// Dock is on one. CG y grows down from the top of the main display.
func stripArea() -> CGRect {
    let shown = display(of: currentSpace)
    let screen = shown.frame
    let visible = nsScreen(of: shown).map { (top: $0.frame.maxY - $0.visibleFrame.maxY, bottom: $0.visibleFrame.minY - $0.frame.minY) } ?? (0, 0)
    let top = screen.minY + visible.top + padding("padding-top", on: shown.name)
    return CGRect(x: screen.minX + padding("padding-left", on: shown.name), y: top, width: paddedWidth(of: shown),
                  height: screen.maxY - visible.bottom - padding("padding-bottom", on: shown.name) - top)
}

// immediate: "M" moves right away (used while the finger is down). Otherwise "S" sets a target and the payload eases there.
func layout(immediate: Bool) {
    keepRuleFloatingAboveSoon()  // the strip moves: a column may slide over a floating window
    var wins = syncColumns().wins, roomChanged = false
    if !immediate { (wins, roomChanged) = fitToRoom(wins) }
    let screen = display(of: currentSpace).frame
    let area = stripArea()
    let top = area.minY, height = area.height, centerX = area.midX
    let strip = scroll(wins), bounds = strip.bounds
    columnCenters = strip.centers
    if !immediate { restIfFocusedWidthChanged(wins, strip, roomChanged: roomChanged) }
    let clamped = min(max(bounds.lowerBound, stripOffset), bounds.upperBound)
    // Finger down: past the first or last column the strip stretches like rubber; the lift snaps it back.
    // Otherwise the offset is clamped for good.
    let offset = immediate ? clamped + rubberBand(stripOffset - clamped, screen.width) : clamped
    if !immediate { stripOffset = clamped }
    send(wins.enumerated().map { index, win in
        let x = centerX + columnCenters[index] - offset - win.frame.width / 2
        return "\(immediate || instantMoves ? "M" : "S") \(win.id) \(x) \(top)\(moveLimits(win.frame.width))"
    })
    guard !immediate else { return }
    dimUnfocused(wins)
    drawBorders(wins)
    saveStrips()
    publishSoon()
    var resized = false
    let space = currentSpace
    for win in wins where needsHeight(win, height) {
        let width = sizedTo[win.id] == nil ? ruleWidth(win) ?? win.frame.width : win.frame.width
        // Against the width the window has, not win's: that is a pending width already (withPendingWidths), and a
        // restored one on a window whose height fits would never be given.
        let real = lastSeen[win.id]?.frame.width ?? win.frame.width
        guard abs(win.frame.height - height) >= 1 || abs(real - width) >= 1 else {
            sizedTo[win.id] = (height, height)
            continue
        }
        sizedTo[win.id] = (height, nil)
        pendingWidths[win.id] = width
        let x = realX(win.frame.minX, width: width)
        axQueue.async {  // off the main thread: a hung app must not stall the strip
            let took = setFrame(win, CGRect(x: x, y: top, width: width, height: height))
            // No answer: the height it had counts as taken, so a hung app isn't asked on every layout.
            DispatchQueue.main.async {
                if sizedTo[win.id]?.height == height { sizedTo[win.id]?.took = took?.height ?? win.frame.height }
                tookWidth(win.id, asked: width, took: took)
                askWidthAgain(win.id, width, on: space)
            }
        }
        resized = true
    }
    // An app that resizes may commit its frame at the position it last knew; put it back in its column.
    if resized {
        let putBack = {
            refreshDisplays()
            if otherStrips().contains(space) { onStrip(space) { layout(immediate: false) } } else { layout(immediate: false) }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2, execute: putBack)
        // setFrame may give the last position after waits that outlast the 0.2 s (an app slow to take its size, a window
        // narrowed left of the screen), from the column's place before this layout: put it back once the queue is through
        // too. The 0.2 s one stays, as a hung app holds the queue.
        axQueue.async { DispatchQueue.main.asyncAfter(deadline: .now() + 0.2, execute: putBack) }
    }
}

// inactive-opacity: the strip's unfocused windows are translucent, the focused one opaque, so the focus shows.
// Alpha is set in WindowServer, the app never knows: the payload fades it ("E"), quitting sets it back at once ("A").
// A window that left the strip gets its alpha back. That is the app's own, read as the window is first dimmed: until then
// it is the app's to change, a fade of its own included. Kept in strips.json, so a nori started after a crash doesn't
// take a dimmed window's alpha for the app's.
// ponytail: an app changing its alpha while dimmed is overwritten; read it back here if that shows.
var dimmed: [UInt32: (own: Float, set: Float)] = [:]

func windowAlpha(_ id: UInt32) -> Float {
    let info = CGWindowListCopyWindowInfo(.optionIncludingWindow, id) as? [[String: Any]]
    return (info?.first?[kCGWindowAlpha as String] as? NSNumber)?.floatValue ?? 1
}

func dimUnfocused(_ wins: [Win]) {
    let focused = wins.indices.contains(focusedIndex()) ? wins[focusedIndex()].id : nil
    let unfocused = inactiveOpacity < 1 ? wins.map(\.id).filter { $0 != focused } : []
    let here = Set(wins.map(\.id))
    let elsewhere = inactiveOpacity < 1 ? Set(savedStrips.values.flatMap(\.columns)).subtracting(here) : []
    var fades: [String] = []
    for id in unfocused {
        let own = dimmed[id]?.own ?? windowAlpha(id), goal = own * inactiveOpacity
        guard dimmed[id]?.set != goal else { continue }
        fades.append("E \(id) \(dimmed[id]?.set ?? own) \(goal)")  // the payload fades on vsync
        dimmed[id] = (own, goal)
    }
    for (id, state) in dimmed where !unfocused.contains(id) && !elsewhere.contains(id) {
        fades.append("E \(id) \(state.set) \(state.own)")
        dimmed[id] = nil
    }
    if !fades.isEmpty { send(fades) }
}

// border: the payload draws a border around the strip's focused window, and around the others with border-inactive
// ("H"). Only what changed goes out. A window of another strip keeps its own, so it slides in as it was; one that left
// the strip loses it.
// ponytail: the strip's windows only, like inactive-opacity. A focused floating window would need AX on every layout.
var bordersSent: [UInt32: String] = [:]  // window → its "H" line

func drawBorders(_ wins: [Win]) {
    let focused = wins.indices.contains(focusedIndex()) ? wins[focusedIndex()].id : nil
    let here = Set(wins.map(\.id))
    let elsewhere = Set(savedStrips.values.flatMap(\.columns)).subtracting(here)
    var lines: [String] = []
    for win in wins {
        let key = win.id == focused ? "border-color" : "border-inactive-color"
        let wanted = borderWidth > 0 && (win.id == focused || borderInactive)
        let line = "H \(win.id) \(borderWidth) " + color(key).map { String($0) }.joined(separator: " ")
        if wanted, bordersSent[win.id] != line {
            lines.append(line)
            bordersSent[win.id] = line
        } else if !wanted, bordersSent.removeValue(forKey: win.id) != nil {
            lines.append("H \(win.id) 0")
        }
    }
    for id in bordersSent.keys where !here.contains(id) && (!elsewhere.contains(id) || borderWidth == 0) {
        lines.append("H \(id) 0")
        bordersSent[id] = nil
    }
    if !lines.isEmpty { send(lines) }
}

// A window closed on a Space that isn't shown has no layout to lose its border in, and the payload can't tell: in Dock
// SLSGetWindowBounds can go on answering for a closed window (docs/WINDOWSERVER.md). Here it doesn't.
func dropClosedBorders() {
    var frame = CGRect.zero
    let closed = bordersSent.keys.filter { CGSGetWindowBounds(cid, $0, &frame) != 0 }
    guard !closed.isEmpty else { return }
    closed.forEach { bordersSent[$0] = nil }
    send(closed.map { "H \($0) 0" })
}

// offset: where the strip comes to rest, if not where center-focused-column puts column `index` (a gesture's snap).
func focusColumn(at index: Int, offset: CGFloat? = nil) {
    let wins = syncColumns().wins
    guard !wins.isEmpty else { return }
    let i = min(max(0, index), wins.count - 1)
    stripOffset = offset ?? scroll(wins).rest(i, from: stripOffset, previous: focusedIndex())
    stripFocus[currentSpace] = wins[i].id
    layout(immediate: false)
    focus(wins[i])
    readTitle(wins[i])
    warpMouse(to: wins, i)
}

// The focused column's width as of the last layout. focusColumn puts the strip where the window rests at the width it
// has then, but a new window gets its width (a `width` rule, a restored one) only in the layout after, and an app may
// take another width than asked: at the old rest, a wider window ran past the strip into the padding, over a docked
// window. So when the focused column's width changes, the strip goes to where it rests at the new width. By Space,
// as layoutAll lays out every display's strip in turn.
var focusedWidths: [UInt64: (id: UInt32, width: CGFloat, center: CGFloat, order: [UInt32])] = [:]

// The same when the column moved in the strip with its width kept: the room changed (fitToRoom) and the other
// columns got new widths, or another column took another width than it had, as windows settling after a start do.
// The column sat where it rests; after such a change the strip still pointed at its old place, and the column ran
// past the strip into the padding (a window that keeps its width, such as Firefox at times, was focused). Only with
// the columns in the same order: a swap (move-left/right, a drag), a new or a closed column moves it too, and those
// place the strip themselves (focusColumn), or keep it still on purpose (a drag's neighbour eases into the freed slot).
func restIfFocusedWidthChanged(_ wins: [Win], _ strip: Scroll, roomChanged: Bool) {
    let index = focusedIndex()
    guard wins.indices.contains(index) else { focusedWidths[currentSpace] = nil; return }
    let win = wins[index]
    let moved = focusedWidths[currentSpace].map {
        $0.id == win.id && (abs($0.width - win.frame.width) >= 1 || ($0.order == columns && abs($0.center - strip.centers[index]) >= 1))
    } ?? false
    if roomChanged || moved {
        stripOffset = strip.rest(index, from: stripOffset, previous: nil)
    }
    focusedWidths[currentSpace] = (win.id, win.frame.width, strip.centers[index], columns)
}

// A window just shown can end up with less width than asked: Scia's media viewer, still opening, answered 2121 and
// then went back to 1764, yet takes 2121 from a later ask. needsHeight only looks at the height, so nothing asked
// again. So the width is checked every 0.1 s for a second, against CGWindowList (lastSeen; the wins of syncColumns
// carry the width asked), and asked again at once, without an animation, whenever the window doesn't have it; a
// window that has a maximum width stays at what it took. Checked soon and often, as the content moves when the
// window widens. On the strip of the Space it was asked on, whichever display has focus. A resize asked after this
// (resizeFocused) ends the checks, so they don't take the window back to the width asked first.
var widthAskedAgain: Set<UInt32> = []

// An app that keeps a window wider or narrower than asked (its minimum or maximum width): the strip makes room for the
// width it took, not the one asked, unless another width was asked since.
func tookWidth(_ id: UInt32, asked width: CGFloat, took: CGSize?) {
    guard let took, abs(took.width - width) >= 1, pendingWidths[id] == width else { return }
    pendingWidths[id] = took.width
}
var widthChecks: [UInt32: CGFloat] = [:]  // the width each window is being checked for

func askWidthAgain(_ id: UInt32, _ width: CGFloat, on space: UInt64) {
    guard widthAskedAgain.insert(id).inserted else { return }
    widthChecks[id] = width
    checkWidth(id, width, on: space, tries: 10)
}

private func checkWidth(_ id: UInt32, _ width: CGFloat, on space: UInt64, tries: Int) {
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
        guard tries > 0, widthChecks[id] == width else {
            if widthChecks[id] == width { widthChecks[id] = nil }
            return
        }
        let onIt = space == currentSpace ? true : otherStrips().contains(space)
        guard onIt else { widthChecks[id] = nil; return }
        let win: Win? = onStrip(space) {
            guard let win = syncColumns().wins.first(where: { $0.id == id }), let real = lastSeen[id]?.frame.width,
                  abs(real - width) >= 1 else { return nil }
            pendingWidths[id] = width
            return win
        }
        guard let win else {
            if onStrip(space, { syncColumns().wins.contains { $0.id == id } }) {
                checkWidth(id, width, on: space, tries: tries - 1)
            } else {
                widthChecks[id] = nil
            }
            return
        }
        axQueue.async {
            let took = setFrame(win, CGRect(origin: win.frame.origin, size: CGSize(width: width, height: win.frame.height)))
            DispatchQueue.main.async {
                tookWidth(id, asked: width, took: took)
                if space == currentSpace { layout(immediate: false) } else if otherStrips().contains(space) { onStrip(space) { layout(immediate: false) } }
                checkWidth(id, width, on: space, tries: tries - 1)
            }
        }
    }
}

// Where column i's window comes to rest.
func restFrame(_ wins: [Win], _ i: Int) -> CGRect {
    let area = stripArea(), size = wins[i].frame.size
    return CGRect(origin: CGPoint(x: area.midX + scroll(wins).centers[i] - stripOffset - size.width / 2, y: area.minY), size: size)
}

// Keyboard: one column left or right from the column the strip is closest to; past either end with wrap-around,
// the other end.
func focusColumn(by delta: Int) {
    let i = focusedIndex() + delta
    focusColumn(at: wrapAround && !columns.isEmpty ? (i + columns.count) % columns.count : i)
}

// Option+C (config: center-column), niri's center-column: the focused column scrolls to the center whatever
// center-focused-column says. ponytail: within the strip's bounds, so in "never" the first and last column stay put.
func centerColumn() {
    let wins = syncColumns().wins, i = focusedIndex()
    guard wins.indices.contains(i) else { return }
    focusColumn(at: i, offset: scroll(wins).centers[i])
}

// Option+Shift+V (config: toggle-floating), niri's toggle-window-floating: the focused window leaves the strip, its
// neighbours close the gap, and it floats in the middle of the screen at 2/3 of the strip's width and height. The next
// press, on that window, puts it back right of the focused column at the width it had there. Kept in strips.json.
var floatingByHand: [UInt32: CGFloat] = [:]  // window → its column width

func toggleFloating() {
    guard let id = focusedWindowID() else { return }
    if let width = floatingByHand.removeValue(forKey: id) {
        sizedTo[id] = nil  // the layout stretches it to the strip's height again
        pendingWidths[id] = width
        if let i = syncColumns().inserted { focusColumn(at: i) }
        return
    }
    guard let win = syncColumns().wins.first(where: { $0.id == id }) else { return }  // out of the strip already
    floatingByHand[id] = win.frame.width
    layout(immediate: false)
    lastFront = syncColumns().front  // the strip has a new front window, but focus stays on this one: not poll's to follow
    let area = stripArea()
    let frame = CGRect(x: area.midX - area.width / 3, y: area.midY - area.height / 3, width: area.width * 2 / 3, height: area.height * 2 / 3)
    send(["M \(id) \(frame.minX) \(frame.minY)"])  // drops the payload's ease toward its old column
    axQueue.async { setFrame(win, frame) }
}

// Quit: strip windows go back to the frames they had before nori. The payload puts every one back in place (and drops
// its ease); Accessibility reaches only the current Space, so windows on other Spaces keep the size nori gave them.
func restoreWindows() {
    writeStrips()  // a save still waiting (saveStrips), before nori goes
    refreshDisplays()
    let open = Dictionary(listWindows([]).map { ($0.win.id, $0.spaces[0]) }, uniquingKeysWith: { a, _ in a })
    var back: [UInt32: CGRect] = [:]
    for (id, frame) in originalFrames {
        // A frame saved mid-scroll can lie past every display, and macOS would hand the window to the main one.
        if let space = open[id] { back[id] = displays.count > 1 ? keptFrame(frame, on: display(of: space).frame) : frame }
    }
    send(back.map { "M \($0.key) \($0.value.minX) \($0.value.minY)" } + dimmed.map { "A \($0.key) \($0.value.own)" }
        + bordersSent.keys.map { "H \($0) 0" })
    for (id, frame) in back {
        if let win = lastSeen[id] { setFrame(win, frame) }
    }
    putBackEnhancedUI()
}
