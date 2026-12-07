import SwiftUI
import StoreKit
import Security
import UserNotifications

/// Why the Premium card is open: from Settings, over the locked ninth puzzle
/// of the hour, or once after the Lifetime trial ends.
enum PremiumReason: String { case opened, runOut, trialEnded }

/// Premium: Lifetime (a one-time purchase, with a free 2-week trial first) or
/// Monthly. Free players get eight puzzles per rolling hour.
@MainActor final class SubscriptionStore: ObservableObject {
    static let shared = SubscriptionStore()
    static let monthlyID = "com.maroon.CloudChess.unlimited.monthly"
    static let lifetimeID = "com.maroon.CloudChess.lifetime"
    /// The free "14-day Trial" non-consumable (Guideline 3.1.1): it never
    /// charges or renews.
    static let trialID = "com.maroon.CloudChess.trial.14day"
    /// Earlier plans, no longer sold: existing subscribers keep Premium until
    /// their subscription lapses.
    static let annualID = "com.maroon.CloudChess.unlimited.annual"
    static let legacyIDs: Set<String> = [annualID, "com.maroon.CloudChess.deal.monthly", "com.maroon.CloudChess.deal.annual"]
    static let yearlyIDs: Set<String> = [annualID, "com.maroon.CloudChess.deal.annual"]
    static let saleIDs: Set<String> = [monthlyID, lifetimeID, trialID]
    static let productIDs: Set<String> = saleIDs.union(legacyIDs)
    static let refillNotification = "cloudchess.refill"

    /// What currently gives this player unlimited puzzles.
    enum Access: Equatable { case free, trial(ends: Date), lifetime, subscription }
    @Published private(set) var access: Access = .free
    var unlimited: Bool { access != .free }
    var accessName: String {
        switch access { case .free: "free"; case .trial: "trial"; case .lifetime: "lifetime"; case .subscription: "subscription" }
    }
    @Published private(set) var products: [String: Product] = [:]
    @Published private(set) var checking = true
    @Published private(set) var purchasing = false
    @Published private(set) var loadingProduct = false
    @Published private(set) var message: String?
    /// The Lifetime trial was started on this Apple Account (running or over).
    @Published private(set) var trialUsed = false
    /// When the trial ended, while nothing else gives Premium.
    @Published private(set) var trialEnded: Date?
    /// Apple's eligibility for the Monthly plan's introductory offer, if any.
    @Published private(set) var introEligible = true
    @Published private(set) var allowance = HourlyAllowance()
    @Published private(set) var storageReady = false
    /// Diagnostic: when the "8 free puzzles" notification is scheduled.
    @Published private(set) var refillScheduled: Date?
    /// The active subscription's next renewal (or its end, once canceled).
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
                for key in [service, "cloudchess.refillArmed", "cloudchess.trialEndNoticed"] { testDefaults?.removeObject(forKey: key) }
            }
        }
        #endif
        do {
            if let data = try readLedger() { allowance = try JSONDecoder().decode(HourlyAllowance.self, from: data) }
            storageReady = true
        } catch { message = "Your free puzzles couldn’t be loaded. Please try again." }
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
    var remaining: Int { allowance.remaining(at: now) }
    var nextAvailable: Date? { allowance.nextAvailable(at: now) }
    /// Free puzzles are used up for this hour (Premium and UI tests never are).
    var exhausted: Bool { !bypassAllowance && !unlimited && (!storageReady || allowance.remaining(at: now) == 0) }

    // MARK: Plans
    private var preview: Bool {
        #if DEBUG
        return ProcessInfo.processInfo.arguments.contains("--premium-preview")
        #else
        return false
        #endif
    }
    /// What the Premium card shows for a plan.
    struct PlanOption: Identifiable, Equatable {
        enum Kind { case lifetime, monthly }
        let kind: Kind
        /// The product a purchase of this plan buys.
        let id: String
        let price: String
        /// Lifetime: the free 2-week trial can still be started.
        var trial = false
        /// Monthly: an eligible introductory free trial ("7 days"), if Apple offers one.
        var introDuration: String?
        var introLength: String?
    }
    var lifetimeOption: PlanOption? {
        let canTrial = trialAvailable
        if preview { return PlanOption(kind: .lifetime, id: canTrial ? Self.trialID : Self.lifetimeID, price: "$28.00", trial: canTrial) }
        guard let lifetime = products[Self.lifetimeID] else { return nil }
        return PlanOption(kind: .lifetime, id: canTrial ? Self.trialID : Self.lifetimeID, price: lifetime.displayPrice, trial: canTrial)
    }
    var monthlyOption: PlanOption? {
        if preview { return PlanOption(kind: .monthly, id: Self.monthlyID, price: "$2.99") }
        guard let monthly = products[Self.monthlyID] else { return nil }
        var option = PlanOption(kind: .monthly, id: Self.monthlyID, price: monthly.displayPrice)
        if introEligible, let offer = monthly.subscription?.introductoryOffer, offer.paymentMode == .freeTrial {
            option.introDuration = offer.period.trialDuration; option.introLength = offer.period.trialLength
        }
        return option
    }
    var planOptions: [PlanOption] { [lifetimeOption, monthlyOption].compactMap { $0 } }
    /// Lifetime's localized price, for keeping the trial for good.
    var lifetimePrice: String? { preview ? "$28.00" : products[Self.lifetimeID]?.displayPrice }
    /// The 2-week trial can be started: never used on this Apple Account, on
    /// sale, and the player has no Premium yet.
    var trialAvailable: Bool {
        guard !trialUsed, access == .free else { return false }
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--trial-used") { return false }
        #endif
        return preview || (products[Self.trialID] != nil && products[Self.lifetimeID] != nil)
    }
    /// The trial ended and the player has not been told on the board yet.
    var trialEndNoticePending: Bool { access == .free && trialEnded != nil && !defaults.bool(forKey: "cloudchess.trialEndNoticed") }
    func noteTrialEndShown() { defaults.set(true, forKey: "cloudchess.trialEndNoticed") }
    func purchase(planID: String) async {
        #if DEBUG
        if simulatesPurchases { await simulatePurchase(planID); return }
        #endif
        guard let product = products[planID] else { return }
        await purchase(product)
    }
    #if DEBUG
    /// DEBUG-only demo of the purchase flow (`--premium-preview --simulate-purchases`):
    /// iOS 26.5's SKTestSession cannot load a StoreKit configuration (SKInternalErrorDomain 3),
    /// so UI tests and approval recordings simulate the result Apple's sheet would return.
    private var simulatesPurchases: Bool { preview && ProcessInfo.processInfo.arguments.contains("--simulate-purchases") }
    private var simulatedAccess: Access?
    private func simulatePurchase(_ planID: String) async {
        guard !purchasing else { return }
        purchasing = true; message = nil
        try? await Task.sleep(for: .milliseconds(600))
        switch planID {
        case Self.trialID: simulatedAccess = .trial(ends: now.addingTimeInterval(LifetimeTrial.length))
        case Self.lifetimeID: simulatedAccess = .lifetime
        default: simulatedAccess = .subscription
        }
        purchasing = false
        await refreshEntitlements()
    }
    #endif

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
        var lifetime = false, subscribed = false
        var trialStart: Date?
        var nextCheck: Date?
        var current: StoreKit.Transaction?
        for await result in Transaction.currentEntitlements {
            guard case .verified(let transaction) = result,
                  Self.productIDs.contains(transaction.productID),
                  transaction.revocationDate == nil, !transaction.isUpgraded else { continue }
            switch transaction.productID {
            case Self.lifetimeID: lifetime = true
            case Self.trialID: trialStart = min(trialStart ?? transaction.originalPurchaseDate, transaction.originalPurchaseDate)
            default:
                // currentEntitlements includes subscribed and billing-grace-period access.
                subscribed = true
                if let end = transaction.expirationDate, end > now { nextCheck = min(nextCheck ?? end, end) }
                if (transaction.expirationDate ?? .distantPast) >= (current?.expirationDate ?? .distantPast) { current = transaction }
            }
        }
        var used = trialStart != nil
        if !used, await Transaction.latest(for: Self.trialID) != nil { used = true }
        guard revision == entitlementRevision else { return }
        let summary = subscribed ? await Self.renewal(for: current) : nil
        guard revision == entitlementRevision else { return }
        // A clock moved back below the latest time this device has seen never extends the trial.
        let clock = max(now, allowance.latestDate)
        var next = Access.free
        if lifetime { next = .lifetime }
        else if subscribed { next = .subscription }
        else if let start = trialStart, LifetimeTrial.active(started: start, at: clock) { next = .trial(ends: LifetimeTrial.ends(started: start)) }
        var ended = next == .free ? trialStart.map(LifetimeTrial.ends) : nil
        var renewalSummary = summary
        #if DEBUG
        // Premium card fixtures (the simulator's StoreKit session is unreliable for screenshots):
        // --premium-access=<lifetime|trial|trial-ended|monthly-renews|monthly-ends|yearly-renews>
        if ProcessInfo.processInfo.arguments.contains("--uitesting"),
           let fixture = ProcessInfo.processInfo.arguments.first(where: { $0.hasPrefix("--premium-access=") })?.dropFirst(17) {
            let date = Date(timeIntervalSince1970: 1_825_401_600)
            switch fixture {
            case "lifetime": next = .lifetime
            case "trial": next = .trial(ends: now.addingTimeInterval(10 * 86400 + 3600)); used = true
            case "trial-ended": next = .free; used = true; ended = now.addingTimeInterval(-3600)
            default:
                let parts = fixture.split(separator: "-")
                if parts.count == 2 { next = .subscription; renewalSummary = Renewal(yearly: parts[0] == "yearly", date: date, renews: parts[1] != "ends", trial: false) }
            }
        }
        if let simulatedAccess {
            next = simulatedAccess
            if case .trial = simulatedAccess { used = true }
            if simulatedAccess == .lifetime { used = used || trialUsed }
            if simulatedAccess == .subscription { renewalSummary = Renewal(yearly: false, date: now.addingTimeInterval(30 * 86400), renews: true, trial: false) }
            ended = nil
        }
        #endif
        renewal = next == .subscription ? renewalSummary : nil
        trialUsed = used; trialEnded = ended
        access = next; checking = false
        if unlimited { message = nil; refreshRefillReminder() }
        if let group = products[Self.monthlyID]?.subscription?.subscriptionGroupID {
            introEligible = await Product.SubscriptionInfo.isEligibleForIntroOffer(for: group)
        }
        if case .trial(let ends) = access { nextCheck = min(nextCheck ?? ends, ends) }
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
        else { trial = transaction.offerType == .introductory && [monthlyID, annualID].contains(transaction.productID) }
        return Renewal(yearly: yearlyIDs.contains(plan), date: date, renews: renews, trial: trial)
    }
    func loadProducts() async {
        guard !loadingProduct else { return }
        loadingProduct = true; message = nil
        defer { loadingProduct = false }
        do {
            var found: [String: Product] = [:]
            for product in try await Product.products(for: Self.saleIDs) {
                switch product.id {
                case Self.monthlyID:
                    guard product.type == .autoRenewable, let period = product.subscription?.subscriptionPeriod,
                          period.value == 1, period.unit == .month else { continue }
                case Self.lifetimeID:
                    guard product.type == .nonConsumable else { continue }
                case Self.trialID:
                    // Only ever a free, one-time unlock: never sell a "trial".
                    guard product.type == .nonConsumable, product.price == 0 else { continue }
                default: continue
                }
                found[product.id] = product
            }
            products = found
            if let group = found[Self.monthlyID]?.subscription?.subscriptionGroupID {
                introEligible = await Product.SubscriptionInfo.isEligibleForIntroOffer(for: group)
            }
            if found[Self.monthlyID] == nil && found[Self.lifetimeID] == nil { message = "Premium isn’t available right now. Please try again later." }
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
            if !unlimited { message = trialEnded != nil ? "Your free trial has ended. No other purchase was found for this Apple Account." : "No purchase was found for this Apple Account." }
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
    /// Armed when the free puzzles run out; once all eight are free again the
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
        content.title = "\(HourlyAllowance.notifyAt) free puzzles are ready"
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

/// The Premium card: Lifetime first, with its free 2-week trial, then Monthly.
struct UnlimitedPuzzlePanel: View {
    @ObservedObject var store: SubscriptionStore
    var reason: PremiumReason = .opened
    let close: () -> Void
    @State private var manage = false
    @State private var choice = PlanChoice.lifetime
    @Environment(\.dynamicTypeSize) private var textSize
    private enum PlanChoice { case lifetime, monthly }
    private let ink = Color(rgb:0x192E49)
    private let trialGreen = Color(rgb:0x23855A)
    private var selected: SubscriptionStore.PlanOption? {
        (choice == .lifetime ? store.lifetimeOption : store.monthlyOption) ?? store.planOptions.first
    }
    /// Lifetime or an active subscription: nothing left to buy here.
    private var owned: Bool { store.access == .lifetime || store.access == .subscription }
    /// The free trial is running: play on, or keep it for good with Lifetime.
    private var trialing: Bool { if case .trial = store.access { true } else { false } }

    var body: some View {
        CloudPopup(title: "CloudChess Premium", symbol: "cloud.fill", dismiss: close) {
            VStack(alignment: .leading, spacing: 12) {
                if reason == .runOut && !store.unlimited { runOutBanner }
                else if reason == .trialEnded && store.access == .free { trialEndedBanner }
                if case .trial(let ends) = store.access { trialRunningBanner(ends) }
                if owned || trialing || textSize.isAccessibilitySize {
                    benefit("infinity", "Unlimited puzzles")
                    benefit("clock.badge.checkmark", "No hourly limit")
                    benefit("heart.fill", "Support CloudChess")
                } else {
                    // Compact tiles leave room for both plans without scrolling.
                    HStack(spacing: 8) {
                        tile("infinity", "Unlimited puzzles"); tile("clock.badge.checkmark", "No hourly limit"); tile("heart.fill", "Support CloudChess")
                    }
                }
                if owned {
                    Label(store.access == .lifetime ? "Lifetime Premium is active" : "Premium is active", systemImage: "checkmark.seal.fill")
                        .font(.headline).padding(.top, 6).accessibilityIdentifier("subscription-active")
                    if store.access == .lifetime {
                        Text("Unlimited puzzles for good. Thank you for supporting CloudChess.").font(.subheadline).foregroundStyle(ink.opacity(0.75))
                            .fixedSize(horizontal: false, vertical: true).accessibilityIdentifier("subscription-renewal")
                    } else if let renewal = store.renewal {
                        Text(Self.renewalText(renewal)).font(.subheadline).foregroundStyle(ink.opacity(0.75))
                            .fixedSize(horizontal: false, vertical: true).accessibilityIdentifier("subscription-renewal")
                    }
                } else if trialing {
                    // The trial banner above says when it ends; nothing to choose yet.
                } else if store.planOptions.isEmpty {
                    Group {
                        if store.loadingProduct { ProgressView().accessibilityLabel("Loading Premium prices") }
                        else { Text("Unavailable").font(.subheadline) }
                    }.frame(maxWidth: .infinity, minHeight: 80)
                } else {
                    VStack(spacing: 10) {
                        if let lifetime = store.lifetimeOption { lifetimeRow(lifetime) }
                        if let monthly = store.monthlyOption { monthlyRow(monthly) }
                    }.padding(.top, 6)
                }
                if let message = store.message {
                    Text(message).font(.footnote).foregroundStyle(.secondary)
                        .padding(.top, 4).dynamicTypeSize(...DynamicTypeSize.xxxLarge).accessibilityIdentifier("subscription-message")
                }
            }
        } actions: {
            VStack(spacing: 6) {
                if owned || trialing {
                    Button(action: close) { Text("Continue").frame(maxWidth: .infinity) }
                        .buttonStyle(CloudActionStyle()).accessibilityIdentifier("subscription-continue")
                    if trialing, let price = store.lifetimePrice {
                        Button { Task { await store.purchase(planID: SubscriptionStore.lifetimeID) } } label: {
                            HStack(spacing: 6) {
                                if store.purchasing { ProgressView() }
                                Text("Buy Lifetime now · \(price)")
                            }
                        }.font(.footnote.weight(.semibold)).frame(minHeight: 44).disabled(store.purchasing)
                            .accessibilityIdentifier("subscription-buy-lifetime")
                        Text("\(price) one-time purchase. No subscription.").font(.caption).foregroundStyle(.secondary)
                            .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("subscription-terms")
                    }
                } else {
                    Button { if let selected { Task { await store.purchase(planID: selected.id) } } } label: {
                        HStack(spacing: 8) {
                            if store.purchasing { ProgressView().tint(.white) }
                            else if selected?.trial == true { Image(systemName: "gift.fill").accessibilityHidden(true) }
                            Text(buyTitle)
                        }.frame(maxWidth: .infinity)
                    }.buttonStyle(CloudActionStyle())
                        .disabled(store.purchasing || selected == nil || store.checking)
                        .accessibilityIdentifier("subscription-buy")
                    if let selected { Text(terms(selected)).font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true).accessibilityIdentifier("subscription-terms") }
                }
                HStack(spacing: 16) {
                    Link("Privacy", destination: URL(string: "https://kostakarathana.github.io/cloudchess-support/privacy.html")!)
                    Link("Terms", destination: URL(string: "https://www.apple.com/legal/internet-services/itunes/dev/stdeula/")!)
                    if store.access == .subscription {
                        Button("Manage") { manage = true }.accessibilityLabel("Manage subscription")
                    } else if store.access != .lifetime {
                        Button("Restore") { Task { await store.restore() } }
                            .disabled(store.purchasing).accessibilityLabel("Restore purchases")
                            .accessibilityIdentifier("subscription-restore")
                    }
                }.font(.footnote).lineLimit(1).minimumScaleFactor(0.7).buttonStyle(CloudPressStyle()).frame(minHeight: 44)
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
    private var buyTitle: String {
        guard let selected else { return "Go Premium" }
        switch selected.kind {
        case .lifetime: return selected.trial ? "Start 2-week free trial" : "Buy Lifetime"
        case .monthly: return selected.introLength == nil ? "Subscribe" : "Start free trial"
        }
    }
    /// "You've played your 8 free puzzles" with a live countdown to the next one.
    private var runOutBanner: some View {
        TimelineView(.periodic(from: .now, by: 1)) { _ in
            let left = store.nextAvailable.map { $0.timeIntervalSince(store.now) }
            let unreadable = !store.storageReady
            HStack(spacing: 10) {
                Image(systemName: unreadable ? "exclamationmark.circle.fill" : (left == nil ? "checkmark.circle.fill" : "hourglass")).font(.system(size: 20, weight: .semibold)).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(unreadable ? "Your free puzzles couldn’t be checked" : (left == nil ? "Your next free puzzle is ready" : "You’ve played your \(HourlyAllowance.limit) free puzzles")).font(.headline).fixedSize(horizontal: false, vertical: true)
                    if let left {
                        // One wrapping line, so the largest text sizes never widen the card.
                        Text("Next free puzzle in \(Text(CountdownText.string(left)).monospacedDigit().fontWeight(.bold))")
                            .font(.subheadline).fixedSize(horizontal: false, vertical: true)
                    } else {
                        Text(unreadable ? "Try again, or go unlimited." : "Keep playing free, or go unlimited.").font(.subheadline)
                    }
                }
            }.foregroundStyle(.white).padding(14).frame(maxWidth: .infinity, alignment: .leading)
                .background(ink, in: RoundedRectangle(cornerRadius: 18))
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(unreadable ? "Your free puzzles couldn’t be checked." : (left.map { "You’ve played your \(HourlyAllowance.limit) free puzzles. Next free puzzle in \(CountdownText.spoken($0))." } ?? "Your next free puzzle is ready."))
                .accessibilityIdentifier("subscription-runout-banner")
                .dynamicTypeSize(...DynamicTypeSize.accessibility2)
        }
    }
    private var trialEndedBanner: some View {
        banner(symbol: "gift.fill", title: "Your 2-week free trial has ended",
               text: store.lifetimeOption.map { "Keep unlimited puzzles forever for \($0.price), or play \(HourlyAllowance.limit) free puzzles every hour." } ?? "Play \(HourlyAllowance.limit) free puzzles every hour, or go unlimited.",
               color: trialGreen)
            .accessibilityIdentifier("subscription-trial-ended-banner")
    }
    private func trialRunningBanner(_ ends: Date) -> some View {
        banner(symbol: "gift.fill", title: "Your free trial ends \(ends.formatted(.dateTime.month(.wide).day()))",
               text: "Unlimited puzzles until then. Nothing is charged automatically.",
               color: trialGreen)
            .accessibilityIdentifier("subscription-trial-banner")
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
    /// Lifetime leads with its free 2-week trial while it can still be started.
    private func lifetimeRow(_ option: SubscriptionStore.PlanOption) -> some View {
        let picked = selected?.kind == .lifetime
        // The badge sits beside the title, or under it at accessibility text sizes.
        let titleLayout = textSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 6)) : AnyLayout(HStackLayout(spacing: 8))
        return planRow(picked: picked, highlight: option.trial, identifier: "subscription-plan-lifetime", select: { choice = .lifetime }) {
            titleLayout {
                Text("Lifetime").font(.headline)
                if option.trial {
                    Label("2 WEEKS FREE", systemImage: "gift.fill").font(.caption.weight(.heavy)).foregroundStyle(.white)
                        .lineLimit(1).minimumScaleFactor(0.8)
                        .padding(.horizontal, 9).padding(.vertical, 4)
                        .background(trialGreen, in: Capsule())
                        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
                        .accessibilityLabel("2 weeks free").accessibilityIdentifier("subscription-trial-badge")
                }
            }
            Text("\(option.price) once · yours forever").font(.subheadline)
                .accessibilityIdentifier("subscription-lifetime-price")
            if option.trial {
                Text("Try every puzzle free for 2 weeks first").font(.caption.weight(.semibold)).foregroundStyle(trialGreen)
            }
        }
    }
    private func monthlyRow(_ option: SubscriptionStore.PlanOption) -> some View {
        planRow(picked: selected?.kind == .monthly, highlight: false, identifier: "subscription-plan-monthly", select: { choice = .monthly }) {
            Text("Monthly").font(.headline)
            Text("\(option.price) / month").font(.subheadline).accessibilityIdentifier("subscription-price")
            if let trial = option.introLength {
                Text("\(trial) free trial").font(.caption.weight(.semibold)).foregroundStyle(ink.opacity(0.7))
            }
        }
    }
    private func planRow<Content: View>(picked: Bool, highlight: Bool, identifier: String, select: @escaping () -> Void, @ViewBuilder content: () -> Content) -> some View {
        let stroke = highlight && picked ? trialGreen : (picked ? ink.opacity(0.45) : .white.opacity(0.8))
        return Button(action: select) {
            HStack(alignment: .center, spacing: 12) {
                Image(systemName: picked ? "checkmark.circle.fill" : "circle").font(.system(size: 22))
                    .foregroundStyle(highlight && picked ? trialGreen : ink).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) { content() }.fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }.padding(14).frame(maxWidth: .infinity, alignment: .leading)
                .background(picked ? (highlight ? Color(rgb:0xDDF1E6) : Color(rgb:0xD6E7F6)) : .white.opacity(0.55), in: RoundedRectangle(cornerRadius: 18))
                .overlay(RoundedRectangle(cornerRadius: 18).stroke(stroke, lineWidth: picked ? 2 : 1))
                .contentShape(RoundedRectangle(cornerRadius: 18))
        }.buttonStyle(CloudPressStyle())
            .accessibilityAddTraits(picked ? .isSelected : [])
            .accessibilityIdentifier(identifier)
    }
    private func terms(_ option: SubscriptionStore.PlanOption) -> String {
        switch option.kind {
        case .lifetime:
            if option.trial {
                let monthly = store.monthlyOption.map { " or Monthly (\($0.price)/month)" } ?? ""
                return "Free for 14 days, with nothing to pay or cancel. Afterwards, unlimited puzzles end unless you buy Lifetime (\(option.price) once)\(monthly); \(HourlyAllowance.limit) free puzzles every hour continue."
            }
            return "\(option.price) one-time purchase. No subscription."
        case .monthly:
            if let trial = option.introDuration { return "Free for \(trial), then \(option.price) per month. Auto-renews until canceled." }
            return "\(option.price) per month. Auto-renews until canceled."
        }
    }
}
