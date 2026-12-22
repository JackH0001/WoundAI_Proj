import XCTest
@testable import WoundLite

final class LiteGuideCopyTests: XCTestCase {
    private let en = Locale(identifier: "en_US")
    private let zh = Locale(identifier: "zh_Hant_TW")

    func testAreaAndReportAnswersUseTheVisibleControlsInBothLanguages() throws {
        for language in [zh, en] {
            let capture = LiteCaptureCopy(locale: language)
            let report = LiteReportCopy(locale: language)
            for personal in [true, false] {
                let topics = LiteHelpTopic.topics(personal: personal, locale: language)
                let area = try XCTUnwrap(topics.first { $0.id == "area" }).steps
                let pdf = try XCTUnwrap(topics.first { $0.id == "report" }).steps
                XCTAssertTrue(area.contains(capture.text("存入照片與圈選（無面積）")))
                XCTAssertTrue(area.contains(capture.text("確認存成無面積紀錄")))
                XCTAssertTrue(pdf.contains(report.text("附上照片與圈選")))
                XCTAssertFalse(pdf.contains(report.text("產生並分享 PDF")))
                XCTAssertTrue(pdf.contains(language == zh ? "筆數" : "record count"))
                XCTAssertTrue(pdf.contains(language == zh ? "照片無法讀取" : "photos are unavailable"))
            }
        }
    }

    func testGuideKeepsWithdrawalAndRestoreVisibleWhenCaptureIsUnavailable() throws {
        for language in [zh, en] {
            let topics = LiteHelpTopic.topics(personal: true, locale: language, canCapture: false)
            let plan = try XCTUnwrap(topics.first { $0.id == "subscription" })
            XCTAssertEqual(plan.title, LiteServiceCopy.text("恢復與管理訂閱", locale: language))
            let research = try XCTUnwrap(topics.first { $0.id == "research" })
            XCTAssertTrue(research.steps.contains(language == zh ? "若此版本開放" : "If this version offers"))
            XCTAssertTrue(research.steps.contains(language == zh ? "資料與撤回" : "Data and withdrawal"))
        }
    }

    func testBothReviewedTablesArePackagedWithMatchingArguments() throws {
        func table(_ language: String) throws -> [String: String] {
            let url = try XCTUnwrap(Bundle.main.url(forResource: "LiteGuide", withExtension: "strings", subdirectory: nil, localization: language))
            return try XCTUnwrap(PropertyListSerialization.propertyList(from: Data(contentsOf: url), format: nil) as? [String: String])
        }
        let a = try table("en"), b = try table("zh-Hant")
        XCTAssertEqual(a.count, 70); XCTAssertEqual(Set(a.keys), Set(b.keys))
        for (key, value) in a {
            XCTAssertEqual(b[key], key); XCTAssertFalse(value.isEmpty)
            XCTAssertEqual(key.components(separatedBy: "%@").count, value.components(separatedBy: "%@").count)
            XCTAssertFalse(value.unicodeScalars.contains { (0x4E00...0x9FFF).contains($0.value) }, key)
        }
    }

    func testLanguageChangesAnswersButNeverTopicIDsOrAvailableFeatures() {
        for personal in [false, true] {
            let a = LiteHelpTopic.topics(personal: personal, locale: en)
            let b = LiteHelpTopic.topics(personal: personal, locale: zh)
            XCTAssertEqual(a.count, personal ? 12 : 8); XCTAssertEqual(a.map(\.id), b.map(\.id))
            for (english, chinese) in zip(a, b) {
                XCTAssertEqual(english.terms, chinese.terms)
                for value in [english.title, english.path, english.steps] {
                    XCTAssertFalse(value.unicodeScalars.contains { (0x4E00...0x9FFF).contains($0.value) }, english.id)
                }
                XCTAssertNotEqual(english.title, chinese.title)
            }
            XCTAssertEqual(LiteHelpLookup.validated("deletion", topics: a), personal ? .topic("deletion") : .noMatch)
            XCTAssertEqual(LiteHelpLookup.validated("subscription", topics: b), personal ? .topic("subscription") : .noMatch)
        }
    }

    func testEnglishAndChineseSearchReachInstructionsWithoutModelOrAccount() {
        let cases = ["take a picture": "camera", "focus": "camera", "depth missing": "area",
                     "correct boundary": "outline", "compare photos": "photos", "export PDF": "report",
                     "end tracking": "wounds", "stop research uploads": "research", "ＰＤＦ": "report",
                     "join research": "research", "參加研究": "research",
                     "我要修邊": "outline", "撤回研究": "research", "關閉提醒": "reminder", "record reminder": "reminder"]
        for locale in [en, zh] {
            for personal in [false, true] {
                let topics = LiteHelpTopic.topics(personal: personal, locale: locale)
                for (question, expected) in cases {
                    XCTAssertTrue(LiteHelpTopic.matches(question, in: topics).contains { $0.id == expected }, question)
                }
                XCTAssertTrue(LiteHelpTopic.matches("zxqv unmatched", in: topics).isEmpty)
            }
            let ordinary = LiteHelpTopic.topics(personal: false, locale: locale)
            let personal = LiteHelpTopic.topics(personal: true, locale: locale)
            for (question, expected) in ["remaining uses": "balance", "how many times can I use this today": "balance", "restore purchases": "subscription",
                                         "cancel renewal": "billing", "close account": "deletion"] {
                XCTAssertTrue(LiteHelpTopic.matches(question, in: ordinary).isEmpty)
                XCTAssertTrue(LiteHelpTopic.matches(question, in: personal).contains { $0.id == expected })
            }
        }
    }

    func testGuideScopeMatchesCaptureAndPreventsTestPricingInProductionOrBeforeVerification() throws {
        for locale in [en, zh] {
            let copy = LiteGuideCopy(locale: locale)
            for scope in [LitePresentationScope.production, .sandbox, .unverified] {
                let topics = LiteHelpTopic.topics(personal: true, locale: locale, presentation: scope)
                let camera = try XCTUnwrap(topics.first { $0.id == "camera" })
                let title = LiteCaptureCopy(locale: locale).text(scope.firstPhotoTitle)
                XCTAssertTrue(camera.path.contains(title))
                let all = topics.map { $0.path + $0.steps }.joined() + copy.support(presentation: scope)
                XCTAssertEqual(all.contains("TestFlight"), scope == .sandbox)
                XCTAssertEqual(all.contains(locale == en ? "paper target" : "紙上圖形"), scope == .sandbox)
                XCTAssertEqual(all.contains(locale == en ? "not been verified" : "尚未確認"), scope == .unverified)
                if scope == .production {
                    XCTAssertTrue(camera.steps.contains(locale == en ? "faces" : "臉部"))
                    XCTAssertTrue(all.contains(locale == en ? "original service account" : "原服務帳號"))
                    XCTAssertTrue(all.contains(locale == en ? "refund" : "退款"))
                }
            }
        }
    }

    func testMenuPathsUseTheSameEnglishLabelsAsTheirDestinationScreens() throws {
        let topics = LiteHelpTopic.topics(personal: true, locale: en)
        let history = LiteHistoryCopy(locale: en), service = LiteServiceCopy.self
        let expected = ["report": history.text("匯出此傷口時間軸 PDF"),
                        "photos": history.text("比較最近兩次照片"), "outline": history.text("修正圈選並更新紀錄"),
                        "deletion": service.text("服務帳號與刪除", locale: en),
                        "subscription": service.text("Plus 方案與價格", locale: en)]
        for (id, label) in expected { XCTAssertTrue(try XCTUnwrap(topics.first { $0.id == id }).path.contains(label)) }
    }

    func testQuotaTrackingAndResearchWithdrawalRemainDifferentFromBillingAndDeletion() throws {
        let topics = LiteHelpTopic.topics(personal: true, locale: en)
        func steps(_ id: String) throws -> String { try XCTUnwrap(topics.first { $0.id == id }).steps }
        let quota = try steps("balance")
        XCTAssertTrue(quota.contains("2 successful")); XCTAssertTrue(quota.contains("total of 10"))
        XCTAssertTrue(quota.contains("shared across all wounds")); XCTAssertTrue(quota.contains("PDF uses no recognitions"))
        XCTAssertTrue(try steps("wounds").contains("up to 5 per account"))
        XCTAssertTrue(try steps("wounds").contains("original timeline and PDF remain"))
        XCTAssertTrue(try steps("research").contains("stops future submissions"))
        XCTAssertTrue(try steps("research").contains("Records on your phone are retained"))
        XCTAssertTrue(try steps("deletion").contains("requests withdrawal"))
        XCTAssertTrue(try steps("deletion").contains("Manage Apple renewal separately"))
        XCTAssertTrue(try steps("subscription").contains("Signing in does not charge"))
        XCTAssertTrue(try steps("subscription").contains("do not purchase again"))
    }

    func testSubscriptionGuideSeparatesTestFlightTransactionsFromAppStoreBilling() throws {
        let expectations = [
            (zh, "登入前", "TestFlight 的測試購買不收費", "不會轉到 App Store 正式版", "原服務帳號", "實際扣款"),
            (en, "before signing in", "TestFlight purchases are free", "do not carry over to the App Store version", "original service account", "actual charge")
        ]
        for (locale, price, free, carryOver, account, charge) in expectations {
            let topics = LiteHelpTopic.topics(personal: true, locale: locale, presentation: .sandbox)
            let subscription = try XCTUnwrap(topics.first { $0.id == "subscription" })
            let billing = try XCTUnwrap(topics.first { $0.id == "billing" })
            for phrase in [price, free, carryOver, account] {
                XCTAssertTrue(subscription.steps.contains(phrase), "\(locale): \(phrase)")
            }
            XCTAssertTrue(billing.steps.contains("TestFlight"))
            XCTAssertTrue(billing.steps.contains(charge))
        }
    }

    func testModelInstructionsStayWithinAvailableTopicsAndMedicalJudgmentIsExcluded() {
        for locale in [en, zh] {
            let topics = LiteHelpTopic.topics(personal: false, locale: locale)
            let instructions = LiteHelpLookup.instructions(topics: topics, locale: locale)
            for topic in topics { XCTAssertTrue(instructions.contains(topic.id + " = " + topic.title)) }
            XCTAssertFalse(instructions.contains("deletion =")); XCTAssertFalse(instructions.contains("subscription ="))
            XCTAssertTrue(instructions.contains(locale == en ? "medical judgment" : "醫療判斷"))
            XCTAssertTrue(instructions.contains(locale == en ? "Output only one topic ID" : "只輸出一個主題代碼"))
            for result in ["report\nBuy now", "report,billing", "infection", "https://example.org", "deletion"] {
                XCTAssertEqual(LiteHelpLookup.validated(result, topics: topics), .noMatch)
            }
        }
    }

    func testSignInAndActivationHelpIsSearchableOnlyWithPersonalServices() {
        for locale in [en, zh] {
            let topics = LiteHelpTopic.topics(personal: true, locale: locale)
            let localOnly = LiteHelpTopic.topics(personal: false, locale: locale)
            for query in ["登入失敗", "Plus 未生效", "paid but still free", "pending purchase"] {
                XCTAssertEqual(LiteHelpTopic.matches(query, in: topics).first?.id, "subscription", query)
                XCTAssertFalse(LiteHelpTopic.matches(query, in: localOnly).contains { $0.id == "subscription" }, query)
            }
            XCTAssertEqual(LiteHelpTopic.matches("退款 refund", in: topics).first?.id, "billing")
            let hint = LiteGuideCopy(locale: locale).text("已有訂閱時，請用原服務帳號登入，再選「恢復購買」。若畫面提示交易待確認，請選「核對未完成購買」，避免重複訂閱。")
            for label in ["恢復購買", "核對未完成購買"] {
                XCTAssertTrue(hint.localizedCaseInsensitiveContains(LiteServiceCopy.text(label, locale: locale)), label)
            }
        }
    }

    func testModelLocaleAndFallbackMatchTheDisplayedGuideLanguage() {
        XCTAssertEqual(LiteGuideCopy(locale: en).modelLocale.identifier, "en")
        XCTAssertEqual(LiteGuideCopy(locale: Locale(identifier: "en_GB")).modelLocale.identifier, "en")
        XCTAssertEqual(LiteGuideCopy(locale: zh).modelLocale.identifier, "zh-Hant")
        let fallback = LiteGuideCopy(locale: Locale(identifier: "id_ID"))
        XCTAssertEqual(fallback.modelLocale.identifier, "zh-Hant")
        XCTAssertEqual(fallback.text("操作指南"), "操作指南")
        let version = "44 %@ %s\n(custom)"
        XCTAssertEqual(LiteGuideCopy(locale: en).format("來源：WoundAILite %@ 內建操作指南", version), "Source: built-in WoundAILite " + version + " operation guide")
        XCTAssertEqual(LiteGuideCopy(locale: en).text("unrecognized detail %@"), "unrecognized detail %@")
    }
}
