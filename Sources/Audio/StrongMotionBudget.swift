import Foundation

/// Keeps big moments rare enough to stay big: bursts, stamped lines and the
/// tightening in a stop together take at most a quarter of the last minute of
/// music. The everyday dancing to the beat does not count.
struct StrongMotionBudget {
    static let window: TimeInterval = 60
    static let share = 0.25
    /// The smaller ones leave this much for the hit that opens a passage.
    static let keptForFull: TimeInterval = 3
    /// How long each can be seen moving.
    static let fullCost: TimeInterval = 0.6
    static let smallCost: TimeInterval = 0.4

    private(set) var now: TimeInterval = 0
    private var spent: [(at: TimeInterval, cost: TimeInterval)] = []

    /// Strong motion within the last minute, in seconds.
    var used: TimeInterval { spent.reduce(0) { $0 + $1.cost } }

    /// Time passing while music plays.
    mutating func advance(_ dt: TimeInterval) {
        now += dt
        while let first = spent.first, first.at <= now - Self.window { spent.removeFirst() }
    }

    /// A full burst may use everything, anything else leaves some over.
    mutating func take(_ cost: TimeInterval, isFull: Bool = false) -> Bool {
        let limit = Self.window * Self.share - (isFull ? 0 : Self.keptForFull)
        guard used + cost <= limit else { return false }
        charge(cost)
        return true
    }

    /// For what happens regardless.
    mutating func charge(_ cost: TimeInterval) {
        // A stop is charged a frame at a time; keep those together
        if let last = spent.last, now - last.at < 0.25, cost < 0.1 { spent[spent.count - 1].cost += cost }
        else { spent.append((now, cost)) }
    }
}
