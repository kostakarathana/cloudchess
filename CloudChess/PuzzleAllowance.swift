import Foundation

/// Free play: eight delivered puzzles per rolling hour, per device. Every puzzle
/// that starts counts once, however it ends (solved, failed or skipped). Session
/// IDs make delivery retry/relaunch idempotent; moving the wall clock backwards
/// never refills anything. The ninth puzzle still loads, locked under the
/// Premium card until a free slot returns.
struct HourlyAllowance: Codable, Equatable {
    struct Entry: Codable, Equatable { let session: String; let date: Date }
    static let limit = 8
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
        let dates = live(at: date)
        return dates[dates.count - Self.limit].addingTimeInterval(Self.interval)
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

/// The Lifetime plan's free trial: a free "14-day Trial" non-consumable
/// (App Review Guideline 3.1.1). It never charges or renews; when it ends
/// the player is back on the free hourly puzzles unless they buy.
enum LifetimeTrial {
    static let days = 14
    static let length: TimeInterval = Double(days) * 24 * 3600
    static func ends(started: Date) -> Date { started.addingTimeInterval(length) }
    /// Active until 14 days after it started. `now` is clamped by the caller
    /// to the latest time this device has seen, so a clock moved back cannot
    /// extend it (a clock behind Apple's purchase date never denies it).
    static func active(started: Date, at now: Date) -> Bool { now < ends(started: started) }
}

/// "m:ss" countdown to the next free puzzle (an hour at most).
enum CountdownText {
    static func string(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds.rounded(.up)))
        let h = total / 3600, m = (total % 3600) / 60, s = total % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%d:%02d", m, s)
    }
    /// "14 minutes 59 seconds" for VoiceOver.
    static func spoken(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds.rounded(.up)))
        let m = total / 60, s = total % 60
        func unit(_ n: Int, _ word: String) -> String { "\(n) \(word)\(n == 1 ? "" : "s")" }
        if m == 0 { return unit(s, "second") }
        return s == 0 ? unit(m, "minute") : unit(m, "minute") + " " + unit(s, "second")
    }
}
