// swiftc -O -parse-as-library CloudChess/PuzzleAllowance.swift scripts/test_hourly_allowance.swift -o /tmp/test_hourly_allowance && /tmp/test_hourly_allowance
// The free-play ledger: 8 puzzles per rolling hour, idempotent per session,
// wall-clock rollback never refills, the ninth waits for the first slot, the
// 8-puzzle refill time, the Lifetime trial window and the countdown text.
import Foundation

@main struct HourlyAllowanceTests {
    static var checks = 0, failures: [String] = []
    static func expect(_ condition: Bool, _ message: String) { checks += 1; if !condition { failures.append(message) } }
    static func main() {
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        var a = HourlyAllowance()
        expect(HourlyAllowance.limit == 8, "eight free puzzles per hour")
        expect(a.remaining(at: t0) == 8, "fresh ledger has 8")
        expect(a.nextAvailable(at: t0) == nil, "nothing to wait for")
        for n in 0..<8 { expect(a.admit(session: "s\(n)", unlimited: false, at: t0.addingTimeInterval(Double(n) * 60)), "admit \(n)") }
        let t8 = t0.addingTimeInterval(480)
        expect(a.remaining(at: t8) == 0, "eight used")
        expect(!a.admit(session: "s8", unlimited: false, at: t8), "ninth refused within the hour")
        expect(!a.admitted("s8"), "a refused ninth is not recorded")
        expect(a.admit(session: "s3", unlimited: false, at: t8), "resuming an admitted session is free")
        expect(a.admit(session: "paid", unlimited: true, at: t8), "Premium is never limited")
        expect(a.remaining(at: t8) == 0, "Premium admission is not recorded")
        expect(a.nextAvailable(at: t8) == t0.addingTimeInterval(3600), "the ninth waits for the first puzzle's anniversary")
        expect(a.available(8, after: t8) == t0.addingTimeInterval(7 * 60 + 3600), "all 8 free at the 8th puzzle's anniversary")
        expect(a.available(1, after: t8) == t0.addingTimeInterval(3600), "1 free at the first puzzle's anniversary")
        // The locked ninth is admitted as soon as the first slot returns.
        let firstBack = t0.addingTimeInterval(3600)
        expect(a.remaining(at: firstBack) == 1, "one back after an hour")
        var unlocked = a
        expect(unlocked.admit(session: "s8", unlimited: false, at: firstBack), "the ninth starts when its slot returns")
        expect(unlocked.remaining(at: firstBack) == 0, "and uses that slot")
        expect(unlocked.nextAvailable(at: firstBack) == t0.addingTimeInterval(60 + 3600), "the next one follows the second puzzle")
        let later = t0.addingTimeInterval(3600 + 7 * 60)
        expect(a.remaining(at: later) == 8, "all eight back after the eighth anniversary")
        expect(a.available(8, after: later) == nil, "no wait once eight are free")
        // Clock moved backwards never refills.
        var b = a
        expect(b.admit(session: "late", unlimited: false, at: later), "admit after refill")
        expect(b.remaining(at: t0) == 7, "a rolled-back clock is clamped to the latest time (7 left)")
        // Rolling window: a puzzle started 59:59 ago still counts, 60:00 does not.
        var c = HourlyAllowance()
        c.admit(session: "x", unlimited: false, at: t0)
        expect(c.remaining(at: t0.addingTimeInterval(3599)) == 7, "still inside the hour")
        expect(c.remaining(at: t0.addingTimeInterval(3600)) == 8, "back after exactly an hour")
        // A ledger written under the old 10-per-hour limit still waits correctly.
        var legacy = HourlyAllowance()
        for n in 0..<8 { legacy.admit(session: "l\(n)", unlimited: false, at: t0.addingTimeInterval(Double(n))) }
        let data = try! JSONEncoder().encode(legacy), decoded = try! JSONDecoder().decode(HourlyAllowance.self, from: data)
        expect(decoded == legacy, "round trip")
        var json = try! JSONSerialization.jsonObject(with: data) as! [String: Any]
        var entries = json["entries"] as! [[String: Any]]
        for n in 8..<10 { entries.append(["session": "l\(n)", "date": t0.addingTimeInterval(Double(n)).timeIntervalSinceReferenceDate]) }
        json["entries"] = entries
        let ten = try! JSONDecoder().decode(HourlyAllowance.self, from: try! JSONSerialization.data(withJSONObject: json))
        expect(ten.remaining(at: t0.addingTimeInterval(20)) == 0, "ten recorded puzzles leave none")
        expect(ten.nextAvailable(at: t0.addingTimeInterval(20)) == t0.addingTimeInterval(2 + 3600), "a slot returns once only seven remain in the window")
        // Lifetime trial: 14 days from its start, never extended by a clock moved back.
        let started = t0
        expect(LifetimeTrial.days == 14, "two-week trial")
        expect(LifetimeTrial.active(started: started, at: started), "active at its start")
        expect(LifetimeTrial.active(started: started, at: started.addingTimeInterval(13 * 86400 + 86399)), "active on day 14")
        expect(!LifetimeTrial.active(started: started, at: started.addingTimeInterval(14 * 86400)), "over after 14 days")
        expect(LifetimeTrial.ends(started: started) == started.addingTimeInterval(1_209_600), "ends 1,209,600 s later")
        expect(LifetimeTrial.active(started: started, at: started.addingTimeInterval(-600)), "a clock behind Apple's date never denies it")
        // Countdown text.
        expect(CountdownText.string(899.2) == "15:00", "rounds up to whole seconds")
        expect(CountdownText.string(59) == "0:59", "under a minute")
        expect(CountdownText.string(3600) == "1:00:00", "a full hour")
        expect(CountdownText.string(-3) == "0:00", "never negative")
        expect(CountdownText.spoken(899) == "14 minutes 59 seconds", "spoken")
        expect(CountdownText.spoken(60) == "1 minute", "spoken minute")
        expect(CountdownText.spoken(1) == "1 second", "spoken second")
        print("hourly allowance: \(checks - failures.count)/\(checks) checks passed")
        for f in failures { print("FAIL: \(f)") }
        exit(failures.isEmpty ? 0 : 1)
    }
}
