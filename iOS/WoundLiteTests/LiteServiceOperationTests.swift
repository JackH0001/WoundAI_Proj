import XCTest
import CryptoKit
import UIKit
@testable import WoundLite

private struct ServiceRecoveryFixture: Decodable {
    let installation: String, capture_id: String, jpeg: String, image_sha256: String
    let available: LiteServiceReply, authorization: LiteServiceReply, prepare: LiteServiceReply, completed: LiteServiceReply
    let signature_binding: [String:String]
    static func load() throws -> Self {
        let u=try XCTUnwrap(Bundle(for:LiteServiceOperationTests.self).url(forResource:"lite_service_recovery",withExtension:"json"))
        return try JSONDecoder().decode(Self.self,from:Data(contentsOf:u))
    }
    var image: Data { Data(base64Encoded:jpeg)! }
    func bytes(_ reply:LiteServiceReply) throws -> Data { try JSONEncoder().encode(reply) }
}

extension LiteServiceOperationTests {
    private func recoverySetup() async throws -> (ServiceRecoveryFixture,ServiceWire,ServiceMemory,LiteServiceClient) {
        let f=try ServiceRecoveryFixture.load(),w=ServiceWire(owner:f.installation),m=ServiceMemory(),c=try client(w,m)
        _=try await c.enqueue(captureID:f.capture_id,jpeg:f.image)
        return (f,w,m,c)
    }
    private func recoveryStart(_ f:ServiceRecoveryFixture) throws -> [ServiceStep] {
        [ServiceStep(action:"prepare",data:try f.bytes(f.available)),
         ServiceStep(action:"recover",data:try f.bytes(f.authorization))]
    }
    private func recoveryFinish(_ f:ServiceRecoveryFixture) throws -> [ServiceStep] {
        [ServiceStep(action:"prepare",data:try f.bytes(f.prepare)),
         ServiceStep(action:"run",data:try f.bytes(f.completed))]
    }
    func testCrossDayGoldenAdoptsOneGenerationBeforeSendingSameImage() async throws {
        let (f,w,m,c)=try await recoverySetup(),image=f.image
        try await w.plan(recoveryStart(f)+recoveryFinish(f))
        let ready=try await c.resume(f.capture_id) { _ in image }
        XCTAssertEqual(ready.operation,f.prepare.operation);XCTAssertEqual(ready.next,"run")
        XCTAssertEqual(ready.recoveryHistory?.count,1);XCTAssertEqual(ready.version,2)
        let done=try await client(w,m).resume(f.capture_id) { id in
            XCTAssertEqual(id,f.capture_id);return image
        }
        XCTAssertEqual(done.note,"confirmed");XCTAssertEqual(done.reply,f.completed)
        let sent=await w.requests();XCTAssertEqual(sent.map{$0.url!.lastPathComponent},["prepare","recover","prepare","run"])
        XCTAssertEqual(sent.filter{$0.url!.lastPathComponent=="run"}.count,1)
        XCTAssertNotNil(sent.last!.httpBody!.range(of:image))
        XCTAssertEqual(done.recoveryHistory?.first?.authorization.parent_operation,f.capture_id)
        _=try await client(w,m).resume(f.capture_id) { _ in XCTFail();return nil }
        let again=await w.requests();XCTAssertEqual(again.count,4)
    }
    func testLostRecoveryResponseAfterRestartReadsAuthorizationInsteadOfNewPhoto() async throws {
        let (f,w,m,c)=try await recoverySetup(),image=f.image
        await w.plan([ServiceStep(action:"prepare",data:try f.bytes(f.available)),ServiceStep(action:"recover",data:Data(),networkError:.timedOut)])
        let waiting=try await c.resume(f.capture_id) { _ in XCTFail();return nil }
        XCTAssertEqual(waiting.operation,f.capture_id);XCTAssertNil(waiting.recoveryHistory)
        try await w.plan([ServiceStep(action:"status",data:f.bytes(f.authorization))]+recoveryFinish(f))
        let done=try await client(w,m,1006).resume(f.capture_id) { _ in image }
        XCTAssertEqual(done.note,"confirmed");XCTAssertEqual(done.recoveryHistory?.count,1)
        let sent=await w.requests();XCTAssertEqual(sent.filter{$0.url!.lastPathComponent=="run"}.count,1)
    }
    func testJournalFailureBeforeAdoptionCannotDispatchSuccessor() async throws {
        let (f,w,m,c)=try await recoverySetup(),image=f.image
        try await w.plan(recoveryStart(f));await m.fail(5)
        do { _=try await c.resume(f.capture_id) { _ in XCTFail();return nil };XCTFail() } catch { }
        let stored=try await client(w,m).stored(f.capture_id)
        XCTAssertEqual(stored.operation,f.capture_id);XCTAssertNil(stored.recoveryHistory)
        let before=await w.requests();XCTAssertEqual(before.count,2)
        try await w.plan([ServiceStep(action:"status",data:f.bytes(f.authorization))]+recoveryFinish(f))
        let done=try await client(w,m).resume(f.capture_id) { _ in image }
        XCTAssertEqual(done.note,"confirmed");XCTAssertEqual(done.recoveryHistory?.count,1)
    }
    func testJournalFailureAfterAdoptionResumesSameSuccessor() async throws {
        let (f,w,m,c)=try await recoverySetup(),image=f.image
        try await w.plan(recoveryStart(f));await m.fail(6)
        do { _=try await c.resume(f.capture_id) { _ in nil };XCTFail() } catch { }
        let stored=try await client(w,m).stored(f.capture_id)
        XCTAssertEqual(stored.operation,f.prepare.operation);XCTAssertEqual(stored.recoveryHistory?.count,1)
        try await w.plan(recoveryFinish(f))
        let done=try await client(w,m).resume(f.capture_id) { _ in image }
        XCTAssertEqual(done.note,"confirmed");XCTAssertEqual(done.recoveryHistory,stored.recoveryHistory)
    }
    func testChangedRecoveryBindingStopsWithoutAdopting() async throws {
        for field in ["parent_operation","image_sha256","successor_operation","parent_day","successor_day"] {
            let (f,w,_,c)=try await recoverySetup()
            var response=try JSONSerialization.jsonObject(with:f.bytes(f.authorization)) as! [String:Any]
            var auth=response["recovery"] as! [String:Any]
            switch field {
            case "parent_day","successor_day":auth[field] = -1
            case "successor_operation":auth[field]=f.capture_id
            default:auth[field]=String(repeating:"b",count:field=="parent_operation" ? 32:64)
            }
            response["recovery"]=auth
            await w.plan([ServiceStep(action:"prepare",data:try f.bytes(f.available)),ServiceStep(action:"recover",data:try JSONSerialization.data(withJSONObject:response))])
            let r=try await c.resume(f.capture_id) { _ in XCTFail();return nil }
            XCTAssertEqual(r.note,"review");XCTAssertEqual(r.operation,f.capture_id);XCTAssertNil(r.recoveryHistory)
        }
    }
    func testExistingPinnedReceiptCannotBecomeSuccessor() async throws {
        let (f,w,m,c)=try await setup(),image=f.image
        await w.plan([ServiceStep(action:"prepare",data:try f.bytes(f.prepare)),ServiceStep(action:"run",data:Data(),networkError:.timedOut)])
        _=try await c.resume(f.capture_id) { _ in image }
        let recovery=try ServiceRecoveryFixture.load()
        await w.plan([ServiceStep(action:"status",data:try recovery.bytes(recovery.authorization))])
        let r=try await client(w,m,1006).resume(f.capture_id) { _ in XCTFail();return nil }
        XCTAssertEqual(r.note,"review");XCTAssertEqual(r.operation,f.capture_id);XCTAssertNil(r.recoveryHistory)
    }
    func testFileJournalRestartKeepsRetiredParentAndCurrentGeneration() async throws {
        let f=try ServiceRecoveryFixture.load(),w=ServiceWire(owner:f.installation),image=f.image
        let dir=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:dir) }
        let c=try client(w,LiteServiceFileJournal(directory:dir))
        _=try await c.enqueue(captureID:f.capture_id,jpeg:image)
        try await w.plan(recoveryStart(f)+recoveryFinish(f))
        let before=try await c.resume(f.capture_id) { _ in image }
        let restarted=try client(w,LiteServiceFileJournal(directory:dir))
        let saved=try await restarted.stored(f.capture_id);XCTAssertEqual(saved,before)
        let done=try await restarted.resume(f.capture_id) { _ in image }
        XCTAssertEqual(done.note,"confirmed");XCTAssertEqual(done.recoveryHistory,before.recoveryHistory)
    }
    func testRecoverySignatureMatchesPythonGoldenBytes() throws {
        let row=try ServiceRecoveryFixture.load().signature_binding
        let data=try LiteAttestRequest.clientData(audience:row["audience"]!,installation:row["installation"]!,
            keyID:Data(base64Encoded:row["key_id"]!)!,challenge:Data(base64Encoded:row["challenge"]!)!,
            requestID:row["request_id"]!,method:row["method"]!,path:row["path"]!,contentType:row["content_type"]!,
            body:Data(base64Encoded:row["body"]!)!)
        XCTAssertEqual(data.base64EncodedString(),row["expected_client_data"])
        XCTAssertEqual(LiteServiceBytes.hash(data),row["expected_sha256"])
    }
}

private struct ServiceResubmitFixture: Decodable {
    let installation: String, capture_id: String, jpeg: String
    let cancelled: LiteServiceReply, authorization: LiteServiceReply, prepare: LiteServiceReply, completed: LiteServiceReply
    let signature_binding: [String:String]
    var image: Data { Data(base64Encoded:jpeg)! }
    func bytes(_ v:LiteServiceReply) throws -> Data { try JSONEncoder().encode(v) }
    static func load() throws -> Self {
        let u=try XCTUnwrap(Bundle(for:LiteServiceOperationTests.self).url(forResource:"lite_service_resubmit",withExtension:"json"))
        return try JSONDecoder().decode(Self.self,from:Data(contentsOf:u))
    }
}

extension LiteServiceOperationTests {
    private func expiredSetup(reason:String? = "reservation_expired") async throws -> (ServiceResubmitFixture,ServiceWire,ServiceMemory,LiteServiceClient) {
        let f=try ServiceResubmitFixture.load(),w=ServiceWire(owner:f.installation),m=ServiceMemory(),c=try client(w,m)
        _=try await c.enqueue(captureID:f.capture_id,jpeg:f.image)
        var cancelled=f.cancelled;cancelled.cancel_reason=reason
        await w.plan([ServiceStep(action:"prepare",data:try f.bytes(cancelled))])
        _=try await c.resume(f.capture_id) { _ in XCTFail();return nil }
        return (f,w,m,c)
    }
    private func resubmitSteps(_ f:ServiceResubmitFixture) throws -> [ServiceStep] {
        [ServiceStep(action:"resubmit",data:try f.bytes(f.authorization)),
         ServiceStep(action:"prepare",data:try f.bytes(f.prepare)),
         ServiceStep(action:"run",data:try f.bytes(f.completed))]
    }
    func testLeaseExpiryShowsExplicitResubmitWithoutAutomaticNetwork() async throws {
        let (f,w,m,c)=try await expiredSetup()
        let r=try await c.stored(f.capture_id)
        XCTAssertEqual(r.note,"reservationExpired");XCTAssertTrue(r.canResubmit)
        XCTAssertTrue(r.message.contains("預留已逾時"));XCTAssertFalse(r.message.contains("未通過"))
        _=try await client(w,m).resume(f.capture_id) { _ in XCTFail();return nil }
        let sent=await w.requests();XCTAssertEqual(sent.count,1)
    }
    func testExplicitResubmitPersistsIntentAndSuccessorBeforeSending() async throws {
        let (f,w,m,c)=try await expiredSetup(),image=f.image
        let intent=try await c.requestResubmission(f.capture_id)
        XCTAssertEqual(intent.operation,f.capture_id);XCTAssertEqual(intent.next,"resubmit")
        XCTAssertTrue(intent.resubmitRequested == true);XCTAssertFalse(intent.canResubmit)
        let before=await w.requests();XCTAssertEqual(before.count,1)
        try await w.plan(resubmitSteps(f))
        let done=try await client(w,m).resume(f.capture_id) { _ in image }
        XCTAssertEqual(done.note,"confirmed");XCTAssertEqual(done.recoveryHistory?.count,1)
        XCTAssertEqual(done.recoveryHistory?.first?.priorReply,f.cancelled)
        XCTAssertEqual(done.recoveryHistory?.first?.authorization.version,2)
        XCTAssertNil(done.resubmitRequested)
        _=try await c.resume(f.capture_id) { _ in XCTFail();return nil }
        let sent=await w.requests();XCTAssertEqual(sent.map{$0.url!.lastPathComponent},["prepare","resubmit","prepare","run"])
    }
    func testPreflightRejectedAndUnknownCancelledNeverOfferResubmit() async throws {
        for reason in ["preflight_rejected","cancelled_unknown",nil] {
            let (f,w,_,c)=try await expiredSetup(reason:reason)
            let r=try await c.stored(f.capture_id);XCTAssertFalse(r.canResubmit)
            XCTAssertEqual(r.note,reason == "preflight_rejected" ? "rejected":"cancelled")
            do { _=try await c.requestResubmission(f.capture_id);XCTFail() } catch { }
            let sent=await w.requests();XCTAssertEqual(sent.count,1)
        }
    }
    func testIntentSaveFailureCannotSendOrChangeOperation() async throws {
        let (f,w,m,c)=try await expiredSetup();await m.fail(4)
        do { _=try await c.requestResubmission(f.capture_id);XCTFail() } catch { }
        let r=try await c.stored(f.capture_id);XCTAssertNil(r.resubmitRequested);XCTAssertTrue(r.canResubmit)
        let sent=await w.requests();XCTAssertEqual(sent.count,1)
    }
    func testCheckingAnInterruptedResubmissionWaitsForAnotherTap() async throws {
        let (fixture, wire, journal, first) = try await expiredSetup()
        _ = try await first.requestResubmission(fixture.capture_id)
        await wire.plan([ServiceStep(action: "resubmit", data: Data(), networkError: .timedOut)])
        _ = try await first.resume(fixture.capture_id) { _ in XCTFail(); return nil }
        let client = try client(wire, journal, 1006)
        await wire.plan([ServiceStep(action: "status", data: try fixture.bytes(fixture.cancelled))])
        let pending = try await client.resume(fixture.capture_id, statusOnly: true) { _ in XCTFail(); return nil }
        XCTAssertEqual(pending.next, "resubmit")
        XCTAssertTrue(pending.needsLegacyAccountCheck)
        XCTAssertEqual(pending.message, "請點「查詢這次辨識結果」查看進度。查詢不會重送照片。")
        var bound = pending
        bound.dispatchAccountSHA256 = String(repeating: "a", count: 64)
        XCTAssertFalse(bound.needsLegacyAccountCheck)
        XCTAssertEqual(bound.message, "已保留重送選擇。請點「送出原照片繼續辨識」，重新確認額度。")
        XCTAssertEqual(pending.operation, fixture.capture_id)
        XCTAssertFalse(pending.canResubmit)
        let checked = try await client.resume(fixture.capture_id, statusOnly: true) { _ in XCTFail(); return nil }
        XCTAssertEqual(checked, pending)
        let requests = await wire.requests()
        XCTAssertEqual(requests.compactMap { $0.url?.lastPathComponent }, ["prepare", "resubmit", "status"])
        try await wire.plan(resubmitSteps(fixture))
        let done = try await client.resume(fixture.capture_id) { _ in fixture.image }
        XCTAssertEqual(done.note, "confirmed")
        XCTAssertEqual(done.recoveryHistory?.count, 1)
        let finished = await wire.requests()
        XCTAssertEqual(finished.filter { $0.url?.lastPathComponent == "run" }.count, 1)
    }

    func testLostResubmitReplyRestartsWithSameExplicitIntent() async throws {
        let (f,w,m,c)=try await expiredSetup(),image=f.image
        _=try await c.requestResubmission(f.capture_id)
        await w.plan([ServiceStep(action:"resubmit",data:Data(),networkError:.timedOut)])
        let waiting=try await c.resume(f.capture_id) { _ in XCTFail();return nil }
        XCTAssertEqual(waiting.operation,f.capture_id);XCTAssertTrue(waiting.resubmitRequested == true)
        try await w.plan([ServiceStep(action:"status",data:f.bytes(f.cancelled))]+resubmitSteps(f))
        let ready=try await client(w,m,1006).resume(f.capture_id) { _ in image }
        XCTAssertEqual(ready.next,"run")
        let done=try await client(w,m,1006).resume(f.capture_id) { _ in image }
        XCTAssertEqual(done.note,"confirmed");XCTAssertEqual(done.recoveryHistory?.count,1)
        let sent=await w.requests();XCTAssertEqual(sent.filter{$0.url!.lastPathComponent=="run"}.count,1)
    }
    func testSuccessorSaveFailureKeepsParentAndExplicitIntent() async throws {
        let (f,w,m,c)=try await expiredSetup(),image=f.image
        _=try await c.requestResubmission(f.capture_id);await m.fail(6)
        await w.plan([ServiceStep(action:"resubmit",data:try f.bytes(f.authorization))])
        do { _=try await c.resume(f.capture_id) { _ in XCTFail();return nil };XCTFail() } catch { }
        let r=try await c.stored(f.capture_id)
        XCTAssertEqual(r.operation,f.capture_id);XCTAssertNil(r.recoveryHistory)
        try await w.plan([ServiceStep(action:"status",data:f.bytes(f.cancelled))]+resubmitSteps(f))
        _=try await c.resume(f.capture_id) { _ in image }
        let done=try await c.resume(f.capture_id) { _ in image }
        XCTAssertEqual(done.note,"confirmed")
        let sent=await w.requests();XCTAssertEqual(sent.filter{$0.url!.lastPathComponent=="run"}.count,1)
    }
    func testResubmitRechecksQuotaWithoutNewPhotoOrMoreOperations() async throws {
        let (f,w,_,c)=try await expiredSetup()
        _=try await c.requestResubmission(f.capture_id)
        await w.plan([ServiceStep(action:"resubmit",data:try f.bytes(f.authorization)),
                      ServiceStep(action:"prepare",data:error("lite_usage_limit"),code:429,wait:"30")])
        let r=try await c.resume(f.capture_id) { _ in XCTFail();return nil }
        XCTAssertEqual(r.note,"quota");XCTAssertEqual(r.operation,f.prepare.operation)
        XCTAssertEqual(r.recoveryHistory?.count,1);XCTAssertFalse(r.canResubmit)
        let sent=await w.requests();XCTAssertEqual(sent.count,3)
    }
    func testResubmitBindingMismatchCannotAdopt() async throws {
        for field in ["parent_request_digest","fence_sha256","reason"] {
            let (f,w,_,c)=try await expiredSetup()
            _=try await c.requestResubmission(f.capture_id)
            var reply=try JSONSerialization.jsonObject(with:f.bytes(f.authorization)) as! [String:Any]
            var auth=reply["recovery"] as! [String:Any];auth[field]=field == "reason" ? "preflight_rejected":String(repeating:"e",count:64);reply["recovery"]=auth
            await w.plan([ServiceStep(action:"resubmit",data:try JSONSerialization.data(withJSONObject:reply))])
            let r=try await c.resume(f.capture_id) { _ in XCTFail();return nil }
            XCTAssertEqual(r.note,"review");XCTAssertEqual(r.operation,f.capture_id)
        }
    }
    func testUnrequestedResubmitAuthorizationIsRejected() async throws {
        let f=try ServiceResubmitFixture.load(),w=ServiceWire(owner:f.installation),m=ServiceMemory(),c=try client(w,m)
        _=try await c.enqueue(captureID:f.capture_id,jpeg:f.image)
        await w.plan([ServiceStep(action:"prepare",data:try f.bytes(f.authorization))])
        let r=try await c.resume(f.capture_id) { _ in XCTFail();return nil }
        XCTAssertEqual(r.note,"review");XCTAssertEqual(r.operation,f.capture_id)
    }
    func testDoubleResubmitTapCannotPersistSecondIntent() async throws {
        let (f,w,_,c)=try await expiredSetup()
        let r=try await c.requestResubmission(f.capture_id)
        do { _=try await c.requestResubmission(f.capture_id);XCTFail() } catch { }
        let stored=try await c.stored(f.capture_id);XCTAssertEqual(stored,r)
        let sent=await w.requests();XCTAssertEqual(sent.count,1)
    }
    func testResubmitSignatureMatchesPythonGoldenBytes() throws {
        let row=try ServiceResubmitFixture.load().signature_binding
        let data=try LiteAttestRequest.clientData(audience:row["audience"]!,installation:row["installation"]!,
            keyID:Data(base64Encoded:row["key_id"]!)!,challenge:Data(base64Encoded:row["challenge"]!)!,
            requestID:row["request_id"]!,method:row["method"]!,path:row["path"]!,contentType:row["content_type"]!,
            body:Data(base64Encoded:row["body"]!)!)
        XCTAssertEqual(data.base64EncodedString(),row["expected_client_data"])
        XCTAssertEqual(LiteServiceBytes.hash(data),row["expected_sha256"])
    }
}

private struct ServiceFixture: Decodable {
    let installation: String, capture_id: String, jpeg: String, image_sha256: String
    let prepare: LiteServiceReply, completed: LiteServiceReply
    let signature_bindings: [[String:String]]
    static func load() throws -> Self {
        let url=try XCTUnwrap(Bundle(for:LiteServiceOperationTests.self).url(forResource:"lite_service_operation",withExtension:"json"))
        return try JSONDecoder().decode(Self.self,from:Data(contentsOf:url))
    }
    var image: Data { Data(base64Encoded:jpeg)! }
    func bytes(_ value: LiteServiceReply) throws -> Data { try JSONEncoder().encode(value) }
    func changed(_ change: (inout [String:Any]) -> Void) throws -> Data {
        var value=try JSONSerialization.jsonObject(with:bytes(completed)) as! [String:Any]
        change(&value); return try JSONSerialization.data(withJSONObject:value)
    }
}

private actor ServiceMemory: LiteServiceJournal {
    var entries=[String:Data](), writes=0, failAt=0
    func load(_ id: String) -> Data? { entries[id] }
    func replace(_ id: String, expected: Data?, with data: Data) throws {
        writes += 1
        if writes == failAt { throw LiteServiceFailure.invalidState }
        guard entries[id] == expected else { throw LiteServiceFailure.conflict };entries[id]=data
    }
    func fail(_ n:Int) { failAt=n }
    func corrupt(_ id:String,_ data:Data) { entries[id]=data }
}

private actor VerifiedServiceWire: LiteAccountBoundServiceTransport {
    let wire: ServiceWire
    let account = String(repeating: "a", count: 64)
    private(set) var actions: [String] = []
    private(set) var expectations: [String?] = []
    init(_ wire: ServiceWire) { self.wire = wire }
    func installation() async throws -> String { await wire.installation() }
    func localRecognitionAccount(installation: String) async throws -> String {
        guard await wire.installation() == installation else { throw LiteServiceFailure.conflict }
        return account
    }
    func verifyRecognitionAccount(_ expected: String, installation: String) async throws {
        guard expected == account, await wire.installation() == installation else { throw LiteServiceFailure.conflict }
    }
    func send(_ request: URLRequest, installation: String) async throws -> (Data, HTTPURLResponse) {
        XCTFail("Account-aware transport must verify every recognition request")
        throw LiteServiceFailure.conflict
    }
    func sendRecognition(_ request: URLRequest, installation: String, expectedAccount: String?,
                         mayBeUnsubmitted: Bool) async throws
        -> (data: Data, http: HTTPURLResponse, accountSHA256: String) {
        actions.append(request.url!.lastPathComponent)
        expectations.append(expectedAccount)
        if let expectedAccount { try await verifyRecognitionAccount(expectedAccount, installation: installation) }
        let reply = try await wire.send(request, installation: installation)
        return (reply.0, reply.1, account)
    }
}

private struct ServiceStep: Sendable {
    let action: String, data: Data
    var code=200
    var networkError: URLError.Code?
    var wait: String?
    var delay=false
    var contentType: String?
    var ambiguousCapacity = false
}
private actor ServiceWire: LiteAuthenticatedTransport {
    var owner: String
    var steps=[ServiceStep](),sent=[URLRequest]()
    init(owner:String) { self.owner=owner }
    func installation() -> String { owner }
    func changeOwner() { owner="changed-installation" }
    func plan(_ list:[ServiceStep]) { steps=list }
    func requests() -> [URLRequest] { sent }
    func send(_ request:URLRequest,installation:String) async throws -> (Data,HTTPURLResponse) {
        sent.append(request)
        guard owner == installation, !steps.isEmpty else { throw LiteServiceFailure.invalidState }
        let s=steps.removeFirst()
        guard request.url?.lastPathComponent == s.action else { throw LiteServiceFailure.invalidState }
        if s.delay { try await Task.sleep(nanoseconds:100_000_000) }
        if let networkError = s.networkError { throw URLError(networkError) }
        if s.ambiguousCapacity { throw ResearchCapacityWait(notBefore: Date(timeIntervalSince1970: 1060)) }
        var headers = [String: String]()
        headers["Retry-After"] = s.wait
        headers["Content-Type"] = s.contentType
        return (s.data,HTTPURLResponse(url:request.url!,statusCode:s.code,httpVersion:nil,headerFields:headers)!)
    }
}

/// The 429 is returned by the unsigned challenge endpoint; the business wire
/// only sees requests that the real signing client actually sent.
private actor RecognitionChallengeHTTP: LiteAttestTransport {
    let attest = AttestHTTPDouble()
    let business = ServiceWire(owner: String(repeating: "a", count: 32))
    private let device = AttestDeviceDouble(), vault = AttestMemory()
    private var serverTime = 1000
    private var throttle: (after: Int, header: String?, body: Data)?
    private(set) var challengeCount = 0

    func throttleChallenge(after: Int = 0, header: String?, body: Data) {
        throttle = (after, header, body)
    }

    func signer(origin: URL, at time: Double) async throws -> LiteSignedServiceTransport {
        serverTime = Int(time)
        let client = try LiteAttestClient(origin: origin, audience: "lite-test", device: device,
            persistence: vault, transport: self, now: { Date(timeIntervalSince1970: time) })
        _ = try await client.registeredInstallation()
        return LiteSignedServiceTransport(client: client, allowService: { true })
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let url = try XCTUnwrap(request.url)
        if url.path.hasPrefix("/api/v1/lite/attest/") {
            if url.lastPathComponent == "challenge" {
                challengeCount += 1
                if let wait = throttle {
                    if wait.after == 0 {
                        throttle = nil
                        var headers = ["Content-Type": "application/json"]
                        headers["Retry-After"] = wait.header
                        return (wait.body, HTTPURLResponse(url: url, statusCode: 429, httpVersion: nil, headerFields: headers)!)
                    }
                    throttle = (wait.after - 1, wait.header, wait.body)
                }
            }
            let (data, response) = try await attest.send(request)
            if url.lastPathComponent == "challenge", response.statusCode == 200 {
                var value = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
                value["expires_at"] = serverTime + 120
                return (try JSONSerialization.data(withJSONObject: value), response)
            }
            return (data, response)
        }
        return try await business.send(request, installation: attest.owner)
    }
}

@MainActor
final class LiteServiceOperationTests: XCTestCase {
    private let origin=URL(string:"https://lite.invalid")!
    private func client(_ wire:any LiteAuthenticatedTransport,_ store:any LiteServiceJournal,_ time:Double=1000) throws -> LiteServiceClient {
        try LiteServiceClient(origin:origin,transport:wire,journal:store,now:{ Date(timeIntervalSince1970:time) })
    }
    private func setup() async throws -> (ServiceFixture,ServiceWire,ServiceMemory,LiteServiceClient) {
        let f=try ServiceFixture.load(),w=ServiceWire(owner:f.installation),m=ServiceMemory()
        let c=try client(w,m);_=try await c.enqueue(captureID:f.capture_id,jpeg:f.image)
        return (f,w,m,c)
    }
    private func doneSteps(_ f:ServiceFixture) throws -> [ServiceStep] {
        [ServiceStep(action:"prepare",data:try f.bytes(f.prepare)),ServiceStep(action:"run",data:try f.bytes(f.completed))]
    }
    private func error(_ name:String) -> Data { try! JSONSerialization.data(withJSONObject:["error":name]) }

    private func signedRecognition() async throws -> (ServiceFixture, RecognitionChallengeHTTP, ServiceMemory, LiteServiceClient) {
        let f = try ServiceFixture.load(), http = RecognitionChallengeHTTP(), memory = ServiceMemory()
        let service = try await client(http.signer(origin: origin, at: 1000), memory)
        _ = try await service.enqueue(captureID: f.capture_id, jpeg: f.image)
        return (f, http, memory, service)
    }

    func testGenericChallengeStillBoundsUnexpectedLongWaitAtOneHour() async throws {
        let (f, http, _, service) = try await signedRecognition()
        await http.throttleChallenge(header: "7200", body: Data(#"{"error":"busy","retry_after":7200}"#.utf8))
        let hold = try await service.resume(f.capture_id) { _ in XCTFail(); return nil }
        XCTAssertNil(hold.serviceBudget)
        XCTAssertEqual(hold.retryAt, 4600)
        XCTAssertEqual(hold.note, "capacity")
    }

    func testPrepareChallengeWaitPersistsItsDeadlineBeforeSendingTheOriginalPhoto() async throws {
        for (header, body, seconds) in [("20", 0, 20), ("", 60, 60), ("20", 33, 33), ("20", 7200, 7200), ("9999999", 10, 86400), ("invalid", 0, 5)] {
            let (f, http, memory, service) = try await signedRecognition()
            let bytes = try JSONSerialization.data(withJSONObject: ["error": "lite_service_budget", "retry_after": body])
            await http.throttleChallenge(header: header.isEmpty ? nil : header, body: bytes)
            let blocked = try await service.resume(f.capture_id) { _ in XCTFail("unsent prepare read the photo"); return nil }
            XCTAssertEqual(blocked.next, "prepare")
            XCTAssertEqual(blocked.note, "capacity")
            XCTAssertEqual(blocked.retryAt, 1000 + Double(seconds))
            let challenges = await http.challengeCount
            let earlyTime = 999 + Double(seconds)
            let early = try await client(http.signer(origin: origin, at: earlyTime), memory, earlyTime)
            let unchanged = try await early.resume(f.capture_id) { _ in XCTFail(); return nil }
            XCTAssertEqual(unchanged, blocked)
            let earlyChallenges = await http.challengeCount, earlyPosts = await http.business.requests()
            XCTAssertEqual(earlyChallenges, challenges)
            XCTAssertTrue(earlyPosts.isEmpty)
            guard blocked.next == "prepare", unchanged == blocked else { continue }
            await http.business.plan(try doneSteps(f))
            let dueTime = 1000 + Double(seconds)
            let due = try await client(http.signer(origin: origin, at: dueTime), memory, dueTime)
            let jpeg = f.image
            let done = try await due.resume(f.capture_id) { _ in jpeg }
            XCTAssertEqual(done.note, "confirmed")
            XCTAssertEqual(done.operation, blocked.operation)
            XCTAssertEqual(done.imageSHA256, blocked.imageSHA256)
            let posts = await http.business.requests()
            XCTAssertEqual(posts.map { $0.url?.lastPathComponent }, ["prepare", "run"])
        }
    }

    func testRunAndStatusChallengeWaitQueryTheOriginalReceiptWithoutResendingThePhoto() async throws {
        for lostRunReply in [false, true] {
            let (f, http, memory, service) = try await signedRecognition()
            let rejection = Data(#"{"error":"lite_service_budget","retry_after":60}"#.utf8)
            let prepared = ServiceStep(action: "prepare", data: try f.bytes(f.prepare))
            await http.business.plan(lostRunReply ? [prepared, ServiceStep(action: "run", data: Data(), networkError: .timedOut)] : [prepared])
            if !lostRunReply { await http.throttleChallenge(after: 1, header: "20", body: rejection) }
            let jpeg = f.image
            var blocked = try await service.resume(f.capture_id) { _ in jpeg }
            if lostRunReply {
                await http.throttleChallenge(header: "20", body: rejection)
                let check = try await client(http.signer(origin: origin, at: 1005), memory, 1005)
                blocked = try await check.resume(f.capture_id, statusOnly: true) { _ in XCTFail(); return nil }
            }
            XCTAssertEqual(blocked.note, "capacity")
            XCTAssertEqual(blocked.next, "status")
            let deadline: Double = lostRunReply ? 1065 : 1060
            XCTAssertEqual(blocked.retryAt, deadline)
            XCTAssertEqual(blocked.requestDigest, f.prepare.receipt?.request_digest)
            let prior = await http.business.requests(), challenges = await http.challengeCount
            XCTAssertEqual(prior.map { $0.url?.lastPathComponent }, lostRunReply ? ["prepare", "run"] : ["prepare"])
            let early = try await client(http.signer(origin: origin, at: deadline - 1), memory, deadline - 1)
            let saved = try await early.resume(f.capture_id) { _ in XCTFail(); return nil }
            XCTAssertEqual(saved, blocked)
            let earlyChallenges = await http.challengeCount
            XCTAssertEqual(earlyChallenges, challenges)
            guard saved == blocked else { continue }
            await http.business.plan([ServiceStep(action: "status", data: try f.bytes(f.completed))])
            let due = try await client(http.signer(origin: origin, at: deadline), memory, deadline)
            let done = try await due.resume(f.capture_id, statusOnly: true) { _ in XCTFail("reread photo for stored receipt"); return nil }
            XCTAssertEqual(done.note, "confirmed")
            XCTAssertEqual(done.operation, blocked.operation)
            let requests = await http.business.requests()
            XCTAssertEqual(requests.map { $0.url?.lastPathComponent }, prior.map { $0.url?.lastPathComponent } + ["status"])
        }
    }

    func testCapacityErrorFromAnUnspecifiedTransportDoesNotAuthorizeAnotherPrepareOrRun() async throws {
        let (f, wire, memory, service) = try await setup()
        let jpeg = f.image
        await wire.plan([
            ServiceStep(action: "prepare", data: try f.bytes(f.prepare)),
            ServiceStep(action: "run", data: Data(), ambiguousCapacity: true)
        ])
        let waiting = try await service.resume(f.capture_id) { _ in jpeg }
        XCTAssertEqual(waiting.next, "status")
        XCTAssertEqual(waiting.note, "unavailable")
        await wire.plan([ServiceStep(action: "status", data: try f.bytes(f.completed))])
        let done = try await client(wire, memory, waiting.retryAt).resume(f.capture_id) { _ in XCTFail(); return nil }
        XCTAssertEqual(done.operation, waiting.operation)
        XCTAssertEqual(done.note, "confirmed")
        let requests = await wire.requests()
        XCTAssertEqual(requests.map { $0.url?.lastPathComponent }, ["prepare", "run", "status"])
    }

    func testVerifiedAccountSurvivesResubmissionAndSuccessorPrepare() async throws {
        let f = try ServiceResubmitFixture.load(), wire = ServiceWire(owner: f.installation)
        let checked = VerifiedServiceWire(wire), memory = ServiceMemory()
        let service = try client(checked, memory), image = f.image
        _ = try await service.enqueue(captureID: f.capture_id, jpeg: image)
        await wire.plan([ServiceStep(action: "prepare", data: try f.bytes(f.cancelled))])
        let expired = try await service.resume(f.capture_id) { _ in XCTFail(); return nil }
        let account = String(repeating: "a", count: 64)
        XCTAssertEqual(expired.accountSHA256, account)
        _ = try await service.requestResubmission(f.capture_id)
        try await wire.plan(resubmitSteps(f))
        let done = try await client(checked, memory).resume(f.capture_id) { _ in image }
        XCTAssertEqual(done.note, "confirmed")
        XCTAssertEqual(done.accountSHA256, account)
        let actions = await checked.actions, expected = await checked.expectations
        XCTAssertEqual(actions, ["prepare", "resubmit", "prepare", "run"])
        XCTAssertEqual(expected, [account, account, account, account])
    }

    func testBoundReceiptRefusesLegacyTransportWithoutDispatch() async throws {
        let (f, wire, memory, _) = try await setup(), checked = VerifiedServiceWire(wire)
        await wire.plan([ServiceStep(action: "prepare", data: try f.bytes(f.prepare)),
                         ServiceStep(action: "run", data: Data(), networkError: .timedOut)])
        let image = f.image
        let interrupted = try await client(checked, memory).resume(f.capture_id) { _ in image }
        XCTAssertEqual(interrupted.accountSHA256, String(repeating: "a", count: 64))
        let blocked = try await client(wire, memory, 1010).resume(f.capture_id) { _ in XCTFail(); return nil }
        XCTAssertEqual(blocked.accountSHA256, interrupted.accountSHA256)
        XCTAssertEqual(blocked.note, "unavailable")
        let requests = await wire.requests()
        XCTAssertEqual(requests.map { $0.url!.lastPathComponent }, ["prepare", "run"])
    }

    func testUnauthenticatedOrInvalidPrepareReceiptDoesNotBind() async throws {
        let (f, wire, memory, service) = try await setup(), image = f.image
        let original = try await service.stored(f.capture_id)
        let raw = try XCTUnwrap(try JSONSerialization.jsonObject(with: JSONEncoder().encode(original)) as? [String: Any])
        XCTAssertNil(raw["accountSHA256"])
        try await wire.plan(doneSteps(f))
        let legacy = try await service.resume(f.capture_id) { _ in image }
        XCTAssertNil(legacy.accountSHA256)
        let restarted = try await client(VerifiedServiceWire(wire), memory).resume(f.capture_id) { _ in XCTFail(); return nil }
        XCTAssertEqual(restarted, legacy)
        let (other, badWire, badMemory, _) = try await setup()
        let invalid = try other.changed { $0["operation"] = String(repeating: "f", count: 32) }
        await badWire.plan([ServiceStep(action: "prepare", data: invalid)])
        let rejected = try await client(VerifiedServiceWire(badWire), badMemory).resume(other.capture_id) { _ in XCTFail(); return nil }
        XCTAssertEqual(rejected.note, "review")
        XCTAssertNil(rejected.accountSHA256)
    }

    func testPythonGoldenResponsePersistsResultAndExactImageOnce() async throws {
        let (f,w,m,c)=try await setup();try await w.plan(doneSteps(f));let image=f.image
        let result=try await c.resume(f.capture_id) { _ in image }
        XCTAssertEqual(result.note,"confirmed");XCTAssertEqual(result.reply?.result,f.completed.result)
        XCTAssertTrue(result.message.contains("尚未存入量測紀錄或研究庫"))
        let sent=await w.requests();XCTAssertEqual(sent.map { $0.url!.lastPathComponent },["prepare","run"])
        let body=try XCTUnwrap(sent.last?.httpBody);XCTAssertNotNil(body.range(of:image))
        for forbidden in ["raw_depth","consent_epoch","paid","research_consent"] { XCTAssertNil(body.range(of:Data(forbidden.utf8))) }
        let stored=try await client(w,m).stored(f.capture_id);XCTAssertEqual(stored,result)
    }

    func testSavedPreviewRequiresTheExactCompletedPhotoEvenAtIdenticalDimensions() async throws {
        let (fixture, wire, _, client) = try await setup()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = LocalImageStore(directory: directory)
        let jpeg = fixture.image
        let original = try XCTUnwrap(store.save(jpeg: jpeg))
        let ready = try await client.stored(fixture.capture_id)
        let pendingImage = await ImageLoadQueue.shared.verifiedServiceImage(journal: ready, store: store, name: original)
        XCTAssertNil(pendingImage)
        try await wire.plan(doneSteps(fixture))
        let completed = try await client.resume(fixture.capture_id) { _ in jpeg }
        let sameSize = CGSize(width: completed.width, height: completed.height)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let replacement = UIGraphicsImageRenderer(size: sameSize, format: format).image { ctx in
            UIColor.cyan.setFill()
            ctx.fill(CGRect(origin: .zero, size: sameSize))
        }
        let otherJPEG = try XCTUnwrap(replacement.jpegData(compressionQuality: 0.92))
        let other = try XCTUnwrap(store.save(jpeg: otherJPEG))
        XCTAssertNotEqual(LiteServiceBytes.hash(jpeg), LiteServiceBytes.hash(otherJPEG))
        let originalImage = await ImageLoadQueue.shared.verifiedServiceImage(journal: completed, store: store, name: original)
        let otherImage = await ImageLoadQueue.shared.verifiedServiceImage(journal: completed, store: store, name: other)
        let missing = await ImageLoadQueue.shared.verifiedServiceImage(journal: completed, store: store, name: "missing")
        XCTAssertNotNil(originalImage)
        XCTAssertNil(otherImage)
        XCTAssertNil(missing)
        XCTAssertEqual(store.rawBytes(original), jpeg)
        XCTAssertEqual(store.rawBytes(other), otherJPEG)
        let reread = try await client.stored(fixture.capture_id)
        XCTAssertEqual(reread, completed)
        let sent = await wire.requests()
        XCTAssertEqual(sent.map { $0.url?.lastPathComponent }, ["prepare", "run"])
    }
    func testCompletedOperationIsLocalReadWithoutImageOrNetwork() async throws {
        let (f,w,m,c)=try await setup();try await w.plan(doneSteps(f));let image=f.image
        _=try await c.resume(f.capture_id) { _ in image }
        let result=try await client(w,m).resume(f.capture_id) { _ in throw LiteServiceFailure.missingImage }
        XCTAssertEqual(result.note,"confirmed");let requests=await w.requests();XCTAssertEqual(requests.count,2)
    }
    func testLostRunResponseAfterRestartUsesStatusWithoutImage() async throws {
        let (f,w,m,c)=try await setup();let image=f.image
        await w.plan([ServiceStep(action:"prepare",data:try f.bytes(f.prepare)),ServiceStep(action:"run",data:Data(),networkError:.timedOut)])
        let waiting=try await c.resume(f.capture_id) { _ in image };XCTAssertEqual(waiting.next,"status")
        await w.plan([ServiceStep(action:"status",data:try f.bytes(f.completed))])
        let result=try await client(w,m,1006).resume(f.capture_id) { _ in throw LiteServiceFailure.missingImage }
        XCTAssertEqual(result.note,"confirmed")
        let sent=await w.requests();XCTAssertEqual(sent.count,3);XCTAssertLessThan(sent[2].httpBody!.count,200)
        XCTAssertNil(sent[2].httpBody!.range(of:image));XCTAssertEqual(result.operation,f.capture_id)
    }
    func testLostPrepareAndUnknownStatusReuseSameOperation() async throws {
        let (f,w,m,c)=try await setup();let image=f.image
        await w.plan([ServiceStep(action:"prepare",data:Data(),networkError:.timedOut)])
        _=try await c.resume(f.capture_id) { _ in image }
        await w.plan([unsubmittedStatus]+(try doneSteps(f)))
        let resumed = try client(w,m,1006)
        let waiting = try await resumed.resume(f.capture_id) { _ in XCTFail(); return nil }
        XCTAssertEqual(waiting.next,"prepare")
        let result=try await resumed.resume(f.capture_id) { _ in image }
        XCTAssertEqual(result.note,"confirmed")
        let sent=await w.requests();let a=try JSONSerialization.jsonObject(with:sent[0].httpBody!) as! [String:String]
        let b=try JSONSerialization.jsonObject(with:sent[2].httpBody!) as! [String:String];XCTAssertEqual(a,b)
    }
    func testPreparedStatusAllowsSendingOnlyWhenServerSaysReady() async throws {
        let (f,w,m,c)=try await setup();let image=f.image
        await w.plan([ServiceStep(action:"prepare",data:Data(),networkError:.timedOut)])
        _=try await c.resume(f.capture_id) { _ in image }
        await w.plan([ServiceStep(action:"status",data:try f.bytes(f.prepare)),ServiceStep(action:"run",data:try f.bytes(f.completed))])
        let result=try await client(w,m,1006).resume(f.capture_id) { _ in image };XCTAssertEqual(result.note,"confirmed")
    }
    func testPendingResponseDoesNotSpinOrResendImage() async throws {
        let (f,w,_,c)=try await setup();let image=f.image
        var pending=try JSONSerialization.jsonObject(with:f.bytes(f.prepare)) as! [String:Any]
        pending["state"]="pending";pending["retry_action"]="status"
        var receipt=pending["receipt"] as! [String:Any];receipt["outcome"]="running";pending["receipt"]=receipt
        await w.plan([ServiceStep(action:"prepare",data:try JSONSerialization.data(withJSONObject:pending),code:202)])
        let r=try await c.resume(f.capture_id) { _ in image };XCTAssertEqual(r.note,"pending")
        _=try await c.resume(f.capture_id) { _ in throw LiteServiceFailure.missingImage }
        let sent=await w.requests();XCTAssertEqual(sent.count,1);XCTAssertEqual(r.retryAt,1005)
    }
    func testEnqueueCannotReplaceImageOrRecreateExistingOperation() async throws {
        let (f,w,_,c)=try await setup()
        let original=try await c.stored(f.capture_id)
        let same=try await c.enqueue(captureID:f.capture_id,jpeg:f.image);XCTAssertEqual(same,original)
        do { _=try await c.enqueue(captureID:f.capture_id,jpeg:f.image+Data([0]));XCTFail() } catch { }
        let restored=try await c.stored(f.capture_id);XCTAssertEqual(restored,original)
        let sent=await w.requests();XCTAssertTrue(sent.isEmpty)
    }
    func testMissingOrDifferentLocalImageStopsBeforeUpload() async throws {
        let (f,w,_,c)=try await setup()
        await w.plan([ServiceStep(action:"prepare",data:try f.bytes(f.prepare))])
        let r=try await c.resume(f.capture_id) { _ in Data([1,2,3]) }
        XCTAssertEqual(r.note,"missingImage");XCTAssertEqual(r.next,"none")
        let sent=await w.requests();XCTAssertEqual(sent.count,1)
    }
    func testTamperedResultHashDoesNotClaimCompletion() async throws {
        let (f,w,_,c)=try await setup();let image=f.image
        let corrupt=try f.changed { $0["result_json"]="{}" }
        await w.plan([ServiceStep(action:"prepare",data:try f.bytes(f.prepare)),ServiceStep(action:"run",data:corrupt)])
        let r=try await c.resume(f.capture_id) { _ in image };XCTAssertEqual(r.note,"review");XCTAssertEqual(r.next,"none")
        XCTAssertNotEqual(r.reply?.state,"completed")
    }
    func testWrongOperationAndChangedDayCannotReplaceReceipt() async throws {
        for mutation in ["operation","day"] {
            let (f,w,_,c)=try await setup();let image=f.image
            let corrupt=try f.changed { $0[mutation] = mutation == "operation" ? "bad" : f.completed.day+1 as Any }
            await w.plan([ServiceStep(action:"prepare",data:try f.bytes(f.prepare)),ServiceStep(action:"run",data:corrupt)])
            let r=try await c.resume(f.capture_id) { _ in image };XCTAssertEqual(r.note,"review")
            XCTAssertEqual(r.day,f.prepare.day)
        }
    }
    func testValidHashCannotHideOutOfImagePolygon() async throws {
        let (f,w,_,c)=try await setup();let image=f.image
        let bad=try f.changed { dict in
            var result=dict["result"] as! [String:Any];result["wound_polygons"]=[[[0,0],[99999,0],[0,10]]]
            let raw=String(data:try! JSONSerialization.data(withJSONObject:result,options:.sortedKeys),encoding:.utf8)!
            var receipt=dict["receipt"] as! [String:Any];receipt["result_sha256"]=LiteServiceBytes.hash(Data(raw.utf8))
            dict["result"]=result;dict["result_json"]=raw;dict["receipt"]=receipt
        }
        await w.plan([ServiceStep(action:"prepare",data:try f.bytes(f.prepare)),ServiceStep(action:"run",data:bad)])
        let r=try await c.resume(f.capture_id) { _ in image };XCTAssertEqual(r.note,"review")
    }
    func testQuotaWaitIsBoundedAndDoesNotSendMedia() async throws {
        let (f,w,_,c)=try await setup()
        await w.plan([ServiceStep(action:"prepare",data:error("lite_usage_limit"),code:429,wait:"999999999")])
        let r=try await c.resume(f.capture_id) { _ in throw LiteServiceFailure.missingImage }
        XCTAssertEqual(r.note,"quota");XCTAssertEqual(r.retryAt,4600);XCTAssertEqual(r.next,"prepare")
        XCTAssertTrue(r.message.contains("額度"));let sent=await w.requests();XCTAssertEqual(sent.count,1)
    }
    func testAttemptLimitAndReservedOrUsedQuotaKeepThePhotoAndOriginalOperation() async throws {
        for reason in ["attempt_quota", "success_quota"] {
            let (fixture, wire, _, service) = try await setup()
            let body = try JSONSerialization.data(withJSONObject: ["error": "lite_usage_limit", "reason": reason])
            await wire.plan([ServiceStep(action: "prepare", data: body, code: 429, wait: "30")])
            let result = try await service.resume(fixture.capture_id) { _ in XCTFail("Asked for photo"); return nil }
            let saved = try await service.stored(fixture.capture_id)
            XCTAssertEqual(saved.operation, result.operation)
            XCTAssertEqual(saved.note, "quota")
            XCTAssertEqual(saved.attemptLimitReached == true, reason == "attempt_quota")
            XCTAssertEqual(saved.message.contains("嘗試已達上限"), reason == "attempt_quota")
            let requests = await wire.requests()
            XCTAssertEqual(requests.count, 1)
        }
    }

    func testCapacityWaitIsDistinctAndMalformedWaitDoesNotLockForever() async throws {
        let (f,w,_,c)=try await setup()
        await w.plan([ServiceStep(action:"prepare",data:error("lite_service_budget"),code:429,wait:"inf")])
        let r=try await c.resume(f.capture_id) { _ in nil }
        XCTAssertEqual(r.note,"capacity");XCTAssertEqual(r.retryAt,1005)
    }

    func testQuotaReasonSurvivesRelaunchAndSamePhotoResumesOnce() async throws {
        for state in ["pending", "used", "unknown"] {
            let (f, wire, journal, service) = try await setup()
            let body = try JSONSerialization.data(withJSONObject: [
                "error": "lite_usage_limit", "reason": "success_quota", "success_quota_state": state
            ])
            await wire.plan([ServiceStep(action: "prepare", data: body, code: 429, wait: "30")])
            let blocked = try await service.resume(f.capture_id) { _ in XCTFail("Read image before admission"); return nil }
            let early = try client(wire, journal, 1029)
            let saved = try await early.resume(f.capture_id) { _ in XCTFail(); return nil }
            XCTAssertEqual(saved, blocked)
            XCTAssertEqual(saved.successQuotaState?.rawValue, state == "unknown" ? nil : state)
            let expected = ["pending": "暫時占用", "used": "已用完", "unknown": "等候可用額度"]
            XCTAssertTrue(saved.message.contains(try XCTUnwrap(expected[state])))
            let ready = try client(wire, journal, 1030)
            let jpeg = f.image
            await wire.plan([ServiceStep(action: "prepare", data: try f.bytes(f.prepare)),
                             ServiceStep(action: "run", data: try f.bytes(f.completed))])
            let done = try await ready.resume(f.capture_id) { _ in jpeg }
            XCTAssertEqual(done.operation, blocked.operation)
            XCTAssertEqual(done.note, "confirmed")
            let sent = await wire.requests()
            XCTAssertEqual(sent.map { $0.url?.lastPathComponent }, ["prepare", "prepare", "run"])
        }
    }
    func testBusyRunKeepsOriginalWorkAndQueriesStatusBeforeResendingPhoto() async throws {
        let (fixture, wire, journal, service) = try await setup()
        let jpeg = fixture.image
        await wire.plan([
            ServiceStep(action: "prepare", data: try fixture.bytes(fixture.prepare)),
            ServiceStep(action: "run", data: error("lite_model_busy"), code: 429, wait: "5")
        ])
        let waiting = try await service.resume(fixture.capture_id) { _ in jpeg }
        XCTAssertEqual(waiting.note, "capacity")
        XCTAssertTrue(waiting.message.contains("不需重新拍攝"))
        XCTAssertEqual(waiting.next, "status")
        let beforeDue = try await client(wire, journal, 1004).resume(fixture.capture_id) { _ in
            XCTFail("照片在等待期間不應重送"); return nil
        }
        XCTAssertEqual(beforeDue, waiting)
        await wire.plan([
            ServiceStep(action: "status", data: try fixture.bytes(fixture.prepare)),
            ServiceStep(action: "run", data: try fixture.bytes(fixture.completed))
        ])
        let done = try await client(wire, journal, 1005).resume(fixture.capture_id) { _ in jpeg }
        XCTAssertEqual(done.note, "confirmed")
        XCTAssertEqual(done.operation, waiting.operation)
        XCTAssertEqual(done.imageSHA256, waiting.imageSHA256)
        let requests = await wire.requests()
        XCTAssertEqual(requests.map { $0.url?.lastPathComponent }, ["prepare","run","status","run"])
        XCTAssertNil(requests[2].httpBody?.range(of: jpeg))
    }
    func testOldSavedDeadlineIsShortenedWithoutSending() async throws {
        let (f,w,m,c)=try await setup()
        var saved=try await c.stored(f.capture_id);saved.retryAt=999999999
        await m.corrupt(f.capture_id,try JSONEncoder().encode(saved))
        let r=try await c.resume(f.capture_id) { _ in nil };XCTAssertEqual(r.retryAt,4600)
        let sent=await w.requests();XCTAssertTrue(sent.isEmpty)
    }
    func testUnknownAfterPinnedReceiptCannotReprepare() async throws {
        let (f,w,m,c)=try await setup();let image=f.image
        await w.plan([ServiceStep(action:"prepare",data:try f.bytes(f.prepare)),ServiceStep(action:"run",data:Data(),networkError:.timedOut)])
        _=try await c.resume(f.capture_id) { _ in image }
        await w.plan([unsubmittedStatus])
        let r=try await client(w,m,1006).resume(f.capture_id) { _ in nil }
        XCTAssertEqual(r.note,"review");XCTAssertEqual(r.next,"none")
        let sent=await w.requests();XCTAssertEqual(sent.count,3)
    }
    func testGrantOrExpiryCannotChangeAfterReservation() async throws {
        for field in ["grant_sha256","admitted_limit","result_expires"] {
            let (f,w,_,c)=try await setup();let image=f.image
            let altered=try f.changed { dict in
                if field == "result_expires" { dict[field]=f.completed.result_expires!+1 }
                else {
                    var receipt=dict["receipt"] as! [String:Any]
                    receipt[field]=field == "admitted_limit" ? 10 : String(repeating:"b",count:64) as Any
                    dict["receipt"]=receipt
                }
            }
            await w.plan([ServiceStep(action:"prepare",data:try f.bytes(f.prepare)),ServiceStep(action:"run",data:altered)])
            let r=try await c.resume(f.capture_id) { _ in image };XCTAssertEqual(r.note,"review")
        }
    }
    func testAppVerificationRejectionPersistsOnOriginalWorkUntilTheNextReply() async throws {
        for rejectedAction in ["prepare", "run", "status"] {
            let (f, wire, journal, service) = try await setup()
            let ready = ServiceStep(action: "prepare", data: try f.bytes(f.prepare))
            let reject = ServiceStep(action: rejectedAction, data: error("lite_attestation_required"), code: 401)
            let image = f.image
            let response: LiteServiceRecord
            if rejectedAction == "status" {
                await wire.plan([ready, ServiceStep(action: "run", data: Data(), networkError: .timedOut)])
                _ = try await service.resume(f.capture_id) { _ in image }
                await wire.plan([reject])
                response = try await client(wire, journal, 1005).resume(f.capture_id, statusOnly: true) { _ in
                    XCTFail("A status lookup must not load media"); return nil
                }
            } else {
                await wire.plan(rejectedAction == "run" ? [ready, reject] : [reject])
                response = try await service.resume(f.capture_id) { _ in image }
            }
            let message = "服務無法驗證這部裝置的 App。請確認是否有可用更新，再回到這張照片繼續。"
            let messageEN = "The service couldn’t verify the app on this device. Check for an app update, then return to this photo to continue."
            XCTAssertEqual(response.message, message, rejectedAction)
            XCTAssertEqual(LiteCaptureCopy(locale: Locale(identifier: "en")).message(response.message), messageEN)
            XCTAssertEqual(response.note, "unavailable") // Remains readable to earlier app builds.
            XCTAssertEqual(response.next, "status")
            XCTAssertEqual(response.operation, f.capture_id)
            XCTAssertEqual(response.imageSHA256, f.image_sha256)
            let resumed = try client(wire, journal, response.retryAt)
            let stored = try await resumed.stored(f.capture_id)
            XCTAssertEqual(stored, response)
            let done = ServiceStep(action: "status", data: try f.bytes(f.completed))
            // A rejected prepare did not create a reservation. The same operation must be queried first.
            if rejectedAction == "prepare" {
                await wire.plan([unsubmittedStatus])
                let unknown = try await resumed.resume(f.capture_id, statusOnly: true) { _ in nil }
                XCTAssertEqual(unknown.next, "prepare"); XCTAssertNotEqual(unknown.message, message)
                await wire.plan(try doneSteps(f))
            } else {
                await wire.plan([done])
            }
            let finished = try await resumed.resume(f.capture_id) { _ in image }
            XCTAssertEqual(finished.note, "confirmed"); XCTAssertNotEqual(finished.message, message)
            XCTAssertEqual(finished.operation, f.capture_id)
            let requests = await wire.requests()
            XCTAssertEqual(requests.filter { $0.url?.lastPathComponent == "run" }.count, 1)
        }
    }

    func testDeviceRejectionKeepsLegacyUnavailableStateAndClearsOnDifferentError() async throws {
        let (f, wire, journal, service) = try await setup()
        await wire.plan([ServiceStep(action: "prepare", data: error("lite_attestation_required"), code: 401)])
        let blocked = try await service.resume(f.capture_id) { _ in nil }
        let stored = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(blocked)) as? [String: Any])
        XCTAssertEqual(stored["note"] as? String, "unavailable")
        XCTAssertEqual(stored["lastRequestFailedAppVerification"] as? Bool, true)
        var legacy = stored
        legacy.removeValue(forKey: "lastRequestFailedAppVerification")
        let old = try JSONDecoder().decode(LiteServiceRecord.self, from: JSONSerialization.data(withJSONObject: legacy))
        try old.validate(); XCTAssertNil(old.lastRequestFailedAppVerification)
        XCTAssertFalse(old.message.contains("可用更新"))

        await wire.plan([ServiceStep(action: "status", data: error("lite_account_session_required"), code: 401)])
        let result = try await client(wire, journal, blocked.retryAt).resume(f.capture_id, statusOnly: true) { _ in nil }
        XCTAssertNil(result.lastRequestFailedAppVerification)
        XCTAssertEqual(result.note, "unavailable"); XCTAssertEqual(result.operation, blocked.operation)
    }

    func testOtherAuthenticationFailuresDoNotSuggestAnAppUpdate() async throws {
        for (code, body) in [(401, error("lite_account_session_required")),
                             (401, Data()),
                             (401, Data(#"{"error":"lite_attestation_required","error":"other"}"#.utf8)),
                             (401, Data(#"{"error":"lite_attestation_required","reason":"other"}"#.utf8)),
                             (403, error("lite_attestation_required")),
                             (503, error("lite_attestation_required"))] {
            let (f, wire, _, service) = try await setup()
            await wire.plan([ServiceStep(action: "prepare", data: body, code: code)])
            let result = try await service.resume(f.capture_id) { _ in nil }
            XCTAssertEqual(result.note, "unavailable")
            XCTAssertFalse(result.message.contains("可用更新"))
            XCTAssertEqual(result.next, "status")
        }
    }
    func testExpiredResultStopsAndPreservesLocalJournal() async throws {
        let (f,w,m,c)=try await setup()
        await w.plan([ServiceStep(action:"prepare",
            data:Data(#"{"error":"lite_operation_expired","retry_action":"none","keep_local":true}"#.utf8),
            code:410,contentType:"application/json")])
        let r=try await c.resume(f.capture_id) { _ in nil };XCTAssertEqual(r.note,"expired")
        XCTAssertEqual(r.next, "none")
        XCTAssertFalse(r.canResubmit)
        XCTAssertEqual(LiteCaptureCopy(locale: Locale(identifier: "en_US")).message(r.message),
                       "The cloud result has expired. You can draw or edit the outline on the original photo.")
        XCTAssertEqual(LiteCaptureCopy(locale: Locale(identifier: "zh_Hant_TW")).message(r.message),
                       "這次雲端結果已過查詢期限。可在原照片上手動圈選或修改圈選。")
        let bytes = await m.load(f.capture_id)
        XCTAssertNotNil(bytes)
        let reopened = try client(w, m)
        let retained = try await reopened.resume(f.capture_id, statusOnly: true, expectedOperation: r.operation) { _ in
            XCTFail("A terminal result must not read the photo")
            return nil
        }
        XCTAssertEqual(retained, r)
        let sent = await w.requests()
        XCTAssertEqual(sent.count, 1)
    }
    func testDiskFailureBeforeDispatchSendsNothing() async throws {
        let (f,w,m,c)=try await setup();await m.fail(2)
        do { _=try await c.resume(f.capture_id) { _ in nil };XCTFail() } catch { }
        let sent=await w.requests();XCTAssertTrue(sent.isEmpty)
        let r=try await c.stored(f.capture_id);XCTAssertEqual(r.next,"prepare")
    }
    func testDiskFailureAfterSuccessRecoversByStatus() async throws {
        let (f,w,m,c)=try await setup();let image=f.image;try await w.plan(doneSteps(f));await m.fail(5)
        do { _=try await c.resume(f.capture_id) { _ in image };XCTFail() } catch { }
        let saved=try await c.stored(f.capture_id);XCTAssertEqual(saved.next,"status")
        await w.plan([ServiceStep(action:"status",data:try f.bytes(f.completed))])
        let r=try await client(w,m).resume(f.capture_id) { _ in throw LiteServiceFailure.missingImage }
        XCTAssertEqual(r.note,"confirmed");let sent=await w.requests();XCTAssertEqual(sent.count,3)
    }
    func testCorruptJournalIsNotReplacedOrUploaded() async throws {
        let (f,w,m,c)=try await setup();let damaged=Data("broken".utf8);await m.corrupt(f.capture_id,damaged)
        do { _=try await c.resume(f.capture_id) { _ in nil };XCTFail() } catch { }
        let stored=await m.load(f.capture_id);XCTAssertEqual(stored,damaged)
        let sent=await w.requests();XCTAssertTrue(sent.isEmpty)
    }
    func testOwnerChangeStopsWithoutNewUpload() async throws {
        let (f,w,_,c)=try await setup();await w.changeOwner()
        do { _=try await c.resume(f.capture_id) { _ in nil };XCTFail() } catch { }
        let sent=await w.requests();XCTAssertTrue(sent.isEmpty)
    }
    func testConcurrentResumeDoesNotDuplicateRequests() async throws {
        let (f,w,_,c)=try await setup();let image=f.image
        await w.plan([ServiceStep(action:"prepare",data:try f.bytes(f.prepare),delay:true),ServiceStep(action:"run",data:try f.bytes(f.completed))])
        let first=Task { try await c.resume(f.capture_id) { _ in image } }
        for _ in 0..<50 { if !(await w.requests()).isEmpty { break };try await Task.sleep(nanoseconds:2_000_000) }
        do { _=try await c.resume(f.capture_id) { _ in image };XCTFail() } catch { }
        let result=try await first.value;XCTAssertEqual(result.note,"confirmed")
        let sent=await w.requests();XCTAssertEqual(sent.count,2)
    }
    func testProtectedFileJournalCASRestartAndSymlinkGuard() async throws {
        let directory=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:directory) }
        let f=try ServiceFixture.load(),w=ServiceWire(owner:f.installation),j=LiteServiceFileJournal(directory:directory)
        let c=try client(w,j);let r=try await c.enqueue(captureID:f.capture_id,jpeg:f.image)
        let other=LiteServiceFileJournal(directory:directory)
        let restored=try await client(w,other).stored(f.capture_id);XCTAssertEqual(restored,r)
        let path=directory.appendingPathComponent(f.capture_id+".json")
        XCTAssertTrue(try path.resourceValues(forKeys:[.isExcludedFromBackupKey]).isExcludedFromBackup == true)
        do { try await other.replace(f.capture_id,expected:nil,with:Data());XCTFail() } catch { }
        let original=try Data(contentsOf:path);let symlink=directory.appendingPathComponent(String(repeating:"a",count:32)+".json")
        try FileManager.default.createSymbolicLink(at:symlink,withDestinationURL:path)
        do { _=try await other.load(String(repeating:"a",count:32));XCTFail() } catch { }
        XCTAssertEqual(try Data(contentsOf:path),original)
    }
    func testNativeServiceRequestBindingsMatchPythonExactBytes() throws {
        let f=try ServiceFixture.load();XCTAssertEqual(f.signature_bindings.count,3)
        for row in f.signature_bindings {
            let data=try LiteAttestRequest.clientData(audience:row["audience"]!,installation:row["installation"]!,
                keyID:Data(base64Encoded:row["key_id"]!)!,challenge:Data(base64Encoded:row["challenge"]!)!,
                requestID:row["request_id"]!,method:row["method"]!,path:row["path"]!,contentType:row["content_type"]!,
                body:Data(base64Encoded:row["body"]!)!)
            XCTAssertEqual(data.base64EncodedString(),row["expected_client_data"])
            XCTAssertEqual(LiteServiceBytes.hash(data),row["expected_sha256"])
        }
    }
    func testServiceSignerUsesExistingIdentityAndSeparatePermission() async throws {
        let device=AttestDeviceDouble(),memory=AttestMemory(),http=AttestHTTPDouble(),permission=AttestPermission()
        let signer=try LiteAttestClient(origin:origin,audience:"lite-test",device:device,persistence:memory,transport:http,
            now:{Date(timeIntervalSince1970:1000)})
        let transport=LiteSignedServiceTransport(client:signer,allowService:{await permission.read()})
        do { _=try await transport.installation();XCTFail() } catch { }
        let emptyCounts=await device.counts();XCTAssertEqual(emptyCounts.0,0)
        let owner=try await signer.registeredInstallation()
        var request=URLRequest(url:origin.appendingPathComponent("api/v1/lite/service/status"));request.httpMethod="POST"
        request.setValue("application/json",forHTTPHeaderField:"Content-Type");request.httpBody=Data("{}".utf8)
        _=try await transport.send(request,installation:owner)
        let sent=await http.snapshot();XCTAssertNotNil(sent.1.first?.value(forHTTPHeaderField:"X-Lite-Assertion"))
        await permission.deny()
        do { _=try await transport.send(request,installation:owner);XCTFail() } catch { }
        let after=await http.snapshot();XCTAssertEqual(after.1.count,1)
        request.url=origin.appendingPathComponent("api/v1/lite/segment")
        do { _=try await transport.send(request,installation:owner);XCTFail() } catch { }
    }
}

extension LiteServiceOperationTests {
    func testOfflineRunSurvivesRestartAndOnlyQueriesTheOriginalResult() async throws {
        let (fixture, wire, journal, service) = try await setup()
        let id = fixture.capture_id
        let jpeg = fixture.image
        await wire.plan([
            ServiceStep(action: "prepare", data: try fixture.bytes(fixture.prepare)),
            ServiceStep(action: "run", data: Data(), networkError: .notConnectedToInternet)
        ])
        let interruption = try await service.resume(id) { _ in jpeg }
        XCTAssertEqual(interruption.note, "unavailable")
        XCTAssertTrue(interruption.message.contains("裝置離線"))
        XCTAssertEqual(interruption.next, "status")
        let reopened = try await client(wire, journal, 1005).storedIfPresent(id)
        XCTAssertEqual(reopened, interruption)
        await wire.plan([ServiceStep(action: "status", data: Data(), networkError: .timedOut)])
        let timedOut = try await client(wire, journal, 1005).resume(id, statusOnly: true) { _ in
            XCTFail("A status check must not load the photo"); return nil
        }
        XCTAssertFalse(timedOut.message.contains("離線"))
        XCTAssertEqual(timedOut.operation, id)
        await wire.plan([ServiceStep(action: "status", data: try fixture.bytes(fixture.completed))])
        let recovered = try await client(wire, journal, 1010).resume(id, statusOnly: true) { _ in
            XCTFail("A status check must not load the photo"); return nil
        }
        XCTAssertEqual(recovered.reply, fixture.completed)
        let requests = await wire.requests()
        XCTAssertEqual(requests.compactMap { $0.url?.lastPathComponent }, ["prepare", "run", "status", "status"])
    }

    func testGatewayLossKeepsTheOriginalOperationAndWaitsForStatus() async throws {
        for action in ["prepare", "run"] {
            for code in [404, 502, 503, 504] {
                let (fixture, wire, journal, service) = try await setup()
                let id = fixture.capture_id
                let jpeg = fixture.image
                let html = Data("<html>gateway unavailable</html>".utf8)
                let failure = ServiceStep(action: action, data: html, code: code, wait: "7")
                let ready = ServiceStep(action: "prepare", data: try fixture.bytes(fixture.prepare))
                await wire.plan(action == "run" ? [ready, failure] : [failure])
                let interrupted = try await service.resume(id) { _ in jpeg }
                let label = "\(action) HTTP \(code)"
                XCTAssertEqual(interrupted.next, "status", label)
                guard interrupted.next == "status" else { continue }
                XCTAssertEqual(interrupted.note, "unavailable", label)
                XCTAssertEqual(interrupted.retryAt, 1007, label)
                XCTAssertEqual(interrupted.operation, id, label)
                XCTAssertEqual(interrupted.imageSHA256, fixture.image_sha256, label)
                XCTAssertEqual(interrupted.requestDigest, action == "run" ? fixture.prepare.receipt?.request_digest : nil, label)
                let stored = try await client(wire, journal).stored(id)
                XCTAssertEqual(stored, interrupted, label)

                let before = await wire.requests()
                _ = try await client(wire, journal, 1006).resume(id) { _ in XCTFail(label); return nil }
                let beforeDeadline = await wire.requests()
                XCTAssertEqual(beforeDeadline.count, before.count, label)
                // A second outage during the status query only extends the wait.
                await wire.plan([ServiceStep(action: "status", data: html, code: code)])
                let waiting = try await client(wire, journal, 1007).resume(id) { _ in XCTFail(label); return nil }
                XCTAssertEqual(waiting.next, "status", label)
                XCTAssertEqual(waiting.retryAt, 1012, label)
                let done = ServiceStep(action: "status", data: try fixture.bytes(fixture.completed))
                let recovered: LiteServiceRecord
                if action == "prepare" {
                    // No photo was sent earlier. Only an authoritative ready reply authorizes the first run.
                    await wire.plan([ServiceStep(action: "status", data: ready.data),
                                     ServiceStep(action: "run", data: done.data)])
                    recovered = try await client(wire, journal, 1012).resume(id) { _ in jpeg }
                } else {
                    // The original run reached the server and completed despite the gateway failure.
                    await wire.plan([done])
                    recovered = try await client(wire, journal, 1012).resume(id) { _ in XCTFail(label); return nil }
                }
                XCTAssertEqual(recovered.note, "confirmed", label)
                XCTAssertEqual(recovered.reply, fixture.completed, label)
                XCTAssertEqual(recovered.operation, id, label)
                XCTAssertNil(recovered.recoveryHistory, label)
                let requests = await wire.requests()
                let actions = requests.compactMap { $0.url?.lastPathComponent }
                XCTAssertEqual(actions, action == "prepare" ? ["prepare", "status", "status", "run"] :
                                                          ["prepare", "run", "status", "status"], label)
                for request in requests {
                    let body = try XCTUnwrap(request.httpBody)
                    if request.url?.lastPathComponent == "run" {
                        XCTAssertNotNil(body.range(of: jpeg), label)
                        XCTAssertNotNil(body.range(of: Data("\r\n\r\n\(id)\r\n".utf8)), label)
                    } else {
                        let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: String])
                        XCTAssertEqual(payload["operation"], id, label)
                        XCTAssertNil(body.range(of: jpeg), label)
                    }
                }
            }
        }
    }

    func testBareNotFoundJSONRetainsOnlyAStatusLookupForTheOriginalOperation() async throws {
        for action in ["prepare", "run"] {
            let raw = action == "prepare" ? #"{"detail":"Not Found"}"# : " \r\n { \t \"detail\" \n : \"Not Found\" } \r "
            let missingRoute = Data(raw.utf8)
            let (fixture, wire, journal, service) = try await setup()
            let id = fixture.capture_id
            let ready = ServiceStep(action: "prepare", data: try fixture.bytes(fixture.prepare))
            let notFound = ServiceStep(action: action, data: missingRoute, code: 404, wait: "7", contentType: "application/json")
            await wire.plan(action == "run" ? [ready, notFound] : [notFound])
            let interrupted = try await service.resume(id) { _ in fixture.image }
            XCTAssertEqual(interrupted.note, "unavailable", action)
            XCTAssertEqual(interrupted.next, "status", action)
            guard interrupted.next == "status" else { continue }
            let restarted = try client(wire, journal, 1007)
            let saved = try await restarted.stored(id)
            XCTAssertEqual(saved, interrupted)
            let expectedReply = action == "prepare" ? fixture.prepare : fixture.completed
            await wire.plan([ServiceStep(action: "status", data: try fixture.bytes(expectedReply))])
            let checked = try await restarted.resume(id, statusOnly: true) { _ in
                XCTFail("Checking the original operation must not load the photo")
                return nil
            }
            XCTAssertEqual(checked.reply, expectedReply)
            XCTAssertEqual(checked.operation, id)
            XCTAssertEqual(checked.next, action == "prepare" ? "run" : "none")
            let requests = await wire.requests()
            XCTAssertEqual(requests.compactMap { $0.url?.lastPathComponent },
                           action == "prepare" ? ["prepare", "status"] : ["prepare", "run", "status"])
        }

        for (status, body) in [
            (404, #"{"detail":"Not Found","error":"invalid_proof"}"#),
            (404, #"{"detail":"Not Found","operation":"other"}"#),
            (404, #"{"detail":"Bad receipt"}"#),
            (404, #"{"detail":"Not Found","detail":"Wrong"}"#),
            (404, #"{"detail":"Wrong","detail":"Not Found"}"#),
            (404, #"{"detail":"Not Found","detail":"Not Found"}"#),
            (404, #"{"Detail":"not found"}"#),
            (404, "\u{00A0}" + #"{"detail":"Not Found"}"#),
            (502, #"{"detail":"Not Found"}"#)
        ] {
            let (fixture, wire, journal, service) = try await setup()
            await wire.plan([ServiceStep(action: "prepare", data: Data(body.utf8), code: status, contentType: "application/json")])
            let record = try await service.resume(fixture.capture_id) { _ in XCTFail(); return nil }
            XCTAssertEqual(record.note, "review", body)
            XCTAssertEqual(record.next, "none", body)
            let reopened = try await client(wire, journal, 2000).resume(fixture.capture_id, statusOnly: true) { _ in
                XCTFail("A prior terminal review must not send the photo"); return nil
            }
            XCTAssertEqual(reopened, record)
            let requests = await wire.requests()
            XCTAssertEqual(requests.count, 1)
        }
    }

    func testGatewayFormatsPreserveStructuredOrUnrecognizableFailuresForReview() async throws {
        for (body, type, expected) in [("", nil, "unavailable"), ("Not Found", nil, "unavailable"),
                                       ("Bad Gateway", nil, "unavailable"), ("Gateway Timeout", nil, "unavailable"),
                                       ("<!DOCTYPE HTML><html>Error</html>", "text/html", "unavailable"),
                                       ("upstream connection timeout", "text/plain", "unavailable"),
                                       ("{broken", "text/plain", "review"), ("{}", "text/html", "review"),
                                       ("<html>error</html>", "application/json", "review"),
                                       ("unrecognized response", nil, "review")] as [(String, String?, String)] {
            let (fixture, wire, _, service) = try await setup()
            await wire.plan([ServiceStep(action: "prepare", data: Data(body.utf8), code: 404, contentType: type)])
            let saved = try await service.resume(fixture.capture_id) { _ in XCTFail(); return nil }
            XCTAssertEqual(saved.note, expected, body)
            XCTAssertEqual(saved.next, expected == "review" ? "none" : "status", body)
        }
    }

    func testComplexResultAtPrepareRunOrStatusStopsAcrossRestart() async throws {
        let body = Data(#"{"error":"lite_result_too_complex","retry_action":"none","keep_local":true}"#.utf8)
        for action in ["prepare", "run", "status"] {
            let (fixture, wire, journal, service) = try await setup()
            let rejection = ServiceStep(action: action, data: body, code: 422, contentType: "application/json")
            let id = fixture.capture_id, jpeg = fixture.image
            let prepared = ServiceStep(action: "prepare", data: try fixture.bytes(fixture.prepare))
            let terminal: LiteServiceRecord
            let expected: [String]
            if action == "status" {
                await wire.plan([prepared, ServiceStep(action: "run", data: Data(), networkError: .timedOut)])
                _ = try await service.resume(id) { _ in jpeg }
                await wire.plan([rejection])
                terminal = try await client(wire, journal, 1006).resume(id, statusOnly: true) { _ in XCTFail(); return nil }
                expected = ["prepare", "run", "status"]
            } else {
                await wire.plan(action == "run" ? [prepared, rejection] : [rejection])
                terminal = try await service.resume(id) { _ in jpeg }
                expected = action == "run" ? ["prepare", "run"] : ["prepare"]
            }
            XCTAssertEqual(terminal.note, "resultTooComplex", action)
            XCTAssertEqual(terminal.next, "none"); XCTAssertEqual(terminal.retryAt, 0)
            XCTAssertEqual(terminal.reply, action == "prepare" ? nil : fixture.prepare)
            XCTAssertEqual(terminal.imageSHA256, fixture.image_sha256)
            XCTAssertFalse(terminal.canResubmit)
            let resumed = try client(wire, journal, 2000)
            let saved = try await resumed.resume(id) { _ in XCTFail(); return nil }
            XCTAssertEqual(saved, terminal)
            let queries = await wire.requests()
            XCTAssertEqual(queries.compactMap { $0.url?.lastPathComponent }, expected, action)
        }
    }

    func testComplexResultRequiresMatchingHTTPCodeAndTerminalDirectives() async throws {
        for (status, fields, note) in [
            (422, #"{"error":"another","retry_action":"none","keep_local":true}"#, "unavailable"),
            (422, #"{"error":"lite_result_too_complex","retry_action":"status","keep_local":true}"#, "unavailable"),
            (422, #"{"error":"lite_result_too_complex","retry_action":"none","keep_local":false}"#, "unavailable"),
            (422, #"{"error":"lite_result_too_complex","retry_action":"none","keep_local":1}"#, "unavailable"),
            (422, #"{"error":"lite_result_too_complex"}"#, "unavailable"),
            (409, #"{"error":"lite_result_too_complex","retry_action":"none","keep_local":true}"#, "review")
        ] {
            let (fixture, wire, _, service) = try await setup()
            await wire.plan([ServiceStep(action: "prepare", data: Data(fields.utf8), code: status, contentType: "application/json")])
            let saved = try await service.resume(fixture.capture_id) { _ in XCTFail(); return nil }
            XCTAssertEqual(saved.note, note, fields)
            XCTAssertEqual(saved.next, status == 422 ? "status" : "none")
            XCTAssertEqual(saved.requiresManualStatusCheck, status == 422)
        }
    }

    func testApplicationErrorsAndInvalidReceiptsStillRequireReview() async throws {
        let rejected = Data("<html>unavailable</html>".utf8)
        for (code, data, note) in [(404, error("other_business_error"), "review"),
                                   (502, error("other_business_error"), "review"),
                                   (504, Data("{broken receipt".utf8), "review"),
                                   (200, rejected, "review")] {
            let (fixture, wire, journal, service) = try await setup()
            await wire.plan([ServiceStep(action: "prepare", data: data, code: code)])
            let saved = try await service.resume(fixture.capture_id) { _ in XCTFail(); return nil }
            XCTAssertEqual(saved.note, note)
            XCTAssertEqual(saved.next, "none")
            let after = try await client(wire, journal, 9000).resume(fixture.capture_id) { _ in XCTFail(); return nil }
            XCTAssertEqual(after, saved)
            let requests = await wire.requests()
            XCTAssertEqual(requests.count, 1)
        }
    }
}

extension LiteServiceOperationTests {
    func testReadOnlyUnknownReturnsPrepareForExplicitSameOperation() async throws {
        let (f, wire, journal, service) = try await setup()
        await wire.plan([ServiceStep(action: "prepare", data: Data(), networkError: .timedOut)])
        _ = try await service.resume(f.capture_id) { _ in XCTFail(); return nil }
        await wire.plan([unsubmittedStatus])
        let resumed = try client(wire, journal, 1006)
        let waiting = try await resumed.resume(f.capture_id, statusOnly: true) { _ in XCTFail(); return nil }
        XCTAssertEqual(waiting.next, "prepare")
        XCTAssertEqual(waiting.message, "原照片已保留。要繼續，請點「送出原照片繼續辨識」。")
        _ = try await resumed.resume(f.capture_id, statusOnly: true) { _ in XCTFail(); return nil }
        let queried = await wire.requests()
        XCTAssertEqual(queried.compactMap { $0.url?.lastPathComponent }, ["prepare", "status"])
        try await wire.plan(doneSteps(f))
        let done = try await resumed.resume(f.capture_id) { _ in f.image }
        XCTAssertEqual(done.note, "confirmed"); XCTAssertEqual(done.operation, f.capture_id)
        let all = await wire.requests()
        XCTAssertEqual(all.filter { $0.url?.lastPathComponent == "run" }.count, 1)
    }

    func testReadOnlyCrossDayOfferLeavesRecoveryForExplicitContinuation() async throws {
        let (f, wire, journal, service) = try await recoverySetup()
        await wire.plan([ServiceStep(action: "prepare", data: Data(), networkError: .timedOut)])
        _ = try await service.resume(f.capture_id) { _ in XCTFail(); return nil }
        await wire.plan([ServiceStep(action: "status", data: try f.bytes(f.available))])
        let restarted = try client(wire, journal, 1006)
        let offered = try await restarted.resume(f.capture_id, statusOnly: true) { _ in XCTFail(); return nil }
        XCTAssertEqual(offered.next, "recover"); XCTAssertNil(offered.recoveryHistory)
        XCTAssertEqual(offered.message, "已跨日。請點「送出原照片繼續辨識」，重新確認今天的額度。")
        let beforeTap = await wire.requests()
        XCTAssertEqual(beforeTap.compactMap { $0.url?.lastPathComponent }, ["prepare", "status"])
        XCTAssertEqual(offered.operation, f.capture_id)
        await wire.plan([ServiceStep(action: "recover", data: try f.bytes(f.authorization))] + (try recoveryFinish(f)))
        let done = try await restarted.resume(f.capture_id) { _ in f.image }
        XCTAssertEqual(done.note, "confirmed"); XCTAssertEqual(done.recoveryHistory?.count, 1)
        let requests = await wire.requests()
        XCTAssertEqual(requests.compactMap { $0.url?.lastPathComponent }, ["prepare","status","recover","prepare","run"])
    }
}

extension LiteServiceOperationTests {
    private var unsubmittedStatus: ServiceStep {
        ServiceStep(action:"status",data:Data(#"{"error":"lite_operation_unknown","retry_action":"prepare","keep_local":true}"#.utf8),
                    code:404,contentType:"application/json")
    }

    func testUnsubmittedOnPrepareCannotRepeatPrepare() async throws {
        let (f,wire,_,service) = try await setup()
        let wrong = ServiceStep(action:"prepare", data:unsubmittedStatus.data,code:404,contentType:"application/json")
        await wire.plan([wrong,wrong,wrong])
        let result = try await service.resume(f.capture_id) { _ in XCTFail();return nil }
        XCTAssertNotEqual(result.next,"prepare")
        let sent = await wire.requests()
        XCTAssertEqual(sent.count,1)
    }

    func testUnsubmittedStatusAlwaysReturnsBeforeSendingOriginalPhoto() async throws {
        let (f,wire,journal,service) = try await setup()
        await wire.plan([ServiceStep(action:"prepare",data:Data(),networkError:.timedOut)])
        _ = try await service.resume(f.capture_id) { _ in XCTFail();return nil }
        await wire.plan([unsubmittedStatus] + (try doneSteps(f)))
        let result = try await client(wire,journal,1006).resume(f.capture_id) { _ in f.image }
        XCTAssertEqual(result.next,"prepare")
        let sent = await wire.requests()
        XCTAssertEqual(sent.map { $0.url!.lastPathComponent },["prepare","status"])
    }

    func testIncompleteUnknownReplyCannotAuthorizeAnotherUpload() async throws {
        for (body, mime) in [
            (unsubmittedStatus.data,"text/plain"),
            (error("lite_operation_unknown"),"application/json"),
            (Data(#"{"error":"lite_operation_unknown","retry_action":"run","keep_local":true}"#.utf8),"application/json"),
            (Data(#"{"error":"lite_operation_unknown","retry_action":"prepare","keep_local":false}"#.utf8),"application/json"),
            (Data(#"{"error":"lite_operation_unknown","retry_action":"prepare","keep_local":true,"keep_local":true}"#.utf8),"application/json")
        ] {
            let (f,wire,journal,service) = try await setup()
            await wire.plan([ServiceStep(action:"prepare", data:Data(), networkError:.timedOut)])
            _ = try await service.resume(f.capture_id) { _ in XCTFail();return nil }
            let invalid = ServiceStep(action:"status", data:body, code:404, contentType:mime)
            await wire.plan([invalid] + (try doneSteps(f)))
            let result = try await client(wire,journal,1006).resume(f.capture_id) { _ in f.image }
            XCTAssertEqual(result.operation, f.capture_id)
            XCTAssertTrue(result.needsStatusCheck)
            XCTAssertTrue(result.requiresManualStatusCheck)
            let sent = await wire.requests()
            XCTAssertEqual(sent.map { $0.url!.lastPathComponent },["prepare","status"])
            await wire.plan([unsubmittedStatus])
            let again = try await client(wire,journal,1012).resume(f.capture_id,statusOnly:true) { _ in XCTFail();return nil }
            XCTAssertEqual(again.next,"prepare")
            XCTAssertFalse(again.requiresManualStatusCheck)
        }
    }
}

extension LiteServiceOperationTests {
    func testMissingSuccessorAfterMidnightDoesNotRecreateIt() async throws {
        let (f, wire, journal, service) = try await recoverySetup()
        let timeout = ServiceStep(action:"prepare",data:Data(),networkError:.timedOut)
        try await wire.plan(recoveryStart(f) + [timeout])
        let waiting = try await service.resume(f.capture_id) { _ in XCTFail(); return nil }
        XCTAssertEqual(waiting.operation, f.prepare.operation)
        XCTAssertNotNil(waiting.day)
        XCTAssertNil(waiting.requestDigest)
        await wire.plan([unsubmittedStatus])
        let reopened = try client(wire, journal, 1006)
        let missing = try await reopened.resume(f.capture_id,statusOnly:true) { _ in XCTFail(); return nil }
        XCTAssertTrue(missing.requiresManualStatusCheck)
        XCTAssertEqual(missing.next,"status")
        XCTAssertEqual(missing.operation,waiting.operation)
        XCTAssertEqual(missing.recoveryHistory,waiting.recoveryHistory)
        await wire.plan([ServiceStep(action:"status",data:try f.bytes(f.prepare))])
        let status = try await reopened.resume(f.capture_id,statusOnly:true) { _ in XCTFail(); return nil }
        XCTAssertEqual(status.next,"run")
        XCTAssertFalse(status.requiresManualStatusCheck)
        await wire.plan([ServiceStep(action:"run",data:try f.bytes(f.completed))])
        let done = try await reopened.resume(f.capture_id) { _ in f.image }
        XCTAssertEqual(done.note,"confirmed")
        let paths = await wire.requests().map { $0.url!.lastPathComponent }
        XCTAssertEqual(paths,["prepare","recover","prepare","status","status","run"])
    }

    func testMissingSuccessorAfterExplicitResubmitCannotResetHistory() async throws {
        let (f, wire, journal, service) = try await expiredSetup()
        _ = try await service.requestResubmission(f.capture_id)
        await wire.plan([ServiceStep(action:"resubmit",data:try f.bytes(f.authorization)),
                         ServiceStep(action:"prepare",data:Data(),networkError:.timedOut)])
        let waiting = try await service.resume(f.capture_id) { _ in XCTFail();return nil }
        XCTAssertEqual(waiting.operation,f.prepare.operation)
        XCTAssertEqual(waiting.recoveryHistory?.first?.authorization.version,2)
        XCTAssertNil(waiting.requestDigest)
        await wire.plan([unsubmittedStatus, unsubmittedStatus])
        for timestamp in [1006.0,1012.0] {
            let reopened = try client(wire,journal,timestamp)
            let status = try await reopened.resume(f.capture_id,statusOnly:true) { _ in XCTFail(); return nil }
            XCTAssertEqual(status.next,"status")
            XCTAssertTrue(status.requiresManualStatusCheck)
            XCTAssertEqual(status.operation,waiting.operation)
            XCTAssertEqual(status.recoveryHistory,waiting.recoveryHistory)
            XCTAssertFalse(status.canResubmit)
        }
        let paths = await wire.requests().map { $0.url!.lastPathComponent }
        XCTAssertEqual(paths,["prepare","resubmit","prepare","status","status"])
    }
}

// A local re-open and a signed comparison are distinct operations.
extension LiteServiceOperationTests {
    private func receiptFixture() async throws -> (ServiceFixture, ServiceWire, ServiceMemory, VerifiedServiceWire, LiteServiceRecord) {
        let (f, wire, journal, _) = try await setup(), signed = VerifiedServiceWire(wire)
        try await wire.plan(doneSteps(f))
        let image = f.image
        let record = try await client(signed, journal).resume(f.capture_id) { _ in image }
        XCTAssertEqual(record.note, "confirmed")
        return (f, wire, journal, signed, record)
    }

    func testReceiptExplicitStatusOnlyReadsOriginalOperationAndDoesNotRewrite() async throws {
        let (f, wire, journal, signed, record) = try await receiptFixture()
        let original = await journal.load(f.capture_id), writes = await journal.writes
        let reopened = try client(signed, journal)
        let local = try await reopened.resume(f.capture_id) { _ in XCTFail(); return nil }
        let previous = await wire.requests()
        XCTAssertEqual(previous.count, 2)
        XCTAssertEqual(local, record)
        await wire.plan([ServiceStep(action: "status", data: try f.bytes(f.completed), contentType: "application/json; charset=utf-8")])
        try await reopened.compareStoredReceipt(local)
        let requests = await wire.requests(), accounts = await signed.expectations
        XCTAssertEqual(requests.map { $0.url?.lastPathComponent }, ["prepare","run","status"])
        let request = try XCTUnwrap(requests.last), body = try XCTUnwrap(request.httpBody)
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.url?.path, "/api/v1/lite/service/status")
        XCTAssertEqual(try JSONDecoder().decode([String:String].self, from: body),
                       ["anon_id":f.installation, "operation":record.operation])
        XCTAssertNil(body.range(of: f.image))
        XCTAssertEqual(accounts.last ?? nil, record.accountSHA256)
        let after = await journal.load(f.capture_id), count = await journal.writes
        XCTAssertEqual(after, original)
        XCTAssertEqual(count, writes)
    }

    func testReceiptHTTPAndMalformedResponsesNeverReplaceStoredEvidence() async throws {
        let (f, wire, journal, signed, record) = try await receiptFixture()
        let c = try client(signed, journal), original = await journal.load(f.capture_id), writes = await journal.writes
        let valid = try f.bytes(f.completed)
        let duplicate = Data(#"{"\u0073tate":"completed","#.utf8) + valid.dropFirst()
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: valid) as? [String:Any])
        var receipt = try XCTUnwrap(object["receipt"] as? [String:Any])
        receipt["grant_sha256"] = String(repeating: "9", count: 64)
        object["receipt"] = receipt
        let different = try JSONSerialization.data(withJSONObject: object)
        var cases = [401, 410, 202, 503].map { ServiceStep(action: "status", data: valid, code: $0, contentType: "application/json") }
        cases.append(ServiceStep(action: "status", data: valid, networkError: .timedOut))
        cases.append(ServiceStep(action: "status", data: valid, contentType: "text/plain"))
        for data in [duplicate, different, Data(), valid + Data(repeating: 32, count: 33000), try f.bytes(f.prepare)] {
            cases.append(ServiceStep(action: "status", data: data, contentType: "application/json"))
        }
        for s in cases {
            await wire.plan([s])
            do {
                try await c.compareStoredReceipt(record)
                XCTFail("Unverified response matched")
            } catch LiteReceiptCheckFailure.expired { XCTFail("Invalid 410 should not mean expiry") }
              catch LiteReceiptCheckFailure.signIn { XCTFail("Invalid 401 should not mean sign-in") }
              catch LiteReceiptCheckFailure.mismatch { XCTAssertEqual(s.data, different) }
              catch { XCTAssertNotEqual(s.data, different) }
        }
        let after = await journal.load(f.capture_id), count = await journal.writes, actions = await signed.actions
        XCTAssertEqual(after, original)
        XCTAssertEqual(count, writes)
        XCTAssertEqual(Array(actions.dropFirst(2)), Array(repeating:"status",count:cases.count))
    }

    func testReceiptOnlyRecognizesDocumentedExpiryOrSignInResponses() async throws {
        let (f, wire, journal, signed, record) = try await receiptFixture()
        let c = try client(signed, journal), writes = await journal.writes
        let expiry = Data(#"{"error":"lite_operation_expired","retry_action":"none","keep_local":true}"#.utf8)
        let login = Data(#"{"keep_local":true,"error":"lite_sign_in_required"}"#.utf8)
        for (status, body) in [(410, expiry), (401, login)] {
            await wire.plan([ServiceStep(action:"status", data:body, code:status, contentType:"application/json")])
            do { try await c.compareStoredReceipt(record); XCTFail() }
            catch LiteReceiptCheckFailure.expired { XCTAssertEqual(status, 410) }
            catch LiteReceiptCheckFailure.signIn { XCTAssertEqual(status, 401) }
        }
        let after = try await c.stored(f.capture_id), count = await journal.writes
        XCTAssertEqual(after, record)
        XCTAssertEqual(count, writes)
    }

    func testReceiptRefusesUnverifiedTransportOrStaleViewOrOtherInstallationBeforeSending() async throws {
        let (f, wire, journal, signed, record) = try await receiptFixture()
        let c = try client(signed, journal)
        do { try await client(wire, journal).compareStoredReceipt(record); XCTFail() } catch {}
        var stale = record
        stale.revision += 1
        do { try await c.compareStoredReceipt(stale); XCTFail() } catch {}
        await wire.changeOwner()
        do { try await c.compareStoredReceipt(record); XCTFail() } catch is LiteRecognitionAccountMismatch {}
        let sent = await wire.requests(), saved = try await c.stored(f.capture_id)
        XCTAssertEqual(sent.count, 2)
        XCTAssertEqual(saved, record)
    }

    func testReceiptRequiresCompletedAndAccountBoundJournal() async throws {
        let (f, wire, journal, local) = try await setup()
        let c = try client(VerifiedServiceWire(wire), journal)
        let pending = try await local.stored(f.capture_id)
        do { try await c.compareStoredReceipt(pending); XCTFail() } catch {}
        try await wire.plan(doneSteps(f))
        let image = f.image
        let unbound = try await local.resume(f.capture_id) { _ in image }
        XCTAssertNil(unbound.expectedAccount)
        do { try await c.compareStoredReceipt(unbound); XCTFail() } catch {}
        let sent = await wire.requests()
        XCTAssertEqual(sent.count, 2)
    }

    func testReceiptRefusesConcurrentTapAndDiscardDuringFlight() async throws {
        let (f, wire, journal, signed, record) = try await receiptFixture()
        let c = try client(signed, journal)
        await wire.plan([ServiceStep(action:"status",data:try f.bytes(f.completed),delay:true,contentType:"application/json")])
        let lookup = Task { try await c.compareStoredReceipt(record) }
        for _ in 0..<100 where await wire.requests().count < 3 { try await Task.sleep(nanoseconds:1_000_000) }
        do { try await c.compareStoredReceipt(record); XCTFail() } catch LiteServiceFailure.busy {}
        await journal.corrupt(f.capture_id, Data())
        do { try await lookup.value; XCTFail() } catch LiteServiceFailure.conflict {}
        let sent = await wire.requests(), after = await journal.load(f.capture_id)
        XCTAssertEqual(sent.count, 3)
        XCTAssertEqual(after, Data())
    }
}

extension LiteServiceOperationTests {
    private func ambiguousTerminalStatus(_ code: Int) async throws {
        let (f, wire, memory, _) = try await setup(), signed = VerifiedServiceWire(wire)
        let image = f.image
        await wire.plan([
            ServiceStep(action: "prepare", data: try f.bytes(f.prepare)),
            ServiceStep(action: "run", data: Data(), networkError: .networkConnectionLost),
            ServiceStep(action: "status", data: Data("<html>Unavailable</html>".utf8), code: code, contentType: "text/html"),
            ServiceStep(action: "status", data: try f.bytes(f.completed), contentType: "application/json")
        ])
        let original = try await client(signed, memory).resume(f.capture_id) { _ in image }
        XCTAssertEqual(original.next, "status")
        let check = try await client(signed, memory, 1006).resume(f.capture_id, statusOnly: true) { _ in XCTFail(); return nil }
        XCTAssertEqual(check.note, "unavailable")
        XCTAssertEqual(check.next, "status")
        XCTAssertTrue(check.requiresManualStatusCheck)
        XCTAssertEqual(check.reply, original.reply)
        XCTAssertEqual(check.expectedAccount, original.expectedAccount)
        XCTAssertFalse(check.canResubmit)
        let same = try await client(signed, memory, 1007).stored(f.capture_id)
        XCTAssertEqual(same,check)
        let done = try await client(signed, memory, 1016).resume(f.capture_id, statusOnly: true, expectedOperation: original.operation) { _ in
            XCTFail("Checking the same operation must not touch the photo")
            return nil
        }
        XCTAssertEqual(done.reply, f.completed)
        XCTAssertFalse(done.requiresManualStatusCheck)
        let requests = await wire.requests()
        XCTAssertEqual(requests.map { $0.url!.lastPathComponent }, ["prepare","run","status","status"])
    }

    func testAmbiguousTerminalHTML410DoesNotLoseCompletedWork() async throws {
        try await ambiguousTerminalStatus(410)
    }

    func testAmbiguousTerminalHTML422DoesNotLoseCompletedWork() async throws {
        try await ambiguousTerminalStatus(422)
    }

    func testAmbiguousTerminalRejectsMissingDuplicateContradictoryAndOversizeFields() async throws {
        let valid = #"{"error":"lite_operation_expired","keep_local":true,"retry_action":"none"}"#
        let rows: [(Int,String,String?)] = [
            (410,valid,nil), (410,valid,"text/html"), (422,valid,"application/json"),
            (410,#"{"error":"lite_operation_expired"}"#,"application/json"),
            (410,#"{"error":"lite_operation_expired","keep_local":true,"keep_local":true,"retry_action":"none"}"#,"application/json"),
            (410,valid + String(repeating:" ",count:33_000),"application/json"),
            (422,#"{"error":"lite_image_rejected","retry_action":"run","keep_local":true}"#,"application/json"),
            (422,#"{"error":"lite_image_rejected","retry_action":"none","keep_local":1}"#,"application/json"),
            (422,#"{"error":"lite_image_rejected","retry_action":"none","keep_local":true,"receipt":{}}"#,"application/json")
        ]
        for (code,text,type) in rows {
            let (f, wire, _, c) = try await setup()
            await wire.plan([ServiceStep(action:"prepare",data:Data(text.utf8),code:code,contentType:type)])
            let next = try await c.resume(f.capture_id) { _ in XCTFail(); return nil }
            XCTAssertTrue(next.requiresManualStatusCheck && next.next == "status" && next.note == "unavailable")
            let sent = await wire.requests()
            XCTAssertEqual(sent.count,1)
        }
    }

    func testAmbiguousTerminalRunThenExpiredRemainsBoundAndStopsOnlyOnProof() async throws {
        let (f, wire, memory, _) = try await setup(), signed = VerifiedServiceWire(wire)
        let image = f.image
        await wire.plan([
            ServiceStep(action:"prepare",data:try f.bytes(f.prepare)),
            ServiceStep(action:"run",data:Data(),code:410),
            ServiceStep(action:"status",data:Data(#"{"retry_action":"none","keep_local":true,"error":"lite_operation_expired"}"#.utf8),
                        code:410,contentType:"application/json; charset=utf-8")
        ])
        let check = try await client(signed, memory).resume(f.capture_id) { _ in image }
        XCTAssertTrue(check.requiresManualStatusCheck)
        let after = try await client(signed, memory, 1010).resume(f.capture_id,statusOnly:true) { _ in XCTFail(); return nil }
        XCTAssertEqual(after.note, "expired")
        XCTAssertEqual(after.next, "none")
        XCTAssertEqual(after.reply, f.prepare)
        XCTAssertEqual(after.expectedAccount, check.expectedAccount)
        let requests = await wire.requests()
        XCTAssertEqual(requests.map { $0.url!.lastPathComponent }, ["prepare","run","status"])
    }

    func testAmbiguousTerminalWellFormedImageRejectionRemainsTerminal() async throws {
        let (f, wire, _, c) = try await setup()
        let body = Data(#"{"error":"lite_image_rejected","retry_action":"none","keep_local":true}"#.utf8)
        await wire.plan([ServiceStep(action:"prepare",data:body,code:422,contentType:"application/json")])
        let rejection = try await c.resume(f.capture_id) { _ in XCTFail(); return nil }
        XCTAssertEqual(rejection.note,"rejected")
        XCTAssertEqual(rejection.next,"none")
        XCTAssertFalse(rejection.requiresManualStatusCheck)
    }
}

extension LiteServiceOperationTests {
    func testUnconfirmedPhotoQueryExplainsFailureUntilSameJobCanBeChecked() async throws {
        let (fixture, wire, journal, service) = try await setup()
        let id = fixture.capture_id
        let unavailable = Data(#"{"error":"lite_operation_unconfirmed","retry_action":"status","keep_local":true}"#.utf8)
        await wire.plan([
            ServiceStep(action: "prepare", data: Data(), networkError: .timedOut),
            ServiceStep(action: "status", data: unavailable, code: 503, wait: "7"),
            ServiceStep(action: "status", data: try fixture.bytes(fixture.prepare))
        ])
        _ = try await service.resume(id) { _ in XCTFail("Unexpected photo"); return nil }
        let pending = try await client(wire, journal, 1005).resume(id, statusOnly: true) { _ in XCTFail("Unexpected photo"); return nil }
        XCTAssertTrue(pending.pausesAutomaticReads)
        XCTAssertEqual(pending.next, "status")
        XCTAssertEqual(pending.message, "暫時無法確認辨識進度。請稍後再查詢，查詢不會重送照片。")
        XCTAssertEqual(LiteCaptureCopy(locale: Locale(identifier: "en")).message(pending.message),
                       "We couldn't check the analysis status. Try again later. Checking won't resend your photo.")
        let restored = try await client(wire, journal, 1011).stored(id)
        XCTAssertEqual(restored, pending)
        let recovered = try await client(wire, journal, 1012).resume(id, statusOnly: true) { _ in XCTFail("Unexpected photo"); return nil }
        XCTAssertEqual(recovered.operation, pending.operation)
        XCTAssertEqual(recovered.next, "run")
        XCTAssertFalse(recovered.pausesAutomaticReads)
        XCTAssertNotEqual(recovered.message, pending.message)
        let calls = await wire.requests()
        XCTAssertEqual(calls.compactMap { $0.url?.lastPathComponent }, ["prepare", "status", "status"])
    }
}

extension LiteServiceOperationTests {
    func testUnavailableStatusPreservesServerDeadlineAndNeverContinuesIntoImageUpload() async throws {
        let (fixture, wire, journal, service) = try await setup()
        let id = fixture.capture_id
        let unavailable = Data(#"{"error":"lite_operation_unconfirmed","retry_action":"status","keep_local":true}"#.utf8)
        await wire.plan([
            ServiceStep(action: "prepare", data: unavailable, code: 503, wait: "7"),
            ServiceStep(action: "status", data: unavailable, code: 503, wait: "23"),
            ServiceStep(action: "status", data: try fixture.bytes(fixture.prepare))
        ])
        let pending = try await service.resume(id) { _ in XCTFail(); return nil }
        XCTAssertFalse(pending.requiresManualStatusCheck)
        XCTAssertEqual(pending.next, "status")
        XCTAssertEqual(pending.retryAt, 1007)
        let hold = try await client(wire, journal, 1007).resume(id, statusOnly: true) { _ in XCTFail(); return nil }
        XCTAssertTrue(hold.requiresManualStatusCheck)
        XCTAssertEqual(hold.retryAt, 1030)
        let early = try await client(wire, journal, 1029).resume(id, statusOnly: true) { _ in XCTFail(); return nil }
        XCTAssertEqual(early, hold)
        let checked = try await client(wire, journal, 1030).resume(id, statusOnly: true) { _ in XCTFail(); return nil }
        XCTAssertFalse(checked.requiresManualStatusCheck)
        XCTAssertEqual(checked.operation, id)
        XCTAssertEqual(checked.note, "ready")
        XCTAssertEqual(checked.next, "run")
        let requests = await wire.requests()
        XCTAssertEqual(requests.compactMap { $0.url?.lastPathComponent }, ["prepare", "status", "status"])
    }
}

extension LiteServiceOperationTests {
    func testStatusTransportLossWhileRecheckingMustWaitForTap() async throws {
        for failure in [URLError.Code.networkConnectionLost, .timedOut, .notConnectedToInternet] {
            let (fixture, wire, journal, service) = try await setup()
            await wire.plan([ServiceStep(action: "prepare", data: Data(), networkError: .timedOut),
                             ServiceStep(action: "status", data: Data(), networkError: failure)])
            let id = fixture.capture_id
            let initial = try await service.resume(id) { _ in XCTFail(); return nil }
            XCTAssertFalse(initial.requiresManualStatusCheck)
            let loss = try await client(wire, journal, 1005).resume(id, statusOnly: true) { _ in XCTFail(); return nil }
            XCTAssertEqual(loss.next, "status")
            XCTAssertEqual(loss.retryAt, 1010)
            if failure == .notConnectedToInternet {
                XCTAssertTrue(loss.lastRequestWasOffline == true)
                XCTAssertTrue(loss.message.contains("離線"))
            } else {
                XCTAssertTrue(loss.requiresManualStatusCheck)
            }
            let saved = try await client(wire, journal, 1011).stored(id)
            XCTAssertEqual(saved, loss)
            await wire.plan([ServiceStep(action: "status", data: try fixture.bytes(fixture.prepare))])
            let ready = try await client(wire, journal, 1011).resume(id, statusOnly: true) { _ in XCTFail(); return nil }
            XCTAssertEqual(ready.next, "run")
            XCTAssertFalse(ready.requiresManualStatusCheck)
            XCTAssertNil(ready.lastRequestWasOffline)
            let sent = await wire.requests()
            XCTAssertEqual(sent.compactMap { $0.url?.lastPathComponent }, ["prepare", "status", "status"])
        }
    }

    func testConflictingReceiptFieldsRemainStoppedAtReview() async throws {
        let (fixture, wire, journal, service) = try await setup()
        let bytes = try fixture.bytes(fixture.completed)
        let duplicate = Data(#"{"state":"completed","#.utf8) + bytes.dropFirst()
        await wire.plan([ServiceStep(action: "prepare", data: try fixture.bytes(fixture.prepare)),
                         ServiceStep(action: "run", data: Data(), networkError: .timedOut),
                         ServiceStep(action: "status", data: duplicate, contentType: "application/json")])
        let image = fixture.image
        let original = try await service.resume(fixture.capture_id) { _ in image }
        let result = try await client(wire, journal, 1005).resume(fixture.capture_id, statusOnly: true) { _ in XCTFail(); return nil }
        XCTAssertEqual(result.note, "review")
        XCTAssertEqual(result.next, "none")
        XCTAssertEqual(result.reply, original.reply)
    }
}
