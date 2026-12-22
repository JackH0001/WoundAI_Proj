#if DEBUG && targetEnvironment(simulator)
import XCTest
import StoreKit
import StoreKitTest
@testable import WoundLite

private enum LocalStoreKitFailure: Error, CustomStringConvertible {
    case unverifiedApp, unexpectedEnvironment, wrongBundle, sessionUnavailable

    var description: String {
        switch self {
        case .unverifiedApp: return "Local StoreKit unavailable. No verified AppTransaction."
        case .unexpectedEnvironment: return "Local StoreKit required. Expected the Xcode environment."
        case .wrongBundle: return "Local StoreKit required. AppTransaction belongs to another app."
        case .sessionUnavailable: return "Local StoreKit unavailable. Cannot confirm test session settings."
        }
    }
}

private func requireLocalDistribution(_ environment: AppStore.Environment, bundleID: String,
                                      expectedBundleID: String?) throws {
    guard environment == .xcode else { throw LocalStoreKitFailure.unexpectedEnvironment }
    guard !bundleID.isEmpty, bundleID == expectedBundleID else { throw LocalStoreKitFailure.wrongBundle }
}

/// Creating a session can succeed even if the simulator failed to save the
/// configuration. Never treat a catalog response or an empty history as proof.
@MainActor func freshCommerceTestSession(url: URL) async throws -> SKTestSession {
    let session = try SKTestSession(contentsOf: url)
    let app: AppTransaction
    do {
        app = try await AppTransaction.shared.payloadValue
    } catch {
        throw LocalStoreKitFailure.unverifiedApp
    }
    try requireLocalDistribution(app.environment, bundleID: app.bundleID,
                                 expectedBundleID: Bundle.main.bundleIdentifier)
    // A timed-out test may have left Ask to Buy or another override active.
    session.resetToDefaultState()
    session.disableDialogs = true
    guard session.disableDialogs else { throw LocalStoreKitFailure.sessionUnavailable }
    session.clearTransactions()
    return session
}

final class LiteCommerceStoreTests: XCTestCase {
    // A simulated purchase may return before the entitlement sequence has
    // published that purchase. Do not expire or restore a stale snapshot.
    @MainActor private func verifiedPurchase(_ session: SKTestSession) async throws -> Transaction {
        let history = session.allTransactions()
        XCTAssertEqual(history.count, 1)
        let id = try XCTUnwrap(history.first?.identifier)
        let deadline = ContinuousClock.now + .seconds(4)
        repeat {
            for await result in Transaction.currentEntitlements {
                guard case .verified(let transaction) = result, transaction.environment == .xcode,
                      String(transaction.id) == String(id), transaction.revocationDate == nil,
                      transaction.productID == LiteCommerceStore.productID,
                      let end = transaction.expirationDate, end > Date() else { continue }
                return transaction
            }
            try await Task.sleep(for: .milliseconds(50))
        } while ContinuousClock.now < deadline
        throw LocalPurchaseFailure.noMatchingEntitlement
    }
    private enum LocalPurchaseFailure: Error { case noMatchingEntitlement }

    func testLocalSessionRequiresXcodeAndTheSameNonemptyBundleID() throws {
        let bundle = "example.local.test"
        try requireLocalDistribution(.xcode, bundleID: bundle, expectedBundleID: bundle)
        for environment: AppStore.Environment in [.production, .sandbox, .init(rawValue: "Unknown")] {
            XCTAssertThrowsError(try requireLocalDistribution(environment, bundleID: bundle,
                                                              expectedBundleID: bundle))
        }
        for other: String? in [nil, "", bundle + ".other"] {
            XCTAssertThrowsError(try requireLocalDistribution(.xcode, bundleID: bundle, expectedBundleID: other))
        }
        XCTAssertThrowsError(try requireLocalDistribution(.xcode, bundleID: "", expectedBundleID: ""))
    }

    @MainActor private func waitFor(_ plan: LiteLabPlan, store: LiteCommerceStore) async throws {
        for _ in 0..<40 {
            await store.refresh()
            if store.plan == plan { return }
            try await Task.sleep(for: .milliseconds(100))
        }
        XCTAssertEqual(store.plan, plan, store.message)
    }
    @MainActor func testRealStoreKitPurchaseRestoreAndRefund() async throws {
        executionTimeAllowance = 60
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "WoundLiteCommerce", withExtension: "storekit"))
        let session = try await freshCommerceTestSession(url: url)
        print("STOREKIT session initialized: purchase")
        defer { session.clearTransactions() }
        let store = LiteCommerceStore()
        await store.load()
        print("STOREKIT catalog loaded")
        let product = try XCTUnwrap(store.product)
        XCTAssertEqual(product.price, Decimal(string: "1.99"))
        XCTAssertEqual(product.subscription?.subscriptionPeriod.unit, .month)
        XCTAssertEqual(product.subscription?.subscriptionPeriod.value, 1)
        // StoreKit may deliver the prior entitlement briefly after clearing the test history.
        XCTAssertTrue(session.allTransactions().isEmpty)
        if store.plan != .free && session.allTransactions().isEmpty {
            try await AppStore.sync()
        }
        try await waitFor(.free, store: store)
        await store.purchase()
        XCTAssertEqual(store.plan, .plus, store.message)
        _ = try await verifiedPurchase(session)
        let restored = LiteCommerceStore()
        try await waitFor(.plus, store: restored)
        XCTAssertEqual(restored.plan, .plus)
        await restored.restore()
        XCTAssertEqual(restored.plan, .plus)
        let transaction = try XCTUnwrap(session.allTransactions().first)
        try session.refundTransaction(identifier: transaction.identifier)
        try await waitFor(.free, store: restored)
    }

    @MainActor func testEmptyEntitlementSnapshotAfterSyncChecksStoreKitStatusAndRefund() async throws {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "WoundLiteCommerce", withExtension: "storekit"))
        let session = try await freshCommerceTestSession(url: url)
        defer { session.clearTransactions() }
        _ = try await session.buyProduct(identifier: LiteCommerceStore.productID)
        let transaction = try XCTUnwrap(session.allTransactions().first)
        guard case .verified(let original)? = await Transaction.latest(for: LiteCommerceStore.productID) else {
            return XCTFail("Expected a verified local purchase")
        }
        await original.finish()

        // Only the empty current-entitlements snapshot is injected. The sync, latest
        // transaction, signed group status, and refund all come from local StoreKit.
        var reads = 0
        let restored = LiteCommerceStore(currentExpiration: { reads += 1; return nil })
        await restored.restore()
        XCTAssertEqual(reads, 1)
        XCTAssertEqual(restored.plan, .plus)
        XCTAssertEqual(session.allTransactions().count, 1)

        try session.refundTransaction(identifier: transaction.identifier)
        try await waitForRevokedTestTransaction()
        await restored.restore()
        XCTAssertEqual(restored.plan, .free)
    }

    @MainActor private func waitForRevokedTestTransaction() async throws {
        let deadline = ContinuousClock.now + .seconds(4)
        while ContinuousClock.now < deadline {
            if case .verified(let t)? = await Transaction.latest(for: LiteCommerceStore.productID),
               t.revocationDate != nil { return }
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTFail("StoreKit did not deliver the signed refund")
    }

    @MainActor func testExpiredSubscriptionDoesNotKeepPaidQuota() async throws {
        executionTimeAllowance = 60
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "WoundLiteCommerce", withExtension: "storekit"))
        let session = try await freshCommerceTestSession(url: url)
        print("STOREKIT session initialized: expiration")
        defer { session.clearTransactions() }
        _ = try await session.buyProduct(identifier: LiteCommerceStore.productID)
        print("STOREKIT test purchase completed")
        let original = try await verifiedPurchase(session)
        let store = LiteCommerceStore()
        try await waitFor(.plus, store: store)
        XCTAssertEqual(store.plan, .plus)
        await original.finish()
        let transaction = try XCTUnwrap(session.allTransactions().first)
        try session.disableAutoRenewForTransaction(identifier: transaction.identifier)
        try session.expireSubscription(productIdentifier: LiteCommerceStore.productID)
        try await waitFor(.free, store: store)
        XCTAssertEqual(session.allTransactions().map(\.identifier), [transaction.identifier])
        XCTAssertEqual(store.plan, .free)
    }

    @MainActor func testPendingPurchaseDoesNotGrantUntilApproved() async throws {
        executionTimeAllowance = 60
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "WoundLiteCommerce", withExtension: "storekit"))
        let session = try await freshCommerceTestSession(url: url)
        session.askToBuyEnabled = true
        defer { session.askToBuyEnabled = false; session.clearTransactions() }
        let store = LiteCommerceStore()
        await store.load()
        await store.purchase()
        XCTAssertEqual(store.plan, .free)
        XCTAssertTrue(store.message.contains("等待核准"), store.message)
        let transaction = try XCTUnwrap(session.allTransactions().first)
        try session.approveAskToBuyTransaction(identifier: transaction.identifier)
        try await waitFor(.plus, store: store)
    }
}
#endif
