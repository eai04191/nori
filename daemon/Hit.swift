// Which window a click at a point reaches, from a CGWindowList listing (front to back).
// listWindows keeps only layer 0, so a context menu (layer 101) or a floating window over a strip window wasn't seen,
// and Option + click on a menu item there was taken as a drag of the window below and never reached the menu.
// SLSFindWindowAndOwner (windowAt) skips menus too, and the event's window-under-pointer fields are 0 in a session tap
// (both tried on macOS 27.2 with a popUp NSMenu), so this goes by the listing at every layer.
// Dock's windows are left out: the payload's borders are Dock's, and so is the window Dock keeps over the whole screen.
// So are Window Server's: the cursor is one of its windows at the top layer, right at the point (docs/WINDOWSERVER.md).
// Not covered: a window of another app that is see-through but takes no clicks (ignoresMouseEvents) still counts,
// as CGWindowList doesn't say which windows ignore the mouse; over a strip window, it keeps the drag from starting.

import CoreGraphics

func frontWindow(at point: CGPoint, in list: [[String: Any]]) -> UInt32? {
    for info in list {
        guard (info[kCGWindowAlpha as String] as? Double ?? 1) > 0,
              !["Dock", "Window Server"].contains(info[kCGWindowOwnerName as String] as? String ?? ""),
              let bounds = info[kCGWindowBounds as String] as? [String: CGFloat],
              let frame = CGRect(dictionaryRepresentation: bounds as CFDictionary),
              frame.contains(point) else { continue }
        return info[kCGWindowNumber as String] as? UInt32
    }
    return nil
}
