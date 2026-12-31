import XCTest
import SwiftUI
import PDFKit
import ImageIO
import CryptoKit
@testable import WoundLite

private let sessionTime = 1_800_000_000
private let sessionToken = "10000000-0000-4000-8000-000000000001"
private let sessionHash = String(repeating: "a", count: 64)

private actor SessionJournal: LiteServiceJournal {
    var rows = [String: Data]()
    var fails = false
    func load(_ id: String) -> Data? { rows[id] }
    func replace(_ id: String, expected: Data?, with data: Data) throws {
        guard !fails, rows[id] == expected else { throw LiteServiceFailure.conflict }
        rows[id] = data
    }
    func fail(_ value: Bool) { fails = value }
    func snapshot() -> [String: Data] { rows }
    func corruptRecognition() throws {
        guard let key = rows.first(where: { $0.value.range(of: Data("captureID".utf8)) != nil })?.key else {
            throw LiteServiceFailure.invalidState
        }
        rows[key] = Data("broken-existing-record".utf8)
    }
}

@MainActor private final class SessionApple: LiteAppleIdentityProvider {
    var calls = 0, allowed = true
    var cancelled = false
    var onSignIn: (() async -> Void)?
    func signIn(_ c: LiteAccountChallenge) async throws -> LiteAppleIdentity {
        calls += 1
        await onSignIn?()
        if cancelled { throw LiteAccountFailure.cancelled }
        return LiteAppleIdentity(identityToken: "synthetic-jwt", state: c.state, user: "synthetic-user", authorizationCode: "one-use-code")
    }
    var onAuthorized: (() async -> Void)?
    func authorized(user: String) async throws -> Bool {
        await onAuthorized?()
        return allowed
    }
}

@MainActor private final class SessionStoreKit: LitePurchaseProvider {
    let event = LitePurchaseEvent(transaction: "123", original: "100", token: sessionToken,
        product: "com.woundai.lite.plus.monthly", environment: "Sandbox", signed: "synthetic-jws")
    var buys = 0, finishes = 0, restores = 0, pending = false
    var unfinishedReads = 0
    var stream: AsyncStream<LitePurchaseUpdate>.Continuation?
    var onFinish: (() -> Void)?
    var beforePayment: (() async -> Void)?
    func monthlyOffer() async throws -> LiteMonthlyOffer { nativeTestOffer }
    func knownPurchases() async throws -> [LitePurchaseEvent] { pending ? [event] : [] }
    func purchase(offer: LiteMonthlyOffer, token: UUID, checkAccount: @MainActor () throws -> Void) async throws -> LitePurchaseOutcome {
        await beforePayment?()
        try checkAccount()
        XCTAssertEqual(token.uuidString.lowercased(), sessionToken)
        XCTAssertEqual(offer, nativeTestOffer); buys += 1; pending = true
        return .completed(event)
    }
    func restore() async throws -> [LitePurchaseEvent] { restores += 1; return [event] }
    func unfinished() async throws -> [LitePurchaseEvent] { unfinishedReads += 1; return pending ? [event] : [] }
    func updates() -> AsyncStream<LitePurchaseUpdate> { AsyncStream { stream = $0 } }
    func finish(_ event: LitePurchaseEvent) async throws { finishes += 1; pending = false; onFinish?() }
}

private actor SessionWire: LiteAuthenticatedTransport {
    var owner = "synthetic-native-service", registrations = 0
    var paths = [String](), session: [String: Any]?, ended = false, closed = false
    var production = false, lostConfirmation = false, lostRun = false
    var complexResultOnStatus = false
    func reportComplexResultOnStatus() { complexResultOnStatus = true }
    var statusUnavailable = false, woundResponseCode = 200
    private var statusDenial: String?
    func rejectAccountStatus(_ code: String) { statusDenial = code }
    private var rejectsRecognitionApp = false
    func rejectRecognitionApp() { rejectsRecognitionApp = true }
    var lostPrepare = false, preparedOnStatus = false, renewable = false
    private var waitingForOwner = false
    func awaitOwnerReview(_ waiting: Bool) { waitingForOwner = waiting }
    var challengeStatus = 200
    private var budgetPath: String?
    private var budgetReason = "lite_service_budget"
    private var budgetSeconds = 60
    func budget(_ path: String?, seconds: Int = 60, reason: String = "lite_service_budget") {
        budgetPath = path; budgetSeconds = seconds; budgetReason = reason
    }
    private var photoStatusReply: (String, String, Int)?
    func useSavedStatusAgain() { photoStatusReply = nil }
    func replyToPhotoStatus(_ body: String, type: String = "application/json", code: Int = 404) {
        photoStatusReply = (body, type, code)
    }
    private var testDenial: (path: String?, reason: String, keep: Bool, status: Int)?
    func denyTestAccess(_ path: String?, reason: String, keep: Bool = true, status: Int = 403) {
        testDenial = (path, reason, keep, status)
    }
    private var appDeniedOnAccountPath: String?
    func denyAppOnAccountPath(_ path: String?) { appDeniedOnAccountPath = path }
    var loginAccount = sessionHash
    func setLoginAccount(_ hash: String) { loginAccount = hash }
    private var cancelBalancePostflight = false
    func cancelFinalBalanceRead() { cancelBalancePostflight = true }
    var afterContext: (@Sendable () async -> Void)?
    var beforeInstallation: (@Sendable () async -> Void)?
    var activeWounds = [String](), woundRevision = 0, woundLimit = 5
    func useWoundLimit(_ limit: Int) { woundLimit = limit }
    var afterWoundSnapshot: (@Sendable () async -> Void)?
    var beforeServiceStatus: (@MainActor @Sendable () async -> Void)?
    let golden: [String: Any]
    init(owner: String = "synthetic-native-service", contours: [[[Int]]]? = nil) throws {
        self.owner = owner
        let file = try XCTUnwrap(Bundle(for: LiteNativeSessionTests.self).url(forResource: "lite_service_operation", withExtension: "json"))
        var fixture = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        if let contours {
            var completed = try XCTUnwrap(fixture["completed"] as? [String: Any])
            var result = try XCTUnwrap(completed["result"] as? [String: Any])
            var receipt = try XCTUnwrap(completed["receipt"] as? [String: Any])
            result["wound_polygons"] = contours
            receipt["outcome"] = contours.isEmpty ? "empty" : "succeeded"
            let bytes = try JSONSerialization.data(withJSONObject: result, options: [.sortedKeys])
            receipt["result_sha256"] = LiteServiceBytes.hash(bytes)
            completed["result"] = result; completed["result_json"] = String(decoding: bytes, as: UTF8.self)
            completed["receipt"] = receipt; fixture["completed"] = completed
        }
        golden = fixture
    }
    func installation() async -> String {
        let callback = beforeInstallation
        beforeInstallation = nil
        await callback?()
        return owner
    }
    func onNextInstallation(_ callback: @escaping @Sendable () async -> Void) { beforeInstallation = callback }
    func register() -> String { registrations += 1; return owner }
    func counts() -> [String: Int] {
        var r = Dictionary(paths.map { ($0, 1) }, uniquingKeysWith: +); r["registration"] = registrations; return r
    }
    func setProduction() { production = true }
    func loseConfirmation() { lostConfirmation = true }
    func loseRun() { lostRun = true }
    func losePrepareBeforeReady() { lostPrepare = true; preparedOnStatus = true }
    func useRenewableSession() { renewable = true }
    func onContext(_ closure: @escaping @Sendable () async -> Void) { afterContext = closure }
    func onServiceStatus(_ callback: @escaping @MainActor @Sendable () async -> Void) { beforeServiceStatus = callback }
    func onWoundRead(_ closure: @escaping @Sendable () async -> Void) { afterWoundSnapshot = closure }
    func changeOwner() { owner = "other-installation" }
    func failStatus() { statusUnavailable = true }
    func setChallengeStatus(_ code: Int) { challengeStatus = code }
    func rejectWoundResponse() { woundResponseCode = 401 }
    func send(_ request: URLRequest, installation: String) async throws -> (Data, HTTPURLResponse) {
        XCTAssertEqual(installation, owner)
        let path = request.url!.path.replacingOccurrences(of: "/api/v1/lite/", with: "")
        paths.append(path)
        let body = (try? JSONSerialization.jsonObject(with: request.httpBody ?? Data())) as? [String: Any] ?? [:]
        let operation = body["operation"] as? String ?? ""
        var result = [String: Any](), code = 200
        switch path {
        case _ where path == budgetPath:
            code = 429
            result = ["error": budgetReason, "retry_after": budgetSeconds]
        case _ where path == testDenial?.path:
            code = testDenial!.status
            if code == 401 && testDenial!.reason == "lite_sign_in_required" {
                let rejection = #"{"keep_local":true, "error":"lite_sign_in_required"}"# + "\n"
                return (Data(rejection.utf8), HTTPURLResponse(url: request.url!, statusCode: code,
                    httpVersion:nil, headerFields:["Content-Type":"application/json; charset=utf-8"])!)
            }
            result = ["error": testDenial!.reason, "keep_local": testDenial!.keep]
        case _ where path == appDeniedOnAccountPath:
            code = 401
            result = ["error": "lite_attestation_required"]
        case "account/challenge":
            code = challengeStatus
            ended = false
            result = ["v": 1, "installation": owner, "operation": operation, "nonce": sessionHash,
                "state": String(repeating: "b", count: 64), "created_at": sessionTime,
                "expires_at": sessionTime + 300, "audience": "com.woundai.lite", "authorization_code_required": true]
        case "account/confirm" where waitingForOwner:
            code = 202
            result = ["error": "lite_owner_review_pending", "keep_local": true, "operation": operation,
                      "explicit_sign_in_required": true, "retry_saved_code": false]
        case "account/confirm":
            session = ["v": 1, "state": "signed_in", "installation": owner, "operation": operation,
                "account_sha256": loginAccount, "app_account_token": sessionToken, "expires_at": sessionTime + 900]
            if renewable {
                session?["renewal_generation"] = 0; session?["renewed_at"] = sessionTime
                session?["family_expires_at"] = sessionTime + 30 * 86400
            }
            result = session!
        case "account/renew":
            guard renewable, !ended, !closed, let current = session,
                  let n = current["renewal_generation"] as? Int, body["expected_generation"] as? Int == n,
                  current["operation"] as? String == operation,
                  let expiry = current["expires_at"] as? Int else { throw LiteAccountFailure.invalid }
            session?["renewal_generation"] = n + 1
            session?["renewed_at"] = expiry
            session?["expires_at"] = expiry + 900
            result = session!
        case "account/status":
            if let denial = statusDenial {
                code = 401
                result = ["error": denial]
            } else {
                guard !ended, !closed, !statusUnavailable, let current = session else { throw LiteAccountFailure.unavailable }
                result = current
            }
        case "account/logout": ended = true; result = ["v": 1, "state": "signed_out", "installation": owner, "operation": operation]
        case "service/balance":
            if cancelBalancePostflight {
                cancelBalancePostflight = false
                // Transport and decoding both verify installation. Cancel at
                // the next lookup, inside the final local context check.
                beforeInstallation = {
                    await self.onNextInstallation {
                        await self.onNextInstallation { withUnsafeCurrentTask { $0?.cancel() } }
                    }
                }
            }
            XCTAssertEqual(body["account_sha256"] as? String, loginAccount)
            XCTAssertEqual(body["anon_id"] as? String, owner)
            result = ["v":1, "account_sha256":loginAccount, "as_of":sessionTime,
                      "resets_at":(sessionTime / 86400 + 1) * 86400, "used":0, "pending":0,
                      "limit":2, "remaining":2, "attempt_limit_reached":false]
        case "service/wounds":
            code = woundResponseCode
            XCTAssertEqual(body["account_sha256"] as? String, sessionHash)
            let action = body["action"] as? String
            var decision: String?
            if action != "status" {
                XCTAssertEqual(body["revision"] as? Int, woundRevision)
                let wound = try XCTUnwrap(body["wound_id"] as? String)
                decision = "confirmed"
                if action == "open", !activeWounds.contains(wound) {
                    if activeWounds.count >= woundLimit {
                        code = 409
                        decision = "limit"
                    } else {
                        activeWounds.append(wound); woundRevision += 1
                    }
                }
                if action == "finish", activeWounds.contains(wound) { activeWounds.removeAll { $0 == wound }; woundRevision += 1 }
            }
            result = ["schema":"lite.wounds/1", "account_sha256":sessionHash,"revision":woundRevision,
                      "limit":woundLimit,"active":activeWounds]
            if let decision { result["decision"] = decision }
            if action == "status", let callback = afterWoundSnapshot {
                afterWoundSnapshot = nil
                await callback()
            }
        case "purchase/context":
            // A new context issued after renewal must not predate the renewed session.
            let issued = session?["renewed_at"] as? Int ?? sessionTime
            result = ["v": 1, "operation": operation, "installation": owner, "account_sha256": sessionHash,
                "app_account_token": sessionToken, "registration_sha256": sessionHash, "scope_sha256": sessionHash,
                "product_id": "com.woundai.lite.plus.monthly", "environment": production ? "Production" : "Sandbox",
                "created_at": issued, "expires_at": issued + 900]
            let callback = afterContext; afterContext = nil; await callback?()
        case "purchase/confirm":
            if lostConfirmation { lostConfirmation = false; throw LitePurchaseFailure.unavailable }
            result = ["v": 1, "state": "associated", "account_sha256": sessionHash, "app_account_token": sessionToken,
                "transaction_id": "123", "original_transaction_id": "100", "product_id": "com.woundai.lite.plus.monthly",
                "environment": "Sandbox", "association_sha256": sessionHash]
        case "service/prepare" where rejectsRecognitionApp:
            code = 401; result = ["error": "lite_attestation_required"]
        case "service/prepare":
            if lostPrepare { lostPrepare = false; throw URLError(.timedOut) }
            result = golden["prepare"] as! [String: Any]
        case "service/run":
            if lostRun { lostRun = false; throw LiteServiceFailure.invalidResponse }
            result = golden["completed"] as! [String: Any]
        case "service/status":
            XCTAssertEqual(Set(body.keys), ["anon_id", "operation"])
            let callback = beforeServiceStatus
            beforeServiceStatus = nil
            await callback?()
            if let (body, type, code) = photoStatusReply {
                return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: code, httpVersion: nil,
                                                       headerFields: ["Content-Type": type])!)
            }
            if complexResultOnStatus {
                code = 422
                result = ["error": "lite_result_too_complex", "retry_action": "none", "keep_local": true]
            } else {
                result = golden[preparedOnStatus ? "prepare" : "completed"] as! [String: Any]
            }
        case "account/deletion/request", "account/deletion/status":
            if path == "account/deletion/request" {
                XCTAssertEqual(body["confirmation"] as? String, LiteAccountDeletionCheckpoint.confirmation)
            }
            closed = true; code = 202
            result = ["v": 1, "state": "account_deletion_pending", "operation": operation, "installation": owner,
                "requested_at": sessionTime, "inventory_sha256": sessionHash, "grant_total": 1, "revocation_scan": 1,
                "grants_examined": 0, "grants_revoked": 0, "apple_revocation": "not_started", "data_disposition": "not_started",
                "account_deleted": false, "subscription_cancelled": false, "local_records_preserved": true, "research_withdrawal":"requested"]
        default: XCTFail("Unexpected route " + path); throw LiteAccountFailure.invalid
        }
        return (try JSONSerialization.data(withJSONObject: result), HTTPURLResponse(url: request.url!, statusCode: code,
            httpVersion: nil, headerFields: code == 422 || path == "service/status" ? ["Content-Type":"application/json"] : nil)!)
    }
    func image() -> Data { Data(base64Encoded: golden["jpeg"] as! String)! }
    func capture() -> String { golden["capture_id"] as! String }
}

@MainActor final class LiteNativeSessionTests: XCTestCase {
    private let origin = URL(string: "https://synthetic.invalid")!
    private func runtime(_ wire: SessionWire, _ journal: any LiteServiceJournal,
                         apple: SessionApple? = nil, storeKit: SessionStoreKit? = nil,
                         origin: URL? = nil, time: Int = sessionTime, captures: LiteCaptureDraftStore? = nil) throws -> LiteNativeSession {
        try LiteNativeSession(origin: origin ?? self.origin, transport: wire, identityProvider: apple ?? SessionApple(),
            purchaseProvider: storeKit ?? SessionStoreKit(), journal: journal, captures: captures, register: { await wire.register() },
            now: { Date(timeIntervalSince1970: Double(time)) })
    }
    func testConstructionAndDefaultRootDoNotRegisterOrSend() async throws {
        let wire = try SessionWire(), journal = SessionJournal(), kit = SessionStoreKit()
        let r = try runtime(wire, journal, storeKit: kit)
        let before = await wire.counts(), rows = await journal.snapshot()
        XCTAssertEqual(before, ["registration": 0]); XCTAssertTrue(rows.isEmpty); XCTAssertEqual(kit.buys, 0)
        XCTAssertNil(LiteRootView(lidarAvailable: false).nativeSession)
        XCTAssertTrue(LiteRootView(lidarAvailable: false, nativeSession: r).nativeSession === r)
    }

    private func mountHome(_ session: LiteNativeSession) -> UIWindow {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 430, height: 932))
        let home = LiteRootView(lidarAvailable: false, nativeSession: session)
            .environment(\.scenePhase, .active)
        window.rootViewController = UIHostingController(rootView: home)
        window.makeKeyAndVisible()
        return window
    }

    func testColdLaunchRecoversApprovalWithoutOpeningTheOffer() async throws {
        let wire = try SessionWire(), journal = SessionJournal(), kit = SessionStoreKit()
        let beforeClosing = try runtime(wire, journal)
        await beforeClosing.identity.signIn()
        kit.pending = true
        let confirmed = expectation(description: "Confirmed the original transaction on the home tab")
        kit.onFinish = { confirmed.fulfill() }
        let reopened = try runtime(wire, journal, storeKit: kit)
        let window = mountHome(reopened)
        defer { window.isHidden = true; window.rootViewController = nil }
        await fulfillment(of: [confirmed], timeout: 5)
        let counts = await wire.counts()
        XCTAssertEqual(counts["purchase/confirm"], 1)
        XCTAssertEqual(kit.finishes, 1)
        XCTAssertEqual(kit.buys, 0)
        XCTAssertEqual(kit.restores, 0)
        XCTAssertEqual(counts["registration"], 0)
    }

    func testHomeWaitsForSignInAndStopsListeningAfterSignOut() async throws {
        let wire = try SessionWire(), kit = SessionStoreKit()
        let session = try runtime(wire, SessionJournal(), storeKit: kit)
        let window = mountHome(session)
        defer { window.isHidden = true; window.rootViewController = nil }
        for _ in 0..<100 where session.registration == .checking {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(session.registration, .confirmed)
        XCTAssertNil(kit.stream)
        XCTAssertEqual(kit.unfinishedReads, 0)
        let initial = await wire.counts()
        XCTAssertEqual(initial, ["registration": 0])

        await session.identity.signIn()
        for _ in 0..<100 where kit.stream == nil || kit.unfinishedReads == 0 {
            try await Task.sleep(for: .milliseconds(20))
        }
        let stream = try XCTUnwrap(kit.stream)
        let confirmed = expectation(description: "Approved while the home tab is visible")
        kit.onFinish = { confirmed.fulfill() }
        stream.yield(.event(kit.event))
        await fulfillment(of: [confirmed], timeout: 5)
        await session.identity.signOut()
        for _ in 0..<100 {
            if case .terminated = stream.yield(.event(kit.event)) { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        guard case .terminated = stream.yield(.event(kit.event)) else { return XCTFail("Listener outlived the signed-in account") }
        let counts = await wire.counts()
        XCTAssertEqual(counts["purchase/confirm"], 1)
        XCTAssertEqual(kit.finishes, 1)
        XCTAssertEqual(kit.buys + kit.restores, 0)
    }

    private func scopedWoundRequest(_ session: LiteNativeSession) async throws -> (Data, HTTPURLResponse) {
        var request = URLRequest(url: origin.appendingPathComponent("api/v1/lite/service/wounds"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: ["anon_id":"synthetic-native-service",
            "account_sha256":sessionHash, "action":"status"])
        return try await session.woundTransport.send(request, installation: "synthetic-native-service")
    }

    func testAccountStatusAppRejectionStopsBeforeRecognitionAndKeepsThePhoto() async throws {
        let path = captureFiles()
        defer { try? FileManager.default.removeItem(at: path) }
        let wire = try SessionWire(), journal = SessionJournal(), apple = SessionApple(), kit = SessionStoreKit()
        let files = LiteCaptureDraftStore(directory: path)
        let draft = try await captureFixture(wire, in: files)
        let session = try runtime(wire, journal, apple: apple, storeKit: kit, captures: files)
        let store = LiteStore(fileURL: path.appendingPathComponent("index.json"))
        let vm = LiteMeasureVM(native: session)
        await session.identity.signIn()
        await vm.restoreDraft(draft.id, in: store)
        await wire.rejectAccountStatus("lite_attestation_required")
        let prior = await wire.counts()
        await vm.recognizeNative(fromButton: true)
        let counts = await wire.counts()
        XCTAssertEqual(counts["account/status"], (prior["account/status"] ?? 0) + 1)
        XCTAssertNil(counts["service/prepare"])
        XCTAssertNil(counts["service/run"])
        XCTAssertEqual(vm.note, "服務無法驗證這部裝置的 App。請確認是否有可用更新，再回到這張照片繼續。")
        XCTAssertFalse(vm.showRecognitionAccount)
        XCTAssertTrue(vm.canEditOutline)
        XCTAssertEqual(vm.draft, draft)
        XCTAssertEqual(apple.calls, 1)
        XCTAssertEqual(kit.buys + kit.restores, 0)
    }

    func testUnrelatedAccountStatusRejectionDoesNotOfferAnAppUpdate() async throws {
        let path = captureFiles()
        defer { try? FileManager.default.removeItem(at: path) }
        let wire = try SessionWire(), journal = SessionJournal(), files = LiteCaptureDraftStore(directory: path)
        let draft = try await captureFixture(wire, in: files)
        let session = try runtime(wire, journal, captures: files)
        let store = LiteStore(fileURL: path.appendingPathComponent("index.json"))
        let vm = LiteMeasureVM(native: session)
        await session.identity.signIn()
        await vm.restoreDraft(draft.id, in: store)
        await wire.rejectAccountStatus("lite_sign_in_required")
        await vm.recognizeNative(fromButton: true)
        XCTAssertEqual(vm.serviceResult?.note, "unavailable")
        XCTAssertFalse(try XCTUnwrap(vm.note).contains("可用更新"))

        let expired = LiteMeasureVM(native: try runtime(wire, journal, time: sessionTime + 901, captures: files))
        await expired.restoreDraft(draft.id, in: store)
        let prior = await wire.counts()
        await expired.recognizeNative(fromButton: true)
        XCTAssertTrue(expired.showRecognitionAccount)
        XCTAssertEqual(expired.draft, draft)
        let counts = await wire.counts()
        XCTAssertEqual(counts, prior)
    }

    func testEachProtectedRequestChecksRemoteStatusOnceWithoutCachingAcrossRequests() async throws {
        let wire = try SessionWire(), session = try runtime(wire, SessionJournal())
        await session.identity.signIn()
        _ = try await scopedWoundRequest(session)
        let first = await wire.counts()
        XCTAssertEqual(first["account/status"], 1)
        _ = try await scopedWoundRequest(session)
        let second = await wire.counts()
        XCTAssertEqual(second["account/status"], 2)
        XCTAssertEqual(second["service/wounds"], 2)
    }

    func testUnavailablePreflightStillStopsProtectedRequestBeforeDispatch() async throws {
        let wire = try SessionWire(), session = try runtime(wire, SessionJournal())
        await session.identity.signIn(); await wire.failStatus()
        do { _ = try await scopedWoundRequest(session); XCTFail("unverified session sent request") } catch { }
        let counts = await wire.counts(); XCTAssertNil(counts["service/wounds"])
    }

    func testReplyCannotCrossLogoutAndReloginEvenToSameAccount() async throws {
        let wire = try SessionWire(), session = try runtime(wire, SessionJournal())
        await session.identity.signIn()
        await wire.onWoundRead { await session.identity.signOut(); await session.identity.signIn() }
        do { _ = try await scopedWoundRequest(session); XCTFail("old response crossed new login") } catch { }
        // The rejection fences only the old request, not the valid new session.
        _ = try await scopedWoundRequest(session)
        let counts = await wire.counts(); XCTAssertEqual(counts["service/wounds"], 2)
    }

    func testDeletionDuringReplyKeepsIntentAndRejectsOldResponse() async throws {
        let wire = try SessionWire(), journal = SessionJournal(), session = try runtime(wire, journal)
        await session.identity.signIn()
        let deletion = session.deletion(pauseResearch: {})
        await wire.onWoundRead { await deletion.requestConfirmed() }
        do { _ = try await scopedWoundRequest(session); XCTFail("deleted session accepted old response") } catch { }
        XCTAssertNotNil(deletion.record?.receipt)
        let old = await journal.snapshot()
        do { _ = try await scopedWoundRequest(session); XCTFail("deletion intent reopened service") } catch { }
        let after = await journal.snapshot(); XCTAssertEqual(old, after)
        let counts = await wire.counts(); XCTAssertEqual(counts["service/wounds"], 1)
    }

    func testRevokedAppleCredentialStillRejectsResponse() async throws {
        let wire = try SessionWire(), apple = SessionApple(), session = try runtime(wire, SessionJournal(), apple: apple)
        await session.identity.signIn()
        await wire.onWoundRead { await MainActor.run { apple.allowed = false } }
        do { _ = try await scopedWoundRequest(session); XCTFail("revoked Apple credential accepted reply") } catch { }
    }

    func testChangedInstallationStillRejectsResponse() async throws {
        let wire = try SessionWire(), session = try runtime(wire, SessionJournal())
        await session.identity.signIn(); await wire.onWoundRead { await wire.changeOwner() }
        do { _ = try await scopedWoundRequest(session); XCTFail("other installation accepted reply") } catch { }
    }

    func testBackendRejectionRemainsRejectionAfterSuccessfulPreflight() async throws {
        let wire = try SessionWire(), session = try runtime(wire, SessionJournal())
        await session.identity.signIn(); await wire.rejectWoundResponse()
        let reply = try await scopedWoundRequest(session)
        XCTAssertEqual(reply.1.statusCode, 401)
        let counts = await wire.counts(); XCTAssertEqual(counts["account/status"], 1)
    }

    func testStatusOutageAfterReplyDoesNotDiscardReplyButNextRequestRechecks() async throws {
        let wire = try SessionWire(), session = try runtime(wire, SessionJournal())
        await session.identity.signIn(); await wire.onWoundRead { await wire.failStatus() }
        let first = try await scopedWoundRequest(session); XCTAssertEqual(first.1.statusCode, 200)
        do { _ = try await scopedWoundRequest(session); XCTFail("new request skipped remote check") } catch { }
        let counts = await wire.counts()
        XCTAssertEqual(counts["account/status"], 2); XCTAssertEqual(counts["service/wounds"], 1)
    }

    #if WOUND_LITE_NATIVE_SANDBOX
    func testCandidateAcceptsOnlyItsExactSignedBundleAndDedicatedOrigin() throws {
        let binding = LiteNativeCandidateBinding.self
        XCTAssertTrue(LiteNativeBuild.includesService)
        XCTAssertEqual(try binding.origin(bundleID: "com.woundai.lite", configured: binding.address).absoluteString,
                       binding.address)
        XCTAssertNotEqual(binding.audience, Bundle.main.object(forInfoDictionaryKey: "LiteAttestAudience") as? String)
        for value: String? in [nil, "", LiteBackendConfiguration.dedicatedOrigin, binding.address + "/",
                               binding.address + "?env=Sandbox", binding.address + ".example.org",
                               binding.address.replacingOccurrences(of: "https:", with: "http:")] {
            XCTAssertThrowsError(try binding.origin(bundleID: "com.woundai.lite", configured: value))
        }
        XCTAssertThrowsError(try binding.origin(bundleID: "com.woundai.app", configured: binding.address))
    }
    #else
    func testOrdinaryBuildOmitsNativeCandidateEntry() {
        XCTAssertFalse(LiteNativeBuild.includesService)
    }
    #endif
    private func observeCurrentSlotAccount(_ session: LiteNativeSession) async throws {
        let observer = Task { await session.trackPurchaseAccess(foreground: true) }
        defer { observer.cancel() }
        for _ in 0..<100 where session.purchaseObservationAccount == nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNotNil(session.purchaseObservationAccount)
    }

    func testFreeSecondWoundOfferExpiresWithOriginalLoginAndPreservesSameCapture() async throws {
        let wire = try SessionWire(), path = captureFiles()
        defer { try? FileManager.default.removeItem(at: path) }
        let files = LiteCaptureDraftStore(directory: path)
        var now = Date(timeIntervalSince1970: Double(sessionTime))
        let session = try LiteNativeSession(origin: origin, transport: wire, identityProvider: SessionApple(),
            purchaseProvider: SessionStoreKit(), journal: SessionJournal(), captures: files,
            register: { await wire.register() }, now: { now })
        await session.checkExistingRegistration()
        await session.identity.signIn()
        try await observeCurrentSlotAccount(session)
        let signedIn = try XCTUnwrap(session.purchaseObservationAccount)
        await wire.useWoundLimit(1)
        let firstID = UUID().uuidString
        _ = try await session.woundPermit(id: firstID, owner: nil)
        let draft = try await captureFixture(wire, in: files)
        let store = LiteStore(fileURL: path.appendingPathComponent("records.json"))
        let vm = LiteMeasureVM(native: session)
        await vm.restoreDraft(draft.id, in: store)
        let target = try LiteWoundRoster.newID(for: draft.id)
        var roster: LiteWoundRoster?
        do {
            _ = try await session.woundPermit(id: target, owner: nil) { roster = $0 }
            XCTFail("The second wound was accepted on a one-slot account")
        } catch LiteWoundTrackingError.full(let limit) { XCTAssertEqual(limit, 1) }
        XCTAssertEqual(roster?.active.count, 1)
        let checkedAt = now
        let offered = await session.confirmedSlotLimit(for: roster, account: signedIn, checkedAt: checkedAt, purchaseRevision: 0)
        let offer = try XCTUnwrap(offered)
        XCTAssertTrue(offer.isCurrent(in: session)); XCTAssertTrue(offer.canGainSlotWithPlus)
        now = checkedAt.addingTimeInterval(300)
        XCTAssertFalse(offer.isCurrent(in: session))
        let late = await session.confirmedSlotLimit(for: roster, account: signedIn, checkedAt: checkedAt, purchaseRevision: 0)
        XCTAssertNil(late)
        now = checkedAt.addingTimeInterval(880)
        let recent = await session.confirmedSlotLimit(for: roster, account: signedIn, checkedAt: now, purchaseRevision: 0)
        let short = try XCTUnwrap(recent)
        now = checkedAt.addingTimeInterval(900)
        XCTAssertFalse(short.isCurrent(in: session))
        XCTAssertEqual(vm.draft, draft); XCTAssertTrue(store.records.isEmpty)
        let savedDraft = try await files.load(draft.id)
        XCTAssertEqual(savedDraft, draft)
        let calls = await wire.counts()
        XCTAssertNil(calls["purchase/confirm"]); XCTAssertNil(calls["service/prepare"])
    }

    func testFullPlusAndFiveRetainedAfterDowngradeDoNotOfferAnotherSlot() async throws {
        let wire = try SessionWire(), session = try runtime(wire, SessionJournal())
        await session.checkExistingRegistration()
        await session.identity.signIn()
        try await observeCurrentSlotAccount(session)
        let account = try XCTUnwrap(session.purchaseObservationAccount)
        for _ in 0..<5 { _ = try await session.woundPermit(id: UUID().uuidString, owner: nil) }
        for limit in [5, 1] {
            await wire.useWoundLimit(limit)
            var roster: LiteWoundRoster?
            do {
                _ = try await session.woundPermit(id: UUID().uuidString, owner: nil) { roster = $0 }
                XCTFail("Sixth wound was accepted")
            } catch LiteWoundTrackingError.full(let n) { XCTAssertEqual(n, limit) }
            XCTAssertEqual(roster?.active.count, 5)
            let offer = await session.confirmedSlotLimit(for: roster, account: account, checkedAt: session.identity.now(), purchaseRevision: 0)
            let confirmed = try XCTUnwrap(offer)
            XCTAssertTrue(confirmed.isCurrent(in: session)); XCTAssertFalse(confirmed.canGainSlotWithPlus)
        }
    }

    func testUnverifiedOrChangedWoundAccountCannotAdvertiseOldCapacity() async throws {
        let wire = try SessionWire(), session = try runtime(wire, SessionJournal())
        let checkedAt = session.identity.now()
        var roster: LiteWoundRoster?
        let local = try await session.woundPermit(id: UUID().uuidString, owner: nil) { roster = $0 }
        XCTAssertNil(local); XCTAssertNil(roster)
        await session.checkExistingRegistration()
        await session.identity.signIn()
        try await observeCurrentSlotAccount(session)
        let original = try XCTUnwrap(session.purchaseObservationAccount)
        await wire.useWoundLimit(1)
        _ = try await session.woundPermit(id: UUID().uuidString, owner: nil)
        do { _ = try await session.woundPermit(id: UUID().uuidString, owner: nil) { roster = $0 }; XCTFail("full account") }
        catch LiteWoundTrackingError.full {}
        let offered = await session.confirmedSlotLimit(for: roster, account: original, checkedAt: checkedAt, purchaseRevision: 0)
        let offer = try XCTUnwrap(offered)
        await session.identity.signOut()
        await wire.setLoginAccount(String(repeating: "b", count: 64))
        await session.identity.signIn()
        try await observeCurrentSlotAccount(session)
        XCTAssertFalse(offer.isCurrent(in: session))
        let old = await session.confirmedSlotLimit(for: roster, account: original, checkedAt: checkedAt, purchaseRevision: 0)
        XCTAssertNil(old)
        let other = await session.confirmedSlotLimit(for: roster, account: session.purchaseObservationAccount, checkedAt: checkedAt, purchaseRevision: 0)
        XCTAssertNil(other)
        await wire.failStatus()
        var offlineRoster: LiteWoundRoster?
        do { _ = try await session.woundPermit(id: UUID().uuidString, owner: nil) { offlineRoster = $0 }; XCTFail("offline status") }
        catch { XCTAssertNil(offlineRoster) }
    }

    func testTrackingUsesOriginalAccountAndDoesNotSilentlyReopenRemoteEnd() async throws {
        let wire = try SessionWire()
        let session = try runtime(wire, SessionJournal())
        let id = try LiteWoundRoster.newID(for: UUID().uuidString)
        let local = try await session.woundPermit(id:id,owner:nil)
        XCTAssertNil(local)
        await session.identity.signIn()
        let first = try await session.woundPermit(id:id, owner:nil)
        XCTAssertEqual(first?.account, sessionHash)
        let roster = try await session.woundList()
        XCTAssertEqual(roster?.remoteGroups(excluding:[]).first?.id, id)
        let group = LiteWoundGroup(id:id,name:"合成傷口",account:sessionHash)
        _ = try await session.finishTracking(group)
        do {
            _ = try await session.woundPermit(id:id,owner:sessionHash)
            XCTFail("stale phone reopened a finished wound")
        } catch LiteWoundTrackingError.ended {}
        let restored = try await session.woundPermit(id:id,owner:sessionHash,resume:true)
        XCTAssertEqual(restored?.id,id)
        await session.identity.signOut()
        do {
            _ = try await session.woundPermit(id:id,owner:sessionHash)
            XCTFail("signed out account wrote to a bound wound")
        } catch LiteWoundTrackingError.otherAccount {}
        let counts = await wire.counts()
        XCTAssertNil(counts["service/run"])
        XCTAssertNil(counts["purchase/confirm"])
    }

    func testFinishAndResumeOnAnotherDeviceRetainOneLocalTimeline() async throws {
        let session = try runtime(SessionWire(), SessionJournal())
        await session.identity.signIn()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let index = dir.appendingPathComponent("records.json")
        let store = LiteStore(fileURL: index)
        let id = UUID().uuidString
        let location = LiteWoundLocation(side: "right", site: "heel")
        let permit = try await session.woundPermit(id: id, owner: nil)
        var original = LiteRecord(id: "first", dateISO: "2026-10-30T00:00:00Z",
            surfaceCm2: 4, projectedCm2: 3.9, quality: "ok", imageName: "synthetic-original", source: "manual")
        original.depthName = "synthetic-sidecar"
        original.polysJson = "[[[0,0],[10,0],[10,10]]]"
        let first = try XCTUnwrap(store.saveMeasurement(original, selectedWoundID: "", enteredLocation: location, permit: permit))
        let group = try XCTUnwrap(store.wounds.first)
        var other = original
        other.id = "other-account"
        other.woundID = UUID().uuidString
        other.woundAccount = String(repeating: "b", count: 64)
        other.woundEnded = false
        XCTAssertTrue(store.add(other))

        // Change the shared roster without updating this device's local index.
        _ = try await session.finishTracking(group)
        _ = try await store.refreshTracking(from: session)
        XCTAssertEqual(store.wounds.first(where: { $0.id == id })?.ended, true)
        XCTAssertEqual(store.records.first(where: { $0.id == other.id })?.woundEnded, false)
        XCTAssertFalse(store.maySave(to: id, permit: permit))
        let ended = try LiteTimelineSelection(group: group, records: store.records)
        XCTAssertEqual(ended.rows.map(\.id), [first.id])
        let pdf = try LiteTimelinePDF.export(ended, photos: false, image: { _ in nil }, directory: dir)
        XCTAssertNotNil(PDFDocument(url: pdf.url))
        pdf.remove()

        let resumedPermit = try await session.woundPermit(id: id, owner: sessionHash, resume: true)
        _ = try await store.refreshTracking(from: session)
        XCTAssertEqual(store.wounds.first(where: { $0.id == id })?.ended, false)
        var second = original
        second.id = "second"
        second.dateISO = "2026-11-01T00:00:00Z"
        XCTAssertNotNil(store.saveMeasurement(second, selectedWoundID: id, enteredLocation: location, permit: resumedPermit))
        let reopened = LiteStore(fileURL: index)
        let selection = try LiteTimelineSelection(group: group, records: reopened.records)
        XCTAssertEqual(selection.rows.map(\.id), [first.id, second.id])
        let retained = try XCTUnwrap(selection.rows.first)
        XCTAssertEqual(retained.imageName, first.imageName)
        XCTAssertEqual(retained.depthName, first.depthName)
        XCTAssertEqual(retained.polysJson, first.polysJson)
        XCTAssertEqual(retained.surfaceCm2, first.surfaceCm2)
    }

    func testLateRosterResponseDoesNotOverwriteNewerLocalTrackingChange() async throws {
        let wire = try SessionWire(), session = try runtime(wire, SessionJournal())
        await session.identity.signIn()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = LiteStore(fileURL: dir.appendingPathComponent("records.json"))
        let id = UUID().uuidString
        let permit = try await session.woundPermit(id: id, owner: nil)
        let row = LiteRecord(id: "race", dateISO: "2026-11-01T00:00:00Z", surfaceCm2: 1,
            projectedCm2: 1, quality: "ok", imageName: "synthetic", source: "manual")
        XCTAssertNotNil(store.saveMeasurement(row, selectedWoundID: id,
            enteredLocation: LiteWoundLocation(side: "right", site: "heel"), permit: permit))
        await wire.onWoundRead {
            await MainActor.run { XCTAssertTrue(store.finishWound(id, account: sessionHash)) }
        }
        do {
            _ = try await store.refreshTracking(from: session)
            XCTFail("A stale roster must not undo a newer local finish")
        } catch LiteWoundTrackingError.changed {}
        XCTAssertEqual(store.wounds.first?.ended, true)
        XCTAssertEqual(store.records.map(\.id), ["race"])
    }

    func testDowngradedPickerShowsOnlyTheContinuableSlotAndKeepsOtherTimelines() throws {
        let ids = (0..<6).map { _ in UUID().uuidString }
        let wire = try ids.map(LiteWoundRoster.wireID)
        let local = [
            LiteWoundGroup(id: ids[0], name: "heel", account: sessionHash),
            LiteWoundGroup(id: ids[1], name: "ankle", account: sessionHash),
            LiteWoundGroup(id: ids[5], name: "other", account: String(repeating: "b", count: 64)),
        ]
        let active = Array(wire.prefix(5))
        for limit in [1, 5] {
            let roster = LiteWoundRoster(schema:"lite.wounds/1", account_sha256:sessionHash,
                revision:5, active:active, limit:limit, decision:nil)
            XCTAssertEqual(roster.selectableGroups(in: local).map(\.id), Array(ids.prefix(limit)))
            XCTAssertEqual(roster.active, active)
        }
    }

    func testLegacyGroupRetainsItsTimelineIDWithoutDuplicatingRemoteFolder() throws {
        let group = LiteWoundGroup(id:"old human-readable ID",name:"原傷口")
        let opaque = try LiteWoundRoster.wireID(group.id)
        XCTAssertTrue(LiteServiceBytes.hex(opaque,32))
        let remote = LiteWoundRoster(schema:"lite.wounds/1",account_sha256:sessionHash,revision:1,active:[opaque],limit:1,decision:nil)
        XCTAssertTrue(remote.remoteGroups(excluding:[group]).isEmpty)
        let remoteGroup = try XCTUnwrap(remote.remoteGroups(excluding:[]).first)
        XCTAssertEqual(try LiteWoundRoster.wireID(remoteGroup.id),opaque)
    }

    func testMalformedRosterRejectsDuplicateIDsAndUnexpectedGrant() throws {
        for (ids, limit) in [([String(repeating:"a",count:32),String(repeating:"a",count:32)],5), ([],6), (["invalid"],1)] {
            let roster = LiteWoundRoster(schema:"lite.wounds/1",account_sha256:sessionHash,revision:1,active:ids,limit:limit,decision:nil)
            XCTAssertThrowsError(try roster.validate(account:sessionHash))
        }
    }

    func testRegistrationIsExplicitAndDoesNotSignInOrBuy() async throws {
        let wire = try SessionWire(), apple = SessionApple(), kit = SessionStoreKit()
        let r = try runtime(wire, SessionJournal(), apple: apple, storeKit: kit)
        await r.registerDevice(); let counts = await wire.counts()
        XCTAssertEqual(counts, ["registration": 1]); XCTAssertEqual(apple.calls, 0); XCTAssertEqual(kit.buys, 0)
        XCTAssertEqual(r.registration, .confirmed)
    }

    func testCheckingExistingRegistrationAfterRestartNeverRegistersOrSends() async throws {
        let wire = try SessionWire(), journal = SessionJournal()
        for _ in 0..<2 {
            let session = try runtime(wire, journal)
            await session.checkExistingRegistration()
            XCTAssertEqual(session.registration, .confirmed)
        }
        let counts = await wire.counts(), rows = await journal.snapshot()
        XCTAssertEqual(counts, ["registration": 0])
        XCTAssertTrue(rows.isEmpty)
    }

    func testMissingAndUnreadableRegistrationCannotBeConfused() async throws {
        let wire = try SessionWire(), journal = SessionJournal()
        for locked in [false, true] {
            let session = try LiteNativeSession(origin: origin, transport: wire, identityProvider: SessionApple(),
                purchaseProvider: SessionStoreKit(), journal: journal, register: { await wire.register() },
                existing: { if locked { throw LiteAttestFailure.unavailable }; return nil })
            await session.checkExistingRegistration()
            XCTAssertEqual(session.registration, locked ? .unreadable : .required)
            if locked { await session.registerDevice() }
        }
        let counts = await wire.counts(), rows = await journal.snapshot()
        XCTAssertEqual(counts, ["registration": 0])
        XCTAssertTrue(rows.isEmpty)
    }
    func testRegisteredDeviceOnlyReadsPricesUntilItsServiceAccountSignsIn() async throws {
        let wire = try SessionWire(), journal = SessionJournal(), apple = SessionApple(), kit = SessionStoreKit()
        let runtime = try runtime(wire, journal, apple: apple, storeKit: kit)
        await runtime.checkExistingRegistration()
        XCTAssertEqual(runtime.registration, .confirmed)
        let absent = await runtime.identity.localPurchaseAccess()
        XCTAssertNil(absent)
        await runtime.purchases.observePurchases(accountToken: absent?.token)
        await runtime.purchases.loadOffer()
        XCTAssertEqual(runtime.purchases.offer, nativeTestOffer)
        let counts = await wire.counts(), emptyJournal = await journal.snapshot()
        XCTAssertEqual(counts, ["registration": 0])
        XCTAssertTrue(emptyJournal.isEmpty)
        XCTAssertEqual(apple.calls, 0)
        XCTAssertEqual(kit.buys, 0)
        XCTAssertEqual(kit.restores, 0)
    }

    func testPurchasePreparationRegistersAndSignsInWithoutBuyingOrResearch() async throws {
        let wire = try SessionWire(), apple = SessionApple(), kit = SessionStoreKit(), journal = SessionJournal()
        let r = try LiteNativeSession(origin: origin, transport: wire, identityProvider: apple,
            purchaseProvider: kit, journal: journal, register: { await wire.register() }, existing: { nil },
            now: { Date(timeIntervalSince1970: Double(sessionTime)) })
        await r.prepareForPurchase()
        let counts = await wire.counts(), access = await r.identity.purchaseAccessDeadline()
        XCTAssertEqual(r.registration, .confirmed); XCTAssertNotNil(access)
        XCTAssertEqual(counts["registration"], 1); XCTAssertEqual(apple.calls, 1)
        XCTAssertEqual(counts["account/confirm"], 1)
        XCTAssertEqual(kit.buys, 0); XCTAssertEqual(kit.restores, 0)
        XCTAssertNil(counts["purchase/context"])
        XCTAssertEqual(Set(counts.keys), ["registration", "account/challenge", "account/confirm"])
        XCTAssertFalse(r.preparingAccount)
        XCTAssertTrue(r.purchasePreparationMessage.contains("再按訂閱"))
    }

    func testOfferClearsConfirmedPurchaseInstructionsOnLogoutOrExpiry() async throws {
        for logout in [true, false] {
            let wire = try SessionWire(), apple = SessionApple(), kit = SessionStoreKit()
            var now = Date(timeIntervalSince1970: Double(sessionTime))
            let session = try LiteNativeSession(origin: origin, transport: wire, identityProvider: apple,
                purchaseProvider: kit, journal: SessionJournal(), register: { await wire.register() }, now: { now })
            let locales = ["zh-Hant", "en"].map { Locale(identifier: $0) }
            let initial = locales.map { session.presentationPurchasePreparation(locale: $0) }
            await session.prepareForPurchase()
            try await observeCurrentSlotAccount(session)
            now.addTimeInterval(899)
            XCTAssertNotNil(session.purchaseObservationAccount)
            XCTAssertTrue(session.presentationPurchasePreparation(locale: locales[1]).contains("Service account confirmed"))
            if logout { await session.identity.signOut() } else { now.addTimeInterval(1) }
            XCTAssertNil(session.purchaseObservationAccount)
            XCTAssertEqual(locales.map { session.presentationPurchasePreparation(locale: $0) }, initial)
            XCTAssertEqual(apple.calls, 1)
            XCTAssertEqual(kit.buys + kit.restores, 0)
        }
    }

    func testOfferAndCaptureDistinguishClosedTestFromUnreachableServiceBeforeApple() async throws {
        for (code, zh, en) in [
            ("lite_owner_review_closed", "測試時段已結束", "test window has closed"),
            ("lite_internal_owner_required", "尚未對這部裝置開放", "not open to this device")
        ] {
            let wire = try SessionWire(), apple = SessionApple(), kit = SessionStoreKit()
            let session = try runtime(wire, SessionJournal(), apple: apple, storeKit: kit)
            await wire.denyTestAccess("account/challenge", reason: code)
            let feedback = await session.signInFromSettings(returnToCapture: { XCTFail("No authenticated return") })
            XCTAssertTrue(try XCTUnwrap(feedback).contains(zh))
            await session.prepareForPurchase(.restore)
            XCTAssertTrue(session.presentationPurchasePreparation(locale: Locale(identifier: "en")).contains(en))
            XCTAssertTrue(session.presentationPurchasePreparation(locale: Locale(identifier: "zh-Hant")).contains(zh))
            let calls = await wire.counts()
            XCTAssertEqual(calls, ["registration": 0, "account/challenge": 2])
            XCTAssertEqual(apple.calls + kit.buys + kit.restores, 0)
        }
    }

    func testTestWindowClosingAfterAppleDoesNotReuseCodeOrStartStoreKit() async throws {
        let wire = try SessionWire(), apple = SessionApple(), kit = SessionStoreKit(), journal = SessionJournal()
        let session = try runtime(wire, journal, apple: apple, storeKit: kit)
        await wire.denyTestAccess("account/confirm", reason: "lite_owner_review_closed")
        await session.prepareForPurchase(.restore)
        XCTAssertTrue(session.presentationPurchasePreparation(locale: Locale(identifier: "en")).contains("test window has closed"))
        let stored = await journal.snapshot()
        let checkpoint = try JSONDecoder().decode(LiteAccountCheckpoint.self, from: XCTUnwrap(stored.values.first))
        XCTAssertEqual(checkpoint.phase, "reauthenticate")
        XCTAssertNil(checkpoint.credential)
        XCTAssertNil(checkpoint.session)
        XCTAssertEqual(apple.calls, 1)
        await wire.denyTestAccess(nil, reason: "")
        await session.prepareForPurchase()
        let calls = await wire.counts()
        XCTAssertEqual(calls["account/challenge"], 2)
        XCTAssertEqual(apple.calls, 2)
        XCTAssertNil(calls["purchase/context"])
        XCTAssertEqual(kit.buys + kit.restores, 0)
    }

    func testUnrelatedOrMalformedDenialsNeverClaimTestWindowClosure() async throws {
        for (reason, keep, status) in [("other", true, 403), ("lite_owner_review_closed", false, 403),
                                       ("lite_internal_owner_required", true, 503)] {
            let wire = try SessionWire(), apple = SessionApple(), kit = SessionStoreKit()
            let session = try runtime(wire, SessionJournal(), apple: apple, storeKit: kit)
            await wire.denyTestAccess("account/challenge", reason: reason, keep: keep, status: status)
            await session.prepareForPurchase()
            XCTAssertEqual(session.purchasePreparationMessage, "目前無法連上訂閱服務。請稍後再試。")
            XCTAssertEqual(apple.calls + kit.buys + kit.restores, 0)
        }
    }

    func testFirstDeviceVerificationCanRetryWithTheSameKeyAfterAppleInterruption() async throws {
        for supported in [true, false] {
            let http = AttestHTTPDouble(), device = AttestDeviceDouble()
            await device.options(supported: supported, unavailableOnce: true)
            let attest = try LiteAttestClient(origin: origin, audience: "lite-test", device: device,
                persistence: AttestMemory(), transport: http, now: { Date(timeIntervalSince1970: 1000) })
            let wire = try SessionWire(owner: http.owner), apple = SessionApple(), kit = SessionStoreKit()
            let session = try LiteNativeSession(origin: origin, transport: wire, identityProvider: apple,
                purchaseProvider: kit, journal: SessionJournal(),
                register: { try await attest.registeredInstallation(personalServiceBudget: true) },
                existing: { try await attest.existingInstallation() }, resumableEnrollment: attest,
                now: { Date(timeIntervalSince1970: Double(sessionTime)) })
            await session.prepareForPurchase(.restore)
            XCTAssertEqual(session.registration, .required)
            let feedback = session.presentationPurchasePreparation(locale: Locale(identifier: "en"))
            XCTAssertTrue(feedback.contains(supported ? "temporarily unavailable" : "does not support"), feedback)
            XCTAssertFalse(feedback.contains("storage"))
            XCTAssertEqual(apple.calls + kit.buys + kit.restores, 0)
            let initial = await device.counts()
            XCTAssertEqual(initial.0, supported ? 1 : 0)
            if supported {
                await session.prepareForPurchase()
                let final = await device.counts()
                XCTAssertEqual(final.0, 1)
                XCTAssertEqual(final.1, 2)
                XCTAssertEqual(session.registration, .confirmed)
                XCTAssertEqual(apple.calls, 1)
                XCTAssertEqual(kit.buys + kit.restores, 0)
            }
        }
    }

    func testRegisteredSettingsSignInThenQuotaDoesNotPrepareOrSubmitAPhoto() async throws {
        let wire = try SessionWire(), apple = SessionApple(), kit = SessionStoreKit()
        let session = try runtime(wire, SessionJournal(), apple: apple, storeKit: kit)
        await session.checkExistingRegistration()
        XCTAssertEqual(session.registration, .confirmed)
        let message = await session.signInFromSettings()
        XCTAssertEqual(message, "已登入個人服務。")
        let signed = await wire.counts()
        XCTAssertEqual(signed, ["registration": 0, "account/challenge": 1, "account/confirm": 1])
        let balance = try await session.personalBalance()
        XCTAssertEqual(balance.remaining, 2)
        XCTAssertEqual(balance.used + balance.pending, 0)
        let after = await wire.counts()
        XCTAssertEqual(after, ["registration": 0, "account/challenge": 1, "account/confirm": 1,
                               "account/status": 1, "service/balance": 1])
        XCTAssertEqual(apple.calls, 1)
        XCTAssertEqual(kit.buys + kit.restores + kit.finishes, 0)
    }

    func testOtherInstallationDoesNotInheritPendingOwnerNotice() async throws {
        let wire = try SessionWire(owner: String(repeating: "b", count: 32))
        let journal = SessionJournal(), apple = SessionApple()
        let original = try runtime(wire, journal, apple: apple)
        await original.checkExistingRegistration()
        await wire.awaitOwnerReview(true)
        _ = await original.signInFromSettings()
        let requests = await wire.counts(), saved = await journal.snapshot()
        XCTAssertEqual(requests["account/confirm"], 1)
        let different = try SessionWire(owner: String(repeating: "c", count: 32))
        let other = try runtime(different, journal, apple: apple)
        await other.checkExistingRegistration()
        XCTAssertEqual(other.message, "已讀取這部裝置的登記。")
        let current = try await other.identity.ownerReviewReference()
        XCTAssertNil(current.operation)
        let after = await wire.counts(), same = await journal.snapshot()
        let otherCalls = await different.counts()
        XCTAssertEqual(otherCalls, ["registration": 0])
        XCTAssertEqual(after, requests)
        XCTAssertEqual(saved, same)
        XCTAssertEqual(apple.calls, 1)
    }

    func testReopenedSettingsRetainOwnerRequestLocallyUntilExplicitSignIn() async throws {
        let wire = try SessionWire(owner: String(repeating: "b", count: 32))
        let apple = SessionApple(), kit = SessionStoreKit(), journal = SessionJournal()
        let first = try runtime(wire, journal, apple: apple, storeKit: kit)
        await first.checkExistingRegistration()
        await wire.awaitOwnerReview(true)
        let answer = await first.signInFromSettings()
        let requests = await wire.counts(), saved = await journal.snapshot()
        XCTAssertEqual(requests, ["registration": 0, "account/challenge": 1, "account/confirm": 1])
        let reopened = try runtime(wire, journal, apple: apple, storeKit: kit)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 430, height: 932))
        window.rootViewController = UIHostingController(rootView: NavigationStack {
            LiteNativeSessionView(session: reopened)
        })
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        for _ in 0..<150 where reopened.registration == .checking || reopened.registering {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(reopened.registration, .confirmed)
        if LiteNativeBuild.showsOwnerReview {
            XCTAssertTrue(answer?.contains("匯出本人核對資料") == true)
            XCTAssertTrue(reopened.message.contains("服務帳號與刪除"))
            XCTAssertTrue(reopened.message.contains("匯出本人核對資料"))
            let english = reopened.presentationSignInStatus(reopened.message, locale: Locale(identifier: "en"))
            XCTAssertTrue(english.contains("Service account and deletion"))
            let original = try await first.identity.ownerReviewReference()
            let current = try await reopened.identity.ownerReviewReference()
            XCTAssertNotNil(original.operation)
            XCTAssertEqual(current.operation, original.operation)
        } else {
            XCTAssertEqual(reopened.message, "已讀取這部裝置的登記。")
            XCTAssertFalse(answer?.contains("匯出本人核對資料") == true)
        }
        let unchanged = await journal.snapshot(), quiet = await wire.counts()
        XCTAssertEqual(unchanged, saved)
        XCTAssertEqual(quiet, requests)
        XCTAssertEqual(apple.calls, 1)
        XCTAssertEqual(kit.buys + kit.restores + kit.unfinishedReads + kit.finishes, 0)
        XCTAssertNil(reopened.purchaseObservationAccount)
        await wire.awaitOwnerReview(false)
        let request = await reopened.identity.pendingReviewForSignIn()
        let reply = await reopened.signInFromSettings(replacing: request)
        XCTAssertEqual(reply, "已登入個人服務。")
        await reopened.checkExistingRegistration()
        XCTAssertEqual(reopened.message, "已讀取這部裝置的登記。")
        XCTAssertEqual(apple.calls, 2)
        let final = await wire.counts()
        XCTAssertEqual(final, ["registration": 0, "account/challenge": 2, "account/confirm": 2])
    }

    func testRegisteredSettingsShowsOwnerWaitAndNeverReplaysApprovalToCheckQuota() async throws {
        let wire = try SessionWire(), apple = SessionApple(), kit = SessionStoreKit()
        let session = try runtime(wire, SessionJournal(), apple: apple, storeKit: kit)
        await session.checkExistingRegistration()
        await wire.awaitOwnerReview(true)
        let wait = await session.signInFromSettings()
        XCTAssertEqual(wait, LiteNativeBuild.showsOwnerReview ? "本人申請已送出，服務尚未開通。請到「服務帳號與刪除」點「匯出本人核對資料」。收到核對完成通知後再登入。" : "本人帳號核對已送出，服務尚未開通。收到核對完成通知後再按登入；原紀錄保留，本次不會購買或使用辨識額度。")
        do { _ = try await session.personalBalance(); XCTFail("Owner review is pending") } catch {}
        let pending = await wire.counts()
        XCTAssertEqual(pending, ["registration": 0, "account/challenge": 1, "account/confirm": 1])
        XCTAssertEqual(apple.calls, 1)
        await wire.awaitOwnerReview(false)
        let request = await session.identity.pendingReviewForSignIn()
        XCTAssertEqual(request != nil, LiteNativeBuild.showsOwnerReview)
        let retry = await session.signInFromSettings(replacing: request)
        XCTAssertEqual(retry, "已登入個人服務。")
        let approved = await wire.counts()
        XCTAssertEqual(approved, ["registration": 0, "account/challenge": 2, "account/confirm": 2])
        XCTAssertEqual(apple.calls, 2)
        XCTAssertEqual(kit.buys + kit.restores, 0)
    }

    func testOwnerPendingReviewCannotBeReplacedByRestorePurchaseOrCapture() async throws {
        let wire = try SessionWire(), apple = SessionApple(), kit = SessionStoreKit()
        let session = try runtime(wire, SessionJournal(), apple: apple, storeKit: kit)
        await session.checkExistingRegistration()
        await wire.awaitOwnerReview(true)
        _ = await session.signInFromSettings()
        let pending = await wire.counts()
        XCTAssertEqual(pending["account/confirm"], 1)
        if LiteNativeBuild.showsOwnerReview {
            await session.prepareForPurchase(.restore)
            await session.prepareForPurchase(.subscribe)
            let message = await session.signInFromSettings(returnToCapture: { XCTFail("unexpected return") })
            XCTAssertTrue(message?.contains("仍待核對") == true)
            let after = await wire.counts()
            XCTAssertEqual(after, pending)
            XCTAssertEqual(apple.calls, 1)
        } else {
            // General builds may explicitly sign in again. Pending approval never authorizes StoreKit.
            await session.prepareForPurchase(.restore)
            let after = await wire.counts()
            XCTAssertEqual(after, ["registration": 0, "account/challenge": 2, "account/confirm": 2])
            XCTAssertEqual(apple.calls, 2)
        }
        XCTAssertEqual(kit.buys + kit.restores + kit.finishes, 0)
        await wire.awaitOwnerReview(false)
        let confirmation = await session.identity.pendingReviewForSignIn()
        XCTAssertEqual(confirmation != nil, LiteNativeBuild.showsOwnerReview)
        let done = await session.signInFromSettings(replacing: confirmation)
        XCTAssertEqual(done, "已登入個人服務。")
        let balance = try await session.personalBalance()
        XCTAssertEqual(balance.remaining, 2)
        XCTAssertEqual(balance.used + balance.pending, 0)
    }

    func testSettingsSignInRechecksConfirmedRegistrationAtTapWhenPhoneLocks() async throws {
        let wire = try SessionWire(), apple = SessionApple(), kit = SessionStoreKit()
        actor Device {
            var locked = false
            func lock() { locked = true }
            func existing(_ wire: SessionWire) async throws -> String? {
                guard !locked else { throw LiteAttestFailure.unavailable }
                return await wire.installation()
            }
        }
        let device = Device()
        let session = try LiteNativeSession(origin: origin, transport: wire, identityProvider: apple,
            purchaseProvider: kit, journal: SessionJournal(), register: { await wire.register() },
            existing: { try await device.existing(wire) })
        await session.checkExistingRegistration()
        XCTAssertEqual(session.registration, .confirmed)
        await device.lock()
        let locked = await session.signInFromSettings()
        XCTAssertEqual(locked, "暫時無法讀取原裝置登記。請解鎖後重新核對。")
        XCTAssertEqual(session.registration, .unreadable)
        let calls = await wire.counts()
        XCTAssertEqual(calls, ["registration": 0])
        XCTAssertEqual(apple.calls + kit.buys + kit.restores, 0)
    }


    func testSettingsSignInRegistersOnceAndSharesThePurchasePreparationLock() async throws {
        let wire = try SessionWire(), apple = SessionApple(), kit = SessionStoreKit()
        let session = try LiteNativeSession(origin: origin, transport: wire, identityProvider: apple,
            purchaseProvider: kit, journal: SessionJournal(), register: { await wire.register() }, existing: { nil },
            now: { Date(timeIntervalSince1970: Double(sessionTime)) })
        apple.onSignIn = {
            let duplicate = await session.signInFromSettings()
            XCTAssertNil(duplicate)
            await session.prepareForPurchase(.restore)
        }
        await session.checkExistingRegistration()
        let before = await wire.counts()
        XCTAssertEqual(before, ["registration": 0])
        let result = await session.signInFromSettings()
        if LiteNativeBuild.showsOwnerReview {
            XCTAssertNil(result)
            let ownerCounts = await wire.counts()
            XCTAssertEqual(ownerCounts, before)
            XCTAssertEqual(apple.calls, 0)
            XCTAssertEqual(kit.buys + kit.restores, 0)
            return
        }
        XCTAssertEqual(result, "已登入個人服務。")
        let after = await wire.counts()
        XCTAssertEqual(after, ["registration": 1, "account/challenge": 1, "account/confirm": 1])
        XCTAssertEqual(apple.calls, 1)
        XCTAssertEqual(kit.restores, 0)
        XCTAssertEqual(kit.buys, 0)
    }

    func testSettingsSignInKeepsUnavailableAndCancelledAppleSeparate() async throws {
        let wire = try SessionWire(), apple = SessionApple(), kit = SessionStoreKit()
        let session = try runtime(wire, SessionJournal(), apple: apple, storeKit: kit)
        await wire.setChallengeStatus(404)
        let unavailable = await session.signInFromSettings()
        if LiteNativeBuild.showsOwnerReview {
            XCTAssertNil(unavailable)
            let counts = await wire.counts()
            XCTAssertEqual(counts, ["registration": 0])
            XCTAssertEqual(apple.calls + kit.buys + kit.restores, 0)
            return
        }
        XCTAssertEqual(unavailable, "目前無法連上個人服務。請稍後再試。")
        XCTAssertEqual(apple.calls, 0)
        await wire.setChallengeStatus(200)
        apple.cancelled = true
        let cancelled = await session.signInFromSettings()
        XCTAssertEqual(cancelled, "已取消登入；原紀錄與研究同意不變。")
        XCTAssertEqual(apple.calls, 1)
        XCTAssertEqual(kit.buys, 0)
        XCTAssertEqual(kit.restores, 0)
    }

    func testSettingsSignInPreservesUnreadableRegistrationAndNeverStartsApple() async throws {
        let wire = try SessionWire(), apple = SessionApple(), kit = SessionStoreKit()
        let session = try LiteNativeSession(origin: origin, transport: wire, identityProvider: apple,
            purchaseProvider: kit, journal: SessionJournal(), register: { await wire.register() },
            existing: { throw LiteAttestFailure.unavailable })
        for _ in 0..<2 {
            let result = await session.signInFromSettings()
            XCTAssertEqual(result, LiteNativeBuild.showsOwnerReview ? nil : "暫時無法讀取原裝置登記。請解鎖後重新核對。")
        }
        let counts = await wire.counts()
        XCTAssertEqual(counts, ["registration": 0])
        XCTAssertEqual(apple.calls, 0)
        XCTAssertEqual(kit.buys, 0)
        XCTAssertEqual(kit.restores, 0)
    }

    func testServiceBudgetBeforeAppleShowsWaitWithoutOpeningStoreKit() async throws {
        let wire = try SessionWire(), apple = SessionApple(), kit = SessionStoreKit()
        let session = try runtime(wire, SessionJournal(), apple: apple, storeKit: kit)
        await wire.budget("account/challenge", seconds: 20)
        await session.prepareForPurchase(.restore)
        let zh = session.presentationPurchasePreparation(locale: Locale(identifier: "zh-Hant"))
        let en = session.presentationPurchasePreparation(locale: Locale(identifier: "en"))
        XCTAssertTrue(zh.contains("20 秒"), zh); XCTAssertTrue(en.contains("20 seconds"), en)
        await wire.budget(nil)
        let settings = await session.signInFromSettings(returnToCapture: {})
        XCTAssertTrue(settings?.contains("20 秒") == true, settings ?? "empty")
        let calls = await wire.counts()
        XCTAssertEqual(calls["account/challenge"], 1); XCTAssertNil(calls["account/confirm"])
        XCTAssertEqual(apple.calls + kit.buys + kit.restores, 0)
    }

    func testServiceBudgetAfterApplePreservesConfirmationAcrossRestartAndExplicitRestore() async throws {
        let wire = try SessionWire(), journal = SessionJournal(), apple = SessionApple(), kit = SessionStoreKit()
        let first = try runtime(wire, journal, apple: apple, storeKit: kit)
        await wire.budget("account/confirm")
        await first.prepareForPurchase(.restore)
        let en = first.presentationPurchasePreparation(locale: Locale(identifier: "en"))
        XCTAssertTrue(en.contains("60 seconds") && en.contains("Restore Purchases"), en)
        let original = await journal.snapshot()
        XCTAssertEqual(original.count, 1)
        await wire.budget(nil)
        let early = try runtime(wire, journal, apple: apple, storeKit: kit, time: sessionTime+59)
        await early.prepareForPurchase(.restore)
        let calls = await wire.counts(), afterEarly = await journal.snapshot()
        XCTAssertEqual(afterEarly, original); XCTAssertEqual(calls["account/confirm"], 1)
        XCTAssertEqual(kit.buys + kit.restores, 0)
        let due = try runtime(wire, journal, apple: apple, storeKit: kit, time: sessionTime+60)
        await due.prepareForPurchase(.restore)
        let final = await wire.counts()
        XCTAssertEqual(final["account/challenge"], 1); XCTAssertEqual(final["account/confirm"], 2)
        XCTAssertEqual(apple.calls, 1); XCTAssertEqual(kit.restores, 1); XCTAssertEqual(kit.buys, 0)
    }

    func testServiceBudgetOutlastingAppleApprovalRequiresFreshSignIn() async throws {
        let wire = try SessionWire(), journal = SessionJournal(), apple = SessionApple(), kit = SessionStoreKit()
        let first = try runtime(wire, journal, apple: apple, storeKit: kit)
        await wire.budget("account/confirm", seconds: 3601)
        await first.prepareForPurchase(.restore)
        let en = first.presentationPurchasePreparation(locale: Locale(identifier: "en"))
        XCTAssertTrue(en.contains("61 minutes") && en.contains("sign in again"), en)
        await wire.budget(nil)
        let reopened = try runtime(wire,journal,apple:apple,storeKit:kit,time:sessionTime+3601)
        await reopened.identity.retry()
        let end = await wire.counts()
        XCTAssertEqual(end["account/confirm"],1); XCTAssertEqual(apple.calls,1)
        XCTAssertEqual(kit.buys + kit.restores,0)
    }

    func testThrottledAppleApprovalRevokedDuringWaitAllowsExplicitNewSignIn() async throws {
        for restoring in [false,true] {
            let wire = try SessionWire(), journal = SessionJournal(), apple = SessionApple(), kit = SessionStoreKit()
            let first = try runtime(wire,journal,apple:apple,storeKit:kit)
            await wire.budget("account/confirm",seconds:20)
            await first.prepareForPurchase(.restore)
            await wire.budget(nil)
            let due = try runtime(wire,journal,apple:apple,storeKit:kit,time:sessionTime+20)
            apple.allowed=false
            await due.identity.signIn(resumeConfirmationForRestore:restoring)
            let rows = await journal.snapshot()
            let checkpoint = try JSONDecoder().decode(LiteAccountCheckpoint.self,from:XCTUnwrap(rows.values.first))
            XCTAssertEqual(checkpoint.phase,"reauthenticate"); XCTAssertNil(checkpoint.credential)
            XCTAssertEqual(due.identity.message.contains("恢復購買"),restoring)
            apple.allowed=true
            await due.identity.signIn()
            let counts=await wire.counts()
            XCTAssertEqual(counts["account/challenge"],2); XCTAssertEqual(counts["account/confirm"],2)
            XCTAssertEqual(apple.calls,2); XCTAssertEqual(kit.buys+kit.restores,0)
        }
    }

    func testSignedAccountChallengeLimitReachesTheRestoreOfferBeforeAppleOpens() async throws {
        let http=AttestHTTPDouble(), device=AttestDeviceDouble()
        let attest=try LiteAttestClient(origin:origin,audience:"lite-test",device:device,
            persistence:AttestMemory(),transport:http,now:{Date(timeIntervalSince1970:1000)})
        _ = try await attest.registeredInstallation(personalServiceBudget:true)
        let apple=SessionApple(), kit=SessionStoreKit()
        let service=LiteSignedAccountTransport(client:attest,allowService:{true})
        let session=try LiteNativeSession(origin:origin,transport:service,identityProvider:apple,purchaseProvider:kit,
            journal:SessionJournal(),register:{try await attest.registeredInstallation(personalServiceBudget:true)},
            existing:{try await attest.existingInstallation()},resumableEnrollment:attest,
            now:{Date(timeIntervalSince1970:Double(sessionTime))})
        await http.limitNextRequest(to:"/attest/challenge",header:20,body:20)
        await session.prepareForPurchase(.restore)
        let message=session.presentationPurchasePreparation(locale:Locale(identifier:"en"))
        XCTAssertTrue(message.contains("20 seconds") && message.contains("Restore Purchases"),message)
        let (_,business,_,_,_)=await http.snapshot()
        XCTAssertTrue(business.isEmpty)
        XCTAssertEqual(kit.buys+kit.restores+apple.calls,0)
    }

    func testFirstEnrollmentBudgetShowsWaitInSettingsAndOfferBeforeApple() async throws {
        for path in ["/attest/challenge","/attest/register"] {
            let http=AttestHTTPDouble()
            let attest=try LiteAttestClient(origin: origin,audience:"lite-test",device:AttestDeviceDouble(),persistence:AttestMemory(),transport:http,
                now:{ Date(timeIntervalSince1970: 1000) })
            let wire=try SessionWire(owner:http.owner), apple=SessionApple(), kit=SessionStoreKit()
            let session=try LiteNativeSession(origin:origin,transport:wire,identityProvider:apple,purchaseProvider:kit,
                journal:SessionJournal(),register:{try await attest.registeredInstallation(personalServiceBudget:true)},
                existing:{try await attest.existingInstallation()},resumableEnrollment:attest,
                now:{Date(timeIntervalSince1970:Double(sessionTime))})
            await http.limitNextRequest(to:path,header:20,body:20)
            let feedback = await session.signInFromSettings(returnToCapture:{XCTFail("No session yet")})
            if LiteNativeBuild.showsOwnerReview {
                XCTAssertEqual(feedback, "目前無法連上個人服務。請稍後再試。")
                XCTAssertEqual(session.registration, .required)
                let fromSettings = await session.signInFromSettings()
                XCTAssertNil(fromSettings)
                let requests = await http.challenges
                let submitted = await http.registrations
                let counts = await wire.counts()
                XCTAssertEqual(requests, 0)
                XCTAssertTrue(submitted.isEmpty)
                XCTAssertEqual(counts, ["registration": 0])
                XCTAssertEqual(kit.restores + kit.buys + apple.calls, 0)
                continue
            }
            let localized = session.presentationSignInStatus(try XCTUnwrap(feedback),locale:Locale(identifier:"en"))
            XCTAssertTrue(localized.contains("20 seconds"),localized)
            let pending = path == "/attest/register"
            XCTAssertEqual(session.registration,pending ? .pending : .required)
            await session.prepareForPurchase(pending ? .resumeRegistrationAndRestore : .restore)
            let restored = session.presentationPurchasePreparation(locale:Locale(identifier:"en"))
            XCTAssertTrue(restored.contains("20 seconds") && restored.contains("Restore Purchases"),restored)
            let counts=await wire.counts()
            XCTAssertNil(counts["account/challenge"]); XCTAssertNil(counts["purchase/context"])
            XCTAssertEqual(kit.restores+kit.buys+apple.calls,0)
        }
    }

    func testUnrelated429KeepsExistingSignInFailure() async throws {
        let wire = try SessionWire(), apple = SessionApple(), kit = SessionStoreKit()
        let session = try runtime(wire, SessionJournal(), apple: apple, storeKit: kit)
        await wire.budget("account/challenge", reason: "lite_challenge_limit")
        await session.prepareForPurchase(.restore)
        XCTAssertEqual(session.purchasePreparationMessage,"目前無法連上訂閱服務。請稍後再試。")
        XCTAssertEqual(apple.calls + kit.buys + kit.restores,0)
    }

    func testOfferSignInDeviceRejectionBeforeAppleShowsUpdateInBothLanguages() async throws {
        let wire = try SessionWire(), apple = SessionApple(), kit = SessionStoreKit()
        let session = try runtime(wire, SessionJournal(), apple: apple, storeKit: kit)
        await wire.denyAppOnAccountPath("account/challenge")
        await session.prepareForPurchase(.restore)
        XCTAssertEqual(session.presentationPurchasePreparation(locale: Locale(identifier: "zh-Hant")),
                       "服務無法驗證這部裝置上的 App。請檢查是否有可用更新，再試一次。")
        XCTAssertEqual(session.presentationPurchasePreparation(locale: Locale(identifier: "en")),
                       "The service couldn’t verify the app on this device. Check for an app update, then try again.")
        let counts = await wire.counts()
        XCTAssertEqual(counts["account/challenge"], 1)
        XCTAssertNil(counts["account/confirm"])
        XCTAssertEqual(apple.calls, 0)
        XCTAssertEqual(kit.buys + kit.restores, 0)
    }

    func testExplicitRestoreContinuesPendingSignInAfterDeviceVerificationRecovers() async throws {
        let wire = try SessionWire(), journal = SessionJournal(), apple = SessionApple(), kit = SessionStoreKit()
        let session = try runtime(wire, journal, apple: apple, storeKit: kit)
        await wire.denyAppOnAccountPath("account/confirm")
        await session.prepareForPurchase(.restore)
        XCTAssertEqual(session.presentationPurchasePreparation(locale: Locale(identifier: "zh-Hant")),
                       "Apple 已回覆登入，服務仍無法驗證這部裝置上的 App。請檢查更新，再按「恢復購買」繼續。")
        XCTAssertEqual(session.presentationPurchasePreparation(locale: Locale(identifier: "en")),
                       "Apple responded to sign-in, but the service couldn’t verify the app on this device. Check for an app update, then tap Restore Purchases to continue.")
        let original = await wire.counts()
        XCTAssertEqual(apple.calls, 1)
        XCTAssertEqual(kit.restores + kit.buys, 0)
        await wire.denyAppOnAccountPath(nil)
        let restarted = try runtime(wire, journal, apple: apple, storeKit: kit)
        await restarted.prepareForPurchase(.restore)
        let recovered = await wire.counts()
        XCTAssertEqual(recovered["account/challenge"], original["account/challenge"])
        XCTAssertEqual(recovered["account/confirm"], 2)
        XCTAssertEqual(apple.calls, 1)
        XCTAssertEqual(kit.restores, 1)
        XCTAssertEqual(kit.finishes, 1)
        XCTAssertEqual(kit.buys, 0)
    }

    func testPendingRestoreRequiresOriginalAppleAuthorization() async throws {
        let wire = try SessionWire(), apple = SessionApple(), kit = SessionStoreKit()
        let session = try runtime(wire, SessionJournal(), apple: apple, storeKit: kit)
        await wire.denyAppOnAccountPath("account/confirm")
        await session.prepareForPurchase(.restore)
        await wire.denyAppOnAccountPath(nil)
        apple.allowed = false
        await session.prepareForPurchase(.restore)
        let counts = await wire.counts()
        XCTAssertEqual(counts["account/challenge"], 1)
        XCTAssertEqual(counts["account/confirm"], 1)
        XCTAssertNil(counts["purchase/context"])
        XCTAssertEqual(apple.calls, 1)
        XCTAssertEqual(kit.restores + kit.buys + kit.finishes, 0)
    }

    func testOfferPlanRecheckPreservesDeviceRejectionOnStatusAndRenewal() async throws {
        for path in ["account/status", "account/renew"] {
            let wire = try SessionWire(), journal = SessionJournal(), apple = SessionApple(), kit = SessionStoreKit()
            await wire.useRenewableSession()
            let signedIn = try runtime(wire, journal, apple: apple, storeKit: kit)
            await signedIn.identity.signIn()
            let clock = path == "account/renew" ? sessionTime + 850 : sessionTime
            let session = try runtime(wire, journal, apple: apple, storeKit: kit, time: clock)
            await wire.denyAppOnAccountPath(path)
            do {
                _ = try await session.personalBalance()
                XCTFail("A rejected device cannot obtain plan access")
            } catch LiteAppVerificationFailure.rejected {
                let counts = await wire.counts()
                XCTAssertEqual(counts[path], 1)
                XCTAssertNil(counts["service/balance"])
                XCTAssertNil(counts["purchase/context"])
                XCTAssertEqual(apple.calls, 1)
                XCTAssertEqual(kit.buys + kit.restores, 0)
            }
        }
    }

    func testExplicitRestoreFromSignedOutChecksOriginalAccountAndNeverBuys() async throws {
        let wire = try SessionWire(), apple = SessionApple(), kit = SessionStoreKit()
        let session = try runtime(wire, SessionJournal(), apple: apple, storeKit: kit)
        await session.prepareForPurchase(.restore)
        let counts = await wire.counts()
        XCTAssertEqual(apple.calls, 1)
        XCTAssertEqual(kit.restores, 1)
        XCTAssertEqual(kit.finishes, 1)
        XCTAssertEqual(kit.buys, 0)
        XCTAssertEqual(counts["purchase/confirm"], 1)
    }

    private struct PendingRestore {
        let session: LiteNativeSession
        let registration: AttestHTTPDouble
        let wire: SessionWire
        let apple: SessionApple
        let kit: SessionStoreKit
    }

    private func interruptedRegistration(captures: LiteCaptureDraftStore? = nil) async throws -> PendingRestore {
        let http = AttestHTTPDouble()
        let attest = try LiteAttestClient(origin: origin, audience: "lite-test", device: AttestDeviceDouble(),
            persistence: AttestMemory(), transport: http, now: { Date(timeIntervalSince1970: 1000) })
        let wire = try SessionWire(owner: http.owner), apple = SessionApple(), kit = SessionStoreKit()
        let session = try LiteNativeSession(origin: origin, transport: wire, identityProvider: apple,
            purchaseProvider: kit, journal: SessionJournal(), captures: captures, register: { try await attest.registeredInstallation() },
            existing: { try await attest.existingInstallation() }, resumableEnrollment: attest,
            now: { Date(timeIntervalSince1970: Double(sessionTime)) })
        await http.options(failRegistration: true)
        await session.registerDevice()
        await session.checkExistingRegistration()
        return PendingRestore(session: session, registration: http, wire: wire, apple: apple, kit: kit)
    }

    func testExplicitPendingRestoreUsesTheSavedProofAndConfirmsOnlyOnce() async throws {
        let f = try await interruptedRegistration()
        let before = await f.registration.snapshot().0
        XCTAssertEqual(before.count, 1)
        if LiteNativeBuild.showsOwnerReview {
            XCTAssertEqual(f.session.registration, .required)
            await f.session.prepareForPurchase(.resumeRegistrationAndRestore)
            let after = await f.registration.snapshot().0
            XCTAssertEqual(after, before)
            XCTAssertEqual(f.apple.calls + f.kit.restores + f.kit.buys, 0)
            return
        }
        XCTAssertEqual(f.session.registration, .pending)
        await f.session.prepareForPurchase(.restore)
        await f.session.prepareForPurchase()
        let untouched = await f.registration.snapshot().0
        XCTAssertEqual(untouched, before)
        XCTAssertEqual(f.apple.calls + f.kit.restores, 0)
        f.apple.onSignIn = { await f.session.prepareForPurchase(.resumeRegistrationAndRestore) }
        await f.session.prepareForPurchase(.resumeRegistrationAndRestore)
        let sent = await f.registration.snapshot().0, counts = await f.wire.counts()
        XCTAssertEqual(sent, before + before)
        XCTAssertEqual(f.session.registration, .confirmed)
        XCTAssertEqual(f.apple.calls, 1)
        XCTAssertEqual(f.kit.restores, 1)
        XCTAssertEqual(f.kit.finishes, 1)
        XCTAssertEqual(f.kit.buys, 0)
        XCTAssertEqual(counts["purchase/confirm"], 1)
        XCTAssertFalse(counts.keys.contains { $0.hasPrefix("service/") || $0.hasPrefix("research/") })
        await f.session.prepareForPurchase(.resumeRegistrationAndRestore)
        XCTAssertEqual(f.kit.restores, 1, "A stale combined action cannot start a second restore")
    }

    func testCapturePendingRegistrationReturnsOnlyAfterSuccessfulSignInWithoutSendingPhoto() async throws {
        let f = try await interruptedRegistration()
        let original = await f.registration.snapshot().0
        var returned = 0
        let result = await f.session.signInFromSettings(resumePending: true, returnToCapture: { returned += 1 })
        let requests = await f.registration.snapshot().0
        let counts = await f.wire.counts()
        if LiteNativeBuild.showsOwnerReview {
            XCTAssertEqual(requests, original)
            XCTAssertEqual(returned, 0)
            XCTAssertEqual(f.apple.calls, 0)
        } else {
            XCTAssertEqual(result, "已登入個人服務。")
            XCTAssertEqual(requests, original + original)
            XCTAssertEqual(returned, 1)
            XCTAssertEqual(f.apple.calls, 1)
        }
        XCTAssertEqual(f.kit.buys + f.kit.restores, 0)
        XCTAssertFalse(counts.keys.contains { $0.hasPrefix("service/") || $0.hasPrefix("research/") || $0.hasPrefix("purchase/") })
    }

    func testCancelledCaptureSignInKeepsSheetOpenAndShowsTheReason() async throws {
        let wire = try SessionWire(), apple = SessionApple(), kit = SessionStoreKit()
        let session = try runtime(wire, SessionJournal(), apple: apple, storeKit: kit)
        apple.cancelled = true
        let result = await session.signInFromSettings(returnToCapture: { XCTFail("Cancelled sign-in closed the draft sheet") })
        XCTAssertEqual(result, "已取消登入；原紀錄與研究同意不變。")
        XCTAssertEqual(apple.calls, 1)
        let counts = await wire.counts()
        XCTAssertEqual(kit.buys + kit.restores, 0)
        XCTAssertFalse(counts.keys.contains { $0.hasPrefix("service/") || $0.hasPrefix("research/") })
    }

    func testPendingRegistrationOpensPlanWithOneSignInAndNoStoreKitAction() async throws {
        let f = try await interruptedRegistration()
        let originalProof = await f.registration.snapshot().0
        f.apple.onSignIn = { await f.session.prepareForPurchase(.resumeRegistrationAndSignIn) }
        await f.session.prepareForPurchase(.resumeRegistrationAndSignIn)
        let submitted = await f.registration.snapshot().0
        let ownerOnly = LiteNativeBuild.showsOwnerReview
        XCTAssertEqual(submitted, ownerOnly ? originalProof : originalProof + originalProof)
        XCTAssertEqual(f.apple.calls, ownerOnly ? 0 : 1)
        XCTAssertEqual(f.session.registration, ownerOnly ? .required : .confirmed)
        if !ownerOnly {
            XCTAssertTrue(f.session.purchasePreparationMessage.contains("再按訂閱"))
            await f.session.prepareForPurchase(.resumeRegistrationAndSignIn)
            XCTAssertEqual(f.apple.calls, 1)
        }
        let counts = await f.wire.counts()
        XCTAssertFalse(counts.keys.contains { $0.hasPrefix("purchase/") || $0.hasPrefix("research/") })
        XCTAssertEqual(f.kit.buys + f.kit.restores + f.kit.finishes, 0)
    }

    func testPendingSignInStopsAtFailedEnrollmentOrCancelledApplePrompt() async throws {
        let f = try await interruptedRegistration()
        await f.registration.options(failRegistration: true)
        await f.session.prepareForPurchase(.resumeRegistrationAndSignIn)
        XCTAssertEqual(f.apple.calls, 0)
        if !LiteNativeBuild.showsOwnerReview {
            XCTAssertEqual(f.session.registration, .pending)
            f.apple.cancelled = true
            await f.session.prepareForPurchase(.resumeRegistrationAndSignIn)
            XCTAssertEqual(f.apple.calls, 1)
            XCTAssertTrue(f.session.purchasePreparationMessage.contains("已取消登入"))
        }
        let counts = await f.wire.counts()
        XCTAssertNil(counts["purchase/context"])
        XCTAssertEqual(f.kit.buys + f.kit.restores + f.kit.finishes, 0)
    }

    func testFailedEnrollmentWaitsForAnotherExplicitRestoreTap() async throws {
        let f = try await interruptedRegistration()
        await f.registration.options(failRegistration: true)
        await f.session.prepareForPurchase(.resumeRegistrationAndRestore)
        let counts = await f.wire.counts()
        XCTAssertNil(counts["account/challenge"])
        XCTAssertNil(counts["purchase/context"])
        XCTAssertEqual(f.apple.calls + f.kit.restores + f.kit.buys, 0)
        if !LiteNativeBuild.showsOwnerReview {
            XCTAssertEqual(f.session.registration, .pending)
            await f.session.checkExistingRegistration()
            XCTAssertEqual(f.kit.restores, 0)
            await f.session.prepareForPurchase(.resumeRegistrationAndRestore)
            XCTAssertEqual(f.kit.restores, 1)
            XCTAssertEqual(f.kit.finishes, 1)
        }
    }

    func testInterruptedRestoreStopsAtCancelledAppleSignIn() async throws {
        let f = try await interruptedRegistration()
        f.apple.cancelled = true
        await f.session.prepareForPurchase(.resumeRegistrationAndRestore)
        XCTAssertEqual(f.apple.calls, LiteNativeBuild.showsOwnerReview ? 0 : 1)
        XCTAssertEqual(f.kit.restores + f.kit.buys + f.kit.finishes, 0)
        let counts = await f.wire.counts()
        XCTAssertNil(counts["purchase/context"])
    }

    func testMissingLoginEndpointLeavesActionableStatusAfterRegistrationReadback() async throws {
        let wire = try SessionWire(), apple = SessionApple(), kit = SessionStoreKit()
        let session = try runtime(wire, SessionJournal(), apple: apple, storeKit: kit)
        await wire.setChallengeStatus(404)
        await session.prepareForPurchase(.restore)
        await session.checkExistingRegistration()
        XCTAssertEqual(session.purchasePreparationMessage, "目前無法連上訂閱服務。請稍後再試。")
        XCTAssertEqual(apple.calls, 0)
        XCTAssertEqual(kit.restores, 0)
        XCTAssertEqual(kit.buys, 0)
    }

    func testCancelledRestoreSignInNeverContactsStoreKit() async throws {
        let wire = try SessionWire(), apple = SessionApple(), kit = SessionStoreKit()
        apple.cancelled = true
        let session = try runtime(wire, SessionJournal(), apple: apple, storeKit: kit)
        await session.prepareForPurchase(.restore)
        XCTAssertTrue(session.purchasePreparationMessage.contains("已取消登入"))
        XCTAssertEqual(kit.restores, 0)
        XCTAssertEqual(kit.buys, 0)
    }

    func testPurchasePreparationReusesRegistrationAndActiveAccountAfterRestart() async throws {
        let wire = try SessionWire(), journal = SessionJournal(), apple = SessionApple(), kit = SessionStoreKit()
        let first = try runtime(wire, journal, apple: apple, storeKit: kit)
        await first.prepareForPurchase()
        let before = await wire.counts(), saved = await journal.snapshot()
        let restarted = try runtime(wire, journal, apple: apple, storeKit: kit)
        await restarted.prepareForPurchase()
        let after = await wire.counts(), preserved = await journal.snapshot()
        XCTAssertEqual(before, after); XCTAssertEqual(saved, preserved)
        XCTAssertEqual(apple.calls, 1); XCTAssertEqual(after["registration"], 0)
        XCTAssertEqual(kit.buys, 0); XCTAssertEqual(kit.restores, 0)
    }

    func testPurchasePreparationUnreadableRegistrationNeverCreatesAnotherIdentity() async throws {
        let wire = try SessionWire(), apple = SessionApple(), kit = SessionStoreKit()
        let r = try LiteNativeSession(origin: origin, transport: wire, identityProvider: apple,
            purchaseProvider: kit, journal: SessionJournal(), register: { await wire.register() },
            existing: { throw LiteAttestFailure.unavailable })
        await r.prepareForPurchase(); await r.prepareForPurchase()
        let counts = await wire.counts()
        XCTAssertEqual(r.registration, .unreadable); XCTAssertEqual(counts, ["registration": 0])
        XCTAssertEqual(apple.calls, 0); XCTAssertEqual(kit.buys, 0)
        XCTAssertTrue(r.purchasePreparationMessage.contains("解鎖"))
        XCTAssertTrue(r.purchasePreparationMessage.contains("尚未付款"))
    }

    func testPurchasePreparationOfflineStopsBeforeAppleOrPurchase() async throws {
        let wire = try SessionWire(), apple = SessionApple(), kit = SessionStoreKit()
        let r = try LiteNativeSession(origin: origin, transport: wire, identityProvider: apple,
            purchaseProvider: kit, journal: SessionJournal(), register: { throw URLError(.notConnectedToInternet) }, existing: { nil })
        await r.prepareForPurchase()
        let counts = await wire.counts()
        XCTAssertEqual(r.registration, .unreadable); XCTAssertEqual(counts, ["registration": 0])
        XCTAssertEqual(apple.calls, 0); XCTAssertEqual(kit.buys, 0)
        XCTAssertFalse(r.preparingAccount)
        XCTAssertEqual(r.purchasePreparationMessage, "目前無法連上訂閱服務。請稍後再試。")
    }

    func testPurchasePreparationCancelledAppleLoginKeepsRecordsAndDoesNotBuy() async throws {
        let wire = try SessionWire(), apple = SessionApple(), kit = SessionStoreKit(), journal = SessionJournal()
        let sentinel = Data("retained-local-record".utf8)
        try await journal.replace(String(repeating: "9", count: 32), expected: nil, with: sentinel)
        apple.cancelled = true
        let r = try runtime(wire, journal, apple: apple, storeKit: kit)
        await r.prepareForPurchase()
        let access = await r.identity.purchaseAccessDeadline(), rows = await journal.snapshot(), counts = await wire.counts()
        XCTAssertNil(access); XCTAssertTrue(rows.values.contains(sentinel))
        XCTAssertEqual(apple.calls, 1); XCTAssertEqual(kit.buys, 0)
        XCTAssertNil(counts["account/confirm"])
        XCTAssertTrue(r.purchasePreparationMessage.contains("已取消登入"))
        XCTAssertTrue(r.purchasePreparationMessage.contains("尚未付款"))
    }

    func testPurchasePreparationRepeatedTapIsSingleFlight() async throws {
        let wire = try SessionWire(), apple = SessionApple(), kit = SessionStoreKit()
        let r = try runtime(wire, SessionJournal(), apple: apple, storeKit: kit)
        apple.onSignIn = { await r.prepareForPurchase() }
        await r.prepareForPurchase()
        let counts = await wire.counts()
        XCTAssertEqual(apple.calls, 1); XCTAssertEqual(counts["account/confirm"], 1)
        XCTAssertEqual(kit.buys, 0); XCTAssertFalse(r.preparingAccount)
    }

    func testPurchasePreparationLogoutDuringAppleResponseDoesNotGrantAccess() async throws {
        let wire = try SessionWire(), apple = SessionApple(), kit = SessionStoreKit()
        let r = try runtime(wire, SessionJournal(), apple: apple, storeKit: kit)
        apple.onSignIn = { await r.identity.signOut() }
        await r.prepareForPurchase()
        let access = await r.identity.purchaseAccessDeadline(), counts = await wire.counts()
        XCTAssertNil(access); XCTAssertNil(counts["account/confirm"])
        XCTAssertEqual(kit.buys, 0); XCTAssertFalse(r.preparingAccount)
        XCTAssertTrue(r.purchasePreparationMessage.contains("尚未付款"))
    }

    func testPurchasePreparationCannotReopenPendingDeletion() async throws {
        let wire = try SessionWire(), apple = SessionApple(), kit = SessionStoreKit(), journal = SessionJournal()
        let r = try runtime(wire, journal, apple: apple, storeKit: kit)
        await r.identity.signIn()
        let deletion = r.deletion(pauseResearch: {})
        await deletion.requestConfirmed()
        let before = await wire.counts(), saved = await journal.snapshot()
        await r.prepareForPurchase()
        let after = await wire.counts(), preserved = await journal.snapshot(), access = await r.identity.purchaseAccessDeadline()
        XCTAssertEqual(before, after); XCTAssertEqual(saved, preserved); XCTAssertNil(access)
        XCTAssertEqual(apple.calls, 1); XCTAssertEqual(kit.buys, 0)
        XCTAssertTrue(r.purchasePreparationMessage.contains("刪帳"))
    }

    func testConcurrentIdentityCheckSeparatesDisplayFromPurchaseAccess() async throws {
        let wire = try SessionWire(), apple = SessionApple(), kit = SessionStoreKit()
        let r = try runtime(wire, SessionJournal(), apple: apple, storeKit: kit)
        await r.prepareForPurchase()
        let observer = Task { await r.trackPurchaseAccess(foreground: true) }
        defer { observer.cancel() }
        for _ in 0..<100 where r.purchaseObservationAccount == nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        let original = try XCTUnwrap(r.purchaseObservationAccount)
        var checked = false
        apple.onAuthorized = {
            let read = await r.identity.readPurchaseAccess()
            let payment = await r.identity.localPurchaseAccess()
            let feedbackAccount = await r.accountForRestoreFeedback()
            XCTAssertEqual(read, .checking(token: original.token, deadline: Date(timeIntervalSince1970: Double(sessionTime + 900))))
            XCTAssertNil(payment)
            XCTAssertEqual(feedbackAccount, original)
            XCTAssertEqual(r.purchaseObservationAccount, original)
            checked = true
        }
        let allowed = await r.identity.canUseService()
        XCTAssertTrue(allowed)
        XCTAssertTrue(checked)
        apple.onAuthorized = nil
        await r.identity.signOut()
        XCTAssertNil(r.purchaseObservationAccount)
        let signedOut = await r.identity.readPurchaseAccess()
        let signedOutFeedback = await r.accountForRestoreFeedback()
        XCTAssertEqual(signedOut, .unavailable)
        XCTAssertNil(signedOutFeedback)
        XCTAssertEqual(kit.buys, 0)
        XCTAssertEqual(kit.restores, 0)
    }

    func testLocalPurchaseEligibilityAfterSignInRestartExpiryAndLogout() async throws {
        let wire = try SessionWire(), journal = SessionJournal()
        let original = try runtime(wire, journal)
        await original.identity.signIn()
        let before = await wire.counts(), rows = await journal.snapshot()
        let originalDeadline = await original.identity.purchaseAccessDeadline()
        XCTAssertEqual(originalDeadline, Date(timeIntervalSince1970: Double(sessionTime + 900)))
        let restored = try runtime(wire, journal)
        let restoredDeadline = await restored.identity.purchaseAccessDeadline()
        XCTAssertEqual(restoredDeadline, originalDeadline)
        let expired = try runtime(wire, journal, time: sessionTime + 900)
        let expiredDeadline = await expired.identity.purchaseAccessDeadline()
        let expiredFeedback = await expired.accountForRestoreFeedback()
        XCTAssertNil(expiredDeadline)
        XCTAssertNil(expiredFeedback)
        let after = await wire.counts(), rowsAfter = await journal.snapshot()
        XCTAssertEqual(before, after)
        XCTAssertEqual(rows, rowsAfter)
        await restored.identity.signOut()
        let afterLogout = await restored.identity.purchaseAccessDeadline()
        XCTAssertNil(afterLogout)
    }

    func testBeforeSignInNeitherPurchaseNorRecognitionIsDispatched() async throws {
        let wire = try SessionWire(), r = try runtime(wire, SessionJournal())
        await r.purchases.purchaseDisplayedTestOffer()
        let id = await wire.capture(), image = await wire.image()
        _ = try await r.service.enqueue(captureID: id, jpeg: image)
        let pending = try await r.service.resume(id) { _ in image }
        XCTAssertEqual(pending.note, "unavailable")
        let counts = await wire.counts(); XCTAssertEqual(counts, ["registration": 0])
    }
    func testSignInRecognitionPurchaseRestoreShareAccountAndNoResearchRoutes() async throws {
        let wire = try SessionWire(), journal = SessionJournal(), kit = SessionStoreKit()
        let r = try runtime(wire, journal, storeKit: kit)
        await r.identity.signIn()
        let id = await wire.capture(), image = await wire.image()
        _ = try await r.service.enqueue(captureID: id, jpeg: image)
        let done = try await r.service.resume(id) { _ in image }; XCTAssertEqual(done.note, "confirmed")
        XCTAssertEqual(done.accountSHA256, sessionHash)
        await r.purchases.purchaseDisplayedTestOffer(); await r.purchases.restore()
        XCTAssertEqual(kit.buys, 1); XCTAssertEqual(kit.restores, 1); XCTAssertEqual(kit.finishes, 1)
        let restarted = try runtime(wire, journal, storeKit: kit)
        let old = try await restarted.service.resume(id) { _ in XCTFail("Must not reload JPEG"); return nil }
        XCTAssertEqual(old, done)
        let counts = await wire.counts()
        XCTAssertEqual(counts["service/run"], 1); XCTAssertEqual(counts["purchase/confirm"], 1)
        XCTAssertTrue(counts.keys.allSatisfy { !$0.contains("research") && !$0.contains("annotation") && $0 != "segment" })
    }
    func testLostPurchaseConfirmationRecoversWithoutSecondPurchase() async throws {
        let wire = try SessionWire(), journal = SessionJournal(), kit = SessionStoreKit()
        let r = try runtime(wire, journal, storeKit: kit); await r.identity.signIn(); await wire.loseConfirmation()
        await r.purchases.purchaseDisplayedTestOffer(); XCTAssertEqual(kit.finishes, 0)
        let restarted = try runtime(wire, journal, storeKit: kit); await restarted.purchases.reconcile()
        XCTAssertEqual(kit.buys, 1); XCTAssertEqual(kit.finishes, 1)
        await restarted.purchases.reconcile(); XCTAssertEqual(kit.finishes, 1)
    }
    func testLogoutStopsPurchasesAndPreservesJournal() async throws {
        let wire = try SessionWire(), journal = SessionJournal(), kit = SessionStoreKit()
        let r = try runtime(wire, journal, storeKit: kit); await r.identity.signIn(); await r.identity.signOut()
        let before = await journal.snapshot(); await r.purchases.purchaseDisplayedTestOffer()
        XCTAssertEqual(kit.buys, 0); let after = await journal.snapshot(); XCTAssertEqual(before, after)
        let counts = await wire.counts(); XCTAssertNil(counts["purchase/context"])
    }
    func testLogoutAfterPurchaseContextClosesPaymentBeforeStoreKitBegins() async throws {
        let wire = try SessionWire(), kit = SessionStoreKit()
        let session = try runtime(wire, SessionJournal(), storeKit: kit)
        await session.identity.signIn()
        let account = LiteNativeSession.PurchaseAccount(generation: session.identity.generation, token: sessionToken)
        await session.purchases.loadOffer()
        kit.beforePayment = { await session.identity.signOut() }
        await session.purchases.purchase(accepting: nativeTestOffer, for: account)
        kit.beforePayment = nil
        let counts = await wire.counts()
        XCTAssertGreaterThan(session.identity.generation, account.generation)
        XCTAssertEqual(counts["purchase/context"], 1)
        XCTAssertEqual(counts["account/logout"], 1)
        XCTAssertNil(counts["purchase/confirm"])
        XCTAssertEqual(kit.buys, 0)
        XCTAssertEqual(kit.finishes, 0)
    }

    func testLogoutDuringContextResponseCannotOpenStoreKit() async throws {
        let wire = try SessionWire(), kit = SessionStoreKit(), r = try runtime(wire, SessionJournal(), storeKit: kit)
        await r.identity.signIn(); await wire.onContext { await r.identity.signOut() }
        await r.purchases.purchaseDisplayedTestOffer(); XCTAssertEqual(kit.buys, 0)
        let counts = await wire.counts(); XCTAssertEqual(counts["purchase/context"], 1); XCTAssertNil(counts["purchase/confirm"])
    }
    func testDeletionIntentFencesAllOrdinaryClientsAcrossRestartButProgressWorks() async throws {
        let wire = try SessionWire(), journal = SessionJournal(), kit = SessionStoreKit()
        let r = try runtime(wire, journal, storeKit: kit); await r.identity.signIn()
        let d = r.deletion(pauseResearch:{}); await d.requestConfirmed()
        XCTAssertNotNil(d.record?.receipt); XCTAssertFalse(d.record?.receipt?.account_deleted ?? true)
        let operation = d.record?.operation
        let restarted = try runtime(wire, journal, storeKit: kit)
        await restarted.purchases.purchaseDisplayedTestOffer(); XCTAssertEqual(kit.buys, 0)
        let id = await wire.capture(), image = await wire.image()
        _ = try await restarted.service.enqueue(captureID: id, jpeg: image)
        _ = try await restarted.service.resume(id) { _ in image }
        let status = restarted.deletion(pauseResearch:{}); await status.retry()
        XCTAssertEqual(status.record?.operation, operation); XCTAssertNotNil(status.record?.receipt)
        let counts = await wire.counts(); XCTAssertNil(counts["service/prepare"]); XCTAssertNil(counts["purchase/context"])
        XCTAssertEqual(counts["account/deletion/request"], 1); XCTAssertGreaterThan(counts["account/deletion/status"] ?? 0, 0)
    }
    func testFailedIdentityJournalPreventsAppleAndServiceCalls() async throws {
        let wire = try SessionWire(), journal = SessionJournal(), apple = SessionApple(), kit = SessionStoreKit()
        let r = try runtime(wire, journal, apple: apple, storeKit: kit); await journal.fail(true)
        await r.identity.signIn(); await r.purchases.purchaseDisplayedTestOffer()
        XCTAssertEqual(apple.calls, 0); XCTAssertEqual(kit.buys, 0)
        let counts = await wire.counts(); XCTAssertNil(counts["account/confirm"]); XCTAssertNil(counts["purchase/context"])
    }
    func testProductionContextNeverReachesSandboxStoreKit() async throws {
        let wire = try SessionWire(), kit = SessionStoreKit(), r = try runtime(wire, SessionJournal(), storeKit: kit)
        await r.identity.signIn(); await wire.setProduction(); await r.purchases.purchaseDisplayedTestOffer()
        XCTAssertEqual(kit.buys, 0)
    }
    func testOriginChangeCannotReuseSavedIdentity() async throws {
        let wire = try SessionWire(), journal = SessionJournal(), kit = SessionStoreKit()
        let first = try runtime(wire, journal); await first.identity.signIn()
        let second = try runtime(wire, journal, storeKit: kit, origin: URL(string: "https://other.invalid")!)
        await second.purchases.purchaseDisplayedTestOffer(); XCTAssertEqual(kit.buys, 0)
        let counts = await wire.counts(); XCTAssertNil(counts["purchase/context"])
    }
    func testChangedInstallationDoesNotAdoptOldSession() async throws {
        let wire = try SessionWire(), kit = SessionStoreKit(), r = try runtime(wire, SessionJournal(), storeKit: kit)
        await r.identity.signIn(); await wire.changeOwner(); await r.purchases.purchaseDisplayedTestOffer()
        XCTAssertEqual(kit.buys, 0)
    }
    func testPurposeTransportRejectsResearchAndForeignURLWithoutDispatch() async throws {
        let wire = try SessionWire(), r = try runtime(wire, SessionJournal())
        await r.identity.signIn()
        let transport = try XCTUnwrap(r.purchases.service as? LitePurchaseHTTPService).transport
        for text in ["https://foreign.invalid/api/v1/lite/purchase/context", "https://synthetic.invalid/api/v1/lite/segment",
                     "https://synthetic.invalid/api/v1/lite/purchase/context?override=1"] {
            var request = URLRequest(url: URL(string: text)!); request.httpMethod = "POST"
            do { _ = try await transport.send(request, installation: "synthetic-native-service"); XCTFail(text) } catch { }
        }
        let counts = await wire.counts(); XCTAssertNil(counts["purchase/context"]); XCTAssertNil(counts["segment"])
    }
    func testInvalidOriginsFailBeforeAnySideEffects() async throws {
        let wire = try SessionWire(), journal = SessionJournal()
        for text in ["http://synthetic.invalid", "https://synthetic.invalid/", "https://synthetic.invalid:443",
                     "https://user@synthetic.invalid", "https://synthetic.invalid?x=1"] {
            XCTAssertThrowsError(try runtime(wire, journal, origin: URL(string: text)!))
        }
        let counts = await wire.counts(), rows = await journal.snapshot()
        XCTAssertEqual(counts, ["registration": 0]); XCTAssertTrue(rows.isEmpty)
    }

    func testSavedRecordAndOriginalFilesRemainByteIdenticalAfterServiceRetry() async throws {
        let wire = try SessionWire(), journal = SessionJournal(), r = try runtime(wire, journal)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let index = dir.appendingPathComponent("records.json"), image = await wire.image()
        let rgb = dir.appendingPathComponent("original.jpg"), depth = dir.appendingPathComponent("depth.fixture")
        try image.write(to: rgb); try Data("synthetic-depth-preserved".utf8).write(to: depth)
        let store = LiteStore(fileURL: index)
        let record = LiteRecord(id: "00000000-0000-0000-0000-000000000001", dateISO: "2026-10-29T00:00:00Z",
            surfaceCm2: 10.04, projectedCm2: 10.01, quality: "synthetic", imageName: "original.jpg",
            source: "manual", polysJson: "[[[1,1],[12,1],[12,12]]]", depthName: "depth.fixture")
        XCTAssertTrue(store.add(record))
        let before = try [index, rgb, depth].map { try Data(contentsOf: $0) }
        await r.identity.signIn()
        let done = try await r.recognizeSaved(recordID: record.id, jpeg: image)
        let again = try await r.recognizeSaved(recordID: record.id, jpeg: image)
        XCTAssertEqual(done, again); XCTAssertEqual(done.note, "confirmed")
        XCTAssertEqual(try [index, rgb, depth].map { try Data(contentsOf: $0) }, before)
        let counts = await wire.counts()
        XCTAssertEqual(counts["service/prepare"], 1); XCTAssertEqual(counts["service/run"], 1)
        XCTAssertFalse(counts.keys.contains { $0.contains("research") || $0.contains("annotation") })
    }

    func testSavedRecognitionLostReplyUsesStatusAfterRestartWithoutSecondRun() async throws {
        let wire = try SessionWire(), journal = SessionJournal(), r = try runtime(wire, journal)
        let image = await wire.image(), id = "00000000-0000-0000-0000-000000000001"
        await r.identity.signIn(); await wire.loseRun()
        let waiting = try await r.recognizeSaved(recordID: id, jpeg: image)
        XCTAssertEqual(waiting.note, "unavailable")
        XCTAssertEqual(waiting.accountSHA256, sessionHash)
        let restarted = try runtime(wire, journal, time: sessionTime + 10)
        let done = try await restarted.recognizeSaved(recordID: id, jpeg: image)
        XCTAssertEqual(done.note, "confirmed"); XCTAssertEqual(done.operation, waiting.operation)
        let counts = await wire.counts(); XCTAssertEqual(counts["service/run"], 1); XCTAssertEqual(counts["service/status"], 1)
    }

    func testSavedRecordStatusButtonCannotUploadWhenReadyOrWhenItsViewIsStale() async throws {
        let wire = try SessionWire(), journal = SessionJournal(), initial = try runtime(wire, journal)
        let image = await wire.image(), id = "00000000-0000-0000-0000-000000000001"
        await initial.identity.signIn()
        await wire.losePrepareBeforeReady()
        let waiting = try await initial.performSavedRecordAction(recordID: id, displayed: nil, jpeg: image)
        XCTAssertEqual(LiteNativeSession.SavedRecordAction(displayed: waiting), .status)
        let reopened = try runtime(wire, journal, time: sessionTime + 10)
        let ready = try await reopened.performSavedRecordAction(recordID: id, displayed: waiting, jpeg: image)
        XCTAssertEqual(LiteNativeSession.SavedRecordAction(displayed: ready), .send)
        XCTAssertEqual(ready.message, "原照片已保留。要繼續，請點「送出原照片繼續辨識」。")
        XCTAssertEqual(ready.operation, waiting.operation)
        let counts = await wire.counts()
        XCTAssertEqual(counts["service/status"], 1)
        XCTAssertEqual(counts["service/prepare"], 1)
        XCTAssertNil(counts["service/run"])

        let staleQuery = try await reopened.performSavedRecordAction(recordID: id, displayed: waiting, jpeg: image)
        let staleFirst = try await reopened.performSavedRecordAction(recordID: id, displayed: nil, jpeg: image)
        XCTAssertEqual(staleQuery, ready)
        XCTAssertEqual(staleFirst, ready)
        let afterStale = await wire.counts()
        XCTAssertEqual(afterStale, counts)

        let completed = try await reopened.performSavedRecordAction(recordID: id, displayed: ready, jpeg: image)
        XCTAssertEqual(completed.note, "confirmed")
        XCTAssertEqual(completed.operation, waiting.operation)
        XCTAssertNil(LiteNativeSession.SavedRecordAction(displayed: completed))
        let done = await wire.counts()
        XCTAssertEqual(done["service/prepare"], 1)
        XCTAssertEqual(done["service/status"], 1)
        XCTAssertEqual(done["service/run"], 1)
    }

    func testSavedRecordQueryCannotCreateMissingWorkOrAcceptAnotherPhotoOrOperation() async throws {
        let wire = try SessionWire(), journal = SessionJournal(), first = try runtime(wire, journal)
        let image = await wire.image(), id = "00000000-0000-0000-0000-000000000001"
        await first.identity.signIn()
        await wire.losePrepareBeforeReady()
        let waiting = try await first.performSavedRecordAction(recordID: id, displayed: nil, jpeg: image)
        let service = try runtime(wire, journal, time: sessionTime + 10)
        let before = await journal.snapshot(), requests = await wire.counts()
        var otherOperation = waiting
        otherOperation.operation = String(repeating: "f", count: 32)
        for (capture, displayed, photo) in [
            ("00000000-0000-0000-0000-000000000002", waiting, image),
            (id, waiting, image + Data([0])), (id, otherOperation, image)
        ] {
            do {
                _ = try await service.performSavedRecordAction(recordID: capture, displayed: displayed, jpeg: photo)
                XCTFail("A stale or mismatched choice must not create or continue another operation")
            } catch LiteServiceFailure.conflict { }
        }
        let after = await journal.snapshot(), calls = await wire.counts()
        XCTAssertEqual(after, before)
        XCTAssertEqual(calls, requests)
    }

    func testOldReadyDraftMustQueryAndThenWaitForTheOriginalAccount() async throws {
        let wire = try SessionWire(), journal = SessionJournal()
        let id = await wire.capture(), image = await wire.image()
        let first = try runtime(wire, journal)
        await first.identity.signIn()
        await wire.losePrepareBeforeReady()
        _ = try await first.service.enqueue(captureID: id, jpeg: image)
        _ = try await first.service.resume(id) { _ in XCTFail(); return nil }
        let read = try runtime(wire, journal, time: sessionTime + 8)
        let ready = try await read.service.resume(id, statusOnly: true) { _ in XCTFail(); return nil }
        XCTAssertEqual(ready.dispatchAccountSHA256, sessionHash)
        XCTAssertNil(ready.accountSHA256)
        let rows = await journal.snapshot()
        let row = try XCTUnwrap(rows.first { (try? JSONDecoder().decode(LiteServiceRecord.self, from: $0.value)) == ready })
        var legacy = ready
        legacy.dispatchAccountSHA256 = nil
        let bytes = try JSONEncoder().encode(legacy)
        XCTAssertNil((try JSONSerialization.jsonObject(with: bytes) as? [String: Any])?["dispatchAccountSHA256"])
        try await journal.replace(row.key, expected: row.value, with: bytes)
        XCTAssertEqual(LiteNativeSession.SavedRecordAction(displayed: legacy), .status)
        await read.identity.signOut()
        let other = try runtime(wire, journal, time: sessionTime + 15)
        await wire.setLoginAccount(String(repeating: "b", count: 64))
        await other.identity.signIn()
        await wire.replyToPhotoStatus(noPhotoJob)
        let unavailable = try await other.service.resume(id) { _ in XCTFail("Old ready receipt requires a query"); return nil }
        XCTAssertEqual(unavailable.note, "unavailable")
        XCTAssertEqual(unavailable.message, LiteRecognitionAccountMismatch.message)
        XCTAssertTrue(unavailable.requiresManualStatusCheck)
        XCTAssertEqual(unavailable.requestDigest, ready.requestDigest)
        XCTAssertEqual(unavailable.operation, ready.operation)
        XCTAssertNil(unavailable.expectedAccount)
        await other.identity.signOut()
        let original = try runtime(wire, journal, time: sessionTime + 25)
        await wire.setLoginAccount(sessionHash)
        await wire.useSavedStatusAgain()
        await original.identity.signIn()
        let restored = try await original.service.resume(id, statusOnly: true) { _ in XCTFail(); return nil }
        XCTAssertEqual(restored.next, "run")
        XCTAssertEqual(restored.dispatchAccountSHA256, sessionHash)
        XCTAssertNil(restored.accountSHA256)
        let before = await wire.counts()
        XCTAssertEqual(before["service/prepare"], 1)
        XCTAssertNil(before["service/run"])
        let done = try await original.service.resume(id) { _ in image }
        XCTAssertEqual(done.note, "confirmed")
        XCTAssertEqual(done.operation, ready.operation)
        let after = await wire.counts()
        XCTAssertEqual(after["service/run"], 1)
        XCTAssertEqual(after["service/prepare"], 1)
    }

    func testWrongAccountForegroundDoesNotPollOrChangeCapture() async throws {
        let path = captureFiles(); defer { try? FileManager.default.removeItem(at: path) }
        let wire = try SessionWire(), journal = SessionJournal(), files = LiteCaptureDraftStore(directory: path)
        let draft = try await captureFixture(wire, in: files)
        let first = try runtime(wire, journal, captures: files)
        await first.identity.signIn()
        await wire.loseRun()
        let original = try await first.recognizeSaved(recordID: draft.id, jpeg: draft.jpeg)
        XCTAssertEqual(original.note, "unavailable")
        await first.identity.signOut()
        await wire.setLoginAccount(String(repeating: "b", count: 64))
        let other = try runtime(wire, journal, time: sessionTime + 10, captures: files)
        await other.identity.signIn()
        let vm = LiteMeasureVM(native: other)
        let store = LiteStore(fileURL: path.appendingPathComponent("index.json"))
        await vm.restoreDraft(draft.id, in: store)
        let before = await wire.counts(), snapshot = await journal.snapshot()
        for _ in 0..<2 { await vm.resumePendingRecognition() }
        XCTAssertEqual(vm.note, LiteRecognitionAccountMismatch.message)
        await vm.recognizeNative(fromButton: true)
        XCTAssertEqual(vm.note, LiteRecognitionAccountMismatch.message)
        XCTAssertFalse(vm.busy)
        XCTAssertEqual(vm.draft, draft)
        XCTAssertEqual(vm.serviceResult, original)
        let counts = await wire.counts(), retained = await journal.snapshot()
        XCTAssertEqual(counts, before)
        XCTAssertEqual(retained, snapshot)
        var forged = original
        forged.dispatchAccountSHA256 = String(repeating: "b", count: 64)
        XCTAssertThrowsError(try forged.validate())
        forged.dispatchAccountSHA256 = "invalid"
        XCTAssertThrowsError(try forged.validate())
    }

    func testInterruptedPrepareCannotSendPhotoAfterAccountSwitch() async throws {
        let wire = try SessionWire(), journal = SessionJournal()
        let id = await wire.capture(), image = await wire.image()
        let first = try runtime(wire, journal)
        await first.identity.signIn()
        await wire.losePrepareBeforeReady()
        _ = try await first.service.enqueue(captureID: id, jpeg: image)
        let uncertain = try await first.service.resume(id) { _ in XCTFail("prepare only"); return nil }
        XCTAssertEqual(uncertain.next, "status")
        let relaunch = try runtime(wire, journal, time: sessionTime + 6)
        let ready = try await relaunch.service.resume(id, statusOnly: true) { _ in XCTFail("read only"); return nil }
        XCTAssertEqual(ready.next, "run")
        XCTAssertNil(ready.accountSHA256, "Status is not the original prepare receipt")
        await relaunch.identity.signOut()
        let other = try runtime(wire, journal, time: sessionTime + 15)
        let changed = String(repeating: "b", count: 64)
        await wire.setLoginAccount(changed)
        await other.identity.signIn()
        let context = try await other.identity.savedResearchContext()
        XCTAssertEqual(context.account, changed)
        let originalBytes = await journal.snapshot(), originalCalls = await wire.counts()
        do {
            _ = try await other.service.resume(id) { _ in XCTFail("Another account should not read the JPEG"); return image }
            XCTFail("The other account must be refused locally")
        } catch is LiteRecognitionAccountMismatch {}
        let retainedBytes = await journal.snapshot(), retainedCalls = await wire.counts()
        XCTAssertEqual(retainedBytes, originalBytes)
        XCTAssertEqual(retainedCalls, originalCalls)
        let moved = await wire.counts()
        XCTAssertNil(moved["service/run"], "The other account must not dispatch the image")
        let unchanged = try await other.service.stored(id)
        XCTAssertEqual(unchanged.next, "run")
        await other.identity.signOut()
        let original = try runtime(wire, journal, time: sessionTime + 30)
        await wire.setLoginAccount(sessionHash)
        await original.identity.signIn()
        let done = try await original.service.resume(id) { _ in image }
        XCTAssertEqual(done.note, "confirmed")
        XCTAssertEqual(done.operation, uncertain.operation)
        let final = await wire.counts()
        XCTAssertEqual(final["service/prepare"], 1)
        XCTAssertEqual(final["service/status"], 1)
        XCTAssertEqual(final["service/run"], 1)
    }

    func testInterruptedPrepareCannotQueryWithAnotherAccount() async throws {
        let wire = try SessionWire(), journal = SessionJournal()
        let id = await wire.capture(), image = await wire.image()
        let first = try runtime(wire, journal)
        await first.identity.signIn()
        await wire.losePrepareBeforeReady()
        _ = try await first.service.enqueue(captureID: id, jpeg: image)
        let uncertain = try await first.service.resume(id) { _ in XCTFail("prepare only"); return nil }
        XCTAssertEqual(uncertain.next, "status")
        await first.identity.signOut()
        let other = try runtime(wire, journal, time: sessionTime + 10)
        let changed = String(repeating: "b", count: 64)
        await wire.setLoginAccount(changed)
        await other.identity.signIn()
        let context = try await other.identity.savedResearchContext()
        XCTAssertEqual(context.account, changed)
        let originalBytes = await journal.snapshot(), originalCalls = await wire.counts()
        do {
            _ = try await other.service.resume(id, statusOnly: true) { _ in XCTFail("read only"); return nil }
            XCTFail("The other account must be refused locally")
        } catch is LiteRecognitionAccountMismatch {}
        let retainedBytes = await journal.snapshot(), retainedCalls = await wire.counts()
        XCTAssertEqual(retainedBytes, originalBytes)
        XCTAssertEqual(retainedCalls, originalCalls)
        let blocked = try await other.service.stored(id)
        XCTAssertEqual(blocked.next, "status")
        let counts = await wire.counts()
        XCTAssertNil(counts["service/status"])
        XCTAssertNil(counts["service/run"])
    }


    func testOtherAccountCannotReplayPreparedRecognitionOnSameInstallation() async throws {
        let wire = try SessionWire(), journal = SessionJournal()
        let first = try runtime(wire, journal)
        let id = await wire.capture(), image = await wire.image()
        await first.identity.signIn()
        await wire.loseRun()
        _ = try await first.service.enqueue(captureID: id, jpeg: image)
        let waiting = try await first.service.resume(id) { _ in image }
        XCTAssertEqual(waiting.accountSHA256, sessionHash)
        await first.identity.signOut()
        let second = try runtime(wire, journal, time: sessionTime + 10)
        await wire.setLoginAccount(String(repeating: "b", count: 64))
        await second.identity.signIn()
        let account = try await second.identity.savedResearchContext()
        XCTAssertEqual(account.account, String(repeating: "b", count: 64))
        let originalBytes = await journal.snapshot(), originalCalls = await wire.counts()
        do {
            _ = try await second.service.resume(id) { _ in XCTFail("Wrong account read the photo"); return nil }
            XCTFail("The other account must be refused locally")
        } catch is LiteRecognitionAccountMismatch {}
        let retainedBytes = await journal.snapshot(), retainedCalls = await wire.counts()
        XCTAssertEqual(retainedBytes, originalBytes)
        XCTAssertEqual(retainedCalls, originalCalls)
        let blocked = try await second.service.stored(id)
        XCTAssertEqual(blocked.accountSHA256, sessionHash)
        let calls = await wire.counts()
        XCTAssertNil(calls["service/status"])
        await second.identity.signOut()
        let original = try runtime(wire, journal, time: sessionTime + 20)
        await wire.setLoginAccount(sessionHash)
        await original.identity.signIn()
        let done = try await original.service.resume(id) { _ in XCTFail("Status must not rerun"); return nil }
        XCTAssertEqual(done.note, "confirmed")
        XCTAssertEqual(done.accountSHA256, sessionHash)
        let final = await wire.counts()
        XCTAssertEqual(final["service/status"], 1)
        XCTAssertEqual(final["service/prepare"], 1)
        XCTAssertEqual(final["service/run"], 1)
    }

    func testSavedRecognitionCannotReuseRecordIDWithDifferentJPEG() async throws {
        let wire = try SessionWire(), journal = SessionJournal(), r = try runtime(wire, journal)
        let image = await wire.image(), id = "00000000-0000-0000-0000-000000000001"
        await r.identity.signIn(); _ = try await r.recognizeSaved(recordID: id, jpeg: image)
        let before = await journal.snapshot(), requests = await wire.counts()
        do { _ = try await r.recognizeSaved(recordID: id, jpeg: image + Data([0])); XCTFail() } catch { }
        let after = await journal.snapshot(), requestsAfter = await wire.counts()
        XCTAssertEqual(before, after); XCTAssertEqual(requests, requestsAfter)
    }

    func testMissingJournalIsOptionalButCorruptionStopsWithoutNewOperation() async throws {
        let wire = try SessionWire(), journal = SessionJournal(), r = try runtime(wire, journal)
        let id = await wire.capture(), image = await wire.image()
        let missing = try await r.service.storedIfPresent(id); XCTAssertNil(missing)
        _ = try await r.service.enqueue(captureID: id, jpeg: image); try await journal.corruptRecognition()
        let before = await journal.snapshot()
        do { _ = try await r.service.storedIfPresent(id); XCTFail() } catch { }
        do { _ = try await r.recognizeSaved(recordID: "00000000-0000-0000-0000-000000000001", jpeg: image); XCTFail() } catch { }
        let after = await journal.snapshot(), counts = await wire.counts()
        XCTAssertEqual(before, after); XCTAssertEqual(counts, ["registration": 0])
    }

    func testProtectedFileJournalReopensAllPurposesWithoutNetworkOrDuplicatePurchase() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let wire = try SessionWire(), kit = SessionStoreKit()
        let first = try runtime(wire, LiteServiceFileJournal(directory: dir), storeKit: kit)
        let image = await wire.image(), id = "00000000-0000-0000-0000-000000000001"
        await first.identity.signIn(); await first.purchases.purchaseDisplayedTestOffer()
        let done = try await first.recognizeSaved(recordID: id, jpeg: image), before = await wire.counts()
        let reopened = try runtime(wire, LiteServiceFileJournal(directory: dir), storeKit: kit)
        let saved = try await reopened.service.storedIfPresent(LiteNativeSession.captureID(recordID: id))
        XCTAssertEqual(saved, done); let noReadHTTP = await wire.counts(); XCTAssertEqual(before, noReadHTTP)
        await reopened.purchases.reconcile(); XCTAssertEqual(kit.buys, 1); XCTAssertEqual(kit.finishes, 1)
        let files = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.isExcludedFromBackupKey])
        XCTAssertGreaterThanOrEqual(files.filter { $0.pathExtension == "json" }.count, 3)
        for file in files { XCTAssertEqual(try file.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true) }
    }

    func testInvalidSavedRecordIdentifierCannotCreateAnOperation() async throws {
        let wire = try SessionWire(), journal = SessionJournal(), r = try runtime(wire, journal), image = await wire.image()
        do { _ = try await r.recognizeSaved(recordID: "not-a-record", jpeg: image); XCTFail() } catch { }
        let counts = await wire.counts(), rows = await journal.snapshot()
        XCTAssertEqual(counts, ["registration": 0]); XCTAssertTrue(rows.isEmpty)
    }
}


extension LiteNativeSessionTests {
    /// As in the candidate root, SwiftUI retains the measurement tab while the
    /// service session changes from nil to ready. Observe recovery on disk.
    func testMountedMeasurementAttachesLateSessionAndRecoversCommittedDraft() async throws {
        final class Entry: ObservableObject { @Published var session: LiteNativeSession? }
        struct Screen: View {
            @ObservedObject var entry: Entry
            let store: LiteStore
            let mounted: XCTestExpectation
            var body: some View {
                LiteMeasureView(store: store, nativeSession: entry.session)
                    .onAppear { mounted.fulfill() }
            }
        }
        let path = captureFiles(); defer { try? FileManager.default.removeItem(at: path) }
        let files = LiteCaptureDraftStore(directory: path), wire = try SessionWire()
        let session = try runtime(wire, SessionJournal(), captures: files)
        let draft = try await captureFixture(wire, in: files)
        let store = LiteStore(fileURL: path.appendingPathComponent("index.json"))
        let original = LiteMeasureVM(native: session)
        await original.restoreDraft(draft.id, in: store)
        await original.applyManual([[[5,5],[5,55],[55,55],[55,5]]], correctionIoU: 0.7)
        let record = try XCTUnwrap(original.saveCapture(in: store, selectedWoundID: "",
            location: .init(side: "right", site: "heel")))
        defer { store.images.delete(record.imageName); if let d = record.depthName { store.images.delete(d) } }
        let committed = Set([record.id]), entry = Entry()
        let mounted = expectation(description: "Measurement mounted before the session is ready")
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 430, height: 932))
        let host = UIHostingController(rootView: Screen(entry: entry, store: store, mounted: mounted))
        window.rootViewController = host; window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        await fulfillment(of: [mounted], timeout: 5)
        let before = try await files.inventory(saved: committed, retired: []).needsFinalization
        XCTAssertEqual(before, [record.id])
        entry.session = session
        var pending = before
        for _ in 0..<50 {
            pending = try await files.inventory(saved: committed, retired: []).needsFinalization
            if pending.isEmpty { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertTrue(pending.isEmpty, "The already-mounted tab must resume its original draft after setup")
        XCTAssertEqual(store.images.rawBytes(record.imageName), draft.jpeg)
        XCTAssertEqual(store.records.map(\.id), [record.id])
        let counts = await wire.counts()
        XCTAssertEqual(counts, ["registration":0])
    }

    private func captureDepth() -> DepthCapture {
        DepthCapture(map: Array(repeating: 0.3, count: 64), width: 8, height: 8,
            fx: 50, fy: 50, cx: 32, cy: 32, refWidth: 64, refHeight: 64,
            accuracy: "absolute", filtered: false, rgbWidth: 64, rgbHeight: 64, sourceExifOrientation: 1)
    }
    func testOutlineOnlyArchiveReadsLegacyAndRetainsNumericKeysForDowngrades() throws {
        struct Legacy: Codable {
            let id, dateISO: String
            let surfaceCm2, projectedCm2: Double
            let quality, imageName, source: String
        }
        let legacy = Legacy(id: "old", dateISO: "2026-01-01T00:00:00Z", surfaceCm2: 5.25,
                            projectedCm2: 4, quality: "ok", imageName: "old.jpg", source: "manual")
        let encoder = JSONEncoder(), decoder = JSONDecoder()
        let old = try decoder.decode(LiteRecord.self, from: encoder.encode(legacy))
        XCTAssertEqual(old.surfaceCm2, 5.25)
        XCTAssertEqual(old.projectedCm2, 4)
        XCTAssertEqual(old.areaSeries, .legacy)
        var row = old
        row.id = "new"; row.quality = LiteRecord.outlineOnlyQuality
        row.surfaceCm2 = nil; row.projectedCm2 = nil
        let combined = try encoder.encode([old, row])
        let prior = try decoder.decode([Legacy].self, from: combined)
        XCTAssertEqual(prior.map(\.surfaceCm2), [5.25, -1])
        XCTAssertEqual(prior.map(\.projectedCm2), [4, -1])
        let upgraded = try decoder.decode([LiteRecord].self, from: encoder.encode(prior))
        XCTAssertEqual(upgraded[0].surfaceCm2, 5.25)
        XCTAssertTrue(upgraded[1].isOutlineOnly)
        XCTAssertNil(upgraded[1].surfaceCm2); XCTAssertNil(upgraded[1].projectedCm2)
        XCTAssertNil(upgraded[1].areaSeries)
        var invalid = try XCTUnwrap(try JSONSerialization.jsonObject(with: encoder.encode(legacy)) as? [String: Any])
        invalid.removeValue(forKey: "surfaceCm2")
        XCTAssertThrowsError(try decoder.decode(LiteRecord.self, from: JSONSerialization.data(withJSONObject: invalid)))
        invalid["surfaceCm2"] = NSNull()
        XCTAssertThrowsError(try decoder.decode(LiteRecord.self, from: JSONSerialization.data(withJSONObject: invalid)))
    }

    func testOutlineOnlySaveRequiresExplicitChoiceRetainsCaptureAndSkipsUploadAndTrend() async throws {
        let path = captureFiles(); defer { try? FileManager.default.removeItem(at: path) }
        let files = LiteCaptureDraftStore(directory: path), wire = try SessionWire()
        let session = try runtime(wire, SessionJournal(), captures: files)
        let vm = LiteMeasureVM(native: session, captureParticipation: { nil })
        let photoBytes = await wire.image(), photo = try XCTUnwrap(UIImage(data: photoBytes))
        let index = path.appendingPathComponent("index.json")
        let store = LiteStore(fileURL: index)
        defer {
            for row in store.records {
                store.images.delete(row.imageName)
                if let sidecar = row.depthName { store.images.delete(sidecar) }
            }
        }
        let location = LiteWoundLocation(side: "right", site: "heel")
        var depth = captureDepth()
        depth.map = Array(repeating: 0, count: 64)
        _ = await vm.ingest(photo, depth: depth)
        XCTAssertFalse(vm.canSaveOutlineOnly)
        let contour = [[[5,5],[5,55],[55,55],[55,5]]]
        await vm.applyManual(contour, correctionIoU: 0.7)
        let draft = try XCTUnwrap(vm.draft)
        XCTAssertTrue(vm.canSaveOutlineOnly)
        XCTAssertNil(vm.saveCapture(in: store, selectedWoundID: "", location: location))
        XCTAssertTrue(store.records.isEmpty)
        let committed = try XCTUnwrap(vm.saveCapture(in: store, selectedWoundID: "", location: location, outlineOnly: true))
        XCTAssertEqual(committed.id, draft.id)
        XCTAssertEqual(vm.finishSavedCapture(in: store), draft.id)
        await vm.markDraftSaved(draft, in: store)
        let reload = LiteStore(fileURL: index)
        let row = try XCTUnwrap(reload.records.first)
        XCTAssertEqual(reload.records.count, 1)
        XCTAssertEqual(reload.images.rawBytes(row.imageName), draft.jpeg)
        XCTAssertEqual(reload.images.rawBytes(try XCTUnwrap(row.depthName)), draft.encodedDepth)
        let outline = try XCTUnwrap(row.polysJson?.data(using: .utf8))
        XCTAssertEqual(try JSONDecoder().decode([[[Int]]].self, from: outline), contour)
        XCTAssertTrue(row.isOutlineOnly)
        XCTAssertNil(row.surfaceCm2); XCTAssertNil(row.projectedCm2); XCTAssertNil(row.measurementContext)
        XCTAssertNil(row.volumeMl); XCTAssertNil(row.maxDepthMm); XCTAssertNil(row.areaSeries)
        XCTAssertNil(row.cloudSync); XCTAssertNil(row.researchCapture)
        XCTAssertEqual(row.source, "manual"); XCTAssertNil(row.manuallyConfirmed)
        XCTAssertNil(try row.revisionJSON(width: 64, height: 64))
        var ref = row
        ref.manuallyConfirmed = true
        XCTAssertNil(try ref.revisionJSON(width: 64, height: 64))
        XCTAssertTrue(reload.duePendingRevisionIDs.isEmpty)
        await reload.syncRevision(recordID: row.id, consent: { true }, send: { _,_ in XCTFail("local only") })
        let counts = await wire.counts()
        XCTAssertEqual(counts, ["registration":0])
        XCTAssertNil(LitePDFReport.areaSeries(row, polygons: contour))
        let en = LitePDFReport.areaLines(row, image: photo, locale: Locale(identifier: "en_US")).joined()
        XCTAssertTrue(en.contains("Area unavailable")); XCTAssertFalse(en.contains("cm²"))
        let zh = LitePDFReport.areaLines(row, image: photo).joined()
        XCTAssertTrue(zh.contains("未提供面積")); XCTAssertFalse(zh.contains("cm²"))
        var first = row
        first.id = "first"; first.quality = "ok"; first.contourOrigin = .manual
        first.surfaceCm2 = 10; first.projectedCm2 = 9
        first.dateISO = "2026-01-01T00:00:00Z"
        var middle = row; middle.dateISO = "2026-01-02T00:00:00Z"
        var last = first; last.id = "last"; last.dateISO = "2026-01-03T00:00:00Z"
        let rows = [first, middle, last]
        XCTAssertNotNil(LiteGrouping.changePercent(last, in: [first, last]))
        XCTAssertNil(LiteGrouping.changePercent(last, in: rows))
        let points = LiteWoundTrend.points(woundID: try XCTUnwrap(first.woundID), records: rows)
        XCTAssertEqual(points.map(\.id), ["first", "last"])
        XCTAssertNotEqual(points.first?.lineGroup, points.last?.lineGroup)
    }

    func testLateSessionPreservesOfflineEditsAndAppliesToTheNextCapture() async throws {
        let path = captureFiles(); defer { try? FileManager.default.removeItem(at: path) }
        let files = LiteCaptureDraftStore(directory: path), wire = try SessionWire()
        let session = try runtime(wire, SessionJournal(), captures: files)
        let vm = LiteMeasureVM(captureParticipation: { nil })
        let store = LiteStore(fileURL: path.appendingPathComponent("index.json"))
        let photoBytes = await wire.image(), photo = try XCTUnwrap(UIImage(data: photoBytes))
        _ = await vm.ingest(photo, depth: captureDepth())
        let jpeg = try XCTUnwrap(vm.captureJPEG)
        vm.attachNativeSession(session)
        XCTAssertFalse(vm.usesServiceDraft)
        let contour = [[[5,5],[5,55],[55,55],[55,5]]]
        await vm.applyManual(contour, correctionIoU: 0.7)
        XCTAssertEqual(vm.polys, contour)
        XCTAssertFalse(vm.canSaveOutlineOnly)
        XCTAssertNil(vm.saveCapture(in: store, selectedWoundID: "",
            location: .init(side: "right", site: "heel"), outlineOnly: true))
        let saved = try XCTUnwrap(vm.saveCapture(in: store, selectedWoundID: "",
            location: .init(side: "right", site: "heel")))
        defer { store.images.delete(saved.imageName); if let d = saved.depthName { store.images.delete(d) } }
        XCTAssertEqual(store.images.rawBytes(saved.imageName), jpeg)
        XCTAssertNil(saved.cloudSync); XCTAssertNil(saved.researchCapture)
        XCTAssertEqual(vm.finishSavedCapture(in: store), saved.id)
        _ = await vm.ingest(photo, depth: captureDepth())
        let next = try XCTUnwrap(vm.draft)
        XCTAssertTrue(vm.usesServiceDraft); XCTAssertNil(next.researchPin)
        XCTAssertEqual(next.jpeg, jpeg)
        XCTAssertEqual(store.records.map(\.id), [saved.id])
        let counts = await wire.counts()
        XCTAssertEqual(counts, ["registration":0])
    }

    func testChooseServiceContourLocallyPersistThroughRestartAndExportOnlyChosenTarget() async throws {
        let path = captureFiles(); defer { try? FileManager.default.removeItem(at: path) }
        let contours = [[[4,4],[4,26],[26,26],[26,4]], [[30,30],[30,54],[54,54],[54,30]]]
        let files = LiteCaptureDraftStore(directory: path), wire = try SessionWire(contours: contours)
        let session = try runtime(wire, SessionJournal(), captures: files); await session.identity.signIn()
        let store = LiteStore(fileURL: path.appendingPathComponent("index.json"))
        defer { for row in store.records {
            store.images.delete(row.imageName); if let d = row.depthName { store.images.delete(d) }
        } }
        let draft = try await captureFixture(wire, in: files)
        let vm = LiteMeasureVM(native: session)
        await vm.restoreDraft(draft.id, in: store); await vm.recognizeNative()
        let targets = try XCTUnwrap(vm.availableTargets), receipt = try XCTUnwrap(vm.serviceResult)
        let counts = await wire.counts()
        XCTAssertEqual(counts["service/run"], 1); XCTAssertEqual(targets.polygons, contours)
        XCTAssertTrue(vm.polys.isEmpty); XCTAssertNil(vm.estimate)
        XCTAssertLessThan(targets.relativeCenter(0).x, targets.relativeCenter(1).x)
        vm.presentedTargets = targets; vm.presentedTargets = nil
        XCTAssertEqual(vm.availableTargets, targets); XCTAssertTrue(vm.polys.isEmpty)
        await vm.confirmNativeTarget(0, from: targets)
        let switched = try XCTUnwrap(vm.availableTargets)
        XCTAssertEqual(vm.polys, [contours[0]]); XCTAssertNotEqual(switched.revision, targets.revision)
        await vm.confirmNativeTarget(1, from: targets)
        XCTAssertEqual(vm.polys, [contours[0]])
        await vm.confirmNativeTarget(1, from: switched)
        let reopened = LiteMeasureVM(native: session)
        await reopened.restoreDraft(draft.id, in: store)
        XCTAssertEqual(reopened.polys, [contours[1]]); XCTAssertEqual(reopened.serviceResult, receipt)
        let afterSwitch = await wire.counts(); XCTAssertEqual(afterSwitch, counts)
        let permit = try await session.woundPermit(id: LiteWoundRoster.newID(for: draft.id), owner: nil)
        let row = try XCTUnwrap(reopened.saveCapture(in: store, selectedWoundID: "",
            location: .init(side: "right", site: "heel"), permit: permit))
        let photo = try XCTUnwrap(UIImage(data: draft.jpeg))
        XCTAssertEqual(LitePDFReport.polygons(row, image: photo), [contours[1]])
        let group = try XCTUnwrap(store.wounds.first { $0.id == row.woundID })
        let selection = try LiteTimelineSelection(group: group, records: store.records)
        let share = try LiteTimelinePDF.export(selection, photos: true, image: { _ in photo },
                                               directory: path.appendingPathComponent("share"))
        XCTAssertEqual(PDFDocument(url: share.url)?.pageCount, 1)
        let pdf = XCTAttachment(contentsOfFile: share.url); pdf.name = "selected-target-timeline"
        pdf.lifetime = .keepAlways; add(pdf)
        let finalCounts = await wire.counts()
        XCTAssertEqual(finalCounts["service/run"], 1); XCTAssertEqual(finalCounts["service/prepare"], 1)
    }

    func testMultipleServiceTargetsPreserveManualUntilExplicitReplacementAndRejectOtherCapture() async throws {
        let path = captureFiles(); defer { try? FileManager.default.removeItem(at: path) }
        let contours = [[[4,4],[4,26],[26,26],[26,4]], [[30,30],[30,54],[54,54],[54,30]]]
        let files = LiteCaptureDraftStore(directory: path), wire = try SessionWire(contours: contours)
        let session = try runtime(wire, SessionJournal(), captures: files); await session.identity.signIn()
        let store = LiteStore(fileURL: path.appendingPathComponent("index.json")), vm = LiteMeasureVM(native: session)
        let draft = try await captureFixture(wire, in: files)
        await vm.restoreDraft(draft.id, in: store)
        let manual = [[[5,5],[5,55],[55,55],[55,5]]]
        await vm.applyManual(manual, correctionIoU: 0.7); await vm.recognizeNative()
        XCTAssertEqual(vm.polys, manual); XCTAssertNil(vm.availableTargets)
        await vm.replaceWithNativeResult()
        let offer = try XCTUnwrap(vm.presentedTargets)
        vm.presentedTargets = nil
        XCTAssertEqual(vm.polys, manual); XCTAssertTrue(vm.hasManualContour)
        let second = try await files.create(jpeg: draft.jpeg, depth: draft.depth(), id: UUID(), now: Date())
        await vm.restoreDraft(second.id, in: store); await vm.confirmNativeTarget(0, from: offer)
        XCTAssertTrue(vm.polys.isEmpty); XCTAssertEqual(vm.draft?.id, second.id)
        await vm.restoreDraft(draft.id, in: store)
        XCTAssertEqual(vm.polys, manual)
        await vm.replaceWithNativeResult()
        await vm.confirmNativeTarget(0, from: try XCTUnwrap(vm.presentedTargets))
        XCTAssertEqual(vm.polys, [contours[0]]); XCTAssertFalse(vm.hasManualContour)
        let counts = await wire.counts(); XCTAssertEqual(counts["service/run"], 1)
    }

    func testDrawingInsteadOfSuggestedTargetsKeepsThePhotoAndOperation() async throws {
        let path = captureFiles(); defer { try? FileManager.default.removeItem(at: path) }
        let shapes = [[[4,4],[4,26],[26,26]], [[30,30],[30,54],[54,54]]]
        let files = LiteCaptureDraftStore(directory: path), wire = try SessionWire(contours: shapes)
        let session = try runtime(wire, SessionJournal(), captures: files)
        await session.identity.signIn()
        let store = LiteStore(fileURL: path.appendingPathComponent("index.json"))
        let draft = try await captureFixture(wire, in: files)
        let vm = LiteMeasureVM(native: session)
        await vm.restoreDraft(draft.id, in: store)
        await vm.recognizeNative()
        let first = try XCTUnwrap(vm.availableTargets), receipt = try XCTUnwrap(vm.serviceResult)
        let requests = await wire.counts()
        XCTAssertEqual(requests["service/run"], 1)
        await vm.confirmNativeTarget(0, from: first)
        let offered = try XCTUnwrap(vm.availableTargets), chosen = try await files.load(draft.id)
        XCTAssertEqual(chosen.polygons, [shapes[0]])

        vm.beginManualEditing(insteadOf: first)
        XCTAssertNil(vm.manualEditor, "A stale presentation cannot open the canvas")
        vm.beginManualEditing(insteadOf: offered)
        XCTAssertTrue(try XCTUnwrap(vm.manualEditor).polygons.isEmpty)
        vm.manualEditor = nil
        let afterCancel = try await files.load(draft.id)
        XCTAssertEqual(afterCancel, chosen)

        vm.beginManualEditing(insteadOf: offered)
        let editor = try XCTUnwrap(vm.manualEditor)
        let drawing = [[[9,9],[12,50],[58,51],[53,10]]]
        let saved = await vm.applyManual(drawing, correctionIoU: 0, editor: editor)
        XCTAssertTrue(saved)
        vm.manualEditor = nil
        let edited = try await files.load(draft.id)
        XCTAssertEqual(edited.jpeg, draft.jpeg); XCTAssertEqual(edited.encodedDepth, draft.encodedDepth)
        XCTAssertTrue(edited.manuallyEdited); XCTAssertEqual(edited.polygons, drawing)
        let reopened = LiteMeasureVM(native: session)
        await reopened.restoreDraft(draft.id, in: store)
        XCTAssertEqual(reopened.polys, drawing); XCTAssertEqual(reopened.serviceResult, receipt)
        await reopened.replaceWithNativeResult()
        let retry = try XCTUnwrap(reopened.presentedTargets)
        reopened.presentedTargets = nil
        reopened.beginManualEditing(insteadOf: retry)
        XCTAssertEqual(try XCTUnwrap(reopened.manualEditor).polygons, drawing)
        reopened.manualEditor = nil
        let other = try await files.create(jpeg: draft.jpeg, depth: draft.depth(), id: UUID(), now: Date())
        await reopened.restoreDraft(other.id, in: store)
        reopened.beginManualEditing(insteadOf: retry)
        XCTAssertNil(reopened.manualEditor)
        let finalRequests = await wire.counts()
        XCTAssertEqual(finalRequests, requests)
    }

    func testTargetSelectionReadsBackLostWriteAndRefusesConcurrentDraftEdit() async throws {
        let path = captureFiles(); defer { try? FileManager.default.removeItem(at: path) }
        let contours = [[[4,4],[4,26],[26,26],[26,4]], [[30,30],[30,54],[54,54],[54,30]]]
        let healthy = LiteCaptureDraftStore(directory: path), wire = try SessionWire(contours: contours)
        let original = try await captureFixture(wire, in: healthy)
        let uncertain = LiteCaptureDraftStore(directory: path, write: { data, file in
            try HealthDataFiles.write(data, to: file)
            throw LiteServiceFailure.conflict
        })
        let session = try runtime(wire, SessionJournal(), captures: uncertain); await session.identity.signIn()
        let store = LiteStore(fileURL: path.appendingPathComponent("index.json")), vm = LiteMeasureVM(native: session)
        await vm.restoreDraft(original.id, in: store); await vm.recognizeNative()
        let first = try XCTUnwrap(vm.availableTargets)
        await vm.confirmNativeTarget(0, from: first)
        XCTAssertEqual(vm.polys, [contours[0]])
        XCTAssertFalse(vm.draftNeedsReload)
        let saved = try await healthy.load(original.id)
        XCTAssertEqual(saved, vm.draft)
        let offer = try XCTUnwrap(vm.availableTargets)
        var edit = saved; edit.manuallyEdited = true; edit.source = "manual"
        edit.polygons = [[[5,5],[5,55],[55,55],[55,5]]]
        let authoritative = try await healthy.update(edit, previous: saved)
        await vm.confirmNativeTarget(1, from: offer)
        XCTAssertTrue(vm.draftNeedsReload); XCTAssertNil(vm.estimate); XCTAssertNil(vm.availableTargets)
        await vm.restoreDraft(original.id, in: store)
        XCTAssertEqual(vm.polys, authoritative.polygons); XCTAssertTrue(vm.hasManualContour)
        let counts = await wire.counts(); XCTAssertEqual(counts["service/run"], 1)
    }

    func testPersonalRecognitionWithoutResearchKeepsTwoSeparateLocalTimelines() async throws {
        let path = captureFiles(); defer { try? FileManager.default.removeItem(at: path) }
        let files = LiteCaptureDraftStore(directory: path), wire = try SessionWire()
        let session = try runtime(wire, SessionJournal(), captures: files)
        await session.identity.signIn()
        let vm = LiteMeasureVM(native: session, captureParticipation: { nil })
        let store = LiteStore(fileURL: path.appendingPathComponent("index.json"))
        defer { for row in store.records {
            store.images.delete(row.imageName); if let d = row.depthName { store.images.delete(d) }
        } }
        let firstDraft = try await captureFixture(wire, in: files)
        await vm.restoreDraft(firstDraft.id, in: store)
        await vm.recognizeNative()
        XCTAssertEqual(vm.serviceResult?.note, "confirmed")
        let firstPermit = try await session.woundPermit(id: LiteWoundRoster.newID(for: firstDraft.id), owner: nil)
        let first = try XCTUnwrap(vm.saveCapture(in: store, selectedWoundID: "",
            location: .init(side: "right", site: "heel"), permit: firstPermit))
        XCTAssertEqual(vm.finishSavedCapture(in: store), first.id)
        _ = await vm.ingest(try XCTUnwrap(UIImage(data: firstDraft.jpeg)), depth: captureDepth())
        let secondDraft = try XCTUnwrap(vm.draft)
        await vm.applyManual([[[5,5],[5,55],[55,55],[55,5]]], correctionIoU: 0.7)
        let secondPermit = try await session.woundPermit(id: LiteWoundRoster.newID(for: secondDraft.id), owner: nil)
        let second = try XCTUnwrap(vm.saveCapture(in: store, selectedWoundID: "",
            location: .init(side: "left", site: "palm"), permit: secondPermit))
        XCTAssertNotEqual(first.woundID, second.woundID)
        let counts = await wire.counts()
        let group = try XCTUnwrap(store.wounds.first { $0.id == first.woundID })
        let selection = try LiteTimelineSelection(group: group, records: store.records)
        let pdf = try LiteTimelinePDF.export(selection, photos: true, image: { row in
            XCTAssertEqual(row.id, first.id)
            return store.images.rawBytes(row.imageName).flatMap { UIImage(data: $0) }
        }, directory: path.appendingPathComponent("share"))
        defer { pdf.remove() }
        let text = try XCTUnwrap(PDFDocument(url: pdf.url)?.string)
        XCTAssertTrue(text.contains("足跟")); XCTAssertFalse(text.contains("手掌"))
        XCTAssertEqual(selection.rows.map(\.id), [first.id])
        XCTAssertTrue(store.records.allSatisfy { $0.researchCapture == nil && $0.cloudSync == nil })
        XCTAssertEqual(counts["service/run"], 1); XCTAssertEqual(counts["service/prepare"], 1)
        XCTAssertFalse(counts.keys.contains { $0.contains("research") || $0 == "segment" })
        let after = await wire.counts()
        XCTAssertEqual(counts, after)
    }
    private func captureFiles() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("capture-test-" + UUID().uuidString)
    }
    private func captureFixture(_ wire: SessionWire, in captures: LiteCaptureDraftStore) async throws -> LiteCaptureDraft {
        try await captures.create(jpeg: wire.image(), depth: captureDepth(),
            id: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!, now: Date(timeIntervalSince1970: 1_800_000_000))
    }
    func testCameraDraftPersistsExactPairBeforeAnyServiceOrResearchTransmission() async throws {
        let path = captureFiles(); defer { try? FileManager.default.removeItem(at: path) }
        let wire = try SessionWire(), files = LiteCaptureDraftStore(directory: path)
        let r = try runtime(wire, SessionJournal(), captures: files)
        let vm = LiteMeasureVM(native: r), image = await wire.image()
        let consent = LitePrefs.researchConsent
        _ = await vm.ingest(try XCTUnwrap(UIImage(data: image)), depth: captureDepth())
        let draft = try XCTUnwrap(vm.draft), reloaded = try await files.load(draft.id)
        XCTAssertEqual(reloaded.jpeg, vm.captureJPEG)
        XCTAssertEqual(try reloaded.depth().map.map(\.bitPattern), captureDepth().map.map(\.bitPattern))
        let counts = await wire.counts(); XCTAssertEqual(counts, ["registration": 0])
        XCTAssertEqual(LitePrefs.researchConsent, consent); XCTAssertNil(vm.cloudBinding)
        let encrypted = try Data(contentsOf: path.appendingPathComponent(draft.id + ".enc"))
        XCTAssertNil(encrypted.range(of: draft.jpeg)); XCTAssertNil(encrypted.range(of: Data("polygons".utf8)))
    }
    func testSyntheticCameraMetadataDoesNotCarryIntoTheLiteCaptureJPEG() async throws {
        // Fixed synthetic 64x64 JPEG, with EXIF Artist and GPS (0.25 N, 0.5 E).
        // ImageIO on iOS 26.2 does not expose this Artist through its property
        // dictionary. Pin independently encoded bytes and check the raw value
        // too, so a reader omission cannot make this privacy test vacuous.
        // SHA-256: b61d2583ae3c83b4054ad0eda6e5373e1f727fc4ce46845938532e21e6346552
        let original = try XCTUnwrap(Data(base64Encoded: """
            /9j/4AAQSkZJRgABAQAAAQABAAD/4QCmRXhpZgAATU0AKgAAAAgAAgE7AAIAAAASAAAAJoglAAQAAAABAAAAOAAAAABTeW50aGV0aWMtUUEtT25seQAABAABAAIAAAACTgAAAAACAAUAAAADAAAAbgADAAIAAAACRQAAAAAEAAUAAAADAAAAhgAAAAAAAAAAAAAAAQAAAA8AAAABAAAAAAAAAAEAAAAAAAAAAQAAAB4AAAABAAAAAAAAAAH/2wBDAAMCAgMCAgMDAwMEAwMEBQgFBQQEBQoHBwYIDAoMDAsKCwsNDhIQDQ4RDgsLEBYQERMUFRUVDA8XGBYUGBIUFRT/2wBDAQMEBAUEBQkFBQkUDQsNFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBT/wAARCABAAEADASIAAhEBAxEB/8QAHwAAAQUBAQEBAQEAAAAAAAAAAAECAwQFBgcICQoL/8QAtRAAAgEDAwIEAwUFBAQAAAF9AQIDAAQRBRIhMUEGE1FhByJxFDKBkaEII0KxwRVS0fAkM2JyggkKFhcYGRolJicoKSo0NTY3ODk6Q0RFRkdISUpTVFVWV1hZWmNkZWZnaGlqc3R1dnd4eXqDhIWGh4iJipKTlJWWl5iZmqKjpKWmp6ipqrKztLW2t7i5usLDxMXGx8jJytLT1NXW19jZ2uHi4+Tl5ufo6erx8vP09fb3+Pn6/8QAHwEAAwEBAQEBAQEBAQAAAAAAAAECAwQFBgcICQoL/8QAtREAAgECBAQDBAcFBAQAAQJ3AAECAxEEBSExBhJBUQdhcRMiMoEIFEKRobHBCSMzUvAVYnLRChYkNOEl8RcYGRomJygpKjU2Nzg5OkNERUZHSElKU1RVVldYWVpjZGVmZ2hpanN0dXZ3eHl6goOEhYaHiImKkpOUlZaXmJmaoqOkpaanqKmqsrO0tba3uLm6wsPExcbHyMnK0tPU1dbX2Nna4uPk5ebn6Onq8vP09fb3+Pn6/9oADAMBAAIRAxEAPwDkqKKK+fP6DCiiigAooooAKKKKACiiigAooooAKKKKACiiigAooooAKKKKACiiigAooooAKKKKACiiigAooooAKKKKAP/Z
            """, options: .ignoreUnknownCharacters))
        func properties(_ bytes: Data) throws -> [CFString: Any] {
            let source = try XCTUnwrap(CGImageSourceCreateWithData(bytes as CFData, nil))
            return try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
        }
        let tags = try properties(original)
        XCTAssertEqual(SHA256.hash(data: original).map { String(format: "%02x", $0) }.joined(),
                       "b61d2583ae3c83b4054ad0eda6e5373e1f727fc4ce46845938532e21e6346552")
        let artistBytes = Data("Synthetic-QA-Only".utf8)
        XCTAssertNotNil(original.range(of: artistBytes))
        let gps = try XCTUnwrap(tags[kCGImagePropertyGPSDictionary] as? [CFString: Any])
        XCTAssertEqual(gps[kCGImagePropertyGPSLatitude] as? Double, 0.25)
        XCTAssertEqual(gps[kCGImagePropertyGPSLongitude] as? Double, 0.5)
        let inputProof = XCTAttachment(data: original, uniformTypeIdentifier: "public.jpeg")
        inputProof.name = "synthetic-lite-tagged-input.jpg"
        inputProof.lifetime = .keepAlways
        add(inputProof)
        let vm = LiteMeasureVM(captureParticipation: { nil })
        _ = await vm.ingest(try XCTUnwrap(UIImage(data: original)), depth: captureDepth())
        let jpeg = try XCTUnwrap(vm.captureJPEG)
        let output = try properties(jpeg)
        XCTAssertNil(output[kCGImagePropertyGPSDictionary])
        XCTAssertNil(jpeg.range(of: artistBytes))
        XCTAssertNil((output[kCGImagePropertyTIFFDictionary] as? [CFString: Any])?[kCGImagePropertyTIFFArtist])
        let attachment = XCTAttachment(data: jpeg, uniformTypeIdentifier: "public.jpeg")
        attachment.name = "synthetic-lite-normalized.jpg"
        attachment.lifetime = .keepAlways
        add(attachment)
        for (name, space) in [("p3", CGColorSpace.displayP3), ("srgb", CGColorSpace.sRGB)] {
            let color = try XCTUnwrap(CGColorSpace(name: space))
            let context = try XCTUnwrap(CGContext(data: nil, width: 64, height: 64, bitsPerComponent: 8,
                bytesPerRow: 0, space: color, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
            context.setFillColor(red: 0.7, green: 0.3, blue: 0.4, alpha: 1)
            context.fill(CGRect(x: 0, y: 0, width: 64, height: 64))
            let input = UIImage(cgImage: try XCTUnwrap(context.makeImage()))
            _ = await vm.ingest(input, depth: captureDepth())
            let sample = try XCTUnwrap(vm.captureJPEG)
            XCTAssertNil(try properties(sample)[kCGImagePropertyGPSDictionary])
            let proof = XCTAttachment(data: sample, uniformTypeIdentifier: "public.jpeg")
            proof.name = "synthetic-lite-" + name + ".jpg"
            proof.lifetime = .keepAlways
            add(proof)
        }
    }
    func testDraftDiskFailureNeverEnqueuesOrTransmitsAndCanRetryLocally() async throws {
        let path = captureFiles(); defer { try? FileManager.default.removeItem(at: path) }
        let wire = try SessionWire(), files = LiteCaptureDraftStore(directory: path, write: { _, _ in throw LiteServiceFailure.conflict })
        let r = try runtime(wire, SessionJournal(), captures: files), vm = LiteMeasureVM(native: r)
        let jpeg = await wire.image()
        _ = await vm.ingest(try XCTUnwrap(UIImage(data: jpeg)), depth: captureDepth())
        XCTAssertNil(vm.draft); XCTAssertNotNil(vm.captureJPEG); XCTAssertNotNil(vm.depth)
        await vm.recognizeNative(); await vm.retryDraftSave()
        let counts = await wire.counts(); XCTAssertEqual(counts, ["registration": 0])
        XCTAssertNil(vm.draft); XCTAssertNotNil(vm.captureJPEG)
    }
    func testCaptureCanReturnToPendingRegistrationWithoutSendingOrPurchasing() async throws {
        let path = captureFiles(); defer { try? FileManager.default.removeItem(at: path) }
        let files = LiteCaptureDraftStore(directory: path)
        let f = try await interruptedRegistration(captures: files)
        let draft = try await captureFixture(f.wire, in: files)
        let store = LiteStore(fileURL: path.appendingPathComponent("index.json"))
        let vm = LiteMeasureVM(native: f.session)
        await vm.restoreDraft(draft.id, in: store)
        let originalRequests = await f.registration.snapshot().0
        await vm.recognizeNative(fromButton: true)
        XCTAssertTrue(vm.showRecognitionAccount)
        if LiteNativeBuild.showsOwnerReview {
            XCTAssertEqual(f.session.registration, .required)
            XCTAssertFalse(vm.note?.contains("續接裝置登記") == true)
        } else {
            XCTAssertEqual(f.session.registration, .pending)
            XCTAssertEqual(vm.note, "請續接裝置登記並登入，完成後會回到這張照片。")
            vm.showRecognitionAccount = false
            await vm.recognitionAccountDismissed()
            XCTAssertEqual(vm.note, "裝置登記仍待續接。照片已存在手機，可先圈選，或點辨識返回個人服務。")
            await vm.resumePendingRecognition()
            await vm.recognizeNative(fromButton: true)
            XCTAssertTrue(vm.showRecognitionAccount)
        }
        let requests = await f.registration.snapshot().0, calls = await f.wire.counts()
        XCTAssertEqual(requests, originalRequests)
        XCTAssertEqual(f.apple.calls + f.kit.buys + f.kit.restores, 0)
        XCTAssertNil(calls["service/prepare"]); XCTAssertNil(calls["service/run"])
        let reloaded = try await files.load(draft.id)
        XCTAssertEqual(reloaded, draft)
    }

    func testUnreadableDeviceRegistrationKeepsTheDraftAndOffersUnlock() async throws {
        let path = captureFiles(); defer { try? FileManager.default.removeItem(at: path) }
        let files = LiteCaptureDraftStore(directory: path), wire = try SessionWire(), apple = SessionApple()
        let session = try LiteNativeSession(origin: origin, transport: wire, identityProvider: apple,
            purchaseProvider: SessionStoreKit(), journal: SessionJournal(), captures: files,
            register: { await wire.register() }, existing: { throw LiteAccountFailure.unavailable })
        let draft = try await captureFixture(wire, in: files)
        let vm = LiteMeasureVM(native: session)
        let store = LiteStore(fileURL: path.appendingPathComponent("index.json"))
        await vm.restoreDraft(draft.id, in: store)
        let before = await wire.counts()
        await vm.recognizeNative(fromButton: true)
        XCTAssertEqual(session.registration, .unreadable)
        XCTAssertEqual(vm.note, "暫時無法讀取這部裝置的登記。請解鎖後再點辨識，或先在手機圈選。")
        XCTAssertFalse(vm.showRecognitionAccount); XCTAssertNil(vm.serviceResult)
        let after = await wire.counts(), reloaded = try await files.load(draft.id)
        XCTAssertEqual(after, before); XCTAssertEqual(apple.calls, 0); XCTAssertEqual(reloaded, draft)
    }

    func testOpeningPendingPhotoWhileSignedOutKeepsTheFirstQueryAvailable() async throws {
        let path = captureFiles(); defer { try? FileManager.default.removeItem(at: path) }
        let wire = try SessionWire(), files = LiteCaptureDraftStore(directory: path)
        let draft = try await captureFixture(wire, in: files)
        let journal = SessionJournal()
        let initial = try runtime(wire, journal, captures: files)
        let id = try LiteNativeSession.captureID(recordID: draft.id)
        _ = try await initial.service.enqueue(captureID: id, jpeg: draft.jpeg)
        let original = try await initial.service.resume(id) { _ in XCTFail(); return nil }
        XCTAssertEqual(original.next, "status")
        XCTAssertLessThanOrEqual(original.retryAt, Double(sessionTime + 10))
        let session = try runtime(wire, journal, time: sessionTime + 10, captures: files)
        let store = LiteStore(fileURL: path.appendingPathComponent("index.json"))
        let vm = LiteMeasureVM(native: session)
        await vm.restoreDraft(draft.id, in: store)
        let snapshot = await journal.snapshot()
        let note = vm.note
        for _ in 0..<2 {
            await vm.resumePendingRecognition()
            let after = await journal.snapshot()
            XCTAssertTrue(snapshot == after, "A signed-out poll must not reset the retry deadline")
            XCTAssertTrue(vm.serviceResult == original)
            XCTAssertEqual(vm.note, note)
            XCTAssertFalse(vm.showRecognitionAccount)
        }
        await vm.recognizeNative(fromButton: true, queryOperation: original.operation)
        XCTAssertTrue(vm.showRecognitionAccount)
        _ = await session.signInFromSettings(returnToCapture: { vm.showRecognitionAccount = false })
        await vm.recognitionAccountDismissed()
        await vm.resumePendingRecognition()
        let beforeTap = await wire.counts()
        XCTAssertFalse(beforeTap.keys.contains { $0.hasPrefix("service/") })
        await vm.recognizeNative(fromButton: true, queryOperation: original.operation)
        let counts = await wire.counts()
        XCTAssertEqual(counts["service/status"], 1)
        XCTAssertNil(counts["service/prepare"])
        XCTAssertNil(counts["service/run"])
        XCTAssertEqual(vm.serviceResult?.operation, original.operation)
        XCTAssertEqual(vm.draft?.jpeg, draft.jpeg)
    }

    func testSignInReturnsToTheDisplayedDraftActionWithoutSending() async throws {
        for checkOnly in [false, true] {
            let path = captureFiles(); defer { try? FileManager.default.removeItem(at: path) }
            let wire = try SessionWire(), files = LiteCaptureDraftStore(directory: path)
            let draft = try await captureFixture(wire, in: files)
            let journal = SessionJournal()
            let initial = try runtime(wire, journal, captures: files)
            let id = try LiteNativeSession.captureID(recordID: draft.id)
            _ = try await initial.service.enqueue(captureID: id, jpeg: draft.jpeg)
            if checkOnly {
                // A request interrupted before sign-in leaves only the status check pending.
                let interrupted = try await initial.service.resume(id) { _ in XCTFail(); return nil }
                XCTAssertEqual(interrupted.next, "status")
            }
            let session = try runtime(wire, journal, time: sessionTime + 10, captures: files)
            let store = LiteStore(fileURL: path.appendingPathComponent("index.json"))
            let vm = LiteMeasureVM(native: session)
            await vm.restoreDraft(draft.id, in: store)
            let before = vm.serviceResult
            let title = checkOnly ? "查詢這次辨識結果" : "送出原照片繼續辨識"
            XCTAssertEqual(vm.recognitionButtonTitle, title)
            await vm.recognizeNative(fromButton: true)
            XCTAssertTrue(vm.showRecognitionAccount)
            _ = await session.signInFromSettings(returnToCapture: { vm.showRecognitionAccount = false })
            await vm.recognitionAccountDismissed()
            await vm.resumePendingRecognition()
            let prompt = try XCTUnwrap(vm.note)
            XCTAssertTrue(prompt.contains("「" + title + "」"), prompt)
            let en = LiteCaptureCopy(locale: Locale(identifier: "en_US"))
            XCTAssertTrue(en.message(prompt).contains("“" + en.text(title) + "”"))
            XCTAssertEqual(vm.draft, draft)
            XCTAssertEqual(vm.serviceResult, before)
            let counts = await wire.counts()
            XCTAssertFalse(counts.keys.contains { $0.hasPrefix("service/") })
        }
    }

    func testRecognitionTapOpensAccountAndReturnsToOriginalDraftForExplicitSubmission() async throws {
        let path = captureFiles(); defer { try? FileManager.default.removeItem(at: path) }
        let wire = try SessionWire(), files = LiteCaptureDraftStore(directory: path)
        let draft = try await captureFixture(wire, in: files)
        let session = try runtime(wire, SessionJournal(), captures: files)
        let store = LiteStore(fileURL: path.appendingPathComponent("index.json"))
        let vm = LiteMeasureVM(native: session)
        await vm.restoreDraft(draft.id, in: store)
        let before = await wire.counts()
        await vm.recognizeNative(fromButton: true)
        XCTAssertTrue(vm.showRecognitionAccount)
        XCTAssertNil(vm.serviceResult)
        XCTAssertEqual(vm.draft, draft)
        let afterTap = await wire.counts()
        XCTAssertEqual(afterTap, before)
        let signIn = await session.signInFromSettings(returnToCapture: { vm.showRecognitionAccount = false })
        XCTAssertEqual(signIn, "已登入個人服務。")
        XCTAssertFalse(vm.showRecognitionAccount)
        let afterSignIn = await wire.counts()
        await vm.recognitionAccountDismissed()
        await vm.resumePendingRecognition()
        XCTAssertEqual(vm.note, "已登入，照片尚未送出。您可以送出辨識，也可以在手機圈選。")
        XCTAssertEqual(vm.recognitionButtonTitle, "送出原照片繼續辨識")
        XCTAssertEqual(LiteCaptureCopy(locale: Locale(identifier:"en")).message(try XCTUnwrap(vm.note)), "Signed in. Your photo hasn’t been sent. Send it for analysis or outline it on your phone.")
        XCTAssertEqual(vm.draft, draft)
        let afterReturn = await wire.counts()
        XCTAssertEqual(afterReturn, afterSignIn)
        XCTAssertNil(afterSignIn["service/prepare"])
        XCTAssertNil(afterSignIn["service/run"])
        await vm.recognizeNative(fromButton: true)
        await vm.recognizeNative(fromButton: true)
        XCTAssertFalse(vm.showRecognitionAccount)
        XCTAssertEqual(vm.serviceResult?.note, "confirmed")
        XCTAssertEqual(vm.draft?.id, draft.id)
        let done = await wire.counts()
        XCTAssertEqual(done["service/prepare"], 1)
        XCTAssertEqual(done["service/run"], 1)
    }

    func testUnboundExpiredReceiptRequiresOriginalStatusBeforeNewIntentOrRetry() async throws {
        for submitted in [false, true] {
            let wire = try SessionWire(), journal = SessionJournal()
            await wire.setLoginAccount(String(repeating: "b", count: 64))
            let other = try runtime(wire, journal)
            await other.identity.signIn()
            let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "lite_service_resubmit", withExtension: "json"))
            struct Fixture: Decodable { let cancelled: LiteServiceReply }
            let cancel = try JSONDecoder().decode(Fixture.self, from: Data(contentsOf: url)).cancelled
            let id = cancel.operation
            var row = try await other.service.enqueue(captureID: id, jpeg: await wire.image())
            let entries = await journal.snapshot()
            let entry = try XCTUnwrap(entries.first { (try? JSONDecoder().decode(LiteServiceRecord.self, from: $0.value)) == row })
            row.reply = cancel; row.day = cancel.day; row.requestDigest = cancel.receipt?.request_digest
            row.resubmitRequested = submitted ? true : nil
            row.next = submitted ? "resubmit" : "none"
            row.note = submitted ? "resubmitting" : "reservationExpired"
            row.revision += 1
            try row.validate()
            try await journal.replace(entry.key, expected: entry.value, with: JSONEncoder().encode(row))
            XCTAssertEqual(LiteNativeSession.SavedRecordAction(displayed: row), .status)
            if !submitted {
                let stale = try await other.service.requestResubmission(id)
                XCTAssertEqual(stale, row)
            }
            await wire.replyToPhotoStatus(noPhotoJob)
            let blocked = try await other.service.resume(id, statusOnly: !submitted) { _ in XCTFail(); return nil }
            XCTAssertTrue(blocked.requiresManualStatusCheck)
            XCTAssertEqual(blocked.reply, cancel)
            XCTAssertNil(blocked.expectedAccount)
            XCTAssertEqual(blocked.resubmitRequested, row.resubmitRequested)
            await other.identity.signOut()
            await wire.setLoginAccount(sessionHash)
            let owner = try runtime(wire, journal, time: sessionTime + 15)
            await owner.identity.signIn()
            let json = String(decoding: try JSONEncoder().encode(cancel), as: UTF8.self)
            await wire.replyToPhotoStatus(json, code: 200)
            let back = try await owner.service.resume(id, statusOnly: true) { _ in XCTFail(); return nil }
            XCTAssertEqual(back.expectedAccount, sessionHash)
            XCTAssertNil(back.accountSHA256)
            XCTAssertEqual(back.reply, cancel)
            XCTAssertEqual(back.canResubmit, !submitted)
            XCTAssertEqual(back.next, row.next)
            let counts = await wire.counts()
            XCTAssertEqual(counts["service/status"], 2)
            for action in ["service/prepare", "service/resubmit", "service/run"] { XCTAssertNil(counts[action]) }
        }
    }

    func testExpiredReservationWaitsForAnotherTapAfterAccountThrottle() async throws {
        let path = captureFiles()
        defer { try? FileManager.default.removeItem(at: path) }
        let wire = try SessionWire(), journal = SessionJournal()
        let files = LiteCaptureDraftStore(directory: path)
        let draft = try await captureFixture(wire, in: files)
        let session = try runtime(wire, journal, captures: files)
        await session.identity.signIn()
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "lite_service_resubmit", withExtension: "json"))
        struct Fixture: Decodable { let cancelled: LiteServiceReply }
        let cancel = try JSONDecoder().decode(Fixture.self, from: Data(contentsOf: url)).cancelled
        var row = try await session.service.enqueue(captureID: cancel.operation, jpeg: draft.jpeg)
        let entries = await journal.snapshot()
        let entry = try XCTUnwrap(entries.first { (try? JSONDecoder().decode(LiteServiceRecord.self, from: $0.value)) == row })
        row.reply = cancel; row.day = cancel.day; row.requestDigest = cancel.receipt?.request_digest
        row.accountSHA256 = sessionHash; row.next = "none"; row.note = "reservationExpired"; row.revision += 1
        try row.validate()
        try await journal.replace(entry.key, expected: entry.value, with: JSONEncoder().encode(row))
        await wire.budget("account/status", seconds: 57)
        let blocked = try await session.service.requestResubmission(cancel.operation)
        XCTAssertTrue(blocked.canResubmit)
        XCTAssertNil(blocked.resubmitRequested)
        XCTAssertEqual(blocked.retryAt, Double(sessionTime + 57))
        XCTAssertEqual(blocked.reply, cancel)
        XCTAssertNotNil(blocked.capacityDeadline(at: Date(timeIntervalSince1970: Double(sessionTime))))
        await wire.budget(nil)
        let before = await wire.counts()
        let early = try runtime(wire, journal, time: sessionTime + 56)
        let first = try await early.service.requestResubmission(cancel.operation)
        XCTAssertTrue(first == blocked)
        let due = try runtime(wire, journal, time: sessionTime + 57)
        let waiting = try await due.service.resume(cancel.operation) { _ in XCTFail("Timer sent photo"); return nil }
        XCTAssertTrue(waiting == blocked)
        let after = await wire.counts()
        XCTAssertEqual(after, before)
        let intent = try await due.service.requestResubmission(cancel.operation)
        XCTAssertEqual(intent.next, "resubmit")
        XCTAssertEqual(intent.resubmitRequested, true)
        XCTAssertEqual(intent.retryAt, 0)
        XCTAssertNil(intent.serviceBudget)
        let counts = await wire.counts()
        XCTAssertEqual(counts["account/status"], before["account/status", default: 0] + 1)
        for path in ["service/resubmit", "service/prepare", "service/run", "service/status"] { XCTAssertNil(counts[path]) }
    }

    func testDailyServiceBudgetSurvivesRestartAndDoesNotReadPhotoInSecondHour() async throws {
        for path in ["account/status", "service/prepare"] {
            let api = try SessionWire(), journal = SessionJournal()
            let original = try await balanceSession(api, journal: journal)
            let id = await api.capture(), jpeg = await api.image()
            _ = try await original.service.enqueue(captureID: id, jpeg: jpeg)
            await api.budget(path, seconds: 7200)
            let hold = try await original.service.resume(id) { _ in XCTFail(); return nil }
            XCTAssertEqual(hold.note, "capacity")
            XCTAssertEqual(hold.retryAt, Double(sessionTime + 7200))
            let now = Date(timeIntervalSince1970: Double(sessionTime))
            XCTAssertEqual(hold.capacityDeadline(at: now), now.addingTimeInterval(7200))
            let before = await api.counts()
            await api.budget(nil)
            for time in [1, 3601, 7199] {
                let restarted = try runtime(api, journal, time: sessionTime + time)
                let waiting = try await restarted.service.resume(id) { _ in XCTFail("Photo read during wait"); return nil }
                XCTAssertTrue(waiting == hold)
            }
            let after = await api.counts()
            XCTAssertEqual(after, before)
        }
    }

    func testExpiredReservationPreservesItsReceiptIfAppVerificationBlocksExplicitResubmission() async throws {
        let path = captureFiles()
        defer { try? FileManager.default.removeItem(at: path) }
        let wire = try SessionWire(), journal = SessionJournal()
        let files = LiteCaptureDraftStore(directory: path)
        let draft = try await captureFixture(wire, in: files)
        let session = try runtime(wire, journal, captures: files)
        await session.identity.signIn()
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "lite_service_resubmit", withExtension: "json"))
        struct Fixture: Decodable { let cancelled: LiteServiceReply }
        let cancel = try JSONDecoder().decode(Fixture.self, from: Data(contentsOf: url)).cancelled
        var row = try await session.service.enqueue(captureID: cancel.operation, jpeg: draft.jpeg)
        let entries = await journal.snapshot()
        let entry = try XCTUnwrap(entries.first { (try? JSONDecoder().decode(LiteServiceRecord.self, from: $0.value)) == row })
        row.reply = cancel; row.day = cancel.day; row.requestDigest = cancel.receipt?.request_digest
        row.accountSHA256 = sessionHash; row.next = "none"; row.note = "reservationExpired"; row.revision += 1
        try row.validate()
        try await journal.replace(entry.key, expected: entry.value, with: JSONEncoder().encode(row))
        let store = LiteStore(fileURL: path.appendingPathComponent("index.json"))
        let vm = LiteMeasureVM(native: session)
        await vm.restoreDraft(draft.id, in: store)
        XCTAssertEqual(vm.serviceResult, row)
        await wire.rejectAccountStatus("lite_attestation_required")
        await vm.recognizeNative(resubmit: true, fromButton: true)
        XCTAssertEqual(vm.note, LiteAppVerificationFailure.message)
        XCTAssertFalse(vm.showRecognitionAccount)
        let retained = try await session.service.stored(cancel.operation)
        XCTAssertEqual(retained, row); XCTAssertTrue(retained.canResubmit)
        let counts = await wire.counts()
        for path in ["service/resubmit", "service/prepare", "service/run", "service/status"] { XCTAssertNil(counts[path]) }
    }

    func testRejectedAppStaysOnOriginalCaptureWithUpdateHintAfterRestart() async throws {
        let path = captureFiles()
        defer { try? FileManager.default.removeItem(at: path) }
        let wire = try SessionWire(), journal = SessionJournal()
        let files = LiteCaptureDraftStore(directory: path)
        let draft = try await captureFixture(wire, in: files)
        let store = LiteStore(fileURL: path.appendingPathComponent("index.json"))
        let session = try runtime(wire, journal, captures: files)
        await session.identity.signIn()
        await wire.rejectRecognitionApp()
        let original = LiteMeasureVM(native: session)
        await original.restoreDraft(draft.id, in: store)
        await original.recognizeNative(fromButton: true)
        let hint = "服務無法驗證這部裝置的 App。請確認是否有可用更新，再回到這張照片繼續。"
        XCTAssertEqual(original.note, hint)
        XCTAssertFalse(original.showRecognitionAccount)
        let reopened = LiteMeasureVM(native: try runtime(wire, journal, time: sessionTime + 10, captures: files))
        await reopened.restoreDraft(draft.id, in: store)
        XCTAssertEqual(reopened.draft?.jpeg, draft.jpeg)
        XCTAssertEqual(reopened.note, hint)
        XCTAssertEqual(reopened.recognitionButtonTitle, "查詢這次辨識結果")
        XCTAssertTrue(reopened.canEditOutline)
        await reopened.resumePendingRecognition()
        XCTAssertFalse(reopened.showRecognitionAccount)
        let counts = await wire.counts()
        XCTAssertEqual(counts["service/prepare"], 1)
        XCTAssertNil(counts["service/run"])
        XCTAssertNil(counts["service/status"])
    }

    func testRecognitionReturnActionIsBoundToPhotoAndSignedInAccount() async throws {
        let path = captureFiles(); defer { try? FileManager.default.removeItem(at: path) }
        let wire = try SessionWire(), files = LiteCaptureDraftStore(directory: path)
        let draft = try await captureFixture(wire, in: files)
        let session = try runtime(wire, SessionJournal(), captures: files)
        let store = LiteStore(fileURL: path.appendingPathComponent("index.json"))
        let vm = LiteMeasureVM(native: session)
        await vm.restoreDraft(draft.id, in: store)
        XCTAssertEqual(vm.recognitionButtonTitle, "使用個人雲端辨識")
        await vm.recognizeNative(fromButton: true)
        vm.showRecognitionAccount = false
        await vm.recognitionAccountDismissed()
        XCTAssertEqual(vm.recognitionButtonTitle, "使用個人雲端辨識")
        await vm.recognizeNative(fromButton: true)
        let message = await session.signInFromSettings(returnToCapture: { vm.showRecognitionAccount = false })
        XCTAssertEqual(message, "已登入個人服務。")
        await vm.recognitionAccountDismissed()
        XCTAssertEqual(vm.recognitionButtonTitle, "送出原照片繼續辨識")
        await session.identity.signOut()
        XCTAssertEqual(vm.recognitionButtonTitle, "使用個人雲端辨識")
        await vm.recognizeNative(fromButton: true)
        _ = await session.signInFromSettings(returnToCapture: { vm.showRecognitionAccount = false })
        await vm.recognitionAccountDismissed()
        XCTAssertEqual(vm.recognitionButtonTitle, "送出原照片繼續辨識")
        let other = try await files.create(jpeg: draft.jpeg, depth: captureDepth(), id: UUID(), now: Date())
        await vm.restoreDraft(other.id, in: store)
        XCTAssertEqual(vm.draft, other)
        XCTAssertEqual(vm.recognitionButtonTitle, "使用個人雲端辨識")
        let requests = await wire.counts()
        XCTAssertFalse(requests.keys.contains { $0.hasPrefix("service/") })
    }

    func testDismissWithoutSigningInThenOutlineTheSameDraftOffline() async throws {
        let path = captureFiles(); defer { try? FileManager.default.removeItem(at: path) }
        let wire = try SessionWire(), files = LiteCaptureDraftStore(directory: path)
        let draft = try await captureFixture(wire, in: files)
        let store = LiteStore(fileURL: path.appendingPathComponent("index.json"))
        let vm = LiteMeasureVM(native: try runtime(wire, SessionJournal(), captures: files))
        await vm.restoreDraft(draft.id, in: store)
        await vm.recognizeNative(fromButton: true)
        let before = await wire.counts()
        vm.showRecognitionAccount = false
        await vm.recognitionAccountDismissed()
        XCTAssertEqual(vm.note, "照片已保存在手機。可自行圈選，或登入後使用雲端辨識。")
        let outline = [[[1, 1], [2, 1], [1, 2]]]
        await vm.applyManual(outline)
        let saved = try await files.load(draft.id)
        XCTAssertTrue(saved.manuallyEdited)
        XCTAssertEqual(saved.polygons, outline)
        XCTAssertEqual(saved.jpeg, draft.jpeg)
        let after = await wire.counts()
        XCTAssertEqual(after, before)
    }

    func testDismissPreservesUnrelatedNoticeAndRestoredDraft() async throws {
        let path = captureFiles(); defer { try? FileManager.default.removeItem(at: path) }
        let wire = try SessionWire(), files = LiteCaptureDraftStore(directory: path)
        let draft = try await captureFixture(wire, in: files)
        let store = LiteStore(fileURL: path.appendingPathComponent("index.json"))
        let vm = LiteMeasureVM(native: try runtime(wire, SessionJournal(), captures: files))
        await vm.restoreDraft(draft.id, in: store)
        await vm.recognizeNative(fromButton: true)
        let prompt = vm.note
        vm.showRecognitionAccount = false
        vm.note = "unrelated storage error"
        await vm.recognitionAccountDismissed()
        XCTAssertEqual(vm.note, "unrelated storage error")
        let other = try await files.create(jpeg: draft.jpeg, depth: captureDepth(), id: UUID(), now: Date())
        await vm.restoreDraft(other.id, in: store)
        vm.note = prompt
        await vm.recognitionAccountDismissed()
        XCTAssertEqual(vm.note, prompt)
        XCTAssertEqual(vm.draft, other)
    }

    func testAccountChangingDuringReturnDoesNotPublishThePreviousAccess() async throws {
        let path = captureFiles(); defer { try? FileManager.default.removeItem(at: path) }
        let wire = try SessionWire(), files = LiteCaptureDraftStore(directory: path)
        let draft = try await captureFixture(wire, in: files)
        let session = try runtime(wire, SessionJournal(), captures: files)
        let store = LiteStore(fileURL: path.appendingPathComponent("index.json"))
        let vm = LiteMeasureVM(native: session)
        await vm.restoreDraft(draft.id, in: store)
        await vm.recognizeNative(fromButton: true)
        await session.identity.signIn()
        vm.showRecognitionAccount = false
        let prompt = vm.note
        await wire.onNextInstallation { await session.identity.signOut() }
        await vm.recognitionAccountDismissed()
        XCTAssertEqual(vm.note, prompt)
        XCTAssertEqual(vm.draft, draft)
        let calls = await wire.counts()
        XCTAssertNil(calls["service/prepare"])
        XCTAssertNil(calls["service/run"])
    }

    func testStoppedLegacyDraftReopensWithManualActionAndKeepsOriginalOperation() async throws {
        let path = captureFiles()
        defer { try? FileManager.default.removeItem(at: path) }
        let wire = try SessionWire(), journal = SessionJournal(), files = LiteCaptureDraftStore(directory: path)
        let draft = try await captureFixture(wire, in: files)
        let session = try runtime(wire, journal, captures: files)
        let capture = try LiteNativeSession.captureID(recordID: draft.id)
        _ = try await session.service.enqueue(captureID: capture, jpeg: draft.jpeg)
        let snapshot = await journal.snapshot()
        let row = try XCTUnwrap(snapshot.first { (try? JSONDecoder().decode(LiteServiceRecord.self, from: $0.value))?.captureID == capture })
        var legacy = try JSONDecoder().decode(LiteServiceRecord.self, from: row.value)
        legacy.note = "review"
        legacy.next = "none"
        let original = try JSONEncoder().encode(legacy)
        try await journal.replace(row.key, expected: row.value, with: original)

        let store = LiteStore(fileURL: path.appendingPathComponent("index.json"))
        let vm = LiteMeasureVM(native: session)
        let calls = await wire.counts()
        let restored = await vm.restoreDraft(draft.id, in: store)
        XCTAssertTrue(restored)
        XCTAssertEqual(vm.note, "這筆辨識已停止續傳。可在原照片上圈選傷口，再存入紀錄。")
        await vm.resumePendingRecognition()
        vm.beginManualEditing()
        XCTAssertNotNil(vm.manualEditor)
        XCTAssertEqual(vm.draft, draft)
        XCTAssertEqual(vm.captureJPEG, draft.jpeg)
        let retained = await journal.load(row.key)
        let after = await wire.counts()
        XCTAssertEqual(retained, original)
        XCTAssertEqual(after, calls)
    }

    func testStatusCheckReadsReadyWithoutUploadingUntilAnExplicitCaptureTap() async throws {
        let path = captureFiles(); defer { try? FileManager.default.removeItem(at: path) }
        let wire = try SessionWire(), journal = SessionJournal(), files = LiteCaptureDraftStore(directory: path)
        let draft = try await captureFixture(wire, in: files)
        let session = try runtime(wire, journal, captures: files)
        await session.identity.signIn()
        let store = LiteStore(fileURL: path.appendingPathComponent("index.json"))
        let vm = LiteMeasureVM(native: session)
        await vm.restoreDraft(draft.id, in: store)
        await wire.losePrepareBeforeReady()
        await vm.recognizeNative(fromButton: true)
        XCTAssertEqual(vm.recognitionButtonTitle, "查詢這次辨識結果")
        let restarted = try runtime(wire, journal, time: sessionTime + 6, captures: files)
        let next = LiteMeasureVM(native: restarted)
        await next.restoreDraft(draft.id, in: store)
        await next.recognizeNative(fromButton: true)
        XCTAssertEqual(next.recognitionButtonTitle, "送出原照片繼續辨識")
        XCTAssertEqual(next.note, "原照片已保留。要繼續，請點「送出原照片繼續辨識」。")
        let before = await wire.counts()
        XCTAssertEqual(before["service/status"], 1)
        XCTAssertNil(before["service/run"])
        // A status button from the previous render can fire after the row has become ready.
        let checkedOperation = try XCTUnwrap(next.serviceResult?.operation)
        await next.recognizeNative(fromButton: true, queryOperation: checkedOperation)
        let afterOldButton = await wire.counts()
        XCTAssertEqual(afterOldButton["service/status"], before["service/status"])
        XCTAssertNil(afterOldButton["service/run"])
        await next.resumePendingRecognition()
        await next.restoreDraft(draft.id, in: store)
        XCTAssertEqual(next.note, "原照片已保留。要繼續，請點「送出原照片繼續辨識」。")
        await next.resumePendingRecognition()
        let stillWaiting = await wire.counts()
        XCTAssertEqual(before, stillWaiting)
        await next.recognizeNative(fromButton: true)
        XCTAssertEqual(next.serviceResult?.note, "confirmed")
        XCTAssertNil(next.serviceResult?.accountSHA256, "A status receipt cannot establish prepare ownership")
        XCTAssertEqual(vm.serviceResult?.operation, next.serviceResult?.operation)
        let done = await wire.counts()
        XCTAssertEqual(done["service/run"], 1)
        XCTAssertEqual(done["service/prepare"], 1)
    }

    func testStaleDraftStopsRecognitionAndReloadsTheSavedRevision() async throws {
        let path = captureFiles(); defer { try? FileManager.default.removeItem(at: path) }
        let wire = try SessionWire(), files = LiteCaptureDraftStore(directory: path)
        let draft = try await captureFixture(wire, in: files)
        let vm = LiteMeasureVM(native: try runtime(wire, SessionJournal(), captures: files))
        let store = LiteStore(fileURL: path.appendingPathComponent("index.json"))
        await vm.restoreDraft(draft.id, in: store)
        var changed = draft
        changed.manuallyEdited = true
        let saved = try await files.update(changed, previous: draft)
        await vm.recognizeNative(fromButton: true)
        XCTAssertTrue(vm.draftNeedsReload); XCTAssertFalse(vm.showRecognitionAccount)
        XCTAssertEqual(vm.note, "本機拍攝資料暫時無法核對。請重新讀取這次拍攝。")
        await vm.restoreDraft(draft.id, in: store)
        XCTAssertFalse(vm.draftNeedsReload); XCTAssertEqual(vm.draft, saved)
        let counts = await wire.counts()
        XCTAssertNil(counts["service/prepare"])
    }

    func testStorageErrorBeforeEnqueueDoesNotAskSignedInUserToLogIn() async throws {
        let path = captureFiles(); defer { try? FileManager.default.removeItem(at: path) }
        let wire = try SessionWire(), files = LiteCaptureDraftStore(directory: path), journal = SessionJournal()
        let draft = try await captureFixture(wire, in: files)
        let session = try runtime(wire, journal, captures: files)
        await session.identity.signIn()
        let store = LiteStore(fileURL: path.appendingPathComponent("index.json")), vm = LiteMeasureVM(native: session)
        await vm.restoreDraft(draft.id, in: store)
        await journal.fail(true)
        await vm.recognizeNative(fromButton: true)
        XCTAssertNil(vm.serviceResult); XCTAssertFalse(vm.showRecognitionAccount)
        XCTAssertEqual(vm.note, "個人服務暫時無法使用。可稍後再試，或在手機圈選。")
        await journal.fail(false)
        await vm.recognizeNative(fromButton: true)
        let counts = await wire.counts()
        XCTAssertEqual(counts["service/prepare"], 1); XCTAssertEqual(counts["service/run"], 1)
        XCTAssertEqual(vm.serviceResult?.note, "confirmed")
    }

    func testApplyingConfirmedResultAfterInterruptedWriteNeverStartsAnotherAnalysis() async throws {
        let path = captureFiles(); defer { try? FileManager.default.removeItem(at: path) }
        let wire = try SessionWire(), journal = SessionJournal(), healthy = LiteCaptureDraftStore(directory: path)
        let draft = try await captureFixture(wire, in: healthy)
        let failing = LiteCaptureDraftStore(directory: path, write: { _, _ in throw LiteServiceFailure.invalidState })
        let session = try runtime(wire, journal, captures: failing)
        let store = LiteStore(fileURL: path.appendingPathComponent("index.json"))
        await session.identity.signIn()
        let vm = LiteMeasureVM(native: session)
        await vm.restoreDraft(draft.id, in: store)
        await vm.recognizeNative(fromButton: true)
        XCTAssertEqual(vm.serviceResult?.note, "confirmed"); XCTAssertTrue(vm.resultApplicationPending)
        XCTAssertEqual(vm.note, "原拍攝已讀回；辨識圈選尚未完整保存，可再次套用已保存的結果，不需重新辨識。")
        let before = await wire.counts()
        let reopened = LiteMeasureVM(native: try runtime(wire, journal, captures: healthy))
        await reopened.restoreDraft(draft.id, in: store)
        XCTAssertFalse(reopened.resultApplicationPending); XCTAssertFalse(reopened.polys.isEmpty)
        let after = await wire.counts()
        XCTAssertEqual(before, after); XCTAssertEqual(after["service/run"], 1)
    }

    func testUnreadableAccountJournalKeepsOriginalBytesWithoutSuggestingLogin() async throws {
        let path = captureFiles(); defer { try? FileManager.default.removeItem(at: path) }
        let wire = try SessionWire(), journal = SessionJournal(), files = LiteCaptureDraftStore(directory: path)
        let draft = try await captureFixture(wire, in: files)
        let session = try runtime(wire, journal, captures: files)
        await session.identity.signIn()
        let saved = await journal.snapshot()
        let row = try XCTUnwrap(saved.first { (try? JSONDecoder().decode(LiteAccountCheckpoint.self, from: $0.value)) != nil })
        let broken = Data("invalid-account-record".utf8)
        try await journal.replace(row.key, expected: row.value, with: broken)
        let store = LiteStore(fileURL: path.appendingPathComponent("index.json")), vm = LiteMeasureVM(native: session)
        await vm.restoreDraft(draft.id, in: store)
        let before = await wire.counts()
        await vm.recognizeNative(fromButton: true)
        XCTAssertFalse(vm.showRecognitionAccount); XCTAssertEqual(vm.draft, draft)
        XCTAssertEqual(vm.note, "個人服務暫時無法使用。可稍後再試，或在手機圈選。")
        let kept = await journal.snapshot()
        let after = await wire.counts()
        XCTAssertEqual(kept[row.key], broken); XCTAssertEqual(after, before)
    }

    func testFamilyExpiryOpensSignInButDeletionKeepsAccessClosed() async throws {
        let path = captureFiles(); defer { try? FileManager.default.removeItem(at: path) }
        let wire = try SessionWire(), journal = SessionJournal(), files = LiteCaptureDraftStore(directory: path)
        let draft = try await captureFixture(wire, in: files)
        await wire.useRenewableSession()
        let original = try runtime(wire, journal, captures: files)
        await original.identity.signIn()
        let deadline = sessionTime + 30 * 86400
        let live = try runtime(wire, journal, time: deadline - 1, captures: files)
        let active = await live.identity.readRecognitionAccess()
        XCTAssertEqual(active, .available)
        let expired = try runtime(wire, journal, time: deadline, captures: files)
        let vm = LiteMeasureVM(native: expired)
        let store = LiteStore(fileURL: path.appendingPathComponent("index.json"))
        await vm.restoreDraft(draft.id, in: store)
        await vm.recognizeNative(fromButton: true)
        XCTAssertTrue(vm.showRecognitionAccount); XCTAssertNil(vm.serviceResult)
        let deletion = original.deletion(pauseResearch: {})
        await deletion.requestConfirmed()
        let closed = await original.identity.readRecognitionAccess()
        XCTAssertEqual(closed, .unavailable)
        let calls = await wire.counts()
        XCTAssertNil(calls["service/prepare"]); XCTAssertNil(calls["service/run"])
    }

    func testRecognitionWithUnreachableAccountStatusKeepsSameDraftAndShowsServiceMessage() async throws {
        let path = captureFiles(); defer { try? FileManager.default.removeItem(at: path) }
        let wire = try SessionWire(), files = LiteCaptureDraftStore(directory: path)
        let draft = try await captureFixture(wire, in: files)
        let session = try runtime(wire, SessionJournal(), captures: files)
        await session.identity.signIn()
        let vm = LiteMeasureVM(native: session)
        let store = LiteStore(fileURL: path.appendingPathComponent("index.json"))
        await vm.restoreDraft(draft.id, in: store)
        await wire.failStatus()
        await vm.recognizeNative(fromButton: true)
        XCTAssertEqual(vm.serviceResult?.note, "unavailable")
        XCTAssertEqual(vm.note, "個人服務暫時無法確認結果。照片已保存，可稍後查詢同一筆，或在手機圈選傷口。")
        XCTAssertEqual(vm.draft, draft)
        let counts = await wire.counts()
        XCTAssertNil(counts["service/run"])
    }

    func testNativeCaptureRecoversAndReusesCompletedResultWithNoSecondRun() async throws {
        let path = captureFiles(); defer { try? FileManager.default.removeItem(at: path) }
        let wire = try SessionWire(), journal = SessionJournal(), files = LiteCaptureDraftStore(directory: path)
        let draft = try await captureFixture(wire, in: files)
        let r = try runtime(wire, journal, captures: files); await r.identity.signIn()
        let store = LiteStore(fileURL: path.appendingPathComponent("index.json")), vm = LiteMeasureVM(native: r)
        let countsBefore = await wire.counts()
        await vm.restoreDraft(draft.id, in: store)
        let countsRestored = await wire.counts(); XCTAssertEqual(countsBefore, countsRestored)
        await vm.recognizeNative()
        XCTAssertEqual(vm.serviceResult?.note, "confirmed"); XCTAssertFalse(vm.polys.isEmpty)
        XCTAssertNotNil(vm.estimate); XCTAssertFalse(vm.hasManualContour); XCTAssertNil(vm.cloudBinding)
        let saved = try await files.load(draft.id)
        let r2 = try runtime(wire, journal, captures: files), vm2 = LiteMeasureVM(native: r2)
        await vm2.restoreDraft(draft.id, in: store)
        XCTAssertEqual(vm2.polys, saved.polygons); XCTAssertEqual(vm2.captureJPEG, draft.jpeg)
        await vm2.recognizeNative()
        let counts = await wire.counts()
        XCTAssertEqual(counts["service/run"], 1); XCTAssertEqual(counts["service/prepare"], 1)
        XCTAssertFalse(counts.keys.contains { $0.contains("research") || $0 == "segment" })
        XCTAssertEqual(try XCTUnwrap(vm2.depth).map.map(\.bitPattern), captureDepth().map.map(\.bitPattern))
    }
    func testComplexResultKeepsOriginalPhotoAndDepthForManualOutlineAfterRestart() async throws {
        let path = captureFiles(); defer { try? FileManager.default.removeItem(at: path) }
        let wire = try SessionWire(), journal = SessionJournal(), files = LiteCaptureDraftStore(directory: path)
        let draft = try await captureFixture(wire, in: files), store = LiteStore(fileURL: path.appendingPathComponent("index.json"))
        let session = try runtime(wire, journal, captures: files)
        await session.identity.signIn()
        let initial = LiteMeasureVM(native: session)
        await initial.restoreDraft(draft.id, in: store)
        await wire.loseRun(); await initial.recognizeNative()
        let resumed = try runtime(wire, journal, time: sessionTime + 6, captures: files)
        let vm = LiteMeasureVM(native: resumed)
        await vm.restoreDraft(draft.id, in: store)
        await wire.reportComplexResultOnStatus()
        await vm.resumePendingRecognition()
        let message = try XCTUnwrap(vm.note)
        XCTAssertTrue(LiteCaptureCopy(locale: Locale(identifier: "zh-Hant")).message(message).contains("未計入成功辨識次數"))
        XCTAssertTrue(LiteCaptureCopy(locale: Locale(identifier: "en")).message(message).contains("did not count as a successful recognition"))
        XCTAssertEqual(vm.serviceResult?.note, "resultTooComplex")
        XCTAssertEqual(vm.serviceResult?.next, "none"); XCTAssertNil(vm.serviceResult?.reply?.result)
        let restarted = LiteMeasureVM(native: try runtime(wire, journal, time: sessionTime + 100, captures: files))
        await restarted.restoreDraft(draft.id, in: store)
        XCTAssertEqual(restarted.note, message)
        await restarted.resumePendingRecognition()
        restarted.beginManualEditing()
        let editor = try XCTUnwrap(restarted.manualEditor)
        let drawing = [[[5,5],[5,55],[55,55],[55,5]]]
        let saved = await restarted.applyManual(drawing, correctionIoU: nil, editor: editor)
        XCTAssertTrue(saved)
        let local = try await files.load(draft.id)
        XCTAssertEqual(local.jpeg, draft.jpeg); XCTAssertEqual(local.encodedDepth, draft.encodedDepth)
        XCTAssertEqual(local.polygons, drawing); XCTAssertTrue(local.manuallyEdited)
        XCTAssertTrue(store.records.isEmpty)
        let counts = await wire.counts()
        XCTAssertEqual(counts["service/prepare"], 1); XCTAssertEqual(counts["service/run"], 1)
        XCTAssertEqual(counts["service/status"], 1)
    }

    // The journal can advance between rendering the button and tapping it.
    private func exerciseStalePhotoQuery(_ scenario: String) async throws {
        let path = captureFiles(); defer { try? FileManager.default.removeItem(at: path) }
        let wire = try SessionWire(), journal = SessionJournal(), files = LiteCaptureDraftStore(directory: path)
        let draft = try await captureFixture(wire, in: files)
        let first = try runtime(wire, journal, captures: files)
        await first.identity.signIn()
        if scenario == "ready" { await wire.losePrepareBeforeReady() } else { await wire.loseRun() }
        let started = try await first.recognizeSaved(recordID: draft.id, jpeg: draft.jpeg)
        XCTAssertEqual(started.next, "status")
        let session = try runtime(wire, journal, time: sessionTime + 6, captures: files)
        let store = LiteStore(fileURL: path.appendingPathComponent("index.json"))
        let original = LiteMeasureVM(native: session)
        await original.restoreDraft(draft.id, in: store)
        XCTAssertEqual(original.recognitionButtonTitle, "查詢這次辨識結果")
        let outline = [[[5,5],[5,55],[55,55],[55,5]]]
        if scenario == "manual" { await original.applyManual(outline, correctionIoU: 0.7) }
        let prior = try await files.load(draft.id)
        if scenario == "expired" {
            await wire.replyToPhotoStatus(#"{"error":"lite_operation_expired","retry_action":"none","keep_local":true}"#, code: 410)
        }
        let final = try await session.service.resume(started.captureID, statusOnly: true,
                                                     expectedOperation: started.operation) { _ in
            throw LiteServiceFailure.invalidState
        }
        XCTAssertEqual(final.note, scenario == "manual" ? "confirmed" : scenario)
        XCTAssertTrue(original.serviceResult?.needsStatusCheck == true)
        let before = await wire.counts()
        await original.recognizeNative(fromButton: true, queryOperation: started.operation)
        let after = await wire.counts()
        XCTAssertEqual(after, before)
        XCTAssertEqual(after["service/prepare"], 1)
        XCTAssertEqual(after["service/status"], 1)
        XCTAssertEqual(after["service/run"] ?? 0, scenario == "ready" ? 0 : 1)
        XCTAssertEqual(original.serviceResult, final)
        XCTAssertEqual(original.draft?.jpeg, draft.jpeg)
        XCTAssertEqual(original.draft?.encodedDepth, draft.encodedDepth)
        XCTAssertFalse(original.busy)
        if scenario == "manual" {
            let persisted = try await files.load(draft.id)
            XCTAssertEqual(original.polys, outline)
            XCTAssertTrue(original.hasManualContour)
            XCTAssertTrue(original.canOfferSavedOutline)
            XCTAssertEqual(persisted, prior)
            XCTAssertEqual(original.note, final.message)
        } else if scenario == "confirmed" {
            XCTAssertEqual(original.draft?.source, "cloud")
            XCTAssertFalse(original.draft?.polygons.isEmpty ?? true)
        } else {
            XCTAssertEqual(original.note, final.message)
            XCTAssertEqual(original.draft, draft)
        }
    }

    func testStalePhotoQueryKeepsManualEditsUntilExplicitReplacement() async throws {
        try await exerciseStalePhotoQuery("manual")
    }
    func testStalePhotoQueryShowsVerifiedExpiryWithoutUpload() async throws {
        try await exerciseStalePhotoQuery("expired")
    }
    func testStalePhotoQueryShowsReadyForExplicitSend() async throws {
        try await exerciseStalePhotoQuery("ready")
    }
    func testStalePhotoQueryAppliesStoredMaskWithoutUploading() async throws {
        try await exerciseStalePhotoQuery("confirmed")
    }

    func testStalePhotoQueryDoesNotOfferMultipleOutlinesToDifferentAccount() async throws {
        let path = captureFiles(); defer { try? FileManager.default.removeItem(at: path) }
        let contours = [[[4,4],[4,26],[26,26],[26,4]], [[30,30],[30,54],[54,54],[54,30]]]
        let wire = try SessionWire(contours: contours), journal = SessionJournal(), files = LiteCaptureDraftStore(directory: path)
        let draft = try await captureFixture(wire, in: files)
        let first = try runtime(wire, journal, captures: files)
        await first.identity.signIn()
        await wire.loseRun()
        let held = try await first.recognizeSaved(recordID: draft.id, jpeg: draft.jpeg)
        let session = try runtime(wire, journal, time: sessionTime + 6, captures: files)
        let other = try runtime(wire, journal, time: sessionTime + 10, captures: files)
        let store = LiteStore(fileURL: path.appendingPathComponent("index.json"))
        let oldView = LiteMeasureVM(native: other)
        await oldView.restoreDraft(draft.id, in: store)
        XCTAssertEqual(oldView.recognitionButtonTitle, "查詢這次辨識結果")
        let result = try await session.service.resume(held.captureID, statusOnly: true,
                                                      expectedOperation: held.operation) { _ in
            throw LiteServiceFailure.invalidState
        }
        XCTAssertEqual(result.expectedAccount, sessionHash)
        XCTAssertEqual(result.note, "confirmed")
        let ownView = LiteMeasureVM(native: session)
        await ownView.restoreDraft(draft.id, in: store)
        XCTAssertEqual(ownView.availableTargets?.polygons, contours)
        let offered = try XCTUnwrap(ownView.availableTargets)
        ownView.presentedTargets = offered
        await session.identity.signOut()
        XCTAssertNil(ownView.availableTargets)
        XCTAssertNil(ownView.presentedTargets)
        await ownView.confirmNativeTarget(0, from: offered)
        XCTAssertEqual(ownView.draft, draft)
        let otherHash = String(repeating: "b", count: 64)
        await wire.setLoginAccount(otherHash)
        await other.identity.signIn()
        let account = try await other.identity.localServiceContext()
        XCTAssertEqual(account.account, otherHash)
        let before = await wire.counts()
        await oldView.recognizeNative(fromButton: true, queryOperation: held.operation)
        XCTAssertNil(oldView.availableTargets)
        XCTAssertNil(oldView.presentedTargets)
        XCTAssertEqual(oldView.note, LiteRecognitionAccountMismatch.message)
        await oldView.replaceWithNativeResult()
        XCTAssertNil(oldView.availableTargets)
        XCTAssertNil(oldView.presentedTargets)
        XCTAssertEqual(oldView.note, LiteRecognitionAccountMismatch.message)
        let reopened = LiteMeasureVM(native: other)
        await reopened.restoreDraft(draft.id, in: store)
        XCTAssertNil(reopened.availableTargets)
        XCTAssertEqual(reopened.note, LiteRecognitionAccountMismatch.message)
        let persisted = try await files.load(draft.id)
        XCTAssertEqual(persisted, draft)
        let after = await wire.counts()
        XCTAssertEqual(after, before)
        XCTAssertEqual(after["service/run"], 1)
        XCTAssertEqual(after["service/status"], 1)
        await other.identity.signOut()
        let offline = try runtime(wire, journal, time: sessionTime + 12, captures: files)
        let offlineView = LiteMeasureVM(native: offline)
        let startOffline = await wire.counts()
        await offlineView.restoreDraft(draft.id, in: store)
        XCTAssertEqual(offlineView.availableTargets?.polygons, contours)
        let endOffline = await wire.counts()
        XCTAssertEqual(endOffline, startOffline)
    }


    func testLostRunReplyResumesFromSameDraftWithStatusOnly() async throws {
        let path = captureFiles(); defer { try? FileManager.default.removeItem(at: path) }
        let wire = try SessionWire(), journal = SessionJournal(), files = LiteCaptureDraftStore(directory: path)
        let draft = try await captureFixture(wire, in: files)
        let r = try runtime(wire, journal, captures: files); await r.identity.signIn(); await wire.loseRun()
        let store = LiteStore(fileURL: path.appendingPathComponent("index.json")), vm = LiteMeasureVM(native: r)
        await vm.restoreDraft(draft.id, in: store); await vm.recognizeNative()
        XCTAssertEqual(vm.serviceResult?.note, "unavailable")
        let restart = try runtime(wire, journal, time: sessionTime + 6, captures: files)
        let vm2 = LiteMeasureVM(native: restart)
        await vm2.restoreDraft(draft.id, in: store); await vm2.recognizeNative()
        XCTAssertEqual(vm2.serviceResult?.note, "confirmed")
        let counts = await wire.counts(); XCTAssertEqual(counts["service/run"], 1)
        XCTAssertEqual(counts["service/prepare"], 1); XCTAssertEqual(counts["service/status"], 1)
    }
    func testEmptyConfirmedResultKeepsOriginalDraftThroughReopenAndManualSave() async throws {
        let path = captureFiles(); defer { try? FileManager.default.removeItem(at: path) }
        let wire = try SessionWire(contours: []), files = LiteCaptureDraftStore(directory: path)
        let draft = try await captureFixture(wire, in: files)
        let session = try runtime(wire, SessionJournal(), captures: files)
        await session.identity.signIn()
        let store = LiteStore(fileURL: path.appendingPathComponent("index.json"))
        let vm = LiteMeasureVM(native: session)
        await vm.restoreDraft(draft.id, in: store)
        await vm.recognizeNative()
        let receipt = try XCTUnwrap(vm.serviceResult)
        XCTAssertEqual(receipt.note, "confirmed")
        XCTAssertEqual(receipt.reply?.result?.wound_polygons, [])
        XCTAssertEqual(receipt.reply?.receipt?.outcome, "empty")
        XCTAssertFalse(vm.canOfferSavedOutline)
        XCTAssertFalse(vm.resultApplicationPending)
        XCTAssertEqual(vm.draft, draft)
        let notice = try XCTUnwrap(vm.note)
        XCTAssertTrue(LiteCaptureCopy(locale: Locale(identifier: "en")).message(notice).contains("No usable outline"))
        XCTAssertTrue(LiteCaptureCopy(locale: Locale(identifier: "zh-Hant")).message(notice).contains("未找到可用圈選"))
        let reopened = LiteMeasureVM(native: session)
        await reopened.restoreDraft(draft.id, in: store)
        XCTAssertEqual(reopened.serviceResult, receipt)
        XCTAssertFalse(reopened.canOfferSavedOutline)
        XCTAssertEqual(reopened.note, notice)
        let readback = try await files.load(draft.id)
        XCTAssertEqual(readback, draft)
        let outline = [[[5,5],[5,55],[55,55],[55,5]]]
        await reopened.applyManual(outline, correctionIoU: nil)
        let permit = try await session.woundPermit(id: LiteWoundRoster.newID(for: draft.id), owner: nil)
        let row = try XCTUnwrap(reopened.saveCapture(in: store, selectedWoundID: "",
            location: .init(side: "right", site: "heel"), permit: permit))
        defer { store.images.delete(row.imageName); if let depth = row.depthName { store.images.delete(depth) } }
        XCTAssertEqual(row.id, draft.id)
        XCTAssertEqual(row.contourOrigin, .manual)
        XCTAssertEqual(store.images.rawBytes(row.imageName), draft.jpeg)
        XCTAssertEqual(reopened.polys, outline)
        let counts = await wire.counts()
        XCTAssertEqual(counts["service/prepare"], 1); XCTAssertEqual(counts["service/run"], 1)
        XCTAssertNil(counts["service/status"])
    }

    func testUnusableConfirmedResultCannotReplaceManualOutlineEvenWithDelayedApply() async throws {
        let cases: [[[[Int]]]] = [[], [[[1,1],[2,2],[3,3]]]]
        for contours in cases {
            let path = captureFiles(); defer { try? FileManager.default.removeItem(at: path) }
            let wire = try SessionWire(contours: contours), files = LiteCaptureDraftStore(directory: path)
            let draft = try await captureFixture(wire, in: files)
            let session = try runtime(wire, SessionJournal(), captures: files)
            await session.identity.signIn()
            let store = LiteStore(fileURL: path.appendingPathComponent("index.json"))
            let vm = LiteMeasureVM(native: session)
            await vm.restoreDraft(draft.id, in: store)
            let outline = [[[5,5],[5,55],[55,55],[55,5]]]
            await vm.applyManual(outline, correctionIoU: 0.75)
            let manual = try await files.load(draft.id)
            let originalArea = try XCTUnwrap(vm.estimate).surfaceAreaCm2
            await vm.recognizeNative()
            let receipt = try XCTUnwrap(vm.serviceResult)
            XCTAssertEqual(receipt.note, "confirmed")
            XCTAssertFalse(vm.canOfferSavedOutline)
            let counts = await wire.counts()
            await vm.replaceWithNativeResult()
            XCTAssertEqual(vm.polys, outline)
            XCTAssertTrue(vm.hasManualContour)
            XCTAssertEqual(vm.estimate?.surfaceAreaCm2, originalArea)
            let reopened = LiteMeasureVM(native: session)
            await reopened.restoreDraft(draft.id, in: store)
            XCTAssertFalse(reopened.canOfferSavedOutline)
            await reopened.replaceWithNativeResult()
            let persisted = try await files.load(draft.id)
            XCTAssertEqual(persisted, manual)
            XCTAssertEqual(reopened.contourOrigin, manual.origin)
            XCTAssertEqual(reopened.serviceResult, receipt)
            let afterLocalActions = await wire.counts()
            XCTAssertEqual(afterLocalActions, counts)
        }
    }

    func testDegenerateRingIsExcludedFromOtherwiseSelectableTargets() async throws {
        let path = captureFiles(); defer { try? FileManager.default.removeItem(at: path) }
        let first = [[4,4],[4,26],[26,26],[26,4]], second = [[30,30],[54,30],[54,54],[30,54]]
        let line = [[1,1],[2,2],[3,3]]
        let wire = try SessionWire(contours: [line, first, second]), files = LiteCaptureDraftStore(directory: path)
        let session = try runtime(wire, SessionJournal(), captures: files)
        await session.identity.signIn()
        let draft = try await captureFixture(wire, in: files)
        let store = LiteStore(fileURL: path.appendingPathComponent("index.json"))
        let vm = LiteMeasureVM(native: session)
        await vm.restoreDraft(draft.id, in: store)
        await vm.recognizeNative()
        let targets = try XCTUnwrap(vm.availableTargets)
        XCTAssertEqual(targets.polygons, [first, second])
        await vm.confirmNativeTarget(1, from: targets)
        let saved = try await files.load(draft.id)
        XCTAssertEqual(saved.polygons, [second])
        XCTAssertEqual(saved.source, "cloud")
        let counts = await wire.counts()
        XCTAssertEqual(counts["service/run"], 1)
    }

    func testDelayedEmptyStatusLeavesOpenManualEditorReadyToSaveWithoutAnApplyAction() async throws {
        let path = captureFiles(); defer { try? FileManager.default.removeItem(at: path) }
        let wire = try SessionWire(contours: []), journal = SessionJournal(), files = LiteCaptureDraftStore(directory: path)
        let draft = try await captureFixture(wire, in: files)
        let store = LiteStore(fileURL: path.appendingPathComponent("index.json"))
        let first = try runtime(wire, journal, captures: files)
        await first.identity.signIn()
        await wire.loseRun()
        let pending = try await first.recognizeSaved(recordID: draft.id, jpeg: draft.jpeg)
        let resumed = try runtime(wire, journal, time: sessionTime + 6, captures: files)
        let vm = LiteMeasureVM(native: resumed)
        await vm.restoreDraft(draft.id, in: store)
        await wire.onServiceStatus { vm.beginManualEditing() }
        await vm.resumePendingRecognition()
        let receipt = try XCTUnwrap(vm.serviceResult)
        XCTAssertEqual(receipt.operation, pending.operation)
        XCTAssertEqual(receipt.reply?.receipt?.outcome, "empty")
        XCTAssertFalse(vm.resultApplicationPending)
        XCTAssertFalse(vm.canOfferSavedOutline)
        let editor = try XCTUnwrap(vm.manualEditor)
        let drawing = [[[5,5],[5,55],[55,55],[55,5]]]
        let saved = await vm.applyManual(drawing, editor: editor)
        XCTAssertTrue(saved)
        let persisted = try await files.load(draft.id)
        XCTAssertEqual(persisted.revision, draft.revision + 1)
        XCTAssertEqual(persisted.polygons, drawing)
        XCTAssertEqual(persisted.origin, .manual)
        XCTAssertEqual(persisted.jpeg, draft.jpeg)
        XCTAssertEqual(persisted.encodedDepth, draft.encodedDepth)
        let counts = await wire.counts()
        XCTAssertEqual(counts["service/prepare"], 1); XCTAssertEqual(counts["service/run"], 1)
        XCTAssertEqual(counts["service/status"], 1)
    }

    func testManualContourSurvivesRecognitionUntilExplicitReplacement() async throws {
        let path = captureFiles(); defer { try? FileManager.default.removeItem(at: path) }
        let wire = try SessionWire(), files = LiteCaptureDraftStore(directory: path)
        let draft = try await captureFixture(wire, in: files)
        let r = try runtime(wire, SessionJournal(), captures: files); await r.identity.signIn()
        let store = LiteStore(fileURL: path.appendingPathComponent("index.json")), vm = LiteMeasureVM(native: r)
        await vm.restoreDraft(draft.id, in: store)
        let manual = [[[5,5],[5,55],[55,55],[55,5]]]
        await vm.applyManual(manual, correctionIoU: 0.7)
        let beforeArea = try XCTUnwrap(vm.estimate).surfaceAreaCm2
        await vm.recognizeNative()
        XCTAssertTrue(vm.canOfferSavedOutline)
        XCTAssertEqual(vm.polys, manual); XCTAssertTrue(vm.hasManualContour)
        XCTAssertEqual(vm.estimate?.surfaceAreaCm2, beforeArea)
        await vm.replaceWithNativeResult()
        XCTAssertNotEqual(vm.polys, manual); XCTAssertFalse(vm.hasManualContour)
        XCTAssertLessThan(try XCTUnwrap(vm.estimate).surfaceAreaCm2, beforeArea)
        let counts = await wire.counts(); XCTAssertEqual(counts["service/run"], 1)
    }
    func testRetakeKeepsBothDraftsAndRestoresManualEditExactly() async throws {
        let path = captureFiles(); defer { try? FileManager.default.removeItem(at: path) }
        let wire = try SessionWire(), files = LiteCaptureDraftStore(directory: path)
        let r = try runtime(wire, SessionJournal(), captures: files), vm = LiteMeasureVM(native: r)
        let jpeg = await wire.image()
        let image = try XCTUnwrap(UIImage(data: jpeg))
        let store = LiteStore(fileURL: path.appendingPathComponent("index.json"))
        _ = await vm.ingest(image, depth: captureDepth())
        let first = try XCTUnwrap(vm.draft)
        let manual = [[[5,5],[5,55],[55,55],[55,5]]]
        await vm.applyManual(manual, correctionIoU: 0.7)
        let before = try XCTUnwrap(vm.estimate)
        _ = await vm.ingest(image, depth: captureDepth())
        XCTAssertNotEqual(vm.draft?.id, first.id)
        await vm.reloadDrafts(in: store); XCTAssertEqual(vm.pendingCaptures.count, 2)
        await vm.restoreDraft(first.id, in: store)
        XCTAssertEqual(vm.polys, manual); XCTAssertTrue(vm.hasManualContour)
        XCTAssertEqual(vm.estimate?.surfaceAreaCm2, before.surfaceAreaCm2)
        let counts = await wire.counts(); XCTAssertEqual(counts, ["registration": 0])
    }
    func testDraftStaleEditsAndSameIDReplacementFailWithoutChangingOriginal() async throws {
        let path = captureFiles(); defer { try? FileManager.default.removeItem(at: path) }
        let wire = try SessionWire(), files = LiteCaptureDraftStore(directory: path)
        let draft = try await captureFixture(wire, in: files)
        var edited = draft; edited.polygons = [[[5,5],[5,55],[55,55],[55,5]]]
        let saved = try await files.update(edited, previous: draft)
        do { _ = try await files.update(draft, previous: draft); XCTFail("stale editor must fail") } catch { }
        do { _ = try await captureFixture(wire, in: files); XCTFail("duplicate ID must fail") } catch { }
        let current = try await files.load(draft.id); XCTAssertEqual(current, saved)
    }
    func testUnreadableDraftLibraryDoesNotPretendEmptyOrTransmit() async throws {
        let path = captureFiles(); defer { try? FileManager.default.removeItem(at: path) }
        let wire = try SessionWire(), files = LiteCaptureDraftStore(directory: path)
        let draft = try await captureFixture(wire, in: files)
        try Data("corrupt".utf8).write(to: path.appendingPathComponent(draft.id + ".enc"))
        let r = try runtime(wire, SessionJournal(), captures: files), vm = LiteMeasureVM(native: r)
        let store = LiteStore(fileURL: path.appendingPathComponent("index.json"))
        await vm.reloadDrafts(in: store); XCTAssertNotNil(vm.draftNotice)
        await vm.restoreDraft(draft.id, in: store); await vm.recognizeNative()
        XCTAssertNil(vm.draft)
        let counts = await wire.counts(); XCTAssertEqual(counts, ["registration": 0])
    }

    func testDamagedDraftAndRetiredFileDoNotHideAnIndependentCapture() async throws {
        let path = captureFiles(); defer { try? FileManager.default.removeItem(at: path) }
        let wire = try SessionWire(), files = LiteCaptureDraftStore(directory: path)
        let session = try runtime(wire, SessionJournal(), captures: files)
        let draft = try await captureFixture(wire, in: files)
        let damaged = try await files.create(jpeg: draft.jpeg, depth: captureDepth())
        let retired = try await files.create(jpeg: draft.jpeg, depth: captureDepth())
        let damagedFile = path.appendingPathComponent(damaged.id + ".enc")
        let retiredFile = path.appendingPathComponent(retired.id + ".enc")
        let original = try Data(contentsOf: damagedFile)
        let originalRetired = try Data(contentsOf: retiredFile)
        let corrupt = Data("synthetic truncated envelope".utf8)
        let store = LiteStore(fileURL: path.appendingPathComponent("index.json"))
        let vm = LiteMeasureVM(native: session, captureParticipation: { nil })
        await vm.reloadDrafts(in: store)
        XCTAssertEqual(vm.pendingCaptures.count, 3)
        try HealthDataFiles.write(corrupt, to: damagedFile)
        try HealthDataFiles.write(corrupt, to: retiredFile)
        XCTAssertTrue(store.retireCapture(retired.id, requireSavedRecord: false))
        await vm.reloadDrafts(in: store)
        XCTAssertEqual(vm.pendingCaptures.map(\.id), [draft.id])
        XCTAssertTrue(vm.draftNotice?.contains("2 筆") == true)

        await vm.restoreDraft(draft.id, in: store)
        let outline = [[[5,5],[5,55],[55,55],[55,5]]]
        await vm.applyManual(outline, correctionIoU: 0.7)
        let saved = try XCTUnwrap(vm.saveCapture(in: store, selectedWoundID: "",
            location: .init(side: "right", site: "heel")))
        defer { store.images.delete(saved.imageName); if let name = saved.depthName { store.images.delete(name) } }
        XCTAssertNil(saved.researchCapture)
        XCTAssertNil(saved.cloudSync)
        XCTAssertEqual(store.images.rawBytes(saved.imageName), draft.jpeg)
        XCTAssertEqual(store.images.rawBytes(try XCTUnwrap(saved.depthName)), draft.encodedDepth)
        XCTAssertEqual(try JSONDecoder().decode([[[Int]]].self, from: Data(try XCTUnwrap(saved.polysJson).utf8)), outline)
        let reopened = LiteMeasureVM(native: session, captureParticipation: { nil })
        await reopened.reloadDrafts(in: store)
        XCTAssertTrue(reopened.pendingCaptures.isEmpty)
        XCTAssertNotNil(reopened.draftNotice)
        XCTAssertEqual(try Data(contentsOf: damagedFile), corrupt)
        XCTAssertEqual(try Data(contentsOf: retiredFile), corrupt)
        try HealthDataFiles.write(original, to: damagedFile) // Simulate a previously unreadable file becoming readable.
        await reopened.reloadDrafts(in: store)
        XCTAssertEqual(reopened.pendingCaptures.map(\.id), [damaged.id])
        XCTAssertTrue(reopened.draftNotice?.contains("1 筆") == true)
        try HealthDataFiles.write(originalRetired, to: retiredFile)
        await reopened.reloadDrafts(in: store)
        XCTAssertNil(reopened.draftNotice)
        XCTAssertEqual(reopened.pendingCaptures.map(\.id), [damaged.id])
        XCTAssertFalse(store.captureCanResume(retired.id))
        let counts = await wire.counts()
        XCTAssertEqual(counts, ["registration": 0])
    }

    func testUnmatchedSavedMediaAndOversizedEnvelopeLeaveOtherDraftsAvailable() async throws {
        let path = captureFiles(); defer { try? FileManager.default.removeItem(at: path) }
        let wire = try SessionWire(), files = LiteCaptureDraftStore(directory: path)
        let good = try await captureFixture(wire, in: files)
        let unmatched = try await files.create(jpeg: good.jpeg, depth: captureDepth())
        let unrelated = path.appendingPathComponent(UUID().uuidString + ".enc")
        try Data([1]).write(to: unrelated)
        let handle = try FileHandle(forWritingTo: unrelated)
        try handle.truncate(atOffset: 64 * 1024 * 1024)
        try handle.close()
        let index = path.appendingPathComponent("index.json"), store = LiteStore(fileURL: index)
        XCTAssertTrue(store.add(.init(id: unmatched.id, dateISO: "2026-10-10T00:00:00Z",
            surfaceCm2: 1, projectedCm2: 1, quality: "ok", imageName: "missing-synthetic-image", source: "manual")))
        let before = try Data(contentsOf: index)
        let vm = LiteMeasureVM(native: try runtime(wire, SessionJournal(), captures: files))
        await vm.reloadDrafts(in: store)
        XCTAssertEqual(vm.pendingCaptures.map(\.id), [good.id])
        XCTAssertTrue(vm.draftNotice?.contains("2 筆") == true)
        let raw = try await files.load(unmatched.id)
        XCTAssertEqual(raw, unmatched, "Never finalize an indexed capture before its pair matches")
        XCTAssertEqual(try Data(contentsOf: index), before)
        XCTAssertEqual(try unrelated.resourceValues(forKeys: [.fileSizeKey]).fileSize, 64 * 1024 * 1024)
        let counts = await wire.counts()
        XCTAssertEqual(counts, ["registration": 0])
    }

    func testIndexReadFailureClearsPreviouslyDisplayedDraftList() async throws {
        let path = captureFiles(); defer { try? FileManager.default.removeItem(at: path) }
        let wire = try SessionWire(), files = LiteCaptureDraftStore(directory: path)
        let draft = try await captureFixture(wire, in: files)
        let vm = LiteMeasureVM(native: try runtime(wire, SessionJournal(), captures: files))
        let index = path.appendingPathComponent("index.json")
        let store = LiteStore(fileURL: index)
        await vm.reloadDrafts(in: store)
        XCTAssertEqual(vm.pendingCaptures.map(\.id), [draft.id])
        try Data("invalid index".utf8).write(to: index)
        await vm.reloadDrafts(in: store)
        XCTAssertTrue(store.needsReload)
        XCTAssertTrue(vm.pendingCaptures.isEmpty)
        XCTAssertNotNil(vm.draftNotice)
        let retained = try await files.load(draft.id)
        XCTAssertEqual(retained, draft)
    }

    func testCompletedDraftWriteWithLostAcknowledgementRetriesSameCapture() async throws {
        let path = captureFiles(); defer { try? FileManager.default.removeItem(at: path) }
        let wire = try SessionWire(), files = LiteCaptureDraftStore(directory: path, write: { data, url in
            try HealthDataFiles.write(data, to: url)
            throw LiteServiceFailure.conflict
        })
        let r = try runtime(wire, SessionJournal(), captures: files), vm = LiteMeasureVM(native: r)
        let jpeg = await wire.image()
        _ = await vm.ingest(try XCTUnwrap(UIImage(data: jpeg)), depth: captureDepth())
        XCTAssertNil(vm.draft)
        let before = try await files.inventory(saved: [], retired: []).pending
        XCTAssertEqual(before.count, 1)
        await vm.retryDraftSave()
        XCTAssertEqual(vm.draft?.id, before.first?.id)
        let after = try await files.inventory(saved: [], retired: []).pending
        XCTAssertEqual(after.count, 1)
        let counts = await wire.counts(); XCTAssertEqual(counts, ["registration": 0])
    }

    func testCorruptServiceReceiptStillAllowsLocalDraftButNeverNewRecognition() async throws {
        let path = captureFiles(); defer { try? FileManager.default.removeItem(at: path) }
        let wire = try SessionWire(), journal = SessionJournal(), files = LiteCaptureDraftStore(directory: path)
        let draft = try await captureFixture(wire, in: files)
        let r = try runtime(wire, journal, captures: files); await r.identity.signIn()
        _ = try await r.recognizeSaved(recordID: draft.id, jpeg: draft.jpeg)
        try await journal.corruptRecognition()
        let before = await wire.counts(), vm = LiteMeasureVM(native: r)
        let store = LiteStore(fileURL: path.appendingPathComponent("index.json"))
        await vm.restoreDraft(draft.id, in: store)
        XCTAssertEqual(vm.captureJPEG, draft.jpeg); XCTAssertTrue(vm.serviceUnreadable)
        await vm.applyManual([[[5,5],[5,55],[55,55],[55,5]]], correctionIoU: 0.7)
        await vm.recognizeNative(); await vm.resumePendingRecognition()
        XCTAssertNotNil(vm.estimate); XCTAssertTrue(vm.hasManualContour)
        let after = await wire.counts(); XCTAssertEqual(before, after)
        let readBack = try await files.load(draft.id); XCTAssertEqual(readBack.polygons, vm.polys)
        let id = try LiteWoundRoster.newID(for: draft.id)
        let location = LiteWoundLocation(side: "right", site: "heel")
        XCTAssertTrue(vm.saveLocallyOnly)
        let permit = try await r.woundPermit(id: id, owner: nil,
            recognitionOwner: vm.recognitionOwnerForSave, localOnly: vm.saveLocallyOnly, store: store)
        XCTAssertNil(permit)
        do {
            _ = try await r.woundPermit(id: id, owner: sessionHash, localOnly: vm.saveLocallyOnly, store: store)
            XCTFail("Do not change a linked group")
        } catch LiteWoundTrackingError.unavailable {}
        XCTAssertNil(vm.saveCapture(in: store, selectedWoundID: "", location: location,
            permit: LiteWoundPermit(id: id, account: sessionHash)))
        let local = try XCTUnwrap(vm.saveCapture(in: store, selectedWoundID: "", location: location, permit: permit))
        defer {
            store.images.delete(local.imageName)
            if let sidecar = local.depthName { store.images.delete(sidecar) }
        }
        XCTAssertNil(local.woundAccount)
        XCTAssertEqual(store.images.rawBytes(local.imageName), draft.jpeg)
        let saved = await wire.counts()
        XCTAssertEqual(saved, before)
    }

    func testUnreadableMeasurementIndexPreventsDraftRecovery() async throws {
        let path = captureFiles(); defer { try? FileManager.default.removeItem(at: path) }
        let wire = try SessionWire(), files = LiteCaptureDraftStore(directory: path)
        let draft = try await captureFixture(wire, in: files)
        let r = try runtime(wire, SessionJournal(), captures: files), vm = LiteMeasureVM(native: r)
        let index = path.appendingPathComponent("index.json")
        try Data("incomplete-index".utf8).write(to: index)
        let store = LiteStore(fileURL: index); XCTAssertTrue(store.needsReload)
        await vm.reloadDrafts(in: store); await vm.restoreDraft(draft.id, in: store)
        XCTAssertNotNil(vm.draftNotice); XCTAssertNil(vm.draft); XCTAssertNil(vm.image)
        let counts = await wire.counts(); XCTAssertEqual(counts, ["registration": 0])
        XCTAssertEqual(try Data(contentsOf: index), Data("incomplete-index".utf8))
    }

    func testConfirmedReceiptBeforeContourWriteRecoversWithoutAnotherRequest() async throws {
        let path = captureFiles(); defer { try? FileManager.default.removeItem(at: path) }
        let wire = try SessionWire(), journal = SessionJournal(), files = LiteCaptureDraftStore(directory: path)
        let draft = try await captureFixture(wire, in: files)
        let r = try runtime(wire, journal, captures: files); await r.identity.signIn()
        _ = try await r.recognizeSaved(recordID: draft.id, jpeg: draft.jpeg)
        let before = await wire.counts()
        let store = LiteStore(fileURL: path.appendingPathComponent("index.json")), vm = LiteMeasureVM(native: r)
        await vm.restoreDraft(draft.id, in: store)
        XCTAssertFalse(vm.polys.isEmpty); XCTAssertNotNil(vm.estimate)
        let applied = try await files.load(draft.id)
        await vm.restoreDraft(draft.id, in: store)
        let reapplied = try await files.load(draft.id)
        XCTAssertEqual(reapplied, applied, "Reopening a confirmed result must not invent a mask revision")
        let after = await wire.counts(); XCTAssertEqual(before, after)
    }

    func testForegroundContinuationHonorsWaitAndStopsWhenConfirmed() async throws {
        let path = captureFiles(); defer { try? FileManager.default.removeItem(at: path) }
        let wire = try SessionWire(), journal = SessionJournal(), files = LiteCaptureDraftStore(directory: path)
        let draft = try await captureFixture(wire, in: files)
        let r = try runtime(wire, journal, captures: files); await r.identity.signIn(); await wire.loseRun()
        let store = LiteStore(fileURL: path.appendingPathComponent("index.json")), vm = LiteMeasureVM(native: r)
        await vm.restoreDraft(draft.id, in: store)
        let before = await wire.counts()
        await vm.resumePendingRecognition()
        let idle = await wire.counts(); XCTAssertEqual(before, idle, "No initial cloud request without user action")
        await vm.recognizeNative(); await vm.resumePendingRecognition()
        let waiting = await wire.counts(); XCTAssertNil(waiting["service/status"])
        let resumed = try runtime(wire, journal, time: sessionTime + 6, captures: files)
        let vm2 = LiteMeasureVM(native: resumed)
        await vm2.restoreDraft(draft.id, in: store); await vm2.resumePendingRecognition()
        XCTAssertEqual(vm2.serviceResult?.note, "confirmed")
        let finished = await wire.counts()
        await vm2.resumePendingRecognition(); await vm2.resumePendingRecognition()
        let final = await wire.counts(); XCTAssertEqual(final, finished)
        XCTAssertEqual(final["service/prepare"], 1); XCTAssertEqual(final["service/run"], 1)
        XCTAssertEqual(final["service/status"], 1)
    }

    func testSavedCaptureReadbackKeepsExactPairAndInterruptedFinalizationCannotDuplicate() async throws {
        let path = captureFiles(); defer { try? FileManager.default.removeItem(at: path) }
        let wire = try SessionWire(), files = LiteCaptureDraftStore(directory: path)
        let draft = try await captureFixture(wire, in: files)
        let r = try runtime(wire, SessionJournal(), captures: files), vm = LiteMeasureVM(native: r)
        let index = path.appendingPathComponent("index.json"), store = LiteStore(fileURL: index)
        let location = LiteWoundLocation(side: "right", site: "heel")
        await vm.restoreDraft(draft.id, in: store)
        await vm.applyManual([[[5,5],[5,55],[55,55],[55,5]]], correctionIoU: 0.7)
        let saved = try XCTUnwrap(vm.saveCapture(in: store, selectedWoundID: "", location: location))
        defer { store.images.delete(saved.imageName); if let d = saved.depthName { store.images.delete(d) } }
        XCTAssertEqual(saved.id, draft.id); XCTAssertEqual(store.records.count, 1)
        XCTAssertNil(saved.cloudSync); XCTAssertTrue(saved.manuallyConfirmed == true)
        XCTAssertEqual(store.images.rawBytes(saved.imageName), draft.jpeg)
        let depth = try XCTUnwrap(store.loadDepth(try XCTUnwrap(saved.depthName), matchingImage: saved.imageName))
        XCTAssertEqual(depth.map.map(\.bitPattern), captureDepth().map.map(\.bitPattern))
        XCTAssertEqual(saved.surfaceCm2, try XCTUnwrap(vm.estimate).surfaceAreaCm2)
        XCTAssertNil(vm.saveCapture(in: store, selectedWoundID: "", location: location))
        XCTAssertEqual(vm.finishSavedCapture(in: store), draft.id); XCTAssertNil(vm.image)
        XCTAssertNil(vm.finishSavedCapture(in: store))
        let retained = try await files.load(draft.id)
        XCTAssertNil(retained.savedRecordID, "Simulated termination before draft-finalization write")
        XCTAssertEqual(retained.jpeg, draft.jpeg)
        let restartedStore = LiteStore(fileURL: index), restarted = LiteMeasureVM(native: r)
        await restarted.reloadDrafts(in: restartedStore); XCTAssertTrue(restarted.pendingCaptures.isEmpty)
        await restarted.restoreDraft(draft.id, in: restartedStore)
        XCTAssertNil(restarted.draft); XCTAssertEqual(restartedStore.records.count, 1)
        do { _ = try await files.load(draft.id); XCTFail("Recovery must finish retiring a committed capture copy") } catch { }
        XCTAssertEqual(store.images.rawBytes(saved.imageName), draft.jpeg)
    }

    func testNoChangeManualCompletionDoesNotCreateNewDraftRevision() async throws {
        let path = captureFiles(); defer { try? FileManager.default.removeItem(at: path) }
        let wire = try SessionWire(), files = LiteCaptureDraftStore(directory: path)
        let draft = try await captureFixture(wire, in: files)
        let r = try runtime(wire, SessionJournal(), captures: files), vm = LiteMeasureVM(native: r)
        let store = LiteStore(fileURL: path.appendingPathComponent("index.json"))
        let contour = [[[5,5],[5,55],[55,55],[55,5]]]
        await vm.restoreDraft(draft.id, in: store); await vm.applyManual(contour, correctionIoU: 0.7)
        let before = try await files.load(draft.id), area = vm.estimate?.surfaceAreaCm2
        await vm.applyManual(contour, correctionIoU: 1)
        let after = try await files.load(draft.id)
        XCTAssertEqual(before, after); XCTAssertEqual(vm.estimate?.surfaceAreaCm2, area)
        let counts = await wire.counts(); XCTAssertEqual(counts, ["registration": 0])
    }

    func testCommittedIndexWithLostAcknowledgementIsReadBackWithoutLosingMedia() async throws {
        let path = captureFiles(); defer { try? FileManager.default.removeItem(at: path) }
        let wire = try SessionWire(), files = LiteCaptureDraftStore(directory: path)
        let draft = try await captureFixture(wire, in: files)
        let r = try runtime(wire, SessionJournal(), captures: files), vm = LiteMeasureVM(native: r)
        let index = path.appendingPathComponent("index.json")
        let store = LiteStore(fileURL: index, writeIndex: { data, url in
            try HealthDataFiles.write(data, to: url)
            throw LiteServiceFailure.conflict
        })
        await vm.restoreDraft(draft.id, in: store)
        await vm.applyManual([[[5,5],[5,55],[55,55],[55,5]]], correctionIoU: 0.7)
        let saved = try XCTUnwrap(vm.saveCapture(in: store, selectedWoundID: "",
            location: LiteWoundLocation(side: "right", site: "heel")))
        defer { store.images.delete(saved.imageName); if let d = saved.depthName { store.images.delete(d) } }
        XCTAssertEqual(store.records.count, 1); XCTAssertEqual(vm.savedId, saved.id)
        XCTAssertEqual(store.images.rawBytes(saved.imageName), draft.jpeg)
        let sidecar = try XCTUnwrap(saved.depthName)
        XCTAssertNotNil(store.loadDepth(sidecar, matchingImage: saved.imageName))
        let finalDraft = try XCTUnwrap(vm.draft)
        await vm.markDraftSaved(finalDraft, in: store)
        let pending = try await files.inventory(saved: [], retired: []).pending
        XCTAssertTrue(pending.isEmpty)
        let encrypted = try Data(contentsOf: path.appendingPathComponent(draft.id + ".enc"))
        let receipt = try XCTUnwrap(PhiCrypto.decryptBytes(encrypted))
        XCTAssertLessThan(receipt.count, 512)
        XCTAssertNil(receipt.range(of: Data(draft.jpeg.base64EncodedString().utf8)))
        do { _ = try await files.load(draft.id); XCTFail("A saved draft is only a receipt, not a hidden photo copy") } catch { }
        await vm.markDraftSaved(finalDraft, in: store) // Idempotent finalization.
        XCTAssertEqual(store.records.count, 1)
        // End the injected write failure before exercising the normal deletion path.
        let healthyStore = LiteStore(fileURL: index)
        XCTAssertTrue(healthyStore.delete(saved))
        XCTAssertFalse(store.images.exists(saved.imageName)); XCTAssertFalse(store.images.exists(sidecar))
        let afterDeletion = try await files.inventory(saved: [], retired: []).pending
        XCTAssertTrue(afterDeletion.isEmpty, "Deleting a saved record must not resurrect its old capture")
    }

    func testFailedIndexWriteKeepsDraftAndMeasurementScreen() async throws {
        let path = captureFiles(); defer { try? FileManager.default.removeItem(at: path) }
        let wire = try SessionWire(), files = LiteCaptureDraftStore(directory: path)
        let draft = try await captureFixture(wire, in: files)
        let r = try runtime(wire, SessionJournal(), captures: files), vm = LiteMeasureVM(native: r)
        let store = LiteStore(fileURL: path.appendingPathComponent("index.json"),
                              writeIndex: { _, _ in throw LiteServiceFailure.conflict })
        await vm.restoreDraft(draft.id, in: store)
        await vm.applyManual([[[5,5],[5,55],[55,55],[55,5]]], correctionIoU: 0.7)
        XCTAssertNil(vm.saveCapture(in: store, selectedWoundID: "",
            location: LiteWoundLocation(side: "right", site: "heel")))
        XCTAssertNil(vm.finishSavedCapture(in: store)); XCTAssertTrue(store.records.isEmpty)
        XCTAssertNotNil(vm.image); XCTAssertEqual(vm.captureJPEG, draft.jpeg); XCTAssertNotNil(vm.note)
        let retained = try await files.load(draft.id)
        XCTAssertEqual(retained.jpeg, draft.jpeg); XCTAssertEqual(retained.polygons, vm.polys)
        await vm.markDraftSaved(retained, in: store)
        let stillOriginal = try await files.load(draft.id); XCTAssertEqual(stillOriginal, retained)
    }

    func testDeleteBeforeDraftFinalizationNeverResurrectsAfterRestart() async throws {
        let path = captureFiles(); defer { try? FileManager.default.removeItem(at: path) }
        let wire = try SessionWire(), files = LiteCaptureDraftStore(directory: path)
        let draft = try await captureFixture(wire, in: files), r = try runtime(wire, SessionJournal(), captures: files)
        let index = path.appendingPathComponent("index.json"), store = LiteStore(fileURL: index)
        let vm = LiteMeasureVM(native: r)
        await vm.restoreDraft(draft.id, in: store)
        await vm.applyManual([[[5,5],[5,55],[55,55],[55,5]]], correctionIoU: 0.7)
        let saved = try XCTUnwrap(vm.saveCapture(in: store, selectedWoundID: "",
            location: LiteWoundLocation(side: "right", site: "heel")))
        // Simulate termination before capture finalization, then an ordinary
        // library deletion without constructing the native session.
        XCTAssertTrue(store.delete(saved))
        let nextStore = LiteStore(fileURL: index), restarted = LiteMeasureVM(native: r)
        await restarted.reloadDrafts(in: nextStore)
        XCTAssertTrue(restarted.pendingCaptures.isEmpty)
        await restarted.restoreDraft(draft.id, in: nextStore)
        XCTAssertNil(restarted.image); XCTAssertTrue(nextStore.records.isEmpty)
        do { _ = try await files.load(draft.id); XCTFail("A deleted capture must not remain recoverable") } catch { }
        XCTAssertFalse(nextStore.add(saved))
        let counts = await wire.counts(); XCTAssertEqual(counts, ["registration": 0])
    }

    func testNativeDeleteWaitsForDraftCleanupAndRetriesWithoutCloudCalls() async throws {
        let path = captureFiles(); defer { try? FileManager.default.removeItem(at: path) }
        let wire = try SessionWire(), healthy = LiteCaptureDraftStore(directory: path)
        let draft = try await captureFixture(wire, in: healthy)
        let r = try runtime(wire, SessionJournal(), captures: healthy), vm = LiteMeasureVM(native: r)
        let store = LiteStore(fileURL: path.appendingPathComponent("index.json"))
        await vm.restoreDraft(draft.id, in: store)
        await vm.applyManual([[[5,5],[5,55],[55,55],[55,5]]], correctionIoU: 0.7)
        let saved = try XCTUnwrap(vm.saveCapture(in: store, selectedWoundID: "",
            location: LiteWoundLocation(side: "right", site: "heel")))
        defer { store.images.delete(saved.imageName); if let d = saved.depthName { store.images.delete(d) } }
        let badFiles = LiteCaptureDraftStore(directory: path, write: { _, _ in throw LiteServiceFailure.conflict })
        let failing = try runtime(wire, SessionJournal(), captures: badFiles)
        let first = await failing.deleteLocalRecord(saved, in: store)
        XCTAssertFalse(first); XCTAssertEqual(store.records.count, 1)
        XCTAssertTrue(store.images.exists(saved.imageName)); XCTAssertNotNil(store.storageError)
        let second = await r.deleteLocalRecord(saved, in: store)
        XCTAssertTrue(second); XCTAssertTrue(store.records.isEmpty)
        XCTAssertFalse(store.images.exists(saved.imageName))
        do { _ = try await healthy.load(draft.id); XCTFail("No hidden raw draft after successful deletion") } catch { }
        let counts = await wire.counts(); XCTAssertEqual(counts, ["registration": 0])
    }

    func testDiscardKeepsOtherCaptureAndFencesAnAlreadyOpenEditor() async throws {
        let path = captureFiles(); defer { try? FileManager.default.removeItem(at: path) }
        let wire = try SessionWire(), files = LiteCaptureDraftStore(directory: path)
        let first = try await captureFixture(wire, in: files)
        let second = try await files.create(jpeg: first.jpeg, depth: captureDepth())
        let r = try runtime(wire, SessionJournal(), captures: files)
        let index = path.appendingPathComponent("index.json"), store = LiteStore(fileURL: index)
        let editor = LiteMeasureVM(native: r), other = LiteMeasureVM(native: r)
        await editor.restoreDraft(first.id, in: store); await other.restoreDraft(first.id, in: store)
        await other.discardDraft(first.id, in: store)
        XCTAssertNil(other.image); XCTAssertEqual(other.pendingCaptures.map(\.id), [second.id])
        await editor.recognizeNative()
        await editor.applyManual([[[5,5],[5,55],[55,55],[55,5]]], correctionIoU: 0.7)
        XCTAssertNil(editor.saveCapture(in: store, selectedWoundID: "", location: LiteWoundLocation(side: "right", site: "heel")))
        let next = LiteMeasureVM(native: r), newStore = LiteStore(fileURL: index)
        await next.reloadDrafts(in: newStore); await next.restoreDraft(first.id, in: newStore)
        XCTAssertNil(next.image); XCTAssertEqual(next.pendingCaptures.map(\.id), [second.id])
        let retained = try await files.load(second.id); XCTAssertEqual(retained.jpeg, second.jpeg)
        let counts = await wire.counts(); XCTAssertEqual(counts, ["registration": 0])
    }

    func testDiscardPreservesCompletedServiceReceiptAndDoesNotChangeResearchConsent() async throws {
        let path = captureFiles(); defer { try? FileManager.default.removeItem(at: path) }
        let wire = try SessionWire(), journal = SessionJournal(), files = LiteCaptureDraftStore(directory: path)
        let draft = try await captureFixture(wire, in: files)
        let r = try runtime(wire, journal, captures: files); await r.identity.signIn()
        let store = LiteStore(fileURL: path.appendingPathComponent("index.json")), vm = LiteMeasureVM(native: r)
        await vm.restoreDraft(draft.id, in: store); await vm.recognizeNative()
        let id = try LiteNativeSession.captureID(recordID: draft.id)
        let before = try await r.service.storedIfPresent(id), counts = await wire.counts()
        let consent = LitePrefs.researchConsent
        await vm.discardDraft(draft.id, in: store)
        let after = try await r.service.storedIfPresent(id), finalCounts = await wire.counts()
        XCTAssertEqual(before, after); XCTAssertEqual(counts, finalCounts)
        XCTAssertEqual(finalCounts["service/run"], 1); XCTAssertEqual(LitePrefs.researchConsent, consent)
        XCTAssertNil(vm.image); XCTAssertTrue(store.records.isEmpty)
    }

    func testDiscardAcknowledgementLossRemainsPendingUntilReadBackRetry() async throws {
        let path = captureFiles(); defer { try? FileManager.default.removeItem(at: path) }
        let wire = try SessionWire(), healthy = LiteCaptureDraftStore(directory: path)
        let draft = try await captureFixture(wire, in: healthy)
        let files = LiteCaptureDraftStore(directory: path, write: { data, url in
            try HealthDataFiles.write(data, to: url); throw LiteServiceFailure.conflict
        })
        let r = try runtime(wire, SessionJournal(), captures: files), vm = LiteMeasureVM(native: r)
        let store = LiteStore(fileURL: path.appendingPathComponent("index.json"))
        await vm.restoreDraft(draft.id, in: store); await vm.discardDraft(draft.id, in: store)
        XCTAssertNotNil(vm.image); XCTAssertTrue(vm.note?.contains("尚未確認") == true)
        await vm.recognizeNative()
        await vm.discardDraft(draft.id, in: store)
        XCTAssertNil(vm.image); XCTAssertTrue(vm.pendingCaptures.isEmpty)
        let counts = await wire.counts(); XCTAssertEqual(counts, ["registration": 0])
    }
}

/// Drops the response after accepting the single media POST. Status can then
/// return that receipt to a fresh LiteStore, using a small JSON request.
private actor CaptureWire: LiteAuthenticatedTransport {
    let job: LitePendingResearchCapture, packet: LiteRawDepthPacket
    let badLookup: Bool, wrongDepth: Bool, expireFirstLookup: Bool
    var mediaPosts = 0, statusPosts = 0, sourcePosts = 0
    var mediaError: (status: Int, code: String)?
    var lookupError: (status: Int, code: String)?
    var acceptedMedia = false
    func setMediaError(_ status: Int, _ code: String) { mediaError = (status, code) }
    func setLookupError(_ status: Int, _ code: String) { lookupError = (status, code) }
    func allowMedia() { mediaError = nil }
    init(_ job: LitePendingResearchCapture, _ packet: LiteRawDepthPacket, badLookup: Bool = false,
         wrongDepth: Bool = false, expireFirstLookup: Bool = false) {
        self.job = job; self.packet = packet; self.badLookup = badLookup; self.wrongDepth = wrongDepth
        self.expireFirstLookup = expireFirstLookup
    }
    func installation() async throws -> String { job.pin.owner }
    func counts() -> [Int] { [sourcePosts, statusPosts, mediaPosts] }
    func send(_ request: URLRequest, installation: String) async throws -> (Data, HTTPURLResponse) {
        let url = try XCTUnwrap(request.url)
        let data = try XCTUnwrap(request.httpBody)
        var response: [String: Any]
        switch url.path {
        case "/api/v1/lite/service/research-source":
            XCTAssertEqual(installation, job.pin.account.installation)
            sourcePosts += 1
            let args = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            XCTAssertEqual(args["capture_id"] as? String, job.captureID)
            let claim: [String: Any] = ["schema":"lite.research-source/1","native_installation":installation,
                "account_sha256":job.pin.account.account,"research_installation":job.pin.owner,
                "consent_epoch":job.pin.epoch,"consent_version":job.pin.consentVersion,"capture_id":job.captureID,
                "image_sha256":job.imageHash,"source":"manual","operation":NSNull(),"result_sha256":NSNull()]
            response = ["claim":claim,"signature":Data(repeating: 97, count: 64).base64EncodedString()]
        case "/api/v1/lite/research/capture/status":
            XCTAssertEqual(installation, job.pin.owner)
            statusPosts += 1
            let args = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            XCTAssertEqual(args["bundle_sha256"] as? String, packet.bundleDigest)
            XCTAssertNil(data.range(of: packet.jpeg))
            if let lookupError {
                return (try JSONSerialization.data(withJSONObject: ["error": lookupError.code]),
                        HTTPURLResponse(url: url, statusCode: lookupError.status, httpVersion: nil, headerFields: nil)!)
            }
            if expireFirstLookup && statusPosts == 1 {
                return (Data(#"{"error":"research_source_expired","renew_source_only":true}"#.utf8),
                        HTTPURLResponse(url:url,statusCode:409,httpVersion:nil,headerFields:nil)!)
            }
            if acceptedMedia {
                let idJSON = try JSONSerialization.data(withJSONObject: ["lite.research-capture/1",job.pin.owner,job.pin.epoch,job.captureID],options:.withoutEscapingSlashes)
                let imageID = String(LiteServiceBytes.hash(idJSON).prefix(16))
                let raw: [String: Any] = ["schema":"lite.rgbd.receipt/1","status":"stored","registration":"not_verified",
                    "training_admission":"not_evaluated","installation_id":job.pin.owner,"capture_id":imageID,
                    "bundle_bytes":16 + packet.metadata.count + packet.jpeg.count + packet.rawDepth.count,
                    "metadata_sha256":LiteServiceBytes.hash(packet.metadata),"rgb_sha256":job.imageHash,
                    "depth_sha256":wrongDepth ? String(repeating:"0",count:64) : LiteServiceBytes.hash(packet.rawDepth),
                    "bundle_sha256":packet.bundleDigest]
                response = ["schema":"lite.research-capture.receipt/1","status":"stored","image_id":imageID,
                    "image_sha256":job.imageHash,"capture_id":job.captureID,"consent_epoch":job.pin.epoch,
                    "capture_intent_sha256":sessionHash,"raw_depth_receipt":raw,"annotation_status":"not_confirmed",
                    "registration":"not_verified","training_admission":"not_evaluated"]
            } else {
                response = ["schema":"lite.research-capture.lookup/1","status":badLookup ? "unknown" : "upload_required",
                    "capture_id":job.captureID,"image_sha256":job.imageHash,"consent_epoch":job.pin.epoch,"bundle_sha256":packet.bundleDigest]
            }
        case "/api/v1/lite/research/capture":
            XCTAssertEqual(installation, job.pin.owner)
            XCTAssertNotNil(data.range(of: packet.jpeg))
            XCTAssertNotNil(data.range(of: packet.rawDepth))
            mediaPosts += 1
            if let mediaError {
                return (try JSONSerialization.data(withJSONObject: ["error": mediaError.code]),
                        HTTPURLResponse(url: url, statusCode: mediaError.status, httpVersion: nil, headerFields: nil)!)
            }
            acceptedMedia = true
            throw URLError(.networkConnectionLost)
        default: throw LiteServiceFailure.invalidState
        }
        return (try JSONSerialization.data(withJSONObject: response),
                HTTPURLResponse(url: url,statusCode: 200,httpVersion: nil,headerFields: nil)!)
    }
}

extension LiteNativeSessionTests {
    private func researchFixture() async throws -> (URL, LiteStore, LiteRecord, LiteRawDepthPacket) {
        let path = captureFiles(), clock = { Date(timeIntervalSince1970: 1_800_010_000) }
        let store = LiteStore(fileURL: path.appendingPathComponent("index.json"), now: clock)
        let image = await (try SessionWire()).image()
        var depth = captureDepth()
        depth.captureProvenance = .init(id: UUID(), observedAt: clock())
        let packet = try LiteRawDepthPacket.make(depth: depth, jpeg: image)
        let pin = LiteResearchCapturePin(scope: .init(origin: "https://study.example", epoch: nil),
            account: .init(origin:"https://native.example",installation:String(repeating:"b",count:32),account:sessionHash),
            owner:String(repeating:"a",count:32),consentVersion:LitePrefs.consentVersion)
        let job = LitePendingResearchCapture(pin:pin,captureID:depth.captureProvenance!.id.uuidString.lowercased(),
            imageHash:LiteServiceBytes.hash(image),operation:nil,resultHash:nil,width:64,height:64)
        let record = LiteRecord(id:UUID().uuidString,dateISO:"2027-01-01T00:00:00Z",surfaceCm2:4,projectedCm2:4,
            quality:"ok",imageName:try XCTUnwrap(store.images.save(jpeg:image)),source:"manual",
            polysJson:"[[[5,5],[5,50],[50,50]]]",depthName:try XCTUnwrap(store.saveDepth(depth,matchingJPEG:image)),
            researchCapture:job, manuallyConfirmed:true)
        let saved = try XCTUnwrap(store.saveMeasurement(record,selectedWoundID:"",enteredLocation:.init(side:"right",site:"heel"),queueResearchSync:true))
        return (path, store, saved, packet)
    }
    private func cleanCapture(_ path:URL, _ store: LiteStore, _ record:LiteRecord) {
        store.images.delete(record.imageName)
        if let depth = record.depthName { store.images.delete(depth) }
        try? FileManager.default.removeItem(at:path)
    }
    private func delivery(_ job: LitePendingResearchCapture, wire: CaptureWire,
                          consent: @escaping () -> Bool = { true }) -> LiteResearchCaptureDelivery {
        LiteResearchCaptureDelivery(source: wire, currentAccount: { job.pin.account },
            researchOwner: { _ in job.pin.owner }, permits: { _ in consent() }, researchTransport: { _,_ in wire })
    }

    func testPrivacyRejectedCaptureCannotBeRetriedAfterRestart() async throws {
        for reason in ["face_detected", "research_photo_metadata"] {
            let (path, store, saved, packet) = try await researchFixture()
            defer { cleanCapture(path, store, saved) }
            let job = try XCTUnwrap(saved.researchCapture)
            let wire = CaptureWire(job, packet)
            await wire.setMediaError(400, reason)
            await delivery(job, wire: wire).resume(saved.id, store: store)
            let reopened = LiteStore(fileURL: path.appendingPathComponent("index.json"))
            let stopped = try XCTUnwrap(reopened.records.first)
            XCTAssertEqual(stopped.researchCapture?.privacyStopReason, reason)
            let status = LiteRevisionPresentation.make(record: stopped, syncing: false, consent: true, withdrawalBlocked: false)
            XCTAssertNil(status.retryTitle)
            XCTAssertNotEqual(LiteHistoryCopy(locale: Locale(identifier: "en")).revisionDetail(status), status.detail)
            XCTAssertEqual(LiteHistoryCopy(locale: Locale(identifier: "zh-Hant")).revisionDetail(status), status.detail)
            await delivery(job, wire: wire).resume(saved.id, store: reopened)
            await delivery(job, wire: wire).resume(saved.id, store: reopened, explicit: true)
            let counts = await wire.counts()
            XCTAssertEqual(counts, [1, 1, 1], reason)
            XCTAssertEqual(stopped.researchCapture?.firstRevision, job.firstRevision)
            XCTAssertNotNil(stopped.researchCapture?.encryptedTicket)
            XCTAssertNil(stopped.cloudSync)
            XCTAssertEqual(reopened.images.rawBytes(stopped.imageName), packet.jpeg)
            let depth = try XCTUnwrap(reopened.loadDepth(try XCTUnwrap(stopped.depthName), matchingImage: stopped.imageName))
            XCTAssertEqual(try LiteRawDepthPacket.make(depth: depth, jpeg: packet.jpeg).bundleDigest, packet.bundleDigest)
        }
    }

    func testUnrelatedStatusOrEndpointCannotMarkPhotoAsPrivacyRejected() async throws {
        for (lookup, code, reason) in [(true, 400, "face_detected"), (false, 503, "research_photo_metadata"),
                                        (false, 400, "invalid_research_capture"), (true, 403, "research_source_mismatch")] {
            let (path, store, saved, packet) = try await researchFixture()
            defer { cleanCapture(path, store, saved) }
            let job = try XCTUnwrap(saved.researchCapture)
            let wire = CaptureWire(job, packet)
            if lookup { await wire.setLookupError(code, reason) } else { await wire.setMediaError(code, reason) }
            await delivery(job, wire: wire).resume(saved.id, store: store)
            let record = try XCTUnwrap(store.records.first)
            let status = LiteRevisionPresentation.make(record: record, syncing: false, consent: true,
                                                       withdrawalBlocked: false, now: .distantPast)
            if code == 503 {
                XCTAssertNotNil(record.researchCapture?.retryAt)
                XCTAssertEqual(status.phase, .waiting)
            } else {
                XCTAssertNotNil(status.retryTitle)
            }
            XCTAssertNil(record.researchCapture?.privacyStopReason)
            if reason == "research_source_mismatch" { XCTAssertTrue(status.detail.contains("不符")) }
            let counts = await wire.counts()
            XCTAssertEqual(counts, [1, 1, lookup ? 0 : 1])
        }
    }

    func testLegacyPrivacyNoticesBlockManualAndScheduledRetry() async throws {
        for notice in ["照片可能包含人臉，本次研究送件已停止。",
                       "已保留手機紀錄。照片附帶研究服務無法接受的資訊，這次研究送件已停止。"] {
            let (path, store, saved, packet) = try await researchFixture()
            defer { cleanCapture(path, store, saved) }
            var legacy = saved
            legacy.researchCapture?.notice = notice
            legacy.researchCapture?.retryAt = nil
            XCTAssertTrue(store.update(legacy))
            let reopened = LiteStore(fileURL: path.appendingPathComponent("index.json"))
            let record = try XCTUnwrap(reopened.records.first)
            let job = try XCTUnwrap(record.researchCapture)
            let wire = CaptureWire(job, packet)
            let status = LiteRevisionPresentation.make(record: record, syncing: false, consent: true, withdrawalBlocked: false)
            XCTAssertNil(status.retryTitle)
            await delivery(job, wire: wire).resume(record.id, store: reopened)
            await delivery(job, wire: wire).resume(record.id, store: reopened, explicit: true)
            let counts = await wire.counts()
            XCTAssertEqual(counts, [0, 0, 0])
        }
    }

    func testOwnerOnlyDenialCanResumeWithOriginalSourceAndRecoverReceipt() async throws {
        let (path, store, saved, packet) = try await researchFixture()
        defer { cleanCapture(path, store, saved) }
        let job = try XCTUnwrap(saved.researchCapture)
        let wire = CaptureWire(job, packet)
        await wire.setMediaError(403, "lite_internal_owner_required")
        let client = delivery(job, wire: wire)
        await client.resume(saved.id, store: store)
        let denied = try XCTUnwrap(store.records.first)
        let status = LiteRevisionPresentation.make(record: denied, syncing: false, consent: true, withdrawalBlocked: false)
        XCTAssertNotNil(status.retryTitle)
        XCTAssertTrue(status.detail.contains("測試"))
        XCTAssertTrue(LiteHistoryCopy(locale: Locale(identifier: "en")).revisionDetail(status).contains("testing"))
        await wire.allowMedia()
        await client.resume(saved.id, store: store, explicit: true)
        let reopened = LiteStore(fileURL: path.appendingPathComponent("index.json"), now: { store.revisionNow.addingTimeInterval(65) })
        await client.resume(saved.id, store: reopened)
        let counts = await wire.counts()
        XCTAssertEqual(counts, [1, 3, 2])
        XCTAssertEqual(reopened.records.first?.cloudSync?.pending?.payloadJSON, job.firstRevision)
    }

    func testResearchLostReplyRestartGetsReceiptWithoutReuploadAndOrdersFirstAndEditedRevisions() async throws {
        let (path,store,saved,packet) = try await researchFixture()
        defer { cleanCapture(path,store,saved) }
        let frozen = try XCTUnwrap(saved.researchCapture)
        XCTAssertNotEqual(frozen.captureID, saved.id.lowercased())
        let wire = CaptureWire(frozen,packet)
        await delivery(frozen,wire:wire).resume(saved.id,store:store)
        XCTAssertNil(store.records.first?.cloudSync)
        XCTAssertNotNil(store.records.first?.researchCapture?.encryptedTicket)
        var edit = try XCTUnwrap(store.records.first)
        edit.surfaceCm2 = 5
        edit.polysJson = "[[[5,5],[6,45],[50,49]]]"
        XCTAssertTrue(store.update(edit))
        let reopened = LiteStore(fileURL:path.appendingPathComponent("index.json"),now:{ store.revisionNow.addingTimeInterval(65) })
        await delivery(frozen,wire:wire).resume(saved.id,store:reopened)
        let sync = try XCTUnwrap(reopened.records.first?.cloudSync)
        XCTAssertEqual(sync.pending?.payloadJSON,frozen.firstRevision)
        XCTAssertEqual(sync.binding.storageReceipt?.rawDepthReceipt?.depth_sha256,LiteServiceBytes.hash(packet.rawDepth))
        let evidence = try XCTUnwrap(reopened.records.first?.researchCapture?.encryptedReceipt)
        let confirmed = try XCTUnwrap(PhiCrypto.decryptBytes(evidence))
        XCTAssertEqual((try JSONSerialization.jsonObject(with:confirmed) as? [String:Any])?["image_id"] as? String,sync.binding.imageID)
        var revisions: [LitePendingRevision] = []
        await reopened.syncRevision(recordID:saved.id,consent:{true},bindingAllowed:{_ in true},send:{ _,revision in revisions.append(revision) })
        XCTAssertEqual(revisions.map(\.revision),[1,2])
        XCTAssertEqual(revisions.first?.payloadJSON,frozen.firstRevision)
        XCTAssertNotEqual(revisions.first?.digest,revisions.last?.digest)
        let latest = try JSONDecoder().decode(LiteRevisionPayload.self,from:Data(try XCTUnwrap(revisions.last).payloadJSON.utf8))
        XCTAssertEqual(latest.polygons,[[[5,5],[6,45],[50,49]]])
        let counts = await wire.counts()
        XCTAssertEqual(counts,[1,2,1])
        XCTAssertEqual(store.images.rawBytes(saved.imageName),packet.jpeg)
    }

    func testResearchUnknownLookupNeverSendsMediaAndWrongDepthReceiptNeverCreatesBinding() async throws {
        for bad in [true,false] {
            let (path,store,saved,packet) = try await researchFixture()
            defer { cleanCapture(path,store,saved) }
            let job = try XCTUnwrap(saved.researchCapture), wire = CaptureWire(job,packet,badLookup:bad,wrongDepth:true)
            let client = delivery(job,wire:wire)
            await client.resume(saved.id,store:store)
            let later = LiteStore(fileURL:path.appendingPathComponent("index.json"),now:{ store.revisionNow.addingTimeInterval(180) })
            await client.resume(saved.id,store:later,explicit:true)
            let counts = await wire.counts()
            XCTAssertEqual(counts,[1,2,bad ? 0 : 1])
            XCTAssertNil(later.records.first?.cloudSync)
            XCTAssertNotNil(later.records.first?.researchCapture?.notice)
        }
    }

    func testResearchWithdrawalAndDifferentAccountNeverDispatchOrRebind() async throws {
        let (path,store,saved,packet) = try await researchFixture()
        defer { cleanCapture(path,store,saved) }
        let job = try XCTUnwrap(saved.researchCapture), wire = CaptureWire(job,packet)
        await delivery(job,wire:wire,consent:{false}).resume(saved.id,store:store,explicit:true)
        let other = LiteResearchCaptureDelivery(source:wire,currentAccount:{
            .init(origin:job.pin.account.origin,installation:job.pin.account.installation,account:String(repeating:"f",count:64))
        },researchOwner:{ _ in job.pin.owner },permits:{ _ in true },researchTransport:{ _,_ in wire })
        await other.resume(saved.id,store:store,explicit:true)
        let counts = await wire.counts()
        XCTAssertEqual(counts,[0,0,0])
        XCTAssertNil(store.records.first?.cloudSync)
        XCTAssertEqual(store.records.first?.researchCapture?.firstRevision,job.firstRevision)
    }

    func testExpiredSourceRenewsBeforeSendingAnyImageBytes() async throws {
        let (path,store,saved,packet) = try await researchFixture()
        defer { cleanCapture(path,store,saved) }
        let job = try XCTUnwrap(saved.researchCapture)
        let wire = CaptureWire(job,packet,expireFirstLookup:true)
        await delivery(job,wire:wire).resume(saved.id,store:store)
        let first = await wire.counts()
        XCTAssertEqual(first,[1,1,0])
        XCTAssertNil(store.records.first?.researchCapture?.encryptedTicket)
        XCTAssertNotNil(store.records.first?.researchCapture?.signature)
        for offset in [65.0,130.0] {
            let reopened = LiteStore(fileURL:path.appendingPathComponent("index.json"),now:{ store.revisionNow.addingTimeInterval(offset) })
            await delivery(job,wire:wire).resume(saved.id,store:reopened)
        }
        let final = await wire.counts()
        XCTAssertEqual(final,[2,3,1])
        XCTAssertTrue(store.reload())
        XCTAssertNotNil(store.records.first?.cloudSync)
    }
}

extension LiteNativeSessionTests {
    func testCameraPinsResearchConsentAndUsesDepthCallbackIdentityForFirstSavedAnnotation() async throws {
        let path = captureFiles()
        defer { try? FileManager.default.removeItem(at:path) }
        let files = LiteCaptureDraftStore(directory:path), wire = try SessionWire()
        let session = try runtime(wire, SessionJournal(), captures:files)
        let owner = String(repeating:"a", count:32)
        let person = LiteDeletionContext(origin:origin.absoluteString,installation:String(repeating:"b",count:32),account:sessionHash)
        var consenting = false
        let researchOrigin = "https://study.example"
        let journal = LiteWithdrawalJournal(url:path.appendingPathComponent("withdrawal.json"))
        let participation = {
            try? LiteCaptureResearchScope.capture(server:researchOrigin,consent:consenting,journal:journal)
        }
        session.researchDelivery = LiteResearchCaptureDelivery(source:wire,currentAccount:{person},researchOwner:{_ in owner},
            permits:{ $0.permits(server:researchOrigin,consent:consenting,journal:journal) },
            researchTransport:{ _,_ in wire })
        var depth = captureDepth()
        depth.captureProvenance = .init(observedAt:Date(timeIntervalSince1970:1_800_000_000))
        let imageBytes = await wire.image()
        let image = try XCTUnwrap(UIImage(data:imageBytes))
        let store = LiteStore(fileURL:path.appendingPathComponent("index.json"))
        for consentAtCapture in [false, true] {
            consenting = consentAtCapture
            let vm = LiteMeasureVM(native:session,captureParticipation:participation)
            _ = await vm.ingest(image,depth:depth)
            let draft = try XCTUnwrap(vm.draft)
            XCTAssertEqual(draft.researchPin?.owner, consentAtCapture ? owner : nil)
            // A later opt-in must never admit a photo made before consent.
            consenting = true
            await vm.applyManual([[[5,5],[5,55],[55,55],[55,5]]], correctionIoU:0.7)
            let saved = try XCTUnwrap(vm.saveCapture(in:store,selectedWoundID:store.localTrackingID ?? "",
                                                     location:.init(side:"right",site:"heel")))
            defer { store.images.delete(saved.imageName); if let d = saved.depthName { store.images.delete(d) } }
            XCTAssertEqual(saved.researchCapture?.captureID, consentAtCapture ? depth.captureProvenance?.id.uuidString.lowercased() : nil)
            XCTAssertEqual(saved.researchCapture?.firstRevision != nil, consentAtCapture)
            XCTAssertNotEqual(saved.id.lowercased(), saved.researchCapture?.captureID)
        }
        let counts = await wire.counts()
        XCTAssertEqual(counts, ["registration":0])
    }
}

private struct AttestedSessionServer: LiteAttestTransport {
    let registration: AttestHTTPDouble
    let business: SessionWire
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        if request.url?.path.contains("/attest/") == true { return try await registration.send(request) }
        XCTAssertNotNil(request.value(forHTTPHeaderField:"X-Lite-Assertion"))
        return try await business.send(request, installation:registration.owner)
    }
}

extension LiteNativeSessionTests {
    func testBalanceUsesOneFreshStatusAndTwoSignedRequestsPerCheck() async throws {
        let api = try SessionWire(), control = AttestHTTPDouble(), device = AttestDeviceDouble()
        await api.useRegistration(control.owner)
        let client = try LiteAttestClient(origin: origin, audience: "lite-test", device: device,
            persistence: AttestMemory(), transport: AttestedSessionServer(registration: control, business: api),
            now: { Date(timeIntervalSince1970: 1000) })
        _ = try await client.registeredInstallation()
        let access = LiteSandboxAccess()
        let signed = LiteSandboxSignedTransport(client: client, access: access)
        let session = try LiteNativeSession(origin: origin, transport: signed, identityProvider: SessionApple(),
            purchaseProvider: SessionStoreKit(), journal: SessionJournal(), register: { try await client.registeredInstallation() },
            now: { Date(timeIntervalSince1970: Double(sessionTime)) })
        access.identity = session.identity
        await session.identity.signIn()
        for _ in 0..<2 {
            let before = await api.counts(), challenges = await control.challenges
            let value = try await session.personalBalance()
            let after = await api.counts(), final = await control.challenges
            XCTAssertEqual(value.remaining, 2)
            XCTAssertEqual(after["account/status", default: 0] - before["account/status", default: 0], 1)
            XCTAssertEqual(after["service/balance", default: 0] - before["service/balance", default: 0], 1)
            XCTAssertEqual(final - challenges, 2)
            XCTAssertNil(after["service/prepare"])
            XCTAssertNil(after["purchase/context"])
        }
    }

    func testSignedInDeviceRestrictionStopsAutoRetryAndKeepsTheOriginalPhoto() async throws {
        let api = try SessionWire(), journal = SessionJournal()
        let session = try runtime(api, journal)
        await session.identity.signIn()
        let id = await api.capture(), jpeg = await api.image()
        _ = try await session.service.enqueue(captureID: id, jpeg: jpeg)
        await api.denyTestAccess("service/prepare", reason: "lite_internal_owner_required")
        let r = try await session.service.resume(id) { _ in XCTFail("Must not send image"); return nil }
        XCTAssertEqual(r.note, "unavailable")
        XCTAssertTrue(r.message.contains("尚未對這部裝置開放"), r.message)
        XCTAssertTrue(r.message.contains("圈選"))
        let counts = await api.counts()
        XCTAssertNil(counts["service/run"])
    }



    func testScopedDenialSurvivesRestartWithoutPollingUntilExplicitCheck() async throws {
        let path = captureFiles(); defer { try? FileManager.default.removeItem(at: path) }
        let api = try SessionWire(), journal = SessionJournal(), files = LiteCaptureDraftStore(directory: path)
        let draft = try await captureFixture(api, in: files)
        let session = try runtime(api, journal, captures: files)
        await session.identity.signIn()
        let store = LiteStore(fileURL: path.appendingPathComponent("index.json"))
        let vm = LiteMeasureVM(native: session)
        await vm.restoreDraft(draft.id, in: store)
        await api.denyTestAccess("service/prepare", reason: "lite_internal_owner_required")
        await vm.recognizeNative(fromButton: true)
        let record = try XCTUnwrap(vm.serviceResult)
        XCTAssertEqual(record.accessDenial, .restricted)
        XCTAssertFalse(record.permitsRecentAllowance(at: Date(timeIntervalSince1970: record.retryAt)))
        let restarted = try runtime(api, journal, time: sessionTime + 10, captures: files)
        let next = LiteMeasureVM(native: restarted)
        await next.restoreDraft(draft.id, in: store)
        XCTAssertEqual(next.note, LiteTestAccessDenial.restricted.photoMessage)
        let previous = await api.counts()
        await next.resumePendingRecognition()
        await next.resumePendingRecognition()
        let later = await api.counts()
        XCTAssertEqual(later, previous)
        await api.denyTestAccess(nil, reason: "")
        await api.replyToPhotoStatus(#"{"error":"lite_operation_unknown","retry_action":"prepare","keep_local":true}"#)
        await next.recognizeNative(fromButton: true)
        let after = await api.counts()
        XCTAssertEqual(after["service/status"], 1)
        XCTAssertEqual(after["service/prepare"], 1)
        XCTAssertNil(after["service/run"])
        XCTAssertEqual(next.serviceResult?.operation, record.operation)
        XCTAssertEqual(next.serviceResult?.imageSHA256, record.imageSHA256)
        XCTAssertNil(next.serviceResult?.accessDenial)
        XCTAssertEqual(next.recognitionButtonTitle, "送出原照片繼續辨識")
    }

    func testOfferAndAllowanceExplainAccessRestrictionAndClearWhenReadmitted() async throws {
        for denial in [LiteTestAccessDenial.closed, .restricted] {
            let wire = try SessionWire(), kit = SessionStoreKit()
            let session = try runtime(wire, SessionJournal(), storeKit: kit)
            await session.identity.signIn()
            await wire.denyTestAccess("service/balance", reason: denial.rawValue)
            var statuses = [LiteOfferPlanStatus]()
            await LiteOfferPlanStatus.observe(fetch: { try await session.personalBalance() },
                checkSavedPurchase: { XCTFail("Should not request Apple status") },
                waitUntil: { _ in XCTFail("Do not poll a restriction") },
                publish: { statuses.append($0) })
            XCTAssertEqual(statuses, [.checking, .accessDenied(denial)])
            do {
                _ = try await session.measurementBalance(automatic: true)
                XCTFail("Do not display a stale balance")
            } catch { XCTAssertEqual(error as? LiteTestAccessDenial, denial) }
            await wire.denyTestAccess(nil, reason: "")
            let readmitted = try await session.personalBalance()
            XCTAssertEqual(readmitted.limit, 2)
            XCTAssertEqual(kit.buys + kit.restores, 0)
        }
    }

    func testOnlyExactAccessDenialsUseTestMessagesInBothLanguages() throws {
        let url = try XCTUnwrap(URL(string: "https://example.invalid/api/v1/lite/service/balance"))
        func reason(_ body: String, _ status: Int = 403, _ mime: String = "application/json") -> LiteTestAccessDenial? {
            LiteTestAccessDenial.match(HTTPURLResponse(url: url, statusCode: status, httpVersion: nil,
                headerFields: ["Content-Type": mime])!, body: Data(body.utf8))
        }
        let en = Locale(identifier: "en")
        for d in [LiteTestAccessDenial.restricted, .closed] {
            let ok = #"{"keep_local":true, "error":"\#(d.rawValue)"}"#
            XCTAssertEqual(reason(ok+"\n"), d)
            XCTAssertNil(reason(ok,503))
            XCTAssertNil(reason(ok,403,"text/html"))
            XCTAssertNil(reason(ok.replacingOccurrences(of: "true", with: "false")))
            XCTAssertNil(reason(ok.replacingOccurrences(of: "true", with: "true, \"keep_local\":true")))
            XCTAssertNil(reason(ok.replacingOccurrences(of: "true", with: "1")))
            XCTAssertNil(reason(ok + String(repeating: " ", count: 2049)))
            let english = LiteCaptureCopy(locale: en).message(d.photoMessage)
            XCTAssertTrue(english.contains("photo"))
            for text in [d.balanceMessage,d.beforeRestoreMessage,d.beforePaymentMessage,d.transactionMessage] {
                XCTAssertNotEqual(LiteServiceCopy.text(text, locale: en), text)
            }
        }
    }

    func testRecognitionBudgetPreservesPrepareUntilAdmissionWaitEnds() async throws {
        for path in ["account/status", "account/renew", "service/prepare"] {
            let api = try SessionWire(), journal = SessionJournal()
            await api.useRenewableSession()
            let original = try runtime(api, journal)
            await original.identity.signIn()
            let id = await api.capture(), jpeg = await api.image()
            _ = try await original.service.enqueue(captureID: id, jpeg: jpeg)
            let start = path == "account/renew" ? sessionTime + 850 : sessionTime
            let session = try runtime(api, journal, time: start)
            await api.budget(path, seconds: 57)
            let blocked = try await session.service.resume(id) { _ in XCTFail("Sent a photo during preflight"); return nil }
            XCTAssertEqual(blocked.note, "capacity", path)
            XCTAssertEqual(blocked.next, "prepare", path)
            XCTAssertEqual(blocked.retryAt, Double(start + 57), path)
            XCTAssertEqual(blocked.capacityDeadline(at: Date(timeIntervalSince1970: Double(start + 56)))?.timeIntervalSince1970,
                           blocked.retryAt, path)
            XCTAssertNil(blocked.capacityDeadline(at: Date(timeIntervalSince1970: blocked.retryAt)), path)
            var limited = blocked
            limited.note = "quota"
            XCTAssertNil(limited.capacityDeadline(at: Date(timeIntervalSince1970: Double(start))), path)
            let before = await api.counts()
            XCTAssertEqual(before["service/prepare", default: 0], path == "service/prepare" ? 1 : 0)
            XCTAssertNil(before["service/run"])
            await api.budget(nil)
            let early = try runtime(api, journal, time: start + 56)
            let waiting = try await early.service.resume(id) { _ in XCTFail("Early photo read"); return nil }
            XCTAssertTrue(waiting == blocked, path)
            let during = await api.counts()
            XCTAssertEqual(during, before, path)
            let due = try runtime(api, journal, time: start + 57)
            let done = try await due.service.resume(id) { _ in jpeg }
            XCTAssertEqual(done.note, "confirmed", path)
            XCTAssertEqual(done.operation, blocked.operation)
            let after = await api.counts()
            XCTAssertEqual(after["service/run"], 1, path)
        }
    }

    func testRecognitionBudgetNeverRepreparesAfterAnAmbiguousRun() async throws {
        let api = try SessionWire(), journal = SessionJournal()
        let session = try await balanceSession(api, journal: journal)
        let id = await api.capture(), jpeg = await api.image()
        _ = try await session.service.enqueue(captureID: id, jpeg: jpeg)
        await api.loseRun()
        let lost = try await session.service.resume(id) { _ in jpeg }
        XCTAssertNotNil(lost.requestDigest)
        await api.budget("account/status", seconds: 27)
        let due = try runtime(api, journal, time: sessionTime + 6)
        let waiting = try await due.service.resume(id, statusOnly: true) { _ in XCTFail(); return nil }
        XCTAssertEqual(waiting.note, "capacity")
        XCTAssertEqual(waiting.next, "status")
        XCTAssertEqual(waiting.retryAt, Double(sessionTime + 33))
        await api.budget(nil)
        let early = try runtime(api, journal, time: sessionTime + 32)
        let stillWaiting = try await early.service.resume(id, statusOnly: true) { _ in XCTFail(); return nil }
        XCTAssertTrue(stillWaiting == waiting)
        let retry = try runtime(api, journal, time: sessionTime + 33)
        let done = try await retry.service.resume(id, statusOnly: true) { _ in XCTFail("Status tried to read photo"); return nil }
        XCTAssertEqual(done.note, "confirmed")
        XCTAssertEqual(done.operation, lost.operation)
        let counts = await api.counts()
        XCTAssertEqual(counts["service/prepare"], 1)
        XCTAssertEqual(counts["service/run"], 1)
        XCTAssertEqual(counts["service/status"], 1)
    }

    func testPurchaseAndRestoreRespectAccountAdmissionWaitAcrossRelaunch() async throws {
        for path in ["account/status", "account/renew"] {
            for restoring in [false, true] {
                let api = try SessionWire(), journal = SessionJournal(), kit = SessionStoreKit()
                await api.useRenewableSession()
                let original = try runtime(api, journal, storeKit: kit)
                await original.identity.signIn()
                let start = sessionTime + (path == "account/renew" ? 850 : 0)
                await api.budget(path, seconds: 57)
                for offset in [0, 56, 57] {
                    let session = try runtime(api, journal, storeKit: kit, time: start + offset)
                    let account = LiteNativeSession.PurchaseAccount(generation: session.identity.generation, token: sessionToken)
                    let store = session.purchases
                    if offset == 57 { await api.budget(nil) }
                    if restoring {
                        await session.restorePurchases(for: account)
                    } else {
                        await store.loadOffer()
                        try await store.purchase(accepting: XCTUnwrap(store.offer), for: account)
                    }
                    let counts = await api.counts()
                    if offset < 57 {
                        XCTAssertEqual(store.budgetDeadline(for: account), Date(timeIntervalSince1970: Double(start + 57)), path)
                        XCTAssertTrue(store.message(for: account)?.contains(restoring ? "恢復購買" : "訂閱") == true, path)
                        XCTAssertEqual(counts[path], 1, path)
                        XCTAssertNil(counts["purchase/context"])
                        XCTAssertEqual(kit.buys + kit.restores + kit.finishes, 0)
                    } else {
                        XCTAssertNil(store.budgetDeadline(for: account))
                        XCTAssertEqual(counts["purchase/context"], 1)
                        XCTAssertEqual(counts["purchase/confirm"], 1)
                        XCTAssertEqual(kit.buys, restoring ? 0 : 1)
                        XCTAssertEqual(kit.restores, restoring ? 1 : 0)
                        XCTAssertEqual(kit.finishes, 1)
                    }
                }
            }
        }
    }

    func testPostPaymentAccountWaitResumesOnlyTheOriginalTransaction() async throws {
        let api = try SessionWire(), journal = SessionJournal(), kit = SessionStoreKit()
        let first = try runtime(api, journal, storeKit: kit)
        await first.identity.signIn()
        let account = LiteNativeSession.PurchaseAccount(generation: first.identity.generation, token: sessionToken)
        kit.beforePayment = { await api.budget("account/status", seconds: 57) }
        await first.purchases.loadOffer()
        try await first.purchases.purchase(accepting: XCTUnwrap(first.purchases.offer), for: account)
        XCTAssertTrue(kit.pending)
        XCTAssertEqual(kit.buys, 1)
        XCTAssertEqual(kit.finishes, 0)
        let started = await api.counts()
        XCTAssertEqual(started["purchase/context"], 1)
        XCTAssertNil(started["purchase/confirm"])
        XCTAssertEqual(first.purchases.budgetDeadline(for: account), Date(timeIntervalSince1970: Double(sessionTime + 57)))
        let early = try runtime(api, journal, storeKit: kit, time: sessionTime + 56)
        let retry = LiteNativeSession.PurchaseAccount(generation: early.identity.generation, token: sessionToken)
        await early.purchases.reconcile(for: retry)
        let held = await api.counts()
        XCTAssertEqual(started, held)
        XCTAssertTrue(early.purchases.message(for: retry)?.contains("核對未完成購買") == true)
        XCTAssertEqual(kit.unfinishedReads, 0)
        await api.budget(nil)
        let recovered = try runtime(api, journal, storeKit: kit, time: sessionTime + 57)
        let current = LiteNativeSession.PurchaseAccount(generation: recovered.identity.generation, token: sessionToken)
        await recovered.purchases.reconcile(for: current)
        await recovered.purchases.reconcile(for: current)
        let done = await api.counts()
        XCTAssertEqual(done["purchase/confirm"], 1)
        XCTAssertEqual(kit.buys, 1)
        XCTAssertEqual(kit.finishes, 1)
        XCTAssertFalse(kit.pending)
        XCTAssertEqual(kit.restores, 0)
    }


    func testBalanceBudgetAtAdmissionOrBalanceStopsRepeatRequests() async throws {
        for path in ["account/status", "account/renew", "service/balance"] {
            let api = try SessionWire(), kit = SessionStoreKit(), journal = SessionJournal()
            await api.useRenewableSession()
            let original = try runtime(api, journal, storeKit: kit)
            await original.identity.signIn()
            let time = path == "account/renew" ? sessionTime + 850 : sessionTime
            let session = try runtime(api, journal, storeKit: kit, time: time)
            await api.budget(path, seconds: 57)
            for _ in 0..<2 {
                do { _ = try await session.personalBalance(); XCTFail(path) }
                catch { XCTAssertEqual((error as? LiteServiceBudgetWait)?.seconds, 57, path) }
            }
            let calls = await api.counts()
            XCTAssertEqual(calls["account/renew", default: 0], path == "account/renew" ? 1 : 0, path)
            XCTAssertEqual(calls["account/status", default: 0], path == "account/renew" ? 0 : 1, path)
            XCTAssertEqual(calls["service/balance", default: 0], path == "service/balance" ? 1 : 0)
            XCTAssertEqual(kit.buys + kit.restores, 0)
        }
    }

    func testBalanceWaitExpiresWithoutPollingOrSpendingAllowance() async throws {
        final class Clock: @unchecked Sendable {
            private let lock = NSLock()
            private var elapsed = 0
            func set(_ value: Int) { lock.withLock { elapsed = value } }
            func now() -> Date { lock.withLock { Date(timeIntervalSince1970: Double(sessionTime + elapsed)) } }
        }
        let clock = Clock(), api = try SessionWire(), journal = SessionJournal()
        let session = try LiteNativeSession(origin: origin, transport: api, identityProvider: SessionApple(),
            purchaseProvider: SessionStoreKit(), journal: journal, register: { await api.register() },
            now: { clock.now() })
        await session.identity.signIn()
        let original = await journal.snapshot()
        await api.budget("service/balance", seconds: 57)
        for t in [0, 56] {
            clock.set(t)
            do { _ = try await session.personalBalance(); XCTFail() }
            catch let wait as LiteServiceBudgetWait { XCTAssertEqual(wait.seconds, 57 - t) }
            XCTAssertEqual(session.balanceRetryDeadline, Date(timeIntervalSince1970: Double(sessionTime + 57)))
        }
        clock.set(57)
        XCTAssertNil(session.balanceRetryDeadline)
        let paused = await api.counts()
        XCTAssertEqual(paused["service/balance"], 1)
        await api.budget(nil)
        let result = try await session.personalBalance()
        XCTAssertEqual(result.remaining, 2)
        let finished = await api.counts(), final = await journal.snapshot()
        XCTAssertEqual(finished["service/balance"], 2)
        XCTAssertEqual(finished["account/status"], 2)
        XCTAssertNil(finished["service/run"])
        XCTAssertEqual(final, original)
    }

    func testBalanceWaitDoesNotFollowAnotherSignedInAccount() async throws {
        let api = try SessionWire(), session = try runtime(api, SessionJournal())
        await session.identity.signIn()
        await api.budget("service/balance", seconds: 86400)
        do { _ = try await session.personalBalance(); XCTFail() }
        catch let wait as LiteServiceBudgetWait { XCTAssertEqual(wait.seconds, 86400) }
        XCTAssertNotNil(session.balanceRetryDeadline)
        await session.identity.signOut()
        XCTAssertNil(session.balanceRetryDeadline)
        let next = String(repeating: "c", count: 64)
        await api.budget(nil)
        await api.setLoginAccount(next)
        await session.identity.signIn()
        let balance = try await session.personalBalance()
        XCTAssertEqual(balance.account_sha256, next)
        XCTAssertNil(session.balanceRetryDeadline)
    }

    func testBalanceUnrelatedLimitDoesNotStartWait() async throws {
        let api = try SessionWire(), session = try runtime(api, SessionJournal())
        await session.identity.signIn()
        await api.budget("service/balance", reason: "lite_usage_limit")
        do { _ = try await session.personalBalance(); XCTFail() }
        catch { XCTAssertFalse(error is LiteServiceBudgetWait) }
        XCTAssertNil(session.balanceRetryDeadline)
    }

    func testRealSigningLaneCanCompleteRecognitionAndStopsAfterLogout() async throws {
        let api = try SessionWire(), control = AttestHTTPDouble()
        await api.useRegistration(control.owner)
        let client = try LiteAttestClient(origin: origin, audience:"lite-test",device:AttestDeviceDouble(),
            persistence:AttestMemory(),transport:AttestedSessionServer(registration:control,business:api),
            now:{ Date(timeIntervalSince1970:1000) })
        _ = try await client.registeredInstallation()
        let access = LiteSandboxAccess()
        let signed = LiteSandboxSignedTransport(client:client,access:access)
        let session = try LiteNativeSession(origin:origin,transport:signed,identityProvider:SessionApple(),
            purchaseProvider:SessionStoreKit(),journal:SessionJournal(),register:{try await client.registeredInstallation()},
            now:{ Date(timeIntervalSince1970:Double(sessionTime)) })
        access.identity = session.identity
        let completed = expectation(description:"signed service request left the signing lane")
        Task { @MainActor in
            defer { completed.fulfill() }
            do {
                await session.identity.signIn()
                let id = await api.capture(), image = await api.image()
                _ = try await session.service.enqueue(captureID:id,jpeg:image)
                let done = try await session.service.resume(id) { _ in image }
                XCTAssertEqual(done.note,"confirmed")
                XCTAssertEqual(done.accountSHA256, sessionHash)
                await session.identity.signOut()
                var req = URLRequest(url:origin.appendingPathComponent("api/v1/lite/service/balance"))
                req.httpMethod = "POST"; req.httpBody = Data("{}".utf8)
                do { _ = try await signed.send(req,installation:control.owner); XCTFail("logged out request dispatched") } catch {}
                let calls = await api.counts()
                XCTAssertEqual(calls["service/run"],1)
                XCTAssertNil(calls["service/balance"])
            } catch { XCTFail("signing flow: \(error)") }
        }
        await fulfillment(of:[completed],timeout:5)
    }
}

private extension SessionWire {
    func useRegistration(_ id:String) { owner = id }
}

private struct AttestedCaptureServer: LiteAttestTransport {
    let registration: AttestHTTPDouble
    let capture: CaptureWire
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        if request.url?.path.contains("/attest/") == true { return try await registration.send(request) }
        XCTAssertNotNil(request.value(forHTTPHeaderField:"X-Lite-Assertion"))
        return try await capture.send(request,installation:registration.owner)
    }
}

extension LiteNativeSessionTests {
    func testResearchSigningChecksOriginalOwnerWithoutWaitingOnItsOwnLane() async throws {
        let (path,store,saved,packet) = try await researchFixture()
        defer { cleanCapture(path,store,saved) }
        let job = try XCTUnwrap(saved.researchCapture), wire = CaptureWire(job,packet)
        let client = try LiteAttestClient(origin:try XCTUnwrap(URL(string:job.pin.scope.origin)),audience:"lite-test",
            device:AttestDeviceDouble(),persistence:AttestMemory(),
            transport:AttestedCaptureServer(registration:AttestHTTPDouble(),capture:wire),
            now:{Date(timeIntervalSince1970:1000)})
        let registration = try await client.registeredInstallation()
        XCTAssertEqual(registration,job.pin.owner)
        let delivery = LiteResearchCaptureDelivery(source:wire,currentAccount:{job.pin.account},researchOwner:{ _ in
            guard let owner = try await client.existingInstallation() else { throw LiteServiceFailure.conflict }
            return owner
        },permits:{ _ in true },researchTransport:{ _,scope in LiteSignedCloudTransport(client:client,consent:scope) })
        let completed = expectation(description:"signed recovery leaves original research lane")
        Task { @MainActor in
            defer { completed.fulfill() }
            await delivery.resume(saved.id,store:store)
            let reopened = LiteStore(fileURL:path.appendingPathComponent("index.json"),now:{ store.revisionNow.addingTimeInterval(65) })
            await delivery.resume(saved.id,store:reopened)
            XCTAssertNotNil(reopened.records.first?.cloudSync)
            let counts = await wire.counts()
            XCTAssertEqual(counts,[1,2,1])
        }
        await fulfillment(of:[completed],timeout:5)
    }
}

extension LiteNativeSessionTests {
    func testInFlightCompletedStatusPreservesOpenCanvasAndManualSave() async throws {
        for saveBeforeReply in [true, false] {
            let path = captureFiles(); defer { try? FileManager.default.removeItem(at: path) }
            let wire = try SessionWire(), journal = SessionJournal(), files = LiteCaptureDraftStore(directory: path)
            let draft = try await captureFixture(wire, in: files)
            let store = LiteStore(fileURL: path.appendingPathComponent("index.json"))
            let first = try runtime(wire, journal, captures: files)
            await first.identity.signIn(); await wire.loseRun()
            _ = try await first.recognizeSaved(recordID: draft.id, jpeg: draft.jpeg)
            let resumed = try runtime(wire, journal, time: sessionTime + 6, captures: files)
            let vm = LiteMeasureVM(native: resumed)
            await vm.restoreDraft(draft.id, in: store)
            let originalOperation = try XCTUnwrap(vm.serviceResult?.operation)
            let outline = [[[8,8],[8,56],[56,56],[56,8]]]
            await wire.onServiceStatus {
                XCTAssertTrue(vm.busy); XCTAssertTrue(vm.canEditOutline)
                vm.beginManualEditing()
                guard let editor = vm.manualEditor else { return XCTFail("The local canvas did not open") }
                await vm.resumePendingRecognition()
                if saveBeforeReply {
                    let saved = await vm.applyManual(outline, correctionIoU: 0.5, editor: editor)
                    XCTAssertTrue(saved)
                    vm.manualEditor = nil
                    XCTAssertTrue(vm.busy, "Saving a local outline cannot release the outstanding status call")
                }
            }
            await vm.resumePendingRecognition()
            XCTAssertFalse(vm.busy)
            XCTAssertEqual(vm.serviceResult?.operation, originalOperation)
            XCTAssertEqual(vm.serviceResult?.note, "confirmed")
            if !saveBeforeReply {
                let original = try await files.load(draft.id)
                XCTAssertEqual(original, draft, "A late cloud result cannot write under the open canvas")
                XCTAssertTrue(vm.resultApplicationPending)
                let editor = try XCTUnwrap(vm.manualEditor)
                let saved = await vm.applyManual(outline, correctionIoU: 0.5, editor: editor)
                XCTAssertTrue(saved); vm.manualEditor = nil
            }
            let saved = try await files.load(draft.id), counts = await wire.counts()
            XCTAssertEqual(saved.polygons, outline); XCTAssertEqual(saved.revision, draft.revision + 1)
            XCTAssertTrue(saved.manuallyEdited); XCTAssertEqual(saved.jpeg, draft.jpeg)
            XCTAssertEqual(counts["service/prepare"], 1); XCTAssertEqual(counts["service/run"], 1)
            XCTAssertEqual(counts["service/status"], 1)
        }
    }

    func testStatusForRetiredDraftCannotAttachToAnotherDraftWithSamePhoto() async throws {
        let path = captureFiles(); defer { try? FileManager.default.removeItem(at: path) }
        let wire = try SessionWire(), journal = SessionJournal(), files = LiteCaptureDraftStore(directory: path)
        let draft = try await captureFixture(wire, in: files)
        let other = try await files.create(jpeg: draft.jpeg, depth: draft.depth())
        let store = LiteStore(fileURL: path.appendingPathComponent("index.json"))
        let first = try runtime(wire, journal, captures: files)
        await first.identity.signIn(); await wire.loseRun()
        _ = try await first.recognizeSaved(recordID: draft.id, jpeg: draft.jpeg)
        let resumed = try runtime(wire, journal, time: sessionTime + 6, captures: files)
        let vm = LiteMeasureVM(native: resumed)
        await vm.restoreDraft(draft.id, in: store)
        await wire.onServiceStatus {
            vm.beginManualEditing()
            guard let editor = vm.manualEditor else { return XCTFail("Missing editor") }
            XCTAssertTrue(store.retireCapture(draft.id, requireSavedRecord: false))
            let saved = await vm.applyManual([[[8,8],[8,56],[56,56]]], correctionIoU: 0.5, editor: editor)
            XCTAssertFalse(saved); vm.manualEditor = nil
        }
        await vm.resumePendingRecognition()
        XCTAssertNotEqual(vm.serviceResult?.note, "confirmed")
        await vm.restoreDraft(other.id, in: store)
        XCTAssertNil(vm.serviceResult)
        let retained = try await files.load(draft.id), separate = try await files.load(other.id)
        XCTAssertEqual(retained, draft); XCTAssertEqual(separate, other)
        let original = try await resumed.service.storedIfPresent(LiteNativeSession.captureID(recordID: draft.id))
        XCTAssertEqual(original?.note, "confirmed", "The original receipt remains available for reconciliation")
    }

    func testManualEditorPausesDueStatusUntilOutlineIsStored() async throws {
        let path = captureFiles(); defer { try? FileManager.default.removeItem(at: path) }
        let wire = try SessionWire(), journal = SessionJournal(), files = LiteCaptureDraftStore(directory: path)
        let draft = try await captureFixture(wire, in: files)
        let first = try runtime(wire, journal, captures: files), store = LiteStore(fileURL: path.appendingPathComponent("index.json"))
        await first.identity.signIn()
        let initial = LiteMeasureVM(native: first)
        await initial.restoreDraft(draft.id, in: store)
        await wire.loseRun(); await initial.recognizeNative()
        let resumed = try runtime(wire, journal, time: sessionTime + 6, captures: files)
        let vm = LiteMeasureVM(native: resumed)
        await vm.restoreDraft(draft.id, in: store)
        vm.beginManualEditing()
        let editor = try XCTUnwrap(vm.manualEditor)
        await vm.resumePendingRecognition()
        let before = await wire.counts()
        XCTAssertNil(before["service/status"])
        let drawing = [[[8,8],[8,56],[56,56],[56,8]]]
        let accepted = await vm.applyManual(drawing, correctionIoU: 0.6, editor: editor)
        XCTAssertTrue(accepted)
        let saved = try await files.load(draft.id)
        XCTAssertEqual(saved.polygons, drawing); XCTAssertTrue(saved.manuallyEdited)
        vm.manualEditor = nil
        await vm.resumePendingRecognition()
        let counts = await wire.counts(), after = try await files.load(draft.id)
        XCTAssertEqual(counts["service/status"], 1); XCTAssertEqual(counts["service/run"], 1)
        XCTAssertEqual(after, saved)
    }

    func testManualEditorCanRetryExactDrawingAfterStorageFailure() async throws {
        let path = captureFiles(); defer { try? FileManager.default.removeItem(at: path) }
        let wire = try SessionWire(), flag = path.appendingPathComponent("simulate-failure")
        let files = LiteCaptureDraftStore(directory: path, write: { bytes, url in
            if FileManager.default.fileExists(atPath: flag.path) { throw LiteServiceFailure.conflict }
            try HealthDataFiles.write(bytes, to: url)
        })
        let draft = try await captureFixture(wire, in: files)
        let vm = LiteMeasureVM(native: try runtime(wire, SessionJournal(), captures: files))
        let store = LiteStore(fileURL: path.appendingPathComponent("index.json"))
        await vm.restoreDraft(draft.id, in: store)
        vm.beginManualEditing()
        let editor = try XCTUnwrap(vm.manualEditor), drawing = [[[8,8],[8,56],[56,56],[56,8]]]
        try Data().write(to: flag)
        let failed = await vm.applyManual(drawing, correctionIoU: 0.6, editor: editor)
        let original = try await files.load(draft.id)
        XCTAssertFalse(failed); XCTAssertNotNil(vm.manualSaveProblem); XCTAssertEqual(vm.manualEditor?.id, editor.id)
        XCTAssertEqual(original, draft)
        try FileManager.default.removeItem(at: flag)
        let retry = await vm.applyManual(drawing, correctionIoU: 0.6, editor: editor)
        let stored = try await files.load(draft.id)
        XCTAssertTrue(retry); XCTAssertNil(vm.manualSaveProblem)
        XCTAssertEqual(stored.polygons, drawing); XCTAssertEqual(stored.revision, draft.revision+1)
        let replay = await vm.applyManual(drawing, correctionIoU: 0.6, editor: editor)
        let retained = try await files.load(draft.id)
        XCTAssertFalse(replay); XCTAssertEqual(retained, stored)
    }

    func testStaleManualEditorCannotApplyToAnotherCapture() async throws {
        let path = captureFiles(); defer { try? FileManager.default.removeItem(at: path) }
        let wire = try SessionWire(), files = LiteCaptureDraftStore(directory: path)
        let first = try await captureFixture(wire, in: files)
        let second = try await files.create(jpeg: first.jpeg, depth: first.depth())
        let vm = LiteMeasureVM(native: try runtime(wire, SessionJournal(), captures: files))
        let store = LiteStore(fileURL: path.appendingPathComponent("index.json"))
        await vm.restoreDraft(first.id, in: store); vm.beginManualEditing()
        let old = try XCTUnwrap(vm.manualEditor)
        await vm.restoreDraft(second.id, in: store)
        let accepted = await vm.applyManual([[[8,8],[8,56],[56,56]]], correctionIoU: 0.6, editor: old)
        let retained = try await files.load(first.id), other = try await files.load(second.id)
        XCTAssertFalse(accepted); XCTAssertNotNil(vm.manualSaveProblem)
        XCTAssertEqual(retained, first); XCTAssertEqual(other, second)
    }

    func testManualEditorReadsBackExactWriteAfterLostAcknowledgement() async throws {
        let path = captureFiles(); defer { try? FileManager.default.removeItem(at: path) }
        let wire = try SessionWire(), files = LiteCaptureDraftStore(directory: path)
        let draft = try await captureFixture(wire, in: files)
        let interrupted = LiteCaptureDraftStore(directory: path, write: { bytes, url in
            try HealthDataFiles.write(bytes, to: url)
            throw LiteServiceFailure.conflict
        })
        let vm = LiteMeasureVM(native: try runtime(wire, SessionJournal(), captures: interrupted))
        let store = LiteStore(fileURL: path.appendingPathComponent("index.json"))
        await vm.restoreDraft(draft.id, in: store); vm.beginManualEditing()
        let editor = try XCTUnwrap(vm.manualEditor), drawing = [[[8,8],[8,56],[56,56]]]
        let accepted = await vm.applyManual(drawing, correctionIoU: 0.6, editor: editor)
        let saved = try await files.load(draft.id)
        XCTAssertTrue(accepted); XCTAssertNil(vm.manualSaveProblem)
        XCTAssertEqual(saved.polygons, drawing); XCTAssertEqual(saved.revision, draft.revision+1)
    }
}

extension LiteNativeSessionTests {
    func testUnchangedOutlineRequiresTheOriginalDraftRevision() async throws {
        let path = captureFiles(); defer { try? FileManager.default.removeItem(at: path) }
        let wire = try SessionWire(), files = LiteCaptureDraftStore(directory: path)
        let first = try await captureFixture(wire, in: files)
        var older = first; older.polygons = [[[8,8],[8,56],[56,56]]]
        let draft = try await files.update(older, previous: first)
        let vm = LiteMeasureVM(native: try runtime(wire, SessionJournal(), captures: files))
        await vm.restoreDraft(draft.id, in: LiteStore(fileURL: path.appendingPathComponent("index.json")))
        vm.beginManualEditing()
        let editor = try XCTUnwrap(vm.manualEditor)
        let unchanged = await vm.applyManual(draft.polygons, correctionIoU: 1, editor: editor)
        let unchangedDraft = try await files.load(draft.id)
        XCTAssertTrue(unchanged); XCTAssertEqual(unchangedDraft, draft)
        var updated = draft; updated.polygons = [[[10,10],[10,35],[35,35]]]
        let written = try await files.update(updated, previous: draft)
        let stale = await vm.applyManual(draft.polygons, correctionIoU: 1, editor: editor)
        let retained = try await files.load(draft.id)
        XCTAssertFalse(stale); XCTAssertNotNil(vm.manualSaveProblem); XCTAssertEqual(retained, written)
    }
}
extension LiteNativeSessionTests {
    private func balanceSession(_ wire: SessionWire, journal: SessionJournal = SessionJournal(),
                                apple: SessionApple? = nil, kit: SessionStoreKit? = nil) async throws -> LiteNativeSession {
        let session = try runtime(wire, journal, apple: apple, storeKit: kit)
        await session.checkExistingRegistration()
        await session.identity.signIn()
        try await observeCurrentSlotAccount(session)
        return session
    }

    private var noPhotoJob: String {
        #"{ "retry_action":"prepare", "keep_local":true, "error":"lite_operation_unknown" }"#
    }

    private func unsubmittedPhoto(_ wire: SessionWire) async throws -> (LiteNativeSession, String) {
        let journal = SessionJournal()
        let initial = try runtime(wire, journal)
        let id = await wire.capture()
        _ = try await initial.service.enqueue(captureID: id, jpeg: await wire.image())
        let interrupted = try await initial.service.resume(id) { _ in XCTFail(); return nil }
        XCTAssertEqual(interrupted.next, "status")
        let session = try runtime(wire, journal, time: sessionTime + 10)
        await session.checkExistingRegistration()
        await session.identity.signIn()
        try await observeCurrentSlotAccount(session)
        let first = try await session.measurementBalance(automatic: true)
        XCTAssertFalse(first.reused)
        return (session, id)
    }

    func testPhotoAllowanceUnknownHasNoChargeAndManualRefreshStillReadsServer() async throws {
        let wire = try SessionWire()
        let (session, id) = try await unsubmittedPhoto(wire)
        await wire.replyToPhotoStatus(noPhotoJob)
        let result = try await session.service.resume(id, statusOnly: true) { _ in XCTFail(); return nil }
        XCTAssertTrue(result.permitsRecentAllowance(at: session.identity.now()))
        for automatic in [true, true, false] {
            let value = try await session.measurementBalance(automatic: automatic)
            XCTAssertEqual(value.reused, automatic)
        }
        let calls = await wire.counts()
        XCTAssertEqual(calls["service/balance"], 2)
        XCTAssertEqual(calls["account/status"], 3)
        XCTAssertEqual(calls["service/status"], 1)
        XCTAssertNil(calls["service/prepare"])
        XCTAssertNil(calls["service/run"])
    }

    func testPhotoAllowanceUnknownCannotHideAnAmbiguousResponse() async throws {
        for (body, type, code) in [
            (noPhotoJob, "text/plain", 404), (noPhotoJob, "application/json", 502),
            (#"{"detail":"Not Found"}"#, "application/json", 404),
            (#"{"error":"lite_operation_unknown"}"#, "application/json", 404),
            (#"{"error":"lite_operation_unknown","keep_local":true,"retry_action":"run"}"#, "application/json", 404),
            (#"{"error":"lite_operation_unknown","keep_local":true,"retry_action":"prepare","other":0}"#, "application/json", 404),
            (#"{"error":"lite_operation_unknown","keep_local":true,"retry_action":"prepare","keep_local":true}"#, "application/json", 404)
        ] {
            let wire = try SessionWire()
            let (session, id) = try await unsubmittedPhoto(wire)
            await wire.replyToPhotoStatus(body, type: type, code: code)
            _ = try await session.service.resume(id, statusOnly: true) { _ in XCTFail(); return nil }
            let result = try await session.measurementBalance(automatic: true)
            XCTAssertFalse(result.reused)
            let calls = await wire.counts()
            XCTAssertEqual(calls["service/balance"], 2)
            XCTAssertNil(calls["service/run"])
        }
    }

    func testPhotoAllowanceReadDuringProbeCannotResurrectOldValue() async throws {
        let wire = try SessionWire()
        let (session, id) = try await unsubmittedPhoto(wire)
        await wire.replyToPhotoStatus(noPhotoJob)
        await wire.onServiceStatus {
            do {
                let live = try await session.measurementBalance(automatic: true)
                XCTAssertFalse(live.reused)
            } catch { XCTFail("Concurrent read unexpectedly failed") }
        }
        _ = try await session.service.resume(id, statusOnly: true) { _ in XCTFail(); return nil }
        let fresh = try await session.measurementBalance(automatic: true)
        XCTAssertFalse(fresh.reused)
        let calls = await wire.counts()
        XCTAssertEqual(calls["service/balance"], 3)
    }

    func testPhotoAllowanceConfirmedWorkNeedsLiveSettlementBeforeReuse() async throws {
        let wire = try SessionWire(), session = try await balanceSession(wire)
        _ = try await session.measurementBalance(automatic: true)
        let id = await wire.capture(), image = await wire.image()
        var local = try await session.service.enqueue(captureID: id, jpeg: image)
        let now = session.identity.now()
        XCTAssertTrue(local.permitsRecentAllowance(at: now))
        for note in ["pending", "quota", "capacity", "unavailable", "recovering", "rejected", "confirmed"] {
            local.note = note
            XCTAssertFalse(local.permitsRecentAllowance(at: now))
        }
        local.note = "local"
        local.retryAt = now.timeIntervalSince1970 + 1
        XCTAssertFalse(local.permitsRecentAllowance(at: now))
        local.retryAt = 0
        local.requestDigest = sessionHash
        XCTAssertFalse(local.permitsRecentAllowance(at: now))
        var completed = try await session.service.resume(id) { _ in image }
        XCTAssertTrue(completed.permitsRecentAllowance(at: now))
        let live = try await session.measurementBalance(automatic: true)
        let again = try await session.measurementBalance(automatic: true)
        XCTAssertFalse(live.reused)
        XCTAssertTrue(again.reused)
        completed.successQuotaState = .pending
        XCTAssertFalse(completed.permitsRecentAllowance(at: now))
        completed.successQuotaState = .used
        completed.attemptLimitReached = true
        XCTAssertFalse(completed.permitsRecentAllowance(at: now))
    }

    func testAllowanceDisplayReusesOnlyAutomaticChecksAndDoesNotWriteJournal() async throws {
        let wire = try SessionWire(), journal = SessionJournal()
        let session = try await balanceSession(wire, journal: journal)
        let rows = await journal.snapshot()
        let manual = try await session.personalBalance(forDisplayWhile: { true })
        for _ in 0..<2 {
            let shown = try await session.measurementBalance(automatic: true)
            XCTAssertTrue(shown.reused)
            XCTAssertEqual(shown.value, manual)
        }
        let once = await wire.counts()
        XCTAssertEqual(once["account/status"], 1)
        XCTAssertEqual(once["service/balance"], 1)
        let tapped = try await session.measurementBalance(automatic: false)
        XCTAssertFalse(tapped.reused)
        _ = try await session.personalBalance(forDisplayWhile: { true })
        let three = await wire.counts(), final = await journal.snapshot()
        XCTAssertEqual(three["account/status"], 3)
        XCTAssertEqual(three["service/balance"], 3)
        XCTAssertNil(three["service/prepare"])
        XCTAssertNil(three["service/run"])
        XCTAssertNil(three["purchase/context"])
        XCTAssertEqual(rows, final)
    }

    func testAllowanceDisplayRequiresFreshReadAfterReopening() async throws {
        let wire = try SessionWire(), journal = SessionJournal()
        let session = try await balanceSession(wire, journal: journal)
        _ = try await session.personalBalance(forDisplayWhile: { true })
        await session.trackPurchaseAccess(foreground: false)
        XCTAssertNil(session.purchaseObservationAccount)
        try await observeCurrentSlotAccount(session)
        let awake = try await session.measurementBalance(automatic: true)
        XCTAssertTrue(awake.reused)
        let restarted = try runtime(wire, journal)
        await restarted.checkExistingRegistration()
        try await observeCurrentSlotAccount(restarted)
        let now = try await restarted.measurementBalance(automatic: true)
        XCTAssertFalse(now.reused)
        let calls = await wire.counts()
        XCTAssertEqual(calls["service/balance"], 2)
    }

    func testAllowanceDisplayRejectsStaleFutureAndNextUTCDay() throws {
        func eligible(age: Double, untilReset: Int = 100, untilExpiry: Int = 900,
                      used: Int = 0, pending: Int = 0, capped: Bool = false, other: Bool = false) -> Bool {
            let reset = (sessionTime / 86400 + 1) * 86400, issued = reset - untilReset
            let state = LiteAccountSession(v: 1, state: "signed_in", installation: "synthetic-native-service",
                operation: String(repeating: "1", count: 32), account_sha256: sessionHash,
                app_account_token: sessionToken, expires_at: issued + untilExpiry)
            let value = LitePersonalBalance(v: 1, as_of: issued, resets_at: reset, used: used, pending: pending,
                limit: 2, remaining: max(0, 2-used-pending), account_sha256: other ? String(repeating: "c", count: 64) : sessionHash,
                attempt_limit_reached: capped, plan: .free, plusLimit: 10)
            return value.canReuseForDisplay(at: Date(timeIntervalSince1970: Double(issued) + age), session: state)
        }
        XCTAssertTrue(eligible(age: 29.99))
        XCTAssertTrue(eligible(age: 0, used: 1))
        XCTAssertFalse(eligible(age: 30))
        XCTAssertFalse(eligible(age: -1))
        XCTAssertFalse(eligible(age: 1, untilReset: 1))
        XCTAssertFalse(eligible(age: 1, untilExpiry: 61))
        XCTAssertFalse(eligible(age: 1, used: 2))
        XCTAssertFalse(eligible(age: 1, pending: 1))
        XCTAssertFalse(eligible(age: 1, capped: true))
        XCTAssertFalse(eligible(age: 1, other: true))
    }

    func testAllowanceDisplayDoesNotExtendWindowOnHit() async throws {
        final class Clock: @unchecked Sendable {
            private let lock = NSLock()
            private var elapsed = 0
            func set(_ value: Int) { lock.withLock { elapsed = value } }
            func now() -> Date { lock.withLock { Date(timeIntervalSince1970: Double(sessionTime + elapsed)) } }
        }
        let clock = Clock(), wire = try SessionWire()
        let session = try LiteNativeSession(origin: origin, transport: wire, identityProvider: SessionApple(),
            purchaseProvider: SessionStoreKit(), journal: SessionJournal(), register: { await wire.register() },
            now: { clock.now() })
        await session.checkExistingRegistration()
        await session.identity.signIn()
        try await observeCurrentSlotAccount(session)
        _ = try await session.personalBalance(forDisplayWhile: { true })
        for t in [29, 30, 31] {
            clock.set(t)
            let row = try await session.measurementBalance(automatic: true)
            XCTAssertEqual(row.reused, t == 29)
        }
        let calls = await wire.counts()
        XCTAssertEqual(calls["service/balance"], 3)
    }

    func testAllowanceDisplayRejectsOtherAccountOrNewLoginToSameAccount() async throws {
        for account in [sessionHash, String(repeating: "c", count: 64)] {
            let wire = try SessionWire(), session = try await balanceSession(wire)
            _ = try await session.personalBalance(forDisplayWhile: { true })
            await session.identity.signOut()
            await wire.setLoginAccount(account)
            await session.identity.signIn()
            try await observeCurrentSlotAccount(session)
            let row = try await session.measurementBalance(automatic: true)
            XCTAssertFalse(row.reused)
            XCTAssertEqual(row.value.account_sha256, account)
            let calls = await wire.counts()
            XCTAssertEqual(calls["service/balance"], 2)
        }
    }

    func testAllowanceDisplayRejectsLogoutWhileCheckingLocalSession() async throws {
        let wire = try SessionWire(), apple = SessionApple()
        let session = try await balanceSession(wire, apple: apple)
        _ = try await session.personalBalance(forDisplayWhile: { true })
        apple.onAuthorized = {
            apple.onAuthorized = nil
            await session.identity.signOut()
        }
        do { _ = try await session.measurementBalance(automatic: true); XCTFail("displayed after logout") }
        catch { XCTAssertNil(session.purchaseObservationAccount) }
        let calls = await wire.counts()
        XCTAssertEqual(calls["service/balance"], 1)
    }

    func testAllowanceDisplayCannotCrossDeviceRegistrationChange() async throws {
        let wire = try SessionWire(), session = try await balanceSession(wire)
        _ = try await session.personalBalance(forDisplayWhile: { true })
        await wire.changeOwner()
        do { _ = try await session.measurementBalance(automatic: true); XCTFail("displayed for another installation") }
        catch {}
        let calls = await wire.counts()
        XCTAssertEqual(calls["service/balance"], 1)
    }

    func testAllowanceDisplayFailsClosedOnCredentialRevocation() async throws {
        let wire = try SessionWire(), apple = SessionApple()
        let session = try await balanceSession(wire, apple: apple)
        _ = try await session.personalBalance(forDisplayWhile: { true })
        apple.allowed = false
        do { _ = try await session.measurementBalance(automatic: true); XCTFail("displayed after revocation") }
        catch {}
        let calls = await wire.counts()
        XCTAssertEqual(calls["service/balance"], 1)
    }

    func testAllowanceDisplayNeverMasksWaitOrRetriesDuringHold() async throws {
        let wire = try SessionWire(), session = try await balanceSession(wire)
        _ = try await session.personalBalance(forDisplayWhile: { true })
        await wire.budget("service/balance", seconds: 57)
        for automatic in [false, true, false] {
            do { _ = try await session.measurementBalance(automatic: automatic); XCTFail("ignored 429") }
            catch let wait as LiteServiceBudgetWait { XCTAssertEqual(wait.seconds, 57) }
        }
        let calls = await wire.counts()
        XCTAssertEqual(calls["service/balance"], 2)
        XCTAssertEqual(calls["account/status"], 2)
    }

    func testAllowanceDisplayDoesNotResurrectFailedExplicitCheck() async throws {
        let wire = try SessionWire(), session = try await balanceSession(wire)
        _ = try await session.personalBalance(forDisplayWhile: { true })
        await wire.failStatus()
        for manual in [true, false] {
            do { _ = try await session.measurementBalance(automatic: !manual); XCTFail("stale quota") }
            catch {}
        }
        let calls = await wire.counts()
        XCTAssertEqual(calls["service/balance"], 1)
        XCTAssertEqual(calls["account/status"], 3)
    }

    func testAllowanceDisplayAfterPurchaseOrLostConfirmationChecksServer() async throws {
        for lost in [false, true] {
            let wire = try SessionWire(), kit = SessionStoreKit()
            let session = try await balanceSession(wire, kit: kit)
            _ = try await session.personalBalance(forDisplayWhile: { true })
            if lost { await wire.loseConfirmation() }
            await session.purchases.purchaseDisplayedTestOffer()
            let row = try await session.measurementBalance(automatic: true)
            XCTAssertFalse(row.reused)
            let calls = await wire.counts()
            XCTAssertEqual(calls["service/balance"], 2)
            XCTAssertEqual(calls["purchase/confirm"], 1)
            XCTAssertEqual(kit.buys, 1)
            XCTAssertEqual(kit.finishes, lost ? 0 : 1)
        }
    }

    func testReturningToSettingsChecksOnlyTheLatestDisplayWithoutNetwork() async throws {
        let wire = try SessionWire(), session = try await balanceSession(wire)
        let empty = try await session.recentBalanceForDisplay()
        XCTAssertNil(empty)
        let first = try await session.personalBalance(forDisplayWhile: { true })
        let current = try await session.recentBalanceForDisplay()
        XCTAssertEqual(current, first)
        let calls = await wire.counts()
        XCTAssertEqual(calls["account/status"], 1)
        XCTAssertEqual(calls["service/balance"], 1)
        _ = try await session.personalBalance(forDisplayWhile: { false })
        let noLongerVisible = try await session.recentBalanceForDisplay()
        XCTAssertNil(noLongerVisible)
        let after = await wire.counts()
        XCTAssertEqual(after["service/balance"], 2)
    }

    func testReturningToSettingsNeverRestoresBalanceAfterLogoutDuringRead() async throws {
        let wire = try SessionWire(), apple = SessionApple()
        let session = try await balanceSession(wire, apple: apple)
        _ = try await session.personalBalance(forDisplayWhile: { true })
        apple.onAuthorized = {
            apple.onAuthorized = nil
            await session.identity.signOut()
        }
        let current = try? await session.recentBalanceForDisplay()
        XCTAssertNil(current)
        XCTAssertNil(session.purchaseObservationAccount)
        let calls = await wire.counts()
        XCTAssertEqual(calls["service/balance"], 1)
    }

    func testAllowanceDisplayAfterRecognitionOrLostReplyChecksServer() async throws {
        for lost in [false, true] {
            let wire = try SessionWire(), session = try await balanceSession(wire)
            _ = try await session.personalBalance(forDisplayWhile: { true })
            if lost { await wire.loseRun() }
            let id = await wire.capture(), image = await wire.image()
            _ = try await session.service.enqueue(captureID: id, jpeg: image)
            _ = try await session.service.resume(id) { _ in image }
            let stale = try await session.recentBalanceForDisplay()
            XCTAssertNil(stale)
            let before = await wire.counts()
            XCTAssertEqual(before["service/balance"], 1)
            let row = try await session.measurementBalance(automatic: true)
            XCTAssertFalse(row.reused)
            let calls = await wire.counts()
            XCTAssertEqual(calls["service/balance"], 2)
            XCTAssertEqual(calls["service/prepare"], 1)
            XCTAssertEqual(calls["service/run"], 1)
        }
    }
}

extension LiteNativeSessionTests {
    func testAllowanceDisplayDoesNotBorrowSubscriptionOrSponsorReads() async throws {
        let wire = try SessionWire(), session = try await balanceSession(wire)
        _ = try await session.personalBalance(forDisplayWhile: { true })
        _ = try await session.personalBalance()
        let result = try await session.measurementBalance(automatic: true)
        XCTAssertFalse(result.reused)
        let counts = await wire.counts()
        XCTAssertEqual(counts["account/status"], 3)
        XCTAssertEqual(counts["service/balance"], 3)
    }

    func testAllowanceDisplayRejectsReplyAfterSettingsBecomesInactive() async throws {
        let wire = try SessionWire(), session = try await balanceSession(wire)
        var active = true
        _ = try await session.personalBalance(forDisplayWhile: {
            defer { active = false }
            return active
        })
        let result = try await session.measurementBalance(automatic: true)
        XCTAssertFalse(result.reused)
        let counts = await wire.counts()
        XCTAssertEqual(counts["service/balance"], 2)
    }

    func testAllowanceDisplayCancellationInFinalJournalReadCannotSeedAnotherView() async throws {
        let wire = try SessionWire(), session = try await balanceSession(wire)
        await wire.cancelFinalBalanceRead()
        let read = Task { try await session.personalBalance(forDisplayWhile: { true }) }
        do { _ = try await read.value; XCTFail("accepted a cancelled result") }
        catch is CancellationError {}
        XCTAssertTrue(read.isCancelled)
        let result = try await session.measurementBalance(automatic: true)
        XCTAssertFalse(result.reused)
        let counts = await wire.counts()
        XCTAssertEqual(counts["service/balance"], 2)
    }

    func testAllowanceDisplayDelayedCheckCannotReplaceAChangedAccount() async throws {
        let wire = try SessionWire(), session = try await balanceSession(wire)
        _ = try await session.personalBalance(forDisplayWhile: { true })
        let next = String(repeating: "f", count: 64)
        await wire.onNextInstallation {
            await session.identity.signOut()
            await wire.setLoginAccount(next)
            await session.identity.signIn()
        }
        do { _ = try await session.measurementBalance(automatic: true); XCTFail("accepted another account") }
        catch {}
        let first = await wire.counts()
        XCTAssertEqual(first["service/balance"], 1)
        try await observeCurrentSlotAccount(session)
        let row = try await session.measurementBalance(automatic: true)
        XCTAssertFalse(row.reused)
        XCTAssertEqual(row.value.account_sha256, next)
    }
}

extension LiteNativeSessionTests {
    func testAuditNeverSignedInCanSaveLocalRecordAfterReopen() async throws {
        try await auditManualSave(cancelApple: false)
    }

    func testAuditCancelledAppleSignInCanSaveLocalRecordAfterReopen() async throws {
        try await auditManualSave(cancelApple: true)
    }

    func testCancelledFirstSignInAfterRestartKeepsBoundWoundsAndCloudAccessClosed() async throws {
        let root = captureFiles()
        defer { try? FileManager.default.removeItem(at: root) }
        let wire = try SessionWire(), apple = SessionApple()
        apple.cancelled = true
        let before = try runtime(wire, LiteServiceFileJournal(directory: root), apple: apple)
        await before.identity.signIn()
        let after = try runtime(wire, LiteServiceFileJournal(directory: root), time: sessionTime + 301)
        let id = try LiteWoundRoster.newID(for: UUID().uuidString)
        let permit = try await after.woundPermit(id: id, owner: nil)
        XCTAssertNil(permit)
        do {
            _ = try await after.woundPermit(id: id, owner: sessionHash)
            XCTFail("A bound wound was treated as local")
        } catch LiteWoundTrackingError.otherAccount {}
        let serviceAllowed = await after.identity.canUseService()
        let purchaseAccess = await after.identity.localPurchaseAccess()
        XCTAssertFalse(serviceAllowed)
        XCTAssertNil(purchaseAccess)
        let calls = await wire.counts()
        XCTAssertEqual(calls, ["registration": 0, "account/challenge": 1])
    }

    private func auditManualSave(cancelApple: Bool) async throws {
        let root = captureFiles(), index = root.appendingPathComponent("index.json")
        let drafts = root.appendingPathComponent("drafts"), journal = root.appendingPathComponent("journal")
        defer {
            let store = LiteStore(fileURL: index)
            for row in store.records {
                store.images.delete(row.imageName)
                if let depth = row.depthName { store.images.delete(depth) }
            }
            try? FileManager.default.removeItem(at: root)
        }
        let wire = try SessionWire(), apple = SessionApple()
        apple.cancelled = true
        let draft = try await captureFixture(wire, in: LiteCaptureDraftStore(directory: drafts))
        let contour = [[[5,5],[5,55],[55,55],[55,5]]]
        let id = try LiteWoundRoster.newID(for: draft.id)
        var outcomes = [String]()
        for pass in ["now", "reopen"] {
            let files = LiteCaptureDraftStore(directory: drafts)
            let session = try runtime(wire, LiteServiceFileJournal(directory: journal), apple: apple,
                                      time: sessionTime + (pass == "now" ? 0 : 301), captures: files)
            await session.checkExistingRegistration()
            XCTAssertEqual(session.registration, .confirmed)
            let store = LiteStore(fileURL: index)
            let vm = LiteMeasureVM(native: session, captureParticipation: { nil })
            if pass == "reopen", !store.records.isEmpty {
                await vm.reloadDrafts(in: store)
                XCTAssertEqual(store.records.map(\.id), [draft.id])
                let row = try XCTUnwrap(store.records.first)
                XCTAssertEqual(store.images.rawBytes(row.imageName), draft.jpeg)
                XCTAssertEqual(store.images.rawBytes(try XCTUnwrap(row.depthName)), draft.encodedDepth)
                XCTAssertNil(row.woundAccount)
                XCTAssertTrue(row.manuallyConfirmed == true)
                XCTAssertFalse(store.maySave(to: UUID().uuidString, permit: nil), "Local free slot already occupied")
                outcomes.append("reopen:readback")
                continue
            }
            let restored = await vm.restoreDraft(draft.id, in: store)
            XCTAssertTrue(restored)
            if pass == "now" {
                await vm.recognizeNative(fromButton: true)
                XCTAssertTrue(vm.showRecognitionAccount)
                if cancelApple {
                    let status = await session.signInFromSettings(returnToCapture: { XCTFail("cancel auto-closed sheet") })
                    XCTAssertEqual(status, "已取消登入；原紀錄與研究同意不變。")
                }
                vm.showRecognitionAccount = false
                await vm.recognitionAccountDismissed()
                let edited = await vm.applyManual(contour, correctionIoU: 0.7)
                XCTAssertTrue(edited)
            }
            XCTAssertEqual(vm.polys, contour)
            XCTAssertTrue(liteVerdict(try XCTUnwrap(vm.estimate)).usable)
            // Mirror LiteMeasureView.saveConfirmed for a new, unbound wound before saveCapture.
            let permit: LiteWoundPermit?
            do { permit = try await session.woundPermit(id: id, owner: nil) }
            catch {
                let retained = try await files.load(draft.id)
                XCTAssertEqual(retained.jpeg, draft.jpeg)
                XCTAssertEqual(retained.encodedDepth, draft.encodedDepth)
                XCTAssertEqual(retained.polygons, contour)
                XCTAssertTrue(store.records.isEmpty)
                outcomes.append("\(pass):woundPermit \(type(of: error)).\(error), draft retained, records=0")
                continue
            }
            XCTAssertNil(permit)
            guard store.maySave(to: id, permit: permit) else {
                outcomes.append("\(pass):maySave denied")
                continue
            }
            let row = try XCTUnwrap(vm.saveCapture(in: store, selectedWoundID: "",
                location: .init(side: "right", site: "heel"), permit: permit))
            XCTAssertEqual(row.id, draft.id)
            XCTAssertNil(row.cloudSync)
            XCTAssertNil(row.researchCapture)
            XCTAssertEqual(vm.finishSavedCapture(in: store), row.id)
            outcomes.append("\(pass):saved")
        }
        let counts = await wire.counts()
        XCTAssertEqual(counts, cancelApple ? ["registration": 0, "account/challenge": 1] : ["registration": 0])
        XCTAssertEqual(apple.calls, cancelApple ? 1 : 0)
        XCTAssertEqual(outcomes, ["now:saved", "reopen:readback"], "Manual local save after cancelling Apple=\(cancelApple)")
    }
}

extension LiteNativeSessionTests {
    func testAuditPickerAllowsSwitchAfterSecondCapturePersisted() async throws {
        try await auditPickerSwitch(failWrite: false)
    }

    func testAuditPickerProtectsUnsavedSecondCaptureOnDraftWriteFailure() async throws {
        try await auditPickerSwitch(failWrite: true)
    }

    private func auditPickerSwitch(failWrite: Bool) async throws {
        let root = captureFiles()
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("captures")
        let wire = try SessionWire(), files = LiteCaptureDraftStore(directory: folder)
        let a = try await captureFixture(wire, in: files)
        let active = failWrite
            ? LiteCaptureDraftStore(directory: folder, write: { _, _ in throw LiteServiceFailure.conflict })
            : files
        let session = try runtime(wire, SessionJournal(), captures: active)
        let store = LiteStore(fileURL: root.appendingPathComponent("index.json"))
        let vm = LiteMeasureVM(native: session, captureParticipation: { nil })
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let image = UIGraphicsImageRenderer(size: CGSize(width: 64, height: 64), format: format).image { c in
            UIColor.systemPurple.setFill()
            c.fill(CGRect(x: 0, y: 0, width: 64, height: 64))
        }
        _ = await vm.ingest(image, depth: captureDepth())
        await vm.reloadDrafts(in: store)
        let jpegB = try XCTUnwrap(vm.captureJPEG)
        XCTAssertNotEqual(jpegB, a.jpeg)
        XCTAssertNotNil(vm.depth)
        XCTAssertEqual(vm.hasUnstoredCapture, failWrite)
        XCTAssertTrue(vm.pendingCaptures.contains { $0.id == a.id })
        XCTAssertFalse(vm.busy || store.needsReload)
        let b = vm.draft
        if failWrite { XCTAssertNil(b) }
        // This is the unscoped action of the regular pending-photo menu.
        let switched = await vm.restoreDraft(a.id, in: store)
        let originalReadback = try await files.load(a.id)
        XCTAssertEqual(originalReadback, a)
        let calls = await wire.counts()
        XCTAssertEqual(calls, ["registration": 0])
        if failWrite {
            XCTAssertTrue(!switched && vm.hasUnstoredCapture && vm.draft == nil && vm.captureJPEG == jpegB,
                "B was only in memory. switched=\(switched), nowShowingA=\(vm.draft?.id == a.id), retainedB=\(vm.captureJPEG == jpegB)")
        } else {
            XCTAssertTrue(switched)
            XCTAssertEqual(vm.draft?.id, a.id)
            let storedB = try XCTUnwrap(b)
            let readB = try await files.load(storedB.id)
            XCTAssertEqual(readB.jpeg, jpegB)
            XCTAssertEqual(readB, storedB)
        }
    }
}

extension LiteNativeSessionTests {
    func testUnconfirmedPairBlocksRetakeUntilExplicitDiscard() async throws {
        let root = captureFiles()
        defer { try? FileManager.default.removeItem(at: root) }
        let files = LiteCaptureDraftStore(directory: root.appendingPathComponent("drafts"),
                                         write: { _,_ in throw LiteServiceFailure.conflict })
        let store = LiteStore(fileURL: root.appendingPathComponent("index.json"))
        let wire = try SessionWire(), session = try runtime(wire, SessionJournal(), captures: files)
        let vm = LiteMeasureVM(native: session, captureParticipation: { nil })
        let bytes = await wire.image(), photo = try XCTUnwrap(UIImage(data: bytes))
        _ = await vm.ingest(photo, depth: captureDepth())
        let id = try XCTUnwrap(vm.unsavedPairID)
        let before = try XCTUnwrap(vm.captureJPEG)
        _ = await vm.ingest(photo, depth: nil)
        XCTAssertEqual(vm.unsavedPairID, id)
        XCTAssertEqual(vm.captureJPEG, before)
        XCTAssertNotNil(vm.depth)
        await vm.discardDraft(id, in: store)
        XCTAssertNil(vm.unsavedPairID)
        XCTAssertNil(vm.captureJPEG)
        XCTAssertNil(vm.image)
        XCTAssertFalse(store.captureCanResume(id))
        _ = await vm.ingest(photo, depth: captureDepth())
        let next = try XCTUnwrap(vm.unsavedPairID)
        XCTAssertNotEqual(next, id)
        let calls = await wire.counts()
        XCTAssertEqual(calls, ["registration": 0])
    }

    func testDraftRetryRecoversSamePairAfterAcknowledgementLoss() async throws {
        let root = captureFiles()
        defer { try? FileManager.default.removeItem(at: root) }
        let files = LiteCaptureDraftStore(directory: root.appendingPathComponent("drafts"),
                                         write: { bytes, url in
            try HealthDataFiles.write(bytes, to: url)
            throw LiteServiceFailure.conflict
        })
        let store = LiteStore(fileURL: root.appendingPathComponent("index.json"))
        let wire = try SessionWire(), session = try runtime(wire, SessionJournal(), captures: files)
        let vm = LiteMeasureVM(native: session, captureParticipation: { nil })
        let bytes = await wire.image(), photo = try XCTUnwrap(UIImage(data: bytes))
        _ = await vm.ingest(photo, depth: captureDepth())
        let id = try XCTUnwrap(vm.unsavedPairID)
        let written = try await files.load(id)
        await vm.reloadDrafts(in: store)
        await vm.retryDraftSave()
        XCTAssertEqual(vm.draft, written)
        XCTAssertNil(vm.unsavedPairID)
        await vm.reloadDrafts(in: store)
        XCTAssertEqual(vm.pendingCaptures.map(\.id), [id])
        XCTAssertEqual(vm.captureJPEG, written.jpeg)
        XCTAssertTrue(store.records.isEmpty)
        let calls = await wire.counts()
        XCTAssertEqual(calls, ["registration": 0])
    }

    func testNewestLocalPreviewOnlyOpensUnfinishedDraftWithoutTransmitting() async throws {
        let root = captureFiles()
        defer { try? FileManager.default.removeItem(at: root) }
        let files = LiteCaptureDraftStore(directory: root.appendingPathComponent("drafts"))
        let wire = try SessionWire(), session = try runtime(wire, SessionJournal(), captures: files)
        let vm = LiteMeasureVM(native: session, captureParticipation: { nil })
        let store = LiteStore(fileURL: root.appendingPathComponent("index.json"))
        XCTAssertNil(vm.latestUnfinished(in: store))
        let first = try await captureFixture(wire, in: files)
        let newest = try await files.create(jpeg: first.jpeg, depth: captureDepth(),
                                            now: first.createdAt.addingTimeInterval(1))
        await vm.reloadDrafts(in: store)
        let card = try XCTUnwrap(vm.latestUnfinished(in: store))
        XCTAssertEqual(card.id, newest.id)
        let thumbnail = try await files.preview(card)
        XCTAssertEqual(try XCTUnwrap(thumbnail).outlined, false)
        XCTAssertLessThanOrEqual(try XCTUnwrap(thumbnail?.image.width), 192)
        let mismatch = try await files.preview(.init(id: card.id, createdAt: first.createdAt))
        XCTAssertNil(mismatch)
        let opened = await vm.restoreDraft(card.id, in: store)
        XCTAssertTrue(opened)
        XCTAssertNil(vm.latestUnfinished(in: store))
        XCTAssertEqual(vm.captureJPEG, newest.jpeg)
        await vm.discardDraft(card.id, in: store)
        XCTAssertEqual(vm.latestUnfinished(in: store)?.id, first.id)
        let retired = try await files.preview(card)
        XCTAssertNil(retired)
        let counts = await wire.counts()
        XCTAssertEqual(counts, ["registration": 0])
    }

    func testFilteredDraftsKeepTheFullListNumbersAndRejectStaleRows() {
        let instant = Date(timeIntervalSince1970: 1_790_000_000)
        let drafts = ["a","b","c"].map { LiteCaptureDraftSummary(id: $0, createdAt: instant) }
        let stale = LiteCaptureDraftSummary(id: drafts[0].id, createdAt: instant.addingTimeInterval(-1))
        let all = LiteDraftChoice.list(drafts)
        XCTAssertEqual(all.map(\.number), [1, 2, 3])
        let pending = LiteDraftChoice.list(drafts, matching: [drafts[2], stale, drafts[1]])
        XCTAssertEqual(pending, Array(all.dropFirst()))
        XCTAssertEqual(pending.map(\.id), ["b", "c"])
        XCTAssertTrue(LiteDraftChoice.list(drafts, matching: []).isEmpty)
    }

    func testDiscardAfterSwitchCannotRetireAnotherDraftWithTheSameTimestamp() async throws {
        let root = captureFiles()
        defer { try? FileManager.default.removeItem(at: root) }
        let files = LiteCaptureDraftStore(directory: root.appendingPathComponent("drafts"))
        let wire = try SessionWire(), session = try runtime(wire, SessionJournal(), captures: files)
        let vm = LiteMeasureVM(native: session, captureParticipation: { nil })
        let store = LiteStore(fileURL: root.appendingPathComponent("index.json"))
        let a = try await captureFixture(wire, in: files)
        let b = try await files.create(jpeg: a.jpeg, depth: captureDepth(), now: a.createdAt)
        await vm.reloadDrafts(in: store)
        XCTAssertEqual(vm.pendingCaptures.map(\.id), [a.id, b.id].sorted())
        await vm.restoreDraft(a.id, in: store)
        XCTAssertEqual(vm.draft?.id, a.id)
        await vm.restoreDraft(b.id, in: store)
        await vm.discardDisplayedDraft(a.id, in: store)
        XCTAssertEqual(vm.draft, b)
        let first = try await files.load(a.id)
        XCTAssertEqual(first, a)
        XCTAssertTrue(store.retiredCaptureIDs.isEmpty)
        await vm.discardDisplayedDraft(b.id, in: store)
        XCTAssertNil(vm.draft)
        XCTAssertEqual(store.retiredCaptureIDs, [b.id])
        XCTAssertEqual(vm.pendingCaptures.map(\.id), [a.id])
        let preserved = try await files.load(a.id)
        XCTAssertEqual(preserved, a)
        let calls = await wire.counts()
        XCTAssertEqual(calls, ["registration": 0])
    }

    func testRestoreInvalidatesWoundSelectionOnlyWhenChangingDraft() async throws {
        let root = captureFiles()
        defer { try? FileManager.default.removeItem(at: root) }
        let files = LiteCaptureDraftStore(directory: root.appendingPathComponent("drafts"))
        let wire = try SessionWire(), session = try runtime(wire, SessionJournal(), captures: files)
        let vm = LiteMeasureVM(native: session, captureParticipation: { nil })
        let store = LiteStore(fileURL: root.appendingPathComponent("index.json"))
        let a = try await captureFixture(wire, in: files)
        let b = try await files.create(jpeg: a.jpeg, depth: captureDepth(), now: a.createdAt)
        let first = await vm.restoreDraft(a.id, in: store)
        XCTAssertTrue(first)
        XCTAssertEqual(vm.draftSwitchCount, 1)
        let same = await vm.restoreDraft(a.id, in: store)
        XCTAssertTrue(same)
        let failed = await vm.restoreDraft(UUID().uuidString, in: store)
        XCTAssertFalse(failed)
        XCTAssertEqual(vm.draftSwitchCount, 1)
        let changed = await vm.restoreDraft(b.id, in: store)
        XCTAssertTrue(changed)
        XCTAssertEqual(vm.draftSwitchCount, 2)
        XCTAssertEqual(vm.draft, b)
    }

    func testMissingDepthAndLegacyCapturesStillAllowRetakes() async throws {
        let root = captureFiles()
        defer { try? FileManager.default.removeItem(at: root) }
        let files = LiteCaptureDraftStore(directory: root.appendingPathComponent("drafts"))
        let wire = try SessionWire(), session = try runtime(wire, SessionJournal(), captures: files)
        let bytes = await wire.image(), photo = try XCTUnwrap(UIImage(data: bytes))
        let native = LiteMeasureVM(native: session, captureParticipation: { nil })
        _ = await native.ingest(photo, depth: nil)
        XCTAssertNil(native.unsavedPairID)
        _ = await native.ingest(photo, depth: captureDepth())
        XCTAssertNotNil(native.draft)
        let legacy = LiteMeasureVM(captureParticipation: { nil })
        _ = await legacy.ingest(photo, depth: captureDepth())
        XCTAssertNil(legacy.unsavedPairID)
        XCTAssertNotNil(legacy.depth)
        _ = await legacy.ingest(photo, depth: nil)
        XCTAssertNil(legacy.depth)
        let calls = await wire.counts()
        XCTAssertEqual(calls, ["registration": 0])
    }
}

extension LiteNativeSessionTests {
    func testOutlineOnlyWithLiveResearchScopeKeepsOnePersonalReceiptAndNeverEnqueuesResearch() async throws {
        // The positive control prevents a missing consent pin, wrong account or a broken
        // research route from making the no-area case pass for the wrong reason.
        for outlineOnly in [false, true] {
            let root = captureFiles(), index = root.appendingPathComponent("index.json")
            let files = LiteCaptureDraftStore(directory: root.appendingPathComponent("drafts"))
            let wire = try SessionWire(), journal = SessionJournal()
            let session = try runtime(wire, journal, captures: files)
            let store = LiteStore(fileURL: index)
            defer {
                for row in store.records {
                    store.images.delete(row.imageName)
                    if let name = row.depthName { store.images.delete(name) }
                }
                try? FileManager.default.removeItem(at: root)
            }
            let identity = session.identity
            await identity.signIn()
            let person = try await identity.savedResearchContext()
            XCTAssertEqual(person.account, sessionHash)
            let study = "https://study.example"
            let owner = String(repeating: "a", count: 32)
            let withdrawal = LiteWithdrawalJournal(url: root.appendingPathComponent("withdrawal.json"))
            let participation: @MainActor () -> LiteCaptureResearchScope? = {
                try? LiteCaptureResearchScope.capture(server: study, consent: true, journal: withdrawal)
            }
            let delivery = LiteResearchCaptureDelivery(source: wire,
                currentAccount: { try await identity.savedResearchContext() },
                researchOwner: { _ in owner },
                permits: { $0.permits(server: study, consent: true, journal: withdrawal) },
                researchTransport: { _,_ in XCTFail("No study transport expected"); return wire })
            session.researchDelivery = delivery
            let scope = try XCTUnwrap(participation())
            let pinned = await delivery.pin(scope)
            let pin = try XCTUnwrap(pinned)
            XCTAssertEqual(pin.account, person)
            XCTAssertEqual(pin.owner, owner)
            XCTAssertNotEqual(pin.owner, person.installation)
            XCTAssertNotEqual(scope.origin, person.origin)

            // Match the existing completed receipt's fixed capture ID and its exact JPEG.
            let jpeg = await wire.image()
            var depth = captureDepth()
            if outlineOnly { depth.map = Array(repeating: 0, count: depth.map.count) }
            depth.captureProvenance = .init(observedAt: Date(timeIntervalSince1970: Double(sessionTime)))
            let draft = try await files.create(jpeg: jpeg, depth: depth,
                id: try XCTUnwrap(UUID(uuidString: "00000000-0000-0000-0000-000000000001")),
                now: Date(timeIntervalSince1970: Double(sessionTime)), researchPin: pin)
            let vm = LiteMeasureVM(native: session, captureParticipation: participation)
            await vm.restoreDraft(draft.id, in: store)
            await vm.recognizeNative()
            let completed = try XCTUnwrap(vm.serviceResult)
            let receipt = try XCTUnwrap(completed.reply?.receipt)
            let captureID = try LiteNativeSession.captureID(recordID: draft.id)
            XCTAssertEqual(completed.note, "confirmed")
            XCTAssertEqual(completed.next, "none")
            XCTAssertEqual(completed.operation, captureID)
            XCTAssertEqual(completed.accountSHA256, person.account)
            XCTAssertEqual(completed.installation, person.installation)
            XCTAssertEqual(completed.origin, person.origin)
            XCTAssertEqual(receipt.operation, captureID)
            XCTAssertEqual(receipt.outcome, "succeeded")
            XCTAssertNotNil(receipt.result_sha256)
            let outlined = try XCTUnwrap(vm.draft)
            XCTAssertFalse(outlined.polygons.isEmpty)
            XCTAssertEqual(outlined.researchPin, pin)
            XCTAssertEqual(vm.canSaveOutlineOnly, outlineOnly)

            let wound = try LiteWoundRoster.newID(for: draft.id)
            let permission = try await session.woundPermit(id: wound, owner: nil)
            let permit = try XCTUnwrap(permission)
            XCTAssertEqual(permit.account, person.account)
            XCTAssertTrue(store.maySave(to: wound, permit: permit))
            let prior = await wire.counts()
            XCTAssertEqual(prior["service/prepare"], 1)
            XCTAssertEqual(prior["service/run"], 1)
            XCTAssertFalse(prior.keys.contains { $0.contains("research") || $0 == "segment" })
            let saved = try XCTUnwrap(vm.saveCapture(in: store, selectedWoundID: "",
                location: .init(side: "right", site: "heel"), permit: permit, outlineOnly: outlineOnly))
            XCTAssertEqual(saved.woundID, wound)
            XCTAssertEqual(saved.woundAccount, person.account)
            XCTAssertEqual(saved.isOutlineOnly, outlineOnly)
            XCTAssertEqual(vm.finishSavedCapture(in: store), saved.id)
            await vm.markDraftSaved(outlined, in: store)
            let reopened = LiteStore(fileURL: index)
            XCTAssertEqual(reopened.records.map(\.id), [draft.id])
            let row = try XCTUnwrap(reopened.records.first)
            XCTAssertEqual(row.woundAccount, person.account)
            XCTAssertEqual(row.source, "cloud")
            XCTAssertEqual(reopened.images.rawBytes(row.imageName), jpeg)
            XCTAssertEqual(reopened.images.rawBytes(try XCTUnwrap(row.depthName)), draft.encodedDepth)
            XCTAssertNil(row.cloudSync)
            if outlineOnly {
                XCTAssertNil(row.researchCapture)
                XCTAssertNil(row.areaSeries)
                XCTAssertNil(try row.revisionJSON(width: 64, height: 64))
                XCTAssertTrue(reopened.duePendingRevisionIDs.isEmpty)
                await delivery.resume(row.id, store: reopened)
                await delivery.resume(row.id, store: reopened, explicit: true)
                await reopened.syncRevision(recordID: row.id, consent: { true }, bindingAllowed: { _ in true },
                                            send: { _,_ in XCTFail("No annotation retry expected") })
                let resumed = LiteMeasureVM(native: session, captureParticipation: participation)
                await resumed.reloadDrafts(in: reopened)
                XCTAssertFalse(resumed.pendingCaptures.contains(where: { $0.id == draft.id }))
                XCTAssertNil(reopened.records.first?.researchCapture)
                XCTAssertNil(reopened.records.first?.cloudSync)
            } else {
                let job = try XCTUnwrap(row.researchCapture)
                XCTAssertEqual(job.pin, pin)
                XCTAssertEqual(job.operation, receipt.operation)
                XCTAssertEqual(job.resultHash, receipt.result_sha256)
                XCTAssertNotNil(job.firstRevision)
            }
            XCTAssertEqual(participation(), scope)
            let restarted = try runtime(wire, journal, captures: files)
            let after = try await restarted.service.stored(captureID)
            XCTAssertEqual(after, completed)
            XCTAssertEqual(after.reply?.receipt, receipt)
            let final = await wire.counts()
            XCTAssertEqual(final, prior)
        }
    }
}

extension LiteNativeSessionTests {
    func testRejectedLoginStopsReplayThenAllowsOriginalAccountOnNextTap() async throws {
        for restore in [false, true] {
            let wire = try SessionWire(), apple = SessionApple(), kit = SessionStoreKit(), journal = SessionJournal()
            let original = try runtime(wire, journal, apple: apple, storeKit: kit)
            await wire.denyTestAccess("account/confirm", reason: "lite_sign_in_required", status: 401)
            if restore {
                await original.prepareForPurchase(.restore)
                XCTAssertTrue(original.presentationPurchasePreparation(locale:Locale(identifier:"en")).contains("original Apple Account"))
            } else {
                let feedback = await original.signInFromSettings(returnToCapture: { XCTFail() })
                XCTAssertTrue(try XCTUnwrap(feedback).contains("原來的 Apple 帳號"))
            }
            let saved = await journal.snapshot()
            let check = try JSONDecoder().decode(LiteAccountCheckpoint.self, from:XCTUnwrap(saved.values.first))
            XCTAssertEqual(check.phase,"reauthenticate")
            XCTAssertNil(check.credential)
            XCTAssertNil(check.session)
            let next = try runtime(wire, journal, apple: apple, storeKit: kit)
            await next.identity.retry()
            let rejected = await wire.counts()
            XCTAssertEqual(rejected["account/confirm"],1)
            XCTAssertEqual(apple.calls,1)
            await wire.denyTestAccess(nil,reason:"")
            var returned = false
            let response = await next.signInFromSettings(returnToCapture:{returned = true})
            XCTAssertTrue(returned)
            XCTAssertEqual(response,"已登入個人服務。")
            let final = await wire.counts()
            XCTAssertEqual(apple.calls,2)
            XCTAssertEqual(final["account/challenge"],2)
            XCTAssertEqual(final["account/confirm"],2)
            XCTAssertNil(final["service/run"])
            XCTAssertNil(final["purchase/context"])
            XCTAssertEqual(kit.buys + kit.restores,0)
        }
    }
}

extension LiteNativeSessionTests {
    func testKnownReservationReturningUnknownDropsCachedBalance() async throws {
        let wire = try SessionWire(), journal = SessionJournal()
        let first = try runtime(wire,journal)
        await first.identity.signIn()
        await wire.loseRun()
        let id = await wire.capture(), jpeg = await wire.image()
        _ = try await first.service.enqueue(captureID:id,jpeg:jpeg)
        let waiting = try await first.service.resume(id) { _ in jpeg }
        XCTAssertNotNil(waiting.requestDigest)
        let reopened = try runtime(wire,journal,time:sessionTime+10)
        await reopened.checkExistingRegistration()
        try await observeCurrentSlotAccount(reopened)
        let original = try await reopened.measurementBalance(automatic:true)
        let cache = try await reopened.measurementBalance(automatic:true)
        XCTAssertFalse(original.reused)
        XCTAssertTrue(cache.reused)
        await wire.replyToPhotoStatus(noPhotoJob)
        let result = try await reopened.service.resume(id,statusOnly:true) { _ in XCTFail(); return nil }
        XCTAssertEqual(result.requestDigest,waiting.requestDigest)
        XCTAssertNotEqual(result.next,"prepare")
        let checked = try await reopened.measurementBalance(automatic:true)
        XCTAssertFalse(checked.reused)
        let calls = await wire.counts()
        XCTAssertEqual(calls["service/balance"],2)
        XCTAssertEqual(calls["service/run"],1)
        XCTAssertEqual(calls["service/status"],1)
        XCTAssertEqual(calls["service/prepare"],1)
    }
}

extension LiteNativeSessionTests {
    func testUnavailablePhotoStatusWaitsForTapAcrossReopenAndOnlyReadsOriginal() async throws {
        let path = captureFiles(); defer { try? FileManager.default.removeItem(at: path) }
        let wire = try SessionWire(), journal = SessionJournal(), files = LiteCaptureDraftStore(directory: path)
        let draft = try await captureFixture(wire, in: files)
        let store = LiteStore(fileURL: path.appendingPathComponent("index.json"))
        let first = try runtime(wire, journal, captures: files)
        await first.identity.signIn()
        await wire.loseRun()
        let started = try await first.recognizeSaved(recordID: draft.id, jpeg: draft.jpeg)
        XCTAssertEqual(started.next, "status")
        await wire.replyToPhotoStatus(#"{"error":"lite_operation_unconfirmed","retry_action":"status","keep_local":true}"#, code: 503)
        let resumed = try runtime(wire, journal, time: sessionTime + 6, captures: files)
        let vm = LiteMeasureVM(native: resumed)
        await vm.restoreDraft(draft.id, in: store)
        await vm.resumePendingRecognition()
        let held = try XCTUnwrap(vm.serviceResult)
        XCTAssertEqual(held.next, "status")
        XCTAssertEqual(held.operation, started.operation)
        XCTAssertEqual(held.retryAt, Double(sessionTime + 11))
        XCTAssertTrue(held.requiresManualStatusCheck)
        XCTAssertEqual(vm.recognitionButtonTitle, "查詢這次辨識結果")
        let before = await wire.counts()
        XCTAssertEqual(before["service/status"], 1)
        for seconds in [11, 16, 21, 26, 31] {
            let session = try runtime(wire, journal, time: sessionTime + seconds, captures: files)
            let reopened = LiteMeasureVM(native: session)
            await reopened.restoreDraft(draft.id, in: store)
            await reopened.resumePendingRecognition()
        }
        let paused = await wire.counts()
        XCTAssertEqual(before, paused, "No background status or account traffic when the service cannot confirm this job")
        await wire.useSavedStatusAgain()
        let recovered = try runtime(wire, journal, time: sessionTime + 36, captures: files)
        let next = LiteMeasureVM(native: recovered)
        await next.restoreDraft(draft.id, in: store)
        await next.recognizeNative(fromButton: true, queryOperation: started.operation)
        XCTAssertEqual(next.serviceResult?.note, "confirmed")
        XCTAssertEqual(next.serviceResult?.operation, started.operation)
        XCTAssertEqual(next.serviceResult?.requestDigest, started.requestDigest)
        XCTAssertEqual(next.draft?.jpeg, draft.jpeg)
        XCTAssertEqual(next.draft?.encodedDepth, draft.encodedDepth)
        let after = await wire.counts()
        XCTAssertEqual(after["service/prepare"], 1)
        XCTAssertEqual(after["service/run"], 1)
        XCTAssertEqual(after["service/status"], 2)
    }
}

extension LiteNativeSessionTests {
    private func interruptedPhoto() async throws -> (SessionWire, SessionJournal, LiteCaptureDraftStore, LiteCaptureDraft, LiteStore) {
        let path = captureFiles()
        let wire = try SessionWire(), journal = SessionJournal(), files = LiteCaptureDraftStore(directory: path)
        let draft = try await captureFixture(wire, in: files)
        let store = LiteStore(fileURL: path.appendingPathComponent("index.json"))
        let first = try runtime(wire, journal, captures: files)
        await first.identity.signIn()
        await wire.loseRun()
        let started = try await first.recognizeSaved(recordID: draft.id, jpeg: draft.jpeg)
        XCTAssertEqual(started.next, "status")
        XCTAssertNotNil(started.requestDigest)
        addTeardownBlock { try? FileManager.default.removeItem(at: path) }
        return (wire, journal, files, draft, store)
    }

    func testAccountOutageDuringManualRecheckDoesNotResumeAutomaticRequests() async throws {
        let (wire, journal, files, draft, store) = try await interruptedPhoto()
        await wire.replyToPhotoStatus(#"{"error":"lite_operation_unconfirmed"}"#, code: 503)
        func reopen(_ offset: Int) async throws -> LiteMeasureVM {
            let session = try runtime(wire, journal, time: sessionTime + offset, captures: files)
            let vm = LiteMeasureVM(native: session)
            await vm.restoreDraft(draft.id, in: store)
            return vm
        }
        let initial = try await reopen(6)
        await initial.resumePendingRecognition()
        let held = try XCTUnwrap(initial.serviceResult)
        XCTAssertTrue(held.requiresManualStatusCheck)
        await wire.failStatus()
        let checking = try await reopen(12)
        await checking.recognizeNative(fromButton: true, queryOperation: held.operation)
        let prior = await wire.counts()
        XCTAssertEqual(prior["service/status"], 1)
        for t in [18, 24, 30] {
            let vm = try await reopen(t)
            await vm.resumePendingRecognition()
            XCTAssertEqual(vm.recognitionButtonTitle, "查詢這次辨識結果")
            XCTAssertEqual(vm.serviceResult?.requestDigest, held.requestDigest)
            XCTAssertEqual(vm.draft, draft)
        }
        let after = await wire.counts()
        XCTAssertEqual(after, prior)
    }

    func testStatusHTMLAfterLostRunOnlyOffersOriginalStatusAgain() async throws {
        for code in [200, 202, 404, 502, 504] {
            let (wire, journal, files, draft, store) = try await interruptedPhoto()
            await wire.replyToPhotoStatus("<html>Unavailable</html>", type: "text/html", code: code)
            let r = try runtime(wire, journal, time: sessionTime + 6, captures: files)
            let vm = LiteMeasureVM(native: r)
            await vm.restoreDraft(draft.id, in: store)
            let before = try XCTUnwrap(vm.serviceResult)
            await vm.resumePendingRecognition()
            let held = try XCTUnwrap(vm.serviceResult)
            XCTAssertTrue(held.requiresManualStatusCheck, "HTTP \(code)")
            XCTAssertEqual(held.next, "status", "HTTP \(code)")
            XCTAssertEqual(held.requestDigest, before.requestDigest)
            XCTAssertEqual(held.expectedAccount, before.expectedAccount)
            XCTAssertEqual(held.reply, before.reply)
            guard held.requiresManualStatusCheck else { continue }
            await wire.useSavedStatusAgain()
            let next = try runtime(wire, journal, time: sessionTime + 12, captures: files)
            let resumed = LiteMeasureVM(native: next)
            await resumed.restoreDraft(draft.id, in: store)
            await resumed.resumePendingRecognition()
            let quiet = await wire.counts()
            XCTAssertEqual(quiet["service/status"], 1)
            await resumed.recognizeNative(fromButton: true, queryOperation: before.operation)
            XCTAssertEqual(resumed.serviceResult?.note, "confirmed")
            XCTAssertEqual(resumed.serviceResult?.operation, before.operation)
            let counts = await wire.counts()
            XCTAssertEqual(counts["service/prepare"], 1)
            XCTAssertEqual(counts["service/run"], 1)
            XCTAssertEqual(counts["service/status"], 2)
        }
    }

    func testMeasurementAllowanceDoesNotAutomaticallyReadDuringManualStatusHold() async throws {
        let (wire, journal, files, draft, store) = try await interruptedPhoto()
        let r = try runtime(wire, journal, time: sessionTime + 6, captures: files)
        await r.checkExistingRegistration()
        try await observeCurrentSlotAccount(r)
        XCTAssertNotNil(r.purchaseObservationAccount)
        let vm = LiteMeasureVM(native: r)
        await vm.restoreDraft(draft.id, in: store)
        await wire.replyToPhotoStatus(#"{"error":"lite_operation_unconfirmed"}"#, code: 503)
        await vm.resumePendingRecognition()
        XCTAssertTrue(vm.serviceResult?.requiresManualStatusCheck == true)
        let before = await wire.counts()
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 430, height: 932))
        defer { window.isHidden = true; window.rootViewController = nil }
        func mount(_ model: LiteMeasureVM) {
            let view = LiteMeasureAllowanceView(session: r, measure: model, store: store)
                .environment(\.scenePhase, .active)
            window.rootViewController = UIHostingController(rootView: view)
            window.makeKeyAndVisible()
            window.layoutIfNeeded()
        }
        mount(vm)
        try await Task.sleep(for: .milliseconds(200))
        let quiet = await wire.counts()
        XCTAssertEqual(quiet, before)
        // Positive control. The same active screen without a held operation loads the balance.
        mount(LiteMeasureVM(native: r))
        for _ in 0..<100 {
            if (await wire.counts())["service/balance"] != before["service/balance"] { break }
            try await Task.sleep(for: .milliseconds(15))
        }
        let live = await wire.counts()
        XCTAssertEqual(live["service/balance", default: 0], before["service/balance", default: 0] + 1)
        XCTAssertEqual(live["service/status"], 1)
        XCTAssertEqual(live["service/run"], 1)
    }
}

extension LiteNativeSessionTests {
    private func saveWhileWaiting(outlineOnly: Bool = false, losePrepare: Bool = false) async throws
        -> (SessionWire, SessionJournal, LiteStore, LiteRecord, LiteServiceRecord) {
        let path = captureFiles(), wire = try SessionWire(), journal = SessionJournal()
        let files = LiteCaptureDraftStore(directory: path)
        let index = path.appendingPathComponent("index.json")
        let session = try runtime(wire, journal, captures: files)
        let store = LiteStore(fileURL: index)
        var depth = captureDepth()
        if outlineOnly { depth.map = Array(repeating: 0, count: depth.map.count) }
        let draft = try await files.create(jpeg: wire.image(), depth: depth,
            id: try XCTUnwrap(UUID(uuidString: "00000000-0000-0000-0000-000000000001")),
            now: Date(timeIntervalSince1970: Double(sessionTime)))
        await session.identity.signIn()
        if losePrepare { await wire.losePrepareBeforeReady() } else { await wire.loseRun() }
        let pending = try await session.recognizeSaved(recordID: draft.id, jpeg: draft.jpeg)
        XCTAssertEqual(pending.next, "status")
        let vm = LiteMeasureVM(native: session, captureParticipation: { nil })
        await vm.restoreDraft(draft.id, in: store)
        XCTAssertNil(vm.pendingSaveOperation)
        await vm.applyManual([[[5,5],[5,55],[55,55],[55,5]]], correctionIoU: 0.7)
        XCTAssertEqual(vm.pendingSaveOperation, pending.operation)
        let drawn = try XCTUnwrap(vm.draft)
        let record = try XCTUnwrap(vm.saveCapture(in: store, selectedWoundID: "",
            location: .init(side: "right", site: "heel"), outlineOnly: outlineOnly))
        XCTAssertEqual(vm.finishSavedCapture(in: store), record.id)
        await vm.markDraftSaved(drawn, in: store)
        let image = record.imageName, sidecar = try XCTUnwrap(record.depthName)
        addTeardownBlock {
            await MainActor.run {
                store.images.delete(image); store.images.delete(sidecar)
                try? FileManager.default.removeItem(at: path)
            }
        }
        let reopened = LiteStore(fileURL: index)
        let row = try XCTUnwrap(reopened.records.first)
        XCTAssertEqual(row.savedRecognitionOperation, pending.operation)
        XCTAssertEqual(row.source, "manual")
        XCTAssertNil(row.researchCapture)
        XCTAssertNil(row.cloudSync)
        XCTAssertEqual(row.isOutlineOnly, outlineOnly)
        XCTAssertEqual(reopened.images.rawBytes(row.imageName), draft.jpeg)
        XCTAssertEqual(reopened.images.rawBytes(sidecar), draft.encodedDepth)
        return (wire, journal, reopened, row, pending)
    }

    func testHistoryQueryAfterSavingManualOutlineOnlyReadsOriginalResultAndPreservesPair() async throws {
        for outlineOnly in [false, true] {
            let (wire, journal, store, row, pending) = try await saveWhileWaiting(outlineOnly: outlineOnly)
            let service = try runtime(wire, journal, time: sessionTime + 10)
            let originalImage = store.images.rawBytes(row.imageName)
            let sidecar = try XCTUnwrap(row.depthName)
            let originalDepth = store.images.rawBytes(sidecar)
            let calls = await wire.counts()
            let local = try await LiteHistoryRecognition.read(row, store: store, identity: service.identity, service: service.service)
            XCTAssertEqual(local, pending)
            let afterOpen = await wire.counts()
            XCTAssertEqual(calls, afterOpen)
            let result = try await LiteHistoryRecognition.read(row, store: store, identity: service.identity,
                service: service.service, querying: pending)
            XCTAssertEqual(result?.note, "confirmed")
            XCTAssertEqual(result?.operation, pending.operation)
            XCTAssertNotNil(result?.reply?.result)
            let reopened = try await LiteHistoryRecognition.read(row, store: store, identity: service.identity, service: service.service)
            XCTAssertEqual(reopened, result)
            let final = await wire.counts()
            XCTAssertEqual(final["service/status"], 1)
            XCTAssertEqual(final["service/prepare"], 1)
            XCTAssertEqual(final["service/run"], 1)
            XCTAssertTrue(store.reload())
            XCTAssertEqual(store.records.first?.polysJson, row.polysJson)
            XCTAssertEqual(store.records.first?.surfaceCm2, row.surfaceCm2)
            XCTAssertEqual(store.records.first?.source, "manual")
            XCTAssertEqual(store.images.rawBytes(row.imageName), originalImage)
            XCTAssertEqual(store.images.rawBytes(sidecar), originalDepth)
        }
    }

    func testHistoryStatusReadyCannotSendAndStaleQueryCannotContinue() async throws {
        let (wire, journal, store, row, pending) = try await saveWhileWaiting(losePrepare: true)
        let service = try runtime(wire, journal, time: sessionTime + 10)
        let ready = try await LiteHistoryRecognition.read(row, store: store, identity: service.identity,
            service: service.service, querying: pending)
        XCTAssertEqual(ready?.next, "run")
        let explanation = LiteHistoryRecognition.unavailableMessage(for: try XCTUnwrap(ready))
        XCTAssertEqual(LiteHistoryCopy(locale: Locale(identifier: "zh_Hant_TW")).text(explanation),
                       "上次查詢時仍需送圖才能辨識。手繪圈選已保留，紀錄頁不會重送照片。")
        XCTAssertEqual(LiteHistoryCopy(locale: Locale(identifier: "en_US")).text(explanation),
                       "The last check showed that the photo was still needed. Your manual outline is saved. This page won’t resend the photo.")
        do {
            _ = try await LiteHistoryRecognition.read(row, store: store, identity: service.identity,
                service: service.service, querying: pending)
            XCTFail("Stale request")
        } catch LiteServiceFailure.conflict {}
        let final = await wire.counts()
        XCTAssertEqual(final["service/status"], 1)
        XCTAssertNil(final["service/run"])
    }

    func testHistoryQueryRejectsWrongAccountBeforeDispatch() async throws {
        let (wire, journal, store, row, pending) = try await saveWhileWaiting()
        let old = try runtime(wire, journal)
        await old.identity.signOut()
        await wire.setLoginAccount(String(repeating: "b", count: 64))
        let other = try runtime(wire, journal, time: sessionTime + 10)
        await other.identity.signIn()
        let before = await wire.counts()
        do {
            _ = try await LiteHistoryRecognition.read(row, store: store, identity: other.identity,
                service: other.service, querying: pending)
            XCTFail("Different account")
        } catch is LiteRecognitionAccountMismatch {}
        let after = await wire.counts()
        XCTAssertEqual(after, before)
    }

    func testHistoryQueryRejectsChangedOperationAndRetiredRecord() async throws {
        let (wire, journal, store, row, pending) = try await saveWhileWaiting()
        let s = try runtime(wire, journal, time: sessionTime + 10)
        var other = row
        other.savedRecognitionOperation = String(repeating: "f", count: 32)
        let before = await wire.counts()
        do {
            _ = try await LiteHistoryRecognition.read(other, store: store, identity: s.identity, service: s.service, querying: pending)
            XCTFail("Different operation")
        } catch LiteServiceFailure.conflict {}
        XCTAssertTrue(store.retireCapture(row.id, requireSavedRecord: true))
        do {
            _ = try await LiteHistoryRecognition.read(row, store: store, identity: s.identity, service: s.service, querying: pending)
            XCTFail("Retired record")
        } catch LiteServiceFailure.conflict {}
        let after = await wire.counts()
        XCTAssertEqual(after, before)
    }

    private func legacyReadyHistory() async throws -> (SessionWire, SessionJournal, LiteStore, LiteRecord, LiteServiceRecord) {
        let (wire, journal, store, saved, pending) = try await saveWhileWaiting(losePrepare: true)
        var legacy = saved
        legacy.savedRecognitionOperation = nil
        legacy.savedRecognitionAccount = nil
        let restored = try JSONDecoder().decode(LiteRecord.self, from: JSONEncoder().encode(legacy))
        XCTAssertTrue(store.update(restored))
        let session = try runtime(wire, journal, time: sessionTime + 10)
        let local = try await LiteHistoryRecognition.read(restored, store: store, identity: session.identity, service: session.service)
        XCTAssertEqual(local, pending)
        let response = try await LiteHistoryRecognition.read(restored, store: store, identity: session.identity,
                                                              service: session.service, querying: local)
        let ready = try XCTUnwrap(response)
        XCTAssertEqual(ready.next, "run")
        XCTAssertEqual(ready.operation, ready.captureID)
        XCTAssertNotNil(ready.reply?.receipt)
        return (wire, journal, store, restored, ready)
    }

    func testHistoryLegacyReadyReopensWithReadOnlyHintAndNoDispatch() async throws {
        let (wire, journal, store, row, ready) = try await legacyReadyHistory()
        let image = try XCTUnwrap(store.images.rawBytes(row.imageName))
        let sidecar = try XCTUnwrap(row.depthName)
        let depth = try XCTUnwrap(store.images.rawBytes(sidecar))
        let before = await wire.counts()
        XCTAssertEqual(before["service/status"], 1)
        XCTAssertNil(before["service/run"])
        for second in [15, 20] {
            XCTAssertTrue(store.reload())
            let saved = try XCTUnwrap(store.records.first(where: { $0.id == row.id }))
            XCTAssertNil(saved.savedRecognitionOperation)
            XCTAssertNil(saved.savedRecognitionAccount)
            let session = try runtime(wire, journal, time: sessionTime + second)
            let local = try await LiteHistoryRecognition.read(saved, store: store, identity: session.identity, service: session.service)
            XCTAssertEqual(local, ready)
            let message = LiteHistoryRecognition.unavailableMessage(for: try XCTUnwrap(local))
            XCTAssertEqual(LiteHistoryCopy(locale: Locale(identifier: "zh_Hant_TW")).text(message),
                           "上次查詢時仍需送圖才能辨識。手繪圈選已保留，紀錄頁不會重送照片。")
            XCTAssertEqual(LiteHistoryCopy(locale: Locale(identifier: "en_US")).text(message),
                           "The last check showed that the photo was still needed. Your manual outline is saved. This page won’t resend the photo.")
            do {
                _ = try await LiteHistoryRecognition.read(saved, store: store, identity: session.identity,
                                                          service: session.service, querying: local)
                XCTFail("A ready journal must never authorize a run from history")
            } catch LiteServiceFailure.conflict {}
            XCTAssertEqual(store.images.rawBytes(saved.imageName), image)
            XCTAssertEqual(store.images.rawBytes(sidecar), depth)
            XCTAssertEqual(saved.polysJson, row.polysJson)
            XCTAssertEqual(saved.surfaceCm2, row.surfaceCm2)
        }
        let after = await wire.counts()
        XCTAssertEqual(after, before)
    }

    func testHistoryLegacyHintRejectsUnboundOrReplacementJobs() async throws {
        let (_, _, _, _, ready) = try await legacyReadyHistory()
        XCTAssertTrue(LiteHistoryRecognition.isOriginalReady(ready, captureID: ready.captureID))
        var other = ready
        other.operation = String(repeating: "b", count: 32)
        XCTAssertFalse(LiteHistoryRecognition.isOriginalReady(other, captureID: ready.captureID))
        other = ready
        other.reply = nil
        XCTAssertFalse(LiteHistoryRecognition.isOriginalReady(other, captureID: ready.captureID))
        other = ready
        other.note = "expired"
        XCTAssertFalse(LiteHistoryRecognition.isOriginalReady(other, captureID: ready.captureID))
        other = ready
        other.dispatchAccountSHA256 = nil
        other.accountSHA256 = nil
        XCTAssertFalse(LiteHistoryRecognition.isOriginalReady(other, captureID: ready.captureID))
    }

    func testHistoryLegacyReadyHintHiddenForOtherPhotoOrAccount() async throws {
        let (wire, journal, store, row, _) = try await legacyReadyHistory()
        let s = try runtime(wire, journal, time: sessionTime + 15)
        let image = try XCTUnwrap(store.images.save(jpeg: otherHistoryJPEG()))
        defer { store.images.delete(image) }
        var changed = row
        changed.imageName = image
        XCTAssertTrue(store.update(changed))
        let mismatch = try await LiteHistoryRecognition.read(changed, store: store, identity: s.identity, service: s.service)
        XCTAssertNil(mismatch)
        XCTAssertTrue(store.update(row))
        await s.identity.signOut()
        await wire.setLoginAccount(String(repeating: "b", count: 64))
        let other = try runtime(wire, journal, time: sessionTime + 20)
        await other.identity.signIn()
        let before = await wire.counts()
        let hidden = try await LiteHistoryRecognition.read(row, store: store, identity: other.identity, service: other.service)
        XCTAssertNil(hidden)
        let after = await wire.counts()
        XCTAssertEqual(before, after)
        XCTAssertEqual(after["service/status"], 1)
        XCTAssertNil(after["service/run"])
    }


    func testHistoryCanReadOlderManualRecordWithoutOperationPin() async throws {
        let (wire, journal, store, row, pending) = try await saveWhileWaiting()
        var legacy = row
        legacy.savedRecognitionOperation = nil
        legacy.savedRecognitionAccount = nil
        let bytes = try JSONEncoder().encode(legacy)
        XCTAssertFalse(String(decoding: bytes, as: UTF8.self).contains("savedRecognitionOperation"))
        let decoded = try JSONDecoder().decode(LiteRecord.self, from: bytes)
        XCTAssertNil(decoded.savedRecognitionOperation)
        XCTAssertTrue(store.update(decoded))
        let s = try runtime(wire, journal, time: sessionTime + 10)
        let recovered = try await LiteHistoryRecognition.read(decoded, store: store, identity: s.identity, service: s.service)
        XCTAssertEqual(recovered, pending)
        let counts = await wire.counts()
        XCTAssertNil(counts["service/status"])
    }
}

extension LiteNativeSessionTests {
    func testHistoryQueryRejectsPhotoMismatchBeforeDispatch() async throws {
        let (wire, journal, store, row, pending) = try await saveWhileWaiting()
        let s = try runtime(wire, journal, time: sessionTime + 10)
        let changed = try XCTUnwrap(store.images.save(jpeg: otherHistoryJPEG()))
        defer { store.images.delete(changed) }
        var mismatch = row
        mismatch.imageName = changed
        XCTAssertTrue(store.update(mismatch))
        let before = await wire.counts()
        do {
            _ = try await LiteHistoryRecognition.read(mismatch, store: store, identity: s.identity, service: s.service, querying: pending)
            XCTFail("Different image")
        } catch LiteServiceFailure.conflict {}
        let after = await wire.counts()
        XCTAssertEqual(after, before)
    }

    private func otherHistoryJPEG() -> Data {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: CGSize(width: 64, height: 64), format: format).jpegData(withCompressionQuality: 0.9) { ctx in
            UIColor.orange.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 64, height: 64))
        }
    }

    func testHistory503HoldsOriginalUntilTheNextExplicitStatusQuery() async throws {
        let (wire, journal, store, row, pending) = try await saveWhileWaiting()
        await wire.replyToPhotoStatus(#"{"error":"lite_operation_unconfirmed"}"#, code: 503)
        let s = try runtime(wire, journal, time: sessionTime + 10)
        let held = try await LiteHistoryRecognition.read(row, store: store, identity: s.identity, service: s.service, querying: pending)
        XCTAssertEqual(held?.next, "status")
        XCTAssertEqual(held?.operation, pending.operation)
        let before = await wire.counts()
        await wire.useSavedStatusAgain()
        let reopened = try runtime(wire, journal, time: sessionTime + 20)
        let local = try await LiteHistoryRecognition.read(row, store: store, identity: reopened.identity, service: reopened.service)
        let after = await wire.counts()
        XCTAssertEqual(local, held)
        XCTAssertEqual(after, before)
        let confirmed = try await LiteHistoryRecognition.read(row, store: store, identity: reopened.identity,
            service: reopened.service, querying: local)
        XCTAssertEqual(confirmed?.note, "confirmed")
        let calls = await wire.counts()
        XCTAssertEqual(calls["service/status"], 2)
        XCTAssertEqual(calls["service/run"], 1)
        XCTAssertEqual(calls["service/prepare"], 1)
    }
}

extension LiteNativeSessionTests {
    func testPendingManualCaptureCannotClaimAnotherAccountsWoundOrConsumeItsSlot() async throws {
        let (wire, journal, files, draft, store) = try await interruptedPhoto()
        let old = try runtime(wire, journal, captures: files)
        await old.identity.signOut()
        let other = try runtime(wire, journal, time: sessionTime + 10, captures: files)
        let otherOwner = String(repeating: "b", count: 64)
        await wire.setLoginAccount(otherOwner)
        await other.identity.signIn()
        let vm = LiteMeasureVM(native: other, captureParticipation: { nil })
        await vm.restoreDraft(draft.id, in: store)
        await vm.applyManual([[[5,5],[5,55],[55,55],[55,5]]], correctionIoU: 0.7)
        XCTAssertEqual(vm.recognitionOwnerForSave, sessionHash)
        let wound = try LiteWoundRoster.newID(for: draft.id)
        do {
            _ = try await other.woundPermit(id: wound, owner: nil, recognitionOwner: vm.recognitionOwnerForSave)
            XCTFail("A different account must not open a wound for the pending job")
        } catch LiteWoundTrackingError.otherAccount {}
        XCTAssertNil(vm.saveCapture(in: store, selectedWoundID: "",
            location: .init(side: "right", site: "heel"), permit: LiteWoundPermit(id: wound, account: otherOwner)))
        XCTAssertEqual(vm.note, LiteRecognitionAccountMismatch.message)
        XCTAssertTrue(store.records.isEmpty)
        let retained = try await files.load(draft.id)
        XCTAssertTrue(retained.manuallyEdited)
        XCTAssertNil(retained.savedRecordID)
        XCTAssertEqual(retained.jpeg, draft.jpeg)
        let counts = await wire.counts()
        XCTAssertNil(counts["service/wounds"])
        XCTAssertNil(counts["service/status"])
        XCTAssertEqual(counts["service/run"], 1)
    }
}

// The trace remains linked to the original job even after the service answers.
extension LiteNativeSessionTests {
    func testCompletedManualDraftRejectsDifferentAccountBeforeClaimAndSave() async throws {
        let (wire, journal, files, draft, store) = try await interruptedPhoto()
        let a = try runtime(wire, journal, time: sessionTime + 6, captures: files)
        let drawing = [[[5,5],[5,55],[55,55],[55,5]]]
        let original = LiteMeasureVM(native: a, captureParticipation: { nil })
        await original.restoreDraft(draft.id, in: store)
        await original.applyManual(drawing, correctionIoU: 0.7)
        await original.resumePendingRecognition()
        let confirmed = try XCTUnwrap(original.serviceResult)
        XCTAssertEqual(confirmed.note, "confirmed")
        XCTAssertEqual(confirmed.expectedAccount, sessionHash)
        XCTAssertNil(original.pendingSaveOperation)
        XCTAssertEqual(original.recognitionOwnerForSave, sessionHash)
        await a.identity.signOut()
        let b = try runtime(wire, journal, time: sessionTime + 10, captures: files)
        let secondAccount = String(repeating: "b", count: 64)
        await wire.setLoginAccount(secondAccount)
        await b.identity.signIn()
        let reopened = LiteMeasureVM(native: b, captureParticipation: { nil })
        await reopened.restoreDraft(draft.id, in: store)
        XCTAssertEqual(reopened.polys, drawing)
        XCTAssertNil(reopened.pendingSaveOperation)
        XCTAssertEqual(reopened.recognitionOwnerForSave, sessionHash)
        let wound = try LiteWoundRoster.newID(for: draft.id)
        do {
            _ = try await b.woundPermit(id: wound, owner: nil, recognitionOwner: reopened.recognitionOwnerForSave)
            XCTFail("Do not use a different account's slot after confirmation")
        } catch LiteWoundTrackingError.otherAccount {}
        let otherSave = reopened.saveCapture(in: store, selectedWoundID: "",
            location: .init(side: "right", site: "heel"), permit: LiteWoundPermit(id: wound, account: secondAccount))
        defer {
            for row in store.records {
                store.images.delete(row.imageName)
                if let name = row.depthName { store.images.delete(name) }
            }
        }
        XCTAssertNil(otherSave?.id)
        let before = await wire.counts()
        XCTAssertNil(before["service/wounds"])
        guard otherSave == nil else { return }
        let preserved = try await files.load(draft.id)
        XCTAssertEqual(preserved.polygons, drawing)
        XCTAssertEqual(preserved.jpeg, draft.jpeg)
        XCTAssertEqual(preserved.encodedDepth, draft.encodedDepth)
        await b.identity.signOut()
        await wire.setLoginAccount(sessionHash)
        let back = try runtime(wire, journal, time: sessionTime + 20, captures: files)
        await back.identity.signIn()
        let vm = LiteMeasureVM(native: back, captureParticipation: { nil })
        await vm.restoreDraft(draft.id, in: store)
        let permit = try await back.woundPermit(id: wound, owner: nil, recognitionOwner: vm.recognitionOwnerForSave)
        XCTAssertEqual(permit?.account, sessionHash)
        let row = try XCTUnwrap(vm.saveCapture(in: store, selectedWoundID: "",
            location: .init(side: "right", site: "heel"), permit: permit))
        XCTAssertEqual(row.savedRecognitionOperation, confirmed.operation)
        XCTAssertEqual(row.savedRecognitionAccount, sessionHash)
        let recovered = try await LiteHistoryRecognition.read(row, store: store, identity: back.identity, service: back.service)
        XCTAssertEqual(recovered, confirmed)
        let calls = await wire.counts()
        XCTAssertEqual(calls["service/prepare"], 1)
        XCTAssertEqual(calls["service/run"], 1)
        XCTAssertEqual(calls["service/status"], 1)
    }
}


extension LiteNativeSessionTests {
    func testOfflineSaveDoesNotLetAnotherAccountClaimOrRegroupOriginalRecognition() async throws {
        let (wire, journal, store, row, _) = try await saveWhileWaiting()
        XCTAssertNil(row.woundAccount)
        XCTAssertEqual(row.savedRecognitionAccount, sessionHash)
        let group = try XCTUnwrap(store.wounds.first)
        let old = try runtime(wire, journal)
        await old.identity.signOut()
        let offline = try await old.woundPermit(id: group.id, owner: nil, store: store)
        XCTAssertNil(offline)
        XCTAssertTrue(store.finishWound(group.id, account: nil))
        XCTAssertTrue(store.resumeWound(group, permit: nil))
        let mismatch = String(repeating: "b", count: 64)
        await wire.setLoginAccount(mismatch)
        let other = try runtime(wire, journal, time: sessionTime + 10)
        await other.identity.signIn()
        let unrelated = UUID().uuidString
        var destination = store.newWound(id: unrelated)
        destination.location = group.location
        let b = LiteWoundPermit(id: group.id, account: mismatch)
        XCTAssertFalse(store.maySave(to: group.id, permit: b))
        XCTAssertFalse(store.finishWound(group.id, account: mismatch))
        XCTAssertFalse(store.resumeWound(group, permit: b))
        XCTAssertFalse(store.assign(row, to: destination, permit: LiteWoundPermit(id: unrelated, account: mismatch)))
        // Check the current schema, then the two earlier formats, with and without the operation pin.
        for format in [2, 1, 0] {
            var legacy = row
            if format < 2 { legacy.savedRecognitionAccount = nil }
            if format == 0 { legacy.savedRecognitionOperation = nil }
            XCTAssertTrue(store.update(legacy))
            do {
                _ = try await other.woundPermit(id: group.id, owner: nil, resume: true, store: store)
                XCTFail("Do not bind the local group to another account")
            } catch LiteWoundTrackingError.otherAccount {}
            do {
                _ = try await other.finishTracking(group, store: store)
                XCTFail("Do not finish another account's wound")
            } catch LiteWoundTrackingError.otherAccount {}
            do {
                _ = try await other.woundPermit(id: unrelated, owner: nil, store: store, including: row.id)
                XCTFail("Do not reassign the local row to another account")
            } catch LiteWoundTrackingError.otherAccount {}
        }
        let before = await wire.counts()
        XCTAssertNil(before["service/wounds"])
        XCTAssertNil(before["service/status"])
        XCTAssertNil(store.records.first?.woundAccount)
        XCTAssertEqual(store.records.first?.woundID, group.id)
        await other.identity.signOut()
        await wire.setLoginAccount(sessionHash)
        let back = try runtime(wire, journal, time: sessionTime + 20)
        await back.identity.signIn()
        let permit = try await back.woundPermit(id: group.id, owner: nil, resume: true, store: store)
        XCTAssertEqual(permit?.account, sessionHash)
        XCTAssertTrue(store.resumeWound(group, permit: permit))
        XCTAssertEqual(store.records.first?.woundAccount, sessionHash)
        let after = await wire.counts()
        XCTAssertEqual(after["service/run"], 1)
        XCTAssertNil(after["service/status"])
    }

    func testOfflineTrackingChecksIndexAgainBeforeOpeningASlot() async throws {
        let (wire, journal, store, row, _) = try await saveWhileWaiting(outlineOnly: true)
        let group = try XCTUnwrap(store.wounds.first)
        let owner = try runtime(wire, journal, time: sessionTime + 10)
        await wire.onWoundRead {
            await MainActor.run { XCTAssertTrue(store.finishWound(group.id, account: nil)) }
        }
        do {
            _ = try await owner.woundPermit(id: group.id, owner: nil, store: store)
            XCTFail("Stale group")
        } catch LiteWoundTrackingError.changed {}
        let calls = await wire.counts()
        XCTAssertEqual(calls["service/wounds"], 1)
        XCTAssertEqual(store.records.first?.id, row.id)
        XCTAssertEqual(store.records.first?.woundEnded, true)
        XCTAssertNil(store.records.first?.woundAccount)
    }

    func testUnpinnedLegacyPhotoMismatchDoesNotOpenTrackingSlot() async throws {
        let (wire, journal, store, row, _) = try await saveWhileWaiting()
        let owner = try runtime(wire, journal, time: sessionTime + 10)
        let changed = try XCTUnwrap(store.images.save(jpeg: otherHistoryJPEG()))
        defer { store.images.delete(changed) }
        var legacy = row
        legacy.savedRecognitionOperation = nil
        legacy.savedRecognitionAccount = nil
        legacy.imageName = changed
        XCTAssertTrue(store.update(legacy))
        do {
            _ = try await owner.woundPermit(id: try XCTUnwrap(row.woundID), owner: nil, store: store)
            XCTFail("Mismatched capture")
        } catch LiteWoundTrackingError.unavailable {}
        let calls = await wire.counts()
        XCTAssertNil(calls["service/wounds"])
        XCTAssertNil(store.records.first?.woundAccount)
    }

    func testMissingPinnedJournalBlocksLegacyAdoptionWithoutChangingPhoto() async throws {
        let (wire, _, store, row, _) = try await saveWhileWaiting()
        var legacy = row
        legacy.savedRecognitionAccount = nil
        XCTAssertTrue(store.update(legacy))
        let photo = store.images.rawBytes(row.imageName)
        let differentJournal = SessionJournal()
        let owner = try runtime(wire, differentJournal, time: sessionTime + 10)
        await owner.identity.signIn()
        do {
            _ = try await owner.woundPermit(id: try XCTUnwrap(row.woundID), owner: nil, store: store)
            XCTFail("Missing journal for operation pin")
        } catch LiteWoundTrackingError.unavailable {}
        let calls = await wire.counts()
        XCTAssertNil(calls["service/wounds"])
        XCTAssertEqual(photo, store.images.rawBytes(row.imageName))
        XCTAssertNil(store.records.first?.woundAccount)
    }
}

extension LiteNativeSessionTests {
    func testOtherLoginCannotReplaceManualDraftWithOriginalAccountsResult() async throws {
        let (wire, journal, files, draft, store) = try await interruptedPhoto()
        let first = try runtime(wire, journal, time: sessionTime + 6, captures: files)
        let vm = LiteMeasureVM(native: first, captureParticipation: { nil })
        await vm.restoreDraft(draft.id, in: store)
        let drawing = [[[5,5],[5,55],[55,55],[55,5]]]
        await vm.applyManual(drawing, correctionIoU: 0.7)
        await vm.resumePendingRecognition()
        XCTAssertEqual(vm.serviceResult?.note, "confirmed")
        let manual = try await files.load(draft.id)
        await first.identity.signOut()
        let other = try runtime(wire, journal, time: sessionTime + 10, captures: files)
        await wire.setLoginAccount(String(repeating: "b", count: 64))
        await other.identity.signIn()
        let reopened = LiteMeasureVM(native: other, captureParticipation: { nil })
        await reopened.restoreDraft(draft.id, in: store)
        XCTAssertTrue(reopened.canOfferSavedOutline)
        let before = await wire.counts()
        await reopened.replaceWithNativeResult()
        XCTAssertEqual(reopened.note, LiteRecognitionAccountMismatch.message)
        XCTAssertTrue(reopened.hasManualContour)
        XCTAssertEqual(reopened.polys, drawing)
        let retained = try await files.load(draft.id)
        XCTAssertEqual(retained.revision, manual.revision)
        XCTAssertEqual(retained.polygons, drawing)
        let after = await wire.counts()
        XCTAssertEqual(before, after)
        await other.identity.signOut()
        await wire.setLoginAccount(sessionHash)
        let original = try runtime(wire, journal, time: sessionTime + 20, captures: files)
        await original.identity.signIn()
        let returned = LiteMeasureVM(native: original, captureParticipation: { nil })
        await returned.restoreDraft(draft.id, in: store)
        await returned.replaceWithNativeResult()
        XCTAssertFalse(returned.hasManualContour)
        XCTAssertNotEqual(returned.polys, drawing)
        let calls = await wire.counts()
        XCTAssertEqual(calls["service/run"], 1)
    }
}

extension LiteNativeSessionTests {
    func testSignedOutOfflineApplyUsesSavedResultWithoutStartingRecognitionAgain() async throws {
        let (wire, journal, files, draft, store) = try await interruptedPhoto()
        let first = try runtime(wire, journal, time: sessionTime + 6, captures: files)
        let vm = LiteMeasureVM(native: first, captureParticipation: { nil })
        await vm.restoreDraft(draft.id, in: store)
        let drawing = [[[5,5],[5,55],[55,55],[55,5]]]
        await vm.applyManual(drawing, correctionIoU: 0.7)
        await vm.resumePendingRecognition()
        XCTAssertEqual(vm.serviceResult?.note, "confirmed")
        await first.identity.signOut()
        let before = await wire.counts()
        let offline = try runtime(wire, journal, time: sessionTime + 10, captures: files)
        let reopened = LiteMeasureVM(native: offline, captureParticipation: { nil })
        await reopened.restoreDraft(draft.id, in: store)
        XCTAssertTrue(reopened.hasManualContour)
        await reopened.replaceWithNativeResult()
        XCTAssertNotEqual(reopened.polys, drawing)
        XCTAssertFalse(reopened.hasManualContour)
        XCTAssertEqual(reopened.recognitionOwnerForSave, sessionHash)
        let after = await wire.counts()
        XCTAssertEqual(after, before)
        XCTAssertEqual(after["service/run"], 1)
    }
}

extension LiteNativeSessionTests {
    private func savedCloudPair() async throws -> (SessionWire, SessionJournal, LiteStore, LiteRecord, LiteServiceRecord) {
        let path = captureFiles(), wire = try SessionWire(), journal = SessionJournal()
        let files = LiteCaptureDraftStore(directory: path)
        let index = path.appendingPathComponent("index.json")
        let service = try runtime(wire, journal, captures: files)
        let store = LiteStore(fileURL: index)
        let draft = try await captureFixture(wire, in: files)
        await service.identity.signIn()
        let original = try await service.recognizeSaved(recordID: draft.id, jpeg: draft.jpeg)
        XCTAssertEqual(original.note, "confirmed")
        let vm = LiteMeasureVM(native: service, captureParticipation: { nil })
        await vm.restoreDraft(draft.id, in: store)
        XCTAssertEqual(vm.source, "cloud")
        let ready = try XCTUnwrap(vm.draft)
        let saved = try XCTUnwrap(vm.saveCapture(in: store, selectedWoundID: "",
            location: .init(side: "right", site: "heel")))
        XCTAssertEqual(vm.finishSavedCapture(in: store), saved.id)
        await vm.markDraftSaved(ready, in: store)
        let image = saved.imageName, sidecar = try XCTUnwrap(saved.depthName)
        addTeardownBlock {
            await MainActor.run {
                store.images.delete(image); store.images.delete(sidecar)
                try? FileManager.default.removeItem(at: path)
            }
        }
        let reopened = LiteStore(fileURL: index)
        let row = try XCTUnwrap(reopened.records.first)
        XCTAssertEqual(row.source, "cloud")
        XCTAssertEqual(row.savedRecognitionAccount, sessionHash)
        XCTAssertNil(row.researchCapture)
        XCTAssertEqual(reopened.images.rawBytes(image), draft.jpeg)
        XCTAssertEqual(reopened.images.rawBytes(sidecar), draft.encodedDepth)
        return (wire, journal, reopened, row, original)
    }

    func testHistorySavedCloudReceiptOnlyOnOwnerBuildAndOnlyOnTap() async throws {
        let (wire, journal, store, row, original) = try await savedCloudPair()
        let identity = try runtime(wire, journal, time: sessionTime + 10)
        let before = await wire.counts()
        let local = try await LiteHistoryRecognition.read(row, store: store, identity: identity.identity, service: identity.service)
        let opened = await wire.counts()
        XCTAssertEqual(before, opened)
        if LiteNativeBuild.showsOwnerReview {
            XCTAssertEqual(row.savedRecognitionOperation, original.operation)
            let loaded = try XCTUnwrap(local)
            XCTAssertEqual(loaded, original)
            try await LiteHistoryRecognition.compare(loaded, for: row, store: store, identity: identity.identity, service: identity.service)
        } else {
            XCTAssertNil(local)
        }
        let final = await wire.counts()
        XCTAssertEqual(final["service/status", default: 0], LiteNativeBuild.showsOwnerReview ? 1 : 0)
        XCTAssertEqual(final["service/prepare"], 1)
        XCTAssertEqual(final["service/run"], 1)
        XCTAssertTrue(store.reload())
        XCTAssertEqual(store.records.first?.polysJson, row.polysJson)
        XCTAssertEqual(store.records.first?.surfaceCm2, row.surfaceCm2)
    }
}

extension LiteNativeSessionTests {
    func testHistorySavedCloudReceiptLegacyPhotoIsMatchedByIdentityAndOperation() async throws {
        let (wire, journal, store, row, original) = try await savedCloudPair()
        let s = try runtime(wire, journal, time: sessionTime + 10)
        XCTAssertEqual(LiteHistoryRecognition.canInspect(row), LiteNativeBuild.showsOwnerReview)
        var legacy = row
        legacy.savedRecognitionOperation = nil
        XCTAssertTrue(store.update(legacy))
        let loaded = try await LiteHistoryRecognition.read(legacy, store: store, identity: s.identity, service: s.service)
        XCTAssertEqual(loaded, LiteNativeBuild.showsOwnerReview ? original : nil)
        legacy.savedRecognitionAccount = nil
        XCTAssertFalse(LiteHistoryRecognition.canInspect(legacy))
        var other = row
        other.savedRecognitionOperation = String(repeating: "f", count: 32)
        XCTAssertTrue(store.update(other))
        let missing = try await LiteHistoryRecognition.read(other, store: store, identity: s.identity, service: s.service)
        XCTAssertNil(missing)
        do {
            try await LiteHistoryRecognition.compare(original, for: row, store: store, identity: s.identity, service: s.service)
            XCTFail("Stale saved operation")
        } catch LiteServiceFailure.conflict { }
        let counts = await wire.counts()
        XCTAssertNil(counts["service/status"])
        XCTAssertEqual(counts["service/run"], 1)
    }

    func testHistorySavedCloudReceiptRefusesOtherAccountAndMissingMedia() async throws {
        let (wire, journal, store, row, original) = try await savedCloudPair()
        let s = try runtime(wire, journal, time: sessionTime + 10)
        await s.identity.signOut()
        await wire.setLoginAccount(String(repeating: "b", count: 64))
        let other = try runtime(wire, journal, time: sessionTime + 12)
        await other.identity.signIn()
        do {
            try await LiteHistoryRecognition.compare(original, for: row, store: store, identity: other.identity, service: other.service)
            XCTFail("Changed account")
        } catch is LiteRecognitionAccountMismatch { XCTAssertTrue(LiteNativeBuild.showsOwnerReview) }
          catch LiteServiceFailure.conflict { XCTAssertFalse(LiteNativeBuild.showsOwnerReview) }
        await other.identity.signOut()
        await wire.setLoginAccount(sessionHash)
        let back = try runtime(wire, journal, time: sessionTime + 14)
        await back.identity.signIn()
        store.images.delete(row.imageName)
        do {
            try await LiteHistoryRecognition.compare(original, for: row, store: store, identity: back.identity, service: back.service)
            XCTFail("Missing original")
        } catch LiteServiceFailure.conflict { }
        let counts = await wire.counts()
        XCTAssertNil(counts["service/status"])
        XCTAssertEqual(counts["service/run"], 1)
    }

    func testHistorySavedCloudReceiptIgnoresLateAnswerAfterRecordChanges() async throws {
        let (wire, journal, store, row, original) = try await savedCloudPair()
        let s = try runtime(wire, journal, time: sessionTime + 10)
        await wire.onServiceStatus {
            var changed = row
            changed.savedRecognitionOperation = String(repeating: "d", count: 32)
            XCTAssertTrue(store.update(changed))
        }
        do {
            try await LiteHistoryRecognition.compare(original, for: row, store: store, identity: s.identity, service: s.service)
            XCTFail("Changed while checking")
        } catch LiteServiceFailure.conflict { }
        let counts = await wire.counts()
        XCTAssertEqual(counts["service/status", default: 0], LiteNativeBuild.showsOwnerReview ? 1 : 0)
        XCTAssertEqual(counts["service/run"], 1)
        XCTAssertEqual(store.records.first?.polysJson, row.polysJson)
    }
}

extension LiteNativeSessionTests {
    func testCaptureExplainsSavedOwnerRequestWithoutRepeatingLoginOrSendingTheDraft() async throws {
        let path = captureFiles()
        defer { try? FileManager.default.removeItem(at: path) }
        let files = LiteCaptureDraftStore(directory: path), journal = SessionJournal()
        let wire = try SessionWire(owner: String(repeating: "b", count: 32)), apple = SessionApple(), kit = SessionStoreKit()
        let draft = try await captureFixture(wire, in: files)
        let store = LiteStore(fileURL: path.appendingPathComponent("index.json"))
        let first = try runtime(wire, journal, apple: apple, storeKit: kit, captures: files)
        let vm = LiteMeasureVM(native: first)
        await vm.restoreDraft(draft.id, in: store)
        await vm.recognizeNative(fromButton: true)
        XCTAssertTrue(vm.showRecognitionAccount)
        await wire.awaitOwnerReview(true)
        _ = await first.signInFromSettings(returnToCapture: { XCTFail("No approval yet") })
        let original = try await first.identity.ownerReviewReference()
        XCTAssertNotNil(original.operation)
        let initial = await wire.counts()
        vm.showRecognitionAccount = false
        await vm.recognitionAccountDismissed()
        let expected = LiteNativeBuild.showsOwnerReview
            ? "手機已保存本人申請。請到設定的「服務登入、訂閱與刪帳」查看下一步。收到核對完成通知後再登入。"
            : "個人服務暫時無法使用。可稍後再試，或在手機圈選。"
        XCTAssertEqual(vm.note, expected)
        let reopened = try runtime(wire, journal, apple: apple, storeKit: kit, captures: files)
        let second = LiteMeasureVM(native: reopened)
        await second.restoreDraft(draft.id, in: store)
        await second.recognizeNative(fromButton: true)
        XCTAssertEqual(second.note, expected)
        XCTAssertFalse(second.showRecognitionAccount)
        XCTAssertEqual(second.draft, draft)
        XCTAssertNil(second.serviceResult)
        let after = await wire.counts()
        XCTAssertEqual(after, initial)
        let kept = try await reopened.identity.ownerReviewReference()
        XCTAssertEqual(kept.operation, original.operation)
        XCTAssertEqual(apple.calls, 1)
        XCTAssertEqual(kit.buys + kit.restores + kit.finishes, 0)
        await wire.awaitOwnerReview(false)
        let confirmation = await reopened.identity.pendingReviewForSignIn()
        _ = await reopened.signInFromSettings(replacing: confirmation)
        await second.resumePendingRecognition()
        let confirmed = await wire.counts()
        XCTAssertEqual(confirmed["account/confirm"], 2)
        XCTAssertNil(confirmed["service/prepare"])
        XCTAssertNil(confirmed["service/run"])
        XCTAssertEqual(second.draft, draft)
        await second.recognizeNative(fromButton: true)
        let sent = await wire.counts()
        XCTAssertEqual(sent["service/prepare"], 1)
        XCTAssertEqual(sent["service/run"], 1)
        XCTAssertEqual(second.serviceResult?.note, "confirmed")
    }

    func testCaptureOwnerRequestCopyMatchesTheSettingsDestinationInBothLanguages() {
        let note = "手機已保存本人申請。請到設定的「服務登入、訂閱與刪帳」查看下一步。收到核對完成通知後再登入。"
        XCTAssertEqual(LiteCaptureCopy(locale: Locale(identifier: "zh-Hant")).message(note), note)
        XCTAssertEqual(LiteCaptureCopy(locale: Locale(identifier: "en")).message(note),
            "Your request is saved on this phone. Open Settings → Sign-in, subscriptions and account deletion for next steps. Sign in again after you receive confirmation.")
    }
}

private extension SessionWire {
    func holdOriginalPhoto() throws {
        var reply = try XCTUnwrap(golden["prepare"] as? [String: Any])
        var receipt = try XCTUnwrap(reply["receipt"] as? [String: Any])
        receipt["outcome"] = "running"
        reply["state"] = "pending"
        reply["retry_action"] = "status"
        reply["receipt"] = receipt
        replyToPhotoStatus(String(decoding: try JSONSerialization.data(withJSONObject: reply), as: UTF8.self), code: 202)
    }
}

extension LiteNativeSessionTests {
    func testAllowanceWaitsForConfirmedOutlineBeforeRefreshing() async throws {
        let (wire, journal, files, draft, store) = try await interruptedPhoto()
        let session = try runtime(wire, journal, time: sessionTime + 6, captures: files)
        let vm = LiteMeasureVM(native: session, captureParticipation: { nil })
        await vm.restoreDraft(draft.id, in: store)
        var observedWhileBusy = false
        let observation = vm.$serviceResult.sink { record in
            guard record?.note == "confirmed" else { return }
            observedWhileBusy = vm.busy
            XCTAssertEqual(LiteAllowanceCaptureChange(record: record, busy: vm.busy), .applying)
        }
        defer { observation.cancel() }
        await vm.resumePendingRecognition()
        let record = try XCTUnwrap(vm.serviceResult)
        XCTAssertTrue(observedWhileBusy)
        XCTAssertFalse(vm.busy)
        XCTAssertEqual(LiteAllowanceCaptureChange(record: record, busy: vm.busy),
                       .changed(operation: record.operation, revision: record.revision))
        let stored = try await files.load(draft.id)
        XCTAssertFalse(stored.polygons.isEmpty)
        XCTAssertEqual(stored.source, "cloud")
        XCTAssertEqual(stored.jpeg, draft.jpeg)
        XCTAssertEqual(stored.encodedDepth, draft.encodedDepth)
        let calls = await wire.counts()
        XCTAssertEqual(calls["service/run"], 1)
        XCTAssertEqual(calls["service/status"], 1)
    }

    func testAllowanceCoalescesOnlyRepeatedRunningReceipt() async throws {
        let (wire, journal, files, draft, store) = try await interruptedPhoto()
        try await wire.holdOriginalPhoto()
        func poll(_ offset: Int) async throws -> LiteServiceRecord {
            let session = try runtime(wire, journal, time: sessionTime + offset, captures: files)
            let vm = LiteMeasureVM(native: session)
            await vm.restoreDraft(draft.id, in: store)
            await vm.resumePendingRecognition()
            return try XCTUnwrap(vm.serviceResult)
        }
        let first = try await poll(6)
        let second = try await poll(12)
        XCTAssertEqual(first.note, "pending")
        XCTAssertGreaterThan(second.revision, first.revision)
        XCTAssertGreaterThan(second.retryAt, first.retryAt)
        let key = LiteAllowanceCaptureChange(record: first, busy: false)
        XCTAssertEqual(key, LiteAllowanceCaptureChange(record: second, busy: true))
        XCTAssertEqual(key, LiteAllowanceCaptureChange(record: second, busy: false))
        var offline = second
        offline.lastRequestWasOffline = true
        XCTAssertNotEqual(key, LiteAllowanceCaptureChange(record: offline, busy: false))
        var denied = second
        denied.unverifiedStatusReply = true
        XCTAssertNotEqual(key, LiteAllowanceCaptureChange(record: denied, busy: false))
        var other = second
        other.accountSHA256 = String(repeating: "b", count: 64)
        XCTAssertNotEqual(key, LiteAllowanceCaptureChange(record: other, busy: false))
        await wire.useSavedStatusAgain()
        let settled = try await poll(18)
        XCTAssertEqual(settled.note, "confirmed")
        XCTAssertNotEqual(key, LiteAllowanceCaptureChange(record: settled, busy: false))
        let calls = await wire.counts()
        XCTAssertEqual(calls["service/run"], 1)
        XCTAssertEqual(calls["service/status"], 3)
    }
}
