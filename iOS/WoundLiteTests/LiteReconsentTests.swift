import XCTest
@testable import WoundLite

@MainActor
final class LiteReconsentTests: XCTestCase {
    private var folder: URL!
    private var journal: LiteWithdrawalJournal!
    private let owner = String(repeating: "a", count: 32)
    private let server = "https://lite.invalid"
    override func setUp() {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        journal = LiteWithdrawalJournal(url: folder.appendingPathComponent("request.json"))
    }
    override func tearDown() { try? FileManager.default.removeItem(at: folder) }
    private func complete() throws -> LiteWithdrawalRecord {
        let r = LiteWithdrawalRecord(server: server, owner: owner, phase: .liveMediaRemoved)
        try journal.save(r); return r
    }
    private func model() -> LiteWithdrawalModel {
        LiteWithdrawalModel(journal: journal, stopUploads: { XCTFail("No implicit consent changes") },
            owner: { _ in self.owner }, send: { _,_ in XCTFail("No deletion or registration"); return .pending })
    }
    private func receipt(_ r: LiteReconsentRequest, owner: String? = nil, restored: Bool = false) -> LiteReconsentReceipt {
        LiteReconsentReceipt(status: "reconsented", anon_id: owner ?? r.anon_id,
            consent_epoch: r.new_epoch, previous_epoch: r.previous_epoch,
            consent_version: r.consent_version, disclosure_version: r.disclosure_version,
            audit_sha256: String(repeating: "b", count: 64), scope: "future_captures_only", historical_media_restored: restored)
    }
    func testSuccessKeepsIdentityExactWithdrawalAuditAndBlocksOldBindings() async throws {
        _ = try complete(); let bytes = try Data(contentsOf: journal.url)
        let m = model(); XCTAssertTrue(m.blocksUploads)
        let ok = await m.reconsentCompletedWithdrawal(server: server) { intent in
            XCTAssertEqual(intent.previousWithdrawal, bytes)
            XCTAssertEqual(intent.request.anon_id, self.owner)
            XCTAssertEqual(intent.request.previous_epoch, "legacy")
            XCTAssertTrue(self.journal.blocksUploads)
            return self.receipt(intent.request)
        }
        XCTAssertTrue(ok); XCTAssertTrue(m.renewed); XCTAssertFalse(m.blocksUploads)
        let current = try XCTUnwrap(journal.load())
        let path = folder.appendingPathComponent("history/" + current.reconsentAudit! + ".json")
        let audit = try JSONDecoder().decode(LiteReconsentAudit.self, from: Data(contentsOf: path))
        XCTAssertEqual(audit.intent.previousWithdrawal, bytes)
        XCTAssertEqual(current.owner, owner)
        let old = LiteCloudBinding(server: server, anonID: owner, imageID: "old", imageW: 10, imageH: 10)
        XCTAssertFalse(journal.permits(old))
        var new = old; new.researchEpoch = current.researchEpoch
        XCTAssertTrue(journal.permits(new)); XCTAssertNil(journal.status(for: new))
        XCTAssertTrue(journal.status(for: old)?.contains("不會自動重傳") == true)
        XCTAssertTrue(model().renewed); XCTAssertFalse(model().blocksUploads)
    }
    func testAccountDeletionBlocksRejoinAndPreservesOriginalWithdrawal() async throws {
        _ = try complete()
        let before = try Data(contentsOf:journal.url)
        let m = LiteWithdrawalModel(journal:journal, accountPaused:{ _ in true }, stopUploads:{ XCTFail() },
                                    owner:{ _ in XCTFail(); return nil })
        XCTAssertFalse(m.mayReviewCompletedRenewal)
        let ok = await m.reconsentCompletedWithdrawal(server:server) { intent in
            XCTFail("paused research cannot send a renewal"); return self.receipt(intent.request)
        }
        XCTAssertFalse(ok)
        XCTAssertEqual(before, try Data(contentsOf:journal.url))
    }
    func testPauseDuringRenewalKeepsReceivedEpochWithoutEnablingUploads() async throws {
        _ = try complete()
        var paused = false
        let m = LiteWithdrawalModel(journal:journal, accountPaused:{ _ in paused }, stopUploads:{ XCTFail() },
                                    owner:{ _ in self.owner })
        let ok = await m.reconsentCompletedWithdrawal(server:server) { intent in
            paused = true
            return self.receipt(intent.request)
        }
        XCTAssertFalse(ok)
        XCTAssertEqual(try journal.load()?.phase, .reconsented)
        XCTAssertNotNil(try journal.load()?.reconsentAudit)
        XCTAssertTrue(m.message?.contains("暫停研究上傳") == true)
        let reopened = LiteWithdrawalModel(journal:journal, accountPaused:{ _ in true })
        XCTAssertTrue(reopened.statusTitle.contains("暫停上傳"))
        XCTAssertTrue(reopened.message?.contains("已暫停") == true)
    }
    func testHistoricalConsentRemainsReadableAndWithdrawableAfterTextUpdate() async throws {
        _ = try complete()
        let original = try Data(contentsOf: journal.url)
        let request = LiteReconsentRequest(anon_id: owner, research_consent: true,
            previous_epoch: "legacy", new_epoch: String(repeating: "e", count: 32),
            consent_version: "2026-10-04.1", disclosure_version: "2026-10-04.rejoin.1")
        let intent = LiteReconsentIntent(server: server, previousWithdrawal: original, requestedAt: Date(), request: request)
        _ = try journal.finishRenewal(intent, receipt: receipt(request))
        let before = try Data(contentsOf: journal.url)
        XCTAssertEqual(try journal.load()?.phase, .reconsented)
        XCTAssertEqual(try Data(contentsOf: journal.url), before)
        XCTAssertNil(LiteBackendConfiguration.consentChoice(true, savedVersion: request.consent_version,
            requiredVersion: LitePrefs.consentVersion, savedOrigin: server, currentOrigin: server))
        var calls = 0
        let m = LiteWithdrawalModel(journal: journal, stopUploads: {}, owner: { _ in XCTFail(); return nil },
            sendScoped: { _,_,epoch in calls += 1; XCTAssertEqual(epoch, request.new_epoch); return .liveMediaRemoved })
        await m.request(server: server)
        XCTAssertTrue(m.finished); XCTAssertEqual(calls, 1)
    }
    func testHistoricalReceiptMustStillMatchItsOwnConsentVersion() {
        let old = LiteReconsentRequest(anon_id: owner, research_consent: true, previous_epoch: "legacy",
            new_epoch: String(repeating: "e", count: 32), consent_version: "old.1", disclosure_version: "old.1")
        let mismatched = LiteReconsentRequest(anon_id: owner, research_consent: true, previous_epoch: "legacy",
            new_epoch: old.new_epoch, consent_version: "old.2", disclosure_version: "old.1")
        XCTAssertTrue(receipt(old).validates(old))
        XCTAssertFalse(receipt(old).validates(mismatched))
    }
    func testLostReplyRetainsSameIntentAcrossRestartAndKeepsUploadsOff() async throws {
        _ = try complete(); let original = try Data(contentsOf: journal.url)
        var first: LiteReconsentIntent?
        let failed = await model().reconsentCompletedWithdrawal(server: server) {
            first = $0; throw URLError(.timedOut)
        }
        XCTAssertFalse(failed); XCTAssertEqual(try Data(contentsOf: journal.url), original)
        XCTAssertTrue(model().blocksUploads)
        let ok = await model().reconsentCompletedWithdrawal(server: server) {
            XCTAssertEqual($0, first); return self.receipt($0.request)
        }
        XCTAssertTrue(ok)
    }
    func testWrongReceiptOwnerOrRestorationClaimCannotEnableUpload() async throws {
        _ = try complete(); let original = try Data(contentsOf: journal.url)
        for wrongOwner in [true, false] {
            let m = model()
            let ok = await m.reconsentCompletedWithdrawal(server: server) {
                self.receipt($0.request, owner: wrongOwner ? String(repeating: "c", count: 32) : nil, restored: !wrongOwner)
            }
            XCTAssertFalse(ok); XCTAssertTrue(m.blocksUploads)
            XCTAssertEqual(try Data(contentsOf: journal.url), original)
        }
    }
    func testIncompleteWithdrawalWrongOriginAndLostIdentityNeverSendRenewal() async throws {
        try journal.save(LiteWithdrawalRecord(server: server, owner: owner))
        var sent = 0
        let pending = await model().reconsentCompletedWithdrawal(server: server) { sent += 1; return self.receipt($0.request) }
        XCTAssertFalse(pending)
        _ = try complete()
        let wrong = await model().reconsentCompletedWithdrawal(server: "https://other.invalid") { sent += 1; return self.receipt($0.request) }
        XCTAssertFalse(wrong)
        let missing = LiteWithdrawalModel(journal: journal, stopUploads: { XCTFail() }, owner: { _ in nil })
        let absent = await missing.reconsentCompletedWithdrawal(server: server) { sent += 1; return self.receipt($0.request) }
        XCTAssertFalse(absent); XCTAssertEqual(sent, 0)
    }
    func testSameScreenWithdrawalClearsRejoinMessageBeforeWaitingForReceipt() async throws {
        _ = try complete()
        var sent = 0
        weak var visible: LiteWithdrawalModel?
        let model = LiteWithdrawalModel(journal: journal, accountPaused: { _ in false },
            stopUploads: {}, owner: { _ in self.owner },
            send: { _, _ in XCTFail("Wrong scope"); return .pending },
            sendScoped: { _, _, epoch in
                sent += 1
                let current = try XCTUnwrap(visible)
                XCTAssertTrue(current.busy)
                XCTAssertTrue(current.blocksUploads)
                XCTAssertEqual(epoch, current.record?.researchEpoch)
                XCTAssertNil(current.message, "Do not show a previous rejoin while withdrawing")
                return .liveMediaRemoved
            })
        visible = model
        let ok = await model.reconsentCompletedWithdrawal(server: server) { self.receipt($0.request) }
        XCTAssertTrue(ok)
        let oldMessage = try XCTUnwrap(model.message)
        await model.request(server: server)
        XCTAssertEqual(sent, 1)
        XCTAssertTrue(model.finished)
        XCTAssertNotEqual(try XCTUnwrap(model.message), oldMessage)
        XCTAssertEqual(try journal.load()?.phase, .liveMediaRemoved)
    }
    func testNewWithdrawalTargetsNewEpochAndKeepsRenewalAudit() async throws {
        _ = try complete()
        let ok = await model().reconsentCompletedWithdrawal(server: server) { self.receipt($0.request) }
        XCTAssertTrue(ok)
        let prior = try XCTUnwrap(journal.load())
        let audit = folder.appendingPathComponent("history/" + prior.reconsentAudit! + ".json")
        let auditBytes = try Data(contentsOf: audit)
        var calls = 0
        let m = LiteWithdrawalModel(journal: journal, stopUploads: {}, owner: { _ in XCTFail(); return nil },
            send: { _,_ in XCTFail("Must not target legacy scope"); return .pending }, sendScoped: { origin, owner, epoch in
                calls += 1; XCTAssertEqual(origin, self.server); XCTAssertEqual(owner, self.owner)
                XCTAssertEqual(epoch, prior.researchEpoch); return .liveMediaRemoved
            })
        await m.request(server: server)
        XCTAssertTrue(m.finished); XCTAssertTrue(m.blocksUploads); XCTAssertEqual(calls, 1)
        XCTAssertEqual(try Data(contentsOf: audit), auditBytes)
        XCTAssertEqual(try journal.load()?.researchEpoch, prior.researchEpoch)
    }
    func testMissingAuditFailsClosedAndDoesNotChangeIdentity() async throws {
        _ = try complete()
        let ok = await model().reconsentCompletedWithdrawal(server: server) { self.receipt($0.request) }
        XCTAssertTrue(ok)
        let current = try XCTUnwrap(journal.load())
        try FileManager.default.removeItem(at: folder.appendingPathComponent("history/" + current.reconsentAudit! + ".json"))
        XCTAssertTrue(journal.blocksUploads); XCTAssertThrowsError(try journal.load())
    }
    func testJournalChangeDuringNetworkRequestCannotReenableUpload() async throws {
        _ = try complete()
        let m = model()
        let ok = await m.reconsentCompletedWithdrawal(server: server) { intent in
            try self.journal.save(LiteWithdrawalRecord(server: self.server, owner: self.owner))
            return self.receipt(intent.request)
        }
        XCTAssertFalse(ok); XCTAssertTrue(m.blocksUploads)
    }
    func testConcurrentTapSendsOnlyOneRenewal() async throws {
        _ = try complete(); let m = model(); var calls = 0
        let send: (LiteReconsentIntent) async throws -> LiteReconsentReceipt = {
            calls += 1; try await Task.sleep(nanoseconds: 20_000_000); return self.receipt($0.request)
        }
        async let one = m.reconsentCompletedWithdrawal(server: server, sendRenewal: send)
        async let two = m.reconsentCompletedWithdrawal(server: server, sendRenewal: send)
        _ = await (one, two); XCTAssertEqual(calls, 1)
    }
    func testUnavailableStoragePreventsAnyRenewalRequest() async throws {
        _ = try complete()
        try Data([1]).write(to: folder.appendingPathComponent("renewal"))
        let ok = await model().reconsentCompletedWithdrawal(server: server) { _ in XCTFail(); throw URLError(.badURL) }
        XCTAssertFalse(ok); XCTAssertTrue(journal.blocksUploads)
    }
    func testRetiredPresentationDoesNotClaimCurrentCloudSyncOrOfferRetry() {
        var r = LiteRecord(id: "old", dateISO: "2026-10-21", surfaceCm2: 3, projectedCm2: 3,
                           quality: "ok", imageName: "local", source: "manual")
        r.cloudSync = LiteCloudSyncState(binding: LiteCloudBinding(server: server, anonID: owner,
            imageID: "old", imageW: 10, imageH: 10), acknowledgedRevision: 5)
        let state = LiteRevisionPresentation.make(record: r, syncing: false, consent: true,
            withdrawalBlocked: false, retiredResearch: true)
        XCTAssertEqual(state.phase, .localOnly); XCTAssertNil(state.retryTitle)
        XCTAssertTrue(state.title.contains("已撤回"))
    }
    func testCaptureCannotCrossWithdrawalAndRenewalDuringImageProcessing() async throws {
        let old = try XCTUnwrap(LiteCaptureResearchScope.capture(server: server, consent: true, journal: journal))
        XCTAssertTrue(old.permits(server: server, consent: true, journal: journal))
        _ = try complete()
        XCTAssertFalse(old.permits(server: server, consent: true, journal: journal))
        let renewed = await model().reconsentCompletedWithdrawal(server: server) { self.receipt($0.request) }
        XCTAssertTrue(renewed)
        XCTAssertFalse(old.permits(server: server, consent: true, journal: journal))
        let new = try XCTUnwrap(LiteCaptureResearchScope.capture(server: server, consent: true, journal: journal))
        XCTAssertTrue(new.permits(server: server, consent: true, journal: journal))
        XCTAssertFalse(new.permits(server: "https://other.invalid", consent: true, journal: journal))
        XCTAssertFalse(new.permits(server: server, consent: false, journal: journal))
    }
    func testOfflineOrWithdrawnCaptureHasNoFutureUploadScope() throws {
        XCTAssertNil(try LiteCaptureResearchScope.capture(server: server, consent: false, journal: journal))
        _ = try complete()
        XCTAssertNil(try LiteCaptureResearchScope.capture(server: server, consent: true, journal: journal))
    }

    private func response(_ status: Int) -> HTTPURLResponse {
        HTTPURLResponse(url: URL(string: server + "/api/v1/lite/research/rejoin")!,
                        statusCode: status, httpVersion: nil, headerFields: nil)!
    }
    func testMissingRejoinRouteIsDistinctFromAnUnconfirmedReceipt() throws {
        let intent = try journal.prepareRenewal(complete())
        for status in [404, 405] {
            XCTAssertThrowsError(try LiteSignedCloudTransport.rejoinReceipt(Data("<html>Not Found</html>".utf8),
                response: response(status), intent: intent)) {
                XCTAssertEqual($0 as? LiteReconsentFailure, .endpointUnavailable)
            }
        }
    }
    func testAuthorizationRejectionCannotMasqueradeAsAValidReceipt() throws {
        let intent = try journal.prepareRenewal(complete())
        let valid = try JSONEncoder().encode(receipt(intent.request))
        for status in [401, 403] {
            XCTAssertThrowsError(try LiteSignedCloudTransport.rejoinReceipt(valid, response: response(status), intent: intent)) {
                XCTAssertEqual($0 as? LiteReconsentFailure, .authorizationRejected)
            }
        }
    }
    func testCapacityResponseKeepsWaitSemanticsAndDoesNotBecomeMissingFeature() throws {
        let intent = try journal.prepareRenewal(complete())
        for status in [429, 503] {
            XCTAssertThrowsError(try LiteSignedCloudTransport.rejoinReceipt(Data(), response: response(status), intent: intent)) {
                XCTAssertTrue($0 is ResearchCapacityWait)
                XCTAssertEqual(LiteReconsentFailure.explanation($0), LiteReconsentFailure.capacityUnavailable.localizedDescription)
            }
        }
    }
    func testOnlyMatchingSuccessfulHTTPReceiptCanActivateEpoch() throws {
        let intent = try journal.prepareRenewal(complete())
        let valid = try JSONEncoder().encode(receipt(intent.request))
        let parsed = try LiteSignedCloudTransport.rejoinReceipt(valid, response: response(200), intent: intent)
        XCTAssertTrue(parsed.validates(intent.request))
        for status in [201, 409, 500] {
            XCTAssertThrowsError(try LiteSignedCloudTransport.rejoinReceipt(valid, response: response(status), intent: intent))
        }
        for data in [Data("{}".utf8), try JSONEncoder().encode(receipt(intent.request, restored: true))] {
            XCTAssertThrowsError(try LiteSignedCloudTransport.rejoinReceipt(data, response: response(200), intent: intent))
        }
    }
    func testMissingRouteThenAuthorizationFailurePreservesIntentUntilExplicitSuccessfulRetry() async throws {
        _ = try complete()
        let original = try Data(contentsOf: journal.url)
        var intents: [LiteReconsentIntent] = []
        for status in [404, 403] {
            let m = model()
            let restored = await m.reconsentCompletedWithdrawal(server: server) { intent in
                intents.append(intent)
                return try LiteSignedCloudTransport.rejoinReceipt(Data(), response: self.response(status), intent: intent)
            }
            XCTAssertFalse(restored); XCTAssertFalse(m.busy); XCTAssertTrue(m.blocksUploads)
            XCTAssertEqual(try Data(contentsOf: journal.url), original)
            XCTAssertEqual(m.message, (status == 404 ? LiteReconsentFailure.endpointUnavailable : .authorizationRejected).localizedDescription)
            XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent("history").path))
        }
        XCTAssertEqual(intents.count, 2) // Only the two explicit calls; no automatic retry.
        XCTAssertEqual(intents[0], intents[1])
        let m = model()
        let restored = await m.reconsentCompletedWithdrawal(server: server) { intent in
            intents.append(intent)
            return try LiteSignedCloudTransport.rejoinReceipt(JSONEncoder().encode(self.receipt(intent.request)),
                response: self.response(200), intent: intent)
        }
        XCTAssertTrue(restored); XCTAssertFalse(m.blocksUploads)
        XCTAssertEqual(intents.count, 3); XCTAssertEqual(intents[0], intents[2])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.appendingPathComponent("history").path).count, 1)
        XCTAssertFalse(journal.permits(LiteCloudBinding(server: server, anonID: owner, imageID: "old", imageW: 10, imageH: 10)))
    }
    func testRenewalErrorsDescribeRejoiningRatherThanClaimingWithdrawalWasNotSent() {
        XCTAssertEqual(LiteReconsentFailure.explanation(LiteWithdrawalFailure.noIdentity), LiteReconsentFailure.identityUnavailable.localizedDescription)
        XCTAssertEqual(LiteReconsentFailure.explanation(URLError(.timedOut)), LiteReconsentFailure.connectionUnavailable.localizedDescription)
        XCTAssertEqual(LiteReconsentFailure.explanation(LiteAttestFailure.http(401)), LiteReconsentFailure.authorizationRejected.localizedDescription)
        // A 404 from a challenge is not proof that the rejoin endpoint is missing.
        XCTAssertEqual(LiteReconsentFailure.explanation(LiteAttestFailure.http(404)), LiteWithdrawalFailure.renewalUnconfirmed.localizedDescription)
    }
}
