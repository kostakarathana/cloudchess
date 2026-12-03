// swiftc -O -parse-as-library CloudChess/PuzzleAllowance.swift scripts/test_hourly_allowance.swift -o /tmp/test_hourly_allowance && /tmp/test_hourly_allowance
// The free-play ledger: 10 puzzles per rolling hour, idempotent per session,
// wall-clock rollback never refills, and the 8-puzzle refill time.
import Foundation

@main struct HourlyAllowanceTests {
    static var checks = 0, failures: [String] = []
    static func expect(_ condition: Bool, _ message: String) { checks += 1; if !condition { failures.append(message) } }
    static func main() {
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        var a = HourlyAllowance()
        expect(a.remaining(at: t0) == 10, "fresh ledger has 10")
        for n in 0..<10 { expect(a.admit(session: "s\(n)", unlimited: false, at: t0.addingTimeInterval(Double(n) * 60)), "admit \(n)") }
        let t10 = t0.addingTimeInterval(600)
        expect(a.remaining(at: t10) == 0, "ten used")
        expect(!a.admit(session: "s10", unlimited: false, at: t10), "eleventh refused within the hour")
        expect(a.admit(session: "s3", unlimited: false, at: t10), "resuming an admitted session is free")
        expect(a.admit(session: "paid", unlimited: true, at: t10), "Premium is never limited")
        expect(a.remaining(at: t10) == 0, "Premium admission is not recorded")
        expect(a.nextAvailable(at: t10) == t0.addingTimeInterval(3600), "first slot returns an hour after the first puzzle")
        // Eight available once only two puzzles remain inside the window: the 8th oldest + 1 h.
        expect(a.available(8, after: t10) == t0.addingTimeInterval(7 * 60 + 3600), "8 free at the 8th puzzle's anniversary")
        expect(a.available(1, after: t10) == t0.addingTimeInterval(3600), "1 free at the first puzzle's anniversary")
        let later = t0.addingTimeInterval(3600 + 7 * 60)
        expect(a.remaining(at: later) == 8, "eight back after the eighth anniversary")
        expect(a.available(8, after: later) == nil, "no wait once eight are free")
        // Clock moved backwards never refills.
        var b = a
        expect(b.admit(session: "late", unlimited: false, at: later), "admit after refill")
        expect(b.remaining(at: t0) == 7, "a rolled-back clock is clamped to the latest time (7 left)")
        // Rolling window: a puzzle started 59:59 ago still counts, 60:00 does not.
        var c = HourlyAllowance()
        c.admit(session: "x", unlimited: false, at: t0)
        expect(c.remaining(at: t0.addingTimeInterval(3599)) == 9, "still inside the hour")
        expect(c.remaining(at: t0.addingTimeInterval(3600)) == 10, "back after exactly an hour")
        // Codable round trip keeps entries.
        let data = try! JSONEncoder().encode(a), decoded = try! JSONDecoder().decode(HourlyAllowance.self, from: data)
        expect(decoded == a, "round trip")
        // Deal window.
        let deal = PuzzleDeal(won: t0, session: "d")
        expect(deal.active(at: t0.addingTimeInterval(6 * 86400)), "deal open for a week")
        expect(!deal.active(at: t0.addingTimeInterval(7 * 86400)), "deal closes after 7 days")
        expect(!deal.active(at: t0.addingTimeInterval(-1)), "not before it was won")
        print("hourly allowance: \(checks - failures.count)/\(checks) checks passed")
        for f in failures { print("FAIL: \(f)") }
        exit(failures.isEmpty ? 0 : 1)
    }
}
