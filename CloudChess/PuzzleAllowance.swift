import Foundation

/// Free play: ten delivered puzzles per rolling hour, per device. Every puzzle
/// that starts counts once, however it ends (solved, failed or skipped). Session
/// IDs make delivery retry/relaunch idempotent; moving the wall clock backwards
/// never refills anything.
struct HourlyAllowance: Codable, Equatable {
    struct Entry: Codable, Equatable { let session: String; let date: Date }
    static let limit = 10
    static let interval: TimeInterval = 3600
    /// The refill notification fires once this many puzzles are free again.
    static let notifyAt = 8
    private(set) var entries: [Entry] = []
    private(set) var latestDate: Date = .distantPast

    private func clamp(_ date: Date) -> Date { max(date, latestDate) }
    /// Dates of the puzzles still inside the window at `date`, oldest first.
    private func live(at date: Date) -> [Date] {
        let now = clamp(date)
        return entries.map(\.date).filter { now.timeIntervalSince($0) < Self.interval }.sorted()
    }
    func remaining(at date: Date) -> Int { max(0, Self.limit - live(at: date).count) }
    /// When the next puzzle frees up, or nil while one is available.
    func nextAvailable(at date: Date) -> Date? {
        guard remaining(at: date) == 0 else { return nil }
        return live(at: date).first?.addingTimeInterval(Self.interval)
    }
    /// When at least `count` puzzles are available, or nil if they already are.
    func available(_ count: Int, after date: Date) -> Date? {
        let dates = live(at: date)
        let allowedInWindow = Self.limit - count
        guard dates.count > allowedInWindow, allowedInWindow >= 0 else { return nil }
        return dates[dates.count - allowedInWindow - 1].addingTimeInterval(Self.interval)
    }
    func admitted(_ session: String) -> Bool { entries.contains { $0.session == session } }
    @discardableResult mutating func admit(session: String, unlimited: Bool, at date: Date) -> Bool {
        let now = clamp(date)
        latestDate = now
        entries.removeAll { now.timeIntervalSince($0.date) >= Self.interval }
        if entries.contains(where: { $0.session == session }) { return true }
        if unlimited { return true }
        guard remaining(at: now) > 0 else { return false }
        entries.append(Entry(session: session, date: now))
        return true
    }
}

/// Advertised yearly saving against twelve monthly payments, rounded down so
/// the yearly plan is never described as cheaper than it is.
enum PlanPricing {
    static func savingsPercent(monthly: Decimal, annual: Decimal) -> Int? {
        guard monthly > 0, annual > 0 else { return nil }
        let saving = 1 - NSDecimalNumber(decimal: annual).doubleValue / NSDecimalNumber(decimal: monthly * 12).doubleValue
        let percent = Int((saving * 100 + 1e-9).rounded(.down))
        return percent > 0 ? percent : nil
    }
}

/// A solved deal puzzle: half price on either plan for the first year, through
/// the deal plans' introductory offers. Claimable for a week after winning.
struct PuzzleDeal: Codable, Equatable {
    static let claimWindow: TimeInterval = 7 * 24 * 3600
    var won: Date
    var session: String
    var expires: Date { won.addingTimeInterval(Self.claimWindow) }
    func active(at date: Date) -> Bool { date >= won && date < expires }
}
