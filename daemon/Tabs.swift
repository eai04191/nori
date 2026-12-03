import CoreGraphics

// A native tab (Finder, Safari, TextEdit…) is a window of its own: opening, switching or closing a tab puts another
// window where the last one was, and hides the last one. When a window left the strip and a new one of the same app
// takes its frame in the same sync, it is the same window to the user, so the new one takes the old one's column.
// Returns which of the removed windows it replaces, or nil.
// ponytail: an app that closes a window and opens another at the same frame at once is taken as a tab too. The new
// window then keeps the old one's place in the strip, which is where it shows up on screen anyway.
func tabReplacing(pid: pid_t, frame: CGRect, removed: [(pid: pid_t, frame: CGRect)]) -> Int? {
    removed.firstIndex { $0.pid == pid && sameFrame($0.frame, frame) }
}

// A tab's window can differ by a point or two from the last one while the strip resizes it.
private func sameFrame(_ a: CGRect, _ b: CGRect) -> Bool {
    abs(a.minX - b.minX) < 8 && abs(a.minY - b.minY) < 8 && abs(a.width - b.width) < 8 && abs(a.height - b.height) < 8
}
