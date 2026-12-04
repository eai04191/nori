import CoreGraphics

// The width a column gets when its strip's room (the display's width less padding) goes from `old` to `new`: the same
// share of the room, counted like the width presets, with the gap after it, so two halves stay halves. Never wider than
// the room. With no old room (the strip's first layout since nori started) the width stays, only kept within the room.
func widthForRoom(_ width: CGFloat, from old: CGFloat?, to new: CGFloat, gap: CGFloat) -> CGFloat {
    guard let old, abs(old - new) >= 1 else { return min(width, new) }
    return min(max(((width + gap) * (new + gap) / (old + gap) - gap).rounded(), 100), new)
}
