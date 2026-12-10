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
    #endif
}
#endif
