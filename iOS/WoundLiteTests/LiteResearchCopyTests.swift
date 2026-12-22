import XCTest
@testable import WoundLite

@MainActor final class LiteResearchCopyTests: XCTestCase {
    private let en = LiteResearchCopy(locale: Locale(identifier: "en_US"))
    private let zh = LiteResearchCopy(locale: Locale(identifier: "zh_Hant_TW"))

    private func table(_ language: String) throws -> [String: String] {
        let url = try XCTUnwrap(Bundle.main.url(forResource: "LiteResearch", withExtension: "strings", subdirectory: nil, localization: language))
        return try XCTUnwrap(PropertyListSerialization.propertyList(from: Data(contentsOf: url), format: nil) as? [String: String])
    }

    func testStoreCaptureLimitMatchesTheCompiledProfileAndPreservesWithdrawalErrors() throws {
        #if WOUND_LITE_STORE_DISTRIBUTION
        let restricted = Bundle.main.object(forInfoDictionaryKey: "LiteResearchCaptureEnabled") as? String != "YES"
        #else
        let restricted = false
        #endif
        XCTAssertEqual(LiteResearchCopy.limitedCaptureNotice != nil, restricted)
        let title = "已重新同意：僅啟用新的研究上傳"
        let success = "已確認重新加入。僅新的拍攝可研究上傳；先前撤回、舊待傳版本與手機紀錄保留，不會自動重傳。"
        let reloaded = "已確認重新加入。僅新的拍攝可研究上傳，先前撤回與手機紀錄保留，舊資料不會自動重傳。"
        let cancelled = "已保留原撤回與本次重新同意紀錄。這只恢復今後的研究上傳，不代表舊服務資料已刪除或轉移。"
        for copy in [zh, en] {
            let problem = LiteWithdrawalFailure.renewalUnconfirmed.localizedDescription
            XCTAssertEqual(copy.withdrawalStatus(problem), copy.text(problem))
            if restricted {
                let note = copy.text(try XCTUnwrap(LiteResearchCopy.limitedCaptureNotice))
                XCTAssertTrue(note.contains(copy.locale == en.locale ? "new photos" : "新拍的照片"))
                XCTAssertTrue(note.contains(copy.locale == en.locale ? "original research consent" : "原研究同意"))
                XCTAssertTrue(note.contains(copy.locale == en.locale ? "edits" : "修訂"))
                XCTAssertEqual(copy.withdrawalStatus(title), copy.text("已重新同意研究"))
                for key in [success, reloaded, cancelled] {
                    XCTAssertTrue(copy.withdrawalStatus(key).contains(copy.locale == en.locale ? "does not send new photos" : "不傳送新拍的研究照片"))
                }
            } else {
                for key in [title, success, reloaded, cancelled] {
                    XCTAssertEqual(copy.withdrawalStatus(key), copy.text(key))
                }
            }
        }
    }

    func testPackagedTablesPreserveChineseAndFormatArguments() throws {
        let english = try table("en"), chinese = try table("zh-Hant")
        XCTAssertEqual(Set(english.keys), Set(chinese.keys))
        XCTAssertGreaterThan(english.count, 130)
        for (key, value) in english {
            XCTAssertEqual(chinese[key], key)
            XCTAssertFalse(value.isEmpty)
            XCTAssertFalse(value.unicodeScalars.contains { (0x4E00...0x9FFF).contains($0.value) }, key)
            XCTAssertEqual(key.components(separatedBy: "%@").count, value.components(separatedBy: "%@").count, key)
        }
    }

    func testResearchDisclosureIncludesWholeDepthAndLinkableRecords() {
        let text = en.text("若拍到 LiDAR 深度，會一併傳送整張深度圖和相機參數。圈選外的物品也可能留下距離資訊。請避開臉部、姓名與證件。隨機安裝代碼可連結同一安裝的歷次資料。")
        for word in ["entire depth map", "camera parameters", "outside the outline", "link records", "over time"] {
            XCTAssertTrue(text.contains(word), word)
        }
        let outlines = en.text("研究資料包括照片、量測估算、傷口分組與側別部位。若有 AI 圈選，即使您沒有修邊，也可保存原始輪廓。您確認或修改的輪廓另有紀錄。")
        for word in ["measurement estimates", "body side and site", "Original AI outlines", "recorded separately"] {
            XCTAssertTrue(outlines.contains(word), word)
        }
    }

    func testPersonalServiceAndResearchChoicesRemainDistinct() {
        XCTAssertEqual(en.text("不同意研究上傳，繼續使用"), "Continue without research uploads")
        XCTAssertEqual(en.text("不同意，完全離線手動圈選"), "Do not agree; outline manually offline")
        let personal = en.text("這項選擇只決定研究上傳。個人雲端辨識另行登入，由您決定是否送出照片。")
        XCTAssertTrue(personal.contains("research uploads only")); XCTAssertTrue(personal.contains("separate sign-in"))
        let quota = en.text("免費追蹤 1 處，Plus 每帳戶最多同時追蹤 5 處。每日個人辨識總額為免費 2 次、Plus 10 次。本機圈選、保存及分享時間軸 PDF 不扣辨識次數。")
        for word in ["1 wound", "5", "2", "10", "do not use"] { XCTAssertTrue(quota.contains(word), word) }
    }

    func testRenewalDoesNotPromiseRestorationOrRetroactiveUploads() {
        let text = en.text("先前撤回已完成，已清除的雲端影像與深度不會恢復。這次只重新同意之後新拍攝的資料上傳；舊紀錄、舊待傳及未上傳的本機照片都不會自動補送。沿用原裝置身分，並保留撤回與本次同意的稽核紀錄。")
        for word in ["not be restored", "new captures made afterwards", "not be sent automatically", "audit"] {
            XCTAssertTrue(text.contains(word), word)
        }
        let pending = en.text("必須取得雲端重新加入的確認，才會開啟研究上傳；中斷時保留同一次要求供核對。")
        XCTAssertTrue(pending.contains("stay off")); XCTAssertTrue(pending.contains("same request"))
    }

    func testVisibleMediaRemovalDoesNotClaimCompleteDeletion() {
        let title = en.text("已確認清除目前可見媒體")
        XCTAssertTrue(title.lowercased().contains("currently visible"))
        let limit = en.withdrawalLimits(personal: true)
        for word in ["backups", "trained models", "complete deletion cannot be guaranteed",
                     "research identity", "personal service account", "does not cancel your Apple subscription"] {
            XCTAssertTrue(limit.contains(word), word)
        }
        XCTAssertFalse(limit.contains("stays offline"))
        XCTAssertTrue(zh.withdrawalLimits(personal: true).contains("不會取消 Apple 訂閱"))
        XCTAssertFalse(zh.withdrawalLimits(personal: true).contains("維持離線"))
        for copy in [zh, en] {
            XCTAssertFalse(copy.withdrawalLimits(personal: false).contains("Apple"))
        }
    }

    func testWithdrawalWaitIncludesTheNextWholeSecondInBothLanguages() {
        let deadline = Date(timeIntervalSince1970: 1_800_000_000.25)
        for copy in [zh, en] {
            let time = Date.FormatStyle(date: .numeric, time: .standard).locale(copy.locale)
                .format(Date(timeIntervalSince1970: 1_800_000_001))
            let text = copy.withdrawalWait(until: deadline)
            XCTAssertTrue(text.contains(time))
            XCTAssertFalse(text.contains("%@"))
            XCTAssertTrue(text.contains(copy.locale == zh.locale ? "自動查核" : "checks automatically"))
        }
    }

    func testRenderingWithdrawalDoesNotWriteJournalChangeConsentOrSend() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let journal = LiteWithdrawalJournal(url: folder.appendingPathComponent("request.json"))
        var calls = 0
        for phase in [LiteWithdrawalRecord.Phase.pending, .liveMediaRemoved] {
            let record = LiteWithdrawalRecord(server: "https://research.invalid", owner: String(repeating: "a", count: 32),
                phase: phase, retryAt: phase == .pending ? Date().addingTimeInterval(60) : nil,
                requestedAt: Date(timeIntervalSince1970: 1000))
            try journal.save(record)
            let before = try Data(contentsOf: journal.url)
            let model = LiteWithdrawalModel(journal: journal, accountPaused: { _ in false },
                stopUploads: { calls += 1 }, owner: { _ in calls += 1; return nil },
                send: { _, _ in calls += 1; return .liveMediaRemoved },
                sendScoped: { _, _, _ in calls += 1; return .liveMediaRemoved })
            for copy in [en, zh, en] {
                XCTAssertFalse(copy.text(model.statusTitle).isEmpty)
                if let message = model.message { XCTAssertFalse(copy.text(message).isEmpty) }
                XCTAssertTrue(model.blocksUploads)
            }
            XCTAssertEqual(try Data(contentsOf: journal.url), before)
            XCTAssertEqual(try journal.load(), record)
            XCTAssertEqual(model.finished, phase == .liveMediaRemoved)
        }
        XCTAssertEqual(calls, 0)
    }

    func testPersonalAndResearchQuotaRenderingDoesNotChangeOwnershipOrReset() throws {
        let day = 1_790_000_000, account = String(repeating: "2", count: 64), owner = String(repeating: "1", count: 32)
        let bytes = try JSONSerialization.data(withJSONObject: ["v":1,"account_sha256":account,"as_of":day,
            "resets_at":(day/86400+1)*86400,"used":1,"pending":0,"limit":2,"remaining":1,"attempt_limit_reached":false])
        let personal = try JSONDecoder().decode(LitePersonalBalance.self, from: bytes)
        let date = Date(timeIntervalSince1970: Double(day))
        try personal.validate(account: account, at: date)
        let reset = date.addingTimeInterval(60)
        let research = try XCTUnwrap(LiteCloudQuota.parse(["scope":"installation","operation":"segment","limit":5,"used":1,
            "remaining":4,"resets_at":ISO8601DateFormatter().string(from: reset)]))
        let scope = LiteCaptureResearchScope(origin:"https://research.invalid", epoch:nil)
        let receipt = LiteResearchQuotaReceipt(quota: research, scope: scope, owner: owner)
        for copy in [en, zh, en] {
            XCTAssertTrue(copy.format("%@ 次", String(personal.remaining)).contains("1"))
            XCTAssertTrue(copy.format("研究辨識剩餘 %@／%@ 次", "4", "5").contains("4"))
            XCTAssertFalse(copy.date(reset).isEmpty)
            XCTAssertEqual(receipt.current(at: date, scope: scope, registeredOwner: owner), research)
            XCTAssertNil(receipt.current(at: date, scope: scope, registeredOwner: String(repeating: "3", count: 32)))
            XCTAssertNil(receipt.current(at: reset, scope: scope, registeredOwner: owner))
            XCTAssertEqual(personal, try JSONDecoder().decode(LitePersonalBalance.self, from: bytes))
        }
        XCTAssertThrowsError(try personal.validate(account: String(repeating: "4", count: 64), at: date))
    }

    func testFailureAndUnknownStatusRemainFailuresWithoutFabricatedSuccess() {
        for failure in [LiteWithdrawalFailure.noIdentity, .invalidReceipt, .unavailable, .invalidState, .cancellationRequiresServer, .renewalUnconfirmed] {
            let source = failure.localizedDescription
            XCTAssertNotEqual(en.text(source), source)
            XCTAssertEqual(zh.text(source), source)
        }
        let unknown = "未核對的新錯誤 % @ / pending"
        XCTAssertEqual(en.text(unknown), unknown)
        XCTAssertEqual(en.text("取消"), "Cancel")
        XCTAssertEqual(LiteResearchCopy(locale: Locale(identifier: "fr_FR")).text("研究上傳"), "研究上傳")
    }

    func testRejoinFailureTranslationsKeepUploadsOffAndIdentityIntact() {
        for failure in [LiteReconsentFailure.endpointUnavailable, .authorizationRejected, .connectionUnavailable,
                        .identityUnavailable, .capacityUnavailable] {
            let source = failure.localizedDescription
            XCTAssertNotEqual(en.text(source), source)
            XCTAssertTrue(en.text(source).contains("stay off"))
            XCTAssertEqual(zh.text(source), source)
        }
        let saved = en.text("已讀到這次安裝保存的裝置登記；本次未重新測試雲端功能，也沒有傳送照片。研究同意與每筆上傳仍須各自確認。")
        XCTAssertTrue(saved.contains("saved registration")); XCTAssertTrue(saved.contains("not retested"))
        XCTAssertTrue(saved.contains("no photos"))
    }
}

extension LiteResearchCopyTests {
    func testResearchOverviewRequiresCurrentAffirmativeConsentAndHonoursCaptureRestriction() {
        typealias Overview = LiteResearchOverview
        func status(_ stored: Bool?, _ current: Bool?, limited: Bool = false) -> Overview {
            .resolve(stored: stored, current: current, deletionPaused: false,
                     blocked: false, phase: nil, limited: limited)
        }
        XCTAssertEqual(status(nil, nil), .off)
        XCTAssertEqual(status(nil, true), .off)
        XCTAssertEqual(status(false, true), .off)
        XCTAssertEqual(status(true, false), .off)
        XCTAssertEqual(status(true, nil), .review)
        XCTAssertEqual(status(true, true), .on)
        XCTAssertEqual(status(true, true, limited: true), .limited)
    }

    func testResearchOverviewPrioritizesWithdrawalAndDeletionOverAnOldPreference() {
        typealias Overview = LiteResearchOverview
        func status(_ phase: LiteWithdrawalRecord.Phase?, blocked: Bool = true,
                    deletion: Bool = false, current: Bool? = true) -> Overview {
            .resolve(stored: true, current: current, deletionPaused: deletion,
                     blocked: blocked, phase: phase, limited: false)
        }
        XCTAssertEqual(status(nil), .unverified)
        XCTAssertEqual(status(.pending), .pending)
        XCTAssertEqual(status(.liveMediaRemoved), .withdrawn)
        XCTAssertEqual(status(.pending, deletion: true), .deletion)
        XCTAssertEqual(status(.cancelledBeforeSubmission, blocked: false, current: nil), .review)
        XCTAssertEqual(status(.reconsented, blocked: false, current: false), .off)
        XCTAssertEqual(status(.reconsented, blocked: false), .on)
    }

    func testResearchOverviewAndDeviceDataAreDistinctAndBilingual() {
        let statuses: [LiteResearchOverview] = [.off, .on, .limited, .review, .pending, .withdrawn, .unverified, .deletion]
        for state in statuses {
            XCTAssertEqual(zh.text(state.rawValue), state.rawValue)
            XCTAssertNotEqual(en.text(state.rawValue), state.rawValue)
        }
        XCTAssertEqual(en.text("管理研究與撤回"), "Manage research and withdrawal")
        XCTAssertEqual(en.text("手機資料管理"), "Manage device data")
        XCTAssertTrue(en.text(LiteResearchOverview.limited.rawValue).contains("does not upload"))
        XCTAssertTrue(en.text(LiteResearchOverview.withdrawn.rawValue).contains("currently visible"))
    }
}
