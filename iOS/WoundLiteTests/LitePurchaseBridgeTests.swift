import XCTest
import SwiftUI
import StoreKit
@testable import WoundLite

private let purchaseToken="10000000-0000-4000-8000-000000000001"
private let purchaseProduct="com.woundai.lite.plus.monthly"
let nativeTestOffer = LiteMonthlyOffer(name: "WoundAILite Plus", displayPrice: "NT$60", price: 60,
    currency: "TWD", storefront: "143486")

@MainActor extension LiteNativePurchaseStore {
    func purchaseDisplayedTestOffer(file: StaticString = #filePath, line: UInt = #line) async {
        await loadOffer()
        guard let displayed = offer else {
            XCTFail("Test storefront must have a monthly offer", file: file, line: line)
            return
        }
        await purchase(accepting: displayed)
    }
}
private let purchaseNow=1_800_000_000
private func event(_ token:String=purchaseToken,signed:String="synthetic-jws",environment:String="Sandbox",transaction:String="123")->LitePurchaseEvent {
    LitePurchaseEvent(transaction:transaction,original:"100",token:token,product:purchaseProduct,environment:environment,signed:signed)
}
private actor PurchaseJournal:LiteServiceJournal {
    var rows=[String:Data](),writes=0,failAt=0
    var afterFirstWrite: (@Sendable () async -> Void)?
    func onFirstWrite(_ action: @escaping @Sendable () async -> Void) { afterFirstWrite = action }
    func load(_ id:String)->Data? {rows[id]}
    func replace(_ id:String,expected:Data?,with data:Data) async throws {
        writes+=1;if writes==failAt{throw LitePurchaseFailure.unavailable}
        guard rows[id]==expected else{throw LitePurchaseFailure.journalConflict};rows[id]=data
        if writes == 1 { await afterFirstWrite?() }
    }
    func fail(_ n:Int){failAt=n}
    func values()->[Data]{Array(rows.values)}
}
@MainActor private final class PurchaseService:LitePurchaseService {
    let origin=URL(string:"https://synthetic.invalid")!
    var owner="synthetic-device",token=purchaseToken,environment="Sandbox",calls=0,contexts=0,fail=false,wrongAck=false,expired=false
    var beforeConfirm: (() async -> Void)?
    var afterConfirm:(()->Void)?
    var confirmationError: LitePurchaseFailure?
    var appRejectedAtConfirmation = false
    var generation = 0
    var issuedAt = purchaseNow
    var account = String(repeating:"a",count:64)
    func installation() async throws ->String{owner}
    var beforeExistingLookup: (() async -> Void)?
    var lookups = [String]()
    func context(operation:String, existingOnly: Bool = false) async throws ->LitePurchaseContext {
        if existingOnly { lookups.append(operation); await beforeExistingLookup?() }
        contexts+=1
        return LitePurchaseContext(v:1,operation:operation,installation:owner,account_sha256:account,
            app_account_token:token,registration_sha256:String(repeating:"b",count:64),scope_sha256:String(repeating:"c",count:64),
            product_id:purchaseProduct,environment:environment,created_at:issuedAt-(expired ? 900:0),expires_at:issuedAt+(expired ? 0:900))
    }
    func confirm(_ c:LitePurchaseContext,event:LitePurchaseEvent) async throws ->LitePurchaseAcknowledgment {
        calls+=1
        await beforeConfirm?()
        if appRejectedAtConfirmation { throw LiteAppVerificationFailure.rejected }
        if let confirmationError { throw confirmationError }
        if fail { throw LitePurchaseFailure.unavailable }
        afterConfirm?()
        return LitePurchaseAcknowledgment(v:1,state:"associated",account_sha256:c.account_sha256,
            app_account_token:wrongAck ? "other":c.app_account_token,transaction_id:event.transaction,
            original_transaction_id:event.original,product_id:event.product,environment:event.environment,
            association_sha256:String(repeating:"d",count:64))
    }
}
@MainActor private final class PurchaseProvider:LitePurchaseProvider {
    var supportsNewSubscriptions = true
    var outcome=LitePurchaseOutcome.completed(event()),pending=[LitePurchaseEvent](),restored=[LitePurchaseEvent]()
    var purchases=0,finishes=0,restoreCalls=0,requestedToken:UUID?,failFinish=false
    var beforePurchase:(()async throws->Void)?,beforeFinish:(()async throws->Void)?
    var continuation:AsyncStream<LitePurchaseUpdate>.Continuation?
    var catalog: LiteMonthlyOffer? = nativeTestOffer
    var lookups = 0, unfinishedReads = 0
    var beforeKnown: (() -> Void)?
    var duringKnownRead: (() async throws -> Void)?
    private(set) var knownReads = 0
    var afterPayment: (() -> Void)?
    var duringRestore: (() -> Void)?
    var duringUnfinished: (() async -> Void)?
    var overlapExpiry: Date?
    func unfinishedEntitlementDeadline(for event: LitePurchaseEvent) -> Date? {
        guard restored.contains(event), pending.contains(event) else { return nil }
        return overlapExpiry
    }
    var finishedExpiry: Date?
    func finishedEntitlementDeadline(for e: LitePurchaseEvent) -> Date? {
        guard restored.contains(e), !pending.contains(e) else { return nil }
        return finishedExpiry
    }
    func knownPurchases() async throws -> [LitePurchaseEvent] {
        knownReads += 1
        beforeKnown?()
        try await duringKnownRead?()
        return pending + restored
    }
    func monthlyOffer() async throws -> LiteMonthlyOffer {
        lookups += 1
        guard let catalog else { throw LitePurchaseFailure.unavailable }
        return catalog
    }
    func purchase(offer: LiteMonthlyOffer, token: UUID, checkAccount: @MainActor () throws -> Void) async throws -> LitePurchaseOutcome {
        XCTAssertEqual(offer, catalog)
        try await beforePurchase?()
        try checkAccount()
        purchases+=1;requestedToken=token
        if case .completed(let e)=outcome{pending=[e]}
        afterPayment?()
        return outcome
    }
    func restore() async throws ->[LitePurchaseEvent]{restoreCalls+=1;duringRestore?();return restored}
    func unfinished() async throws ->[LitePurchaseEvent]{unfinishedReads += 1; await duringUnfinished?(); return pending}
    func updates()->AsyncStream<LitePurchaseUpdate>{AsyncStream{continuation=$0}}
    func finish(_ e:LitePurchaseEvent)async throws {
        try await beforeFinish?()
        if failFinish { throw LitePurchaseFailure.unavailable }
        finishes += 1
        pending.removeAll { $0.sameTransaction(as: e) }
    }
}
@MainActor final class LitePurchaseBridgeTests:XCTestCase {
    private func setup()->(PurchaseService,PurchaseProvider,PurchaseJournal,LiteNativePurchaseStore){
        let s=PurchaseService(),p=PurchaseProvider(),j=PurchaseJournal()
        return(s,p,j,LiteNativePurchaseStore(service:s,provider:p,journal:j,accountGeneration:{s.generation},now:{Date(timeIntervalSince1970:Double(purchaseNow))}))
    }

    private func assertScopedPurchaseFeedback(_ outcome: LitePurchaseOutcome, hint: String,
                                               confirmFails: Bool = false, invalidContext: Bool = false) async throws {
        let (service, provider, _, store) = setup()
        let accountA = LiteNativeSession.PurchaseAccount(generation: service.generation, token: service.token)
        service.fail = confirmFails
        service.expired = invalidContext
        provider.outcome = outcome
        await store.loadOffer()
        try await store.purchase(accepting: XCTUnwrap(store.offer), for: accountA)
        XCTAssertTrue(store.message(for: accountA)?.contains(hint) == true, store.message)
        let other = "20000000-0000-4000-8000-000000000001"
        XCTAssertNil(store.message(for: .init(generation: accountA.generation, token: other)))
        XCTAssertNil(store.message(for: .init(generation: accountA.generation + 1, token: accountA.token)))
        service.generation += 1
        service.token = other
        let accountB = LiteNativeSession.PurchaseAccount(generation: service.generation, token: other)
        await store.observePurchases(accountToken: accountB.token)
        defer { store.stopObserving() }
        for locale in ["zh-Hant", "en"] {
            XCTAssertNil(store.presentedMessage(for: accountB, at: Date(), locale: Locale(identifier: locale)))
        }
        XCTAssertEqual(service.calls, confirmFails ? 1 : 0)
        XCTAssertEqual(provider.purchases, invalidContext ? 0 : 1)
        XCTAssertEqual(provider.finishes, 0)
        XCTAssertEqual(provider.pending.count, confirmFails ? 1 : 0)
    }

    func testPendingMessageIsScopedToInitiatingAccount() async throws {
        try await assertScopedPurchaseFeedback(.pending, hint: "等待核准")
    }

    func testCancellationMessageIsScopedToInitiatingAccount() async throws {
        try await assertScopedPurchaseFeedback(.cancelled, hint: "已取消購買")
    }

    func testAssociationFailureStaysWithPurchaserAndRetainsUnfinishedTransaction() async throws {
        try await assertScopedPurchaseFeedback(.completed(event()), hint: "購買關聯尚未確認", confirmFails: true)
    }

    func testContextFailureDoesNotFollowAnotherAccountOrStartPayment() async throws {
        try await assertScopedPurchaseFeedback(.pending, hint: "尚未向 Apple 發起購買", invalidContext: true)
    }

    func testProgressSeparatesPurchaseRestoreExplicitCheckAndBackgroundObservation() async {
        let (_, provider, _, store) = setup()
        var seen: [String?] = []
        provider.beforePurchase = { seen.append(store.activity?.progress) }
        provider.duringRestore = { seen.append(store.activity?.progress) }
        provider.duringUnfinished = {
            XCTAssertTrue(store.busy)
            seen.append(store.activity?.progress)
        }
        await store.purchaseDisplayedTestOffer()
        await store.restore()
        await store.reconcile()
        await store.reconcile(reportEmpty: false)
        XCTAssertEqual(seen, ["正在處理訂閱…", "正在恢復既有訂閱…", "正在查詢未完成的交易…", "正在查看既有訂閱，完成後即可操作。"])
        XCTAssertFalse(store.busy)
        XCTAssertNil(store.activity)
        XCTAssertEqual(provider.purchases, 1)
        XCTAssertEqual(provider.restoreCalls, 1)
    }

    func testOfferCanLoadWhileBackgroundCheckKeepsPaymentAndRestoreLocked() async {
        let (service, provider, journal, store) = setup()
        provider.duringUnfinished = {
            XCTAssertEqual(store.activity, .observingTransactions)
            await store.loadOffer()
            XCTAssertEqual(store.offer, nativeTestOffer)
            await store.purchase(accepting: nativeTestOffer)
            await store.restore()
            XCTAssertEqual(store.activity, .observingTransactions)
        }

        await store.observePurchases(accountToken: purchaseToken)
        store.stopObserving()
        XCTAssertNil(store.activity)
        XCTAssertEqual(provider.lookups, 1)
        XCTAssertEqual(provider.purchases, 0)
        XCTAssertEqual(provider.restoreCalls, 0)
        XCTAssertEqual(service.contexts, 0)
        let rows = await journal.values()
        XCTAssertTrue(rows.isEmpty)
    }

    func testKnownTransactionFoundDuringPurchaseSwitchesToCheckingWithoutNewPayment() async {
        let (_, provider, _, store) = setup()
        provider.pending = [event()]
        provider.beforeFinish = { XCTAssertEqual(store.activity?.progress, "正在查詢未完成的交易…") }
        await store.purchaseDisplayedTestOffer()
        XCTAssertEqual(provider.purchases, 0)
        XCTAssertEqual(provider.finishes, 1)
        XCTAssertNil(store.activity)
    }

    func testSecondTapWithUnfinishedTransactionReconcilesWithoutBuyingAgain() async {
        let (service, provider, _, store) = setup()
        service.fail = true
        await store.purchaseDisplayedTestOffer()
        XCTAssertEqual(provider.purchases, 1)
        XCTAssertFalse(provider.pending.isEmpty)
        service.fail = false
        await store.purchaseDisplayedTestOffer()
        XCTAssertEqual(provider.purchases, 1)
        XCTAssertEqual(provider.finishes, 1)
        XCTAssertEqual(service.calls, 2)
    }

    func testCachedFinishedReceiptCannotConfirmRestoreForDifferentServiceToken() async {
        let (service, provider, _, store) = setup()
        await store.purchaseDisplayedTestOffer()
        XCTAssertEqual(provider.finishes, 1)
        provider.restored = [event()]
        service.token = "20000000-0000-4000-8000-000000000001"
        await store.restore()
        XCTAssertTrue(store.message.contains("不符"), store.message)
        XCTAssertEqual(service.calls, 1)
        XCTAssertEqual(provider.finishes, 1)
    }

    func testCatalogLoadNeverStartsPaymentOrContactsTheService() async {
        let (service, provider, journal, store) = setup()
        await store.purchase(accepting: nativeTestOffer)
        XCTAssertEqual(provider.lookups, 0)
        await store.loadOffer()
        XCTAssertEqual(store.offer, nativeTestOffer)
        XCTAssertEqual(provider.lookups, 1)
        XCTAssertEqual(provider.purchases, 0)
        XCTAssertEqual(service.contexts, 0)
        let rows = await journal.values()
        XCTAssertTrue(rows.isEmpty)
    }

    func testAccountSwitchDuringEntitlementLookupCannotStartPaymentForNewAccount() async {
        let (service, provider, _, store) = setup()
        let secondToken = "20000000-0000-4000-8000-000000000001"
        provider.beforeKnown = {
            service.generation += 1
            service.token = secondToken
            provider.outcome = .completed(event(secondToken))
        }
        await store.purchaseDisplayedTestOffer()
        XCTAssertEqual(provider.purchases, 0)
        XCTAssertNil(provider.requestedToken)
        XCTAssertEqual(service.calls, 0)
        XCTAssertEqual(provider.finishes, 0)
    }

    func testSignOutDuringFinalStorefrontCheckCannotOpenPayment() async {
        let (service, provider, _, store) = setup()
        provider.beforePurchase = { service.generation += 1 }
        await store.purchaseDisplayedTestOffer()
        XCTAssertEqual(provider.purchases, 0)
        XCTAssertEqual(service.calls, 0)
        XCTAssertEqual(provider.finishes, 0)
    }

    func testNewAccountMustAcceptItsOwnOfferAfterASwitch() async {
        let (service, provider, _, store) = setup()
        await store.loadOffer()
        let previous = LiteNativeSession.PurchaseAccount(generation: 0, token: purchaseToken)
        service.generation = 1
        service.token = "20000000-0000-4000-8000-000000000001"
        provider.outcome = .completed(event(service.token))
        await store.purchase(accepting: nativeTestOffer, for: previous)
        XCTAssertEqual(provider.purchases, 0)
        XCTAssertEqual(service.contexts, 0)
        let current = LiteNativeSession.PurchaseAccount(generation: 1, token: service.token)
        await store.purchase(accepting: nativeTestOffer, for: current)
        XCTAssertEqual(provider.purchases, 1)
        XCTAssertEqual(provider.requestedToken?.uuidString.lowercased(), service.token)
        XCTAssertEqual(service.calls, 1)
        XCTAssertEqual(provider.finishes, 1)
    }

    func testDisplayedAccountTokenMustMatchBeforePurchaseOrRestore() async {
        let (service, provider, journal, store) = setup()
        let displayed = LiteNativeSession.PurchaseAccount(generation: service.generation,
            token: "20000000-0000-4000-8000-000000000001")
        await store.loadOffer()
        await store.purchase(accepting: nativeTestOffer, for: displayed)
        await store.restore(for: displayed)
        XCTAssertEqual(provider.purchases, 0)
        XCTAssertEqual(provider.restoreCalls, 0)
        XCTAssertEqual(service.calls, 0)
        let saved = await journal.values()
        XCTAssertTrue(saved.isEmpty)
    }

    func testChangeAfterPaymentLeavesTransactionForOriginalAccountToFinishOnce() async {
        let (service, provider, _, store) = setup()
        provider.afterPayment = { service.generation += 1 }
        await store.purchaseDisplayedTestOffer()
        XCTAssertEqual(provider.pending, [event()])
        XCTAssertEqual(service.calls, 0)
        XCTAssertEqual(provider.finishes, 0)
        await store.observePurchases(accountToken: "20000000-0000-4000-8000-000000000001")
        XCTAssertEqual(service.calls, 0)
        await store.observePurchases(accountToken: purchaseToken)
        await store.observePurchases(accountToken: purchaseToken)
        XCTAssertEqual(provider.purchases, 1)
        XCTAssertEqual(service.calls, 1)
        XCTAssertEqual(provider.finishes, 1)
        XCTAssertTrue(provider.pending.isEmpty)
        store.stopObserving()
    }

    func testAccountChangeDuringRestoreLeavesOriginalTransactionAvailable() async {
        let (service, provider, _, store) = setup()
        provider.restored = [event()]
        provider.duringRestore = { service.generation += 1 }
        await store.restore()
        XCTAssertTrue(store.message.contains("帳號已變更"))
        XCTAssertEqual(service.calls, 0)
        XCTAssertEqual(provider.finishes, 0)
        provider.duringRestore = nil
        await store.restore()
        XCTAssertEqual(provider.purchases, 0)
        XCTAssertEqual(service.calls, 1)
        XCTAssertEqual(provider.finishes, 1)
    }
    func testUnregisteredPreviewReadsOnlyCatalogEvenWithAnUnfinishedPurchase() async {
        let (service, provider, journal, store) = setup()
        provider.pending = [event()]
        await store.observePurchases(accountToken: nil)
        await store.loadOffer()
        await Task.yield()
        XCTAssertEqual(store.offer, nativeTestOffer)
        XCTAssertNil(provider.continuation)
        XCTAssertEqual(provider.unfinishedReads, 0)
        XCTAssertEqual(provider.purchases, 0)
        XCTAssertEqual(provider.restoreCalls, 0)
        XCTAssertEqual(service.contexts, 0)
        XCTAssertEqual(service.calls, 0)
        let saved = await journal.values()
        XCTAssertTrue(saved.isEmpty)
        provider.catalog = nil
        await store.observePurchases(accountToken: nil)
        await store.loadOffer()
        XCTAssertNil(store.offer)
        XCTAssertEqual(provider.lookups, 2)
        XCTAssertEqual(provider.unfinishedReads, 0)
        XCTAssertEqual(provider.pending.count, 1)
    }

    func testPlanPagePendingPurchaseCheckCompletesOnlyTheDisplayedAccountsTransaction() async throws {
        let (service, provider, journal, store) = setup()
        let account = LiteNativeSession.PurchaseAccount(generation: service.generation, token: purchaseToken)
        let foreign = event("20000000-0000-4000-8000-000000000001", transaction: "124")
        let current = event()
        provider.pending = [foreign, current]
        await store.reconcile(for: account)
        XCTAssertEqual(service.contexts, 1)
        XCTAssertEqual(service.calls, 1)
        XCTAssertEqual(provider.finishes, 1)
        XCTAssertEqual(provider.pending, [foreign])
        XCTAssertTrue(store.message(for: account)?.contains("關聯已確認") == true, store.message)
        let rows = try await journal.values().map { try JSONDecoder().decode(LitePurchaseCheckpoint.self, from: $0) }
        XCTAssertEqual(rows.compactMap(\.event), [current])
        XCTAssertEqual(rows.compactMap(\.acknowledgment).map(\.transaction_id), [current.transaction])

        await store.reconcile(for: account)
        XCTAssertEqual(store.message(for: account), "目前服務帳號沒有待完成的交易。若已訂閱，請按「恢復購買」。")
        XCTAssertNil(store.message(for: .init(generation: account.generation, token: foreign.token)))
        XCTAssertEqual(provider.pending, [foreign])
        XCTAssertEqual(service.contexts, 1)
        XCTAssertEqual(service.calls, 1)
        XCTAssertEqual(provider.purchases + provider.restoreCalls, 0)
    }

    func testPlanPagePendingPurchaseCheckStopsWhenTheDisplayedAccountChanges() async {
        let (service, provider, _, store) = setup()
        let previous = LiteNativeSession.PurchaseAccount(generation: service.generation, token: purchaseToken)
        provider.pending = [event()]
        provider.duringUnfinished = { service.generation += 1 }
        await store.reconcile(for: previous)
        provider.duringUnfinished = nil
        await store.reconcile(for: previous)
        XCTAssertEqual(provider.unfinishedReads, 1)
        XCTAssertEqual(service.contexts, 0)
        XCTAssertEqual(service.calls, 0)
        XCTAssertEqual(provider.finishes, 0)
        XCTAssertEqual(provider.pending.count, 1)
    }

    func testUnscopedPendingCheckStillReportsAnUnmatchedPurchaseWithoutFinishingIt() async {
        let (service, provider, _, store) = setup()
        let foreign = event("20000000-0000-4000-8000-000000000001", transaction: "124")
        provider.pending = [foreign, event()]
        await store.reconcile()
        XCTAssertTrue(store.message.contains("購買與目前服務帳號不符"))
        XCTAssertEqual(service.calls, 0)
        XCTAssertEqual(provider.finishes, 0)
        XCTAssertEqual(provider.pending.count, 2)
    }

    func testAutomaticCatchUpIgnoresAnotherAccountsTransactionBeforeAValidOne() async {
        let (service, provider, journal, store) = setup()
        let foreign = event("20000000-0000-4000-8000-000000000001", transaction: "124")
        provider.pending = [foreign]
        await store.observePurchases(accountToken: purchaseToken)
        let rows = await journal.values()
        XCTAssertTrue(rows.isEmpty)
        XCTAssertEqual(service.contexts, 0)
        XCTAssertEqual(provider.finishes, 0)
        provider.pending = [foreign, event()]
        await store.observePurchases(accountToken: purchaseToken)
        XCTAssertEqual(service.contexts, 1)
        XCTAssertEqual(service.calls, 1)
        XCTAssertEqual(provider.finishes, 1)
        XCTAssertEqual(provider.pending, [foreign])
        XCTAssertEqual(provider.purchases + provider.restoreCalls, 0)
        store.stopObserving()
    }

    func testStopAfterServerConfirmationRecoversReceiptWithoutConfirmingTwice() async throws {
        let (service, provider, journal, store) = setup()
        let approved = event()
        service.afterConfirm = { store.stopObserving() }
        store.startObserving(accountToken: purchaseToken)
        provider.pending = [approved]
        provider.continuation?.yield(.event(approved))
        var acknowledged = false
        for _ in 0..<100 {
            let rows = try await journal.values().map { try JSONDecoder().decode(LitePurchaseCheckpoint.self, from: $0) }
            acknowledged = rows.contains { $0.acknowledgment != nil && !$0.finished }
            if acknowledged { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(acknowledged)
        XCTAssertEqual(service.calls, 1)
        XCTAssertEqual(provider.finishes, 0)
        service.afterConfirm = nil
        await store.observePurchases(accountToken: purchaseToken)
        XCTAssertEqual(service.calls, 1)
        XCTAssertEqual(provider.finishes, 1)
        store.stopObserving()
    }

    func testPriceAndStorefrontChangesRequireFreshUserActionBeforePurchase() async {
        for changed in [
            LiteMonthlyOffer(name: "Plus", displayPrice: "NT$90", price: 90, currency: "TWD", storefront: "143486"),
            LiteMonthlyOffer(name: nativeTestOffer.name, displayPrice: nativeTestOffer.displayPrice,
                price: nativeTestOffer.price, currency: nativeTestOffer.currency, storefront: "other-storefront")
        ] {
            let (service, provider, journal, store) = setup()
            await store.loadOffer()
            provider.catalog = changed
            await store.purchase(accepting: nativeTestOffer)
            XCTAssertEqual(store.offer, changed)
            XCTAssertTrue(store.message.contains("變更"))
            await store.purchase(accepting: nativeTestOffer)
            XCTAssertEqual(service.contexts, 0)
            XCTAssertEqual(provider.purchases, 0)
            let rows = await journal.values()
            XCTAssertTrue(rows.isEmpty)
            await store.purchase(accepting: changed)
            XCTAssertEqual(provider.purchases, 1)
            XCTAssertEqual(service.calls, 1)
        }
    }

    func testRestoreOnlyDeviceRefusesNewPurchasesBeforeAndAfterSignInButCanRestore() async {
        let (service, provider, journal, store) = setup()
        provider.supportsNewSubscriptions = false
        let account = LiteNativeSession.PurchaseAccount(generation: service.generation, token: service.token)
        await store.loadOffer()
        XCTAssertNil(store.offer)
        await store.purchase(accepting: nativeTestOffer)
        await store.purchase(accepting: nativeTestOffer, for: account)
        XCTAssertEqual(store.message(for: account), LiteNativePurchaseStore.restoreOnlyMessage)
        XCTAssertEqual(provider.lookups + provider.knownReads + provider.purchases, 0)
        XCTAssertEqual(service.contexts + service.calls, 0)
        let rows = await journal.values()
        XCTAssertTrue(rows.isEmpty)
        provider.restored = [event()]
        await store.restore(for: account)
        XCTAssertEqual(provider.restoreCalls, 1)
        XCTAssertEqual(provider.finishes, 1)
        XCTAssertEqual(service.calls, 1)
        XCTAssertEqual(provider.purchases, 0)
        XCTAssertEqual(store.confirmedUpdates, 1)
    }

    func testRestoreOnlyDeviceRejectsStaleQuoteAndRechecksBeforePayment() async {
        for changeDuringPayment in [false, true] {
            let (service, provider, _, store) = setup()
            await store.loadOffer()
            XCTAssertEqual(store.offer, nativeTestOffer)
            if changeDuringPayment {
                provider.beforePurchase = { [weak provider] in provider?.supportsNewSubscriptions = false }
            } else {
                provider.supportsNewSubscriptions = false
            }
            await store.purchase(accepting: nativeTestOffer)
            XCTAssertEqual(store.message, LiteNativePurchaseStore.restoreOnlyMessage)
            XCTAssertNil(store.offer)
            XCTAssertEqual(provider.purchases + service.calls, 0)
            XCTAssertEqual(service.contexts, changeDuringPayment ? 1 : 0)
        }
    }

    func testSubscriptionGuideAndDestinationMatchCaptureCapabilityInBothLanguages() throws {
        for language in ["zh-Hant", "en"] {
            let locale = Locale(identifier: language)
            let restricted = LiteHelpTopic.topics(personal: true, locale: locale, canCapture: false)
            let full = LiteHelpTopic.topics(personal: true, locale: locale, canCapture: true)
            let topic = try XCTUnwrap(LiteHelpTopic.matches("restore purchases", in: restricted).first)
            XCTAssertEqual(topic.id, "subscription")
            let title = LiteNativePurchaseView.title(canCapture: false, locale: locale)
            XCTAssertEqual(title, language == "en" ? "Restore and manage subscriptions" : "恢復與管理訂閱")
            XCTAssertEqual(topic.title, title)
            XCTAssertTrue(topic.path.hasSuffix(title))
            XCTAssertTrue(topic.steps.contains(language == "en" ? "can’t capture new records or start a new subscription" : "無法拍攝新紀錄或開始新訂閱"))
            let normal = try XCTUnwrap(full.first { $0.id == "subscription" })
            XCTAssertTrue(normal.path.hasSuffix(LiteNativePurchaseView.title(canCapture: true, locale: locale)))
            XCTAssertNotEqual(topic.steps, normal.steps)
            XCTAssertEqual(restricted.map(\.id), full.map(\.id))
        }
    }

    #if targetEnvironment(simulator)
    func testRealStoreKitAdapterRefusesUnsupportedCameraBeforeStoreKitRequests() async throws {
        for environment: LiteNativePurchaseEnvironment in [.sandbox, .production] {
            let provider = LiteStoreKitPurchaseProvider(serviceEnvironment: environment)
            XCTAssertFalse(provider.supportsNewSubscriptions)
            do {
                _ = try await provider.monthlyOffer()
                XCTFail("A device without LiDAR requested a monthly offer")
            } catch LitePurchaseFailure.captureUnavailable {}
            do {
                _ = try await provider.purchase(offer: nativeTestOffer, token: UUID()) {
                    XCTFail("The payment path was reached")
                }
                XCTFail("A new purchase was allowed")
            } catch LitePurchaseFailure.captureUnavailable {}
        }
    }
    #endif

    func testMissingPriceBlocksNewPurchaseButExplicitRestoreStillWorks() async {
        let (service, provider, _, store) = setup()
        await store.loadOffer()
        provider.catalog = nil
        await store.purchase(accepting: nativeTestOffer)
        XCTAssertNil(store.offer)
        XCTAssertEqual(service.contexts, 0)
        provider.restored = [event()]
        await store.restore()
        XCTAssertEqual(provider.restoreCalls, 1)
        XCTAssertEqual(service.calls, 1)
        XCTAssertEqual(provider.purchases, 0)
    }

    func testExistingEntitlementWithSameTokenIsReconciledWithoutOpeningPayment() async {
        let (service, provider, _, store) = setup()
        provider.restored = [event()]
        await store.purchaseDisplayedTestOffer()
        XCTAssertEqual(provider.restoreCalls, 0)
        XCTAssertEqual(provider.purchases, 0)
        XCTAssertEqual(provider.finishes, 1)
        XCTAssertEqual(service.calls, 1)
        await store.purchaseDisplayedTestOffer()
        XCTAssertEqual(service.calls, 1)
        XCTAssertEqual(provider.finishes, 1)
        XCTAssertEqual(provider.purchases, 0)
    }

    func testCachedReceiptCannotBeReusedByAnotherAccountHashWithSameToken() async {
        let (service, provider, journal, store) = setup()
        await store.purchaseDisplayedTestOffer()
        provider.restored = [event()]
        service.account = String(repeating: "e", count: 64)
        await store.restore()
        XCTAssertTrue(store.message.contains("不符"))
        let completed = await journal.values().compactMap { try? JSONDecoder().decode(LitePurchaseCheckpoint.self, from: $0) }.filter { $0.finished }
        XCTAssertEqual(completed.count, 1)
        XCTAssertEqual(completed.first?.context.account_sha256, String(repeating: "a", count: 64))
        XCTAssertEqual(provider.finishes, 1)
    }

    func testSubscribeFindingAFinishedEntitlementOffersRestoreInsteadOfNewPayment() async {
        let (service, provider, _, store) = setup()
        provider.restored = [event()]
        service.fail = true
        await store.purchaseDisplayedTestOffer()
        XCTAssertTrue(store.message.contains("再按「恢復購買」"), store.message)
        XCTAssertEqual(provider.purchases + provider.restoreCalls + provider.finishes, 0)
        XCTAssertEqual(service.calls, 1)
        service.fail = false
        await store.restore()
        XCTAssertEqual(service.calls, 2)
        XCTAssertEqual(provider.finishes, 1)
        XCTAssertEqual(provider.purchases, 0)
    }

    func testSecondTapWhileStoreKitIsStartingCannotOpenAnotherPurchase() async {
        let (service, provider, _, store) = setup()
        await store.loadOffer()
        provider.beforePurchase = { await store.purchase(accepting: nativeTestOffer) }
        await store.purchase(accepting: nativeTestOffer)
        XCTAssertEqual(provider.purchases, 1)
        XCTAssertEqual(service.calls, 1)
        XCTAssertEqual(service.contexts, 1)
    }
    func testRestoreAfterTestFlightUpgradeAssociatesOnlyCurrentEnvironmentWithoutANewPurchase() async {
        let selector = LiteStoreKitPurchaseProvider(serviceEnvironment: .production)
        let old = event(environment: "Sandbox", transaction: "101")
        let current = event(environment: "Production", transaction: "202")
        for (arrivals, count) in [([old, current], 1), ([old], 0)] {
            let (service, provider, journal, store) = setup()
            service.environment = "Production"
            // Synthesize the signed environment values at the StoreKit trust boundary;
            // the product selector, restore, validations, and checkpoint use their real implementations.
            provider.restored = arrivals.compactMap { candidate in
                selector.existingEvent(verifiedEnvironment: .init(rawValue: candidate.environment)) { candidate }
            }
            await store.restore()
            XCTAssertEqual(service.calls, count)
            XCTAssertEqual(store.confirmedUpdates, count)
            XCTAssertEqual(provider.finishes, count)
            XCTAssertEqual(provider.purchases, 0)
            XCTAssertEqual(provider.restoreCalls, 1)
            let rows = await journal.values()
            let saved = rows.compactMap { try? JSONDecoder().decode(LitePurchaseCheckpoint.self, from: $0) }
            XCTAssertFalse(saved.contains { $0.event?.transaction == old.transaction })
            if count == 1 { XCTAssertTrue(saved.contains { $0.event?.transaction == current.transaction }) }
        }
    }

    func testMixedAccountRestoreBatchDoesNotFinishItsFirstValidEvent() async {
        let (service, provider, _, store) = setup()
        provider.restored = [event(), event("20000000-0000-4000-8000-000000000001")]
        await store.restore()
        XCTAssertEqual(service.calls, 0)
        XCTAssertEqual(provider.finishes, 0)
        XCTAssertEqual(provider.purchases, 0)
        XCTAssertTrue(store.message.contains("不符"))
    }

    func testReconcileAfterFinishFailureRechecksOriginalAccountWithExistingOperationOnly() async throws {
        let (service, provider, journal, store) = setup()
        provider.failFinish = true
        await store.purchaseDisplayedTestOffer()
        let rows = await journal.values()
        let acknowledged = try XCTUnwrap(rows.compactMap {
            try? JSONDecoder().decode(LitePurchaseCheckpoint.self, from: $0)
        }.first { $0.acknowledgment != nil })
        provider.failFinish = false
        service.token = "20000000-0000-4000-8000-000000000001"
        await store.reconcile()
        XCTAssertEqual(provider.finishes, 0)
        XCTAssertTrue(store.message.contains("不符"))
        service.token = purchaseToken
        await store.reconcile()
        XCTAssertEqual(service.lookups, [acknowledged.context.operation, acknowledged.context.operation])
        XCTAssertEqual(provider.finishes, 1)
        XCTAssertEqual(provider.purchases, 1)
        XCTAssertEqual(service.calls, 1)
    }
    func testPurchaseUsesServerTokenSavesContextAndAcknowledgmentBeforeFinish()async throws {
        let(s,p,j,m)=setup()
        p.beforePurchase={let count=await j.values().count;XCTAssertEqual(count,1)}
        p.beforeFinish={
            let records=try await j.values().map{try JSONDecoder().decode(LitePurchaseCheckpoint.self,from:$0)}
            XCTAssertEqual(records.filter{$0.acknowledgment != nil}.count,1)
        }
        await m.purchaseDisplayedTestOffer();XCTAssertEqual(p.requestedToken?.uuidString.lowercased(),purchaseToken)
        XCTAssertEqual(s.calls,1);XCTAssertEqual(p.finishes,1);XCTAssertTrue(m.message.contains("不會重設"))
    }
    func testContextJournalFailurePreventsStoreKitPurchase()async {
        let(s,p,j,m)=setup();await j.fail(1);await m.purchaseDisplayedTestOffer();XCTAssertEqual(p.purchases,0);XCTAssertEqual(s.calls,0)
    }
    func testEventJournalFailureDoesNotConfirmOrFinish()async {
        let(s,p,j,m)=setup();await j.fail(2);await m.purchaseDisplayedTestOffer();XCTAssertEqual(s.calls,0);XCTAssertEqual(p.finishes,0)
        await m.reconcile();XCTAssertEqual(s.calls,1);XCTAssertEqual(p.finishes,1)
    }
    func testLostServerReplyRetainsSameContextOnRestart()async {
        let(s,p,j,m)=setup();s.fail=true;await m.purchaseDisplayedTestOffer();XCTAssertEqual(p.finishes,0)
        XCTAssertTrue(m.message.contains("核對未完成購買"), m.message)
        s.fail=false;let restarted=LiteNativePurchaseStore(service:s,provider:p,journal:j,accountGeneration:{s.generation})
        await restarted.reconcile();XCTAssertEqual(s.contexts,1);XCTAssertEqual(p.purchases,1);XCTAssertEqual(p.finishes,1)
    }
    func testAckJournalFailureRetriesServerButNeverPurchasesAgain()async {
        let(s,p,j,m)=setup();await j.fail(3);await m.purchaseDisplayedTestOffer();XCTAssertEqual(p.finishes,0)
        await m.reconcile();XCTAssertEqual(s.calls,2);XCTAssertEqual(p.purchases,1);XCTAssertEqual(p.finishes,1)
    }
    func testFinishFailureRetriesFromDurableAckWithoutAnotherConfirm()async {
        let(s,p,_,m)=setup();p.failFinish=true;await m.purchaseDisplayedTestOffer();p.failFinish=false;await m.reconcile()
        XCTAssertEqual(s.calls,1);XCTAssertEqual(p.finishes,1)
    }
    func testRestoreSameTransactionWithFreshJWSKeepsAcknowledgment()async {
        let(s,p,_,m)=setup();await m.purchaseDisplayedTestOffer();p.restored=[event(signed:"new-signature-same-transaction")]
        await m.restore();XCTAssertEqual(s.calls,1);XCTAssertEqual(p.finishes,1);XCTAssertEqual(p.restoreCalls,1)
    }
    func testForeignTokenDoesNotConfirmOrFinish()async {
        let(s,p,_,m)=setup();p.outcome = .completed(event("20000000-0000-4000-8000-000000000001"))
        await m.purchaseDisplayedTestOffer();XCTAssertEqual(s.calls,0);XCTAssertEqual(p.finishes,0);XCTAssertTrue(m.message.contains("不符"))
    }
    func testWrongServerAcknowledgmentNeverFinishes()async {
        let(s,p,_,m)=setup();s.wrongAck=true;await m.purchaseDisplayedTestOffer();XCTAssertEqual(p.finishes,0)
    }
    func testChangedInstallationAfterReplyCannotFinish()async {
        let(s,p,_,m)=setup();s.afterConfirm={s.owner="changed"};await m.purchaseDisplayedTestOffer();XCTAssertEqual(p.finishes,0)
    }
    func testPendingDoesNotConfirmUntilUpdate()async throws {
        let(s,p,_,m)=setup();p.outcome = .pending;await m.purchaseDisplayedTestOffer();XCTAssertEqual(s.calls,0);XCTAssertEqual(p.finishes,0)
        m.startObserving(accountToken: purchaseToken);await Task.yield();p.continuation?.yield(.event(event()))
        for _ in 0..<20 where p.finishes==0{try await Task.sleep(for:.milliseconds(10))}
        XCTAssertEqual(s.calls,1);XCTAssertEqual(p.finishes,1)
    }
    func testCancelKeepsServiceAndRecordsUnchanged()async {
        let(s,p,_,m)=setup();p.outcome = .cancelled;await m.purchaseDisplayedTestOffer();XCTAssertEqual(s.calls,0);XCTAssertEqual(p.finishes,0)
        XCTAssertTrue(m.message.contains("已取消"))
    }
    func testExpiredContextNeverStartsPurchase()async {
        let(s,p,_,m)=setup();s.expired=true;await m.purchaseDisplayedTestOffer();XCTAssertEqual(p.purchases,0)
    }
    func testTaskCancelledBeforePaymentNeverStartsCheckout() async {
        let (service, provider, _, store) = setup()
        provider.beforePurchase = { withUnsafeCurrentTask { $0?.cancel() } }
        let work = Task { @MainActor in await store.purchaseDisplayedTestOffer() }
        await work.value
        XCTAssertTrue(work.isCancelled)
        XCTAssertEqual(provider.purchases, 0)
        XCTAssertEqual(service.calls, 0)
        XCTAssertEqual(provider.finishes, 0)
        XCTAssertFalse(store.busy)
    }

    @MainActor private final class CheckoutPage: ObservableObject {
        @Published var visible = true
        @Published var phase = ScenePhase.active
        @Published var tap: UUID?
        var mounted = false
    }

    private struct OfferScreen: View {
        @ObservedObject var page: CheckoutPage
        var body: some View {
            if page.visible {
                Text("Plus")
                    .modifier(LiteCheckoutLifetime(pending: $page.tap))
                    .environment(\.scenePhase, page.phase)
                    .onAppear { page.mounted = true }
            }
        }
    }

    @MainActor private func checkCheckoutExit(_ phase: ScenePhase?) async throws {
        let page = CheckoutPage()
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = UIHostingController(rootView: OfferScreen(page: page))
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        for _ in 0..<100 where !page.mounted { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(page.mounted)
        let (service, provider, _, store) = setup()
        await store.loadOffer()
        let tap = UUID()
        page.tap = tap
        provider.beforePurchase = {
            if let phase { page.phase = phase } else { page.visible = false }
            for _ in 0..<100 where page.tap != nil { try await Task.sleep(for: .milliseconds(20)) }
            XCTAssertNil(page.tap)
            // Returning to the same offer must never re-authorize the old request.
            page.phase = .active
            page.visible = true
        }
        await store.purchase(accepting: nativeTestOffer) { page.tap == tap }
        XCTAssertEqual(service.contexts, 1)
        XCTAssertEqual(provider.purchases, 0)
        XCTAssertEqual(service.calls, 0)
        XCTAssertEqual(provider.finishes, 0)
        XCTAssertFalse(store.busy)
        XCTAssertFalse(store.message.contains("核對未完成購買"))
        provider.beforePurchase = nil
        let freshTap = UUID()
        page.tap = freshTap
        await store.purchase(accepting: nativeTestOffer) { page.tap == freshTap }
        XCTAssertEqual(provider.purchases, 1)
        XCTAssertEqual(service.calls, 1)
        XCTAssertEqual(provider.finishes, 1)
    }

    func testLeavingOfferInvalidatesPendingTap() async throws { try await checkCheckoutExit(nil) }
    func testInactiveSceneInvalidatesPendingTap() async throws { try await checkCheckoutExit(.inactive) }
    func testBackgroundSceneInvalidatesPendingTap() async throws { try await checkCheckoutExit(.background) }

    func testLeavingOfferDuringApplePaymentStillFinishesTransaction() async {
        let (service, provider, _, store) = setup()
        await store.loadOffer()
        var visible = true
        provider.afterPayment = { visible = false }
        await store.purchase(accepting: nativeTestOffer) { visible }
        XCTAssertFalse(visible)
        XCTAssertEqual(provider.purchases, 1)
        XCTAssertEqual(service.calls, 1)
        XCTAssertEqual(provider.finishes, 1)
    }

    func testLeavingOfferDuringExistingPurchaseLookupStillReconcilesWithoutNewPayment() async {
        let (service, provider, _, store) = setup()
        await store.loadOffer()
        var visible = true
        provider.pending = [event()]
        provider.beforeKnown = { visible = false }
        await store.purchase(accepting: nativeTestOffer) { visible }
        XCTAssertFalse(visible)
        XCTAssertEqual(provider.purchases, 0)
        XCTAssertEqual(service.calls, 1)
        XCTAssertEqual(provider.finishes, 1)
    }

    func testStorefrontDelayAtExpiryRequiresAnotherTapAndNewContext() async {
        let service = PurchaseService(), provider = PurchaseProvider(), journal = PurchaseJournal()
        var time = purchaseNow
        let store = LiteNativePurchaseStore(service: service, provider: provider, journal: journal,
            accountGeneration: { service.generation }, now: { Date(timeIntervalSince1970: Double(time)) })
        provider.beforePurchase = { time += 900 }
        await store.purchaseDisplayedTestOffer()
        XCTAssertEqual(provider.purchases, 0)
        XCTAssertEqual(service.calls, 0)
        XCTAssertTrue(store.message.contains("逾時"), store.message)
        let english = LiteServiceCopy.text(store.message, locale: Locale(identifier: "en"))
        XCTAssertTrue(english.contains("expired"), english)
        provider.beforePurchase = nil
        service.issuedAt = time
        await store.purchaseDisplayedTestOffer()
        XCTAssertEqual(service.contexts, 2)
        XCTAssertEqual(provider.purchases, 1)
        XCTAssertEqual(service.calls, 1)
        XCTAssertEqual(provider.finishes, 1)
    }

    func testPaymentStartedBeforeExpiryCanFinishAfterExpiry() async {
        let service = PurchaseService(), provider = PurchaseProvider(), journal = PurchaseJournal()
        var time = purchaseNow
        let store = LiteNativePurchaseStore(service: service, provider: provider, journal: journal,
            accountGeneration: { service.generation }, now: { Date(timeIntervalSince1970: Double(time)) })
        provider.beforePurchase = { time += 899 }
        provider.afterPayment = { time += 3600 }
        await store.purchaseDisplayedTestOffer()
        XCTAssertEqual(provider.purchases, 1)
        XCTAssertEqual(service.calls, 1)
        XCTAssertEqual(provider.finishes, 1)
    }
    func testPurchaseContextFailureDoesNotClaimAPendingAppleTransaction() async {
        let (service, provider, _, store) = setup()
        service.expired = true
        await store.purchaseDisplayedTestOffer()
        XCTAssertEqual(provider.purchases, 0)
        XCTAssertEqual(service.calls, 0)
        XCTAssertTrue(store.message.contains("尚未向 Apple 發起購買"), store.message)
    }

    func testRestoreContextFailureReportsThatAppleWasNotQueried() async {
        let (service, provider, _, store) = setup()
        service.expired = true
        await store.restore()
        XCTAssertEqual(provider.restoreCalls, 0)
        XCTAssertEqual(service.calls, 0)
        XCTAssertTrue(store.message.contains("尚未向 Apple 查詢既有訂閱"), store.message)
    }

    func testFinishedEntitlementLinkFailureOffersRestoreAgainOnTheSameAccount() async throws {
        let (service, provider, journal, store) = setup()
        let account = LiteNativeSession.PurchaseAccount(generation: service.generation, token: service.token)
        // On a second installation a previously finished, active subscription
        // is visible in entitlements but absent from Apple's unfinished queue.
        provider.restored = [event()]
        service.fail = true
        await store.restore(for: account, currentAccount: { account })

        let hint = try XCTUnwrap(store.message(for: account))
        XCTAssertEqual(LiteServiceCopy.text(hint, locale: Locale(identifier: "zh_Hant_TW")),
                       "訂閱與服務帳號的關聯尚待確認。請稍後再按「恢復購買」。")
        XCTAssertEqual(LiteServiceCopy.text(hint, locale: Locale(identifier: "en_US")),
                       "The service hasn’t confirmed your existing subscription yet. Tap Restore Purchases again later.")
        XCTAssertNil(store.message(for: .init(generation: service.generation + 1, token: service.token)))
        XCTAssertEqual(provider.restoreCalls, 1)
        XCTAssertEqual(provider.finishes + provider.purchases + store.confirmedUpdates, 0)

        service.fail = false
        await store.reconcile()
        XCTAssertEqual(provider.unfinishedReads, 1)
        XCTAssertEqual(service.calls, 1)
        await store.restore(for: account, currentAccount: { account })

        let linked = try await journal.values().map { try JSONDecoder().decode(LitePurchaseCheckpoint.self, from: $0) }
            .filter { $0.event != nil }
        XCTAssertEqual(linked.count, 1)
        XCTAssertTrue(try XCTUnwrap(linked.first).finished)
        XCTAssertEqual(linked.first?.acknowledgment?.transaction_id, event().transaction)
        XCTAssertTrue(store.message(for: account)?.contains("關聯已確認") == true)
        XCTAssertEqual(service.calls, 2)
        XCTAssertEqual(provider.restoreCalls, 2)
        XCTAssertEqual(provider.finishes, 1)
        XCTAssertEqual(provider.purchases, 0)
    }

    func testFinishedAssociationHintBelongsToSameAccountGenerationUntilExpiryOrFreshEmptyRestore() async {
        let (service,provider,_,store)=setup()
        let now=Date(timeIntervalSince1970:Double(purchaseNow))
        let account=LiteNativeSession.PurchaseAccount(generation:service.generation,token:service.token)
        provider.restored=[event()]
        provider.finishedExpiry=now.addingTimeInterval(45)
        service.confirmationError = .associationServiceUnavailable
        await store.restore(for:account)
        XCTAssertTrue(store.awaitsAssociation(for:account,at:now))
        XCTAssertFalse(store.awaitsAssociation(for:account,at:now.addingTimeInterval(45)))
        XCTAssertFalse(store.awaitsAssociation(for:.init(generation:account.generation,token:UUID().uuidString.lowercased()),at:now))
        XCTAssertFalse(store.awaitsAssociation(for:.init(generation:account.generation+1,token:account.token),at:now))
        await store.reconcile()
        XCTAssertTrue(store.awaitsAssociation(for:account,at:now),"An empty unfinished queue cannot clear current entitlement evidence.")
        provider.restored=[]
        await store.restore(for:account)
        XCTAssertFalse(store.awaitsAssociation(for:account,at:now))
        XCTAssertEqual(provider.purchases+provider.finishes+store.confirmedUpdates,0)
    }

    func testRelaunchFindsOriginalFinishedEntitlementAwaitingExplicitRestoreWithoutStartingAppleAgain() async throws {
        let (service, provider, journal, first) = setup()
        let now = Date(timeIntervalSince1970: Double(purchaseNow))
        let account = LiteNativeSession.PurchaseAccount(generation: service.generation, token: service.token)
        provider.restored = [event()]
        provider.finishedExpiry = now.addingTimeInterval(120)
        service.confirmationError = .associationServiceUnavailable
        await first.restore(for: account)
        XCTAssertTrue(first.awaitsAssociation(for: account, at: now))

        let restarted = LiteNativePurchaseStore(service: service, provider: provider, journal: journal,
            accountGeneration: { service.generation }, now: { now })
        await restarted.observePurchases(accountToken: account.token)
        try await restarted.checkSavedAssociation(for: account)
        XCTAssertTrue(restarted.awaitsAssociation(for: account, at: now),
                      "A free service balance must not show Subscribe for this signed-in account after relaunch.")
        XCTAssertEqual(provider.purchases, 0)
        XCTAssertEqual(provider.restoreCalls, 1, "Only the first explicit tap may synchronize with Apple.")
        XCTAssertEqual(service.calls, 1)
        XCTAssertEqual(restarted.confirmedUpdates, 0)
        service.confirmationError = nil
        await restarted.restore(for: account)
        XCTAssertFalse(restarted.awaitsAssociation(for: account, at: now))
        XCTAssertEqual(provider.purchases, 0)
        XCTAssertEqual(provider.restoreCalls, 2)
        XCTAssertEqual(provider.finishes, 1)
        restarted.stopObserving()
    }

    func testSavedAssociationLookupLeavesNewAccountsAndInstallationsOnTheNormalPurchasePath() async throws {
        let (service, provider, journal, first) = setup()
        let now = Date(timeIntervalSince1970: Double(purchaseNow))
        let account = LiteNativeSession.PurchaseAccount(generation: service.generation, token: service.token)
        provider.restored = [event()]
        provider.finishedExpiry = now.addingTimeInterval(120)
        service.confirmationError = .associationServiceUnavailable
        await first.restore(for: account)
        let reopened = LiteNativePurchaseStore(service: service, provider: provider, journal: journal,
            accountGeneration: { service.generation }, now: { now })
        service.token = "20000000-0000-4000-8000-000000000001"
        let other = LiteNativeSession.PurchaseAccount(generation: service.generation, token: service.token)
        try await reopened.checkSavedAssociation(for: other)
        XCTAssertFalse(reopened.awaitsAssociation(for: other, at: now))
        service.owner = "another-installation"
        service.token = account.token
        try await reopened.checkSavedAssociation(for: account)
        XCTAssertFalse(reopened.awaitsAssociation(for: account, at: now))
        XCTAssertEqual(provider.knownReads, 0, "No saved retry means no additional entitlement lookup on opening Plus.")

        let (newService, newProvider, _, newStore) = setup()
        let newAccount = LiteNativeSession.PurchaseAccount(generation: newService.generation, token: newService.token)
        try await newStore.checkSavedAssociation(for: newAccount)
        XCTAssertFalse(newStore.awaitsAssociation(for: newAccount, at: now))
        XCTAssertEqual(newProvider.knownReads + newProvider.restoreCalls + newProvider.purchases, 0)
        await newStore.purchaseDisplayedTestOffer()
        XCTAssertEqual(newProvider.purchases, 1)
    }

    func testReopeningPendingAssociationRequiresCurrentUnrevokedAppleEvidenceAndAnUnchangedAccount() async throws {
        enum StoreState: CaseIterable { case expired, refunded, differentSubscription, offline, accountChanged }
        for state in StoreState.allCases {
            let (service, provider, journal, first) = setup()
            let now = Date(timeIntervalSince1970: Double(purchaseNow))
            let account = LiteNativeSession.PurchaseAccount(generation: service.generation, token: service.token)
            provider.restored = [event()]
            provider.finishedExpiry = now.addingTimeInterval(120)
            service.confirmationError = .associationServiceUnavailable
            await first.restore(for: account)
            let reopened = LiteNativePurchaseStore(service: service, provider: provider, journal: journal,
                accountGeneration: { service.generation }, now: { now })
            switch state {
            case .expired: provider.finishedExpiry = now
            case .refunded: provider.restored = []
            case .differentSubscription:
                provider.restored = [LitePurchaseEvent(transaction: "124", original: "124", token: account.token,
                    product: purchaseProduct, environment: "Sandbox", signed: "synthetic-other-subscription")]
            case .offline: provider.duringKnownRead = { throw URLError(.notConnectedToInternet) }
            case .accountChanged: provider.beforeKnown = { service.generation += 1 }
            }
            do {
                try await reopened.checkSavedAssociation(for: account)
                XCTAssertTrue(state == .expired || state == .refunded || state == .differentSubscription)
            } catch let error as URLError {
                XCTAssertEqual(state, .offline)
                XCTAssertEqual(error.code, .notConnectedToInternet)
                let free = LitePersonalBalance(v: 1, as_of: purchaseNow, resets_at: (purchaseNow / 86400 + 1) * 86400,
                    used: 1, pending: 0, limit: 2, remaining: 1, account_sha256: service.account, attempt_limit_reached: false, plan: .free, plusLimit: 10)
                var states: [LiteOfferPlanStatus] = []
                await LiteOfferPlanStatus.observe(fetch: { free }, checkSavedPurchase: {
                    try await reopened.checkSavedAssociation(for: account)
                }, waitUntil: { _ in }, publish: { states.append($0) })
                XCTAssertTrue(states.contains(.appleStatusUnknown(free)))
                XCTAssertFalse(states.contains(.available(free)))
            } catch LitePurchaseFailure.accountChanged {
                XCTAssertEqual(state, .accountChanged)
            }
            XCTAssertFalse(reopened.awaitsAssociation(for: account, at: now))
            XCTAssertEqual(service.calls, 1)
            XCTAssertEqual(reopened.confirmedUpdates + provider.finishes + provider.purchases, 0)
            XCTAssertEqual(provider.restoreCalls, 1)
        }
    }

    func testLegacyUnacknowledgedPurchaseJournalNeedsExplicitRestoreToIdentifyRetryableFailure() async throws {
        let (service, provider, journal, first) = setup()
        let now = Date(timeIntervalSince1970: Double(purchaseNow))
        let account = LiteNativeSession.PurchaseAccount(generation: service.generation, token: service.token)
        provider.restored = [event()]
        provider.finishedExpiry = now.addingTimeInterval(120)
        service.confirmationError = .unavailable
        await first.restore(for: account)
        let rows = try await journal.values().map { try JSONDecoder().decode(LitePurchaseCheckpoint.self, from: $0) }
        XCTAssertTrue(rows.contains { $0.event != nil && $0.acknowledgment == nil })
        XCTAssertTrue(rows.allSatisfy { $0.retryTransaction == nil })
        let restarted = LiteNativePurchaseStore(service: service, provider: provider, journal: journal,
            accountGeneration: { service.generation }, now: { now })
        try await restarted.checkSavedAssociation(for: account)
        XCTAssertFalse(restarted.awaitsAssociation(for: account, at: now))
        XCTAssertEqual(provider.knownReads, 0)
        service.confirmationError = .associationServiceUnavailable
        await restarted.restore(for: account)
        XCTAssertTrue(restarted.awaitsAssociation(for: account, at: now))
        XCTAssertEqual(provider.purchases + provider.finishes, 0)
    }

    func testRenewalOfOriginalPendingSubscriptionSurvivesRelaunchAndRestoresOnlyTheRenewal() async throws {
        let (service, provider, journal, first) = setup()
        let now = Date(timeIntervalSince1970: Double(purchaseNow))
        let account = LiteNativeSession.PurchaseAccount(generation: service.generation, token: service.token)
        provider.restored = [event()]
        provider.finishedExpiry = now.addingTimeInterval(120)
        service.confirmationError = .associationServiceUnavailable
        await first.restore(for: account)
        provider.restored = [event(transaction: "124")]
        let reopened = LiteNativePurchaseStore(service: service, provider: provider, journal: journal,
            accountGeneration: { service.generation }, now: { now })
        try await reopened.checkSavedAssociation(for: account)
        XCTAssertTrue(reopened.awaitsAssociation(for: account, at: now))
        service.confirmationError = nil
        await reopened.restore(for: account)
        let rows = try await journal.values().map { try JSONDecoder().decode(LitePurchaseCheckpoint.self, from: $0) }
        XCTAssertEqual(rows.compactMap(\.acknowledgment?.transaction_id), ["124"])
        XCTAssertFalse(rows.contains { $0.retryTransaction != nil })
        XCTAssertFalse(reopened.awaitsAssociation(for: account, at: now))
        XCTAssertEqual(provider.restoreCalls, 2)
        XCTAssertEqual(provider.finishes, 1)
        XCTAssertEqual(provider.purchases, 0)
    }

    func testExplicitSyncCanFinishOnlyTheVerifiedRedeliveryUsingItsOriginalReceipt() async throws {
        let (service, provider, journal, store) = setup()
        await store.purchaseDisplayedTestOffer()
        let delivered = event(signed: "renewed-signature-same-transaction")
        provider.pending = [delivered]
        provider.restored = [delivered]
        provider.overlapExpiry = Date(timeIntervalSince1970: Double(purchaseNow + 60))
        await store.reconcile()
        XCTAssertEqual(provider.finishes, 1, "Background replay must not finish a second time")
        await store.restore()
        XCTAssertTrue(provider.pending.isEmpty)
        XCTAssertEqual(provider.finishes, 2, "One initial finish and one explicit redelivery")
        await store.restore()
        XCTAssertEqual(provider.finishes, 2)
        XCTAssertEqual(service.calls, 1)
        XCTAssertEqual(provider.purchases, 1)
        let records = try await journal.values().map { try JSONDecoder().decode(LitePurchaseCheckpoint.self, from: $0) }
        XCTAssertEqual(records.filter { $0.finished && $0.acknowledgment != nil }.count, 1)
    }

    func testExplicitRestoreFollowsAnInFlightListenerWithoutAnotherChargeOrConfirmation() async throws {
        let (service, provider, _, store) = setup()
        await store.purchaseDisplayedTestOffer()
        provider.pending = [event()]
        provider.restored = provider.pending
        provider.overlapExpiry = Date(timeIntervalSince1970: Double(purchaseNow + 60))
        store.startObserving(accountToken: purchaseToken)
        defer { store.stopObserving(); service.beforeExistingLookup = nil }
        service.beforeExistingLookup = {
            for _ in 0..<100 where provider.restoreCalls == 0 {
                try? await Task.sleep(for: .milliseconds(10))
            }
            try? await Task.sleep(for: .milliseconds(60))
        }
        provider.continuation?.yield(.event(event()))
        for _ in 0..<100 where service.lookups.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(service.lookups.count, 1)
        await store.restore()
        XCTAssertEqual(provider.restoreCalls, 1)
        XCTAssertTrue(provider.pending.isEmpty)
        XCTAssertEqual(provider.finishes, 2)
        XCTAssertEqual(provider.purchases, 1)
        XCTAssertEqual(service.calls, 1)
    }

    func testNoRedeliveryFinishAfterAccountInstallationOrDeadlineChanges() async {
        for failure in ["account", "installation", "deadline", "otherToken", "cancelledDelivery"] {
            let (service, provider, _, store) = setup()
            await store.purchaseDisplayedTestOffer()
            provider.pending = [event()]
            provider.restored = provider.pending
            provider.overlapExpiry = Date(timeIntervalSince1970: Double(purchaseNow + 60))
            provider.duringUnfinished = {
                switch failure {
                case "account": service.generation += 1
                case "installation": service.owner = "different-device"
                case "deadline": provider.overlapExpiry = Date(timeIntervalSince1970: Double(purchaseNow))
                case "otherToken": provider.pending = [event("20000000-0000-4000-8000-000000000001")]
                default: provider.pending = []
                }
            }
            await store.restore()
            provider.duringUnfinished = nil
            if failure == "otherToken" {
                XCTAssertEqual(store.confirmedUpdates, 1)
                XCTAssertTrue(store.message.contains("不符"), store.message)
            }
            XCTAssertEqual(provider.unfinishedReads, 1)
            XCTAssertEqual(provider.finishes, 1)
            XCTAssertEqual(service.calls, 1)
            XCTAssertEqual(provider.purchases, 1)
        }
    }

    func testVerifiedOverlapHidesNewPurchaseWithoutClaimingPlusAndRechecksOnRelaunch() async throws {
        let (service, provider, journal, store) = setup()
        let account = LiteNativeSession.PurchaseAccount(generation: service.generation, token: service.token)
        let now = Date(timeIntervalSince1970: Double(purchaseNow))
        provider.pending = [event()]
        provider.restored = provider.pending
        provider.overlapExpiry = now.addingTimeInterval(30)
        service.confirmationError = .associationServiceUnavailable
        await store.restore(for: account)
        let hint = try XCTUnwrap(store.purchaseReview(for: account, at: now))
        XCTAssertEqual(hint, .unfinishedTransaction)
        XCTAssertEqual(hint.title, "交易待核對")
        XCTAssertEqual(LiteServiceCopy.text(hint.title, locale: Locale(identifier: "en_US")),
                       "Transaction pending verification")
        XCTAssertFalse(store.awaitsAssociation(for: account, at: now))
        XCTAssertNil(store.purchaseReview(for: account, at: now.addingTimeInterval(30)))
        XCTAssertNil(store.purchaseReview(for: .init(generation: account.generation + 1, token: account.token), at: now))
        XCTAssertNil(store.purchaseReview(for: .init(generation: account.generation, token: "other"), at: now))
        let next = LiteNativePurchaseStore(service: service, provider: provider, journal: journal,
            accountGeneration: { service.generation }, now: { now })
        try await next.checkSavedAssociation(for: account)
        XCTAssertEqual(next.purchaseReview(for: account, at: now), .unfinishedTransaction)
        XCTAssertEqual(service.calls, 1)
        XCTAssertEqual(provider.restoreCalls, 1)
        XCTAssertEqual(provider.purchases + provider.finishes + store.confirmedUpdates, 0)
        provider.pending = []
        provider.finishedExpiry = now.addingTimeInterval(60)
        try await next.checkSavedAssociation(for: account)
        XCTAssertEqual(next.purchaseReview(for: account, at: now), .activeSubscription)
        provider.restored = []
        try await next.checkSavedAssociation(for: account)
        XCTAssertNil(next.purchaseReview(for: account, at: now))
        XCTAssertEqual(provider.purchases + provider.finishes + next.confirmedUpdates, 0)
    }

    func testOverlappingTransactionNeedsFreshEvidenceAndNeverCrossesAccounts() async {
        let now = Date(timeIntervalSince1970: Double(purchaseNow))
        for (token, deadline, error) in [(purchaseToken, now, LitePurchaseFailure.associationServiceUnavailable),
                                        (purchaseToken, now.addingTimeInterval(60), .accountMismatch),
                                        ("20000000-0000-4000-8000-000000000001", now.addingTimeInterval(60), .associationServiceUnavailable)] {
            let (service, provider, _, store) = setup()
            let account = LiteNativeSession.PurchaseAccount(generation: service.generation, token: service.token)
            provider.pending = [event(token)]
            provider.restored = provider.pending
            provider.overlapExpiry = deadline
            service.confirmationError = error
            await store.restore(for: account)
            XCTAssertNil(store.purchaseReview(for: account, at: now))
            XCTAssertEqual(provider.purchases + provider.finishes + store.confirmedUpdates, 0)
        }
    }

    func testOverlappingTransactionRecoversOnceWithoutCallingPurchase() async throws {
        let (service, provider, _, store) = setup()
        let account = LiteNativeSession.PurchaseAccount(generation: service.generation, token: service.token)
        let now = Date(timeIntervalSince1970: Double(purchaseNow))
        provider.pending = [event()]
        provider.restored = provider.pending
        provider.overlapExpiry = now.addingTimeInterval(120)
        service.confirmationError = .associationServiceUnavailable
        await store.restore(for: account)
        XCTAssertEqual(store.purchaseReview(for: account, at: now), .unfinishedTransaction)
        service.confirmationError = nil
        await store.reconcile(for: account)
        XCTAssertNil(store.purchaseReview(for: account, at: now))
        XCTAssertEqual(service.calls, 2)
        XCTAssertEqual(provider.finishes, 1)
        XCTAssertEqual(provider.purchases, 0)
        XCTAssertEqual(store.confirmedUpdates, 1)
        XCTAssertTrue(provider.pending.isEmpty)
    }

    func testAssociationHintExcludesUnfinishedExpiredRejectedOrUnconfirmedEvidence() async {
        let now=Date(timeIntervalSince1970:Double(purchaseNow))
        let active=now.addingTimeInterval(45)
        for (expiry,pending,error) in [(active,true,LitePurchaseFailure.associationServiceUnavailable),
                (now,false,.associationServiceUnavailable),(active,false,.invalid),(active,false,.unavailable),
                (active,false,.accountMismatch)] {
            let (service,provider,_,store)=setup()
            let account=LiteNativeSession.PurchaseAccount(generation:service.generation,token:service.token)
            provider.restored=[event()]; provider.pending=pending ? [event()] : []
            provider.finishedExpiry=expiry; service.confirmationError=error
            await store.restore(for:account)
            XCTAssertFalse(store.awaitsAssociation(for:account,at:now))
            XCTAssertEqual(provider.purchases+provider.finishes+store.confirmedUpdates,0)
        }
    }

    func testVerifiedRevocationDuringConfirmationClearsHintEvenIfOldConfirmationTimesOut() async throws {
        let (service, provider, _, store) = setup()
        let account = LiteNativeSession.PurchaseAccount(generation: service.generation, token: service.token)
        let now = Date(timeIntervalSince1970: Double(purchaseNow))
        provider.restored = [event()]
        provider.finishedExpiry = now.addingTimeInterval(600)
        service.confirmationError = .associationServiceUnavailable
        store.startObserving(accountToken: account.token)
        defer { store.stopObserving() }
        await store.restore(for: account)
        XCTAssertTrue(store.awaitsAssociation(for: account, at: now))
        let changes = try XCTUnwrap(provider.continuation)
        service.beforeConfirm = {
            service.beforeConfirm = nil
            // A verified update arrives while the older restore is suspended at confirm.
            // The fake's original complete snapshot still reports its pre-refund deadline.
            changes.yield(.revoked(event(signed: "synthetic-refunded-jws")))
            for _ in 0..<50 where store.awaitsAssociation(for: account, at: now) {
                try? await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertFalse(store.awaitsAssociation(for: account, at: now))
        }
        await store.restore(for: account)
        XCTAssertFalse(store.awaitsAssociation(for: account, at: now))
        changes.yield(.revoked(event(signed: "synthetic-refunded-jws")))
        for _ in 0..<50 where service.calls < 3 { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(service.calls, 3)
        XCTAssertFalse(store.awaitsAssociation(for: account, at: now))
        XCTAssertEqual(provider.purchases + provider.finishes + store.confirmedUpdates, 0)
    }

    func testPreviouslyVerifiedAssociationIsClearedByForeignOnlySnapshotOrExplicitAccountMismatch() async throws {
        let now = Date(timeIntervalSince1970: Double(purchaseNow))
        for onlyForeign in [true, false] {
            let (service, provider, journal, store) = setup()
            let account = LiteNativeSession.PurchaseAccount(generation: service.generation, token: service.token)
            provider.restored = [event()]
            provider.finishedExpiry = now.addingTimeInterval(600)
            service.confirmationError = .associationServiceUnavailable
            await store.restore(for: account)
            XCTAssertTrue(store.awaitsAssociation(for: account, at: now))
            if onlyForeign {
                // Keep the same synthetic original ID to prove that token validation also matters.
                provider.restored = [event("20000000-0000-4000-8000-000000000001")]
            } else {
                service.confirmationError = .accountMismatch
            }
            await store.restore(for: account)
            XCTAssertFalse(store.awaitsAssociation(for: account, at: now))
            XCTAssertTrue(store.message.contains("不符"))
            XCTAssertEqual(service.calls, onlyForeign ? 1 : 2)
            XCTAssertEqual(provider.purchases + provider.finishes + store.confirmedUpdates, 0)
            let restarted = LiteNativePurchaseStore(service: service, provider: provider, journal: journal,
                accountGeneration: { service.generation }, now: { now })
            provider.restored = [event()]
            try await restarted.checkSavedAssociation(for: account)
            XCTAssertFalse(restarted.awaitsAssociation(for: account, at: now))
        }
    }

    func testFreshPurchaseOutageRetainsPendingRecoveryAndSuccessfulRestoreClearsPriorHint() async {
        let (service,provider,_,store)=setup()
        let account=LiteNativeSession.PurchaseAccount(generation:service.generation,token:service.token)
        let now=Date(timeIntervalSince1970:Double(purchaseNow))
        service.confirmationError = .associationServiceUnavailable
        await store.purchaseDisplayedTestOffer()
        XCTAssertFalse(store.awaitsAssociation(for:account,at:now))
        XCTAssertEqual(provider.purchases,1); XCTAssertTrue(store.message.contains("核對未完成購買"))
        provider.pending=[];provider.restored=[event()];provider.finishedExpiry=now.addingTimeInterval(90)
        await store.restore(for:account)
        XCTAssertTrue(store.awaitsAssociation(for:account,at:now))
        service.confirmationError = nil
        await store.restore(for:account)
        XCTAssertFalse(store.awaitsAssociation(for:account,at:now))
        XCTAssertEqual(store.confirmedUpdates,1);XCTAssertEqual(provider.purchases,1)
    }

    func testExplicitCheckWithNoUnfinishedTransactionsReportsAResult() async {
        let (service, provider, _, store) = setup()
        await store.reconcile()
        XCTAssertEqual(provider.unfinishedReads, 1)
        XCTAssertEqual(service.contexts, 0)
        XCTAssertTrue(store.message.contains("沒有待完成的交易"), store.message)
    }
    func testEmptyRestoreDoesNotRegisterOrResetQuota() async {
        let (service, provider, _, store) = setup()
        await store.restore()
        XCTAssertEqual(provider.restoreCalls, 1)
        XCTAssertEqual(provider.knownReads, 1)
        XCTAssertEqual(provider.purchases, 0)
        XCTAssertEqual(provider.finishes, 0)
        XCTAssertEqual(service.calls, 0)
        XCTAssertEqual(store.confirmedUpdates, 0)
        XCTAssertTrue(store.message.contains("管理 Apple 訂閱"), store.message)
    }

    func testRestoreObservesDelayedEntitlementWithoutStartingAnotherAppleAction() async {
        let (service, provider, _, store) = setup()
        await store.loadOffer()
        XCTAssertEqual(store.offer, nativeTestOffer)
        provider.duringKnownRead = {
            XCTAssertEqual(store.activity, .recheckingEntitlements)
            await store.restore()
            await store.purchase(accepting: nativeTestOffer)
            provider.pending = [event()]
        }
        await store.restore()
        XCTAssertNil(store.activity)
        XCTAssertEqual(provider.knownReads, 1)
        XCTAssertEqual(provider.restoreCalls, 1)
        XCTAssertEqual(provider.purchases, 0)
        XCTAssertEqual(provider.finishes, 1)
        XCTAssertEqual(service.calls, 1)
        XCTAssertEqual(store.confirmedUpdates, 1)
    }

    func testFirstNonemptyRestoreSkipsSecondReadEvenWhenAccountDoesNotMatch() async {
        let (service, provider, _, store) = setup()
        provider.restored = [event("20000000-0000-4000-8000-000000000001")]
        await store.restore()
        XCTAssertEqual(provider.knownReads, 0)
        XCTAssertEqual(provider.restoreCalls, 1)
        XCTAssertEqual(provider.purchases + provider.finishes + service.calls, 0)
        XCTAssertTrue(store.message.contains("不符"), store.message)
    }

    func testUnavailableEntitlementReadOffersRestoreAgainWithoutMarkingFree() async {
        let (service, provider, _, store) = setup()
        provider.duringKnownRead = { throw LitePurchaseFailure.unavailable }
        await store.restore()
        XCTAssertEqual(provider.knownReads, 1)
        XCTAssertEqual(provider.restoreCalls, 1)
        XCTAssertEqual(provider.purchases + provider.finishes + service.calls, 0)
        XCTAssertTrue(store.message.contains("未能確認 Apple"), store.message)
        XCTAssertFalse(store.busy)
    }

    func testRestoreDropsDelayedEntitlementWhenAccountOrInstallationChanges() async {
        for switchAccount in [true, false] {
            let (service, provider, _, store) = setup()
            provider.duringKnownRead = {
                provider.pending = [event()]
                if switchAccount { service.generation += 1 }
                else { service.owner = "other-installation" }
            }
            await store.restore()
            XCTAssertEqual(provider.knownReads, 1)
            XCTAssertEqual(provider.finishes + provider.purchases + service.calls, 0)
            XCTAssertTrue(store.message.contains(switchAccount ? "帳號已變更" : "不符"), store.message)
        }
    }

    func testRestoreDropsEntitlementIfAccountCheckExpiresDuringRead() async {
        let (service, provider, journal, _) = setup()
        var clock = purchaseNow
        let store = LiteNativePurchaseStore(service: service, provider: provider, journal: journal,
            accountGeneration: { service.generation }, now: { Date(timeIntervalSince1970: Double(clock)) })
        provider.duringKnownRead = { clock += 900; provider.pending = [event()] }
        await store.restore()
        XCTAssertEqual(provider.knownReads, 1)
        XCTAssertEqual(provider.finishes + provider.purchases + service.calls, 0)
        XCTAssertTrue(store.message.contains("逾時"), store.message)
    }

    func testRestoreWhenLocalAccessExpiresReportsHowToRetryWithoutBuyingAgain() async {
        let (service, provider, _, store) = setup()
        let original = LiteNativeSession.PurchaseAccount(generation: service.generation, token: purchaseToken)
        var visible: LiteNativeSession.PurchaseAccount? = original
        provider.restored = [event()]
        provider.duringRestore = { visible = nil }
        await store.restore(for: original, currentAccount: { visible })
        XCTAssertEqual(store.restoreSignInHint, "請重新登入原服務帳號，再按「恢復購買」。")
        XCTAssertEqual(provider.restoreCalls, 1)
        XCTAssertEqual(provider.purchases, 0)
        XCTAssertEqual(service.calls, 1)
        await store.reconcile(reportEmpty: false)
        XCTAssertNotNil(store.restoreSignInHint)

        visible = original
        provider.duringRestore = nil
        await store.restore(for: original, currentAccount: { visible })
        XCTAssertNil(store.restoreSignInHint)
        XCTAssertTrue(store.message(for: original)?.contains("關聯已確認") == true)
        XCTAssertEqual(provider.restoreCalls, 2)
        XCTAssertEqual(provider.finishes, 1)
        XCTAssertEqual(service.calls, 1)
    }

    func testCompletedRestoreStatusIsVisibleOnlyToOriginalAccountAndGeneration() async {
        let (service, provider, _, store) = setup()
        let original = LiteNativeSession.PurchaseAccount(generation: service.generation, token: purchaseToken)
        provider.restored = [event()]
        await store.restore(for: original, currentAccount: { original })
        XCTAssertTrue(store.message(for: original)?.contains("關聯已確認") == true)
        XCTAssertNil(store.message(for: .init(generation: original.generation, token: "other-account")))
        XCTAssertNil(store.message(for: .init(generation: original.generation + 1, token: original.token)))
        XCTAssertNil(store.restoreSignInHint)
    }

    func testAccountChangeWhilePresentingRestoreNeverExposesPreviousSuccess() async {
        let (service, provider, _, store) = setup()
        let original = LiteNativeSession.PurchaseAccount(generation: service.generation, token: purchaseToken)
        provider.restored = [event()]
        await store.restore(for: original, currentAccount: {
            service.generation += 1
            return original
        })
        let next = LiteNativeSession.PurchaseAccount(generation: service.generation, token: "next-account")
        XCTAssertEqual(store.message(for: next), "請重新登入原服務帳號，再按「恢復購買」。")
        await store.reconcile()
        XCTAssertNil(store.restoreSignInHint)
        XCTAssertTrue(store.message(for: next)?.contains("沒有待完成的交易") == true)
    }

    func testCancellationAfterSyncDoesNotStartAnotherStoreKitRead() async {
        let (service, provider, _, store) = setup()
        provider.duringRestore = { withUnsafeCurrentTask { $0?.cancel() } }
        let task = Task { await store.restore() }
        await task.value
        XCTAssertEqual(provider.restoreCalls, 1)
        XCTAssertEqual(provider.knownReads, 0)
        XCTAssertEqual(provider.finishes + provider.purchases + service.calls, 0)
        XCTAssertFalse(store.busy)
    }
    func testDuplicateConcurrentUpdatesFinishOnlyOnce()async throws {
        let(s,p,_,m)=setup();m.startObserving(accountToken: purchaseToken);await Task.yield()
        p.continuation?.yield(.event(event()));p.continuation?.yield(.event(event()))
        for _ in 0..<20 where p.finishes==0{try await Task.sleep(for:.milliseconds(10))}
        XCTAssertEqual(s.calls,1);XCTAssertEqual(p.finishes,1)
    }
    func testMalformedTransactionCannotUseKnownAck()async {
        let(s,p,_,m)=setup();await m.purchaseDisplayedTestOffer();p.pending=[event("20000000-0000-4000-8000-000000000001")]
        await m.reconcile();XCTAssertEqual(s.calls,1);XCTAssertEqual(p.finishes,1);XCTAssertTrue(m.message.contains("不符"))
    }
    func testProductionEventCannotCrossSandboxContext()async {
        let(s,p,_,m)=setup();p.outcome = .completed(event(environment:"Production"));await m.purchaseDisplayedTestOffer()
        XCTAssertEqual(s.calls,0);XCTAssertEqual(p.finishes,0)
    }
}

#if DEBUG && targetEnvironment(simulator)
import StoreKitTest
@MainActor final class LiteNativeStoreKitTests:XCTestCase {
    func testNewPurchaseRequiresMatchingVerifiedDistributionAndBundle() throws {
        let sandbox = LiteStoreKitPurchaseProvider()
        let bundle = try XCTUnwrap(Bundle.main.bundleIdentifier)
        XCTAssertNoThrow(try sandbox.checkPurchaseDistribution(.sandbox, bundleID: bundle))
        for actual: AppStore.Environment? in [.production, .xcode, .init(rawValue: "Unknown"), nil] {
            XCTAssertThrowsError(try sandbox.checkPurchaseDistribution(actual, bundleID: bundle)) {
                XCTAssertEqual($0 as? LitePurchaseFailure, .purchaseDistributionUnavailable)
            }
        }
        XCTAssertThrowsError(try sandbox.checkPurchaseDistribution(.sandbox, bundleID: nil))
        XCTAssertThrowsError(try sandbox.checkPurchaseDistribution(.sandbox, bundleID: bundle + ".other"))
    }

    func testNewSandboxPurchaseRefusesXcodeDistributionBeforeAppleTakesPayment() async throws {
        let config = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "WoundLiteCommerce", withExtension: "storekit"))
        let session = try await freshCommerceTestSession(url: config)
        defer { session.clearTransactions() }
        let distribution = try await AppTransaction.shared.payloadValue
        XCTAssertEqual(distribution.environment, .xcode)
        XCTAssertEqual(distribution.bundleID, Bundle.main.bundleIdentifier)
        let service = PurchaseService(), journal = PurchaseJournal()
        // Exercise the separate distribution check with simulated capture support.
        let store = LiteNativePurchaseStore(service: service, provider: LiteStoreKitPurchaseProvider(xcodeTest: false),
            journal: journal, accountGeneration: { service.generation },
            now: { Date(timeIntervalSince1970: Double(service.issuedAt)) })
        store.startObserving(accountToken: purchaseToken)
        defer { store.stopObserving() }
        await store.purchaseDisplayedTestOffer()
        XCTAssertEqual(store.message, "此版本目前無法開始新的訂閱。您仍可查看方案或恢復既有購買。")
        XCTAssertEqual(LiteServiceCopy.text(store.message, locale: Locale(identifier: "en_US")),
            "New subscriptions are currently unavailable in this version. You can still view plans or restore a previous purchase.")
        XCTAssertTrue(session.allTransactions().isEmpty, "A mismatched distribution reached Apple payment")
        XCTAssertEqual(service.calls, 0)
    }

    #if WOUND_LITE_STORE_DISTRIBUTION
    func testStoreEntryRejectsRealXcodeDistributionBeforeCreatingSessionOrPayment() async throws {
        let config = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "WoundLiteCommerce", withExtension: "storekit"))
        let store = try await freshCommerceTestSession(url: config)
        defer { store.clearTransactions() }
        let distribution = try await AppTransaction.shared.payloadValue
        XCTAssertEqual(distribution.environment, .xcode)
        XCTAssertEqual(distribution.bundleID, Bundle.main.bundleIdentifier)
        do {
            _ = try await LiteNativeCandidateBinding.installed()
            XCTFail("The real Xcode app transaction selected a network service")
        } catch {
            XCTAssertEqual(error as? LitePurchaseFailure, .purchaseDistributionUnavailable)
        }
        XCTAssertTrue(store.allTransactions().isEmpty)
    }
    #endif

    func testStoreKitCreatesNoTransactionWhenAccountCheckRejectsPayment() async throws {
        let config = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "WoundLiteCommerce", withExtension: "storekit"))
        let localStore = try await freshCommerceTestSession(url: config)
        defer { localStore.clearTransactions() }
        let provider = LiteStoreKitPurchaseProvider(xcodeTest: true)
        let offer = try await provider.monthlyOffer()
        let token = try XCTUnwrap(UUID(uuidString: purchaseToken))
        var checked = 0
        do {
            _ = try await provider.purchase(offer: offer, token: token) {
                checked += 1
                throw LitePurchaseFailure.accountChanged
            }
            XCTFail("A stale account started an Apple purchase")
        } catch LitePurchaseFailure.accountChanged {}
        XCTAssertEqual(checked, 1)
        XCTAssertTrue(localStore.allTransactions().isEmpty)
    }
    func testLocalStoreKitDoesNotStartPaymentIfSavedContextHasExpired() async throws {
        let config = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "WoundLiteCommerce", withExtension: "storekit"))
        let session = try await freshCommerceTestSession(url: config)
        defer { session.clearTransactions() }
        let service = PurchaseService(), journal = PurchaseJournal()
        service.environment = "Xcode"
        let provider = LiteStoreKitPurchaseProvider(xcodeTest: true)
        let store = LiteNativePurchaseStore(service: service, provider: provider, journal: journal,
            accountGeneration: { service.generation }, now: { Date(timeIntervalSince1970: Double(service.issuedAt)) })
        await journal.onFirstWrite { await MainActor.run { service.issuedAt += 900 } }
        store.startObserving(accountToken: purchaseToken)
        defer { store.stopObserving() }
        await store.purchaseDisplayedTestOffer()
        XCTAssertTrue(session.allTransactions().isEmpty)
        XCTAssertEqual(service.calls, 0)
        XCTAssertTrue(store.message.contains("逾時"), store.message)
    }

    func testOfferPreviewDisplaysTheStoreKitPriceWithoutATransaction() async throws {
        let config = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "WoundLiteCommerce", withExtension: "storekit"))
        let session = try await freshCommerceTestSession(url: config)
        defer { session.clearTransactions() }
        let products = try await Product.products(for: [purchaseProduct])
        let product = try XCTUnwrap(products.first)
        let service = PurchaseService(), journal = PurchaseJournal()
        let store = LiteNativePurchaseStore(service: service, provider: LiteStoreKitPurchaseProvider(xcodeTest: true), journal: journal, accountGeneration: { service.generation })
        await store.observePurchases(accountToken: nil)
        await store.loadOffer()
        XCTAssertEqual(store.offer?.displayPrice, product.displayPrice)
        XCTAssertEqual(store.offer?.name, product.displayName)
        XCTAssertTrue(session.allTransactions().isEmpty)
        XCTAssertEqual(service.contexts, 0)
        XCTAssertEqual(service.calls, 0)
        let saved = await journal.values()
        XCTAssertTrue(saved.isEmpty)
    }
    func testAnAnnualProductWithTheExpectedIdentifierCannotBeOfferedAsMonthly() async throws {
        // Change only the local test catalogue. Confirm StoreKit actually saw
        // the annual term before checking the purchase screen's rejection.
        let source = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "WoundLiteCommerce", withExtension: "storekit"))
        let catalog = try String(contentsOf: source, encoding: .utf8)
        let annual = catalog.replacingOccurrences(of: "\"P1M\"", with: "\"P1Y\"")
        XCTAssertNotEqual(catalog, annual)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("Annual.storekit")
        try annual.write(to: file, atomically: true, encoding: .utf8)
        let session = try await freshCommerceTestSession(url: file)
        defer { session.resetToDefaultState() }
        let products = try await Product.products(for: [purchaseProduct])
        let product = try XCTUnwrap(products.first)
        XCTAssertEqual(product.subscription?.subscriptionPeriod.unit, .year)
        let service = PurchaseService()
        let provider = LiteStoreKitPurchaseProvider(xcodeTest: true)
        let model = LiteNativePurchaseStore(service: service, provider: provider, journal: PurchaseJournal(), accountGeneration: { service.generation })
        let count = session.allTransactions().count
        await model.loadOffer()
        XCTAssertNil(model.offer)
        await model.purchase(accepting: nativeTestOffer)
        XCTAssertEqual(service.contexts, 0)
        XCTAssertEqual(session.allTransactions().count, count)
    }
    func testLocalStoreKitPropagatesServerTokenAndDefersFinishUntilAcknowledged()async throws {
        let url=try XCTUnwrap(Bundle(for:Self.self).url(forResource:"WoundLiteCommerce",withExtension:"storekit"))
        let session=try await freshCommerceTestSession(url:url)
        defer{session.clearTransactions()}
        let s=PurchaseService();s.environment="Xcode";s.fail=true
        let p=LiteStoreKitPurchaseProvider(xcodeTest:true),j=PurchaseJournal()
        let m=LiteNativePurchaseStore(service:s,provider:p,journal:j,accountGeneration:{s.generation},now:{Date(timeIntervalSince1970:Double(purchaseNow))})
        await m.observePurchases(accountToken: purchaseToken)
        defer { m.stopObserving() }
        await m.loadOffer()
        let offer = try XCTUnwrap(m.offer)
        let products = try await Product.products(for: [purchaseProduct])
        let product = try XCTUnwrap(products.first)
        XCTAssertEqual(offer.displayPrice, product.displayPrice)
        XCTAssertEqual(offer.name, product.displayName)
        XCTAssertEqual(offer.price, Decimal(string: "1.99"))
        XCTAssertEqual(offer.currency, product.priceFormatStyle.currencyCode)
        let storefront = await Storefront.current
        XCTAssertEqual(offer.storefront, storefront?.id)
        XCTAssertEqual(product.subscription?.subscriptionPeriod.unit, .month)
        XCTAssertEqual(product.subscription?.subscriptionPeriod.value, 1)
        XCTAssertTrue(session.allTransactions().isEmpty)
        XCTAssertEqual(s.contexts, 0)
        await m.purchase(accepting: offer)
        let unfinished=try await p.unfinished();XCTAssertEqual(unfinished.count,1)
        XCTAssertEqual(unfinished.first?.token,purchaseToken);XCTAssertEqual(s.calls,1)
        let actual = try XCTUnwrap(unfinished.first)
        let wrongEnvironment = LitePurchaseEvent(transaction: actual.transaction, original: actual.original,
            token: actual.token, product: actual.product, environment: "Production", signed: actual.signed)
        do {
            try await p.finish(wrongEnvironment)
            XCTFail("A receipt from another environment finished a pending transaction")
        } catch { XCTAssertEqual(error as? LitePurchaseFailure, .invalid) }
        let stillPending = try await p.unfinished()
        XCTAssertEqual(stillPending.map(\.transaction), [actual.transaction])

        s.fail=false;await m.purchase(accepting: offer);XCTAssertEqual(s.calls,2)
        let remaining=try await p.unfinished();XCTAssertTrue(remaining.isEmpty)
        await m.restore();XCTAssertEqual(s.calls,2)
        XCTAssertEqual(session.allTransactions().count, 1)
    }

    private func purchaseStore(_ service: PurchaseService, journal: PurchaseJournal) -> LiteNativePurchaseStore {
        service.environment = "Xcode"
        return LiteNativePurchaseStore(service: service, provider: LiteStoreKitPurchaseProvider(xcodeTest: true),
            journal: journal, accountGeneration: { service.generation },
            now: { Date(timeIntervalSince1970: Double(purchaseNow)) })
    }

    func testStoreKitRestoreFinishesSameTransactionAfterAppVerificationRecovers() async throws {
        let config = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "WoundLiteCommerce", withExtension: "storekit"))
        let session = try await freshCommerceTestSession(url: config)
        defer { session.clearTransactions() }
        let service = PurchaseService(), journal = PurchaseJournal()
        let account = LiteNativeSession.PurchaseAccount(generation: service.generation, token: service.token)
        service.appRejectedAtConfirmation = true
        let original = purchaseStore(service, journal: journal)
        await original.observePurchases(accountToken: service.token)
        await original.loadOffer()
        let offer = try XCTUnwrap(original.offer)
        await original.purchase(accepting: offer, for: account)
        original.stopObserving()
        var before = try await original.provider.unfinished()
        // Retry only the local snapshot, never the payment or service call.
        let deadline = ContinuousClock.now + .seconds(4)
        while before.isEmpty && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(50))
            before = try await original.provider.unfinished()
        }
        let transaction = try XCTUnwrap(before.first)
        XCTAssertEqual(before.count, 1)
        XCTAssertTrue(original.message.contains("訂閱關聯仍待確認"), original.message)
        let appleIDs = session.allTransactions().map(\.identifier)
        XCTAssertEqual(appleIDs.count, 1)
        XCTAssertEqual(appleIDs.map { String($0) }, [transaction.transaction])
        let waiting = try await journal.values().map { try JSONDecoder().decode(LitePurchaseCheckpoint.self, from: $0) }
        let saved = try XCTUnwrap(waiting.first { $0.event?.sameTransaction(as: transaction) == true })
        XCTAssertNil(saved.acknowledgment)
        XCTAssertFalse(saved.finished)

        service.appRejectedAtConfirmation = false
        let reopened = purchaseStore(service, journal: journal)
        await reopened.restore(for: account, currentAccount: { account })
        let after = try await reopened.provider.unfinished()
        XCTAssertTrue(after.isEmpty)
        XCTAssertEqual(session.allTransactions().map(\.identifier), appleIDs)
        let completed = try await journal.values().map { try JSONDecoder().decode(LitePurchaseCheckpoint.self, from: $0) }
        let receipt = try XCTUnwrap(completed.first { $0.finished })
        XCTAssertEqual(receipt.context.operation, saved.context.operation)
        XCTAssertEqual(receipt.acknowledgment?.transaction_id, transaction.transaction)
        XCTAssertEqual(receipt.acknowledgment?.account_sha256, service.account)
    }

    func testExplicitRestoreDoesNotLeaveAnAcknowledgedPurchaseInTheLocalQueue() async throws {
        let config = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "WoundLiteCommerce", withExtension: "storekit"))
        let session = try await freshCommerceTestSession(url: config)
        defer { session.clearTransactions() }
        let service = PurchaseService(), journal = PurchaseJournal()
        let store = purchaseStore(service, journal: journal)
        await store.observePurchases(accountToken: service.token)
        defer { store.stopObserving() }
        await store.purchaseDisplayedTestOffer()
        let first = session.allTransactions().map(\.identifier)
        XCTAssertEqual(first.count, 1)
        XCTAssertEqual(store.confirmedUpdates, 1)
        await store.restore()
        XCTAssertEqual(service.calls, 1, store.message)
        let remaining = try await store.provider.unfinished()
        XCTAssertTrue(remaining.isEmpty, store.message)
        XCTAssertEqual(session.allTransactions().map(\.identifier), first)
        let records = try await journal.values().map { try JSONDecoder().decode(LitePurchaseCheckpoint.self, from: $0) }
        XCTAssertEqual(records.filter { $0.finished && $0.acknowledgment != nil }.count, 1)
    }

    // The local store can redeliver the already acknowledged purchase after sync.
    // Require the exact original transaction and a fresh, signed active entitlement.
    private func verifyRedelivery(_ events: [LitePurchaseEvent], of purchase: LitePurchaseEvent) async throws {
        if events.isEmpty { return }
        XCTAssertEqual(events.count, 1)
        XCTAssertTrue(try XCTUnwrap(events.first).sameTransaction(as: purchase))
        var matched = 0
        for await result in Transaction.currentEntitlements {
            let active = try result.payloadValue
            XCTAssertEqual(active.environment, .xcode)
            XCTAssertEqual(String(active.id), purchase.transaction)
            XCTAssertEqual(String(active.originalID), purchase.original)
            XCTAssertEqual(active.productID, purchase.product)
            XCTAssertEqual(active.appAccountToken?.uuidString.lowercased(), purchase.token)
            XCTAssertNil(active.revocationDate)
            XCTAssertGreaterThan(try XCTUnwrap(active.expirationDate), Date())
            matched += 1
        }
        XCTAssertEqual(matched, 1)
    }

    func testFinishedPurchaseRestoresToSameAccountWithFreshProviderAndEmptyJournal() async throws {
        let config = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "WoundLiteCommerce", withExtension: "storekit"))
        let session = try await freshCommerceTestSession(url: config)
        defer { session.clearTransactions() }

        let service = PurchaseService()
        let initialJournal = PurchaseJournal()
        let original = purchaseStore(service, journal: initialJournal)
        await original.observePurchases(accountToken: service.token)
        await original.purchaseDisplayedTestOffer()
        original.stopObserving()
        let completed = try await initialJournal.values().map {
            try JSONDecoder().decode(LitePurchaseCheckpoint.self, from: $0)
        }.filter { $0.finished && $0.acknowledgment != nil }
        XCTAssertEqual(completed.count, 1)
        let purchased = try XCTUnwrap(completed.first?.event)
        XCTAssertEqual(purchased.token, service.token)
        XCTAssertEqual(original.confirmedUpdates, 1)
        XCTAssertEqual(service.calls, 1, original.message)
        let purchaseIDs = session.allTransactions().map(\.identifier)
        XCTAssertEqual(purchaseIDs.count, 1)

        let freshJournal = PurchaseJournal()
        let reopened = purchaseStore(service, journal: freshJournal)
        let unfinishedBefore = try await reopened.provider.unfinished()
        try await verifyRedelivery(unfinishedBefore, of: purchased)
        let before = try await reopened.provider.knownPurchases()
        XCTAssertEqual(before.count, 1)
        let transaction = try XCTUnwrap(before.first)
        XCTAssertEqual(transaction.token, service.token)

        service.fail = true
        await reopened.restore()
        XCTAssertTrue(reopened.message.contains("再按「恢復購買」"), reopened.message)
        let unfinishedDuringOutage = try await reopened.provider.unfinished()
        try await verifyRedelivery(unfinishedDuringOutage, of: purchased)
        XCTAssertTrue(transaction.sameTransaction(as: purchased))
        let waiting = try await freshJournal.values().map {
            try JSONDecoder().decode(LitePurchaseCheckpoint.self, from: $0)
        }.filter { $0.event != nil }
        XCTAssertEqual(waiting.count, 1)
        XCTAssertNil(waiting.first?.acknowledgment)
        XCTAssertFalse(try XCTUnwrap(waiting.first).finished)
        XCTAssertEqual(reopened.confirmedUpdates, 0)
        XCTAssertEqual(session.allTransactions().map(\.identifier), purchaseIDs)
        service.fail = false
        await reopened.restore()

        let unfinishedAfter = try await reopened.provider.unfinished()
        XCTAssertTrue(unfinishedAfter.isEmpty)
        let after = try await reopened.provider.knownPurchases()
        XCTAssertEqual(after.count, 1)
        XCTAssertTrue(try XCTUnwrap(after.first).sameTransaction(as: transaction))
        XCTAssertEqual(session.allTransactions().map(\.identifier), purchaseIDs)
        XCTAssertEqual(service.calls, 3, reopened.message)
        let finished = try await freshJournal.values().map {
            try JSONDecoder().decode(LitePurchaseCheckpoint.self, from: $0)
        }.filter { $0.finished }
        XCTAssertEqual(finished.count, 1)
        let acknowledgment = try XCTUnwrap(finished.first?.acknowledgment)
        XCTAssertEqual(acknowledgment.account_sha256, service.account)
        XCTAssertEqual(acknowledgment.app_account_token, transaction.token)
        XCTAssertEqual(acknowledgment.transaction_id, transaction.transaction)
        XCTAssertEqual(acknowledgment.original_transaction_id, transaction.original)
    }

    func testSignedStoreKitRefundRemovesActiveAssociationHintDuringServiceOutage() async throws {
        let config = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "WoundLiteCommerce", withExtension: "storekit"))
        let session = try await freshCommerceTestSession(url: config)
        defer { session.clearTransactions() }
        let service = PurchaseService()
        let initialJournal = PurchaseJournal()
        let original = purchaseStore(service, journal: initialJournal)
        await original.observePurchases(accountToken: service.token)
        await original.purchaseDisplayedTestOffer()
        original.stopObserving()
        let completed = try await initialJournal.values().map {
            try JSONDecoder().decode(LitePurchaseCheckpoint.self, from: $0)
        }.filter { $0.finished && $0.acknowledgment != nil }
        XCTAssertEqual(completed.count, 1)
        let purchased = try XCTUnwrap(completed.first?.event)
        XCTAssertEqual(purchased.token, service.token)
        XCTAssertEqual(original.confirmedUpdates, 1)
        let transaction = try XCTUnwrap(session.allTransactions().first)
        XCTAssertEqual(service.calls, 1)
        let freshProvider = LiteStoreKitPurchaseProvider(xcodeTest: true)
        service.issuedAt = Int(Date().timeIntervalSince1970)
        let journal = PurchaseJournal()
        let store = LiteNativePurchaseStore(service: service, provider: freshProvider, journal: journal,
                                            accountGeneration: { service.generation })
        let account = LiteNativeSession.PurchaseAccount(generation: service.generation, token: service.token)
        store.startObserving(accountToken: account.token)
        defer { store.stopObserving() }
        service.confirmationError = .associationServiceUnavailable
        await store.restore(for: account)
        XCTAssertNotNil(store.purchaseReview(for: account, at: Date()), store.message)
        XCTAssertEqual(store.purchaseReview(for: account, at: Date()),
                       freshProvider.unfinishedEntitlementDeadline(for: purchased) == nil ? .activeSubscription : .unfinishedTransaction)
        let restarted = LiteNativePurchaseStore(service: service, provider: LiteStoreKitPurchaseProvider(xcodeTest: true),
            journal: journal, accountGeneration: { service.generation })
        try await restarted.checkSavedAssociation(for: account)
        XCTAssertNotNil(restarted.purchaseReview(for: account, at: Date()))
        try session.refundTransaction(identifier: transaction.identifier)
        let timeout = ContinuousClock.now + .seconds(7)
        var revoked = false
        repeat {
            if case .verified(let item)? = await Transaction.latest(for: LiteMonthlyOffer.productID),
               String(item.id) == purchased.transaction, item.revocationDate != nil {
                revoked = true
            }
            if revoked && store.purchaseReview(for: account, at: Date()) == nil { break }
            try await Task.sleep(for: .milliseconds(50))
        } while ContinuousClock.now < timeout
        XCTAssertTrue(revoked, "Expected the signed refund for the original transaction")
        XCTAssertNil(store.purchaseReview(for: account, at: Date()))
        try await restarted.checkSavedAssociation(for: account)
        XCTAssertNil(restarted.purchaseReview(for: account, at: Date()))
        XCTAssertEqual(store.confirmedUpdates, 0)
        XCTAssertEqual(session.allTransactions().map(\.identifier), [transaction.identifier])
    }

    func testRenewalAfterAccountSwitchRestoresOnlyToOriginalAccountOnSecondInstallation() async throws {
        let config = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "WoundLiteCommerce", withExtension: "storekit"))
        let session = try await freshCommerceTestSession(url: config)
        defer { session.clearTransactions() }
        let originalService = PurchaseService()
        let originalStore = purchaseStore(originalService, journal: PurchaseJournal())
        // Match the signed-in app before the first purchase. The original account
        // must be offline for the renewal so only the second device can recover it.
        await originalStore.observePurchases(accountToken: originalService.token)
        defer { originalStore.stopObserving() }
        await originalStore.purchaseDisplayedTestOffer()
        XCTAssertEqual(originalService.calls, 1)
        let initialEntitlements = try await originalStore.provider.knownPurchases()
        XCTAssertEqual(initialEntitlements.count, 1)
        let initial = try XCTUnwrap(initialEntitlements.first)

        originalStore.stopObserving()
        try session.forceRenewalOfSubscription(productIdentifier: purchaseProduct)
        // Wait for StoreKit to publish the renewal while the original account is away.
        var renewal: LitePurchaseEvent?
        for _ in 0..<50 {
            let observed = try await originalStore.provider.unfinished()
            renewal = observed.first { $0.transaction != initial.transaction && $0.original == initial.original }
            if renewal != nil { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        let renewed = try XCTUnwrap(renewal)
        XCTAssertEqual(renewed.token, purchaseToken)
        XCTAssertEqual(session.allTransactions().count, 2)

        let secondService = PurchaseService()
        secondService.owner = "synthetic-second-installation"
        secondService.account = String(repeating: "e", count: 64)
        secondService.token = "20000000-0000-4000-8000-000000000002"
        let secondJournal = PurchaseJournal()
        let secondStore = purchaseStore(secondService, journal: secondJournal)
        await secondStore.restore()
        XCTAssertTrue(secondStore.message.contains("不符"), secondStore.message)
        XCTAssertEqual(secondService.calls, 0)
        let retained = try await secondStore.provider.unfinished()
        XCTAssertTrue(retained.contains { $0.sameTransaction(as: renewed) })

        secondService.generation += 1
        secondService.account = originalService.account
        secondService.token = originalService.token
        await secondStore.restore()
        XCTAssertTrue(secondStore.message.contains("關聯已確認"), secondStore.message)
        XCTAssertEqual(secondService.calls, 1)
        let completed = try await secondJournal.values()
            .map { try JSONDecoder().decode(LitePurchaseCheckpoint.self, from: $0) }
            .filter { $0.finished }
        XCTAssertEqual(completed.count, 1)
        let checkpoint = try XCTUnwrap(completed.first)
        XCTAssertEqual(checkpoint.context.installation, secondService.owner)
        XCTAssertEqual(checkpoint.acknowledgment?.account_sha256, originalService.account)
        XCTAssertEqual(checkpoint.acknowledgment?.transaction_id, renewed.transaction)
        XCTAssertEqual(checkpoint.acknowledgment?.original_transaction_id, initial.original)
        let remaining = try await secondStore.provider.unfinished()
        XCTAssertTrue(remaining.isEmpty)

        await secondStore.restore()
        XCTAssertEqual(secondService.calls, 1)
        XCTAssertEqual(originalService.calls, 1)
        XCTAssertEqual(session.allTransactions().count, 2)
    }

    func testStoreKitApprovalWhileClosedReopensWithOneAcknowledgment() async throws {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "WoundLiteCommerce", withExtension: "storekit"))
        let sandbox = try await freshCommerceTestSession(url: url)
        sandbox.askToBuyEnabled = true
        defer { sandbox.askToBuyEnabled = false; sandbox.clearTransactions() }
        let service = PurchaseService(), journal = PurchaseJournal()
        service.environment = "Xcode"
        func start() -> LiteNativePurchaseStore {
            LiteNativePurchaseStore(service: service, provider: LiteStoreKitPurchaseProvider(xcodeTest: true),
                journal: journal, accountGeneration: { service.generation }, now: { Date(timeIntervalSince1970: Double(purchaseNow)) })
        }
        let original = start()
        await original.observePurchases(accountToken: purchaseToken)
        await original.purchaseDisplayedTestOffer()
        XCTAssertTrue(original.message.contains("等待核准"), original.message)
        XCTAssertEqual(service.calls, 0)
        original.stopObserving()
        let transaction = try XCTUnwrap(sandbox.allTransactions().first)
        try sandbox.approveAskToBuyTransaction(identifier: transaction.identifier)

        let reopened = start()
        defer { reopened.stopObserving() }
        await reopened.observePurchases(accountToken: purchaseToken)
        var unfinished = try await reopened.provider.unfinished()
        for _ in 0..<50 where service.calls == 0 || !unfinished.isEmpty {
            try await Task.sleep(for: .milliseconds(100))
            unfinished = try await reopened.provider.unfinished()
        }
        XCTAssertTrue(unfinished.isEmpty)
        XCTAssertEqual(service.calls, 1)
        XCTAssertEqual(sandbox.allTransactions().count, 1)
        let checkpoints = try await journal.values().map { try JSONDecoder().decode(LitePurchaseCheckpoint.self, from: $0) }
        XCTAssertEqual(checkpoints.filter { $0.finished && $0.acknowledgment?.app_account_token == purchaseToken }.count, 1)
    }
}
#endif

private actor PurchaseWire:LiteAuthenticatedTransport {
    var owner="synthetic-device",payload=Data(),status=200,alternate:URL?,sent=[URLRequest]()
    func installation()->String{owner}
    func plan(_ data:Data,code:Int=200,url:URL?=nil){payload=data;status=code;alternate=url}
    func requests()->[URLRequest]{sent}
    var failure: URLError?
    func fail(_ error:URLError?) { failure=error }
    func send(_ request:URLRequest,installation:String) async throws->(Data,HTTPURLResponse){
        guard owner==installation else{throw LitePurchaseFailure.accountMismatch};sent.append(request)
        if let failure { throw failure }
        return(payload,HTTPURLResponse(url:alternate ?? request.url!,statusCode:status,httpVersion:nil,headerFields:["Content-Type": "application/json"])!)
    }
}
/// Supplies valid contexts and acknowledgments on the same HTTP routes used by the app.
private actor DeviceVerificationPurchaseWire: LiteAuthenticatedTransport {
    let service: PurchaseService
    var refused: String?
    var limited: String?
    var allRoutes: [String] = []
    private var accessDenial: (route: String, error: LiteTestAccessDenial)?
    func block(_ route: String, _ error: LiteTestAccessDenial?) {
        accessDenial = error.map { (route, $0) }
    }
    func limit(_ route: String?) { limited = route }
    var confirmedOperations: [String] = []
    init(_ service: PurchaseService) { self.service = service }
    func deny(_ route: String?) { refused = route }
    func installation() async -> String { await service.owner }
    func send(_ request: URLRequest, installation: String) async throws -> (Data, HTTPURLResponse) {
        let url = try XCTUnwrap(request.url), route = url.lastPathComponent
        let body = try JSONDecoder().decode([String:String].self, from: XCTUnwrap(request.httpBody))
        let operation = try XCTUnwrap(body["operation"])
        allRoutes.append(route)
        if route == "confirm" { confirmedOperations.append(operation) }
        if let denial = accessDenial, route == denial.route {
            let reply = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 403, httpVersion: nil,
                headerFields: ["Content-Type":"application/json"]))
            let data = try JSONSerialization.data(withJSONObject: ["error":denial.error.rawValue, "keep_local":true])
            return (data, reply)
        }
        if route == limited {
            let seconds = route == "context" ? 43 : 19
            let reply = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 429, httpVersion: nil,
                headerFields: ["Content-Type":"application/json", "Retry-After":String(seconds)]))
            return (Data("{\"error\":\"lite_service_budget\",\"retry_after\":\(seconds)}".utf8), reply)
        }
        let http = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: route == refused ? 401 : 200,
                                                httpVersion: nil, headerFields: ["Content-Type":"application/json"]))
        if route == refused { return (Data(#"{"error":"lite_attestation_required"}"#.utf8), http) }
        let context = try await service.context(operation: operation)
        if route == "context" { return (try JSONEncoder().encode(context), http) }
        XCTAssertEqual(route, "confirm")
        let ack = try await service.confirm(context, event: event(signed: XCTUnwrap(body["signed_transaction"])))
        return (try JSONEncoder().encode(ack), http)
    }
}
@MainActor final class LitePurchaseHTTPTests:XCTestCase {
    private let appUpdate = "服務無法驗證這部裝置的 App。請檢查是否有更新，再回到 Plus 方案繼續。"
    private let transactionUpdate = "服務無法驗證這部裝置的 App，訂閱關聯仍待確認。請檢查是否有更新，再用原服務帳號按「恢復購買」。"

    func testBudgetBeforePaymentDefersPurchaseAndAppleSyncUntilRetryTime() async throws {
        let service = PurchaseService(), wire = DeviceVerificationPurchaseWire(service)
        let http = try LitePurchaseHTTPService(origin: service.origin, environment: "Sandbox", transport: wire)
        let provider = PurchaseProvider(), journal = PurchaseJournal()
        var clock = Date(timeIntervalSince1970: Double(purchaseNow))
        let account = LiteNativeSession.PurchaseAccount(generation: 7, token: purchaseToken)
        let store = LiteNativePurchaseStore(service: http, provider: provider, journal: journal, accountGeneration: { 7 }, now: { clock })
        await wire.limit("context")
        await store.loadOffer()
        let offer = try XCTUnwrap(store.offer)
        await store.purchase(accepting: offer, for: account)
        XCTAssertTrue(store.message(for: account)?.contains("43 秒") == true)
        XCTAssertEqual(store.presentedMessage(for: account, at: clock, locale: Locale(identifier: "en")),
                       "The subscription service is busy. Wait 43 seconds. Tap Subscribe again to confirm the monthly price.")
        XCTAssertEqual(provider.purchases, 0)
        await wire.limit(nil)
        clock.addTimeInterval(42)
        await store.restore(for: account)
        await store.purchase(accepting: offer, for: account)
        let duringWait = await wire.allRoutes
        XCTAssertEqual(duringWait, ["context"])
        XCTAssertEqual(provider.restoreCalls, 0)
        XCTAssertEqual(provider.purchases, 0)
        clock.addTimeInterval(1)
        await store.purchase(accepting: offer, for: account)
        XCTAssertEqual(provider.purchases, 1)
        XCTAssertEqual(provider.finishes, 1)
    }

    func testRestoreOnlyDeviceCanFinishOriginalTransactionAfterBudgetWait() async throws {
        let service = PurchaseService(), wire = DeviceVerificationPurchaseWire(service)
        let http = try LitePurchaseHTTPService(origin: service.origin, environment: "Sandbox", transport: wire)
        let provider = PurchaseProvider(), journal = PurchaseJournal()
        provider.supportsNewSubscriptions = false
        provider.pending = [event()]
        provider.restored = provider.pending
        var clock = Date(timeIntervalSince1970: Double(purchaseNow))
        let account = LiteNativeSession.PurchaseAccount(generation: 7, token: purchaseToken)
        let store = LiteNativePurchaseStore(service: http, provider: provider, journal: journal, accountGeneration: { 7 }, now: { clock })
        await wire.limit("confirm")
        await store.restore(for: account)
        for language in ["zh-Hant", "en"] {
            let locale = Locale(identifier: language)
            let title = LiteServiceCopy.text("核對未完成購買", locale: locale)
            XCTAssertTrue(store.presentedMessage(for: account, at: clock, locale: locale)?.contains(title) == true)
        }
        await wire.limit(nil)
        clock.addTimeInterval(18)
        await store.reconcile(for: account)
        XCTAssertEqual(provider.unfinishedReads, 0)
        XCTAssertEqual(provider.finishes, 0)
        clock.addTimeInterval(1)
        await store.reconcile(for: .init(generation: 7, token: "other"))
        XCTAssertEqual(provider.finishes, 0)
        XCTAssertEqual(provider.pending.count, 1)
        await store.reconcile(for: account)
        XCTAssertEqual(provider.finishes, 1)
        XCTAssertTrue(provider.pending.isEmpty)
        XCTAssertEqual(provider.restoreCalls, 1)
        XCTAssertEqual(provider.lookups + provider.purchases, 0)
        let confirmations = await wire.confirmedOperations
        XCTAssertEqual(confirmations.count, 2)
        XCTAssertEqual(Set(confirmations).count, 1)
    }


    func testBudgetAfterApplePaymentKeepsOriginalPurchaseAcrossRestart() async throws {
        let service = PurchaseService(), wire = DeviceVerificationPurchaseWire(service)
        let http = try LitePurchaseHTTPService(origin: service.origin, environment: "Sandbox", transport: wire)
        let provider = PurchaseProvider(), journal = PurchaseJournal()
        var clock = Date(timeIntervalSince1970: Double(purchaseNow))
        let account = LiteNativeSession.PurchaseAccount(generation: 7, token: purchaseToken)
        func open() -> LiteNativePurchaseStore {
            LiteNativePurchaseStore(service: http, provider: provider, journal: journal, accountGeneration: { 7 }, now: { clock })
        }
        let first = open()
        await wire.limit("confirm")
        await first.loadOffer()
        let offer = try XCTUnwrap(first.offer)
        await first.purchase(accepting: offer, for: account)
        XCTAssertTrue(first.message(for: account)?.contains("19 秒") == true)
        XCTAssertTrue(first.message(for: account)?.contains("核對未完成購買") == true)
        XCTAssertNil(first.message(for: .init(generation: 8, token: "other")))
        XCTAssertEqual(provider.purchases, 1)
        XCTAssertEqual(provider.finishes, 0)
        XCTAssertEqual(first.confirmedUpdates, 0)
        await wire.limit(nil)
        let second = open()
        await second.loadOffer()
        clock.addTimeInterval(18)
        await second.restore(for: account)
        await second.purchase(accepting: offer, for: account)
        await second.reconcile()
        let duringWait = await wire.allRoutes
        XCTAssertEqual(duringWait, ["context", "confirm"])
        XCTAssertEqual(provider.restoreCalls, 0)
        XCTAssertEqual(provider.purchases, 1)
        XCTAssertEqual(provider.finishes, 0)
        clock.addTimeInterval(1)
        await second.reconcile()
        let confirmed = await wire.confirmedOperations
        XCTAssertEqual(confirmed.count, 2)
        XCTAssertEqual(Set(confirmed).count, 1)
        XCTAssertEqual(provider.purchases, 1)
        XCTAssertEqual(provider.restoreCalls, 0)
        XCTAssertEqual(provider.finishes, 1)
        XCTAssertEqual(second.confirmedUpdates, 1)
    }

    func testBudgetAtFinishedEntitlementRestoreDefersSyncAndKeepsRestoreAsNextAction() async throws {
        let service = PurchaseService(), wire = DeviceVerificationPurchaseWire(service)
        let http = try LitePurchaseHTTPService(origin: service.origin, environment: "Sandbox", transport: wire)
        let provider = PurchaseProvider(), journal = PurchaseJournal()
        let account = LiteNativeSession.PurchaseAccount(generation: 7, token: purchaseToken)
        var clock = Date(timeIntervalSince1970: Double(purchaseNow))
        provider.restored = [event()]
        provider.finishedExpiry = clock.addingTimeInterval(300)
        let store = LiteNativePurchaseStore(service: http, provider: provider, journal: journal, accountGeneration: { 7 }, now: { clock })
        await wire.limit("confirm")
        await store.restore(for: account, currentAccount: { account })
        XCTAssertTrue(store.awaitsAssociation(for: account, at: clock))
        XCTAssertEqual(store.presentedMessage(for: account, at: clock, locale: Locale(identifier: "en")),
                       "The subscription service is busy. Wait 19 seconds. Tap Restore Purchases again using the original service account.")
        XCTAssertNil(store.presentedMessage(for: .init(generation: 7, token: "other"), at: clock, locale: .current))
        XCTAssertEqual(provider.restoreCalls, 1)
        XCTAssertEqual(store.confirmedUpdates, 0)
        let reopened = LiteNativePurchaseStore(service: http, provider: provider, journal: journal,
            accountGeneration: { 7 }, now: { clock })
        await reopened.observePurchases(accountToken: account.token)
        try await reopened.checkSavedAssociation(for: account)
        XCTAssertTrue(reopened.awaitsAssociation(for: account, at: clock), "A fresh Free balance must keep Restore Purchases visible for this confirmed local entitlement.")
        XCTAssertTrue(reopened.message(for: account)?.contains("19 秒") == true)
        defer { reopened.stopObserving() }
        await wire.limit(nil)
        clock.addTimeInterval(18)
        await reopened.reconcile(for: account)
        await reopened.restore(for: account)
        XCTAssertEqual(provider.restoreCalls, 1)
        XCTAssertTrue(reopened.message(for: account)?.contains("恢復購買") == true)
        clock.addTimeInterval(1)
        await reopened.restore(for: account, currentAccount: { account })
        let confirms = await wire.confirmedOperations
        XCTAssertEqual(confirms.count, 2)
        XCTAssertEqual(Set(confirms).count, 1)
        XCTAssertEqual(provider.restoreCalls, 2)
        XCTAssertEqual(provider.purchases, 0)
        XCTAssertEqual(reopened.confirmedUpdates, 1)
        XCTAssertFalse(reopened.awaitsAssociation(for: account, at: clock))
    }

    func testAccessDenialBeforePaymentAndRestoreNeverOpensAppleFlows() async throws {
        for denial in [LiteTestAccessDenial.closed, .restricted] {
            let service = PurchaseService(), wire = DeviceVerificationPurchaseWire(service)
            await wire.block("context", denial)
            let http = try LitePurchaseHTTPService(origin: service.origin, environment: "Sandbox", transport: wire)
            let account = LiteNativeSession.PurchaseAccount(generation: 7, token: purchaseToken)
            let provider = PurchaseProvider(), journal = PurchaseJournal()
            let store = LiteNativePurchaseStore(service: http, provider: provider, journal: journal, accountGeneration: { 7 })
            await store.loadOffer()
            let displayed = try XCTUnwrap(store.offer)
            await store.purchase(accepting: displayed, for: account)
            XCTAssertEqual(store.message(for: account), denial.beforePaymentMessage)
            XCTAssertNil(store.message(for: .init(generation: 7, token: "other")))
            await store.restore(for: account, currentAccount: { account })
            XCTAssertEqual(store.message(for: account), denial.beforeRestoreMessage)
            XCTAssertNil(store.message(for: .init(generation: 8, token: purchaseToken)))
            XCTAssertNil(store.budgetDeadline(for: account))
            XCTAssertEqual(provider.purchases, 0)
            XCTAssertEqual(provider.restoreCalls, 0)
            XCTAssertEqual(provider.finishes, 0)
            let rows = await journal.values()
            XCTAssertTrue(rows.isEmpty)
            let routes = await wire.allRoutes
            XCTAssertEqual(routes, ["context", "context"])
        }
    }

    func testAccessDenialDuringPurchaseLookupDistinguishesOwnTransactionFromAnotherAccount() async throws {
        let service = PurchaseService(), wire = DeviceVerificationPurchaseWire(service)
        await wire.block("context", .restricted)
        let http = try LitePurchaseHTTPService(origin: service.origin, environment: "Sandbox", transport: wire)
        let account = LiteNativeSession.PurchaseAccount(generation: 7, token: purchaseToken)
        let provider = PurchaseProvider()
        let store = LiteNativePurchaseStore(service: http, provider: provider, journal: PurchaseJournal(), accountGeneration: { 7 })
        await store.loadOffer()
        let displayed = try XCTUnwrap(store.offer)
        provider.pending = [event("20000000-0000-4000-8000-000000000002")]
        await store.purchase(accepting: displayed, for: account)
        XCTAssertEqual(store.message(for: account), LiteTestAccessDenial.restricted.beforePaymentMessage)
        provider.pending.append(event())
        await store.purchase(accepting: displayed, for: account)
        XCTAssertEqual(store.message(for: account), LiteTestAccessDenial.restricted.transactionMessage)
        XCTAssertEqual(provider.purchases, 0)
        XCTAssertEqual(provider.pending.count, 2)
        XCTAssertEqual(provider.finishes, 0)
    }

    func testAccessDenialAfterPurchaseReconcilesOriginalTransactionOnly() async throws {
        for denial in [LiteTestAccessDenial.closed, .restricted] {
            let service = PurchaseService(), wire = DeviceVerificationPurchaseWire(service)
            await wire.block("confirm", denial)
            let http = try LitePurchaseHTTPService(origin: service.origin, environment: "Sandbox", transport: wire)
            let account = LiteNativeSession.PurchaseAccount(generation: 7, token: purchaseToken)
            let provider = PurchaseProvider(), journal = PurchaseJournal()
            func openStore() -> LiteNativePurchaseStore {
                LiteNativePurchaseStore(service: http, provider: provider, journal: journal, accountGeneration: { 7 },
                                        now: { Date(timeIntervalSince1970: Double(purchaseNow)) })
            }
            let store = openStore()
            await store.loadOffer()
            let displayed = try XCTUnwrap(store.offer)
            await store.purchase(accepting: displayed, for: account)
            XCTAssertEqual(store.message(for: account), denial.transactionMessage)
            XCTAssertNotEqual(store.message(for: account), denial.beforePaymentMessage)
            XCTAssertNil(store.message(for: .init(generation: 8, token: purchaseToken)))
            XCTAssertEqual(store.confirmedUpdates, 0)
            XCTAssertEqual(provider.pending, [event()])
            XCTAssertEqual(provider.finishes, 0)
            let rows = try await journal.values().map { try JSONDecoder().decode(LitePurchaseCheckpoint.self, from: $0) }
            let pending = try XCTUnwrap(rows.first { $0.event != nil })
            XCTAssertNil(pending.acknowledgment)
            XCTAssertFalse(pending.finished)
            let next = openStore()
            await next.reconcile(for: .init(generation: 7, token: "other"))
            XCTAssertEqual(provider.finishes, 0)
            await wire.block("confirm", nil)
            await next.reconcile(for: account)
            let operations = await wire.confirmedOperations
            XCTAssertEqual(operations, [pending.context.operation, pending.context.operation])
            XCTAssertEqual(provider.purchases, 1)
            XCTAssertEqual(provider.finishes, 1)
            XCTAssertEqual(next.confirmedUpdates, 1)
        }
    }

    func testAccessDenialAtRestoreRetainsFinishedEntitlementForRetryAcrossRestart() async throws {
        let service = PurchaseService(), wire = DeviceVerificationPurchaseWire(service)
        await wire.block("confirm", .closed)
        let http = try LitePurchaseHTTPService(origin: service.origin, environment: "Sandbox", transport: wire)
        let account = LiteNativeSession.PurchaseAccount(generation: 7, token: purchaseToken)
        let date = Date(timeIntervalSince1970: Double(purchaseNow))
        let provider = PurchaseProvider(), journal = PurchaseJournal()
        provider.restored = [event()]
        provider.finishedExpiry = date.addingTimeInterval(60)
        func openStore() -> LiteNativePurchaseStore {
            LiteNativePurchaseStore(service: http, provider: provider, journal: journal, accountGeneration: { 7 }, now: { date })
        }
        let store = openStore()
        await store.restore(for: account, currentAccount: { account })
        XCTAssertEqual(store.message(for: account), LiteTestAccessDenial.closed.transactionMessage)
        XCTAssertTrue(store.awaitsAssociation(for: account, at: date))
        XCTAssertEqual(provider.finishes, 0)
        let next = openStore()
        try await next.checkSavedAssociation(for: account)
        XCTAssertTrue(next.awaitsAssociation(for: account, at: date))
        XCTAssertFalse(next.awaitsAssociation(for: .init(generation: 7, token: "other"), at: date))
        await wire.block("confirm", nil)
        await next.restore(for: account, currentAccount: { account })
        XCTAssertFalse(next.awaitsAssociation(for: account, at: date))
        XCTAssertEqual(next.confirmedUpdates, 1)
        XCTAssertEqual(provider.purchases, 0)
        XCTAssertEqual(provider.restoreCalls, 2)
        let operations = await wire.confirmedOperations
        XCTAssertEqual(operations.count, 2)
        XCTAssertEqual(Set(operations).count, 1)
    }

    func testAccessDenialBeforeFinishingCachedAcknowledgmentRequiresOriginalAccountLookup() async throws {
        let service = PurchaseService(), wire = DeviceVerificationPurchaseWire(service)
        let http = try LitePurchaseHTTPService(origin: service.origin, environment: "Sandbox", transport: wire)
        let account = LiteNativeSession.PurchaseAccount(generation: 7, token: purchaseToken)
        let provider = PurchaseProvider(), journal = PurchaseJournal()
        let store = LiteNativePurchaseStore(service: http, provider: provider, journal: journal, accountGeneration: { 7 },
                                             now: { Date(timeIntervalSince1970: Double(purchaseNow)) })
        provider.failFinish = true
        await store.loadOffer()
        let offer = try XCTUnwrap(store.offer)
        await store.purchase(accepting: offer, for: account)
        XCTAssertEqual(service.calls, 1)
        provider.failFinish = false
        await wire.block("context", .restricted)
        await store.reconcile(for: account)
        XCTAssertEqual(store.message(for: account), LiteTestAccessDenial.restricted.transactionMessage)
        XCTAssertEqual(provider.finishes, 0)
        XCTAssertEqual(provider.pending.count, 1)
        await wire.block("context", nil)
        await store.reconcile(for: account)
        XCTAssertEqual(service.calls, 1)
        XCTAssertEqual(provider.finishes, 1)
        XCTAssertEqual(provider.purchases, 1)
    }

    func testUnrelatedHTTPFailuresNeverClaimOwnerAccessDenial() async throws {
        let service = PurchaseService(), wire = PurchaseWire()
        let http = try LitePurchaseHTTPService(origin: service.origin, environment: "Sandbox", transport: wire)
        let operation = String(repeating: "7", count: 32)
        let body = #"{"error":"lite_internal_owner_required","keep_local":true}"#
        let alternate = service.origin.appendingPathComponent("api/v1/lite/purchase/confirm")
        let cases: [(String, Int, URL?)] = [
            (body, 401, nil), (body, 503, nil), (body, 403, alternate),
            (#"{"error":"lite_internal_owner_required","keep_local":false}"#, 403, nil),
            (#"{"error":"lite_owner_review_closed"}"#, 403, nil),
            (#"{"error":"lite_owner_review_closed","keep_local":"true"}"#, 403, nil),
            (#"{"error":"other","keep_local":true}"#, 403, nil)
        ]
        for (text, code, url) in cases {
            await wire.plan(Data(text.utf8), code: code, url: url)
            do {
                _ = try await http.context(operation: operation)
                XCTFail("Unexpectedly received a purchase context")
            } catch {
                XCTAssertEqual(error as? LitePurchaseFailure, .unavailable)
            }
        }
    }

    func testContextDeviceRejectionLeavesPaymentAndRestoreUntouched() async throws {
        let service = PurchaseService(), wire = DeviceVerificationPurchaseWire(service)
        await wire.deny("context")
        let http = try LitePurchaseHTTPService(origin: service.origin, environment: "Sandbox", transport: wire)
        let provider = PurchaseProvider(), journal = PurchaseJournal()
        let store = LiteNativePurchaseStore(service: http, provider: provider, journal: journal, accountGeneration: { 7 })
        let account = LiteNativeSession.PurchaseAccount(generation: 7, token: purchaseToken)
        await store.loadOffer()
        let offer = try XCTUnwrap(store.offer)
        await store.purchase(accepting: offer, for: account)
        XCTAssertEqual(store.message(for: account), appUpdate)
        await store.restore(for: account, currentAccount: { account })
        XCTAssertEqual(store.message(for: account), appUpdate)
        XCTAssertEqual(provider.purchases, 0)
        XCTAssertEqual(provider.restoreCalls, 0)
        let rows = await journal.values()
        XCTAssertTrue(rows.isEmpty)
    }

    func testDeviceRejectionAfterPaymentKeepsOriginalTransactionAcrossRestart() async throws {
        let service = PurchaseService(), wire = DeviceVerificationPurchaseWire(service)
        await wire.deny("confirm")
        let http = try LitePurchaseHTTPService(origin: service.origin, environment: "Sandbox", transport: wire)
        let provider = PurchaseProvider(), journal = PurchaseJournal()
        let account = LiteNativeSession.PurchaseAccount(generation: 7, token: purchaseToken)
        func reopen() -> LiteNativePurchaseStore {
            LiteNativePurchaseStore(service: http, provider: provider, journal: journal, accountGeneration: { 7 },
                                    now: { Date(timeIntervalSince1970: Double(purchaseNow)) })
        }
        let store = reopen()
        await store.loadOffer()
        let offer = try XCTUnwrap(store.offer)
        await store.purchase(accepting: offer, for: account)
        XCTAssertEqual(store.message(for: account), transactionUpdate)
        XCTAssertNil(store.message(for: .init(generation: 8, token: "other")))
        XCTAssertEqual(provider.purchases, 1)
        XCTAssertEqual(provider.finishes, 0)
        let rows = try await journal.values().map { try JSONDecoder().decode(LitePurchaseCheckpoint.self, from: $0) }
        let pending = try XCTUnwrap(rows.first { $0.event != nil })
        XCTAssertNil(pending.acknowledgment)
        XCTAssertFalse(pending.finished)
        await wire.deny(nil)
        provider.restored = provider.pending
        let restarted = reopen()
        await restarted.restore(for: account, currentAccount: { account })
        XCTAssertEqual(provider.purchases, 1)
        XCTAssertEqual(provider.restoreCalls, 1)
        XCTAssertEqual(provider.finishes, 1)
        let confirms = await wire.confirmedOperations
        XCTAssertEqual(confirms, [pending.context.operation, pending.context.operation])
        XCTAssertTrue(restarted.message.contains("關聯已確認"))
    }

    func testExistingFinishedEntitlementRejectedAtConfirmKeepsRestoreAsNextAction() async throws {
        let service = PurchaseService(), wire = DeviceVerificationPurchaseWire(service)
        await wire.deny("confirm")
        let http = try LitePurchaseHTTPService(origin: service.origin, environment: "Sandbox", transport: wire)
        let account = LiteNativeSession.PurchaseAccount(generation: 7, token: purchaseToken)
        let provider = PurchaseProvider(), journal = PurchaseJournal(), date = Date(timeIntervalSince1970: Double(purchaseNow))
        provider.restored = [event()]
        provider.finishedExpiry = date.addingTimeInterval(60)
        let store = LiteNativePurchaseStore(service: http, provider: provider, journal: journal,
                                            accountGeneration: { 7 }, now: { date })
        await store.restore(for: account, currentAccount: { account })
        XCTAssertEqual(store.message(for: account), transactionUpdate)
        XCTAssertTrue(store.awaitsAssociation(for: account, at: date))
        XCTAssertFalse(store.awaitsAssociation(for: .init(generation: 8, token: "other"), at: date))
        XCTAssertEqual(provider.purchases, 0)
        XCTAssertEqual(provider.finishes, 0)
        await wire.deny(nil)
        await store.restore(for: account, currentAccount: { account })
        XCTAssertEqual(provider.purchases, 0)
        XCTAssertEqual(provider.restoreCalls, 2)
        XCTAssertFalse(store.awaitsAssociation(for: account, at: date))
    }
    private let unavailableBody = Data(#"{"error":"lite_purchase_unconfirmed","keep_local":true}"#.utf8)
    private let purchaseOutage = "訂閱服務暫時無法使用。這次未開啟 Apple 付款，請稍後回到方案頁查看。"
    private let restoreOutage = "訂閱服務暫時無法使用。這次尚未向 Apple 查詢，請稍後再按「恢復購買」。"

    func testOnlyTheInterruptedConfirmationOrExplicit503MarksAssociationUnconfirmed() async throws {
        let wire = PurchaseWire(), service = PurchaseService()
        let http = try LitePurchaseHTTPService(origin:service.origin,environment:"Sandbox",transport:wire)
        let context = try await service.context(operation:String(repeating:"1",count:32))
        let confirm = service.origin.appendingPathComponent("api/v1/lite/purchase/confirm")
        let challenge = service.origin.appendingPathComponent("api/v1/lite/attest/challenge")
        for (url,code,shouldMark) in [(confirm,URLError.Code.timedOut,true),(confirm,.networkConnectionLost,true),
                (confirm,.notConnectedToInternet,true),(challenge,.timedOut,false),(confirm,.cancelled,false)] {
            await wire.fail(URLError(code,userInfo:[NSURLErrorFailingURLErrorKey:url]))
            do { _=try await http.confirm(context,event:event());XCTFail("must report the interruption") }
            catch { XCTAssertEqual((error as? LitePurchaseFailure) == .associationServiceUnavailable,shouldMark) }
        }
        await wire.fail(URLError(.timedOut))
        do { _=try await http.confirm(context,event:event());XCTFail() }
        catch { XCTAssertEqual((error as? URLError)?.code,.timedOut) }
        await wire.fail(nil)
        for (status,body,shouldMark) in [(503,unavailableBody,true),(401,unavailableBody,false),
                (403,unavailableBody,false),(409,unavailableBody,false),(503,Data("{}".utf8),false),
                (200,Data("{}".utf8),false)] {
            await wire.plan(body,code:status)
            do { _=try await http.confirm(context,event:event());XCTFail("must reject this response") }
            catch { XCTAssertEqual((error as? LitePurchaseFailure) == .associationServiceUnavailable,shouldMark) }
        }
    }

    func testContextOutageForSignedInAccountShowsActionSpecificGuidanceWithoutApplePaymentOrSync() async throws {
        for restore in [false, true] {
            let wire = PurchaseWire()
            await wire.plan(unavailableBody, code: 503)
            let http = try LitePurchaseHTTPService(origin: URL(string: "https://synthetic.invalid")!,
                                                   environment: "Sandbox", transport: wire)
            let provider = PurchaseProvider(), journal = PurchaseJournal()
            let store = LiteNativePurchaseStore(service: http, provider: provider, journal: journal,
                                                accountGeneration: { 7 })
            let account = LiteNativeSession.PurchaseAccount(generation: 7, token: purchaseToken)
            await store.loadOffer()
            if restore {
                await store.restore(for: account, currentAccount: { account })
            } else {
                let offer = try XCTUnwrap(store.offer)
                await store.purchase(accepting: offer, for: account)
            }
            let expected = restore ? restoreOutage : purchaseOutage
            let english = restore
                ? "The subscription service is temporarily unavailable. Apple has not been asked to restore purchases. Try Restore Purchases again later."
                : "The subscription service is temporarily unavailable. No Apple payment sheet opened for this attempt. Check the plan page again later."
            XCTAssertEqual(store.message, expected)
            XCTAssertEqual(LiteServiceCopy.text(store.message, locale: Locale(identifier: "zh-Hant")), expected)
            XCTAssertEqual(LiteServiceCopy.text(store.message, locale: Locale(identifier: "en")), english)
            let requests = await wire.requests()
            XCTAssertEqual(requests.map { $0.url?.path }, ["/api/v1/lite/purchase/context"])
            XCTAssertEqual(provider.purchases, 0)
            XCTAssertEqual(provider.restoreCalls, 0)
            XCTAssertEqual(provider.finishes, 0)
            let rows = await journal.values()
            XCTAssertTrue(rows.isEmpty)
        }
    }

    func testOtherContextResponsesRetainAccountGuidance() async throws {
        let wire = PurchaseWire()
        let http = try LitePurchaseHTTPService(origin: URL(string: "https://synthetic.invalid")!,
                                               environment: "Sandbox", transport: wire)
        let provider = PurchaseProvider()
        let store = LiteNativePurchaseStore(service: http, provider: provider, journal: PurchaseJournal(), accountGeneration: { 7 })
        let account = LiteNativeSession.PurchaseAccount(generation: 7, token: purchaseToken)
        await store.loadOffer()
        let offer = try XCTUnwrap(store.offer)
        let wrongOrigin = URL(string: "https://other.invalid/api/v1/lite/purchase/context")
        let responses: [(Int, Data, URL?)] = [
            (401, Data(#"{"error":"lite_attestation_required"}"#.utf8), wrongOrigin),
            (403, Data(#"{"error":"lite_attestation_required"}"#.utf8), nil),
            (401, Data(#"{"error":"lite_attestation_required","extra":"field"}"#.utf8), nil),
            (401, unavailableBody, nil), (403, unavailableBody, nil), (409, unavailableBody, nil),
            (429, Data(#"{"error":"lite_service_budget","retry_after":43}"#.utf8), wrongOrigin),
            (429, Data(#"{"error":"lite_quota_exhausted","retry_after":43}"#.utf8), nil),
            (429, Data(#"{"error":"lite_service_budget","retry_after":0}"#.utf8), nil),
            (503, Data(#"{"error":"other","keep_local":true}"#.utf8), nil),
            (503, Data(#"{"error":"lite_purchase_unconfirmed","keep_local":false}"#.utf8), nil),
            (503, Data(#"{"error":"lite_purchase_unconfirmed","keep_local":1}"#.utf8), nil),
            (503, unavailableBody, wrongOrigin)
        ]
        for (status, body, url) in responses {
            await wire.plan(body, code: status, url: url)
            await store.purchase(accepting: offer, for: account)
            XCTAssertTrue(store.message.contains("尚未向 Apple 發起購買"))
            XCTAssertFalse(store.message.contains("訂閱服務暫時無法使用"))
            await store.restore(for: account, currentAccount: { account })
            XCTAssertTrue(store.message.contains("尚未向 Apple 查詢既有訂閱"))
            XCTAssertFalse(store.message.contains("訂閱服務暫時無法使用"))
        }
        XCTAssertEqual(provider.purchases, 0)
        XCTAssertEqual(provider.restoreCalls, 0)
    }

    func testConfirmOutageAfterPaymentNeverUsesPrepaymentGuidance() async throws {
        let wire = PurchaseWire(), service = PurchaseService()
        let http = try LitePurchaseHTTPService(origin: service.origin, environment: "Sandbox", transport: wire)
        let context = try await service.context(operation: String(repeating: "2", count: 32))
        await wire.plan(unavailableBody, code: 503)
        do {
            _ = try await http.confirm(context, event: event())
            XCTFail("A confirmation outage cannot acknowledge the purchase")
        } catch {
            XCTAssertEqual(error as? LitePurchaseFailure, .associationServiceUnavailable)
        }
        let requests = await wire.requests()
        XCTAssertEqual(requests.map { $0.url?.path }, ["/api/v1/lite/purchase/confirm"])
    }

    func testCachedReceiptLookupUsesOnlyTheExistingOperation() async throws {
        let wire = PurchaseWire(), service = PurchaseService(), op = String(repeating: "1", count: 32)
        let saved = try await service.context(operation: op)
        await wire.plan(try JSONEncoder().encode(saved))
        let http = try LitePurchaseHTTPService(origin: service.origin, environment: "Sandbox", transport: wire)
        let result = try await http.context(operation: op, existingOnly: true)
        XCTAssertEqual(result, saved)
        let requests = await wire.requests()
        XCTAssertEqual(requests.count, 1)
        let data = try XCTUnwrap(requests.first?.httpBody)
        XCTAssertEqual(try JSONDecoder().decode([String:String].self, from: data),
                       ["anon_id": saved.installation, "operation": op, "mode": "existing"])
    }
    func testContextAndConfirmUseExactSignedRoutesAndNoClientTier()async throws {
        let w=PurchaseWire(),s=PurchaseService(),op=String(repeating:"1",count:32)
        let c=try await s.context(operation:op)
        let http=try LitePurchaseHTTPService(origin:s.origin,environment:"Sandbox",transport:w)
        await w.plan(try JSONEncoder().encode(c));let result=try await http.context(operation:op);XCTAssertEqual(result,c)
        let ack=try await s.confirm(c,event:event());await w.plan(try JSONEncoder().encode(ack))
        let confirmed=try await http.confirm(c,event:event());XCTAssertEqual(confirmed,ack)
        let requests=await w.requests();XCTAssertEqual(requests.map{$0.url!.path},["/api/v1/lite/purchase/context","/api/v1/lite/purchase/confirm"])
        let body=try JSONSerialization.jsonObject(with:requests[1].httpBody!) as! [String:String]
        XCTAssertEqual(Set(body.keys),["anon_id","operation","signed_transaction"])
    }
    func testWrongEnvironmentResponseRejected()async throws {
        let w=PurchaseWire(),s=PurchaseService();s.environment="Production";let op=String(repeating:"1",count:32)
        let c=try await s.context(operation:op);await w.plan(try JSONEncoder().encode(c))
        let http=try LitePurchaseHTTPService(origin:s.origin,environment:"Sandbox",transport:w)
        do{_=try await http.context(operation:op);XCTFail()}catch{}
    }
    func testRedirectedOrFailedResponseNeverConfirms()async throws {
        for url in [URL(string:"https://evil.invalid/api/v1/lite/purchase/context")!,URL(string:"https://synthetic.invalid/api/v1/lite/purchase/context?q=1")!] {
            let w=PurchaseWire(),s=PurchaseService(),op=String(repeating:"1",count:32)
            let c=try await s.context(operation:op);await w.plan(try JSONEncoder().encode(c),url:url)
            let http=try LitePurchaseHTTPService(origin:s.origin,environment:"Sandbox",transport:w)
            do{_=try await http.context(operation:op);XCTFail()}catch{}
        }
    }
    func testHTTPFactoryRejectsLocalOrXcodeProductionMixing()throws {
        let w=PurchaseWire()
        for url in ["http://synthetic.invalid","https://u:p@synthetic.invalid","https://synthetic.invalid/x","https://synthetic.invalid?q=1"] {
            XCTAssertThrowsError(try LitePurchaseHTTPService(origin:URL(string:url)!,environment:"Sandbox",transport:w))
        }
        XCTAssertThrowsError(try LitePurchaseHTTPService(origin:URL(string:"https://synthetic.invalid")!,environment:"Xcode",transport:w))
    }
}
