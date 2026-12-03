import SwiftUI
import StoreKit
import Security
import UserNotifications

/// Why the Premium card is open: from Settings, because the hourly free
/// puzzles ran out, or right after a solved deal puzzle.
enum PremiumReason: String { case opened, runOut, dealWon }

@MainActor final class SubscriptionStore: ObservableObject {
    static let shared = SubscriptionStore()
    static let monthlyID = "com.maroon.CloudChess.unlimited.monthly"
    static let annualID = "com.maroon.CloudChess.unlimited.annual"
    /// Puzzle-deal plans: same subscription group, same prices, with a 50%-off
    /// first-year introductory offer. Offered only after a solved deal puzzle.
    static let dealMonthlyID = "com.maroon.CloudChess.deal.monthly"
    static let dealAnnualID = "com.maroon.CloudChess.deal.annual"
    static let productIDs: Set<String> = [monthlyID, annualID, dealMonthlyID, dealAnnualID]
    static let yearlyIDs: Set<String> = [annualID, dealAnnualID]
    static let refillNotification = "cloudchess.refill"
    @Published private(set) var products: [String: Product] = [:]
    @Published private(set) var unlimited = false
    @Published private(set) var checking = true
    @Published private(set) var purchasing = false
    @Published private(set) var loadingProduct = false
    @Published private(set) var message: String?
    /// Apple decides intro-offer eligibility per subscription group: the free
    /// trials and the deal's first-year discount share it.
    @Published private(set) var trialEligible = true
    @Published private(set) var allowance = HourlyAllowance()
    @Published private(set) var storageReady = false
    /// A solved deal puzzle's claimable 50%-off offer.
    @Published private(set) var deal: PuzzleDeal?
    /// Diagnostic: when the "8 more puzzles" notification is scheduled.
    @Published private(set) var refillScheduled: Date?
    /// The active plan's next renewal (or its end, once canceled) for the Premium card.
    struct Renewal: Equatable { var yearly: Bool; var date: Date; var renews: Bool; var trial: Bool }
    @Published private(set) var renewal: Renewal?
    private var defaults: UserDefaults { testDefaults ?? .standard }
    private var updates: Task<Void, Never>?
    private var expiry: Task<Void, Never>?
    private var startup: Task<Void, Never>?
    private var entitlementRevision = 0
    private let clockDate = Date()
    private let clockUptime = ProcessInfo.processInfo.systemUptime
    private let service = "com.maroon.CloudChess.hourly-allowance.v1"
    private var testDefaults: UserDefaults?
    private(set) var bypassAllowance = false
    /// UI tests never raise the system notification prompt unless asked to.
    private var notificationsEnabled = true

    private init() {
        #if DEBUG
        let arguments = ProcessInfo.processInfo.arguments
        if arguments.contains("--uitesting") {
            testDefaults = UserDefaults(suiteName: "com.maroon.CloudChess.subscription-tests")
            bypassAllowance = !arguments.contains("--monetization-testing")
            notificationsEnabled = arguments.contains("--notification-testing")
            if !arguments.contains("--preserve-allowance") {
                for key in [service, "cloudchess.puzzleDeal", "cloudchess.refillArmed"] { testDefaults?.removeObject(forKey: key) }
            }
        }
        #endif
        do {
            if let data = try readLedger() { allowance = try JSONDecoder().decode(HourlyAllowance.self, from: data) }
            storageReady = true
        } catch { message = "Your free puzzles couldn’t be loaded. Please try again." }
        if let data = defaults.data(forKey: "cloudchess.puzzleDeal"), let saved = try? JSONDecoder().decode(PuzzleDeal.self, from: data) { deal = saved }
        #if DEBUG
        if testDefaults != nil {
            // --allowance-used=N: N puzzles already played this hour (aged by
            // --allowance-age=<seconds>, so a refill can be minutes away).
            let age = arguments.first(where: { $0.hasPrefix("--allowance-age=") }).flatMap { Double($0.dropFirst(16)) } ?? 0
            if let used = arguments.first(where: { $0.hasPrefix("--allowance-used=") }).flatMap({ Int($0.dropFirst(17)) }) {
                allowance = HourlyAllowance()
                for n in 0..<min(used, HourlyAllowance.limit) { allowance.admit(session: "fixture-\(n)", unlimited: false, at: now.addingTimeInterval(-age + Double(n))) }
                try? persist(allowance)
            }
            if arguments.contains("--deal-won") { deal = PuzzleDeal(won: now, session: "fixture"); saveDeal() }
        }
        #endif
        updates = Task { [weak self] in
            for await result in Transaction.updates {
                guard !Task.isCancelled else { return }
                guard case .verified(let transaction) = result,
                      Self.productIDs.contains(transaction.productID) else { continue }
                await self?.refreshEntitlements()
                await transaction.finish()
            }
        }
    }
    // Monotonic within a process; cross-device/reinstall quotas require an account/server.
    var now: Date { max(Date(), clockDate.addingTimeInterval(max(0, ProcessInfo.processInfo.systemUptime-clockUptime))) }
    var monthly: Product? { products[Self.monthlyID] }
    var annual: Product? { products[Self.annualID] }
    var remaining: Int { allowance.remaining(at: now) }
    var nextAvailable: Date? { allowance.nextAvailable(at: now) }
    /// Free puzzles are used up for this hour (Premium and UI tests never are).
    var exhausted: Bool { !bypassAllowance && !unlimited && allowance.remaining(at: now) == 0 }
    var canStartPuzzle: Bool { !checking && storageReady && !exhausted }
    /// Rounded down so the yearly plan is never advertised as cheaper than it is.
    var annualSavingsPercent: Int? {
        guard let monthly, let annual else { return nil }
        return PlanPricing.savingsPercent(monthly: monthly.price, annual: annual.price)
    }
    func freeTrial(_ product: Product?) -> Product.SubscriptionPeriod? {
        guard trialEligible, let offer = product?.subscription?.introductoryOffer, offer.paymentMode == .freeTrial else { return nil }
        return offer.period
    }
    private var preview: Bool {
        #if DEBUG
        return ProcessInfo.processInfo.arguments.contains("--premium-preview")
        #else
        return false
        #endif
    }
    /// The won deal, while it can still be claimed by a free player.
    var dealActive: Bool { !unlimited && (deal?.active(at: now) ?? false) }
    /// Deal puzzles are scheduled only when solving one could actually be
    /// redeemed: a free, intro-eligible player, deal plans on sale, none pending.
    var dealOfferAvailable: Bool {
        guard !unlimited, !dealActive else { return false }
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--deal-eligible") { return true }
        #endif
        return trialEligible && !dealOptions.isEmpty
    }
    func winDeal(session: String) {
        guard !unlimited, deal?.session != session else { return }
        deal = PuzzleDeal(won: now, session: session); saveDeal()
    }
    private func saveDeal() { if let deal, let data = try? JSONEncoder().encode(deal) { defaults.set(data, forKey: "cloudchess.puzzleDeal") } }
    /// What the Premium card shows for each plan, yearly first.
    struct PlanOption: Identifiable, Equatable {
        let id: String, price: String, yearly: Bool
        let trialLength: String?, trialDuration: String?
        /// Deal plans: the discounted price per period and how many periods it lasts.
        var dealPrice: String? = nil
        var dealPeriods = 0
    }
    var planOptions: [PlanOption] {
        if dealActive { return dealOptions }
        // App Review screenshot fixture: the simulator's StoreKit test catalog cannot be relied on.
        if preview {
            return [PlanOption(id: Self.annualID, price: "$59.99", yearly: true, trialLength: "1-month", trialDuration: "1 month"),
                    PlanOption(id: Self.monthlyID, price: "$7.99", yearly: false, trialLength: "7-day", trialDuration: "7 days")]
        }
        return [annual, monthly].compactMap { $0 }.map { product in
            let trial = freeTrial(product)
            return PlanOption(id: product.id, price: product.displayPrice, yearly: product.id == Self.annualID, trialLength: trial?.trialLength, trialDuration: trial?.trialDuration)
        }
    }
    /// The deal plans' first-year (50%-off) introductory offers, when eligible.
    var dealOptions: [PlanOption] {
        if preview {
            return [PlanOption(id: Self.dealAnnualID, price: "$59.99", yearly: true, trialLength: nil, trialDuration: nil, dealPrice: "$29.99", dealPeriods: 1),
                    PlanOption(id: Self.dealMonthlyID, price: "$7.99", yearly: false, trialLength: nil, trialDuration: nil, dealPrice: "$3.99", dealPeriods: 12)]
        }
        guard trialEligible else { return [] }
        return [products[Self.dealAnnualID], products[Self.dealMonthlyID]].compactMap { $0 }.compactMap { product in
            guard let offer = product.subscription?.introductoryOffer, offer.paymentMode != .freeTrial else { return nil }
            return PlanOption(id: product.id, price: product.displayPrice, yearly: product.id == Self.dealAnnualID, trialLength: nil, trialDuration: nil, dealPrice: offer.displayPrice, dealPeriods: offer.periodCount)
        }
    }
    var savingsBadge: Int? {
        if preview { return PlanPricing.savingsPercent(monthly: Decimal(string: "7.99")!, annual: Decimal(string: "59.99")!) }
        return annualSavingsPercent
    }
    func purchase(planID: String) async {
        guard let product = products[planID] else { return }
        await purchase(product)
    }

    func start() async {
        if startup != nil { while checking { do { try await Task.sleep(for: .milliseconds(30)) } catch { return } }; return }
        let task = Task {
            // StoreKit reconciliation must not strand the free game on launch.
            // Remain free (never assume paid access) if the system is slow.
            let deadline = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
                self?.checking = false
            }
            await refreshEntitlements(); deadline.cancel()
        }
        startup = task
        Task { await loadProducts() }
        while checking { do { try await Task.sleep(for: .milliseconds(30)) } catch { return } }
    }
    func refreshEntitlements() async {
        entitlementRevision += 1
        let revision = entitlementRevision
        var active = false
        var nextCheck: Date?
        var current: StoreKit.Transaction?
        for await result in Transaction.currentEntitlements {
            guard case .verified(let transaction) = result,
                  Self.productIDs.contains(transaction.productID),
                  transaction.revocationDate == nil, !transaction.isUpgraded else { continue }
            // currentEntitlements includes subscribed and billing-grace-period access.
            active = true
            if let end = transaction.expirationDate, end > now { nextCheck = min(nextCheck ?? end, end) }
            if (transaction.expirationDate ?? .distantPast) >= (current?.expirationDate ?? .distantPast) { current = transaction }
        }
        guard revision == entitlementRevision else { return }
        let summary = await Self.renewal(for: current)
        guard revision == entitlementRevision else { return }
        renewal = active ? summary : nil
        #if DEBUG
        // Premium card fixture (the simulator's StoreKit test session is unreliable):
        // --premium-renewal=<yearly|monthly>-<renews|ends|trial>
        if ProcessInfo.processInfo.arguments.contains("--uitesting"),
           let fixture = ProcessInfo.processInfo.arguments.first(where: { $0.hasPrefix("--premium-renewal=") })?.dropFirst(18).split(separator: "-"), fixture.count == 2 {
            active = true
            renewal = Renewal(yearly: fixture[0] == "yearly", date: Date(timeIntervalSince1970: 1_825_401_600), renews: fixture[1] != "ends", trial: fixture[1] == "trial")
        }
        #endif
        unlimited = active; checking = false
        if active { message = nil; refreshRefillReminder() }
        if let group = products.values.first?.subscription?.subscriptionGroupID {
            trialEligible = await Product.SubscriptionInfo.isEligibleForIntroOffer(for: group)
        }
        expiry?.cancel()
        // Reconcile on expiry, foreground, transaction updates, and once a minute
        // while active (including a grace period whose transaction date has passed).
        let delay = min(60, max(1, nextCheck?.timeIntervalSince(now) ?? 60))
        expiry = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            await self?.refreshEntitlements()
        }
    }
    /// Renewal details from StoreKit: the auto-renew preference (a pending plan
    /// change), its renewal date and whether it will renew at all.
    private static func renewal(for transaction: StoreKit.Transaction?) async -> Renewal? {
        guard let transaction, let end = transaction.expirationDate else { return nil }
        var renews = true, date = end, plan = transaction.productID
        if let status = await transaction.subscriptionStatus, case .verified(let info) = status.renewalInfo {
            renews = info.willAutoRenew
            if let preferred = info.autoRenewPreference, productIDs.contains(preferred) { plan = preferred }
            if let next = info.renewalDate { date = next }
        }
        let trial: Bool
        if #available(iOS 17.2, *) { trial = transaction.offer?.type == .introductory && transaction.offer?.paymentMode == .freeTrial }
        else { trial = transaction.offerType == .introductory && !productIDs.subtracting([monthlyID, annualID]).contains(transaction.productID) }
        return Renewal(yearly: yearlyIDs.contains(plan), date: date, renews: renews, trial: trial)
    }
    func loadProducts() async {
        guard !loadingProduct else { return }
        loadingProduct = true; message = nil
        defer { loadingProduct = false }
        do {
            var found: [String: Product] = [:]
            for product in try await Product.products(for: Self.productIDs) where product.type == .autoRenewable {
                guard let period = product.subscription?.subscriptionPeriod, period.value == 1 else { continue }
                let yearly = Self.yearlyIDs.contains(product.id)
                if period.unit == (yearly ? .year : .month) { found[product.id] = product }
            }
            products = found
            if let group = found.values.first?.subscription?.subscriptionGroupID {
                trialEligible = await Product.SubscriptionInfo.isEligibleForIntroOffer(for: group)
            }
            if found[Self.monthlyID] == nil && found[Self.annualID] == nil { message = "Subscriptions aren’t available right now. Please try again later." }
        } catch { message = "The App Store couldn’t be reached. Check your connection and try again." }
    }
    func purchase(_ product: Product) async {
        guard !purchasing else { return }
        purchasing = true; message = nil
        defer { purchasing = false }
        do {
            switch try await product.purchase() {
            case .success(let result):
                guard case .verified(let transaction) = result, Self.productIDs.contains(transaction.productID) else {
                    message = "Apple couldn’t verify this purchase. Try Restore purchases."; return
                }
                await refreshEntitlements()
                await transaction.finish()
                if !unlimited { message = "Your purchase is being confirmed. Please try Restore purchases shortly." }
            case .pending: message = "Waiting for Apple’s approval. Premium will unlock automatically when approved."
            case .userCancelled: break
            @unknown default: message = "The purchase wasn’t completed. Please try again."
            }
        } catch { message = "The purchase wasn’t completed. Please try again or restore your purchases." }
    }
    func restore() async {
        guard !purchasing else { return }
        purchasing = true; message = nil
        defer { purchasing = false }
        do {
            try await AppStore.sync()
            await refreshEntitlements()
            if !unlimited { message = "No active subscription was found for this Apple Account." }
        } catch { message = "Purchases couldn’t be restored. Please try again." }
    }
    func retry() async {
        do {
            if let data = try readLedger() { allowance = try JSONDecoder().decode(HourlyAllowance.self, from: data) }
            storageReady = true; message = nil
        } catch { storageReady = false; message = "Your free puzzles couldn’t be loaded. Please try again." }
        await refreshEntitlements(); await loadProducts()
    }
    private var ledgerWrite: Task<Void, Error>?
    /// Ledger writes are serialized; the Keychain write runs on a utility queue
    /// so securityd IPC never sits on the main actor during a handoff. The
    /// ledger only changes after that write succeeds (never grant on storage
    /// failure), and admission stays idempotent per session ID.
    private func update(_ change: @escaping (inout HourlyAllowance) throws -> Void) async throws {
        let previous = ledgerWrite
        let task = Task<Void, Error> { [self] in
            _ = try? await previous?.value
            guard storageReady else { throw AccessError.storage }
            var next = allowance
            try change(&next)
            let data = try JSONEncoder().encode(next)
            let key = self.key, defaults = testDefaults, service = self.service
            try await Task.detached(priority: .utility) { try Self.writeLedger(data, key: key, defaults: defaults, service: service) }.value
            allowance = next
        }
        ledgerWrite = task
        defer { if ledgerWrite == task { ledgerWrite = nil } }
        try await task.value
    }
    func admit(session: String) async throws {
        let paid = unlimited || bypassAllowance, at = now
        if allowance.admitted(session) || paid { return }
        try await update { ledger in
            guard ledger.admit(session: session, unlimited: false, at: at) else { throw AccessError.exhausted }
        }
        if allowance.remaining(at: now) == 0 { refillArmed = true }
        refreshRefillReminder()
    }

    // MARK: Refill notification
    /// Armed when the free puzzles run out; once eight are free again the
    /// player gets one local notification. Rescheduled whenever puzzles are
    /// used, cancelled by Premium. Permission is asked when the player chooses
    /// to wait (closing the run-out card), never at launch.
    private var refillArmed: Bool {
        get { defaults.bool(forKey: "cloudchess.refillArmed") }
        set { defaults.set(newValue, forKey: "cloudchess.refillArmed") }
    }
    func requestRefillReminder() async {
        guard !unlimited, notificationsEnabled else { return }
        refillArmed = true
        let center = UNUserNotificationCenter.current()
        if await center.notificationSettings().authorizationStatus == .notDetermined {
            _ = try? await center.requestAuthorization(options: [.alert, .sound])
        }
        refreshRefillReminder()
    }
    func refreshRefillReminder() {
        guard notificationsEnabled else { return }
        let center = UNUserNotificationCenter.current()
        let at = now
        guard refillArmed, !unlimited, let date = allowance.available(HourlyAllowance.notifyAt, after: at) else {
            center.removePendingNotificationRequests(withIdentifiers: [Self.refillNotification])
            if unlimited || allowance.available(HourlyAllowance.notifyAt, after: at) == nil { refillArmed = false }
            refillScheduled = nil
            return
        }
        let content = UNMutableNotificationContent()
        content.title = "8 more puzzles are ready"
        content.body = "Your free puzzles have refilled. Come back and keep solving!"
        content.sound = .default
        let trigger = UNTimeIntervalNotificationTrigger(timeInterval: max(1, date.timeIntervalSince(at)), repeats: false)
        center.add(UNNotificationRequest(identifier: Self.refillNotification, content: content, trigger: trigger))
        refillScheduled = date
    }

    enum AccessError: Error { case exhausted, storage }
    private var key: [String: Any] { [kSecClass as String:kSecClassGenericPassword, kSecAttrService as String:service, kSecAttrAccount as String:"allowance"] }
    private func readLedger() throws -> Data? {
        if let testDefaults { return testDefaults.data(forKey: service) }
        var query = key; query[kSecReturnData as String] = true; query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data else { throw AccessError.storage }
        return data
    }
    private func persist(_ ledger: HourlyAllowance) throws {
        try Self.writeLedger(try JSONEncoder().encode(ledger), key: key, defaults: testDefaults, service: service)
    }
    nonisolated private static func writeLedger(_ data: Data, key: [String: Any], defaults: UserDefaults?, service: String) throws {
        if let defaults { defaults.set(data, forKey: service); return }
        let status = SecItemUpdate(key as CFDictionary, [kSecValueData as String:data] as CFDictionary)
        if status == errSecItemNotFound {
            var item = key; item[kSecValueData as String] = data
            item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            guard SecItemAdd(item as CFDictionary, nil) == errSecSuccess else { throw AccessError.storage }
        } else if status != errSecSuccess { throw AccessError.storage }
    }
}

extension Product.SubscriptionPeriod {
    /// "7-day" / "1-month" style lengths for trial disclosures.
    var trialLength: String {
        switch unit {
        case .day: return "\(value)-day"
        case .week: return value == 1 ? "7-day" : "\(value)-week"
        case .month: return "\(value)-month"
        case .year: return "\(value)-year"
        @unknown default: return "\(value)-period"
        }
    }
    /// "7 days" / "1 month" for the renewal disclosure.
    var trialDuration: String {
        func plural(_ n: Int, _ word: String) -> String { "\(n) \(word)\(n == 1 ? "" : "s")" }
        switch unit {
        case .day: return plural(value, "day")
        case .week: return value == 1 ? "7 days" : plural(value, "week")
        case .month: return plural(value, "month")
        case .year: return plural(value, "year")
        @unknown default: return plural(value, "period")
        }
    }
}

struct UnlimitedPuzzlePanel: View {
    @ObservedObject var store: SubscriptionStore
    var reason: PremiumReason = .opened
    let close: () -> Void
    @State private var manage = false
    @State private var choice = SubscriptionStore.annualID
    @Environment(\.dynamicTypeSize) private var textSize
    private let ink = Color(rgb:0x192E49)
    private let dealColor = Color(rgb:0xD9622B)
    private var selected: SubscriptionStore.PlanOption? {
        store.planOptions.first { $0.id == choice } ?? store.planOptions.first { $0.yearly } ?? store.planOptions.first
    }
    private var title: String { reason == .dealWon && store.dealActive ? "You unlocked 50% off!" : "CloudChess Premium" }

    var body: some View {
        CloudPopup(title: title, symbol: reason == .dealWon && store.dealActive ? "tag.fill" : "cloud.fill", dismiss: close) {
            VStack(alignment: .leading, spacing: 12) {
                if reason == .runOut && !store.unlimited { runOutBanner }
                if store.dealActive {
                    dealBanner
                } else if !store.unlimited, reason != .runOut, let trials = trialSummary {
                    banner(symbol: "gift.fill", title: "Try Premium free", text: trials, color: Color(rgb: 0x2E8B57))
                        .accessibilityIdentifier("subscription-trial-banner")
                }
                if reason == .runOut && store.dealActive && !store.unlimited {
                    // Two banners already explain the offer; keep both plans above the fold.
                } else if store.unlimited || textSize.isAccessibilitySize {
                    benefit("infinity", "Unlimited puzzles")
                    benefit("clock.badge.checkmark", "No hourly limit")
                    benefit("heart.fill", "Support CloudChess")
                } else {
                    // Compact tiles leave room for both plans without scrolling.
                    HStack(spacing: 8) {
                        tile("infinity", "Unlimited puzzles"); tile("clock.badge.checkmark", "No hourly limit"); tile("heart.fill", "Support CloudChess")
                    }
                }
                if store.unlimited {
                    Label("Premium is active", systemImage: "checkmark.seal.fill")
                        .font(.headline).padding(.top, 6).accessibilityIdentifier("subscription-active")
                    if let renewal = store.renewal {
                        Text(Self.renewalText(renewal)).font(.subheadline).foregroundStyle(ink.opacity(0.75))
                            .fixedSize(horizontal: false, vertical: true).accessibilityIdentifier("subscription-renewal")
                    }
                } else if store.planOptions.isEmpty {
                    Group {
                        if store.loadingProduct { ProgressView().accessibilityLabel("Loading subscription prices") }
                        else { Text("Unavailable").font(.subheadline) }
                    }.frame(maxWidth: .infinity, minHeight: 80)
                } else {
                    VStack(spacing: 10) {
                        ForEach(store.planOptions) { option in
                            plan(option, badge: option.dealPrice != nil ? "50% off" : (option.yearly ? store.savingsBadge.map { "Save \($0)%" } : nil))
                        }
                    }.padding(.top, 6)
                }
                if let message = store.message {
                    Text(message).font(.footnote).foregroundStyle(.secondary)
                        .padding(.top, 4).dynamicTypeSize(...DynamicTypeSize.xxxLarge).accessibilityIdentifier("subscription-message")
                }
            }
        } actions: {
            VStack(spacing: 6) {
                if store.unlimited {
                    Button(action: close) { Text("Continue").frame(maxWidth: .infinity) }
                        .buttonStyle(CloudActionStyle()).accessibilityIdentifier("subscription-continue")
                } else {
                    Button { if let selected { Task { await store.purchase(planID: selected.id) } } } label: {
                        HStack(spacing: 8) {
                            if store.purchasing { ProgressView().tint(.white) }
                            Text(selected?.dealPrice != nil ? "Claim 50% off" : (selected?.trialLength == nil ? "Subscribe" : "Start free trial"))
                        }.frame(maxWidth: .infinity)
                    }.buttonStyle(CloudActionStyle())
                        .disabled(store.purchasing || selected == nil || store.checking)
                        .accessibilityIdentifier("subscription-buy")
                    if let selected { Text(terms(selected)).font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true).accessibilityIdentifier("subscription-terms") }
                }
                HStack(spacing: 16) {
                    Link("Privacy", destination: URL(string: "https://kostakarathana.github.io/cloudchess-support/privacy.html")!)
                    Link("Terms", destination: URL(string: "https://www.apple.com/legal/internet-services/itunes/dev/stdeula/")!)
                    if store.unlimited {
                        Button("Manage") { manage = true }.accessibilityLabel("Manage subscription")
                    } else {
                        Button("Restore") { Task { await store.restore() } }
                            .disabled(store.purchasing).accessibilityLabel("Restore purchases")
                            .accessibilityIdentifier("subscription-restore")
                    }
                }.font(.footnote).buttonStyle(CloudPressStyle()).frame(minHeight: 44)
                if reason != .opened && !store.unlimited {
                    Button(reason == .runOut && !store.exhausted ? "Keep playing free" : "Not now", action: close)
                        .font(.footnote.weight(.semibold)).frame(minHeight: 44).accessibilityIdentifier("subscription-not-now")
                }
                if store.message != nil && !store.unlimited {
                    Button("Try again") { Task { await store.retry() } }
                        .font(.footnote).frame(minHeight: 44).disabled(store.purchasing)
                        .accessibilityIdentifier("subscription-retry")
                }
            }.dynamicTypeSize(...DynamicTypeSize.xxxLarge)
        }.manageSubscriptionsSheet(isPresented: $manage)
        .task { await store.start(); if store.products.isEmpty { await store.loadProducts() } }
        .accessibilityIdentifier("subscription-panel")
    }
    /// "You've played your 10 free puzzles" with the live refill time.
    private var runOutBanner: some View {
        TimelineView(.periodic(from: .now, by: 1)) { _ in
            let next = store.nextAvailable
            banner(symbol: next == nil ? "checkmark.circle.fill" : "hourglass",
                   title: next == nil ? "Free puzzles are back" : "Free puzzles used up",
                   text: next.map { "\(HourlyAllowance.limit) free every hour. Next one at \($0.formatted(date: .omitted, time: .shortened))." } ?? "Keep playing free, or go unlimited.",
                   color: ink)
                .accessibilityIdentifier("subscription-runout-banner")
        }
    }
    private var dealBanner: some View {
        let ends = store.deal.map { $0.expires.formatted(.dateTime.month(.abbreviated).day()) } ?? ""
        return banner(symbol: "tag.fill", title: "50% off your first year",
                      text: reason == .dealWon ? "You solved it! Offer ends \(ends)." : "Your puzzle deal. Offer ends \(ends).",
                      color: dealColor)
            .accessibilityIdentifier("subscription-deal-banner")
    }
    private func banner(symbol: String, title: String, text: String, color: Color) -> some View {
        HStack(spacing: 10) {
            Image(systemName: symbol).font(.system(size: 20, weight: .semibold)).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.headline).fixedSize(horizontal: false, vertical: true)
                Text(text).font(.subheadline).fixedSize(horizontal: false, vertical: true)
            }
        }.foregroundStyle(.white).padding(14).frame(maxWidth: .infinity, alignment: .leading)
            .background(color, in: RoundedRectangle(cornerRadius: 18))
            .accessibilityElement(children: .combine)
            .dynamicTypeSize(...DynamicTypeSize.accessibility2)
    }
    /// "1 month free with yearly · 7 days free with monthly", from the eligible offers.
    private var trialSummary: String? {
        let parts = store.planOptions.compactMap { option in option.trialDuration.map { "\($0) free with \(option.yearly ? "yearly" : "monthly")" } }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
    static func renewalText(_ renewal: SubscriptionStore.Renewal) -> String {
        let plan = renewal.yearly ? "yearly" : "monthly", date = renewal.date.formatted(date: .long, time: .omitted)
        if !renewal.renews { return "Your \(plan) plan ends on \(date)." }
        if renewal.trial { return "Your free trial ends on \(date), then your \(plan) plan renews automatically." }
        return "Your \(plan) plan renews on \(date)."
    }
    private func tile(_ symbol: String, _ title: String) -> some View {
        VStack(spacing: 6) {
            Image(systemName: symbol).font(.system(size: 19, weight: .medium)).accessibilityHidden(true)
            Text(title).font(.caption.weight(.semibold)).multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
        }.frame(maxWidth: .infinity, minHeight: 64).padding(.vertical, 6).padding(.horizontal, 4)
            .background(.white.opacity(0.55), in: RoundedRectangle(cornerRadius: 14))
            .accessibilityElement(children: .combine)
    }
    private func benefit(_ symbol: String, _ title: String) -> some View {
        HStack(spacing: 12) {
            Image(systemName: symbol).font(.system(size: 18, weight: .medium)).frame(width: 26).accessibilityHidden(true)
            Text(title).font(.body.weight(.medium))
        }.dynamicTypeSize(...DynamicTypeSize.accessibility1)
    }
    private func plan(_ option: SubscriptionStore.PlanOption, badge: String?) -> some View {
        let picked = selected?.id == option.id, yearly = option.yearly
        return Button { choice = option.id } label: {
            HStack(alignment: .center, spacing: 12) {
                Image(systemName: picked ? "checkmark.circle.fill" : "circle").font(.system(size: 22)).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 8) {
                        Text(yearly ? "Yearly" : "Monthly").font(.headline)
                        if let badge {
                            Text(badge).font(.caption.weight(.bold)).foregroundStyle(.white)
                                .padding(.horizontal, 8).padding(.vertical, 3)
                                .background(option.dealPrice != nil ? dealColor : Color(rgb:0x2E8B57), in: Capsule()).accessibilityIdentifier("subscription-savings")
                        }
                    }
                    if let deal = option.dealPrice {
                        HStack(spacing: 6) {
                            Text("\(deal) / \(yearly ? "year" : "month")").font(.subheadline.weight(.semibold))
                            Text(option.price).font(.subheadline).strikethrough().foregroundStyle(ink.opacity(0.5))
                        }.accessibilityElement(children: .ignore)
                            .accessibilityLabel("\(deal) per \(yearly ? "year" : "month"), was \(option.price)")
                            .accessibilityIdentifier(yearly ? "subscription-annual-price" : "subscription-price")
                        Text(yearly ? "First year, then \(option.price) / year" : "For \(option.dealPeriods) months, then \(option.price) / month")
                            .font(.caption.weight(.semibold)).foregroundStyle(ink.opacity(0.7))
                    } else {
                        Text("\(option.price) / \(yearly ? "year" : "month")").font(.subheadline)
                            .accessibilityIdentifier(yearly ? "subscription-annual-price" : "subscription-price")
                        if let trial = option.trialLength {
                            Text("\(trial) free trial").font(.caption.weight(.semibold)).foregroundStyle(ink.opacity(0.7))
                        }
                    }
                }.fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }.padding(14).frame(maxWidth: .infinity, alignment: .leading)
                .background(picked ? Color(rgb:0xD6E7F6) : .white.opacity(0.55), in: RoundedRectangle(cornerRadius: 18))
                .overlay(RoundedRectangle(cornerRadius: 18).stroke(picked ? ink.opacity(0.45) : .white.opacity(0.8), lineWidth: picked ? 1.5 : 1))
                .contentShape(RoundedRectangle(cornerRadius: 18))
        }.buttonStyle(CloudPressStyle())
            .accessibilityAddTraits(picked ? .isSelected : [])
            .accessibilityIdentifier(yearly ? "subscription-plan-annual" : "subscription-plan-monthly")
    }
    private func terms(_ option: SubscriptionStore.PlanOption) -> String {
        let period = option.yearly ? "year" : "month"
        if let deal = option.dealPrice {
            return option.yearly
                ? "\(deal) for the first year, then \(option.price) per year. Auto-renews until canceled."
                : "\(deal) per month for \(option.dealPeriods) months, then \(option.price) per month. Auto-renews until canceled."
        }
        if let trial = option.trialDuration {
            return "Free for \(trial), then \(option.price) per \(period). Auto-renews until canceled."
        }
        return "\(option.price) per \(period). Auto-renews until canceled."
    }
}

/// Shown over the board before a deal puzzle: solve it for half-price Premium.
struct DealPuzzleIntro: View {
    let busy: Bool
    let begin: () -> Void
    private let dealColor = Color(rgb:0xD9622B)
    var body: some View {
        CloudPopup(title: "Deal puzzle", symbol: "tag.fill", dismiss: nil) {
            VStack(spacing: 14) {
                ZStack {
                    Circle().fill(dealColor.opacity(0.16)).frame(width: 86, height: 86)
                    VStack(spacing: 0) {
                        Text("50%").font(.system(size: 28, weight: .heavy, design: .rounded))
                        Text("OFF").font(.system(size: 13, weight: .heavy, design: .rounded))
                    }.foregroundStyle(dealColor)
                }.accessibilityHidden(true)
                Text("Solve this harder puzzle to unlock 50% off CloudChess Premium for a whole year.")
                    .font(.body.weight(.medium)).multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("deal-intro-message")
                Text("Monthly or yearly. You’ll have a week to claim it.")
                    .font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
            }.frame(maxWidth: .infinity)
        } actions: {
            Button(action: begin) { Label("Let’s go", systemImage: "arrow.right").frame(maxWidth: .infinity) }
                .buttonStyle(CloudActionStyle()).disabled(busy).accessibilityIdentifier("deal-intro-begin")
        }.accessibilityIdentifier("deal-intro")
    }
}
