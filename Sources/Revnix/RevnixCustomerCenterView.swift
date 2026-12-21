#if canImport(SwiftUI) && canImport(StoreKit)
import StoreKit
import SwiftUI

func revnixCancelEventName(_ step: String, reasonId: String? = nil) -> String {
    reasonId.map { "cancel_\(step)_\($0)" } ?? "cancel_\(step)"
}

@available(iOSApplicationExtension, unavailable)
public struct RevnixCustomerCenterView: View {
    private enum Step {
        case main
        case reasons([CancelReason])
        case offer(CancelReason, PlacementResolution, PlacementPaywall, [RevnixPaywallPackage])
        case saved
    }

    private let client: RevnixClient
    private let onPurchase: (String) async -> Bool
    private let onRestore: (() async -> Int)?
    private let onClose: () -> Void

    @State private var step = Step.main
    @State private var active: [Entitlement]?
    @State private var cursor = 0
    @State private var loadFailed = false
    @State private var work: Task<Void, Never>?
    @State private var left = false
    @State private var busy = false
    @State private var restoreMessage: String?

    public init(
        client: RevnixClient,
        onPurchase: @escaping (String) async -> Bool,
        onRestore: (() async -> Int)? = nil,
        onClose: @escaping () -> Void
    ) {
        self.client = client
        self.onPurchase = onPurchase
        self.onRestore = onRestore
        self.onClose = onClose
    }

    public var body: some View {
        ZStack {
            screen
        }
        .onDisappear { work?.cancel() }
    }

    @ViewBuilder private var screen: some View {
        switch step {
        case .main:
            mainScreen
        case .reasons(let reasons):
            reasonsScreen(reasons)
        case .offer(let reason, let resolution, let paywall, let packages):
            RevnixPaywallView(
                config: paywall.config,
                packages: packages,
                onPurchase: { packageId in run { await buy(packageId, reason: reason) } },
                loading: busy,
                onClose: { run { await leave(reason) } },
                client: client,
                placementKey: resolution.placementKey,
                paywallId: paywall.paywallId,
                decisionId: resolution.decisionId
            )
        case .saved:
            VStack(spacing: 16) {
                Text("Thanks for staying.").font(.title2.bold())
                wideButton("Done", action: onClose)
            }
            .padding()
        }
    }

    private var mainScreen: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HStack {
                    Text("Your subscription").font(.title2.bold())
                    Spacer()
                    Button(action: onClose) {
                        Image(systemName: "xmark").frame(width: 44, height: 44)
                    }
                    .accessibilityLabel("Close")
                }
                if loadFailed {
                    Text("Could not load your subscription. Try again later.")
                } else if let active {
                    if active.isEmpty {
                        Text("You have no active subscription.")
                    }
                    ForEach(active, id: \.entitlementId) { entitlement in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(entitlement.entitlementId).font(.headline)
                            Text(Self.activeLabel(entitlement)).foregroundStyle(.secondary)
                        }
                        .accessibilityElement(children: .combine)
                    }
                } else {
                    ProgressView().frame(maxWidth: .infinity)
                }
                wideButton("Restore purchases") { run { await restore() } }
                if let restoreMessage {
                    Text(restoreMessage).task(id: restoreMessage) {
                        do {
                            try await Task.sleep(nanoseconds: 3_000_000_000)
                            self.restoreMessage = nil
                        } catch {}
                    }
                }
                if canCancel {
                    wideButton("Cancel subscription", role: .destructive) {
                        run { await startCancel() }
                    }
                }
            }
            .padding()
        }
        .task { await refresh() }
    }

    private func reasonsScreen(_ reasons: [CancelReason]) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Text("Why do you want to cancel?").font(.title2.bold())
                ForEach(reasons) { reason in
                    wideButton(reason.label) { run { await pick(reason) } }
                }
                wideButton("Back") { step = .main }
            }
            .padding()
        }
    }

    private func wideButton(
        _ title: String, role: ButtonRole? = nil, action: @escaping () -> Void
    ) -> some View {
        Button(role: role, action: action) {
            Text(title).frame(maxWidth: .infinity, minHeight: 44)
        }
        .buttonStyle(.bordered)
        .disabled(busy)
    }

    private func run(_ operation: @escaping () async -> Void) {
        guard !busy else { return }
        busy = true
        work = Task {
            await operation()
            busy = false
        }
    }

    private var canCancel: Bool {
        (active ?? []).contains { $0.sources.contains { $0.kind == "subscription" && $0.isActive } }
    }

    private static func activeLabel(_ entitlement: Entitlement) -> String {
        guard let ms = entitlement.expiresAt else { return "Active" }
        let date = Date(timeIntervalSince1970: Double(ms) / 1000)
        return "Active until \(date.formatted(date: .abbreviated, time: .omitted))"
    }

    private func refresh(waitingFor seq: Int? = nil) async {
        do {
            let snapshot = if let seq {
                try await client.waitForEntitlements(seq: seq)
            } else {
                try await client.entitlements()
            }
            cursor = snapshot.cursor
            active = snapshot.entitlements.filter(\.isActive)
            loadFailed = false
        } catch {
            if active == nil { loadFailed = true }
        }
    }

    private func restore() async {
        let count = if let onRestore {
            await onRestore()
        } else {
            await RevnixStoreKit.restore(client: client)
        }
        if count > 0 { await refresh(waitingFor: cursor + 1) }
        restoreMessage = count > 0 ? "Purchases restored." : "Nothing to restore."
    }

    private func startCancel() async {
        await client.track(revnixCancelEventName("started"))
        let reasons = await client.cancelReasons()
        guard !Task.isCancelled else { return }
        guard !reasons.isEmpty else {
            await RevnixStoreKit.showManageSubscriptions()
            onClose()
            return
        }
        step = .reasons(reasons)
    }

    private func pick(_ reason: CancelReason) async {
        await client.track(revnixCancelEventName("reason", reasonId: reason.id))
        guard let key = reason.placementKey,
            let resolution = try? await client.resolvePlacement(key),
            let paywall = resolution.paywall,
            let packages = await Self.packages(for: resolution.offering)
        else {
            await leave(reason)
            return
        }
        step = .offer(reason, resolution, paywall, packages)
    }

    private func buy(_ packageId: String, reason: CancelReason) async {
        guard await onPurchase(packageId) else { return }
        await client.track(revnixCancelEventName("saved", reasonId: reason.id))
        step = .saved
    }

    private func leave(_ reason: CancelReason) async {
        guard !left, !Task.isCancelled else { return }
        left = true
        await client.track(revnixCancelEventName("left", reasonId: reason.id))
        await RevnixStoreKit.showManageSubscriptions()
        onClose()
    }

    private static func packages(for offering: PlacementOffering) async -> [RevnixPaywallPackage]? {
        let products = (try? await Product.products(for: offering.packages.map(\.productId))) ?? []
        var activeGroup: String?
        for await case .verified(let transaction) in Transaction.currentEntitlements
        where transaction.productType == .autoRenewable {
            activeGroup = transaction.subscriptionGroupID
            break
        }
        guard let activeGroup, !products.isEmpty,
            products.allSatisfy({ $0.subscription?.subscriptionGroupID == activeGroup })
        else { return nil }
        return offering.packages.compactMap { pkg in
            guard let product = products.first(where: { $0.id == pkg.productId }) else { return nil }
            let currency = product.priceFormatStyle.currencyCode
            let minor = product.price * Decimal(revnixMinorUnits(for: currency))
            return RevnixPaywallPackage(
                packageId: pkg.packageId,
                title: product.displayName,
                priceLabel: product.displayPrice,
                period: product.subscription.flatMap { period($0.subscriptionPeriod) },
                amountMinor: NSDecimalNumber(decimal: minor).intValue,
                currency: currency,
                productId: product.id
            )
        }
    }

    private static func period(_ period: Product.SubscriptionPeriod) -> String? {
        switch (period.unit, period.value) {
        case (.week, 1): return "weekly"
        case (.month, 1): return "monthly"
        case (.month, 2): return "two_months"
        case (.month, 3): return "three_months"
        case (.month, 6): return "six_months"
        case (.year, 1): return "annual"
        default: return nil
        }
    }
}
#endif
