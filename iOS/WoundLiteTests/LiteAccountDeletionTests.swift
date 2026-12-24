import XCTest
@testable import WoundLite

private let deletionOrigin=URL(string:"https://lite.example.invalid")!
private let deletionOwner="synthetic-deletion-device"
private let deletionAccount=String(repeating:"a",count:64)

private actor DeletionJournal:LiteServiceJournal {
    var values:[String:Data]=[:],fail=false
    private var unreadable = false
    private var loseNextWriteReply = false
    func load(_ id:String)throws->Data? {
        if unreadable { throw LiteDeletionFailure.unavailable }
        return values[id]
    }
    func replace(_ id:String,expected:Data?,with data:Data)throws {
        guard !fail,values[id]==expected else{throw LiteDeletionFailure.conflict};values[id]=data
        if loseNextWriteReply {
            loseNextWriteReply = false
            throw LiteDeletionFailure.unavailable
        }
    }
    func failWrites(){fail=true}
    func allowWrites(){fail=false}
    func failNextWriteAfterSaving(){loseNextWriteReply=true}
    func setUnreadable(_ value: Bool){unreadable=value}
    func rows()->[String:Data]{values}
}
@MainActor private final class DeletionIdentity:LiteDeletionIdentity {
    var contexts=0,suspensions=0,refuse=false,authCalls=0,cancel=false
    var contextError: Error?
    var beforeAuth:(()async throws->Void)?
    var onSuspend:(()async throws->Void)?
    func authenticateDeletion(_ challenge:LiteDeletionChallenge,context:LiteDeletionContext)async throws->String {
        authCalls+=1;try await beforeAuth?();if cancel{throw LiteAccountFailure.cancelled};return "synthetic-id-token"
    }
    func deletionContext()async throws->LiteDeletionContext {
        contexts+=1;if let contextError { throw contextError };if refuse{throw LiteDeletionFailure.identity}
        return LiteDeletionContext(origin:deletionOrigin.absoluteString,installation:deletionOwner,account:deletionAccount)
    }
    func suspendForDeletion(_ context:LiteDeletionContext,operation:String)async throws {
        suspensions+=1;try await onSuspend?();if refuse{throw LiteDeletionFailure.identity}
    }
}
@MainActor private final class DeletionService:LiteAccountDeletionService {
    let origin=deletionOrigin
    var owner=deletionOwner,requests:[String]=[],statuses:[String]=[],fail=false,wrongOwner=false,identityFailure=false
    var onRequest:(()async throws->Void)?,onStatus:(()async throws->Void)?
    var saved:[String:LiteDeletionReceipt]=[:]
    var clock=1000,challengeCalls=0,confirmCalls=0,confirmFail=false,confirmIdentityFail=false,challengeExpired=false
    var afterConfirm:(()async throws->Void)?,beforeChallenge:(()async throws->Void)?
    func deletionChallenge(context:LiteDeletionContext,operation:String,attempt:String)async throws->LiteDeletionChallenge {
        challengeCalls+=1;try await beforeChallenge?();if challengeExpired{throw LiteDeletionFailure.expired}
        return LiteDeletionChallenge(v:1,installation:owner,operation:operation,reauth_operation:attempt,account_sha256:context.account,
            nonce:String(repeating:"a",count:64),state:String(repeating:"b",count:64),created_at:clock,expires_at:clock+300,audience:"com.woundai.lite",purpose:"continue_deletion")
    }
    func confirmDeletion(_ c:LiteDeletionChallenge,context:LiteDeletionContext,identityToken:String)async throws->LiteDeletionReceipt {
        confirmCalls+=1;if confirmIdentityFail{throw LiteDeletionFailure.identity}
        if confirmFail{throw LiteDeletionFailure.unavailable}
        saved[c.operation]=reply(c.operation);identityFailure=false;try await afterConfirm?();return saved[c.operation]!
    }
    func installation()async throws->String{owner}
    func reply(_ op:String)->LiteDeletionReceipt {
        LiteDeletionReceipt(v:1,state:"account_deletion_pending",operation:op,installation:wrongOwner ? "wrong":owner,
            requested_at:1000,inventory_sha256:String(repeating:"b",count:64),grant_total:2,revocation_scan:1,
            grants_examined:0,grants_revoked:0,apple_revocation:"not_started",data_disposition:"not_started",
            account_deleted:false,subscription_cancelled:false,local_records_preserved:true,research_withdrawal:"requested")
    }
    func request(operation:String,installation:String)async throws->LiteDeletionReceipt {
        requests.append(operation);if identityFailure{throw LiteDeletionFailure.identity};saved[operation]=saved[operation] ?? reply(operation);try await onRequest?()
        if fail{throw LiteDeletionFailure.unavailable};return saved[operation]!
    }
    func status(operation:String,installation:String)async throws->LiteDeletionReceipt {
        statuses.append(operation);try await onStatus?();if fail{throw LiteDeletionFailure.unavailable}
        return saved[operation] ?? reply(operation)
    }
}

@MainActor final class LiteAccountDeletionTests:XCTestCase {
    func testChangingDisplayLanguageDoesNotWriteOrResendDeletion() async throws {
        let (s, _, j, model) = fixture()
        await model.requestConfirmed()
        let record = model.record, rows = await j.rows(), requests = s.requests, statuses = s.statuses
        let english = model.presentationMessage(locale: Locale(identifier: "en_US"))
        XCTAssertTrue(english.contains("cloud accepted")); XCTAssertTrue(english.contains("deletion is not complete"))
        XCTAssertEqual(model.presentationMessage(locale: Locale(identifier: "zh_Hant_TW")), model.message)
        let after = await j.rows()
        XCTAssertEqual(model.record, record); XCTAssertEqual(after, rows)
        XCTAssertEqual(s.requests, requests); XCTAssertEqual(s.statuses, statuses)
        s.fail = true
        await model.retry()
        let failure = model.presentationMessage(locale: Locale(identifier: "en_US"))
        XCTAssertTrue(failure.contains("not been confirmed complete")); XCTAssertFalse(failure.contains("cloud accepted"))
    }
    private func fixture()->(DeletionService,DeletionIdentity,DeletionJournal,LiteAccountDeletionStore){
        let s=DeletionService(),i=DeletionIdentity(),j=DeletionJournal()
        return(s,i,j,LiteAccountDeletionStore(service:s,identity:i,journal:j,pauseResearch:{},now:{Date(timeIntervalSince1970:1000)}))
    }
    func testFirstDeliveryIdentityExpiredIsExplicitAndNeverReopensService()async {
        let(s,i,_,m)=fixture();s.identityFailure=true;await m.requestConfirmed()
        XCTAssertTrue(m.identityRequired);XCTAssertNotNil(m.record);XCTAssertNil(m.record?.receipt)
        XCTAssertTrue(m.message.contains("使用原 Apple 帳號核對"));XCTAssertEqual(i.contexts,1)
        let op=m.record!.operation;await m.retry();XCTAssertEqual(s.requests,[op,op]);XCTAssertEqual(i.contexts,1)
        XCTAssertFalse(m.message.contains("已受理"))
    }
    func testReloadAndRetryWithoutIntentNeverInitiateDeletion()async {
        let(s,i,_,m)=fixture();await m.reload();await m.retry()
        XCTAssertTrue(s.requests.isEmpty);XCTAssertTrue(s.statuses.isEmpty);XCTAssertEqual(i.contexts,0)
    }
    func testIntentSavedAndServiceSuspendedBeforeNetwork()async throws {
        let(s,i,j,m)=fixture()
        i.onSuspend={let rows=await j.rows();XCTAssertEqual(rows.count,1)}
        s.onRequest={XCTAssertEqual(i.suspensions,1);let rows=await j.rows();let r=try JSONDecoder().decode(LiteAccountDeletionCheckpoint.self,from:rows.values.first!);XCTAssertNil(r.receipt)}
        await m.requestConfirmed();XCTAssertEqual(s.requests.count,1);XCTAssertFalse(m.record!.receipt!.account_deleted)
        XCTAssertTrue(m.message.contains("尚未完成刪除"))
    }
    func testFailedLocalPersistenceCannotSendOrSuspend()async {
        let(s,i,j,m)=fixture();await j.failWrites();await m.requestConfirmed()
        XCTAssertTrue(s.requests.isEmpty);XCTAssertEqual(i.suspensions,0)
    }
    func testLostResponseRestartResendsSameOperationWithoutAnotherLogin()async {
        let(s,i,j,m)=fixture();s.fail=true;await m.requestConfirmed();let op=m.record!.operation
        s.fail=false;let next=LiteAccountDeletionStore(service:s,identity:i,journal:j,pauseResearch:{},now:{Date(timeIntervalSince1970:2000)})
        await next.retry();XCTAssertEqual(s.requests,[op,op]);XCTAssertEqual(i.contexts,1);XCTAssertEqual(s.saved.count,1)
        XCTAssertEqual(next.record?.receipt?.operation,op)
    }
    func testLegacyIntentNeedsUserConfirmationBeforeSendingResearchWithdrawal() async throws {
        let (s, i, j, m) = fixture()
        let op = String(repeating:"a", count:32)
        let checkpoint = LiteAccountDeletionCheckpoint(version:1, context:try await i.deletionContext(),
                                                       operation:op, createdAt:900)
        let key = LiteAccountDeletionCheckpoint.key(origin:s.origin.absoluteString, owner:s.owner)
        try await j.replace(key, expected:nil, with:JSONEncoder().encode(checkpoint))
        await m.reload()
        await m.retry()
        await m.reauthenticate()
        XCTAssertEqual(m.record, checkpoint)
        XCTAssertTrue(s.requests.isEmpty)
        XCTAssertEqual(i.authCalls, 0)
        XCTAssertEqual(i.suspensions, 0)
        await m.requestConfirmed()
        await m.retry()
        XCTAssertEqual(s.requests, [op])
        XCTAssertEqual(s.statuses, [op])
        XCTAssertEqual(m.record?.receipt?.research_withdrawal, "requested")
    }
    func testLegacyReceiptKeepsOriginalIDThroughLostScopeUpgradeResponse() async throws {
        let (s, i, j, _) = fixture()
        // Reopen against the same isolated research origin, independent of the simulator's HTTP default.
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let research = "https://study.example.invalid"
        func openStore() -> LiteAccountDeletionStore {
            let pause = LiteAccountResearchPause(directory: dir)
            return LiteAccountDeletionStore(service: s, identity: i, journal: j,
                pauseResearch: { try pause.pause(research) }, now: { Date(timeIntervalSince1970: 1000) })
        }
        let m = openStore()
        let op = String(repeating:"a", count:32)
        var oldReceipt = s.reply(op)
        oldReceipt.research_withdrawal = nil
        let checkpoint = LiteAccountDeletionCheckpoint(version:1, context:try await i.deletionContext(),
                                                       operation:op, createdAt:900, receipt:oldReceipt)
        let key = LiteAccountDeletionCheckpoint.key(origin:s.origin.absoluteString, owner:s.owner)
        try await j.replace(key, expected:nil, with:JSONEncoder().encode(checkpoint))
        s.saved[op] = oldReceipt
        await m.retry()
        XCTAssertTrue(s.requests.isEmpty)
        s.saved[op] = nil
        s.fail = true
        await m.requestConfirmed()
        XCTAssertEqual(m.record?.receipt?.research_withdrawal, nil)
        s.fail = false
        XCTAssertTrue(LiteAccountResearchPause(directory: dir).blocks(research))
        let reopened = openStore()
        await reopened.retry()
        await reopened.retry()
        XCTAssertTrue(LiteAccountResearchPause(directory: dir).blocks(research))
        XCTAssertEqual(s.requests, [op, op])
        XCTAssertEqual(s.statuses, [op, op])
        XCTAssertEqual(reopened.record?.receipt?.research_withdrawal, "requested")
        XCTAssertEqual(reopened.record?.receipt?.account_deleted, false)
    }
    func testAcceptedResearchScopeCannotRegressToOldOrUnknownReceipt() throws {
        let (s, _, _, _) = fixture()
        let op = String(repeating:"a", count:32)
        let accepted = s.reply(op)
        for value in [nil, "awaiting_confirmation", "deleted"] as [String?] {
            var downgraded = accepted
            downgraded.research_withdrawal = value
            XCTAssertThrowsError(try downgraded.validate(owner:s.owner, operation:op, previous:accepted))
        }
    }
    func testDevicePauseSurvivesRestartAndDoesNotChangeOtherResearchOrigins() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:dir) }
        let pause = LiteAccountResearchPause(directory:dir)
        let research = "https://study.example.invalid", other = "https://other.example.invalid"
        let (s, i, j, _) = fixture()
        let m = LiteAccountDeletionStore(service:s, identity:i, journal:j, pauseResearch:{try pause.pause(research)},
                                         now:{Date(timeIntervalSince1970:1000)})
        s.onRequest = { XCTAssertTrue(pause.blocks(research)); XCTAssertFalse(pause.blocks(other)) }
        XCTAssertFalse(pause.blocks(research))
        s.fail = true
        await m.requestConfirmed()
        XCTAssertTrue(LiteAccountResearchPause(directory:dir).blocks(research))
        XCTAssertFalse(pause.blocks(other))
        s.fail = false
        await m.retry()
        XCTAssertEqual(m.record?.receipt?.research_withdrawal, "requested")
    }
    func testDevicePauseFailureDoesNotTransmitDeletion() async throws {
        let (s, i, j, _) = fixture()
        let m = LiteAccountDeletionStore(service:s, identity:i, journal:j, pauseResearch:{throw LiteDeletionFailure.invalid})
        await m.requestConfirmed()
        XCTAssertTrue(s.requests.isEmpty)
        XCTAssertEqual(i.suspensions, 0)
    }
    func testAcknowledgedRetryOnlyQueriesProgress()async {
        let(s,_,_,m)=fixture();await m.requestConfirmed();await m.retry();await m.requestConfirmed()
        XCTAssertEqual(s.requests.count,1);XCTAssertEqual(s.statuses.count,2)
    }
    func testConcurrentClickDoesNotDispatchTwice()async {
        let(s,_,_,m)=fixture();s.onRequest={await m.requestConfirmed();await m.retry()}
        await m.requestConfirmed();XCTAssertEqual(s.requests.count,1);XCTAssertTrue(s.statuses.isEmpty)
    }
    func testSuspensionFailureKeepsIntentAndDoesNotSend()async {
        let(s,i,_,m)=fixture();i.onSuspend={throw LiteDeletionFailure.unavailable}
        await m.requestConfirmed();XCTAssertNotNil(m.record);XCTAssertTrue(s.requests.isEmpty)
        i.onSuspend=nil;await m.retry();XCTAssertEqual(s.requests.count,1);XCTAssertEqual(i.contexts,1)
    }
    func testIdentityFailureDoesNotCreateIntent()async {
        let(s,i,j,m)=fixture();i.refuse=true;await m.requestConfirmed()
        let rows=await j.rows();XCTAssertTrue(rows.isEmpty);XCTAssertTrue(s.requests.isEmpty)
    }
    func testWrongOwnerReceiptIsNeverAccepted()async {
        let(s,_,_,m)=fixture();s.wrongOwner=true;await m.requestConfirmed()
        XCTAssertNil(m.record?.receipt);XCTAssertTrue(m.message.contains("尚未確認"))
    }
    func testDeviceChangesDuringReplyCannotSaveReceipt()async {
        let(s,_,_,m)=fixture();s.onRequest={s.owner="different-device"};await m.requestConfirmed()
        XCTAssertNil(m.record?.receipt)
    }
    func testExistingLocalRecordsAndResearchChoicesAreNeverTouched()async throws {
        let(s,_,j,m)=fixture();let key=String(repeating:"c",count:32),raw=Data("original-record-research-mask".utf8)
        try await j.replace(key,expected:nil,with:raw);await m.requestConfirmed();await m.retry()
        let actual=try await j.load(key);XCTAssertEqual(actual,raw);XCTAssertEqual(s.requests.count,1)
    }
    func testCorruptIntentBlocksNewRequestInsteadOfResetting()async throws {
        let(s,i,j,m)=fixture();let k=LiteAccountDeletionCheckpoint.key(origin:deletionOrigin.absoluteString,owner:deletionOwner)
        try await j.replace(k,expected:nil,with:Data("corrupt".utf8));await m.reload();await m.requestConfirmed()
        XCTAssertTrue(m.needsReview);XCTAssertTrue(s.requests.isEmpty);XCTAssertEqual(i.contexts,0)
    }
    func testNoSessionBeforeFirstDeletionOffersSignInAndConfirmedRetryInBothLanguages() async {
        let (service, identity, journal, _) = fixture()
        var pauses = 0
        let model = LiteAccountDeletionStore(service: service, identity: identity, journal: journal,
                                             pauseResearch: { pauses += 1 }, now: { Date(timeIntervalSince1970: 1000) })
        identity.contextError = LiteAccountFailure.unavailable
        await model.requestConfirmed()
        XCTAssertFalse(model.showsProgressAction)
        XCTAssertFalse(model.identityRequired)
        XCTAssertNil(model.record)
        XCTAssertTrue(model.presentationMessage(locale: Locale(identifier: "zh_Hant_TW")).contains("再點「刪除帳號…」"))
        XCTAssertTrue(model.presentationMessage(locale: Locale(identifier: "en_US")).contains("original Apple Account"))
        let rows = await journal.rows()
        XCTAssertTrue(rows.isEmpty)
        XCTAssertEqual(pauses, 0)
        XCTAssertEqual(identity.suspensions, 0)
        XCTAssertTrue(service.requests.isEmpty)
        XCTAssertTrue(service.statuses.isEmpty)
        identity.contextError = nil
        await model.reload()
        XCTAssertTrue(service.requests.isEmpty)
        await model.requestConfirmed()
        XCTAssertEqual(service.requests.count, 1)
        XCTAssertEqual(pauses, 1)
    }

    func testFirstWriteFailureWithEmptyJournalRequiresAnotherExplicitConfirmation() async {
        let (service, identity, journal, model) = fixture()
        await journal.failWrites()
        await model.requestConfirmed()
        XCTAssertTrue(model.showsProgressAction)
        XCTAssertTrue(model.message.contains("是否已保存"))
        XCTAssertTrue(model.presentationMessage(locale: Locale(identifier: "en_US")).contains("Check original deletion progress"))
        await journal.allowWrites()
        await model.retry()
        XCTAssertFalse(model.showsProgressAction)
        XCTAssertTrue(model.message.contains("沒有已保存的刪帳要求"))
        XCTAssertTrue(model.presentationMessage(locale: Locale(identifier: "en_US")).contains("Delete account…"))
        XCTAssertTrue(service.requests.isEmpty)
        XCTAssertEqual(identity.contexts, 1)
        await model.requestConfirmed()
        XCTAssertEqual(service.requests.count, 1)
    }

    func testLostAcknowledgmentOfFirstWriteUsesTheStoredOperationAfterReadRecovers() async throws {
        let (service, identity, journal, model) = fixture()
        await journal.failNextWriteAfterSaving()
        await model.requestConfirmed()
        let rows = await journal.rows()
        let checkpoint = try JSONDecoder().decode(LiteAccountDeletionCheckpoint.self, from: XCTUnwrap(rows.values.first))
        XCTAssertTrue(model.showsProgressAction)
        XCTAssertTrue(service.requests.isEmpty)
        await journal.setUnreadable(true)
        await model.retry()
        XCTAssertTrue(model.showsProgressAction)
        XCTAssertTrue(service.requests.isEmpty)
        await journal.setUnreadable(false)
        await model.retry()
        XCTAssertEqual(service.requests, [checkpoint.operation])
        XCTAssertEqual(model.record?.receipt?.operation, checkpoint.operation)
        XCTAssertEqual(identity.contexts, 1)
    }

    func testUnknownJournalWithNoPriorRequestCannotStartByCheckingProgress() async {
        let (service, identity, journal, model) = fixture()
        await journal.setUnreadable(true)
        await model.reload()
        XCTAssertTrue(model.showsProgressAction)
        await journal.setUnreadable(false)
        await model.requestConfirmed()
        XCTAssertFalse(model.showsProgressAction)
        XCTAssertEqual(identity.contexts, 0)
        XCTAssertTrue(service.requests.isEmpty)
    }

    func testReceiptCannotClaimDeletionOrCancelledSubscription()throws {
        let s=DeletionService(),op=String(repeating:"e",count:32),r=s.reply(String(repeating:"e",count:32))
        for change in [["account_deleted":true],["subscription_cancelled":true],["local_records_preserved":false],
                       ["data_disposition":"completed"],["grants_revoked":3],["apple_revocation":"confirmed"],["v":2]] as [[String:Any]] {
            var d=try JSONSerialization.jsonObject(with:JSONEncoder().encode(r)) as! [String:Any];d.merge(change){_,new in new}
            let x=try JSONDecoder().decode(LiteDeletionReceipt.self,from:JSONSerialization.data(withJSONObject:d))
            XCTAssertThrowsError(try x.validate(owner:deletionOwner,operation:op))
        }
    }
    func testReceiptRejectsChangedInventoryAndBackwardsProgress()throws {
        let s=DeletionService(),op=String(repeating:"e",count:32),r=s.reply(String(repeating:"e",count:32))
        var d=try JSONSerialization.jsonObject(with:JSONEncoder().encode(r)) as! [String:Any]
        d["grants_examined"]=1;d["grants_revoked"]=1;d["apple_revocation"]="in_progress"
        let newer=try JSONDecoder().decode(LiteDeletionReceipt.self,from:JSONSerialization.data(withJSONObject:d))
        XCTAssertThrowsError(try r.validate(owner:deletionOwner,operation:op,previous:newer))
        d["inventory_sha256"]=String(repeating:"d",count:64)
        let changed=try JSONDecoder().decode(LiteDeletionReceipt.self,from:JSONSerialization.data(withJSONObject:d))
        XCTAssertThrowsError(try changed.validate(owner:deletionOwner,operation:op,previous:r))
    }
    func testNewScanAllowsCountsToRestartWithoutClaimingDeletion()throws {
        let s=DeletionService(),op=String(repeating:"e",count:32),r=s.reply(String(repeating:"e",count:32))
        var d=try JSONSerialization.jsonObject(with:JSONEncoder().encode(r)) as! [String:Any]
        d["grants_examined"]=2;d["grants_revoked"]=1;d["apple_revocation"]="pending"
        let first=try JSONDecoder().decode(LiteDeletionReceipt.self,from:JSONSerialization.data(withJSONObject:d))
        d["grants_examined"]=0;d["grants_revoked"]=0;d["revocation_scan"]=2;d["apple_revocation"]="in_progress"
        let next=try JSONDecoder().decode(LiteDeletionReceipt.self,from:JSONSerialization.data(withJSONObject:d))
        XCTAssertNoThrow(try next.validate(owner:deletionOwner,operation:op,previous:first))
    }
}

@MainActor private final class DeletionHTTPTransport:LiteAuthenticatedTransport {
    var owner=deletionOwner,status=202,wrongURL=false,requests=[URLRequest]()
    var data:Data=Data()
    func installation()async throws->String{owner}
    func send(_ request:URLRequest,installation:String)async throws->(Data,HTTPURLResponse){
        requests.append(request)
        return(data,HTTPURLResponse(url:wrongURL ? URL(string:"https://other.invalid")!:request.url!,statusCode:status,httpVersion:nil,headerFields:nil)!)
    }
}
@MainActor final class LiteAccountDeletionHTTPTests:XCTestCase {
    private let op=String(repeating:"e",count:32)
    private func fixture()throws->(DeletionHTTPTransport,LiteAccountDeletionHTTPService){
        let t=DeletionHTTPTransport();t.data=try JSONEncoder().encode(DeletionService().reply(op))
        return(t,try LiteAccountDeletionHTTPService(origin:deletionOrigin,transport:t))
    }
    func testRequestHasExplicitConfirmationAndStatusDoesNot()async throws {
        let(t,s)=try fixture();_=try await s.request(operation:op,installation:deletionOwner)
        _=try await s.status(operation:op,installation:deletionOwner)
        XCTAssertEqual(t.requests.map{$0.url!.path},["/api/v1/lite/account/deletion/request","/api/v1/lite/account/deletion/status"])
        let bodies=try t.requests.map{try JSONSerialization.jsonObject(with:$0.httpBody!) as! [String:String]}
        XCTAssertEqual(bodies[0],["anon_id":deletionOwner,"operation":op,"confirmation":"delete_account_and_withdraw_linked_research_v1"])
        XCTAssertEqual(bodies[1],["anon_id":deletionOwner,"operation":op])
    }
    func testReauthenticationHTTPBindsOriginalIntentAndNeverSendsAuthorizationCode()async throws {
        let(t,s)=try fixture();let context=LiteDeletionContext(origin:deletionOrigin.absoluteString,installation:deletionOwner,account:deletionAccount)
        let q=try await DeletionService().deletionChallenge(context:context,operation:op,attempt:String(repeating:"f",count:32))
        t.status=200;t.data=try JSONEncoder().encode(q)
        _=try await s.deletionChallenge(context:context,operation:op,attempt:q.reauth_operation)
        t.status=202;t.data=try JSONEncoder().encode(DeletionService().reply(op))
        _=try await s.confirmDeletion(q,context:context,identityToken:"synthetic-proof")
        let bodies=try t.requests.map{try JSONSerialization.jsonObject(with:$0.httpBody!) as! [String:String]}
        XCTAssertEqual(bodies[0]["confirmation"],"continue_deletion")
        XCTAssertEqual(bodies[1]["operation"],op);XCTAssertEqual(bodies[1]["account_sha256"],deletionAccount)
        XCTAssertEqual(bodies[1]["research_confirmation"],LiteAccountDeletionCheckpoint.confirmation)
        XCTAssertEqual(bodies[1]["identity_token"],"synthetic-proof");XCTAssertNil(bodies[1]["authorization_code"])
    }
    func testReauthenticationExpiryIsNotGenericNetworkError()async throws {
        let(t,s)=try fixture();t.status=410
        do{_=try await s.request(operation:op,installation:deletionOwner);XCTFail()}catch LiteDeletionFailure.expired{}catch{XCTFail()}
    }
    func testOwnerMismatchDoesNotSend()async throws {
        let(t,s)=try fixture();do{_=try await s.request(operation:op,installation:"wrong");XCTFail()}catch{}
        XCTAssertTrue(t.requests.isEmpty)
    }
    func testIdentityRejectionIsDistinguishedFromRetryableFailure()async throws {
        let(t,s)=try fixture();t.status=401
        do{_=try await s.request(operation:op,installation:deletionOwner);XCTFail()}catch LiteDeletionFailure.identity{}catch{XCTFail()}
        t.status=503
        do{_=try await s.request(operation:op,installation:deletionOwner);XCTFail()}catch LiteDeletionFailure.unavailable{}catch{XCTFail()}
    }
    func testWrongResponseOriginAndOversizedBodyAreRejected()async throws {
        let(t,s)=try fixture();t.wrongURL=true
        do{_=try await s.request(operation:op,installation:deletionOwner);XCTFail()}catch{}
        t.wrongURL=false;t.data=Data(repeating:32,count:20001)
        do{_=try await s.status(operation:op,installation:deletionOwner);XCTFail()}catch{}
    }
    func testPrivacyTransportRequiresExistingInstallationAndExactRoute()async throws {
        let d=AttestDeviceDouble(),v=AttestMemory(),h=AttestHTTPDouble()
        let c=try LiteAttestClient(origin:deletionOrigin,audience:"lite-test",device:d,persistence:v,transport:h,now:{Date(timeIntervalSince1970:1000)})
        let t=LiteSignedDeletionTransport(client:c,allowPrivacyRequest:{true})
        do{_=try await t.installation();XCTFail()}catch{}
        var counts=await d.counts();XCTAssertEqual(counts.0,0)
        let owner=try await c.registeredInstallation()
        var r=URLRequest(url:deletionOrigin.appendingPathComponent("api/v1/lite/account/status"));r.httpMethod="POST"
        do{_=try await t.send(r,installation:owner);XCTFail()}catch{}
        counts=await d.counts();XCTAssertEqual(counts.2,0)
        let denied=LiteSignedDeletionTransport(client:c,allowPrivacyRequest:{false})
        do{_=try await denied.installation();XCTFail()}catch{}
    }
}

@MainActor final class LiteDeletionRecoveryTests:XCTestCase {
    private func fixture()->(DeletionService,DeletionIdentity,DeletionJournal,LiteAccountDeletionStore){
        let s=DeletionService(),i=DeletionIdentity(),j=DeletionJournal();s.identityFailure=true
        return(s,i,j,LiteAccountDeletionStore(service:s,identity:i,journal:j,pauseResearch:{},now:{Date(timeIntervalSince1970:Double(s.clock))}))
    }
    func testExplicitRecoveryKeepsOriginalOperationAndDoesNotRelogin()async {
        let(s,i,_,m)=fixture();await m.requestConfirmed();let op=m.record!.operation
        await m.reauthenticate();XCTAssertEqual(m.record?.receipt?.operation,op)
        XCTAssertEqual(i.contexts,1);XCTAssertEqual(i.authCalls,1);XCTAssertEqual(s.confirmCalls,1)
        XCTAssertNil(m.record?.recovery);XCTAssertFalse(m.record!.receipt!.account_deleted)
    }
    func testReloadAndRetryNeverOpenApplePrompt()async {
        let(s,i,_,m)=fixture();await m.requestConfirmed();await m.reload();await m.retry()
        XCTAssertEqual(i.authCalls,0);XCTAssertEqual(s.challengeCalls,0);XCTAssertNil(m.record?.receipt)
    }
    func testChallengeAndTokenPersistBeforeAppleAndConfirm()async throws {
        let(s,i,j,m)=fixture();await m.requestConfirmed()
        let k=LiteAccountDeletionCheckpoint.key(origin:s.origin.absoluteString,owner:s.owner)
        s.beforeChallenge={let raw=try await j.load(k);let row=try JSONDecoder().decode(LiteAccountDeletionCheckpoint.self,from:XCTUnwrap(raw));XCTAssertNotNil(row.recovery);XCTAssertNil(row.recovery?.challenge)}
        i.beforeAuth={let raw=try await j.load(k);let row=try JSONDecoder().decode(LiteAccountDeletionCheckpoint.self,from:XCTUnwrap(raw));XCTAssertNotNil(row.recovery?.challenge);XCTAssertNil(row.recovery?.identityToken)}
        s.afterConfirm={let raw=try await j.load(k);let row=try JSONDecoder().decode(LiteAccountDeletionCheckpoint.self,from:XCTUnwrap(raw));XCTAssertEqual(row.recovery?.identityToken,"synthetic-id-token")}
        await m.reauthenticate();XCTAssertNotNil(m.record?.receipt)
    }
    func testLocalWriteFailureCannotOpenAppleOrConfirm()async {
        let(s,i,j,m)=fixture();await m.requestConfirmed();await j.failWrites();await m.reauthenticate()
        XCTAssertEqual(i.authCalls,0);XCTAssertEqual(s.challengeCalls,0);XCTAssertEqual(s.confirmCalls,0)
    }
    func testCancelledPromptKeepsOriginalRequestAndResumesSameChallenge()async {
        let(s,i,_,m)=fixture();await m.requestConfirmed();let op=m.record!.operation;i.cancel=true
        await m.reauthenticate();let attempt=m.record!.recovery!.attempt
        XCTAssertTrue(m.message.contains("已取消"));XCTAssertNil(m.record?.receipt);XCTAssertEqual(s.confirmCalls,0)
        i.cancel=false;await m.reauthenticate();XCTAssertEqual(m.record?.operation,op)
        XCTAssertEqual(s.challengeCalls,1);XCTAssertEqual(i.authCalls,2);XCTAssertNotNil(m.record?.receipt);XCTAssertEqual(attempt.count,32)
    }
    func testLostConfirmationReplyRestartDoesNotPromptOrReexchange()async {
        let(s,i,j,m)=fixture();await m.requestConfirmed();let op=m.record!.operation
        s.afterConfirm={throw LiteDeletionFailure.unavailable};await m.reauthenticate();XCTAssertNil(m.record?.receipt)
        s.afterConfirm=nil;s.clock=2000
        let next=LiteAccountDeletionStore(service:s,identity:i,journal:j,pauseResearch:{},now:{Date(timeIntervalSince1970:Double(s.clock))})
        await next.retry();XCTAssertEqual(next.record?.receipt?.operation,op)
        XCTAssertEqual(i.authCalls,1);XCTAssertEqual(s.confirmCalls,1);XCTAssertEqual(s.saved.count,1)
    }
    func testUnsentProofRetriesExactTokenWithoutApplePrompt()async {
        let(s,i,_,m)=fixture();await m.requestConfirmed();s.confirmFail=true;await m.reauthenticate()
        XCTAssertEqual(m.record?.recovery?.identityToken,"synthetic-id-token")
        s.confirmFail=false;await m.retry();XCTAssertNotNil(m.record?.receipt)
        XCTAssertEqual(i.authCalls,1);XCTAssertEqual(s.challengeCalls,1);XCTAssertEqual(s.confirmCalls,2)
    }
    func testExpiredChallengeCreatesNewAttemptOnlyOnExplicitButton()async {
        let(s,i,_,m)=fixture();await m.requestConfirmed();i.cancel=true;await m.reauthenticate()
        let old=m.record!.recovery!.attempt,op=m.record!.operation;s.clock+=301;await m.reload();await m.retry()
        XCTAssertEqual(i.authCalls,1);XCTAssertEqual(m.record?.recovery?.attempt,old)
        i.cancel=false;await m.reauthenticate();XCTAssertEqual(s.challengeCalls,2);XCTAssertEqual(m.record?.operation,op);XCTAssertNotNil(m.record?.receipt)
    }
    func testExpiredChallengeWithoutResponseDoesNotTrapAttemptForever()async {
        let(s,i,_,m)=fixture();await m.requestConfirmed();s.challengeExpired=true;await m.reauthenticate()
        XCTAssertNil(m.record?.recovery);XCTAssertEqual(i.authCalls,0)
        s.challengeExpired=false;await m.reauthenticate();XCTAssertNotNil(m.record?.receipt)
    }
    func testRejectedIdentityAllowsNewPromptButNeverNewDeletion()async {
        let(s,i,_,m)=fixture();await m.requestConfirmed();let op=m.record!.operation;s.confirmIdentityFail=true;await m.reauthenticate()
        XCTAssertNil(m.record?.recovery?.identityToken);XCTAssertNil(m.record?.receipt)
        s.confirmIdentityFail=false;await m.reauthenticate();XCTAssertEqual(i.authCalls,2);XCTAssertEqual(m.record?.operation,op)
    }
    func testDoubleTapCannotDuplicateApplePromptOrConfirmation()async {
        let(s,i,_,m)=fixture();await m.requestConfirmed();i.beforeAuth={await m.reauthenticate();await m.retry()}
        await m.reauthenticate();XCTAssertEqual(i.authCalls,1);XCTAssertEqual(s.confirmCalls,1)
    }
    func testDeviceChangeWhilePromptOpenDoesNotTransmitToken()async {
        let(s,i,_,m)=fixture();await m.requestConfirmed();i.beforeAuth={s.owner="other-device"}
        await m.reauthenticate();XCTAssertEqual(s.confirmCalls,0);XCTAssertNil(m.record?.receipt)
    }
    func testFutureOrWrongAccountChallengeRejected()throws {
        let c=LiteDeletionContext(origin:deletionOrigin.absoluteString,installation:deletionOwner,account:deletionAccount)
        let q=LiteDeletionChallenge(v:1,installation:deletionOwner,operation:String(repeating:"d",count:32),reauth_operation:String(repeating:"e",count:32),account_sha256:String(repeating:"f",count:64),nonce:String(repeating:"a",count:64),state:String(repeating:"b",count:64),created_at:1000,expires_at:1300,audience:"com.woundai.lite",purpose:"continue_deletion")
        XCTAssertThrowsError(try q.validate(c,operation:q.operation,attempt:q.reauth_operation))
        XCTAssertEqual(q.appleChallenge.authorization_code_required,false)
    }
    func testOldCheckpointWithoutRecoveryStillDecodes()throws {
        let c=LiteDeletionContext(origin:deletionOrigin.absoluteString,installation:deletionOwner,account:deletionAccount)
        let r=LiteAccountDeletionCheckpoint(version:1,context:c,operation:String(repeating:"e",count:32),createdAt:1000)
        var json=try JSONSerialization.jsonObject(with:JSONEncoder().encode(r)) as! [String:Any];json.removeValue(forKey:"recovery")
        let saved=try JSONDecoder().decode(LiteAccountDeletionCheckpoint.self,from:JSONSerialization.data(withJSONObject:json))
        XCTAssertEqual(saved,r);XCTAssertNoThrow(try saved.validate())
    }
}

@MainActor final class LiteDispositionProgressTests:XCTestCase {
    private let op=String(repeating:"e",count:32)
    private func receipt(_ changes:[String:Any]=[:],progress:[String:Any]=[:])throws->LiteDeletionReceipt {
        var d=try JSONSerialization.jsonObject(with:JSONEncoder().encode(DeletionService().reply(op))) as! [String:Any]
        var p:[String:Any]=["v":1,"catalog_sha256":LiteDispositionProgress.catalog,"revision":1,
            "service_total":2,"service_sealed":2,"service_state":"current_sealed",
            "grant_key_state":"destroy_scheduled","blocked_lanes":[],"pending_lanes":LiteDispositionProgress.pending]
        p.merge(progress){_,new in new}
        d.merge(["v":2,"grants_examined":2,"grants_revoked":2,"apple_revocation":"confirmed",
                 "data_disposition":"pending","disposition":p]){_,new in new}
        d.merge(changes){_,new in new}
        return try JSONDecoder().decode(LiteDeletionReceipt.self,from:JSONSerialization.data(withJSONObject:d))
    }
    private func sharedReceipt(_ changes:[String:Any]=[:],progress:[String:Any]=[:])throws->LiteDeletionReceipt {
        var p:[String:Any]=["catalog_sha256":LiteDispositionProgress.sharedCatalog,
            "pending_lanes":LiteDispositionProgress.sharedPending,"grant_key_state":"backup_pending"]
        p.merge(progress){_,new in new}
        return try receipt(changes,progress:p)
    }
    func testSharedClosureShowsBackupPendingWithoutClaimingDeletion()throws {
        let r=try sharedReceipt();try r.validate(owner:deletionOwner,operation:op)
        XCTAssertEqual(r.disposition?.keyText,"目前存取已停止；歷史加密副本仍待處理")
        XCTAssertFalse(r.account_deleted);XCTAssertEqual(r.data_disposition,"pending")
        XCTAssertTrue(r.disposition?.pending_lanes.contains("shared_key_retirement")==true)
    }
    func testSharedCatalogCannotReportKeyDestroyedOrUnrecoverable()throws {
        for state in ["destroy_scheduled","unrecoverable"] {
            let r=try sharedReceipt(progress:["grant_key_state":state])
            XCTAssertThrowsError(try r.validate(owner:deletionOwner,operation:op))
        }
    }
    func testLegacyCatalogCannotInterpretSharedBackupStatus()throws {
        let r=try receipt(progress:["grant_key_state":"backup_pending"])
        XCTAssertThrowsError(try r.validate(owner:deletionOwner,operation:op))
    }
    func testSharedRetirementPendingLaneCannotBeOmitted()throws {
        let r=try sharedReceipt(progress:["pending_lanes":LiteDispositionProgress.pending])
        XCTAssertThrowsError(try r.validate(owner:deletionOwner,operation:op))
    }
    func testSharedStatusCannotChangeExistingDeletionCatalog()throws {
        let old=try receipt(),shared=try sharedReceipt(progress:["revision":2])
        XCTAssertThrowsError(try shared.validate(owner:deletionOwner,operation:op,previous:old))
        XCTAssertThrowsError(try old.validate(owner:deletionOwner,operation:op,previous:shared))
    }
    func testSharedClosureStillRequiresAppleRevocationConfirmation()throws {
        let r=try sharedReceipt(["apple_revocation":"pending","grants_revoked":1])
        XCTAssertThrowsError(try r.validate(owner:deletionOwner,operation:op))
    }
    func testSharedPendingProgressCanAdvanceAndReplayButNotRegress()throws {
        let initial=try sharedReceipt(progress:["revision":0,"service_state":"not_started",
            "service_sealed":0,"grant_key_state":"not_started"])
        let next=try sharedReceipt()
        XCTAssertNoThrow(try next.validate(owner:deletionOwner,operation:op,previous:initial))
        XCTAssertNoThrow(try next.validate(owner:deletionOwner,operation:op,previous:next))
        XCTAssertThrowsError(try initial.validate(owner:deletionOwner,operation:op,previous:next))
    }
    func testSharedBackupPendingReceiptPersistsWithoutChangingOriginalIntent()throws {
        let r=try sharedReceipt()
        let again=try JSONDecoder().decode(LiteDeletionReceipt.self,from:JSONEncoder().encode(r))
        XCTAssertNoThrow(try again.validate(owner:deletionOwner,operation:op,previous:r))
        XCTAssertEqual(again.operation,op);XCTAssertTrue(again.local_records_preserved)
    }
    func testLegacyReceiptUpgradesWithoutChangingOriginalIntent()throws {
        let old=DeletionService().reply(op),new=try receipt()
        XCTAssertNoThrow(try new.validate(owner:deletionOwner,operation:op,previous:old))
        XCTAssertFalse(new.account_deleted);XCTAssertTrue(new.local_records_preserved)
    }
    func testScheduledDestructionIsNotCompletedOrUnrecoverable()throws {
        let r=try receipt();try r.validate(owner:deletionOwner,operation:op)
        XCTAssertEqual(r.disposition?.keyText,"已排程，等待銷毀確認")
        XCTAssertFalse(r.account_deleted);XCTAssertEqual(r.data_disposition,"pending")
    }
    func testAppleConfirmedReceiptMayAdvanceDataProgress()throws {
        let first=try receipt(),next=try receipt(progress:["revision":2,"grant_key_state":"unrecoverable"])
        XCTAssertNoThrow(try next.validate(owner:deletionOwner,operation:op,previous:first))
        XCTAssertFalse(next.account_deleted);XCTAssertEqual(next.disposition?.pending_lanes.count,4)
    }
    func testV2CannotDowngradeToLegacyEvenAfterAppleConfirmed()throws {
        let r=try receipt(),old=DeletionService().reply(op)
        XCTAssertThrowsError(try old.validate(owner:deletionOwner,operation:op,previous:r))
    }
    func testMissingOrUnrecognizedDispositionCatalogIsRejected()throws {
        for p in [["catalog_sha256":String(repeating:"a",count:64)], ["pending_lanes":[]], ["v":2]] as [[String:Any]] {
            let r=try receipt(progress:p);XCTAssertThrowsError(try r.validate(owner:deletionOwner,operation:op))
        }
    }
    func testServiceCountsAndStatusMustAgree()throws {
        for p in [["service_total":-1],["service_total":100001],["service_sealed":3],
                  ["service_state":"not_started"],["service_state":"pending"],
                  ["service_state":"erased"],["revision":0],["revision":1000001]] as [[String:Any]] {
            let r=try receipt(progress:p);XCTAssertThrowsError(try r.validate(owner:deletionOwner,operation:op))
        }
    }
    func testPendingKeyRequiresAppleRevocationConfirmation()throws {
        let r=try receipt(["apple_revocation":"pending","grants_revoked":1])
        XCTAssertThrowsError(try r.validate(owner:deletionOwner,operation:op))
    }
    func testUnknownDuplicateOrUnsortedBlockedLanesAreRejected()throws {
        for lanes in [["all_done"],["grant_key","grant_key"],["service_results","grant_key"]] {
            let r=try receipt(progress:["blocked_lanes":lanes]);XCTAssertThrowsError(try r.validate(owner:deletionOwner,operation:op))
        }
    }
    func testReorderedResponsesCannotRegressCountsOrKeyState()throws {
        let latest=try receipt(progress:["revision":3,"grant_key_state":"unrecoverable"])
        for p in [["revision":2,"grant_key_state":"unrecoverable"],
                  ["revision":4],["revision":4,"service_sealed":1,"service_state":"pending"],
                  ["revision":3,"blocked_lanes":["grant_key"]]] as [[String:Any]] {
            let r=try receipt(progress:p);XCTAssertThrowsError(try r.validate(owner:deletionOwner,operation:op,previous:latest))
        }
    }
    func testMalformedPreviousStateIsRejectedWithoutForceUnwrapCrash()throws {
        let old=try receipt(progress:["service_state":"unknown"]),r=try receipt(progress:["revision":2])
        XCTAssertThrowsError(try r.validate(owner:deletionOwner,operation:op,previous:old))
    }
    func testNoVersionCanClaimFullDeletionOrCancelSubscription()throws {
        for c in [["account_deleted":true],["subscription_cancelled":true],["local_records_preserved":false],
                  ["data_disposition":"completed"]] as [[String:Any]] {
            let r=try receipt(c,progress:["grant_key_state":"unrecoverable"])
            XCTAssertThrowsError(try r.validate(owner:deletionOwner,operation:op))
        }
    }
    func testStatusRestartPersistsProgressWithoutAnotherDeletionOrApplePrompt()async throws {
        let s=DeletionService(),i=DeletionIdentity(),j=DeletionJournal()
        let m=LiteAccountDeletionStore(service:s,identity:i,journal:j,pauseResearch:{})
        await m.requestConfirmed();let operation=try XCTUnwrap(m.record?.operation)
        s.saved[operation]=try receipt(["operation":operation])
        await m.retry();XCTAssertTrue(m.message.contains("已排程，等待銷毀確認"))
        let next=LiteAccountDeletionStore(service:s,identity:i,journal:j,pauseResearch:{});await next.reload()
        XCTAssertEqual(next.record?.receipt?.disposition,m.record?.receipt?.disposition)
        s.saved[operation]=try receipt(["operation":operation],progress:["revision":2,"grant_key_state":"unrecoverable"])
        await next.retry();XCTAssertTrue(next.message.contains("已確認無法解密"))
        XCTAssertTrue(next.message.contains("尚未完成刪除"));XCTAssertEqual(s.requests.count,1);XCTAssertEqual(i.authCalls,0)
    }
    func testBlockedStepsShowPendingConfirmationAndRetainLastConfirmedCounts()throws {
        let waiting=try receipt(progress:["grant_key_state":"not_started","service_state":"pending",
            "service_sealed":1,"blocked_lanes":["grant_key","service_results"]])
        try waiting.validate(owner:deletionOwner,operation:op)
        XCTAssertEqual(waiting.disposition?.keyText,"金鑰處理暫待核對，可稍後查看原進度")
        XCTAssertEqual(waiting.disposition?.serviceText,"服務結果暫待核對（已確認 1/2）")
        let scheduled=try receipt(progress:["revision":2,"blocked_lanes":["grant_key"]])
        try scheduled.validate(owner:deletionOwner,operation:op,previous:waiting)
        XCTAssertEqual(scheduled.disposition?.keyText,"已排程，等待銷毀確認")
        XCTAssertFalse(scheduled.account_deleted)
    }
    func testLateOldStatusCannotReplaceSavedProgress()async throws {
        let s=DeletionService(),i=DeletionIdentity(),j=DeletionJournal()
        let m=LiteAccountDeletionStore(service:s,identity:i,journal:j,pauseResearch:{});await m.requestConfirmed()
        let operation=try XCTUnwrap(m.record?.operation)
        s.saved[operation]=try receipt(["operation":operation],progress:["revision":2,"grant_key_state":"unrecoverable"])
        await m.retry();let before=await j.rows()
        s.saved[operation]=try receipt(["operation":operation]);await m.retry()
        let after=await j.rows();XCTAssertEqual(before,after);XCTAssertEqual(s.requests.count,1)
    }
    func testProgressHTTPIsDecodedWithExistingPrivacyTransport()async throws {
        let t=DeletionHTTPTransport();t.data=try JSONEncoder().encode(receipt())
        let s=try LiteAccountDeletionHTTPService(origin:deletionOrigin,transport:t)
        let r=try await s.status(operation:op,installation:deletionOwner)
        XCTAssertEqual(r.disposition?.grant_key_state,"destroy_scheduled")
        XCTAssertEqual(t.requests.count,1);XCTAssertEqual(t.requests.first?.url?.path,"/api/v1/lite/account/deletion/status")
    }
}
