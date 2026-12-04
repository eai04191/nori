// Option+= / Option+- (config: grow-width, shrink-width): the focused window gets wider / narrower by
// resize-step percent of the usable screen width. The payload ("R") animates the drawn width on vsync by stretching
// the window with a transform, on the same curve and in the same transaction as the neighbours' moves. The app is
// left alone meanwhile, so a slow app can't stall the motion: it gets its new size once, through Accessibility, when
// the presses stop and the stretch has settled. AX returns once the app has applied it; then "W" tells the payload
// the real width, and it drops the stretch.
// ponytail: content is stretched for the animation; a fixed delay stands in for "the payload says it settled".

import Cocoa

// Widths the apps were just given but CGWindowList doesn't show yet, so the layout already makes room for them.
var pendingWidths: [UInt32: CGFloat] = [:]

func withPendingWidths(_ wins: [Win]) -> [Win] {
    wins.map { win in
        guard let width = pendingWidths[win.id] else { return win }
        if abs(win.frame.width - width) < 1 { pendingWidths[win.id] = nil; return win }
        var win = win
        win.frame.size.width = width
        return win
    }
}

// Per Space, the room its strip had at its last layout and the widths its columns had then. When the display's size
// changes (screen sharing at another resolution, a display set to another scale), macOS cuts the windows to the new
// screen before nori hears of it, so the columns are sized again from these, not from what the windows have now.
private var stripRooms: [UInt64: (room: CGFloat, widths: [UInt32: CGFloat])] = [:]

// The strip's columns, each given the width widthForRoom says for the room the strip has now (Room.swift). Only when
// the room changed, or on the strip's first layout since nori started (a restart brings back the widths of the last
// run, which may be wider than this display): a window wider than the room by its own minimum size is asked once,
// not on every layout. A column a rule sizes is sized again by the rule, from the new room.
func fitToRoom(_ wins: [Win]) -> (wins: [Win], roomChanged: Bool) {
    let room = usableWidth, before = stripRooms[currentSpace]
    let changed = before.map { abs($0.room - room) >= 1 } ?? true
    if changed {
        for win in wins {
            if let full = widthBeforeFull[win.id] {
                widthBeforeFull[win.id] = widthForRoom(full, from: before?.room, to: room, gap: gap)
            }
            if ruleWidth(win) != nil { sizedTo[win.id] = nil; continue }
            let width = widthForRoom(before?.widths[win.id] ?? win.frame.width, from: before?.room, to: room, gap: gap)
            guard abs(width - win.frame.width) >= 1 else { continue }
            pendingWidths[win.id] = width
            widthChecks[win.id] = nil  // the width checked from now on is this one, not a width asked before
            // A resize by hand still easing: it gives this width when it settles, and the payload eases to it.
            if resizeWorkFor?.window == win.id {
                resizeWorkFor?.width = width
                resizeTarget?.width = width
                send(["R \(win.id) \(width)"])
                continue
            }
            sizedTo[win.id] = nil  // the layout gives it the width
        }
    }
    let fitted = changed ? withPendingWidths(wins) : wins
    stripRooms[currentSpace] = (room, Dictionary(fitted.map { ($0.id, $0.frame.width) }, uniquingKeysWith: { a, _ in a }))
    return (fitted, changed)
}

// The window's own frame. CGWindowList's has the stretch in it.
@_silgen_name("CGSGetWindowBounds") func CGSGetWindowBounds(_ cid: Int32, _ wid: UInt32, _ frame: UnsafeMutablePointer<CGRect>) -> Int32

let axQueue = DispatchQueue(label: "nori.ax", qos: .userInteractive)
// The payload says when the stretch has settled ("resize-settled", Control.swift), and the app is resized then.
// The delay is a fallback for a payload that doesn't; a 300 pt stretch takes about 0.37 s at 60 Hz.
let resizeSettle = 0.8
var resizeWork: DispatchWorkItem?
var resizeWorkFor: (window: UInt32, width: CGFloat)?
// The width the pending resize gives, read when it runs: a strip whose room changes meanwhile retargets it (fitToRoom).
final class ResizeTarget { var width: CGFloat; init(_ width: CGFloat) { self.width = width } }
var resizeTarget: ResizeTarget?

// Main thread. Runs the pending AX resize once, whichever comes first: the payload's word or the fallback.
func runResize(_ work: DispatchWorkItem) {
    guard resizeWork === work else { return }
    resizeWork = nil
    resizeWorkFor = nil
    resizeTarget = nil
    axQueue.async(execute: work)
}

func resizeSettled(_ window: UInt32, _ width: CGFloat) {
    guard let work = resizeWork, let pending = resizeWorkFor, pending.window == window, abs(pending.width - width) < 1 else { return }
    runResize(work)
}

func paddedWidth(of display: Display) -> CGFloat {
    display.frame.width - padding("padding-left", on: display.name) - padding("padding-right", on: display.name)
}
var usableWidth: CGFloat { paddedWidth(of: display(of: currentSpace)) }

func resizeFocused(by percent: CGFloat) {
    resizeFocused { $0.frame.width + usableWidth * percent / 100 }
}

// The focused window eases to the width picked from it. Its width already counts a resize still in flight,
// so presses add up.
func resizeFocused(_ width: (Win) -> CGFloat) {
    let wins = syncColumns().wins
    let index = focusedIndex()
    guard wins.indices.contains(index) else { return }
    resizeFocused(wins[index], at: index, to: width(wins[index]))
}

// Option+. / Option+, (config: cycle-width-forward, cycle-width-backward), OmniWM's Cycle Size: the focused window
// steps through 1/3, 1/2 and 2/3 of the usable width, the gaps counted in, so 1/2 + 1/2 and 1/3 + 2/3 fill it exactly.
// Forward goes to the first preset wider than the window, back to the last narrower one, round at either end.
// ponytail: fixed presets and no preset index, so going back from a width the app clamps up to repeats; a
// column-widths key once the TOML reader has arrays.
let widthPresets: [CGFloat] = [1.0 / 3, 1.0 / 2, 2.0 / 3]

func cycleWidth(forward: Bool) {
    let widths = widthPresets.map { (usableWidth + gap) * $0 - gap }
    resizeFocused { win in
        forward ? widths.first { $0 > win.frame.width + 1 } ?? widths[0] : widths.last { $0 < win.frame.width - 1 } ?? widths[widths.count - 1]
    }
}

// Option+Shift+F (config: toggle-full-width), OmniWM's Toggle Full Width: the focused window takes the whole usable
// width, and the next press gives back the width it had. Full or not is what widthBeforeFull says, not the window's
// width: an app that sizes in steps (a terminal's cells) stops short of the full width. Any other resize forgets it.
// A window that was full width already stays so.
var widthBeforeFull: [UInt32: CGFloat] = [:]

func toggleFullWidth() {
    let wins = syncColumns().wins, index = focusedIndex()
    guard wins.indices.contains(index) else { return }
    let win = wins[index], before = widthBeforeFull[win.id]
    resizeFocused(win, at: index, to: before ?? usableWidth)
    if before == nil, abs(win.frame.width - usableWidth) >= 1 { widthBeforeFull[win.id] = win.frame.width }
}

func isCentered(_ index: Int, in wins: [Win]) -> Bool {
    let centers = scroll(wins).centers
    return centers.indices.contains(index) && abs(stripOffset - centers[index]) < 1
}

// The focused window (column `index`) eases to `width`; also driven by Option + right drag, see MouseDrag.swift.
func resizeFocused(_ win: Win, at index: Int, to width: CGFloat) {
    widthBeforeFull[win.id] = nil  // toggleFullWidth sets it again after this
    widthChecks[win.id] = nil  // a width asked by hand now: no going back to the one a new window was first asked
    let width = min(max(width, 100), usableWidth)
    guard abs(width - win.frame.width) >= 1 else { return }
    // A window that sat in the center stays there, whatever center-focused-column says.
    let centered = isCentered(index, in: syncColumns().wins)
    pendingWidths[win.id] = width
    let strip = scroll(syncColumns().wins)
    stripOffset = centered ? strip.centers[index] : strip.rest(index, from: stripOffset, previous: nil)
    send(["R \(win.id) \(width)"])  // before the layout, so its S for this window moves the resize's center
    layout(immediate: false)
    resizeWork?.cancel()  // repeated presses: the app relayouts once, after the last
    let target = ResizeTarget(width)
    let work = DispatchWorkItem {
        let width = target.width
        // Where the window really is: settled, the payload has it at the left edge it lands on, so the app is told
        // that and nothing moves. An AXSize alone stopped at the screen's right edge, going by the old place.
        var real = win.frame
        _ = CGSGetWindowBounds(cid, win.id, &real)
        // The app may clamp the width (min/max size): aim the animation and the layout at what it took.
        guard let size = setFrame(win, CGRect(x: real.minX, y: real.minY, width: width, height: win.frame.height)) else { return }
        // Straight from here: every hop before the payload hears "W" is a frame drawn stretched twice.
        if abs(size.width - width) < 1 { send(["W \(win.id) \(size.width)"]); return }
        DispatchQueue.main.async {
            pendingWidths[win.id] = size.width
            send(["R \(win.id) \(size.width)", "W \(win.id) \(size.width)"])
            layout(immediate: false)
        }
    }
    resizeWork = work
    resizeWorkFor = (win.id, width)
    resizeTarget = target
    DispatchQueue.main.asyncAfter(deadline: .now() + resizeSettle) { runResize(work) }
}
