// Whether the payload in Dock still runs what it is sent. One stuck there still takes connections, as its socket has a
// thread of its own, so `send` goes on working while nothing moves: on 2026-12-07 it deadlocked on a display switch
// (docs/WINDOWSERVER.md) and nori saw nothing wrong. Every "P" the payload runs gets an answer ("hooks"), so "P" lines
// that go unanswered mean it is stuck. No globals here, so `make test` checks it.

struct PayloadAnswers {
    private var unanswered: [Double] = []  // when each "P" taken since the last answer went out, in seconds

    mutating func sent(at time: Double) { unanswered.append(time) }
    mutating func answered() { unanswered.removeAll() }

    // Three, the first 5 s ago: "P" goes out every 2 s from the main thread, and the answers come in there too. While
    // the daemon itself is busy (a password dialog) it sends none, so two can be one apart and still be no sign.
    func stuck(at now: Double) -> Bool { unanswered.count >= 3 && now - unanswered[0] >= 5 }
}
