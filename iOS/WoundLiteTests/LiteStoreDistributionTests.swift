#if WOUND_LITE_NATIVE_SANDBOX
import StoreKit
import UIKit
import XCTest
@testable import WoundLite

@MainActor final class LiteStoreDistributionTests: XCTestCase {
    private let bundle = "com.woundai.lite"
    private let production = "https://subscriptions.example"

    private func binding(_ environment: AppStore.Environment?, signedBundle: String? = "com.woundai.lite",
                         production: String?, owner: Bool = false, savedTest: Bool = false) throws -> LiteNativeCandidateBinding {
        try LiteNativeCandidateBinding.store(verified: environment, verifiedBundle: signedBundle, bundleID: bundle,
            sandboxOrigin: LiteNativeCandidateBinding.address, productionOrigin: production, ownerOnly: owner, savedRecordTest: savedTest)
    }

    func testCandidateAndVerifiedSandboxKeepOriginalServiceWithoutProductionSettings() throws {
        let old = try LiteNativeCandidateBinding.candidate(bundleID: bundle, configured: LiteNativeCandidateBinding.address)
        let route = try binding(.sandbox, production: nil)
        XCTAssertEqual(route.origin, old.origin)
        XCTAssertEqual(route.environment, .sandbox)
        XCTAssertEqual(route.presentation, .sandbox)
        XCTAssertEqual(route.environment.audience, "woundlite-native-sandbox-v1")
        XCTAssertEqual(route.environment.storageDirectory, "lite-native-sandbox-v1")
        XCTAssertThrowsError(try LiteNativeCandidateBinding.store(verified: .sandbox, verifiedBundle: bundle, bundleID: bundle,
            sandboxOrigin: production, productionOrigin: production, ownerOnly: false, savedRecordTest: false))
    }

    func testStoreProfileRequiresVerifiedBundleAndExclusiveReviewedProductionOrigin() throws {
        for bad: AppStore.Environment? in [nil, .xcode, .init(rawValue: "Unknown")] {
            XCTAssertThrowsError(try binding(bad, production: production))
        }
        for signed: String? in [nil, "com.woundai.app"] {
            XCTAssertThrowsError(try binding(.production, signedBundle: signed, production: production))
        }
        for bad: String? in [nil, "", LiteNativeCandidateBinding.address, LiteBackendConfiguration.dedicatedOrigin,
                             LiteBackendConfiguration.unavailableOrigin, production + "/", production + ":443", production + "?x=1",
                             "https://user@subscriptions.example", "file:///tmp/service"] {
            XCTAssertThrowsError(try binding(.production, production: bad))
        }
        XCTAssertThrowsError(try binding(.production, production: production, owner: true))
        XCTAssertThrowsError(try binding(.sandbox, production: production, savedTest: true))
        let route = try binding(.production, production: production)
        XCTAssertEqual(route.origin.absoluteString, production)
        XCTAssertEqual(route.environment, .production)
        XCTAssertEqual(route.presentation, .production)
        XCTAssertEqual(route.environment.audience, "woundlite-native-production-v1")
    }

    func testNormalSessionCompositionIsolatesProviderAndExistingPurchaseJournalWithoutEnrollment() async throws {
        let support = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: support) }
        let sandbox = try binding(.sandbox, production: nil)
        let store = try binding(.production, production: production)
        let http = AttestHTTPDouble()
        func client(_ route: LiteNativeCandidateBinding, audience: String) throws -> LiteAttestClient {
            try LiteAttestClient(origin: route.origin, audience: audience, device: AttestDeviceDouble(),
                                 persistence: AttestMemory(), transport: http, now: { Date() })
        }
        let a = try client(sandbox, audience: sandbox.environment.audience)
        let b = try client(store, audience: store.environment.audience)
        XCTAssertThrowsError(try LiteNativeSession.bound(client: a, scope: store, window: { nil }, support: support))
        let wrongAudience = try client(store, audience: sandbox.environment.audience)
        XCTAssertThrowsError(try LiteNativeSession.bound(client: wrongAudience, scope: store, window: { nil }, support: support))
        let legacy = try LiteNativeSession.sandbox(client: a, window: { nil },
                                                    directory: support.appendingPathComponent("lite-native-sandbox-v1"))
        let key = String(repeating: "a", count: 32), bytes = Data("synthetic pending purchase".utf8)
        try await legacy.purchases.journal.replace(key, expected: nil, with: bytes)
        let fromTestFlight = try LiteNativeSession.bound(client: a, scope: sandbox, window: { nil }, support: support)
        let fromStore = try LiteNativeSession.bound(client: b, scope: store, window: { nil }, support: support)
        for language in ["en", "zh-Hant"] {
            let locale = Locale(identifier: language)
            let live = fromStore.presentationSignInStatus(fromStore.message, locale: locale)
            let beta = fromTestFlight.presentationSignInStatus(fromTestFlight.message, locale: locale)
            XCTAssertTrue(beta.contains("Sandbox"))
            XCTAssertFalse(live.contains("Sandbox"))
            XCTAssertTrue(live.contains(language == "en" ? "research" : "研究"))
        }
        let same = try await fromTestFlight.purchases.journal.load(key)
        let other = try await fromStore.purchases.journal.load(key)
        XCTAssertEqual(same, bytes)
        XCTAssertNil(other)
        // Replay the actual on-disk schema and scoped key used by an earlier
        // candidate after it sent a request and began waiting for its status.
        var pending = LiteServiceRecord(captureID: key, operation: key, origin: sandbox.origin.absoluteString,
            installation: "synthetic-installation", imageSHA256: LiteServiceBytes.hash(Data("fixture".utf8)),
            width: 64, height: 64)
        pending.next = "status"
        pending.note = "checking"
        let legacyKey = String(LiteServiceBytes.hash(Data((pending.origin + "\0recognition\0" + key).utf8)).prefix(32))
        let disk = LiteServiceFileJournal(directory: support.appendingPathComponent("lite-native-sandbox-v1"))
        try await disk.replace(legacyKey, expected: nil, with: JSONEncoder().encode(pending))
        let fromOldJournal = try await fromTestFlight.service.storedIfPresent(key)
        let fromProductionJournal = try await fromStore.service.storedIfPresent(key)
        XCTAssertEqual(fromOldJournal, pending)
        XCTAssertNil(fromProductionJournal)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let picture = UIGraphicsImageRenderer(size: CGSize(width: 64, height: 64), format: format)
            .jpegData(withCompressionQuality: 0.8) { ctx in ctx.fill(CGRect(x: 0, y: 0, width: 64, height: 64)) }
        let depth = DepthCapture(map: Array(repeating: 1, count: 64), width: 8, height: 8,
            fx: 50, fy: 50, cx: 32, cy: 32, refWidth: 64, refHeight: 64,
            accuracy: "absolute", filtered: false, rgbWidth: 64, rgbHeight: 64, sourceExifOrientation: 1)
        let draft = try await legacy.captures.create(jpeg: picture, depth: depth)
        let sandboxDraft = try await fromTestFlight.captures.load(draft.id)
        let productionDrafts = try await fromStore.captures.inventory(saved: [], retired: [])
        XCTAssertEqual(sandboxDraft, draft)
        XCTAssertTrue(productionDrafts.pending.isEmpty)
        XCTAssertEqual(productionDrafts.unresolvedCount, 0)
        let provider = try XCTUnwrap(fromStore.purchases.provider as? LiteStoreKitPurchaseProvider)
        XCTAssertNoThrow(try provider.checkPurchaseDistribution(.production, bundleID: bundle))
        XCTAssertThrowsError(try provider.checkPurchaseDistribution(.sandbox, bundleID: bundle))
        XCTAssertEqual((fromStore.purchases.service as? LitePurchaseHTTPService)?.environment, "Production")
        XCTAssertEqual((fromTestFlight.purchases.service as? LitePurchaseHTTPService)?.environment, "Sandbox")
        let network = await http.snapshot()
        XCTAssertEqual(network.0.count + network.1.count + network.2, 0)
    }

    func testMixedExistingTransactionsReachOnlyTheMatchingEnvironmentInEitherOrder() throws {
        for scope in [LiteNativePurchaseEnvironment.production, .sandbox] {
            let verified = LitePurchaseEvent(transaction: "2", original: "1", token: UUID().uuidString.lowercased(),
                product: LiteMonthlyOffer.productID, environment: scope.rawValue, signed: "fixture")
            let other: AppStore.Environment = scope == .production ? .sandbox : .production
            let provider = LiteStoreKitPurchaseProvider(serviceEnvironment: scope)
            for arrivals in [[other, scope.storeKit], [scope.storeKit, other], [other]] {
                var decoded: [AppStore.Environment] = []
                let current = arrivals.compactMap { actual in
                    provider.existingEvent(verifiedEnvironment: actual) {
                        decoded.append(actual)
                        return verified
                    }
                }
                XCTAssertEqual(decoded, arrivals.filter { $0 == scope.storeKit })
                XCTAssertEqual(current.count, decoded.count)
                if !decoded.isEmpty { XCTAssertEqual(current, [verified]) }
            }
        }
    }

    func testUnverifiedUnknownAndMatchingInvalidTransactionsStillFailStrictly() {
        let provider = LiteStoreKitPurchaseProvider(serviceEnvironment: .production)
        for signed: AppStore.Environment? in [nil, .xcode, .production, .init(rawValue: "Unknown")] {
            XCTAssertThrowsError(try provider.existingEvent(verifiedEnvironment: signed) {
                throw LitePurchaseFailure.accountMismatch
            }) { XCTAssertEqual($0 as? LitePurchaseFailure, .accountMismatch) }
        }
    }

    #if WOUND_LITE_STORE_DISTRIBUTION
    func testStoreArtifactHasNoProductionServiceUntilConfigured() throws {
        let file = try XCTUnwrap(Bundle.main.url(forResource: "PersonalService", withExtension: "plist"))
        let value = try PropertyListDecoder().decode([String: String].self, from: Data(contentsOf: file))
        XCTAssertEqual(value, ["ProductionOrigin": ""])
        XCTAssertThrowsError(try binding(.production, production: value["ProductionOrigin"]))
        XCTAssertFalse(LiteNativeBuild.showsOwnerReview)
        XCTAssertFalse(LiteNativeBuild.showsSavedRecordTest)
    }

    func testExternalProfileDoesNotQueueFreshResearchMediaEvenWithPriorConsent() async throws {
        XCTAssertEqual(Bundle.main.object(forInfoDictionaryKey: "LiteResearchCaptureEnabled") as? String, "NO")
        XCTAssertNotNil(LiteResearchCopy.limitedCaptureNotice)
        let support = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: support) }
        let http = AttestHTTPDouble()
        let route = try binding(.sandbox, production: nil)
        let client = try LiteAttestClient(origin: route.origin, audience: route.environment.audience,
            device: AttestDeviceDouble(), persistence: AttestMemory(), transport: http, now: { Date() })
        let session = try LiteNativeSession.bound(client: client, scope: route, window: { nil }, support: support)
        guard session.researchDelivery == nil else {
            XCTFail("This external build must not create a research media sender")
            return
        }
        let journal = LiteWithdrawalJournal(url: support.appendingPathComponent("research/withdrawal.json"))
        let scope = try XCTUnwrap(LiteCaptureResearchScope.capture(server: "https://study.example",
            consent: true, journal: journal))
        let vm = LiteMeasureVM(native: session, captureParticipation: { scope })
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let picture = UIGraphicsImageRenderer(size: CGSize(width: 64, height: 64), format: format)
            .image { ctx in ctx.fill(CGRect(x: 0, y: 0, width: 64, height: 64)) }
        var depth = DepthCapture(map: Array(repeating: 0.3, count: 64), width: 8, height: 8,
            fx: 50, fy: 50, cx: 32, cy: 32, refWidth: 64, refHeight: 64,
            accuracy: "absolute", filtered: false, rgbWidth: 64, rgbHeight: 64, sourceExifOrientation: 1)
        depth.captureProvenance = .init(observedAt: Date(timeIntervalSince1970: 1_800_000_000))
        _ = await vm.ingest(picture, depth: depth)
        let draft = try XCTUnwrap(vm.draft)
        XCTAssertNil(draft.researchPin)
        let onDisk = try await session.captures.load(draft.id)
        XCTAssertNil(onDisk.researchPin)
        await vm.applyManual([[[5, 5], [5, 55], [55, 55], [55, 5]]], correctionIoU: 0.7)
        let store = LiteStore(fileURL: support.appendingPathComponent("index.json"))
        let saved = try XCTUnwrap(vm.saveCapture(in: store, selectedWoundID: store.localTrackingID ?? "",
            location: .init(side: "right", site: "heel")))
        defer {
            store.images.delete(saved.imageName)
            if let depthName = saved.depthName { store.images.delete(depthName) }
        }
        XCTAssertTrue(store.reload())
        let persisted = try XCTUnwrap(store.records.first { $0.id == draft.id })
        XCTAssertNil(persisted.researchCapture)
        XCTAssertNil(persisted.cloudSync)
        XCTAssertNotNil(store.loadDepth(try XCTUnwrap(persisted.depthName), matchingImage: persisted.imageName))
        XCTAssertNil(try journal.load())
        let traffic = await http.snapshot()
        XCTAssertEqual(traffic.0.count + traffic.1.count + traffic.2, 0)
    }

    func testExternalProfileResumesPendingWithdrawalOnlyOnOriginalResearchIdentity() async throws {
        XCTAssertNotNil(LiteResearchCopy.limitedCaptureNotice)
        let support = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: support) }
        let journal = LiteWithdrawalJournal(url: support.appendingPathComponent("withdrawal.json"))
        let origin = "https://study.example"
        let owner = String(repeating: "a", count: 32)
        let prior = LiteWithdrawalRecord(server: origin, owner: owner)
        try journal.save(prior)
        var calls = 0
        func reopen() -> LiteWithdrawalModel {
            LiteWithdrawalModel(journal: journal, accountPaused: { _ in false }, stopUploads: {},
                owner: { _ in XCTFail("Must keep the saved identity"); return nil },
                send: { host, installation in
                    XCTAssertEqual(host, origin)
                    XCTAssertEqual(installation, owner)
                    calls += 1
                    if calls == 1 { throw URLError(.timedOut) }
                    return .liveMediaRemoved
                },
                sendScoped: { _, _, _ in XCTFail("Cannot invent a new consent epoch"); throw URLError(.badURL) })
        }
        await reopen().request(server: "https://changed.invalid")
        var waiting = try XCTUnwrap(journal.load())
        XCTAssertEqual(waiting.phase, .pending)
        XCTAssertEqual(waiting.owner, owner)
        XCTAssertEqual(waiting.requestedAt, prior.requestedAt)
        XCTAssertTrue(journal.blocksUploads)
        // Simulate expiry of the persisted retry interval in this synthetic journal.
        waiting.retryAt = Date().addingTimeInterval(-1)
        try journal.save(waiting)
        await reopen().request(server: "https://other.invalid")
        XCTAssertTrue(reopen().finished)
        XCTAssertTrue(journal.blocksUploads)
        await reopen().request(server: origin)
        XCTAssertEqual(calls, 2)
        let end = try XCTUnwrap(journal.load())
        XCTAssertEqual(end.phase, .liveMediaRemoved)
        XCTAssertEqual(end.server, origin)
        XCTAssertEqual(end.owner, owner)
        XCTAssertEqual(end.requestedAt, prior.requestedAt)
    }
    #endif
}
#endif

#if WOUND_LITE_STORE_DISTRIBUTION && DEBUG && targetEnvironment(simulator)
extension LiteStoreDistributionTests {
    func testDistributionProbeRejectsLocalStoreWithoutPickingAService() async throws {
        XCTAssertEqual(Bundle.main.bundleIdentifier, "com.woundai.lite")
        XCTAssertFalse(LiteNativeBuild.showsSavedRecordTest)
        XCTAssertFalse(LiteNativeBuild.showsOwnerReview)
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "WoundLiteCommerce", withExtension:"storekit"))
        let session = try await freshCommerceTestSession(url: url)
        defer { session.clearTransactions() }
        let distribution = try await AppTransaction.shared.payloadValue
        XCTAssertEqual(distribution.environment, .xcode)
        XCTAssertEqual(distribution.bundleID, Bundle.main.bundleIdentifier)
        do {
            _ = try await LiteNativeCandidateBinding.installed()
            XCTFail("Local transaction must never select the live or test cloud service")
        } catch let reason as LitePurchaseFailure {
            XCTAssertEqual(reason, .purchaseDistributionUnavailable)
        } catch {
            XCTFail("Expected signed distribution rejection rather than a local configuration error")
        }
    }
}
#endif
