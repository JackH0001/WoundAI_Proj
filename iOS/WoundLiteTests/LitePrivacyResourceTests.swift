import XCTest
@testable import WoundLite

final class LitePrivacyResourceTests: XCTestCase {
    #if WOUND_LITE_STORE_DISTRIBUTION
    private func storeNotice() throws -> String {
        let url = try XCTUnwrap(Bundle.main.url(forResource: "woundlite", withExtension: "html"))
        return try String(contentsOf: url, encoding: .utf8)
    }

    private func section(_ language: String) throws -> Substring {
        let html = try storeNotice()
        let start = try XCTUnwrap(html.range(of: "<section lang=\"\(language)\">")?.upperBound)
        let end = try XCTUnwrap(html.range(of: "</section>", range: start..<html.endIndex)?.lowerBound)
        return html[start..<end]
    }

    func testStoreNoticeHasWorkingLanguageMarkersAndNoExternalAssets() throws {
        let html = try storeNotice()
        for marker in ["<meta name=\"woundailite-audience\" content=\"app-store\">",
                       "id=\"read-zh\" checked>", "id=\"read-en\">", "default-src 'none'"] {
            XCTAssertEqual(html.components(separatedBy: marker).count, 2, marker)
        }
        for language in ["zh-Hant", "en"] {
            let body = try section(language)
            XCTAssertEqual(body.components(separatedBy: "mailto:").count, 2, language)
            XCTAssertTrue(body.contains("mailto:jack.hou@gmail.com"), language)
        }
        for forbidden in ["TestFlight", "紙上標靶", "paper targets", "<script", "<iframe", "https://", "http://"] {
            XCTAssertFalse(html.localizedCaseInsensitiveContains(forbidden), forbidden)
        }
    }

    func testStoreNoticeSeparatesPersonalAndPreviouslyConsentedResearch() throws {
        for (language, terms) in [
            ("zh-Hant", ["WoundAILite 隱私說明", "不傳送深度圖或手繪輪廓", "不會將新拍的照片或深度圖送往研究服務",
                         "仍可能自動同步修訂", "關閉研究上傳會停止後續修訂傳送", "單獨撤回研究並保留服務帳號"]),
            ("en", ["WoundAILite Privacy Notice", "does not send new photos or depth maps to the research service",
                    "may still sync automatically", "Turning off uploads stops future corrections",
                    "withdraw from research and keep your service account"])
        ] {
            let body = try section(language)
            for term in terms { XCTAssertTrue(body.contains(term), term) }
        }
    }

    func testBothLanguagesDistinguishRetrievalFromErasureAndSubscriptionCancellation() throws {
        for (language, terms) in [
            ("zh-Hant", ["建立工作起 24 小時", "伺服器清理另行處理", "受理不代表資料已刪除", "不會替您取消續訂",
                         "請只用合成資料回報問題", "時間軸 PDF", "可能保留原始 IP"]),
            ("en", ["24 hours from job creation", "Data cleanup is a separate process", "Acceptance does not mean",
                    "does not cancel renewal", "Use only synthetic data", "timeline PDFs", "IP addresses"])
        ] {
            let body = try section(language)
            for term in terms { XCTAssertTrue(body.contains(term), term) }
        }
    }
    #else
    func testBothLanguagesAndStudyScopeAreAvailableInTheAppBundle() throws {
        let url = try XCTUnwrap(Bundle.main.url(forResource: "woundlite", withExtension: "html"))
        let html = try String(contentsOf: url, encoding: .utf8)
        for text in ["WoundAILite TestFlight 隱私說明", "WoundAILite TestFlight Privacy Notice", "default-src 'none'",
                     "研究並保留服務帳號", "account deletion", "timeline PDF", "mailto:",
                     "不保存搜尋紀錄", "does not save search history",
                     "紙上標靶", "paper targets", "拍攝回呼時間", "capture callback time",
                     "參加 TestFlight 測試與同意研究上傳是兩個獨立選擇", "Joining TestFlight and agreeing to research uploads are separate choices",
                     "請只用合成資料回報問題", "Use synthetic material when reporting issues"] where !html.contains(text) {
            XCTFail("Missing disclosure: " + text)
        }
    }

    func testEachLanguageDistinguishesNewResearchPhotosFromExistingRecordRevisions() throws {
        let url = try XCTUnwrap(Bundle.main.url(forResource: "woundlite", withExtension: "html"))
        let html = try String(contentsOf: url, encoding: .utf8)
        let disclosures = [
            ("zh-Hant", ["請在「設定」查看「研究上傳」", "本版不會將新拍的照片或深度圖送往研究服務", "不支援新研究拍攝傳送", "新拍的照片與深度圖不會傳給研究服務",
                         "研究上傳仍開啟時", "關閉研究上傳也會停止這些修訂的傳送",
                         "研究同意說明仍為 2026-11-03.1",
                         "先前已上傳的紀錄仍可同步圈選與量測修訂", "仍可在設定中撤回研究",
                         "在支援新研究送件的版本，另行同意後"]),
            ("en", ["In Settings, look under Research uploads", "This version does not send new photos or depth maps to the research service", "does not support research uploads for new captures",
                    "new photos and depth maps are not sent to the research service", "and research uploads are still on",
                    "Turning off research uploads also stops these corrections from being sent",
                    "consent notice remains version 2026-11-03.1",
                    "outline and measurement corrections can still sync for previously uploaded records",
                    "You can still withdraw from research in Settings", "In builds that support new research submissions, separate consent"])
        ]
        for (language, expected) in disclosures {
            let start = try XCTUnwrap(html.range(of: "<section lang=\"\(language)\">")?.upperBound)
            let end = try XCTUnwrap(html.range(of: "</section>", range: start..<html.endIndex)?.lowerBound)
            let section = html[start..<end]
            for phrase in expected {
                XCTAssertTrue(section.contains(phrase), "Missing research scope in \(language): \(phrase)")
            }
        }
    }

    func testStorageLocationAndRetentionAreScopedInEachLanguage() throws {
        let url = try XCTUnwrap(Bundle.main.url(forResource: "woundlite", withExtension: "html"))
        let html = try String(contentsOf: url, encoding: .utf8)

        for (language, expected) in [
            ("zh-Hant", ["研究服務請求日誌可保留連線來源的原始 IP 位址",
                         "照片與深度側檔以 AES-GCM 加密", "存於 App 沙箱 JSON",
                         "在個人服務已開放的組建", "台灣（asia-east1）", "全球（global）", "預設日誌桶的項目保留 30 天",
                         "必要稽核日誌桶的項目保留 400 天", "歷史副本與備份完成處理的最長天數仍待確認"]),
            ("en", ["request logs for the research service can retain connecting IP addresses",
                    "Photographs and depth sidecars use AES-GCM", "outlines are sandboxed JSON",
                    "In builds where the personal service is available", "Taiwan (asia-east1)", "log buckets as global",
                    "default log bucket are retained for 30 days", "required audit log bucket are retained for 400 days",
                    "maximum time to finish processing all historical copies and backups is still being verified"])
        ] {
            let start = try XCTUnwrap(html.range(of: "<section lang=\"\(language)\">")?.upperBound)
            let end = try XCTUnwrap(html.range(of: "</section>", range: start..<html.endIndex)?.lowerBound)
            let section = html[start..<end]
            for disclosure in expected {
                XCTAssertTrue(section.contains(disclosure), "Missing disclosure in \(language): \(disclosure)")
            }
        }
    }
    #endif
}
