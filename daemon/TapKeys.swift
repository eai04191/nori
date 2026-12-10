// A tap can come without the key presses it asked for: CGEvent.tapCreate succeeds, and WindowServer leaves keyDown out
// of its mask. Seen once after a login, the Accessibility row written 22 s after nori started; nori's mouse bindings and
// swipes worked and no key did, until nori was started again. See "Event taps on their own threads" in docs/WINDOWSERVER.md.

import CoreGraphics
import Foundation

// The masks of this process's taps, as WindowServer has them.
func ownTapMasks() -> [CGEventMask] {
    var count: UInt32 = 0
    guard CGGetEventTapList(0, nil, &count) == .success, count > 0 else { return [] }
    var list = [CGEventTapInformation](repeating: CGEventTapInformation(), count: Int(count))
    guard CGGetEventTapList(count, &list, &count) == .success else { return [] }
    let pid = getpid()
    return list.prefix(Int(count)).filter { $0.tappingProcess == pid }.map(\.eventsOfInterest)
}

// True when a tap asked for `asked` has it without keyDown, and none has it whole: an old tap can still be listed
// beside the new one made in its place.
func keysDropped(asked: CGEventMask, masks: [CGEventMask]) -> Bool {
    let keyDown: CGEventMask = 1 << CGEventType.keyDown.rawValue
    return !masks.contains(asked) && masks.contains(asked & ~keyDown)
}
