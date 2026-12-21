import Foundation
import StoreKit
import AVFoundation

enum LiteNativePurchaseEnvironment: String {
    case sandbox = "Sandbox"
    case production = "Production"

    var storeKit: AppStore.Environment { self == .sandbox ? .sandbox : .production }
    var audience: String { self == .sandbox ? "woundlite-native-sandbox-v1" : "woundlite-native-production-v1" }
    var storageDirectory: String { self == .sandbox ? "lite-native-sandbox-v1" : "lite-native-production-v1" }
}

/// Native purchase adapter for the candidate service and the local StoreKit lab.
@MainActor final class LiteStoreKitPurchaseProvider: LitePurchaseProvider {
    private var transactions:[String:Transaction]=[:]
    // StoreKit can redeliver an active transaction as unfinished after sync.
    // Keep that distinction for display only. Neither snapshot grants service access.
    private struct Entitlement {
        let event: LitePurchaseEvent
        let deadline: Date
        let unfinished: Bool
    }
    private var entitlements: [String: Entitlement] = [:]
    private var quotedProduct: (offer: LiteMonthlyOffer, item: Product)?
    private let environment: AppStore.Environment
    let supportsNewSubscriptions: Bool
    init(serviceEnvironment: LiteNativePurchaseEnvironment = .sandbox) {
        environment = serviceEnvironment.storeKit
        // Match LiteRootView even when the adapter is called outside SwiftUI.
        supportsNewSubscriptions = AVCaptureDevice.default(.builtInLiDARDepthCamera, for: .video, position: .back) != nil
    }
    #if DEBUG && targetEnvironment(simulator)
    init(xcodeTest:Bool) {
        environment = xcodeTest ? .xcode : .sandbox
        supportsNewSubscriptions = true
    }
    #endif
    private func event(_ result:VerificationResult<Transaction>) throws -> LitePurchaseEvent {
        guard case .verified(let t)=result, t.productID == LiteMonthlyOffer.productID,
              t.productType == .autoRenewable, t.ownershipType == .purchased, !t.isUpgraded,
              let token=t.appAccountToken else { throw LitePurchaseFailure.invalid }
        guard t.environment == environment else { throw LitePurchaseFailure.invalid }
        let e=LitePurchaseEvent(transaction:String(t.id),original:String(t.originalID),token:token.uuidString.lowercased(),
            product:t.productID,environment:t.environment.rawValue,signed:result.jwsRepresentation)
        transactions[e.transaction]=t;return e
    }
    func monthlyOffer() async throws -> LiteMonthlyOffer {
        quotedProduct = nil
        guard supportsNewSubscriptions else { throw LitePurchaseFailure.captureUnavailable }
        guard let storefront = await Storefront.current,
              let item = try await Product.products(for: [LiteMonthlyOffer.productID]).first,
              item.id == LiteMonthlyOffer.productID, item.type == .autoRenewable,
              let subscription = item.subscription,
              subscription.subscriptionPeriod.unit == .month, subscription.subscriptionPeriod.value == 1,
              subscription.introductoryOffer == nil, item.price > 0,
              !item.displayName.isEmpty, !item.displayPrice.isEmpty,
              await Storefront.current?.id == storefront.id else {
            throw LitePurchaseFailure.unavailable
        }
        let offer = LiteMonthlyOffer(name: item.displayName, displayPrice: item.displayPrice,
            price: item.price, currency: item.priceFormatStyle.currencyCode, storefront: storefront.id)
        quotedProduct = (offer, item)
        return offer
    }

    func checkPurchaseDistribution(_ verifiedEnvironment: AppStore.Environment?, bundleID: String?) throws {
        guard verifiedEnvironment == environment, let bundleID, bundleID == Bundle.main.bundleIdentifier else {
            throw LitePurchaseFailure.purchaseDistributionUnavailable
        }
    }

    func purchase(offer: LiteMonthlyOffer, token: UUID, checkAccount: @MainActor () throws -> Void) async throws -> LitePurchaseOutcome {
        guard supportsNewSubscriptions else { throw LitePurchaseFailure.captureUnavailable }
        // An app transaction exists before the first subscription; payloadValue rejects unverified data.
        let distribution = try? await AppTransaction.shared.payloadValue
        try checkPurchaseDistribution(distribution?.environment, bundleID: distribution?.bundleID)
        guard await Storefront.current?.id == offer.storefront,
              let quote = quotedProduct, quote.offer == offer else {
            throw LitePurchaseFailure.offerChanged
        }
        // Storefront lookup can suspend while the user signs out or switches accounts.
        try checkAccount()
        switch try await quote.item.purchase(options:[.appAccountToken(token)]) {
        case .success(let r):return .completed(try event(r))
        case .pending:return .pending
        case .userCancelled:return .cancelled
        @unknown default:throw LitePurchaseFailure.unavailable
        }
    }
    // When TestFlight is replaced with the public app, StoreKit may enumerate
    // earlier purchases. Never cache, acknowledge, or finish the other scope.
    func existingEvent(verifiedEnvironment: AppStore.Environment?,
                       decode: () throws -> LitePurchaseEvent) rethrows -> LitePurchaseEvent? {
        if (environment == .production && verifiedEnvironment == .sandbox) ||
            (environment == .sandbox && verifiedEnvironment == .production) { return nil }
        return try decode()
    }

    private func existingEvent(_ result: VerificationResult<Transaction>) throws -> LitePurchaseEvent? {
        let signedEnvironment: AppStore.Environment?
        if case .verified(let transaction) = result { signedEnvironment = transaction.environment }
        else { signedEnvironment = nil }
        return try existingEvent(verifiedEnvironment: signedEnvironment) { try event(result) }
    }

    private func unfinishedSnapshot() async throws -> [(event: LitePurchaseEvent, expires: Date?)] {
        var out: [(LitePurchaseEvent, Date?)] = []
        for await result in Transaction.unfinished {
            if let parsed = try existingEvent(result), case .verified(let item) = result {
                out.append((parsed, item.revocationDate == nil ? item.expirationDate : nil))
            }
        }
        return out
    }
    func unfinished() async throws -> [LitePurchaseEvent] {
        try await unfinishedSnapshot().map { $0.event }
    }
    func restore() async throws -> [LitePurchaseEvent] {
        try await AppStore.sync() // Only invoked by explicit restore button.
        return try await knownPurchases()
    }
    func knownPurchases() async throws -> [LitePurchaseEvent] {
        var out:[String:LitePurchaseEvent]=[:]
        var snapshot: [String: Entitlement] = [:]
        for await result in Transaction.currentEntitlements {
            if let parsed = try existingEvent(result) {
                out[parsed.transaction] = parsed
                if case .verified(let transaction) = result, transaction.revocationDate == nil,
                   let expiration = transaction.expirationDate {
                    snapshot[parsed.transaction] = Entitlement(event: parsed, deadline: expiration, unfinished: false)
                }
            }
        }
        for (e, expires) in try await unfinishedSnapshot() {
            out[e.transaction] = e
            guard let active = snapshot.removeValue(forKey: e.transaction),
                  active.event.sameTransaction(as: e), let expiration = expires else { continue }
            snapshot[e.transaction] = Entitlement(event: e, deadline: min(active.deadline, expiration), unfinished: true)
        }
        entitlements = snapshot
        return out.values.sorted{$0.transaction<$1.transaction}
    }
    func finishedEntitlementDeadline(for event: LitePurchaseEvent) -> Date? {
        guard let value = entitlements[event.transaction], !value.unfinished,
              value.event.sameTransaction(as: event) else { return nil }
        return value.deadline
    }
    func unfinishedEntitlementDeadline(for event: LitePurchaseEvent) -> Date? {
        guard let value = entitlements[event.transaction], value.unfinished,
              value.event.sameTransaction(as: event), let cached = transactions[event.transaction],
              cached.revocationDate == nil, let expiration = cached.expirationDate,
              cached.appAccountToken?.uuidString.lowercased() == event.token,
              String(cached.originalID) == event.original else { return nil }
        return min(value.deadline, expiration)
    }
    func updates() -> AsyncStream<LitePurchaseUpdate> {
        AsyncStream { continuation in
            let task=Task { [weak self] in
                for await r in Transaction.updates {
                    guard !Task.isCancelled,let self else{break}
                    do {
                        if let parsed = try self.existingEvent(r) {
                            if case .verified(let transaction) = r, transaction.revocationDate != nil {
                                self.entitlements.removeValue(forKey: parsed.transaction)
                                continuation.yield(.revoked(parsed))
                            } else {
                                continuation.yield(.event(parsed))
                            }
                        }
                    }
                    catch { continuation.yield(.invalid) }
                }
                continuation.finish()
            }
            continuation.onTermination={_ in task.cancel()}
        }
    }
    func finish(_ event:LitePurchaseEvent) async throws {
        guard event.environment == environment.rawValue, let t=transactions[event.transaction],
              t.environment == environment, t.productID == event.product, String(t.originalID)==event.original,
              t.appAccountToken?.uuidString.lowercased()==event.token else { throw LitePurchaseFailure.invalid }
        await t.finish()
    }
}
