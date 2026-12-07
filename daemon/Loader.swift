// Dock loses the payload with every reboot, and getting it back takes root: task_for_pid on Dock. So the first load
// puts the loader and the payload where only root can change them, with a sudoers rule for exactly that command, and
// later loads run it without a password (loadPayload, App.swift). Copies, because a rule on the bundle's own files,
// which the user can write, would give root to any process of theirs. A build that changes them asks once more.
// See "Loading the payload without a password" in docs/WINDOWSERVER.md.

import Foundation

let installFolder = "/usr/local/libexec/nori"
let installedLoader = installFolder + "/loader"
let installedPayload = installFolder + "/payload.dylib"
let sudoersFile = "/etc/sudoers.d/nori-\(getuid())"  // one per user, so a second account doesn't replace the first's rule
let updatedFlag = "--updated"  // the relaunch after an update (Update.swift): load the new payload into Dock

// What `nori …` asks of the running nori; nil when this process is nori itself.
func clientArgs(_ argv: [String]) -> [String]? {
    let args = Array(argv.dropFirst())
    return args.isEmpty || args == [updatedFlag] ? nil : args
}

func sudoersRule(uid: uid_t) -> String { "#\(uid) ALL=(root) NOPASSWD: \(installedLoader) \(installedPayload)" }

// Root's part of `nori uninstall`. The folder stays while another account's rule uses it. Accessibility's row can only go
// with Filesystem Protections off, so a failure there is no failure.
func uninstallScript(bundleID: String) -> String {
    "/usr/bin/sqlite3 '/Library/Application Support/com.apple.TCC/TCC.db' "
        + "\"DELETE FROM access WHERE service='kTCCServiceAccessibility' AND client='\(bundleID)'\" 2>/dev/null; "
        + "rm -f \(sudoersFile); "
        + "set -- /etc/sudoers.d/nori-*; [ -e \"$1\" ] || rm -rf \(installFolder)"
}

// The shell that restarts Dock (`app`) for a load; launchd starts it again. Dock quits on SIGTERM, unless its main thread
// hangs: the payload deadlocked there on a display switch on 2026-12-07 (docs/WINDOWSERVER.md), and only SIGKILL ended
// that Dock. So the Dock that was running gets 2 s, then SIGKILL, by its pid, so the new one isn't hit.
func restartScript(app: String, uid: uid_t) -> String {
    "old=$(/usr/bin/pgrep -x -U \(uid) \(app)); /usr/bin/killall \(app); "
        + "for i in 1 2 3 4 5 6 7 8 9 10; do kill -0 $old 2>/dev/null || break; sleep 0.2; done; "
        + "[ -z \"$old\" ] || kill -KILL $old 2>/dev/null; "
}

// Root's part of a first load; the paths come shell-quoted. visudo checks the rule before it goes in place, as a bad file
// in /etc/sudoers.d stops sudo for the whole machine. sudo skips a file with a dot in its name until then.
func installLoaderScript(loader: String, payload: String) -> String {
    let staged = "/etc/sudoers.d/.nori-\(getuid())"
    return "mkdir -p \(installFolder) && install -o root -g wheel -m 755 \(loader) \(payload) \(installFolder)/"
        + " && echo '\(sudoersRule(uid: getuid()))' > \(staged) && chmod 440 \(staged)"
        + " && visudo -cqf \(staged) && mv -f \(staged) \(sudoersFile)"
}
