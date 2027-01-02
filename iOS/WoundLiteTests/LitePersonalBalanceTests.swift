import XCTest
import SwiftUI
@testable import WoundLite

private actor BalanceTransport: LiteAuthenticatedTransport {
    var owner = String(repeating: "1", count: 32)
    let data: Data
    var status = 200
    func respond(status: Int) { self.status = status }
    var requests: [URLRequest] = []
    var loseOwner: Bool
    init(_ data: Data, loseOwner: Bool = false) { self.data = data; self.loseOwner = loseOwner }
    func installation() -> String { owner }
    func send(_ request: URLRequest, installation: String) throws -> (Data, HTTPURLResponse) {
        requests.append(request)
        if loseOwner { owner = String(repeating: "3",count:32) }
        return (data, HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
    }
}

@MainActor final class LitePersonalBalanceTests: XCTestCase {
    let account = String(repeating: "2", count: 64)
    let day = 1_790_000_000
    var date: Date { Date(timeIntervalSince1970:Double(day)) }
    var context: LiteDeletionContext {
        LiteDeletionContext(origin:"https://native.example.com",installation:String(repeating:"1",count:32),account:account)
    }
    func data(_ overrides: [String:Any] = [:]) throws -> Data {
        let values: [String:Any] = ["v":1,"account_sha256":account,"as_of":day,"resets_at":(day/86400+1)*86400,
                                    "used":1,"pending":1,"limit":2,"remaining":0,"attempt_limit_reached":false]
        return try JSONSerialization.data(withJSONObject: values.merging(overrides){_,n in n})
    }
    private func checked(_ fields: [String: Any]) throws -> LitePersonalBalance {
        let value = try JSONDecoder().decode(LitePersonalBalance.self, from: data(fields))
        try value.validate(account: account, at: date)
        return value
    }

    func testExplicitPlanDrivesTheOfferEvenWhenTheLimitChanges() async throws {
        let paid = try checked(["plan": "plus", "plus_limit": 2])
        var checkedApple = false, refreshed = false
        await LiteOfferPlanStatus.observe(fetch: { paid }, checkSavedPurchase: { checkedApple = true },
                                           waitUntil: { _ in }, publish: { _ in })
        XCTAssertFalse(checkedApple)
        XCTAssertEqual(paid.plan, .plus)
        await LiteOfferPlanStatus.available(paid).handlePurchaseTap(displayed: paid, at: date,
            refresh: { refreshed = true }, purchase: { XCTFail("Already on Plus") })
        XCTAssertTrue(refreshed)

        let free = try checked(["plan": "free", "limit": 3, "plus_limit": 12, "used": 10, "pending": 0])
        XCTAssertEqual(free.plan, .free)
        XCTAssertTrue(free.canGainUsesWithPlus)
        await LiteOfferPlanStatus.observe(fetch: { free }, checkSavedPurchase: { checkedApple = true },
                                           waitUntil: { _ in }, publish: { _ in })
        XCTAssertTrue(checkedApple)
        var purchased = false
        await LiteOfferPlanStatus.available(free).handlePurchaseTap(displayed: free, at: date,
            refresh: { XCTFail("Fresh free account") }, purchase: { purchased = true })
        XCTAssertTrue(purchased)
    }

    func testNoUpgradePromiseWithoutVerifiedPlusCapacity() throws {
        let exhausted: [String: Any] = ["plan": "free", "limit": 3, "used": 3, "pending": 0]
        for fields: [String: Any] in [
            [:], ["plus_limit": 12, "used": 12], ["plus_limit": 12, "pending": 1],
            ["plus_limit": 12, "attempt_limit_reached": true], ["plan": "plus", "plus_limit": 3]
        ] {
            let balance = try checked(exhausted.merging(fields) { _, new in new })
            XCTAssertFalse(balance.canGainUsesWithPlus)
        }
    }

    func testLegacyPlansAndMalformedPlanResponses() throws {
        XCTAssertEqual(try checked([:]).plan, .free)
        XCTAssertEqual(try checked(["limit": 10, "remaining": 8]).plan, .plus)
        XCTAssertEqual(try checked(["plan": "plus", "limit": 5, "remaining": 3]).plan, .plus)
        for fields: [String: Any] in [
            ["limit": 5, "remaining": 3], ["plus_limit": 10], ["plan": NSNull()], ["plan": 1],
            ["plan": "unknown"], ["plan": "plus", "plus_limit": 10], ["plan": "free", "plus_limit": NSNull()],
            ["plan": "free", "plus_limit": 0], ["plan": "free", "limit": 0], ["plan": "free", "limit": -1]
        ] {
            XCTAssertThrowsError(try checked(fields))
        }
    }

    func testServiceUnavailableCannotPresentAnUpgradeEvenWithAFreeBody() async throws {
        let wire = BalanceTransport(try data(["plan": "free", "plus_limit": 10, "used": 2, "pending": 0]))
        await wire.respond(status: 503)
        var states: [LiteOfferPlanStatus] = []
        await LiteOfferPlanStatus.observe(fetch: {
            try await LitePersonalBalance.fetch(context: self.context, transport: wire, now: { self.date })
        }, checkSavedPurchase: { XCTFail("Unavailable plan must not proceed") },
           waitUntil: { _ in XCTFail("No verified balance") }, publish: { states.append($0) })
        XCTAssertEqual(states, [.checking, .unavailable])
    }

    func testOfferRechecksAtUTCResetAndStopsAfterSecondSnapshotExpires() async throws {
        let midnight = (day / 86400 + 1) * 86400
        let free = try JSONDecoder().decode(LitePersonalBalance.self, from: data(["as_of": midnight - 2]))
        let plus = try JSONDecoder().decode(LitePersonalBalance.self, from: data([
            "as_of": midnight, "resets_at": midnight + 86400, "limit": 10, "remaining": 8
        ]))
        var received: [LiteOfferPlanStatus] = [], deadlines: [Date] = []
        var reads = 0
        await LiteOfferPlanStatus.observe(fetch: {
            reads += 1
            return reads == 1 ? free : plus
        }, waitUntil: { deadlines.append($0) }, publish: { received.append($0) })
        XCTAssertEqual(reads, 2)
        XCTAssertEqual(deadlines, [midnight, midnight + 300].map { Date(timeIntervalSince1970: Double($0)) })
        XCTAssertEqual(received, [.checking, .available(free), .checking, .available(plus), .expired])
    }

    func testExpiredPurchaseTapOnlyRefreshesAndRequiresANewTap() async throws {
        let balance = try JSONDecoder().decode(LitePersonalBalance.self, from: data())
        let renewed = try JSONDecoder().decode(LitePersonalBalance.self, from: data(["as_of": day + 300]))
        var refreshes = 0, purchases = 0
        let boundary = date.addingTimeInterval(300)
        await LiteOfferPlanStatus.available(balance).handlePurchaseTap(displayed: balance, at: boundary,
            refresh: { refreshes += 1 }, purchase: { purchases += 1 })
        XCTAssertEqual(refreshes, 1)
        XCTAssertEqual(purchases, 0)
        await LiteOfferPlanStatus.available(renewed).handlePurchaseTap(displayed: renewed, at: boundary,
            refresh: { refreshes += 1 }, purchase: { purchases += 1 })
        XCTAssertEqual(refreshes, 1)
        XCTAssertEqual(purchases, 1)
    }

    func testStaleFreeButtonCannotStartPaymentAfterPlanChanges() async throws {
        let free = try JSONDecoder().decode(LitePersonalBalance.self, from: data())
        let paid = try JSONDecoder().decode(LitePersonalBalance.self, from: data(["limit": 10, "remaining": 8]))
        for state: LiteOfferPlanStatus in [.checking, .available(paid), .unavailable, .expired] {
            var refreshed = false
            await state.handlePurchaseTap(displayed: free, at: date, refresh: { refreshed = true },
                                         purchase: { XCTFail("A replaced offer cannot start payment") })
            XCTAssertTrue(refreshed)
        }
    }

    func testFailedFirstPlanReadWaitsForExplicitRetry() async {
        var received: [LiteOfferPlanStatus] = []
        await LiteOfferPlanStatus.observe(fetch: { throw LiteAccountFailure.unavailable },
                                          waitUntil: { _ in XCTFail("Failed requests have no freshness deadline") },
                                          publish: { received.append($0) })
        XCTAssertEqual(received, [.checking, .unavailable])
    }

    func testFailedRefreshDropsPreviousOfferAndStopsReading() async throws {
        let balance = try JSONDecoder().decode(LitePersonalBalance.self, from: data())
        var received: [LiteOfferPlanStatus] = []
        await LiteOfferPlanStatus.observe(fetch: {
            if received.contains(.available(balance)) { throw LiteAccountFailure.unavailable }
            return balance
        }, waitUntil: { _ in }, publish: { received.append($0) })
        XCTAssertEqual(received, [.checking, .available(balance), .checking, .unavailable])
    }

    func testLeavingTheOfferDuringExpiryWaitPreventsSecondRead() async throws {
        let balance = try JSONDecoder().decode(LitePersonalBalance.self, from: data())
        var received: [LiteOfferPlanStatus] = []
        await Task { @MainActor in
            await LiteOfferPlanStatus.observe(fetch: { balance }, waitUntil: { _ in
                withUnsafeCurrentTask { $0?.cancel() }
            }, publish: { received.append($0) })
        }.value
        XCTAssertEqual(received, [.checking, .available(balance)])
    }

    func testCancelledPlanRequestCannotPublishLateAccountBalance() async throws {
        let balance = try JSONDecoder().decode(LitePersonalBalance.self, from: data())
        var received: [LiteOfferPlanStatus] = []
        await Task { @MainActor in
            await LiteOfferPlanStatus.observe(fetch: {
                withUnsafeCurrentTask { $0?.cancel() }
                return balance
            }, waitUntil: { _ in XCTFail("Expired account must not start a timer") },
               publish: { received.append($0) })
        }.value
        XCTAssertEqual(received, [.checking])
    }

    func testQueryUsesOnlyOriginalOwnerAndAccountWithoutPhotoOrOperation() async throws {
        let transport = try BalanceTransport(data())
        let value = try await LitePersonalBalance.fetch(context: context, transport: transport, now: { self.date })
        let requests = await transport.requests
        XCTAssertEqual(requests.count,1)
        XCTAssertEqual(requests[0].url?.absoluteString,context.origin+LitePersonalBalance.path)
        XCTAssertEqual(requests[0].httpMethod,"POST")
        let body = try XCTUnwrap(requests[0].httpBody)
        XCTAssertEqual(try JSONSerialization.jsonObject(with:body) as? [String:String],
                       ["anon_id":context.installation,"account_sha256":account])
        XCTAssertEqual(value.remaining,0)
        XCTAssertEqual(value.pending,1)
        XCTAssertTrue(value.isFresh(at:date))
        XCTAssertFalse(value.isFresh(at:date.addingTimeInterval(300)))
    }
    func testPlanReadShowsAppUpdateOnlyForExactDeviceResponseFromSameInstallation() async throws {
        for (body, losesOwner, expected) in [
            (#"{"error":"lite_attestation_required"}"#, false, LiteOfferPlanStatus.appVerificationRequired),
            (#"{"error":"lite_attestation_required"}"#, true, .unavailable),
            (#"{"error":"expired_session"}"#, false, .unavailable)
        ] {
            let transport = BalanceTransport(Data(body.utf8), loseOwner: losesOwner)
            await transport.respond(status: 401)
            var received: [LiteOfferPlanStatus] = []
            await LiteOfferPlanStatus.observe(fetch: {
                try await LitePersonalBalance.fetch(context: self.context, transport: transport, now: { self.date })
            }, waitUntil: { _ in XCTFail("Unverified plan must not enable purchases") },
               publish: { received.append($0) })
            XCTAssertEqual(received, [.checking, expected])
        }
    }
    func testBalanceWaitOnlyForCurrentInstallationAndExactServiceBudget() async throws {
        let bytes = Data(#"{"error":"lite_service_budget","retry_after":57}"#.utf8)
        for changed in [true, false] {
            let wire = BalanceTransport(bytes, loseOwner: changed)
            await wire.respond(status: 429)
            do { _ = try await LitePersonalBalance.fetch(context: context, transport: wire, now: { self.date }); XCTFail() }
            catch { XCTAssertEqual((error as? LiteServiceBudgetWait)?.seconds, changed ? nil : 57) }
        }
    }

    func testBalanceWaitCopyShowsLocalDateAndTimeInBothLanguages() {
        for language in ["zh_Hant_TW", "en_US"] {
            let locale = Locale(identifier: language)
            let time = Date.FormatStyle(date: .numeric, time: .standard).locale(locale).format(date)
            let message = LiteBalanceRetryNotice<EmptyView>.message(deadline: date, locale: locale)
            XCTAssertTrue(message.contains(time))
            XCTAssertTrue(message.contains(language == "en_US" ? "plan and allowance" : "方案與額度"))
            XCTAssertFalse(message.contains("登入") || message.contains("sign in"))
        }
    }

    func testForeignAccountOldDayOrResearchQuotaCannotAppearAsPersonalBalance() throws {
        for changes: [String:Any] in [["account_sha256":String(repeating:"4",count:64)],
                                      ["remaining":2],["pending":31],["used":-1],["resets_at":day],
                                      ["as_of":Int.max],["as_of":day+120]] {
            let v = try JSONDecoder().decode(LitePersonalBalance.self,from:data(changes))
            XCTAssertThrowsError(try v.validate(account:account,at:date))
        }
        let paid = try JSONDecoder().decode(LitePersonalBalance.self,from:data(["limit":10,"remaining":8]))
        try paid.validate(account:account,at:date)
        XCTAssertThrowsError(try paid.validate(account:account,at:Date(timeIntervalSince1970:Double(paid.resets_at))))
        let downgraded = try JSONDecoder().decode(LitePersonalBalance.self,from:data(["used":10,"pending":0]))
        try downgraded.validate(account:account,at:date)
    }
    func testInstallationSwitchDuringQueryRejectsReply() async throws {
        let transport = try BalanceTransport(data(),loseOwner:true)
        do {
            _ = try await LitePersonalBalance.fetch(context: context, transport: transport, now: { self.date })
            XCTFail("balance escaped original installation")
        } catch { XCTAssertTrue(error is LiteAccountFailure) }
    }
    func testResearchFiveCannotCrossRegistrationOriginParticipationOrExpiry() throws {
        let reset=Date(timeIntervalSince1970:Double(day+600))
        let quota=try XCTUnwrap(LiteCloudQuota.parse(["scope":"installation","operation":"segment","limit":5,"used":1,
                "remaining":4,"resets_at":ISO8601DateFormatter().string(from: reset)]))
        let scope=LiteCaptureResearchScope(origin:"https://research.example.com",epoch:nil)
        let receipt=LiteResearchQuotaReceipt(quota:quota,scope:scope,owner:context.installation)
        XCTAssertEqual(receipt.current(at:date,scope:scope,registeredOwner:context.installation)?.remaining,4)
        XCTAssertNil(receipt.current(at:date,scope:scope,registeredOwner:nil))
        XCTAssertNil(receipt.current(at:date,scope:scope,registeredOwner:String(repeating:"9",count:32)))
        XCTAssertNil(receipt.current(at:date,scope:.init(origin:context.origin,epoch:nil),registeredOwner:context.installation))
        XCTAssertNil(receipt.current(at:date,scope:.init(origin:scope.origin,epoch:String(repeating:"a",count:32)),registeredOwner:context.installation))
        XCTAssertNil(receipt.current(at:date,scope:nil,registeredOwner:context.installation))
        XCTAssertNil(receipt.current(at:reset,scope:scope,registeredOwner:context.installation))
    }

    func testOfferSeparatesAttemptsPendingCompletedAndRemainingUses() throws {
        let cases: [([String: Any], String, String)] = [
            (["attempt_limit_reached": true], "今日辨識嘗試已達上限", "You have reached today’s analysis attempt limit."),
            ([:], "目前沒有可用次數。", "No analyses available right now."),
            (["used": 2, "pending": 0], "今天的辨識額度已用完。", "You have used today’s analysis allowance."),
            (["limit": 10, "remaining": 8], "今天還可辨識 8 次", "Analyses left today: 8")
        ]
        for (fields, zh, en) in cases {
            let value = try checked(fields)
            let detail = value.pending > 0
            XCTAssertEqual(value.availabilityMessage(locale: Locale(identifier: "zh-Hant")),
                           zh + (detail ? "\n已用 1 次，預留 1 次。預留不代表辨識成功。" : ""))
            XCTAssertEqual(value.availabilityMessage(locale: Locale(identifier: "en")),
                           en + (detail ? "\nUsed 1 · Reserved 1. A reservation does not confirm a result." : ""))
        }
    }

    func testUnsettledAnalysisShowsUsedAndReservedWithoutSuggestingUpgrade() throws {
        let values: [([String: Any], String, String)] = [
            (["used": 0, "remaining": 1], "今天還可辨識 1 次", "Analyses left today: 1"),
            (["used": 0, "pending": 2], "目前沒有可用次數。", "No analyses available right now."),
            (["plan": "plus", "limit": 15, "used": 10, "pending": 2, "remaining": 3],
             "今天還可辨識 3 次", "Analyses left today: 3"),
            (["plan": "free", "used": 3, "plus_limit": 12], "目前沒有可用次數。", "No analyses available right now.")
        ]
        for (fields, zh, en) in values {
            let value = try checked(fields)
            XCTAssertFalse(value.canGainUsesWithPlus)
            XCTAssertEqual(value.availabilityMessage(locale: Locale(identifier: "zh_Hant_TW")),
                           "\(zh)\n已用 \(value.used) 次，預留 \(value.pending) 次。預留不代表辨識成功。")
            XCTAssertEqual(value.availabilityMessage(locale: Locale(identifier: "en_US")),
                           "\(en)\nUsed \(value.used) · Reserved \(value.pending). A reservation does not confirm a result.")
        }
    }

    func testQuotaMessageAfterStatusLookupOrDayResetDropsPriorReservation() throws {
        let old = try checked(["used": 0, "remaining": 1])
        let settled = try checked(["used": 1, "remaining": 1, "pending": 0])
        XCTAssertEqual(old.remaining, settled.remaining)
        XCTAssertNotEqual(old.availabilityMessage(locale: Locale(identifier: "en")), settled.availabilityMessage(locale: Locale(identifier: "en")))
        XCTAssertEqual(settled.availabilityMessage(locale: Locale(identifier: "zh-Hant")), "今天還可辨識 1 次")
        let next = try JSONDecoder().decode(LitePersonalBalance.self, from: data([
            "as_of": old.resets_at, "resets_at": old.resets_at + 86400, "used": 0, "pending": 0, "remaining": 2
        ]))
        let reset = Date(timeIntervalSince1970: Double(old.resets_at))
        XCTAssertFalse(old.isFresh(at: reset))
        try next.validate(account: account, at: reset)
        XCTAssertEqual(next.availabilityMessage(locale: Locale(identifier: "en")), "Analyses left today: 2")
        XCTAssertEqual(next.availabilityMessage(locale: Locale(identifier: "zh-Hant")), "今天還可辨識 2 次")
    }

    func testOnlyExhaustedFreeAccountWithAvailablePlusCapacityGetsUpgradeLink() throws {
        let cases: [([String: Any], Bool)] = [
            (["used": 2, "pending": 0], true),
            (["used": 9, "pending": 0], true),
            (["used": 10, "pending": 0], false),
            (["used": 2, "pending": 0, "attempt_limit_reached": true], false),
            (["used": 10, "pending": 0, "limit": 10], false),
            (["used": 1, "pending": 0, "remaining": 1], false),
            ([:], false)
        ]
        for (fields, expected) in cases {
            let value = try JSONDecoder().decode(LitePersonalBalance.self, from: data(fields))
            try value.validate(account: account, at: date)
            XCTAssertEqual(value.canGainUsesWithPlus, expected)
        }
    }

    func testPendingShortcutRequiresOccupiedSlotsRatherThanCompletedOrAttemptLimit() throws {
        for (overrides, expected): ([String: Any], Bool) in [
            ([:], true), (["used": 0, "pending": 2], true), (["limit": 10, "used": 9], true),
            (["attempt_limit_reached": true], false), (["used": 2], false),
            (["remaining": 1, "used": 0], false), (["used": 2, "pending": 0], false)
        ] {
            let value = try JSONDecoder().decode(LitePersonalBalance.self, from: data(overrides))
            try value.validate(account: account, at: date)
            XCTAssertEqual(value.waitingForReservedUses, expected)
        }
    }

    func testPendingShortcutRequiresAdmittedLocalOperationOnSameAccountInstallationOriginAndDay() throws {
        let balance = try JSONDecoder().decode(LitePersonalBalance.self, from: data())
        let scope = LitePendingCaptureScope(balance: balance, account: .init(generation: 1, token: "test"), context: context)
        let op = String(repeating: "a", count: 32)
        let digest = String(repeating: "b", count: 64)
        func make(owner: String? = nil, installation: String? = nil, origin: String? = nil,
                  offset: Int = 0, state: String = "ready", action: String = "run",
                  outcome: String = "reserved") throws -> LiteServiceRecord {
            let utc = day / 86400 + offset
            let receipt = LiteServiceReceipt(day: utc, operation: op, request_digest: digest, outcome: outcome,
                                             result_sha256: nil, grant_sha256: digest, admitted_limit: 2)
            var record = LiteServiceRecord(captureID: op, operation: op, origin: origin ?? context.origin,
                installation: installation ?? context.installation, imageSHA256: digest, width: 10, height: 20)
            record.accountSHA256 = owner
            record.day = utc
            record.requestDigest = digest
            record.next = action
            record.reply = .init(state: state, operation: op, day: utc, retry_action: action, research_stored: false,
                receipt: receipt, result: nil, result_json: nil, service_result_stored: false, result_expires: (utc + 1) * 86400)
            try record.validate()
            return record
        }
        XCTAssertTrue(scope.contains(try make(owner: account)))
        XCTAssertTrue(scope.contains(try make(owner: account, state: "pending", action: "status", outcome: "running")))
        XCTAssertFalse(scope.contains(try make()))
        XCTAssertFalse(scope.contains(try make(owner: String(repeating: "f", count: 64))))
        XCTAssertFalse(scope.contains(try make(owner: account, installation: String(repeating: "e", count: 32))))
        XCTAssertFalse(scope.contains(try make(owner: account, origin: "https://other.example.com")))
        XCTAssertFalse(scope.contains(try make(owner: account, offset: -1)))
        XCTAssertFalse(scope.contains(try make(owner: account, state: "cancelled", action: "none", outcome: "cancelled")))
        var unsent = try make(owner: account)
        unsent.reply = nil
        XCTAssertFalse(scope.contains(unsent))
    }

    func testOnlyCurrentDaySnapshotIsFreshAtUTCReset() throws {
        let end=(day/86400+1)*86400, stamp=end-3
        let v = try JSONDecoder().decode(LitePersonalBalance.self,from:data(["as_of":stamp,"attempt_limit_reached":true]))
        let now=Date(timeIntervalSince1970:Double(stamp))
        try v.validate(account:account,at:now)
        XCTAssertTrue(v.isFresh(at:now)); XCTAssertFalse(v.isFresh(at:now.addingTimeInterval(3)))
    }
}
