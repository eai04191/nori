// make test: checks of the TOML reader (daemon/TOML.swift) and the strip's rest points (daemon/Scroll.swift).
// Fails with an assertion.

import CoreGraphics
import Foundation

setenv("NORI_CONFIG", NSTemporaryDirectory() + "nori-test/config.toml", 1)  // never your own config

var errors: [String] = []
func parse(_ text: String) -> [TOMLEntry] { parseTOML(text) { errors.append("\($0): \($1)") } }

// Strings with escapes and a "#" inside, literal strings, numbers, booleans, comments after values.
var entries = parse("a = \"x \\\"q\\\" \\u00e9 # in\" # comment\nb = 'C:\\path'\nc = -1_000\nd = 2.5e1\nf = false")
assert(entries.map(\.value) == [.string("x \"q\" é # in"), .string("C:\\path"), .number(-1000), .number(25), .bool(false)])
assert(errors.isEmpty, "\(errors)")

// [table] and [[array of tables]]: each [[r]] header starts a new index.
entries = parse("[t]\nk = 1\n[[r]]\nk = 1\n[[r]]\nk = 2\n[[q]]\nk = 3")
assert(entries.map { "\($0.table)\($0.index ?? -1)" } == ["t-1", "r0", "r1", "q0"])

// Arrays, a duplicate key, junk after a value, a bad header, an open string, an inline table: reported, skipped.
errors = []
entries = parse("a = [1, 2]\nb = 1\nb = 2\nc = 1 2\n[bad name]\nd = \"open\ne = {x = 1}")
assert(entries.map(\.key) == ["b"] && errors.count == 6, "\(errors)")

print("toml: ok")

// In-place edits for the Settings window: a value changes in its own line, the comment after it keeps its column; a
// missing key goes under the last key of its table; a [[rule]] comes and goes whole; every other line stays.
let file = """
    # top
    gap = 16      # pt
    name = "a"

    [bindings]
    focus-left = "option+h"

    [[rule]]
    app = "A"
    space = 3
    # about B
    [[rule]]
    app = "B"

    """
func edit(_ table: String, _ index: Int?, _ key: String, _ value: TOMLValue?) -> String {
    settingTOML(file, table: table, index: index, key: key, to: value)
}
func edit(_ key: String, _ value: TOMLValue?) -> String { edit("", nil, key, value) }
assert(edit("gap", .number(8)) == file.replacingOccurrences(of: "gap = 16      #", with: "gap = 8       #"))
assert(edit("gap", .number(1234567)) == file.replacingOccurrences(of: "gap = 16      #", with: "gap = 1234567 #"))
assert(edit("gap", .number(123456789)) == file.replacingOccurrences(of: "gap = 16      #", with: "gap = 123456789 #"))
assert(edit("gap", .number(0.75)).contains("gap = 0.75    # pt"))
assert(edit("name", .string("q\"\\")) == file.replacingOccurrences(of: "name = \"a\"", with: "name = \"q\\\"\\\\\""))
assert(parse(edit("name", .string("q\"\\ \n"))).first { $0.key == "name" }?.value == .string("q\"\\ \n"))
assert(edit("wrap-around", .bool(true)) == file.replacingOccurrences(of: "name = \"a\"\n", with: "name = \"a\"\nwrap-around = true\n"))
assert(edit("bindings", nil, "overview", .string("none")).contains("focus-left = \"option+h\"\noverview = \"none\"\n\n[[rule]]"))
assert(edit("rule", 0, "space", nil) == file.replacingOccurrences(of: "space = 3\n", with: ""))
assert(edit("rule", 1, "floating", .bool(true)) == file + "floating = true\n")
assert(edit("rule", 0, "missing", nil) == file && edit("rule", 5, "app", .string("C")) == file)
assert(settingTOML("[t]\n", table: "t", key: "k", to: .number(1)) == "[t]\nk = 1\n")
assert(settingTOML("# only\n", key: "gap", to: .number(1)) == "gap = 1\n# only\n")
assert(settingTOML("gap = 1", table: "bindings", key: "overview", to: .string("none")) == "gap = 1\n\n[bindings]\noverview = \"none\"\n")
assert(removingTOMLTable(file, "rule", index: 0) == file.replacingOccurrences(of: "\n[[rule]]\napp = \"A\"\nspace = 3\n", with: ""))
assert(removingTOMLTable(file, "rule", index: 1) == file.replacingOccurrences(of: "[[rule]]\napp = \"B\"\n", with: ""))
assert(appendingTOMLTable(file, "rule", [("app", .string("C")), ("ignore", .bool(true))]) == file + "\n[[rule]]\napp = \"C\"\nignore = true\n")
assert(appendingTOMLTable("", "rule", [("app", .string("C"))]) == "[[rule]]\napp = \"C\"\n")
errors = []
assert(parse(appendingTOMLTable(edit("rule", 1, "floating", .bool(true)), "rule", [("app", .string("C"))])).filter { $0.table == "rule" }.map(\.index) == [0, 0, 1, 1, 2] && errors.isEmpty)

// A commented-out "# key = …" line comes back on in place, comment and all; a [[rule]] example doesn't.
let commented = "# wrap-around = true   # round\ngap = 1\n[bindings]\n# overview = \"option+o\"\n[[rule]]\napp = \"A\"\n# space = 3\n"
assert(settingTOML(commented, key: "wrap-around", to: .bool(false)) == commented.replacingOccurrences(of: "# wrap-around = true   #", with: "wrap-around = false    #"))
assert(settingTOML(commented, table: "bindings", key: "overview", to: .string("none")).contains("[bindings]\noverview = \"none\"\n[[rule]]"))
assert(settingTOML(commented, table: "rule", index: 0, key: "space", to: .number(2)).hasSuffix("app = \"A\"\nspace = 2\n# space = 3\n"))
assert(settingTOML(defaultConfig, key: "inactive-opacity", to: .number(0.7)).contains("\ninactive-opacity = 0.7 "))
assert(settingTOML(defaultConfig, key: "border-width", to: .number(3)).contains("\nborder-width = 3 "))
assert(settingTOML(defaultConfig, key: "border", to: .bool(true)).contains("\nborder = true "))
assert(settingTOML(defaultConfig, key: "border-color", to: .string("#FF0000")).contains("\nborder-color = \"#FF0000\""))
assert(parseColor("#3083FB")! == [48.0 / 255, 131.0 / 255, 251.0 / 255, 1])
assert(parseColor("#00000080")! == [0, 0, 0, 128.0 / 255])
assert(["3083FB", "#3083F", "#GG83FB", "#3083FB0"].allSatisfy { parseColor($0) == nil })
assert(parseConfig("border-color = \"red\"\n").problems.count == 1 && parseConfig("border-color = \"#112233\"\n").problems.isEmpty)
assert(settingTOML(defaultConfig, key: "overview-scale", to: .number(0.5)).contains("\noverview-scale = 0.5 "))
assert(settingTOML(defaultConfig, key: "analytics", to: .bool(false)).contains("\nanalytics = false "))
assert(settingTOML(defaultConfig, key: "gesture-overview", to: .string("3 pinch")).contains("\ngesture-overview = \"3 pinch\""))
assert(settingTOML(defaultConfig, key: "swipe-speed", to: .number(2)).contains("\nswipe-speed = 2 "))

print("toml edits: ok")

// An action takes only swipes that go its way, and a swipe is one action's.
assert(choiceKeys["gesture-strip"]![0] == "3 sideways" && !choiceKeys["gesture-strip"]!.contains("3 vertical"))
assert(choiceKeys["gesture-spaces"]![0] == "3 vertical" && !choiceKeys["gesture-spaces"]!.contains("3 pinch"))
assert(choiceKeys["gesture-overview"]![0] == "4 vertical" && choiceKeys["gesture-overview"]!.contains("3 pinch"))
assert(choiceKeys["gesture-overview"]!.filter { $0 == "4 vertical" }.count == 1)
assert(swipeAction(fingers: 3, kind: "sideways") == "gesture-strip" && swipeAction(fingers: 3, kind: "vertical") == "gesture-spaces")
assert(swipeAction(fingers: 4, kind: "vertical") == "gesture-overview" && swipeAction(fingers: 4, kind: "sideways") == nil)
assert(ourGesture(3) && ourGesture(4) && !ourGesture(2) && !ourGesture(5))
let filed = configFile
configFile.values = ["gesture-strip": "none", "gesture-spaces": "4 vertical", "gesture-overview": "4 vertical"]
assert(swipeAction(fingers: 4, kind: "vertical") == "gesture-spaces")  // by hand: the first wins
assert(!ourGesture(3))
configFile = filed
var swipes = ["gesture-strip": "3 sideways", "gesture-spaces": "3 vertical", "gesture-overview": "4 vertical"]
func changed(_ key: String, _ value: String) -> [String] { gestureChanges(key, to: value, current: { swipes[$0]! }).map { "\($0.key)=\($0.value)" } }
assert(changed("gesture-overview", "3 vertical") == ["gesture-overview=3 vertical", "gesture-spaces=4 vertical"])  // they swap
assert(changed("gesture-overview", "5 pinch") == ["gesture-overview=5 pinch"])
assert(changed("gesture-overview", "none") == ["gesture-overview=none"])
assert(changed("gesture-strip", "5 sideways") == ["gesture-strip=5 sideways"])
swipes["gesture-overview"] = "none"
assert(changed("gesture-overview", "3 vertical") == ["gesture-overview=3 vertical", "gesture-spaces=4 vertical"])  // it left no fingers
swipes["gesture-overview"] = "3 pinch"
assert(changed("gesture-overview", "3 vertical") == ["gesture-overview=3 vertical", "gesture-spaces=4 vertical"])  // same fingers: the first free
print("gestures: ok")

// A 1000 pt wide screen, gap 10. Three 300 pt columns fit on it, three 600 pt ones don't.
func strip(_ widths: [CGFloat], _ mode: String, single: Bool = false) -> Scroll {
    Scroll(widths: widths, view: 1000, gap: 10, mode: mode, centerSingle: single)
}
let narrow: [CGFloat] = [300, 300, 300], wide: [CGFloat] = [600, 600, 600]

// "always": the focused column in the center, the ends centered too; a lift snaps to the nearest center.
assert(strip(narrow, "always").centers == [0, 310, 620])
assert(strip(narrow, "always").bounds == 0...620 && strip(narrow, "always").rest(2, from: 0, previous: 0) == 620)
assert(strip(narrow, "always").snap(400, focused: 0) == (310, 1))

// "never": no scroll while the column shows whole; else the nearer padding. A lone window sits at the left
// unless always-center-single-column; a window wider than the screen against the left padding.
assert(strip(narrow, "never").bounds == 350...350 && strip(narrow, "never").rest(2, from: 350, previous: 0) == 350)
assert(strip(narrow, "never").snap(500, focused: 2) == (350, 2))  // all on screen: focus stays
assert(strip(wide, "never").bounds == 200...1020 && strip(wide, "never").rest(1, from: 200, previous: 0) == 410)
assert(strip([300], "never").bounds == 350...350 && strip([300], "never", single: true).bounds == 0...0)
assert(strip([1200], "never").rest(0, from: 0, previous: nil) == -100)

// "on-overflow": centered when it doesn't fit beside the column focus came from, else like "never".
assert(strip(wide, "on-overflow").rest(1, from: 200, previous: 0) == 610)
assert(strip(wide, "on-overflow").rest(1, from: 200, previous: nil) == 410)
assert(strip(narrow, "on-overflow").rest(2, from: 350, previous: 0) == 350)
assert(strip(wide, "on-overflow").bounds == 0...1220 && strip(wide, "on-overflow").snap(600, focused: 0) == (610, 1))

print("scroll: ok")

// Displays: the main one, one left of it (negative x), a short one right of it and one above that one.
let main = CGRect(x: 0, y: 0, width: 3008, height: 1692), left = CGRect(x: -1920, y: 200, width: 1920, height: 1080)
let right = CGRect(x: 3008, y: 800, width: 1000, height: 600), above = CGRect(x: 3008, y: -700, width: 1000, height: 600)
let frames = [main, left, right, above]

// A window's center stays on its display, even for an odd width: past the first or last point it would be handed over.
assert(keptOn(left, width: 300) == -2069 ... -151)
assert(keptOn(left, width: 301).lowerBound + 150.5 > left.minX && keptOn(left, width: 301).upperBound + 150.5 < left.maxX)

// Basic mode parks a window whose center would land on another display, as it parks one wholly past the edge: held
// at keptOn's limit it would cover the focused window. Partly past an edge with no display there, it goes where it goes.
func goal(_ x: CGFloat, _ y: CGFloat = 900) -> CGRect { CGRect(x: x, y: y, width: 2000, height: 600) }
assert(parkSide(goal(-1500), screen: main, others: [left]) == .left)  // center on the left display
assert(parkSide(goal(-1500, -500), screen: main, others: [left]) == nil)  // center above it, on no display
assert(parkSide(goal(-1500), screen: main, others: []) == nil && parkSide(goal(2500), screen: main, others: []) == nil)
assert(parkSide(goal(-2000), screen: main, others: []) == .left && parkSide(goal(3008), screen: main, others: []) == .right)
assert(parkSide(goal(2500, 500), screen: main, others: [right, above]) == .right)  // center on the short right display
assert(parkSide(goal(2000), screen: main, others: [right]) == nil)  // center still on the main display
// The corner of its side, or the other one where a display meets that corner. Neither free: nowhere to park.
let leftCorner = CGPoint(x: -1999, y: 1691), rightCorner = CGPoint(x: 3007, y: 1691)
assert(parkCorner(.right, left: leftCorner, right: rightCorner) == rightCorner)
assert(parkCorner(.right, left: leftCorner, right: nil) == leftCorner && parkCorner(.left, left: nil, right: rightCorner) == rightCorner)
assert(parkCorner(.left, left: nil, right: nil) == nil)

// A point: on a display, the one it is on; between them, the nearest. Edges belong to the display that starts there.
assert(displayIndex(at: CGPoint(x: -1, y: 300), in: frames) == 1 && displayIndex(at: CGPoint(x: 0, y: 300), in: frames) == 0)
assert(displayIndex(at: CGPoint(x: 3500, y: 600), in: frames) == 2)  // in the gap between the two on the right
assert(displayIndex(at: CGPoint(x: -3000, y: 1300), in: frames) == 1 && displayIndex(at: .zero, in: []) == nil)

// Left and right need an overlap across the way, up and down too, and the nearest center wins.
assert(neighbour(of: 0, in: frames, "left") == 1 && neighbour(of: 1, in: frames, "right") == 0)
assert(neighbour(of: 0, in: frames, "right") == 2)  // the one above doesn't reach the main display's top
assert(neighbour(of: 2, in: frames, "left") == 0 && neighbour(of: 3, in: frames, "left") == nil)
assert(neighbour(of: 2, in: frames, "up") == 3 && neighbour(of: 3, in: frames, "down") == 2)
assert(neighbour(of: 1, in: frames, "left") == nil && neighbour(of: 0, in: frames, "up") == nil)
let nearest = [main, CGRect(x: 3008, y: 0, width: 1000, height: 800), CGRect(x: 4008, y: 0, width: 1000, height: 800)]
assert(neighbour(of: 0, in: nearest, "right") == 1 && neighbour(of: 2, in: nearest, "left") == 1)

// Next and previous go round left to right, then top to bottom; alone, nowhere.
assert(neighbour(of: 1, in: frames, "next") == 0 && neighbour(of: 0, in: frames, "next") == 3 && neighbour(of: 3, in: frames, "next") == 2)
assert(neighbour(of: 2, in: frames, "next") == 1 && neighbour(of: 1, in: frames, "previous") == 2)
assert(neighbour(of: 0, in: [main], "next") == nil && neighbour(of: 0, in: [main], "previous") == nil)

// A frame saved past the edge of a display above the main one comes back with its center on it; one on it stays.
let upper = CGRect(x: -446, y: -1692, width: 3008, height: 1692)
let past = keptFrame(CGRect(x: 2522, y: -1642, width: 1327, height: 1541), on: upper)
assert(upper.contains(CGPoint(x: past.midX, y: past.midY)) && past.minY == -1642 && past.width == 1327, "\(past)")
assert(keptFrame(CGRect(x: 629, y: -1590, width: 1327, height: 1541), on: upper).origin == CGPoint(x: 629, y: -1590))
let below = keptFrame(CGRect(x: 100, y: 200, width: 800, height: 600), on: upper)  // from the display below it
assert(upper.contains(CGPoint(x: below.midX, y: below.midY)) && below.minX == 100, "\(below)")

print("displays: ok")

// padding-per-monitor: a display takes its [[monitor]] table's padding, zero included, and the shared one for what its
// table leaves out. A table without a name is skipped. With the flag off the shared ones apply, and the name isn't asked for.
try! FileManager.default.createDirectory(atPath: (configPath as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
try! """
padding-top = 40
padding-left = 24
padding-per-monitor = true

[[monitor]]
name = "Wide"
padding-top = 8
padding-left = 0

[[monitor]]
padding-top = 1
""".write(toFile: configPath, atomically: true, encoding: .utf8)
configFile = readConfig()
assert(configFile.monitors == ["Wide": ["padding-top": 8, "padding-left": 0]])
assert(padding("padding-top", on: "Wide") == 8 && padding("padding-left", on: "Wide") == 0)
assert(padding("padding-top", on: "Other") == 40 && padding("padding-top", on: nil) == 40)
configFile.values["padding-per-monitor"] = "false"
assert(padding("padding-top", on: "Wide") == 40)
var nameAsked = false
_ = padding("padding-top", on: { nameAsked = true; return "Wide" }())
assert(!nameAsked)

// with: that table's paddings apply only while the display it names is connected, before the table without `with`;
// a padding it leaves out comes from the table without, then the shared one.
let filedWith = parseConfig("""
padding-top = 40
padding-bottom = 48
padding-per-monitor = true

[[monitor]]
name = "Laptop"
with = "Big"
padding-bottom = 4

[[monitor]]
name = "Laptop"
padding-bottom = 20
""")
assert(filedWith.problems.isEmpty && filedWith.monitors == ["Laptop": ["padding-bottom": 20]])
assert(filedWith.monitorsWith == [MonitorWith(name: "Laptop", with: "Big", paddings: ["padding-bottom": 4])])
configFile = filedWith
connectedDisplayNames = { ["Laptop", "Big"] }
assert(padding("padding-bottom", on: "Laptop") == 4 && padding("padding-top", on: "Laptop") == 40)
connectedDisplayNames = { ["Laptop"] }
assert(padding("padding-bottom", on: "Laptop") == 20)
configFile.monitors = [:]
assert(padding("padding-bottom", on: "Laptop") == 48)

print("monitor padding: ok")

// Rules: a table needs app and an action; title must be a valid regex, width 0 < n <= 100.
assert(makeRule(["app": .string("Safari"), "title": .string("Picture in Picture"), "floating": .bool(true)])?.title == "Picture in Picture")
assert(makeRule(["app": .string("Ghostty"), "width": .number(50)])?.width == 50)
// dock implies floating; only "left" and "right". The docked window fills the padding on its side, as far from the edge
// as the strip is from the other edge.
assert(makeRule(["app": .string("Scia"), "dock": .string("right")]).map { ($0.dock, $0.floating) } ?? (nil, false) == ("right", true))
assert(makeRule(["app": .string("Scia"), "dock": .string("top")]) == nil)
assert(makeRule(["app": .string("Scia"), "dock": .string("left"), "floating": .bool(false)])?.floating == true)
let dockArea = CGRect(x: 24, y: 49, width: 2121, height: 1343), dockScreen = CGRect(x: 0, y: 0, width: 2560, height: 1440)
assert(dockedFrame("right", area: dockArea, screen: dockScreen, gap: 16) == CGRect(x: 2161, y: 49, width: 375, height: 1343))
assert(dockedFrame("left", area: CGRect(x: 415, y: 49, width: 2121, height: 1343), screen: dockScreen, gap: 16) == CGRect(x: 24, y: 49, width: 375, height: 1343))
assert(dockedFrame("right", area: CGRect(x: 24, y: 49, width: 2512, height: 1343), screen: dockScreen, gap: 16) == nil)
assert(makeRule(["app": .string("Ghostty")]) == nil && makeRule(["app": .string("X"), "title": .string("("), "ignore": .bool(true)]) == nil)
assert(makeRule(["app": .string("X"), "width": .number(0)]) == nil && makeRule(["app": .string("X"), "width": .number(101)]) == nil)

// Matching: app names any case; a title rule skips to the next rule when the title doesn't match; the title is asked
// for once and only when a matching app has a title rule.
let safari = [Rule(app: "safari", title: "picture in picture", floating: true), Rule(app: "com.apple.Safari", width: 50)]
var asked = 0
func title(_ t: String?) -> () -> String? { { asked += 1; return t } }
assert(ruleMatching(["Safari", "com.apple.Safari"], title: title("Picture in Picture"), in: safari)?.floating == true)
assert(ruleMatching(["Safari", "com.apple.Safari"], title: title("Apple"), in: safari)?.width == 50)
assert(ruleMatching(["Safari", "com.apple.Safari"], title: title(nil), in: safari)?.width == 50)
assert(ruleMatching(["Finder"], title: title("Picture in Picture"), in: safari) == nil)
assert(asked == 3, "\(asked)")

// passthrough: by app only, any case, name or bundle id; with a title the rule is skipped. A rule with only passthrough
// is no window rule, so it doesn't hide the app's next rule from its windows.
let sharing = makeRule(["app": .string("com.apple.ScreenSharing"), "passthrough": .bool(true)])
assert(sharing?.passthrough == true && sharing?.actsOnWindows == false)
assert(makeRule(["app": .string("Screen Sharing"), "title": .string("mini"), "passthrough": .bool(true)]) == nil)
assert(makeRule(["app": .string("X"), "passthrough": .bool(false)]) == nil)
assert(makeRule(["app": .string("X"), "passthrough": .bool(true), "floating": .bool(true)]).map { ($0.passthrough, $0.actsOnWindows) } ?? (false, false) == (true, true))
let passRules = [sharing!, Rule(app: "com.apple.ScreenSharing", floating: true), Rule(app: "Finder", floating: true)]
assert(passesThrough(["Screen Sharing", "com.apple.screensharing"], in: passRules))
assert(!passesThrough(["Finder", "com.apple.finder"], in: passRules) && !passesThrough([], in: passRules))
assert(ruleMatching(["Screen Sharing", "com.apple.ScreenSharing"], title: { nil }, in: passRules.filter(\.actsOnWindows))?.floating == true)

print("rules: ok")

// Config problems are plain lines, for Settings and the menu; what is fine still applies.
let broken = parseConfig("gap = 8\nnope = 1\npadding-top = \"x\"\n[bindings]\noverview = \"option+?\"\n[[rule]]\napp = \"A\"\n[[rule]]\napp = \"B\"\nspace = 2\n")
assert(broken.values == ["gap": "8.0"] && broken.rules.map(\.app) == ["B"], "\(broken)")
assert(broken.problems.count == 4 && broken.problems[0].hasPrefix("line 2: skipping nope") && broken.problems[3].hasPrefix("skipping [[rule]] #1"), "\(broken.problems)")
assert(parseConfig("a = [1]\n").problems.count == 1 && parseConfig(defaultConfig).problems.isEmpty)

print("config problems: ok")

// Only the shortcuts of Desktops that exist count, one without a key is as good as off, and a single Space needs none.
let on = SymbolicHotkey(enabled: true, character: 49, keycode: 18, flags: 524288)
var shortcuts = [79: on, 81: on, 118: on, 119: on, 120: on]
func shortcut(_ id: Int) -> SymbolicHotkey { shortcuts[id] ?? SymbolicHotkey(enabled: false, character: 65535, keycode: 22, flags: 262144) }
assert(shortcutsOff(desktops: 3, spaces: 3, hotkey: shortcut).isEmpty)
assert(shortcutsOff(desktops: 5, spaces: 6, hotkey: shortcut) == [121, 122])
shortcuts[81] = nil
shortcuts[119]?.keycode = 65535
assert(shortcutsOff(desktops: 3, spaces: 3, hotkey: shortcut) == [81, 119])
assert(shortcutsOff(desktops: 1, spaces: 1, hotkey: shortcut).isEmpty)
assert(shortcutsOff(desktops: 20, spaces: 20, hotkey: shortcut).last == 133)

// Turning one on keeps its keys, the user's or macOS's default.
let turnedOn = try! PropertyListSerialization.propertyList(from: Data(enabledPlist(shortcut(127)).utf8), format: nil) as! [String: Any]
assert(turnedOn["enabled"] as? Bool == true)
assert((turnedOn["value"] as? [String: Any])?["parameters"] as? [Int] == [65535, 22, 262144])

print("shortcuts: ok")

// The default config (Config.swift) parses without a warning, only sets known keys to valid values, and names every
// setting and binding, commented out or not, so a new setting can't be left out of it.
errors = []
for entry in parse(defaultConfig) {
    switch (entry.table, entry.value) {
    case ("", .number): assert(numberKeys.contains(entry.key), entry.key)
    case ("", .bool): assert(flagKeys.contains(entry.key), entry.key)
    case ("", .string(let s)): assert(choiceKeys[entry.key]?.contains(s) == true || modifierKeys.contains(entry.key) && modifiers(s) != nil, entry.key)
    case ("bindings", .string(let s)): assert(bindingDefaults[entry.key] == s, entry.key)
    default: assertionFailure("\(entry.table).\(entry.key)")
    }
}
assert(errors.isEmpty, "\(errors)")
for key in numberKeys + flagKeys + choiceKeys.keys + modifierKeys + bindingDefaults.keys {
    assert(defaultConfig.split(separator: "\n").contains { $0.hasPrefix("\(key) = ") || $0.hasPrefix("# \(key) = ") }, "missing \(key)")
}
for key in ["app", "title", "space", "floating", "ignore", "width"] { assert(defaultConfig.contains("#   \(key) "), "missing rule \(key)") }

// The display actions have no keys by default, so they can't take any from apps or from another action.
assert(monitorWays.allSatisfy { bindingDefaults["focus-monitor-\($0)"] == "none" && bindingDefaults["move-window-to-monitor-\($0)"] == "none" })
assert((1...9).allSatisfy { bindingDefaults["focus-space-slot-\($0)"] == "none" && bindingDefaults["move-to-space-slot-\($0)"] == "none" })

print("default config: ok")

// What the event taps go by (Tap.swift): the action of a press, with its exact modifiers, and the fingers that are ours.
configFile.values = [:]
let press = CGEvent(keyboardEventSource: nil, virtualKey: 4, keyDown: true)!  // h
press.flags = .maskAlternate
assert(boundAction(press, in: boundChords()) == "focus-left")
press.flags = [.maskAlternate, .maskShift]
assert(boundAction(press, in: boundChords()) == "move-left")
press.flags = []
assert(boundAction(press, in: boundChords()) == nil)
assert(swipeFingers() == [3, 4])
configFile.values = ["focus-left": "none", "gesture-overview": "5 pinch"]
press.flags = .maskAlternate
assert(boundAction(press, in: boundChords()) == nil)
assert(swipeFingers() == [3, 5])
configFile = filed

print("tap: ok")

// The sudoers rule parses (Loader.swift): the install checks it too, but a bad one would leave nori asking for a password.
let ruleFile = FileManager.default.temporaryDirectory.appendingPathComponent("nori-sudoers-\(getpid())")
try! (sudoersRule(uid: 501) + "\n").write(to: ruleFile, atomically: true, encoding: .utf8)
let visudo = Process()
visudo.executableURL = URL(fileURLWithPath: "/usr/sbin/visudo")
visudo.arguments = ["-cqf", ruleFile.path]
try! visudo.run()
visudo.waitUntilExit()
try? FileManager.default.removeItem(at: ruleFile)
assert(visudo.terminationStatus == 0)
let script = installLoaderScript(loader: "'/a b/loader'", payload: "'/a b/payload.dylib'")
assert(script.contains("'/a b/loader' '/a b/payload.dylib' \(installFolder)/"))
assert(script.range(of: "visudo")!.lowerBound < script.range(of: "mv -f")!.lowerBound)

// The uninstall script is valid shell, and the rule goes before the folder is looked at.
let removal = uninstallScript(bundleID: "com.example.nori")
let check = Process()
check.executableURL = URL(fileURLWithPath: "/bin/sh")
check.arguments = ["-n", "-c", removal]
try! check.run()
check.waitUntilExit()
assert(check.terminationStatus == 0)
assert(removal.range(of: "rm -f \(sudoersFile)")!.lowerBound < removal.range(of: "rm -rf \(installFolder)")!.lowerBound)

// Arguments ask the running nori, but the relaunch after an update is nori itself: as a client it would exit at once.
assert(clientArgs(["nori"]) == nil)
assert(clientArgs(["nori", updatedFlag]) == nil)
assert(clientArgs(["nori", "query", "spaces"]) == ["query", "spaces"])

// Restarting Dock: one that quits on SIGTERM isn't waited for; one that doesn't (its main thread hung) gets SIGKILL
// after 2 s. A copy of sleep under a name of its own stands in for Dock, so no real process is hit.
let standInFolder = FileManager.default.temporaryDirectory.appendingPathComponent("nori-test-\(getpid())")
let standInName = "nori-dock-\(getpid())"  // a process name keeps 16 characters
let standIn = standInFolder.appendingPathComponent(standInName).path
try! FileManager.default.createDirectory(at: standInFolder, withIntermediateDirectories: true)
try! FileManager.default.copyItem(atPath: "/bin/sleep", toPath: standIn)
func restartStandIn(ignoringTerm: Bool) -> Double {
    let dock = Process()
    dock.executableURL = URL(fileURLWithPath: "/bin/sh")
    dock.arguments = ["-c", (ignoringTerm ? "trap '' TERM; " : "") + "exec '\(standIn)' 30"]
    try! dock.run()
    usleep(300_000)  // until the shell has become the stand-in
    let restart = Process()
    restart.executableURL = URL(fileURLWithPath: "/bin/sh")
    restart.arguments = ["-c", restartScript(app: standInName, uid: getuid())]
    let start = Date()
    try! restart.run()
    restart.waitUntilExit()
    dock.waitUntilExit()
    assert(dock.terminationReason == .uncaughtSignal && dock.terminationStatus == (ignoringTerm ? SIGKILL : SIGTERM))
    return Date().timeIntervalSince(start)
}
assert(restartStandIn(ignoringTerm: false) < 1)
assert((2...3).contains(restartStandIn(ignoringTerm: true)))
try? FileManager.default.removeItem(at: standInFolder)

print("loader: ok")

// A payload stuck in Dock takes every "P" and answers none (Answers.swift): three unanswered, the first 5 s ago.
var answers = PayloadAnswers()
answers.sent(at: 0)
answers.sent(at: 2)
assert(!answers.stuck(at: 60))  // two: the daemon itself may have paused between them
answers.sent(at: 4)
assert(!answers.stuck(at: 4.9) && answers.stuck(at: 5))
answers.answered()
assert(!answers.stuck(at: 60))
answers.sent(at: 61)
assert(!answers.stuck(at: 120))
print("answers: ok")

// Restoring a strip (Restore.swift): the same title first, then the next of that app, each entry once.
var saved = [("a", "one"), ("b", "x"), ("a", "two")].map { RememberedWindow(app: $0.0, title: $0.1, width: 100) }
assert(claimRemembered(app: "a", title: "two", in: &saved) == 2)
assert(claimRemembered(app: "a", title: "renamed", in: &saved) == 0)
assert(claimRemembered(app: "a", title: "one", in: &saved) == nil)
assert(claimRemembered(app: "c", title: nil, in: &saved) == nil)
assert(claimRemembered(app: "b", title: nil, in: &saved) == 1)
assert(restoredIndex(rank: 2, ranks: []) == 0)
assert(restoredIndex(rank: 2, ranks: [1, 3]) == 1)
assert(restoredIndex(rank: 2, ranks: [nil, 1]) == 2)
assert(restoredIndex(rank: 0, ranks: [nil, 1]) == 1)

print("restore: ok")

// Mouse buttons in bindings: mouse3 and up, with or without modifiers; left and right stay the apps'.
assert(chord("mouse5")! == (mouseKeyBase + 5, []))
assert(chord("ctrl+mouse4")!.flags == .maskControl)
assert(chord("mouse1") == nil && chord("mouse2") == nil && chord("mouse33") == nil)
assert(keyName(chord("option+mouse3")!.key) == "mouse3" && keyName(chord("option+h")!.key) == "h")

print("mouse bindings: ok")

// Several chords to one action, apart by spaces.
assert(chords("option+o mouse5")!.map(\.key) == [31, mouseKeyBase + 5])
assert(chords("none")!.isEmpty && chords("option+o mouse99") == nil)

print("several bindings: ok")

// The bracket keys, by their US-layout keycodes.
assert(chord("option+[")?.key == 33 && chord("ctrl+option+]")?.key == 30 && keyName(33) == "[")
print("bracket keys: ok")

// A native tab replaces the window it was shown in: same app, same frame. Another app's window, or one elsewhere, is new.
let tabOld = [(pid: pid_t(10), frame: CGRect(x: 479, y: 49, width: 1212, height: 1343))]
assert(tabReplacing(pid: 10, frame: CGRect(x: 478, y: 49, width: 1212, height: 1343), removed: tabOld) == 0)
assert(tabReplacing(pid: 11, frame: tabOld[0].frame, removed: tabOld) == nil)
assert(tabReplacing(pid: 10, frame: CGRect(x: 900, y: 200, width: 800, height: 600), removed: tabOld) == nil)
assert(tabReplacing(pid: 10, frame: tabOld[0].frame, removed: []) == nil)
print("tabs: ok")

// A strip whose room changes keeps each column's share of it: halves stay halves, a full width stays full, nothing gets
// wider than the room. With no room seen before, a width only keeps within the room.
assert(widthForRoom(1052, from: 2121, to: 1361, gap: 16) == 672)  // (1361 + 16) / 2 - 16
assert(widthForRoom(2121, from: 2121, to: 1361, gap: 16) == 1361)
assert(widthForRoom(1361, from: 1361, to: 2121, gap: 16) == 2121)
assert(widthForRoom(3000, from: 1361, to: 2121, gap: 16) == 2121)
assert(widthForRoom(1800, from: nil, to: 1361, gap: 16) == 1361)
assert(widthForRoom(800, from: nil, to: 1361, gap: 16) == 800)
assert(widthForRoom(800, from: 1361, to: 1361.4, gap: 16) == 800)
print("room: ok")

// The window a click reaches: the frontmost on screen whose frame holds the point, at any layer, so a menu or a floating
// window over a strip window is the one hit. Dock's windows (the payload's borders), Window Server's (the cursor) and
// invisible ones don't count.
func listed(_ id: Int, _ layer: Int, _ frame: CGRect, owner: String = "App", alpha: Double = 1) -> [String: Any] {
    [kCGWindowNumber as String: id as NSNumber, kCGWindowLayer as String: layer as NSNumber, kCGWindowOwnerName as String: owner,
     kCGWindowAlpha as String: alpha as NSNumber, kCGWindowBounds as String: frame.dictionaryRepresentation as NSDictionary]
}
let stripWin = listed(1, 0, CGRect(x: 800, y: 24, width: 500, height: 1300))
let menuWin = listed(2, 101, CGRect(x: 800, y: 16, width: 220, height: 350))
assert(frontWindow(at: CGPoint(x: 900, y: 80), in: [menuWin, stripWin]) == 2)  // on the menu
assert(frontWindow(at: CGPoint(x: 900, y: 600), in: [menuWin, stripWin]) == 1)  // below the menu
assert(frontWindow(at: CGPoint(x: 900, y: 80), in: [listed(3, 0, CGRect(x: 850, y: 50, width: 100, height: 100)), stripWin]) == 3)
assert(frontWindow(at: CGPoint(x: 900, y: 80), in: [listed(4, 0, CGRect(x: 790, y: 14, width: 520, height: 1320), owner: "Dock"), stripWin]) == 1)
assert(frontWindow(at: CGPoint(x: 900, y: 80), in: [listed(5, 25, CGRect(x: 0, y: 0, width: 2560, height: 1440), alpha: 0), stripWin]) == 1)
assert(frontWindow(at: CGPoint(x: 900, y: 80), in: [listed(6, 2147483630, CGRect(x: 895, y: 75, width: 28, height: 40), owner: "Window Server"), stripWin]) == 1)
assert(frontWindow(at: CGPoint(x: 100, y: 80), in: [menuWin, stripWin]) == nil)
print("front window: ok")

// macOS can make a tap without the key presses it asked for (seen after a login). Such a tap of this process gives it
// away by its mask; one that has them all, or another tap of the process, doesn't.
let keyDownBit: CGEventMask = 1 << CGEventType.keyDown.rawValue
let mainMask: CGEventMask = keyDownBit | 1 << CGEventType.scrollWheel.rawValue | CGEventMask(1) << 29
assert(keysDropped(asked: mainMask, masks: [mainMask & ~keyDownBit, 0xde]))
assert(!keysDropped(asked: mainMask, masks: [mainMask, 0xde]))
assert(!keysDropped(asked: mainMask, masks: [mainMask & ~keyDownBit, mainMask]))  // the old tap, not gone yet, beside its new one
assert(!keysDropped(asked: mainMask, masks: [0xde]))
print("tap keys: ok")
