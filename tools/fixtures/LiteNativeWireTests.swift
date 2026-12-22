// Included ONLY by run_lite_native_wire.py in an isolated simulator test target.
// No real Apple sign-in, StoreKit purchase, research data, or Cloud credentials.
import XCTest
@testable import WoundLite

private struct WireConfig: Decodable { let url: URL, token: String }
private struct WireSeed: Decodable { let owner: String, now: Int, jpeg: String; let research_owner: String? }
private struct ResearchReadback: Decodable {
    let image_id, bundle_sha256, rgb_sha256, depth_sha256, metadata_sha256, media_generation: String
    let index_rows: Int
    let ai_polygons: [[[Double]]]
    struct Label: Decodable {
        let revision: Int, polygons: [[[Int]]], surface_cm2: Double
    }
    let labels: [Label]
}
private final class WireClock: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Int
    init(_ value: Int) { self.value = value }
    func date() -> Date {
        lock.lock(); defer { lock.unlock() }
        return Date(timeIntervalSince1970: Double(value))
    }
    func advance(_ seconds: Int) {
        lock.lock(); defer { lock.unlock() }
        value += seconds
    }
}
private struct WireSnapshot: Decodable {
    let model_calls, used, attempts: Int
    let original_day_used, original_day_attempts: Int
    let registered_installations: Int
    let research_unchanged, image_unchanged: Bool
    struct Route: Decodable {
        let path: String, status: Int, installation_sha256: String
        let revision: Int?, receipt_count: Int?, confirm_sha256: String?, receipt_store_sha256: String?
    }
    struct SubscriptionQuery: Decodable { let phase, original_sha256, transaction_sha256: String; let status: Int; let renewal_present: Bool }
    let subscription_queries: [SubscriptionQuery]
    struct Accounts: Decodable {
        let distinct_accounts, distinct_purchase_tokens: Bool
        let subscription_linked: [Bool]
        let debits: [Int]
    }
    let accounts: Accounts?
    let routes: [Route]
}
private struct DeletionReadback: Decodable, Equatable {
    let operation, inventory_sha256, phase, service_store_sha256, audit_sha256: String
    let requested_at, grant_total, scan, revoked, apple_revoke_calls: Int
    let research_requested: Bool
}

private actor WirePairBarrier {
    var waiting: CheckedContinuation<Void, Never>?
    func arrive() async {
        if let first = waiting { waiting = nil; first.resume(); return }
        await withCheckedContinuation { waiting = $0 }
    }
}

private actor NativeWire: LiteAuthenticatedTransport {
    let config: WireConfig, owner: String
    let research: Bool
    private var dropPurchaseConfirmation = false
    var dropRun = false
    private var timeoutNextRun = false
    private(set) var gatewayResponse: Int?
    var dropCapture = false
    var dropRevision = false
    var dropRejoin = false
    var dropDeletion = false
    var woundStatusBarrier: WirePairBarrier?
    init(_ config: WireConfig, owner: String, research: Bool = false) {
        self.config = config; self.owner = owner; self.research = research
    }
    func installation() -> String { owner }
    func losePurchaseConfirmation() { dropPurchaseConfirmation = true }
    func loseRunResponse() { dropRun = true }
    func timeoutAfterNextRun() { timeoutNextRun = true }
    func loseCaptureResponse() { dropCapture = true }
    func loseRevisionResponse() { dropRevision = true }
    func loseRejoinResponse() { dropRejoin = true }
    func loseDeletionResponse() { dropDeletion = true }
    func holdNextWoundStatus(_ barrier: WirePairBarrier) { woundStatusBarrier = barrier }
    static func control(_ config: WireConfig, _ path: String, _ body: Data = Data("{}".utf8)) async throws -> Data {
        var request = URLRequest(url: config.url.appendingPathComponent("fixture/" + path))
        request.httpMethod = "POST"; request.httpBody = body
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(config.token, forHTTPHeaderField: "X-Synthetic-Wire")
        let (data, response) = try await URLSession.shared.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw LiteAccountFailure.unavailable }
        return data
    }
    func send(_ original: URLRequest, installation: String) async throws -> (Data, HTTPURLResponse) {
        guard installation == owner, original.url?.host == (research ? "research-wire.invalid" : "native-wire.invalid"),
              original.url?.path.hasPrefix("/api/v1/lite/") == true else { throw LiteAccountFailure.invalid }
        var request = original
        request.url = config.url.appendingPathComponent(String(original.url!.path.dropFirst()))
        request.setValue(config.token, forHTTPHeaderField: "X-Synthetic-Wire")
        request.setValue(owner, forHTTPHeaderField: "X-Synthetic-Installation")
        request.setValue(research ? "research" : "native", forHTTPHeaderField: "X-Synthetic-Service")
        let throughGateway = timeoutNextRun && original.url?.path == "/api/v1/lite/service/run"
        if throughGateway {
            timeoutNextRun = false
            request.setValue("1", forHTTPHeaderField: "X-Synthetic-Run-Timeout")
        }
        let (data, response) = try await URLSession.shared.data(for: request)
        let http = try XCTUnwrap(response as? HTTPURLResponse)
        if throughGateway { gatewayResponse = http.statusCode }
        if original.url?.lastPathComponent == "wounds",
           let raw = original.httpBody, let body = try? JSONSerialization.jsonObject(with: raw) as? [String:Any],
           body["action"] as? String == "status", let barrier = woundStatusBarrier {
            woundStatusBarrier = nil
            await barrier.arrive()
        }
        if dropPurchaseConfirmation && original.url?.path == "/api/v1/lite/purchase/confirm" && http.statusCode == 200 {
            dropPurchaseConfirmation = false
            throw URLError(.networkConnectionLost)
        }
        if dropRun && original.url?.lastPathComponent == "run" {
            dropRun = false; throw URLError(.networkConnectionLost)
        }
        if dropCapture && original.url?.path == "/api/v1/lite/research/capture" && http.statusCode == 200 {
            dropCapture = false; throw URLError(.networkConnectionLost)
        }
        if dropRevision && original.url?.path == "/api/v1/lite/annotation/revision" && http.statusCode == 200 {
            dropRevision = false; throw URLError(.networkConnectionLost)
        }
        if dropRejoin && original.url?.path == "/api/v1/lite/research/rejoin" && http.statusCode == 200 {
            dropRejoin = false; throw URLError(.networkConnectionLost)
        }
        if dropDeletion && original.url?.path == "/api/v1/lite/account/deletion/request" && http.statusCode == 202 {
            dropDeletion = false; throw URLError(.networkConnectionLost)
        }
        // Only the QA transport maps HTTPS origin to loopback; production origin
        // checks and all request/response parsing remain unchanged.
        return (data, try XCTUnwrap(HTTPURLResponse(url: original.url!, statusCode: http.statusCode,
            httpVersion: nil, headerFields: http.allHeaderFields as? [String: String])))
    }
}

// Only the device proof is synthetic. The real Swift privacy transport builds
// and parses its requests/receipts; the loopback middleware supplies the normal
// backend verifier with an independent synthetic signing key, as above.
private actor WireIdentityMemory: LiteAttestPersistence {
    var bytes: Data?
    init(_ bytes: Data) { self.bytes = bytes }
    func load() -> Data? { bytes }
    func save(_ value: Data) { bytes = value }
    func remove() { bytes = nil }
}
private struct WireProofDevice: LiteAttestDevice {
    func supported() async -> Bool { true }
    func generateKey() async throws -> String { throw LiteAttestFailure.unsupported }
    func attest(key: String, hash: Data) async throws -> Data { throw LiteAttestFailure.unsupported }
    func assertion(key: String, hash: Data) async throws -> Data { hash }
}
private struct WirePrivacyHTTP: LiteAttestTransport {
    let wire: NativeWire, owner: String, clock: WireClock
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        if request.url?.path == "/api/v1/lite/attest/challenge" {
            let body = try JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String:String]
            guard request.httpMethod == "POST", Set(body?.keys.map {$0} ?? []) == ["key_id","purpose"],
                  ["assert","withdraw"].contains(body?["purpose"] ?? "") else { throw LiteAttestFailure.invalidRequest }
            let data = try JSONSerialization.data(withJSONObject:[
                "challenge_id":UUID().uuidString.replacingOccurrences(of:"-",with:"").lowercased(),
                "challenge":Data(repeating:9,count:32).base64EncodedString(),
                "expires_at":Int(clock.date().timeIntervalSince1970)+120,"audience":"wire-privacy"])
            return (data,HTTPURLResponse(url:request.url!,statusCode:200,httpVersion:nil,headerFields:nil)!)
        }
        return try await wire.send(request,installation:owner)
    }
}
private struct PrivacyReadback: Decodable, Equatable {
    let current: String, generation: Int, audit_sha256: String?
    struct Epoch: Decodable, Equatable {
        let epoch: String, withdrawn: Bool
        struct Object: Decodable, Equatable { let kind, state, sha256: String; let bytes: Int }
        let objects: [Object]
    }
    let epochs: [Epoch]
}

@MainActor private final class WireApple: LiteAppleIdentityProvider {
    let config: WireConfig
    let expectedUser: String
    var signIns = 0
    init(_ config: WireConfig, expectedUser: String = "apple-human-1") {
        self.config = config
        self.expectedUser = expectedUser
    }
    func signIn(_ challenge: LiteAccountChallenge) async throws -> LiteAppleIdentity {
        signIns += 1
        struct Body: Encodable { let challenge: LiteAccountChallenge }
        return try JSONDecoder().decode(LiteAppleIdentity.self,
            from: await NativeWire.control(config, "identity", JSONEncoder().encode(Body(challenge: challenge))))
    }
    func authorized(user: String) async throws -> Bool { user == expectedUser }
}

@MainActor private final class WireStoreKit: LitePurchaseProvider {
    let config: WireConfig
    var buys = 0, finishes = 0, restores = 0
    var current: LitePurchaseEvent?
    let quote = LiteMonthlyOffer(name: "Synthetic Plus", displayPrice: "$1.99", price: 1.99,
                                currency: "USD", storefront: "143441")
    init(_ config: WireConfig) { self.config = config }
    func monthlyOffer() async throws -> LiteMonthlyOffer { quote }
    func knownPurchases() async throws -> [LitePurchaseEvent] { current.map { [$0] } ?? [] }
    func purchase(offer: LiteMonthlyOffer, token: UUID, checkAccount: @MainActor () throws -> Void) async throws -> LitePurchaseOutcome {
        try checkAccount()
        buys += 1
        let data = try await NativeWire.control(config, "purchase",
            JSONEncoder().encode(["token":token.uuidString.lowercased()]))
        let event = try JSONDecoder().decode(LitePurchaseEvent.self, from: data)
        current = event; return .completed(event)
    }
    func restore() async throws -> [LitePurchaseEvent] { restores += 1; return current.map { [$0] } ?? [] }
    func unfinished() async throws -> [LitePurchaseEvent] { [] }
    func updates() -> AsyncStream<LitePurchaseUpdate> { AsyncStream { $0.finish() } }
    func finish(_ event: LitePurchaseEvent) async throws { finishes += 1 }
}

@MainActor final class LiteNativeWireTests: XCTestCase {
    private func config() throws -> WireConfig {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "native-wire", withExtension: "json"))
        return try JSONDecoder().decode(WireConfig.self, from: Data(contentsOf: url))
    }
    private func session(_ wire: NativeWire, _ apple: WireApple, _ kit: WireStoreKit,
                         _ directory: URL, _ time: Int,
                         clock: (@Sendable () -> Date)? = nil) throws -> LiteNativeSession {
        try LiteNativeSession(origin: URL(string: "https://native-wire.invalid")!, transport: wire,
            identityProvider: apple, purchaseProvider: kit,
            journal: LiteServiceFileJournal(directory: directory.appendingPathComponent("journal")),
            captures: LiteCaptureDraftStore(directory: directory.appendingPathComponent("captures")),
            register: { await wire.installation() }, now: clock ?? { Date(timeIntervalSince1970: Double(time)) })
    }
    private func finish(_ config: WireConfig, _ name: String) async throws -> WireSnapshot {
        let final = try JSONDecoder().decode(WireSnapshot.self, from: await NativeWire.control(config, "finish",
            JSONEncoder().encode(["name":name])))
        // These scenarios use an active account or explicitly renew it before reading the balance.
        // Check the actual server trace, including denied reads and multi-installation tests.
        for (index, route) in final.routes.enumerated() where route.path == "/api/v1/lite/service/balance" {
            guard index > 0 else {
                XCTFail("Balance without account check in " + name)
                continue
            }
            let admission = final.routes[index - 1]
            XCTAssertEqual(admission.path, "/api/v1/lite/account/status", name)
            XCTAssertEqual(admission.status, 200, name)
            XCTAssertEqual(admission.installation_sha256.count, 64, name)
            XCTAssertEqual(admission.installation_sha256, route.installation_sha256, name)
        }
        return final
    }
    func testDeletionLostAcceptanceResumesSameIntentAndPreservesLocalRecords() async throws {
        let cfg = try config()
        let seed = try JSONDecoder().decode(WireSeed.self,from:await NativeWire.control(cfg,"reset"))
        let peerSeed = try JSONDecoder().decode(WireSeed.self,from:await NativeWire.control(cfg,"second-installation"))
        let clock = WireClock(seed.now), image = try XCTUnwrap(Data(base64Encoded:seed.jpeg))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let wire = NativeWire(cfg,owner:seed.owner), peerWire = NativeWire(cfg,owner:peerSeed.owner)
        let apple = WireApple(cfg), peerApple = WireApple(cfg), kit = WireStoreKit(cfg)
        let native = try session(wire,apple,kit,root.appendingPathComponent("first"),seed.now,clock:{clock.date()})
        let peer = try session(peerWire,peerApple,WireStoreKit(cfg),root.appendingPathComponent("peer"),seed.now,clock:{clock.date()})
        await native.identity.signIn(); await peer.identity.signIn()
        let id = UUID()
        let result = try await native.recognizeSaved(recordID:id.uuidString,jpeg:image)
        XCTAssertEqual(result.note,"confirmed")
        let store = LiteStore(fileURL:root.appendingPathComponent("index.json"),now:{clock.date()})
        defer {
            for row in store.records {
                store.images.delete(row.imageName)
                if let name = row.depthName { store.images.delete(name) }
            }
            try? FileManager.default.removeItem(at:root)
        }
        var depth = DepthCapture(map:Array(repeating:0.3,count:64),width:8,height:8,
            fx:50,fy:50,cx:32,cy:32,refWidth:64,refHeight:64,accuracy:"absolute",filtered:false,
            rgbWidth:64,rgbHeight:64,sourceExifOrientation:1)
        depth.captureProvenance = .init(id:id,observedAt:clock.date())
        let row = LiteRecord(id:id.uuidString,dateISO:"2026-11-13T01:00:00Z",surfaceCm2:4,projectedCm2:4,
            quality:"synthetic",imageName:try XCTUnwrap(store.images.save(jpeg:image)),source:"manual",
            polysJson:"[[[5,5],[5,50],[50,50]]]",depthName:try XCTUnwrap(store.saveDepth(depth,matchingJPEG:image)),
            manuallyConfirmed:true)
        let saved = try XCTUnwrap(store.saveMeasurement(row,selectedWoundID:"",
            enteredLocation:.init(side:"right",site:"heel"),queueResearchSync:false),store.storageError ?? "not saved")
        let index = try Data(contentsOf:root.appendingPathComponent("index.json"))
        let beforeDepth = try XCTUnwrap(store.loadDepth(try XCTUnwrap(saved.depthName),matchingImage:saved.imageName))
        var researchPaused = false
        let deletion = native.deletion(pauseResearch:{researchPaused=true})
        await wire.loseDeletionResponse()
        await deletion.requestConfirmed()
        XCTAssertTrue(researchPaused)
        let checkpoint = try XCTUnwrap(deletion.record)
        XCTAssertNil(checkpoint.receipt) // The server accepted; this client has no receipt yet.
        XCTAssertTrue(checkpoint.researchWithdrawalConfirmed == true)
        func readback(_ operation:String) async throws -> DeletionReadback {
            try JSONDecoder().decode(DeletionReadback.self,from:await NativeWire.control(cfg,"deletion-readback",
                JSONEncoder().encode(["operation":operation])))
        }
        let accepted = try await readback(checkpoint.operation)
        XCTAssertEqual(accepted.phase,"closing"); XCTAssertEqual(accepted.grant_total,2)
        XCTAssertTrue(accepted.research_requested); XCTAssertEqual(accepted.apple_revoke_calls,0)
        let beforeRestart = try JSONDecoder().decode(WireSnapshot.self,from:await NativeWire.control(cfg,"snapshot"))
        _ = try await NativeWire.control(cfg,"restart")
        let reopened = try session(wire,apple,kit,root.appendingPathComponent("first"),seed.now,clock:{clock.date()})
        let resumed = reopened.deletion(pauseResearch:{researchPaused=true})
        await resumed.reload()
        XCTAssertEqual(resumed.record,checkpoint)
        let afterReload = try JSONDecoder().decode(WireSnapshot.self,from:await NativeWire.control(cfg,"snapshot"))
        XCTAssertEqual(beforeRestart.routes.count,afterReload.routes.count) // Reload is not a new deletion.
        await resumed.retry()
        let receipt = try XCTUnwrap(resumed.record?.receipt,resumed.message)
        XCTAssertEqual(resumed.record?.operation,checkpoint.operation)
        XCTAssertEqual(receipt.inventory_sha256,accepted.inventory_sha256)
        XCTAssertEqual(receipt.requested_at,accepted.requested_at)
        XCTAssertEqual(receipt.research_withdrawal,"requested")
        XCTAssertFalse(receipt.account_deleted); XCTAssertFalse(receipt.subscription_cancelled)
        XCTAssertTrue(receipt.local_records_preserved)
        let afterRetry = try await readback(checkpoint.operation)
        XCTAssertEqual(afterRetry,accepted) // No new plan, grant revocation, data or audit on replay.

        let firstAllowed = await reopened.identity.canUseService()
        let peerAllowed = await peer.identity.canUseService()
        XCTAssertFalse(firstAllowed); XCTAssertFalse(peerAllowed)
        let blocked = try await peer.recognizeSaved(recordID:UUID().uuidString,jpeg:image)
        XCTAssertEqual(blocked.note,"unavailable")
        let wrongOperation = String(repeating:"f",count:32)
        do {
            _ = try await reopened.deletionService.status(operation:wrongOperation,installation:seed.owner)
            XCTFail("unrelated deletion operation accepted")
        } catch LiteDeletionFailure.identity {} // Backend must not substitute the actual request.
        let unchanged = try await readback(checkpoint.operation)
        XCTAssertEqual(unchanged,accepted)

        // Only an explicit trusted test worker advances fake Apple revocations;
        // ordinary HTTP intake and polling must not dispatch this work.
        struct Worker: Encodable { let operation:String,limit:Int }
        let body = try JSONEncoder().encode(Worker(operation:checkpoint.operation,limit:1))
        let half = try JSONDecoder().decode(DeletionReadback.self,from:await NativeWire.control(cfg,"deletion-worker",body))
        XCTAssertEqual(half.revoked,1); XCTAssertEqual(half.apple_revoke_calls,1)
        await resumed.retry()
        XCTAssertEqual(resumed.record?.receipt?.apple_revocation,"in_progress")
        _ = try await NativeWire.control(cfg,"deletion-worker",body)
        await resumed.retry()
        let progress = try XCTUnwrap(resumed.record?.receipt)
        XCTAssertEqual(progress.apple_revocation,"confirmed")
        XCTAssertFalse(progress.account_deleted); XCTAssertFalse(progress.subscription_cancelled)
        XCTAssertEqual(progress.data_disposition,"pending")
        XCTAssertEqual(progress.disposition?.service_state,"not_started")
        XCTAssertEqual(progress.disposition?.grant_key_state,"not_started")
        XCTAssertTrue(resumed.message.contains("尚未完成刪除"))
        let completed = try await readback(checkpoint.operation)
        XCTAssertEqual(completed.revoked,2); XCTAssertEqual(completed.apple_revoke_calls,2)
        XCTAssertEqual(completed.service_store_sha256,accepted.service_store_sha256)
        await resumed.retry()
        XCTAssertEqual(resumed.record?.receipt,progress)
        let duplicate = try JSONDecoder().decode(DeletionReadback.self,from:await NativeWire.control(cfg,"deletion-worker",body))
        XCTAssertEqual(duplicate,completed)
        XCTAssertEqual(try Data(contentsOf:root.appendingPathComponent("index.json")),index)
        XCTAssertEqual(store.records.first?.id,saved.id)
        XCTAssertEqual(store.records.first?.woundID,saved.woundID)
        XCTAssertEqual(store.records.first?.polysJson,saved.polysJson)
        XCTAssertEqual(store.images.rawBytes(saved.imageName),image)
        XCTAssertEqual(store.loadDepth(try XCTUnwrap(saved.depthName),matchingImage:saved.imageName)?.map.map(\.bitPattern),
                       beforeDepth.map.map(\.bitPattern))
        XCTAssertEqual(apple.signIns,1); XCTAssertEqual(peerApple.signIns,1)
        let final = try await finish(cfg,"deletion-lost-acceptance")
        XCTAssertEqual(final.model_calls,1); XCTAssertEqual(final.used,1); XCTAssertEqual(final.attempts,1)
        XCTAssertEqual(final.registered_installations,2)
        XCTAssertEqual(final.routes.filter {$0.path.hasSuffix("account/deletion/request")}.map(\.status),[202,202])
        XCTAssertEqual(final.routes.filter {$0.path.hasSuffix("service/run")}.count,1)
        XCTAssertTrue(final.image_unchanged); XCTAssertTrue(final.research_unchanged)
    }
    func testResearchWithdrawalRejoinKeepsOldEpochClosedAndPersonalServiceAvailable() async throws {
        let cfg = try config()
        let seed = try JSONDecoder().decode(WireSeed.self,from:await NativeWire.control(cfg,"reset-research"))
        let owner = try XCTUnwrap(seed.research_owner), clock = WireClock(seed.now)
        let wire = NativeWire(cfg,owner:seed.owner), research = NativeWire(cfg,owner:owner,research:true)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let native = try session(wire,WireApple(cfg),WireStoreKit(cfg),directory,seed.now,clock:{clock.date()})
        await native.identity.signIn()
        let origin = "https://research-wire.invalid"
        let identity = LiteAttestClient.Identity(origin:origin,audience:"wire-privacy",
            key:Data(repeating:7,count:32).base64EncodedString(),phase:"registered",installation:owner)
        let memory = WireIdentityMemory(try JSONEncoder().encode(identity))
        let client = try LiteAttestClient(origin:URL(string:origin)!,audience:"wire-privacy",device:WireProofDevice(),
            persistence:memory,transport:WirePrivacyHTTP(wire:research,owner:owner,clock:clock),now:{clock.date()})
        let privacy = LiteSignedCloudTransport(client:client,consent:{false})
        let journal = LiteWithdrawalJournal(url:directory.appendingPathComponent("withdrawal/request.json"))
        var consent = true
        func withdrawal() -> LiteWithdrawalModel {
            LiteWithdrawalModel(journal:journal,accountPaused:{_ in false},stopUploads:{consent=false},
                owner:{_ in try await privacy.withdrawalOwner()},
                send:{try await privacy.withdraw(server:$0,owner:$1)},
                sendScoped:{try await privacy.withdraw(server:$0,owner:$1,epoch:$2)})
        }
        let delivery = LiteResearchCaptureDelivery(source:wire,currentAccount:{try await native.identity.activeServiceContext()},
            researchOwner:{_ in
                let value = try await privacy.withdrawalOwner()
                return try XCTUnwrap(value)
            },
            permits:{$0.permits(server:origin,consent:consent,journal:journal)},
            researchTransport:{_,allowed in LiteSignedCloudTransport(client:client,consent:allowed)})
        let image = try XCTUnwrap(Data(base64Encoded:seed.jpeg))
        let store = LiteStore(fileURL:directory.appendingPathComponent("index.json"),now:{clock.date()})
        defer {
            for row in store.records {
                store.images.delete(row.imageName)
                if let name = row.depthName { store.images.delete(name) }
            }
            try? FileManager.default.removeItem(at:directory)
        }
        func save(_ id:UUID,recognized:LiteServiceRecord? = nil) async throws -> LiteRecord {
            let scope = try XCTUnwrap(LiteCaptureResearchScope.capture(server:origin,consent:consent,journal:journal))
            let pinned = await delivery.pin(scope)
            let pin = try XCTUnwrap(pinned)
            var depth = DepthCapture(map:Array(repeating:0.3,count:64),width:8,height:8,
                fx:50,fy:50,cx:32,cy:32,refWidth:64,refHeight:64,accuracy:"absolute",filtered:false,
                rgbWidth:64,rgbHeight:64,sourceExifOrientation:1)
            depth.captureProvenance = .init(id:id,observedAt:clock.date())
            let capture = LitePendingResearchCapture(pin:pin,captureID:id.uuidString.lowercased(),
                imageHash:LiteServiceBytes.hash(image),operation:recognized?.operation,
                resultHash:recognized?.reply?.receipt?.result_sha256,width:64,height:64)
            let row = LiteRecord(id:id.uuidString,dateISO:"2026-11-13T01:00:00Z",surfaceCm2:4,projectedCm2:4,
                quality:"synthetic",imageName:try XCTUnwrap(store.images.save(jpeg:image)),source:"manual",
                polysJson:"[[[5,5],[5,50],[50,50]]]",depthName:try XCTUnwrap(store.saveDepth(depth,matchingJPEG:image)),
                researchCapture:capture,manuallyConfirmed:true)
            return try XCTUnwrap(store.saveMeasurement(row,selectedWoundID:store.wounds.first?.id ?? "",
                enteredLocation:.init(side:"right",site:"heel"),queueResearchSync:true),store.storageError ?? "not saved")
        }
        func state(_ epochs:[String]) async throws -> PrivacyReadback {
            try JSONDecoder().decode(PrivacyReadback.self,from:await NativeWire.control(cfg,"research-privacy",
                JSONEncoder().encode(["epochs":epochs])))
        }
        let firstID = UUID()
        let result = try await native.recognizeSaved(recordID:firstID.uuidString,jpeg:image)
        XCTAssertEqual(result.note,"confirmed")
        let old = try await save(firstID,recognized:result)
        await delivery.resume(old.id,store:store)
        let oldBinding = try XCTUnwrap(store.records.first?.cloudSync?.binding)
        let originalIndex = try Data(contentsOf:directory.appendingPathComponent("index.json"))
        let originalDepth = try XCTUnwrap(store.loadDepth(try XCTUnwrap(old.depthName),matchingImage:old.imageName))
        let model = withdrawal()
        await model.request(server:origin)
        XCTAssertTrue(model.finished,model.message ?? "withdrawal not complete")
        XCTAssertFalse(consent); XCTAssertTrue(journal.blocksUploads)
        let sealed = try await state(["legacy"])
        XCTAssertTrue(sealed.epochs[0].withdrawn)
        XCTAssertFalse(sealed.epochs[0].objects.isEmpty)
        XCTAssertTrue(sealed.epochs[0].objects.allSatisfy {$0.state=="sealed" && $0.bytes==0})
        XCTAssertEqual(try Data(contentsOf:directory.appendingPathComponent("index.json")),originalIndex)
        let offlineID = UUID().uuidString
        let serviceOnly = try await native.recognizeSaved(recordID:offlineID,jpeg:image)
        XCTAssertEqual(serviceOnly.note,"confirmed")
        XCTAssertNil(try LiteCaptureResearchScope.capture(server:origin,consent:consent,journal:journal))
        let balance = try await native.personalBalance(); XCTAssertEqual(balance.used,2)
        await research.loseRejoinResponse()
        let uncertain = await model.reconsentCompletedWithdrawal(server:origin,sendRenewal:privacy.rejoin)
        XCTAssertFalse(uncertain); XCTAssertTrue(journal.blocksUploads); XCTAssertFalse(consent)
        let intent = try journal.prepareRenewal(try XCTUnwrap(model.record))
        let remote = try await state(["legacy",intent.request.new_epoch])
        XCTAssertEqual(remote.current,intent.request.new_epoch)
        let reopened = withdrawal()
        let confirmed = await reopened.reconsentCompletedWithdrawal(server:origin,sendRenewal:privacy.rejoin)
        XCTAssertTrue(confirmed,reopened.message ?? "rejoin not confirmed")
        XCTAssertTrue(reopened.renewed); XCTAssertFalse(journal.blocksUploads)
        let restoredState = try await state(["legacy",intent.request.new_epoch])
        XCTAssertEqual(restoredState,remote)
        consent = true // The test's explicit renewed-consent action, never a purchase callback.
        XCTAssertFalse(journal.permits(oldBinding))
        let beforeOldRetry = try JSONDecoder().decode(WireSnapshot.self,from:await NativeWire.control(cfg,"snapshot"))
        await delivery.resume(old.id,store:store,explicit:true)
        await store.syncRevision(recordID:old.id,consent:{consent},bindingAllowed:journal.permits,
            send:{_,_ in XCTFail("old epoch must not dispatch")})
        let afterOldRetry = try JSONDecoder().decode(WireSnapshot.self,from:await NativeWire.control(cfg,"snapshot"))
        XCTAssertEqual(afterOldRetry.routes.count,beforeOldRetry.routes.count)
        let fresh = try await save(UUID()) // A new manual capture; no third inference or quota debit.
        await delivery.resume(fresh.id,store:store)
        let newBinding = try XCTUnwrap(store.records.first(where:{$0.id==fresh.id})?.cloudSync?.binding)
        XCTAssertEqual(newBinding.researchEpoch,intent.request.new_epoch)
        XCTAssertTrue(journal.permits(newBinding))
        let beforeLateDelete = try await state(["legacy",intent.request.new_epoch])
        XCTAssertTrue(beforeLateDelete.epochs[1].objects.contains {$0.kind=="rgbd" && $0.bytes>0})
        // A request already in flight can bypass the local journal fence. The
        // server must reject its retired epoch without touching the new one.
        let pending = try XCTUnwrap(store.records.first(where:{$0.id==old.id})?.cloudSync?.pending)
        let backend = BackendClient(baseUrl:origin,liteTransport:LiteSignedCloudTransport(client:client,consent:{true}))
        do {
            try await backend.liteRevision(bindingAnonID:oldBinding.anonID,imageID:oldBinding.imageID,
                revision:pending.revision,payloadJSON:pending.payloadJSON,digest:pending.digest,
                researchEpoch:oldBinding.researchEpoch)
            XCTFail("retired epoch revision accepted")
        } catch { /* HTTP status and unchanged storage are checked below. */ }
        let afterLateRevision = try await state(["legacy",intent.request.new_epoch])
        XCTAssertEqual(afterLateRevision,beforeLateDelete)
        let repeated = try await privacy.withdraw(server:origin,owner:owner)
        XCTAssertEqual(repeated,.liveMediaRemoved)
        let afterLateDelete = try await state(["legacy",intent.request.new_epoch])
        XCTAssertEqual(afterLateDelete,beforeLateDelete)
        XCTAssertEqual(store.images.rawBytes(old.imageName),image)
        XCTAssertEqual(store.loadDepth(try XCTUnwrap(old.depthName),matchingImage:old.imageName)?.map.map(\.bitPattern),
            originalDepth.map.map(\.bitPattern))
        XCTAssertEqual(store.records.first(where:{$0.id==old.id})?.polysJson,old.polysJson)
        let final = try await finish(cfg,"research-withdraw-rejoin")
        XCTAssertEqual(final.model_calls,2); XCTAssertEqual(final.used,2); XCTAssertEqual(final.attempts,2)
        XCTAssertEqual(final.routes.filter {$0.path.hasSuffix("research/rejoin")}.count,2)
        XCTAssertEqual(final.routes.filter {$0.path.hasSuffix("research/capture")}.count,2)
        XCTAssertEqual(final.routes.filter {$0.path.contains("/data/")}.count,2)
        XCTAssertEqual(final.routes.filter {$0.path.hasSuffix("annotation/revision")}.map(\.status),[409])
        XCTAssertTrue(final.research_unchanged)
        let finalOwner = try await privacy.withdrawalOwner()
        XCTAssertEqual(finalOwner,owner)
    }
    func testResearchRGBDLostRepliesPreserveMediaAndTwoRevisionOrder() async throws {
        let cfg = try config()
        let seed = try JSONDecoder().decode(WireSeed.self, from: await NativeWire.control(cfg,"reset-research"))
        let owner = try XCTUnwrap(seed.research_owner), clock = WireClock(seed.now)
        XCTAssertNotEqual(owner,seed.owner)
        let wire = NativeWire(cfg,owner:seed.owner), research = NativeWire(cfg,owner:owner,research:true)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let native = try session(wire,WireApple(cfg),WireStoreKit(cfg),directory,seed.now,clock:{clock.date()})
        await native.identity.signIn()
        let image = try XCTUnwrap(Data(base64Encoded:seed.jpeg)), recordID = UUID().uuidString
        let recognized = try await native.recognizeSaved(recordID:recordID,jpeg:image)
        XCTAssertEqual(recognized.note,"confirmed",recognized.message)
        let result = try XCTUnwrap(recognized.reply?.result)
        let context = try await native.identity.activeServiceContext()
        let delivery = LiteResearchCaptureDelivery(source:wire,
            currentAccount:{try await native.identity.activeServiceContext()},
            researchOwner:{_ in owner}, permits:{_ in true}, researchTransport:{_,_ in research})
        let pinValue = await delivery.pin(.init(origin:"https://research-wire.invalid",epoch:nil))
        let pin = try XCTUnwrap(pinValue)
        XCTAssertEqual(pin.account,context)
        var depth = DepthCapture(map:(0..<64).map {0.3 + Float($0)*0.0001},width:8,height:8,
            fx:50,fy:50,cx:32,cy:32,refWidth:64,refHeight:64,
            accuracy:"absolute",filtered:false,rgbWidth:64,rgbHeight:64,sourceExifOrientation:1)
        depth.captureProvenance = .init(id:UUID(),observedAt:clock.date())
        let packet = try LiteRawDepthPacket.make(depth:depth,jpeg:image)
        let store = LiteStore(fileURL:directory.appendingPathComponent("index.json"),now:{clock.date()})
        let job = LitePendingResearchCapture(pin:pin,captureID:depth.captureProvenance!.id.uuidString.lowercased(),
            imageHash:LiteServiceBytes.hash(image),operation:recognized.operation,
            resultHash:recognized.reply?.receipt?.result_sha256,width:64,height:64)
        let row = LiteRecord(id:recordID,dateISO:"2026-11-13T01:00:00Z",surfaceCm2:4,projectedCm2:4,
            quality:"synthetic",imageName:try XCTUnwrap(store.images.save(jpeg:image)),source:"manual",
            polysJson:"[[[5,5],[5,50],[50,50]]]",depthName:try XCTUnwrap(store.saveDepth(depth,matchingJPEG:image)),
            researchCapture:job,manuallyConfirmed:true)
        defer {
            store.images.delete(row.imageName)
            if let name = row.depthName { store.images.delete(name) }
            try? FileManager.default.removeItem(at:directory)
        }
        let saved = try XCTUnwrap(store.saveMeasurement(row,selectedWoundID:"",
            enteredLocation:.init(side:"right",site:"heel"),queueResearchSync:true))
        let frozen = try XCTUnwrap(saved.researchCapture?.firstRevision)
        await research.loseCaptureResponse()
        await delivery.resume(recordID,store:store)
        XCTAssertNil(store.records.first?.cloudSync)
        XCTAssertNotNil(store.records.first?.researchCapture?.encryptedTicket)
        func readback() async throws -> ResearchReadback {
            try JSONDecoder().decode(ResearchReadback.self,from:await NativeWire.control(cfg,"research-readback"))
        }
        let uploaded = try await readback()
        XCTAssertEqual(uploaded.rgb_sha256,LiteServiceBytes.hash(image))
        XCTAssertEqual(uploaded.depth_sha256,LiteServiceBytes.hash(packet.rawDepth))
        XCTAssertEqual(uploaded.bundle_sha256,packet.bundleDigest)
        XCTAssertEqual(uploaded.ai_polygons,result.wound_polygons)
        XCTAssertEqual(uploaded.labels.count,0)
        var edit = try XCTUnwrap(store.records.first)
        edit.surfaceCm2 = 5; edit.polysJson = "[[[5,5],[6,45],[50,49]]]"
        XCTAssertTrue(store.update(edit))
        _ = try await NativeWire.control(cfg,"advance",JSONEncoder().encode(["seconds":65]))
        clock.advance(65)
        let reopened = LiteStore(fileURL:directory.appendingPathComponent("index.json"),now:{clock.date()})
        await delivery.resume(recordID,store:reopened)
        let sync = try XCTUnwrap(reopened.records.first?.cloudSync,
            reopened.records.first?.researchCapture?.notice ?? "no research receipt")
        XCTAssertEqual(sync.pending?.payloadJSON,frozen)
        XCTAssertEqual(sync.binding.imageID,uploaded.image_id)
        XCTAssertEqual(sync.binding.storageReceipt?.rawDepthReceipt?.depth_sha256,uploaded.depth_sha256)
        let client = BackendClient(baseUrl:pin.scope.origin,liteTransport:research)
        func send(_ binding:LiteCloudBinding,_ pending:LitePendingRevision) async throws {
            try await client.liteRevision(bindingAnonID:binding.anonID,imageID:binding.imageID,
                revision:pending.revision,payloadJSON:pending.payloadJSON,digest:pending.digest,
                researchEpoch:binding.researchEpoch)
        }
        await research.loseRevisionResponse()
        await reopened.syncRevision(recordID:recordID,consent:{true},bindingAllowed:{_ in true},send:send)
        XCTAssertEqual(reopened.records.first?.cloudSync?.pending?.revision,1)
        let first = try await readback(); XCTAssertEqual(first.labels.map(\.revision),[1])
        let restarted = LiteStore(fileURL:directory.appendingPathComponent("index.json"),now:{clock.date()})
        await restarted.syncRevision(recordID:recordID,consent:{true},bindingAllowed:{_ in true},send:send)
        XCTAssertEqual(restarted.records.first?.cloudSync?.acknowledgedRevision,2)
        XCTAssertNil(restarted.records.first?.cloudSync?.pending)
        let finalMedia = try await readback()
        XCTAssertEqual(finalMedia.labels.map(\.revision),[1,2])
        XCTAssertEqual(finalMedia.labels.map(\.surface_cm2),[4,5])
        XCTAssertEqual(finalMedia.labels.map(\.polygons),[[[[5,5],[5,50],[50,50]]],[[[5,5],[6,45],[50,49]]]])
        XCTAssertEqual(finalMedia.index_rows,1); XCTAssertEqual(finalMedia.media_generation,uploaded.media_generation)
        XCTAssertEqual(finalMedia.bundle_sha256,uploaded.bundle_sha256)
        XCTAssertEqual(finalMedia.metadata_sha256,uploaded.metadata_sha256)
        XCTAssertEqual(finalMedia.ai_polygons,result.wound_polygons)
        let before = try JSONDecoder().decode(WireSnapshot.self,from:await NativeWire.control(cfg,"snapshot"))
        await restarted.syncRevision(recordID:recordID,consent:{true},bindingAllowed:{_ in true},send:send)
        XCTAssertEqual(restarted.images.rawBytes(row.imageName),image)
        XCTAssertEqual(restarted.loadDepth(try XCTUnwrap(row.depthName),matchingImage:row.imageName)?.map.map(\.bitPattern),depth.map.map(\.bitPattern))
        let final = try await finish(cfg,"research-media-revisions")
        XCTAssertEqual(final.routes.count,before.routes.count)
        XCTAssertEqual(final.model_calls,1); XCTAssertEqual(final.used,1); XCTAssertEqual(final.attempts,1)
        XCTAssertEqual(final.routes.filter {$0.path.hasSuffix("service/research-source")}.count,1)
        XCTAssertEqual(final.routes.filter {$0.path.hasSuffix("research/capture/status")}.count,2)
        XCTAssertEqual(final.routes.filter {$0.path.hasSuffix("research/capture")}.count,1)
        XCTAssertEqual(final.routes.filter {$0.path.hasSuffix("annotation/revision")}.count,3)
        XCTAssertEqual(final.routes.filter {$0.path.hasSuffix("annotation/revision")}.compactMap(\.revision),[1,1,2])
        XCTAssertTrue(final.research_unchanged); XCTAssertTrue(final.image_unchanged)
    }
    func testRenewalGraceExpiryAndProviderOutageKeepUsageAndSavedResult() async throws {
        let cfg = try config()
        let seed = try JSONDecoder().decode(WireSeed.self, from: await NativeWire.control(cfg,"reset"))
        let image = try XCTUnwrap(Data(base64Encoded:seed.jpeg))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let wire = NativeWire(cfg,owner:seed.owner), apple = WireApple(cfg), kit = WireStoreKit(cfg)
        let clock = WireClock(seed.now)
        let r = try session(wire,apple,kit,directory,seed.now,clock:{clock.date()})
        await r.identity.signIn()
        func id(_ n:Int)->String { String(format:"20000000-0000-0000-0000-%012x",n) }
        func phase(_ name:String) async throws {
            _ = try await NativeWire.control(cfg,"advance",JSONEncoder().encode(["seconds":31]))
            clock.advance(31)
            _ = try await NativeWire.control(cfg,"subscription-phase",JSONEncoder().encode(["phase":name]))
        }
        func snapshot() async throws -> WireSnapshot {
            try JSONDecoder().decode(WireSnapshot.self,from:await NativeWire.control(cfg,"snapshot"))
        }
        for n in 1...2 {
            let result = try await r.recognizeSaved(recordID:id(n),jpeg:image)
            XCTAssertEqual(result.note,"confirmed",result.message)
        }
        await r.purchases.loadOffer(); await r.purchases.purchase(accepting:kit.quote)
        let third = try await r.recognizeSaved(recordID:id(3),jpeg:image)
        XCTAssertEqual(third.note,"confirmed",third.message)
        let original = try await r.service.stored(third.captureID)
        try await phase("renewed")
        let renewed = try await r.personalBalance()
        XCTAssertEqual(renewed.limit,10); XCTAssertEqual(renewed.used,3); XCTAssertEqual(renewed.remaining,7)
        try await phase("grace")
        let grace = try await r.personalBalance()
        XCTAssertEqual(grace.limit,10); XCTAssertEqual(grace.used,3)
        await wire.loseRunResponse()
        let lost = try await r.recognizeSaved(recordID:id(4),jpeg:image)
        XCTAssertEqual(lost.note,"unavailable"); XCTAssertEqual(lost.next,"status")
        try await phase("unavailable")
        let beforeRead = try await snapshot()
        let recoveredResult = try await r.recognizeSaved(recordID:id(4),jpeg:image)
        XCTAssertEqual(recoveredResult.note,"confirmed",recoveredResult.message)
        XCTAssertEqual(recoveredResult.operation,lost.operation)
        let afterRead = try await snapshot()
        XCTAssertEqual(afterRead.subscription_queries.count,beforeRead.subscription_queries.count)
        XCTAssertEqual(afterRead.model_calls,4); XCTAssertEqual(afterRead.used,4)
        XCTAssertEqual(afterRead.routes.filter{$0.path.hasSuffix("service/status")}.count,
                       beforeRead.routes.filter{$0.path.hasSuffix("service/status")}.count+1)
        do { _ = try await r.personalBalance(); XCTFail("provider outage became a free balance") }
        catch LiteAccountFailure.unavailable { }
        try await phase("missing-grace")
        do { _ = try await r.personalBalance(); XCTFail("missing renewal proof became a free balance") }
        catch LiteAccountFailure.unavailable { }
        try await phase("expired")
        let expired = try await r.personalBalance()
        XCTAssertEqual(expired.limit,2); XCTAssertEqual(expired.used,4); XCTAssertEqual(expired.remaining,0)
        let denied = try await r.recognizeSaved(recordID:id(5),jpeg:image)
        XCTAssertEqual(denied.note,"quota")
        try await phase("recovered")
        _ = try await NativeWire.control(cfg,"restart")
        await r.purchases.restore(); await r.purchases.restore()
        let restored = try await r.personalBalance()
        XCTAssertEqual(restored.limit,10); XCTAssertEqual(restored.used,4); XCTAssertEqual(restored.remaining,6)
        let fifth = try await r.recognizeSaved(recordID:id(6),jpeg:image)
        XCTAssertEqual(fifth.note,"confirmed",fifth.message)
        let finalBalance = try await r.personalBalance()
        XCTAssertEqual(finalBalance.used,5); XCTAssertEqual(finalBalance.remaining,5)
        let preserved = try await r.service.stored(third.captureID)
        XCTAssertEqual(preserved,original)
        let final = try await finish(cfg,"subscription-renewal-grace-expiry")
        XCTAssertEqual(final.model_calls,5); XCTAssertEqual(final.used,5); XCTAssertEqual(final.attempts,5)
        XCTAssertEqual(kit.buys,1); XCTAssertEqual(kit.restores,2); XCTAssertEqual(apple.signIns,1)
        XCTAssertEqual(Set(final.subscription_queries.map(\.original_sha256)).count,1)
        XCTAssertEqual(Set(final.subscription_queries.map(\.transaction_sha256)).count,3)
        XCTAssertTrue(final.subscription_queries.contains{$0.phase=="grace" && $0.status==4 && $0.renewal_present})
        XCTAssertTrue(final.subscription_queries.contains{$0.phase=="missing-grace" && !$0.renewal_present})
        XCTAssertTrue(final.research_unchanged); XCTAssertTrue(final.image_unchanged)
    }

    func testRealHTTPFreePlusRestoreAndWrongAccountDoNotMixQuota() async throws {
        let cfg = try config()
        let seed = try JSONDecoder().decode(WireSeed.self, from: await NativeWire.control(cfg, "reset"))
        let image = try XCTUnwrap(Data(base64Encoded: seed.jpeg)), originalHash = LiteServiceBytes.hash(image)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let wire = NativeWire(cfg, owner: seed.owner), apple = WireApple(cfg), kit = WireStoreKit(cfg)
        let r = try session(wire, apple, kit, directory, seed.now)
        await r.identity.signIn()
        let active = await r.identity.canUseService(); XCTAssertTrue(active, r.identity.message)
        let initial = try await r.personalBalance(); XCTAssertEqual(initial.limit, 2); XCTAssertEqual(initial.used, 0)
        for n in 1...2 {
            let result = try await r.recognizeSaved(recordID: String(format: "00000000-0000-0000-0000-%012x", n), jpeg: image)
            XCTAssertEqual(result.note, "confirmed", result.message)
        }
        let denied = try await r.recognizeSaved(recordID: String(format: "00000000-0000-0000-0000-%012x", 3), jpeg: image)
        XCTAssertEqual(denied.note, "quota")
        await r.purchases.loadOffer(); await r.purchases.purchase(accepting: kit.quote)
        let upgraded = try await r.personalBalance()
        XCTAssertEqual(upgraded.limit, 10, r.purchases.message); XCTAssertEqual(upgraded.used, 2)
        await r.purchases.restore(); await r.purchases.restore()
        let restored = try await r.personalBalance(); XCTAssertEqual(restored, upgraded)
        XCTAssertEqual(kit.buys, 1); XCTAssertEqual(kit.restores, 2)
        let saved = try await r.recognizeSaved(recordID: String(format: "00000000-0000-0000-0000-%012x", 4), jpeg: image)
        XCTAssertEqual(saved.note, "confirmed")
        let beforeWrongAccount = try JSONDecoder().decode(WireSnapshot.self,
            from: await NativeWire.control(cfg, "snapshot"))
        let e = try XCTUnwrap(kit.current)
        kit.current = LitePurchaseEvent(transaction: e.transaction, original: e.original,
            token: "99999999-9999-4999-8999-999999999999", product: e.product, environment: e.environment, signed: e.signed)
        await r.purchases.restore()
        let afterWrongAccount = try await r.personalBalance()
        XCTAssertEqual(afterWrongAccount.used, 3); XCTAssertEqual(afterWrongAccount.limit, 10)
        XCTAssertEqual(kit.buys, 1)
        await r.identity.signOut()
        let allowed = await r.identity.canUseService(); XCTAssertFalse(allowed)
        let local = try await r.service.stored(saved.captureID); XCTAssertEqual(local, saved)
        XCTAssertEqual(LiteServiceBytes.hash(image), originalHash)
        let final = try await finish(cfg, "free-plus-restore")
        XCTAssertEqual(final.model_calls, 3); XCTAssertEqual(final.used, 3); XCTAssertEqual(final.attempts, 3)
        XCTAssertEqual(final.routes.filter { $0.path.hasSuffix("purchase/confirm") }.count,
                       beforeWrongAccount.routes.filter { $0.path.hasSuffix("purchase/confirm") }.count)
        // Four reads each need one live check. The two local identity snapshots make no requests.
        XCTAssertEqual(final.routes.filter { $0.path.hasSuffix("service/balance") }.count, 4)
        XCTAssertEqual(final.routes.filter { $0.path.hasSuffix("account/status") }.count, 17)
        XCTAssertTrue(final.research_unchanged); XCTAssertTrue(final.image_unchanged)
    }

    func testFreshInstallationRestoresOriginalPurchaseAfterLostConfirmation() async throws {
        let cfg = try config()
        let first = try JSONDecoder().decode(WireSeed.self, from: await NativeWire.control(cfg, "reset-shared"))
        let image = try XCTUnwrap(Data(base64Encoded: first.jpeg))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let firstWire = NativeWire(cfg, owner: first.owner)
        let firstApple = WireApple(cfg), firstKit = WireStoreKit(cfg)
        let original = try session(firstWire, firstApple, firstKit, directory.appendingPathComponent("first"), first.now)

        func snapshot() async throws -> WireSnapshot {
            try JSONDecoder().decode(WireSnapshot.self, from: await NativeWire.control(cfg, "snapshot"))
        }
        await original.prepareForPurchase()
        let capture = try await original.recognizeSaved(recordID: UUID().uuidString, jpeg: image)
        XCTAssertEqual(capture.note, "confirmed", capture.message)
        await original.purchases.loadOffer()
        await original.purchases.purchase(accepting: firstKit.quote)
        let transaction = try XCTUnwrap(firstKit.current)
        let before = try await snapshot()
        let firstConfirm = try XCTUnwrap(before.routes.last { $0.path.hasSuffix("purchase/confirm") })
        XCTAssertEqual(firstConfirm.receipt_count, 1)
        let originalReceipt = try XCTUnwrap(firstConfirm.receipt_store_sha256)
        let woundID = UUID().uuidString
        _ = try await original.woundPermit(id: woundID, owner: nil)

        let second = try JSONDecoder().decode(WireSeed.self, from: await NativeWire.control(cfg, "second-installation"))
        XCTAssertNotEqual(second.owner, first.owner)
        let wire = NativeWire(cfg, owner: second.owner), apple = WireApple(cfg), kit = WireStoreKit(cfg)
        kit.current = transaction
        func secondSession() throws -> LiteNativeSession {
            try session(wire, apple, kit, directory.appendingPathComponent("second"), second.now)
        }
        let fresh = try secondSession()
        let localCopy = try await fresh.service.storedIfPresent(capture.captureID)
        XCTAssertNil(localCopy)
        await fresh.prepareForPurchase()
        let account = await fresh.identity.localPurchaseAccess()
        XCTAssertEqual(account?.token, transaction.token)
        await wire.losePurchaseConfirmation()
        await fresh.purchases.restore()
        XCTAssertEqual(kit.finishes, 0)
        let interrupted = try await snapshot()
        let lostConfirm = try XCTUnwrap(interrupted.routes.last { $0.path.hasSuffix("purchase/confirm") })
        XCTAssertNotEqual(lostConfirm.installation_sha256, firstConfirm.installation_sha256)
        XCTAssertEqual(lostConfirm.receipt_store_sha256, originalReceipt)
        let confirmedRequest = try XCTUnwrap(lostConfirm.confirm_sha256)
        XCTAssertEqual(interrupted.routes.filter { $0.path.hasSuffix("purchase/confirm") && $0.status == 200 }.count, 2)

        _ = try await NativeWire.control(cfg, "restart")
        let reopened = try secondSession()
        await reopened.purchases.restore()
        XCTAssertTrue(reopened.purchases.message.contains("關聯已確認"), reopened.purchases.message)
        await reopened.purchases.restore()
        XCTAssertEqual(kit.restores, 3)
        XCTAssertEqual(kit.buys, 0)
        XCTAssertEqual(kit.finishes, 1)
        XCTAssertEqual(firstKit.buys, 1)
        XCTAssertEqual(firstKit.finishes, 1)
        XCTAssertEqual(firstApple.signIns, 1)
        XCTAssertEqual(apple.signIns, 1)

        let secondCapture = try await reopened.recognizeSaved(recordID: UUID().uuidString, jpeg: image)
        XCTAssertEqual(secondCapture.note, "confirmed", secondCapture.message)
        for app in [original, reopened] {
            let balance = try await app.personalBalance()
            XCTAssertEqual(balance.limit, 10)
            XCTAssertEqual(balance.used, 2)
            XCTAssertEqual(balance.remaining, 8)
            let roster = try await app.woundList()
            XCTAssertEqual(roster?.limit, 5)
            XCTAssertEqual(roster?.active, [try LiteWoundRoster.wireID(woundID)])
        }
        let preserved = try await original.service.stored(capture.captureID)
        XCTAssertEqual(preserved, capture)
        let final = try await finish(cfg, "fresh-install-restore-lost-confirmation")
        XCTAssertEqual(final.registered_installations, 2)
        let confirmations = final.routes.filter { $0.path.hasSuffix("purchase/confirm") }
        XCTAssertEqual(confirmations.map(\.status), [200, 200, 200])
        XCTAssertEqual(confirmations.compactMap(\.receipt_count), [1, 1, 1])
        XCTAssertEqual(confirmations.compactMap(\.receipt_store_sha256), Array(repeating: originalReceipt, count: 3))
        XCTAssertEqual(confirmations.last?.confirm_sha256, confirmedRequest)
        XCTAssertEqual(confirmations.last?.installation_sha256, lostConfirm.installation_sha256)
        XCTAssertEqual(final.model_calls, 2)
        XCTAssertEqual(final.used, 2)
        XCTAssertEqual(final.attempts, 2)
        XCTAssertTrue(final.research_unchanged)
        XCTAssertTrue(final.image_unchanged)
    }

    func testTwoPeopleKeepSeparateSubscriptionsQuotasAndWoundsAfterRestart() async throws {
        let cfg = try config()
        let first = try JSONDecoder().decode(WireSeed.self, from: await NativeWire.control(cfg, "reset-shared"))
        let otherPerson = try JSONEncoder().encode(["account": "independent"])
        let second = try JSONDecoder().decode(WireSeed.self,
            from: await NativeWire.control(cfg, "second-installation", otherPerson))
        XCTAssertNotEqual(first.owner, second.owner)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let image = try XCTUnwrap(Data(base64Encoded: first.jpeg))
        let paidWire = NativeWire(cfg, owner: first.owner), freeWire = NativeWire(cfg, owner: second.owner)
        let paidApple = WireApple(cfg), freeApple = WireApple(cfg, expectedUser: "apple-human-2")
        let paidKit = WireStoreKit(cfg), freeKit = WireStoreKit(cfg)
        func paidSession() throws -> LiteNativeSession {
            try session(paidWire, paidApple, paidKit, directory.appendingPathComponent("paid"), first.now)
        }
        func freeSession() throws -> LiteNativeSession {
            try session(freeWire, freeApple, freeKit, directory.appendingPathComponent("free"), second.now)
        }
        let paid = try paidSession()
        await paid.identity.signIn()
        await paid.purchases.loadOffer()
        await paid.purchases.purchase(accepting: paidKit.quote)
        let purchased = try XCTUnwrap(paidKit.current)
        let free = try freeSession()
        await free.identity.signIn()
        let paidAccount = try await paid.identity.savedResearchContext()
        let freeAccount = try await free.identity.savedResearchContext()
        XCTAssertNotEqual(paidAccount.account, freeAccount.account)

        let paidWound = UUID().uuidString, freeWound = UUID().uuidString
        _ = try await paid.woundPermit(id: paidWound, owner: nil)
        _ = try await free.woundPermit(id: freeWound, owner: nil)
        let paidResult = try await paid.recognizeSaved(recordID: UUID().uuidString, jpeg: image)
        let freeResult = try await free.recognizeSaved(recordID: UUID().uuidString, jpeg: image)
        let extraFreeResult = try await free.recognizeSaved(recordID: UUID().uuidString, jpeg: image)
        for result in [paidResult, freeResult, extraFreeResult] {
            XCTAssertEqual(result.note, "confirmed", result.message)
        }
        let before = try JSONDecoder().decode(WireSnapshot.self, from: await NativeWire.control(cfg, "snapshot"))
        // StoreKit presents an intact purchase from the first person on the second device.
        freeKit.current = purchased
        await free.purchases.restore()
        XCTAssertTrue(free.purchases.message.contains("服務帳號不符"), free.purchases.message)
        XCTAssertEqual(freeKit.restores, 1)
        XCTAssertEqual(freeKit.finishes, 0)
        let after = try JSONDecoder().decode(WireSnapshot.self, from: await NativeWire.control(cfg, "snapshot"))
        XCTAssertEqual(after.routes.filter { $0.path.hasSuffix("purchase/confirm") }.count,
                       before.routes.filter { $0.path.hasSuffix("purchase/confirm") }.count)

        _ = try await NativeWire.control(cfg, "restart")
        let reopenedPaid = try paidSession(), reopenedFree = try freeSession()
        await reopenedPaid.purchases.restore()
        await reopenedPaid.purchases.restore()
        XCTAssertTrue(reopenedPaid.purchases.message.contains("關聯已確認"), reopenedPaid.purchases.message)
        XCTAssertEqual(paidKit.restores, 2)
        XCTAssertEqual(paidKit.finishes, 1)
        XCTAssertEqual(paidKit.buys, 1)
        XCTAssertEqual(freeKit.buys, 0)
        for (app, wound, account, limit, used, slots) in [
            (reopenedPaid, paidWound, paidAccount.account, 10, 1, 5),
            (reopenedFree, freeWound, freeAccount.account, 2, 2, 1)
        ] {
            let balance = try await app.personalBalance()
            XCTAssertEqual(balance.limit, limit)
            XCTAssertEqual(balance.used, used)
            let roster = try await app.woundList()
            XCTAssertEqual(roster?.account_sha256, account)
            XCTAssertEqual(roster?.limit, slots)
            XCTAssertEqual(roster?.active, [try LiteWoundRoster.wireID(wound)])
        }
        for (app, original) in [(reopenedPaid, paidResult), (reopenedFree, freeResult),
                                (reopenedFree, extraFreeResult)] {
            let saved = try await app.service.stored(original.captureID)
            XCTAssertEqual(saved, original)
        }
        XCTAssertEqual(paidApple.signIns, 1)
        XCTAssertEqual(freeApple.signIns, 1)
        let final = try await finish(cfg, "two-independent-accounts")
        let accounts = try XCTUnwrap(final.accounts)
        XCTAssertTrue(accounts.distinct_accounts)
        XCTAssertTrue(accounts.distinct_purchase_tokens)
        XCTAssertEqual(accounts.subscription_linked, [true, false])
        XCTAssertEqual(accounts.debits, [1, 2])
        XCTAssertEqual(final.registered_installations, 2)
        XCTAssertEqual(final.model_calls, 3)
        XCTAssertTrue(final.research_unchanged)
        XCTAssertTrue(final.image_unchanged)
    }

    func testDraftLoginLostResponseReopensOnceWithSameReceipt() async throws {
        try await verifyOriginalDraft(expired: false)
    }

    func testDraftLoginExpiredResponsePreservesManualOutlineAndOriginalPair() async throws {
        try await verifyOriginalDraft(expired: true)
    }

    private func verifyOriginalDraft(expired: Bool) async throws {
        let cfg = try config()
        let seed = try JSONDecoder().decode(WireSeed.self, from: await NativeWire.control(cfg, "reset"))
        let image = try XCTUnwrap(Data(base64Encoded: seed.jpeg))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let wire = NativeWire(cfg, owner: seed.owner), apple = WireApple(cfg), kit = WireStoreKit(cfg)
        let index = directory.appendingPathComponent("index.json")
        let depth = DepthCapture(map: Array(repeating: 0.3, count: 64), width: 8, height: 8,
            fx: 50, fy: 50, cx: 32, cy: 32, refWidth: 64, refHeight: 64,
            accuracy: "absolute", filtered: false, rgbWidth: 64, rgbHeight: 64, sourceExifOrientation: 1)
        let original: LiteCaptureDraft
        let waiting: LiteServiceRecord
        let scenario = expired ? "original-photo-expired-manual" : "original-photo-receipt"
        func snapshot() async throws -> WireSnapshot {
            try JSONDecoder().decode(WireSnapshot.self, from: await NativeWire.control(cfg, "snapshot"))
        }
        func check(_ state: WireSnapshot, _ stage: String, calls: Int, used: Int, status: [Int]) {
            func codes(_ verb: String) -> [Int] {
                state.routes.filter { $0.path == "/api/v1/lite/service/" + verb }.map(\.status)
            }
            XCTAssertEqual(state.model_calls, calls, stage)
            XCTAssertEqual(state.used, used, stage)
            XCTAssertEqual(state.original_day_used, calls, stage)
            XCTAssertEqual(state.original_day_attempts, calls, stage)
            XCTAssertEqual(state.attempts, used, stage)
            XCTAssertEqual(codes("prepare"), calls == 0 ? [] : [200], stage)
            XCTAssertEqual(codes("run"), calls == 0 ? [] : [200], stage)
            XCTAssertEqual(codes("status"), status, stage)
            XCTAssertTrue(state.image_unchanged && state.research_unchanged, stage)
            print("DRAFT_WIRE originalDayUsed=\(state.original_day_used) originalDayAttempts=\(state.original_day_attempts) \(scenario) \(stage) model=\(state.model_calls) debit=\(state.used) attempts=\(state.attempts) run=\(codes("run").count) status=\(codes("status").first ?? 0)")
        }
        do {
            let first = try session(wire, apple, kit, directory, seed.now)
            original = try await first.captures.create(jpeg: image, depth: depth, id: UUID(),
                                                      now: Date(timeIntervalSince1970: Double(seed.now)))
            let store = LiteStore(fileURL: index), vm = LiteMeasureVM(native: first)
            let opened = await vm.restoreDraft(original.id, in: store)
            XCTAssertTrue(opened)
            await vm.recognizeNative(fromButton: true)
            XCTAssertTrue(vm.showRecognitionAccount)
            XCTAssertNil(vm.serviceResult)
            let signIn = await first.signInFromSettings(returnToCapture: { vm.showRecognitionAccount = false })
            XCTAssertFalse(vm.showRecognitionAccount, signIn ?? "no message")
            await vm.recognitionAccountDismissed()
            await vm.resumePendingRecognition()
            XCTAssertEqual(vm.draft, original)
            XCTAssertNil(vm.serviceResult)
            let before = try await first.personalBalance()
            XCTAssertEqual([before.limit, before.used, before.remaining], [2, 0, 2])
            check(try await snapshot(), "after-login", calls: 0, used: 0, status: [])
            await wire.loseRunResponse()
            await vm.recognizeNative(fromButton: true)
            waiting = try XCTUnwrap(vm.serviceResult)
            XCTAssertEqual(waiting.note, "unavailable")
            XCTAssertEqual(waiting.next, "status")
            XCTAssertEqual(waiting.captureID, try LiteNativeSession.captureID(recordID: original.id))
            let after = try await first.personalBalance()
            XCTAssertEqual([after.limit, after.used, after.remaining], [2, 1, 1])
            check(try await snapshot(), "lost-response", calls: 1, used: 1, status: [])
        }

        // Respect the fixture's bounded advance. Only the expired case crosses a quota day.
        let seconds = expired ? 86_400 : 1201
        for step in stride(from: 0, to: seconds, by: 1800) {
            _ = try await NativeWire.control(cfg, "advance", JSONEncoder().encode(["seconds": min(1800, seconds - step)]))
        }
        if expired { _ = try await NativeWire.control(cfg, "next-day-provider") }
        _ = try await NativeWire.control(cfg, "restart")
        let saved: LiteServiceRecord
        let drawing = [[[5,5],[5,55],[55,55],[55,5]]]
        let statuses = expired ? [410] : [200]
        do {
            let second = try session(wire, apple, kit, directory, seed.now + seconds)
            let store = LiteStore(fileURL: index), vm = LiteMeasureVM(native: second)
            let restored = await vm.restoreDraft(original.id, in: store)
            XCTAssertTrue(restored)
            XCTAssertEqual(vm.captureJPEG, original.jpeg)
            XCTAssertEqual(vm.draft?.encodedDepth, original.encodedDepth)
            XCTAssertEqual(vm.serviceResult?.operation, waiting.operation)
            await vm.resumePendingRecognition()
            saved = try XCTUnwrap(vm.serviceResult)
            XCTAssertEqual(saved.operation, waiting.operation)
            XCTAssertEqual(saved.imageSHA256, waiting.imageSHA256)
            XCTAssertEqual(saved.next, "none")
            if expired {
                XCTAssertEqual(saved.note, "expired", saved.message)
                XCTAssertFalse(saved.canResubmit)
                vm.beginManualEditing()
                let editor = try XCTUnwrap(vm.manualEditor)
                let accepted = await vm.applyManual(drawing, editor: editor)
                XCTAssertTrue(accepted)
            } else {
                XCTAssertEqual(saved.note, "confirmed", saved.message)
                let receipt = try XCTUnwrap(saved.reply?.receipt)
                XCTAssertEqual(receipt.operation, waiting.operation)
                XCTAssertEqual(receipt.admitted_limit, 2)
                XCTAssertNotNil(receipt.result_sha256)
            }
            check(try await snapshot(), "lookup", calls: 1, used: expired ? 0 : 1, status: statuses)
        }
        _ = try await NativeWire.control(cfg, "restart")
        let third = try session(wire, apple, kit, directory, seed.now + seconds)
        let store = LiteStore(fileURL: index), vm = LiteMeasureVM(native: third)
        let reopened = await vm.restoreDraft(original.id, in: store)
        XCTAssertTrue(reopened)
        await vm.resumePendingRecognition()
        await vm.resumePendingRecognition()
        XCTAssertEqual(vm.serviceResult, saved)
        XCTAssertEqual(vm.captureJPEG, original.jpeg)
        let disk = try await third.captures.load(original.id)
        XCTAssertEqual(disk.jpeg, original.jpeg)
        XCTAssertEqual(disk.encodedDepth, original.encodedDepth)
        if expired {
            XCTAssertTrue(disk.manuallyEdited)
            XCTAssertEqual(disk.polygons, drawing)
            XCTAssertEqual(vm.draft?.polygons, drawing)
        } else {
            XCTAssertEqual(vm.serviceResult?.reply?.receipt, saved.reply?.receipt)
        }
        let remaining = try await third.personalBalance()
        XCTAssertEqual(remaining.remaining, expired ? 2 : 1)
        XCTAssertEqual(apple.signIns, 1)
        XCTAssertEqual(kit.buys, 0)
        let final = try await finish(cfg, scenario)
        XCTAssertEqual(final.routes.filter { $0.path.hasSuffix("account/renew") }.map(\.status), [200])
        check(final, "reopened", calls: 1, used: expired ? 0 : 1, status: statuses)
        XCTAssertEqual(final.routes.filter { $0.path.hasSuffix("service/balance") }.count, 3)
    }

    func testRealHTTPLostRunReplySurvivesBothRestartsAndSessionRenewal() async throws {
        try await verifyInterruptedRun(gatewayTimeout: false)
    }

    func testGatewayTimeoutAfterBackendSettlementSurvivesBothRestartsAndSessionRenewal() async throws {
        try await verifyInterruptedRun(gatewayTimeout: true)
    }

    private func verifyInterruptedRun(gatewayTimeout: Bool) async throws {
        let cfg = try config()
        let seed = try JSONDecoder().decode(WireSeed.self, from: await NativeWire.control(cfg, "reset"))
        let image = try XCTUnwrap(Data(base64Encoded: seed.jpeg))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let wire = NativeWire(cfg, owner: seed.owner), apple = WireApple(cfg), kit = WireStoreKit(cfg)
        let r = try session(wire, apple, kit, directory, seed.now)
        await r.identity.signIn()
        if gatewayTimeout { await wire.timeoutAfterNextRun() }
        else { await wire.loseRunResponse() }
        let waiting = try await r.recognizeSaved(recordID: String(format: "00000000-0000-0000-0000-%012x", 1), jpeg: image)
        XCTAssertEqual(waiting.note, "unavailable")
        XCTAssertEqual(waiting.next, "status")
        let gatewayResponse = await wire.gatewayResponse
        XCTAssertEqual(gatewayResponse, gatewayTimeout ? 504 : nil)
        _ = try await NativeWire.control(cfg, "advance", JSONEncoder().encode(["seconds":1201]))
        _ = try await NativeWire.control(cfg, "restart")
        let reopened = try session(wire, apple, kit, directory, seed.now + 1201)
        let result: LiteServiceRecord
        if gatewayTimeout {
            result = try await reopened.service.resume(waiting.captureID, statusOnly: true) { _ in
                XCTFail("Checking a settled job must not request the saved photo")
                return nil
            }
        } else {
            result = try await reopened.recognizeSaved(recordID: String(format: "00000000-0000-0000-0000-%012x", 1), jpeg: image)
        }
        XCTAssertEqual(result.note, "confirmed", result.message); XCTAssertEqual(result.operation, waiting.operation)
        let again = try await reopened.recognizeSaved(recordID: String(format: "00000000-0000-0000-0000-%012x", 1), jpeg: image)
        XCTAssertEqual(again, result); XCTAssertEqual(apple.signIns, 1)
        let balance = try await reopened.personalBalance(); XCTAssertEqual(balance.used, 1)
        let final = try await finish(cfg, gatewayTimeout ? "gateway-timeout-after-settlement" : "lost-response-renewal")
        XCTAssertEqual(final.model_calls, 1); XCTAssertEqual(final.used, 1); XCTAssertEqual(final.attempts, 1)
        XCTAssertEqual(final.routes.filter { $0.path.hasSuffix("service/run") }.count, 1)
        XCTAssertEqual(final.routes.filter { $0.path.hasSuffix("service/status") }.count, 1)
        XCTAssertEqual(final.routes.filter { $0.path.hasSuffix("account/renew") && $0.status == 200 }.count, 1)
        // Prepare, run, result lookup and one balance read each require one live check.
        XCTAssertEqual(final.routes.filter { $0.path.hasSuffix("service/balance") }.count, 1)
        XCTAssertEqual(final.routes.filter { $0.path.hasSuffix("account/status") }.count, 4)
        XCTAssertTrue(final.research_unchanged); XCTAssertTrue(final.image_unchanged)
    }

    func testServerRevocationAfterPreflightRejectsRunWithoutDebit() async throws {
        let cfg = try config()
        let seed = try JSONDecoder().decode(WireSeed.self, from: await NativeWire.control(cfg, "reset"))
        let image = try XCTUnwrap(Data(base64Encoded: seed.jpeg))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let wire = NativeWire(cfg, owner: seed.owner), apple = WireApple(cfg), kit = WireStoreKit(cfg)
        let r = try session(wire, apple, kit, directory, seed.now)
        await r.identity.signIn()
        _ = try await NativeWire.control(cfg, "revoke-before-service")
        let result = try await r.recognizeSaved(recordID: "00000000-0000-0000-0000-000000000001", jpeg: image)
        XCTAssertEqual(result.note, "unavailable")
        let final = try await finish(cfg, "revoked-after-preflight")
        XCTAssertEqual(final.model_calls, 0); XCTAssertEqual(final.used, 0); XCTAssertEqual(final.attempts, 0)
        XCTAssertEqual(final.routes.filter { $0.path.hasSuffix("service/prepare") && $0.status == 401 }.count, 1)
        XCTAssertEqual(final.routes.filter { $0.path.hasSuffix("service/run") }.count, 0)
        XCTAssertTrue(final.research_unchanged); XCTAssertTrue(final.image_unchanged)
    }

    func testTwoInstallationsShareFiveSlotsAndKeepTimelineThroughDowngrade() async throws {
        let cfg = try config()
        let first = try JSONDecoder().decode(WireSeed.self, from: await NativeWire.control(cfg, "reset"))
        let second = try JSONDecoder().decode(WireSeed.self, from: await NativeWire.control(cfg, "second-installation"))
        XCTAssertNotEqual(first.owner, second.owner)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let image = try XCTUnwrap(Data(base64Encoded: first.jpeg))
        let wa = NativeWire(cfg, owner: first.owner), wb = NativeWire(cfg, owner: second.owner)
        let aa = WireApple(cfg), ab = WireApple(cfg), ka = WireStoreKit(cfg), kb = WireStoreKit(cfg)
        let clock = WireClock(first.now)
        let a = try session(wa, aa, ka, directory.appendingPathComponent("a"), first.now, clock: { clock.date() })
        let b = try session(wb, ab, kb, directory.appendingPathComponent("b"), first.now, clock: { clock.date() })
        await a.identity.signIn(); await b.identity.signIn()
        let ca = try await a.identity.savedResearchContext(), cb = try await b.identity.savedResearchContext()
        XCTAssertEqual(ca.account, cb.account)
        func id(_ n: Int) -> String { String(format:"10000000-0000-0000-0000-%012x", n) }
        for (r,n) in [(a,1),(b,2)] {
            let result = try await r.recognizeSaved(recordID:id(100+n),jpeg:image)
            XCTAssertEqual(result.note,"confirmed",result.message)
        }
        let sharedFree = try await b.personalBalance()
        XCTAssertEqual(sharedFree.used,2); XCTAssertEqual(sharedFree.limit,2)
        _ = try await a.woundPermit(id:id(1),owner:nil)
        do { _ = try await b.woundPermit(id:id(2),owner:nil); XCTFail("second free slot accepted") }
        catch LiteWoundTrackingError.full(let n) { XCTAssertEqual(n,1) }
        await a.purchases.loadOffer(); await a.purchases.purchase(accepting:ka.quote)
        let plus = try await b.personalBalance()
        XCTAssertEqual(plus.limit,10); XCTAssertEqual(plus.used,2)
        for n in 2...4 { _ = try await (n % 2 == 0 ? b : a).woundPermit(id:id(n),owner:nil) }
        let barrier = WirePairBarrier()
        await wa.holdNextWoundStatus(barrier); await wb.holdNextWoundStatus(barrier)
        func compete(_ session: LiteNativeSession, _ n: Int) async throws -> Bool {
            do { _ = try await session.woundPermit(id:id(n),owner:nil); return true }
            catch LiteWoundTrackingError.changed { return false }
        }
        async let left = compete(a,5)
        async let right = compete(b,6)
        let won = try await (left,right)
        XCTAssertNotEqual(won.0,won.1)
        let rosterValue = try await a.woundList()
        let roster = try XCTUnwrap(rosterValue)
        XCTAssertEqual(roster.active.count,5); XCTAssertEqual(roster.revision,5)
        let rowsURL = directory.appendingPathComponent("records.json")
        let store = LiteStore(fileURL:rowsURL)
        for (index,wireID) in roster.active.enumerated() {
            let woundID = try XCTUnwrap(LiteWoundRoster.localID(wireID))
            let row = LiteRecord(id:id(200+index),dateISO:"2026-11-13T01:00:00Z",surfaceCm2:3,
                projectedCm2:3,tiltDeg:0,volumeMl:nil,maxDepthMm:nil,quality:"synthetic",
                imageName:"preserved-synthetic.jpg",source:"manual",polysJson:"[]",depthName:"preserved-depth.bin",
                woundID:woundID,woundName:"Synthetic \(index)",woundAccount:ca.account,woundEnded:false)
            XCTAssertTrue(store.add(row))
        }
        func stableRows(_ rows:[LiteRecord]) throws -> Data {
            let encoder=JSONEncoder();encoder.outputFormatting = [.sortedKeys]
            return try encoder.encode(rows.map { row in var copy=row;copy.woundEnded=nil;return copy })
        }
        let originalRows = try stableRows(store.records)
        let ended = try XCTUnwrap(store.wounds.first { $0.id == id(1) })
        _ = try await b.finishTracking(ended)
        _ = try await store.refreshTracking(from:a)
        XCTAssertTrue(try XCTUnwrap(store.wounds.first { $0.id == id(1) }).ended)
        do { _ = try await a.woundPermit(id:id(1),owner:ca.account); XCTFail("stale device reopened ended wound") }
        catch LiteWoundTrackingError.ended { }
        _ = try await b.woundPermit(id:id(7),owner:nil)
        let swappedValue = try await a.woundList()
        let swapped = try XCTUnwrap(swappedValue)
        XCTAssertEqual(swapped.active.count,5); XCTAssertEqual(swapped.revision,7)
        _ = try await NativeWire.control(cfg,"subscription-status",JSONEncoder().encode(["status":5]))
        _ = try await NativeWire.control(cfg,"advance",JSONEncoder().encode(["seconds":31]))
        clock.advance(31)
        let downgradedValue = try await a.woundList()
        let downgraded = try XCTUnwrap(downgradedValue)
        XCTAssertEqual(downgraded.limit,1); XCTAssertEqual(downgraded.active,swapped.active)
        XCTAssertEqual(downgraded.selectableGroups(in:store.wounds).count,1)
        let pausedID = try XCTUnwrap(LiteWoundRoster.localID(downgraded.active[1]))
        do { _ = try await b.woundPermit(id:pausedID,owner:ca.account); XCTFail("downgraded extra slot accepted") }
        catch LiteWoundTrackingError.full(let n) { XCTAssertEqual(n,1) }
        _ = try await store.refreshTracking(from:a)
        XCTAssertEqual(try stableRows(store.records),originalRows)
        let timeline = try LiteTimelineSelection(group:ended,records:store.records)
        XCTAssertEqual(timeline.rows.count,1); XCTAssertEqual(timeline.rows.first?.woundID,id(1))
        _ = try await NativeWire.control(cfg,"subscription-status",JSONEncoder().encode(["status":1]))
        _ = try await NativeWire.control(cfg,"advance",JSONEncoder().encode(["seconds":31]))
        clock.advance(31)
        let restoredValue = try await b.woundList()
        let restored = try XCTUnwrap(restoredValue)
        XCTAssertEqual(restored.limit,5); XCTAssertEqual(restored.active,swapped.active)
        let balance = try await b.personalBalance(); XCTAssertEqual(balance.used,2)
        let reopened = LiteStore(fileURL:rowsURL)
        XCTAssertEqual(try stableRows(reopened.records),originalRows)
        let final = try await finish(cfg,"two-installation-wound-tracking")
        XCTAssertEqual(final.registered_installations,2)
        XCTAssertEqual(final.model_calls,2); XCTAssertEqual(final.used,2); XCTAssertEqual(final.attempts,2)
        XCTAssertTrue(final.research_unchanged); XCTAssertTrue(final.image_unchanged)
        XCTAssertEqual(ka.buys,1); XCTAssertEqual(kb.buys,0)
    }
}
