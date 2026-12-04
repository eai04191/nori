// Per-app rules from the config, one [[rule]] table each:
//   [[rule]]                [[rule]]                   [[rule]]           [[rule]]          [[rule]]
//   app = "Telegram"        app = "com.apple.finder"   app = "Raycast"    app = "Ghostty"   app = "Safari"
//   space = 3               floating = true            ignore = true      width = 50        title = "Picture in Picture"
//                                                                                           floating = true
// space: a new window of the app goes to Desktop N. floating: its windows stay out of the strip, where you put them.
// ignore: nori neither moves nor lists its windows. width: a new window takes N % of the usable width (Strip.swift).
// dock = "right" or "left": its windows stay out of the strip, in the padding on that side (dockedFrame), kept there.
// app is the app's name or bundle id, any case; title a case-insensitive regular expression the window title must
// contain. The first rule that matches a window wins; one rule can have several actions.
// Foundation only, so `make test` compiles it: the lookups that need Cocoa are in Windows.swift.

import Foundation

struct Rule {
    var app: String
    var title: String?
    var space: Int?
    var floating = false
    var ignore = false
    var width: CGFloat?  // percent of the usable width
    var dock: String?  // "left" or "right"; implies floating
    var passthrough = false  // while the app is in front, nori's keys and mouse bindings go to it (Tap.swift)

    // A rule with only passthrough says nothing about windows, so it doesn't stand in front of the app's other rules.
    var actsOnWindows: Bool { space != nil || floating || ignore || width != nil }
}

// nil for a table without app or without any action, or with a key or value that doesn't fit.
func makeRule(_ table: [String: TOMLValue]) -> Rule? {
    guard case .string(let app)? = table["app"], !app.isEmpty else { return nil }
    var rule = Rule(app: app)
    for (key, value) in table where key != "app" {
        switch (key, value) {
        case ("title", .string(let pattern)) where !pattern.isEmpty && (try? NSRegularExpression(pattern: pattern)) != nil: rule.title = pattern
        case ("space", .number(let n)) where n >= 1 && n == n.rounded(): rule.space = Int(n)
        case ("floating", .bool(let on)): rule.floating = on
        case ("ignore", .bool(let on)): rule.ignore = on
        case ("width", .number(let n)) where n > 0 && n <= 100: rule.width = CGFloat(n)
        case ("dock", .string(let side)) where side == "left" || side == "right": rule.dock = side
        case ("passthrough", .bool(let on)): rule.passthrough = on
        default: return nil
        }
    }
    if rule.dock != nil { rule.floating = true }  // after the loop: the table's keys come in no set order
    // passthrough goes by the app in front, whose window title would take an Accessibility call on each switch.
    if rule.passthrough && rule.title != nil { return nil }
    return rule.actsOnWindows || rule.passthrough ? rule : nil
}

// Whether the app with these names (name and bundle id) is one whose rule has passthrough, by app only.
func passesThrough(_ names: [String], in rules: [Rule]) -> Bool {
    rules.contains { rule in rule.passthrough && names.contains { $0.caseInsensitiveCompare(rule.app) == .orderedSame } }
}

// Where a docked window goes: in the padding on its side, between the strip's area (gap away from it) and the screen
// edge, as far from the edge as the strip is from the other edge. Top and bottom are the strip's.
// With padding-left = 24, padding-right = 415 and gap = 16, a window docked right is 375 wide, 24 from the edge.
// nil when that leaves no room.
func dockedFrame(_ side: String, area: CGRect, screen: CGRect, gap: CGFloat) -> CGRect? {
    let outerLeft = area.minX - screen.minX, outerRight = screen.maxX - area.maxX
    let (minX, maxX) = side == "right" ? (area.maxX + gap, screen.maxX - outerLeft) : (screen.minX + outerRight, area.minX - gap)
    guard maxX - minX >= 1 else { return nil }
    return CGRect(x: minX, y: area.minY, width: maxX - minX, height: area.height)
}

// The first rule for a window of an app with these names (name and bundle id). The title is asked for only when a
// rule that matches the app has one, and once: it may cost an Accessibility call. No title means no match.
func ruleMatching(_ names: [String], title: () -> String?, in rules: [Rule]) -> Rule? {
    var known: String??
    return rules.first { rule in
        guard names.contains(where: { $0.caseInsensitiveCompare(rule.app) == .orderedSame }) else { return false }
        guard let pattern = rule.title else { return true }
        if known == nil { known = .some(title()) }
        return (known ?? nil)?.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil
    }
}

// Launchers and overlays nori leaves alone without a rule: they come after the config's rules, so a [[rule]] for
// one of them in the config wins (a `floating = true` rule puts it back under nori's eye).
let builtinRules = ["com.raycast.macos", "com.runningwithcrayons.Alfred", "com.apple.Spotlight", "at.obdev.LaunchBar"]
    .map { Rule(app: $0, ignore: true) }
