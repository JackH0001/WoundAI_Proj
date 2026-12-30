import XCTest
import UIKit
import SwiftUI
@testable import WoundLite

@MainActor final class LiteCaptureCopyTests: XCTestCase {
    private let en = LiteCaptureCopy(locale: Locale(identifier: "en_US"))
    private let zh = LiteCaptureCopy(locale: Locale(identifier: "zh_Hant_TW"))
    private func result() -> DepthAreaResult {
        DepthAreaResult(surfaceAreaCm2: 10.08, projectedAreaCm2: 9.91,
            volumeMl: nil, maxDepthMm: nil, coverage: 0.95, medianDistanceM: 0.3, tiltDeg: nil)
    }
    private func photo() -> UIImage {
        UIGraphicsImageRenderer(size: CGSize(width: 16, height: 16)).image { ctx in
            UIColor.orange.setFill(); ctx.fill(CGRect(x: 0, y: 0, width: 16, height: 16))
        }
    }
    func testFullWoundActionsExplainTheReturnPathAndFiveSlotsInBothLanguages() {
        let next = "請管理目前追蹤的傷口以騰出名額，再回來存入這次拍攝。"
        let offer = "查看 Plus：同時追蹤最多 5 處傷口"
        XCTAssertEqual(zh.text(next), next)
        XCTAssertEqual(zh.text(offer), offer)
        XCTAssertEqual(en.text(next), "Manage the wounds you track to free a slot, then return to save this capture.")
        XCTAssertEqual(en.text(offer), "View Plus: track up to 5 wounds at a time")
    }
    func testPairedResourcesPreservePlaceholdersAndChinese() throws {
        func table(_ language: String) throws -> [String:String] {
            let url = try XCTUnwrap(Bundle.main.url(forResource: "LiteCapture", withExtension: "strings", subdirectory: nil, localization: language))
            return try XCTUnwrap(PropertyListSerialization.propertyList(from: Data(contentsOf: url), format: nil) as? [String:String])
        }
        let a = try table("en"), b = try table("zh-Hant")
        let complexOutlineNotice = "雲端無法傳回完整輪廓，這次未計入成功辨識次數。可在這張照片上圈選，或重新拍攝。"
        XCTAssertNotNil(a[complexOutlineNotice])
        XCTAssertNotNil(b[complexOutlineNotice])
        XCTAssertEqual(a["這筆辨識已停止續傳。可在原照片上圈選傷口，再存入紀錄。"],
                       "This analysis has stopped. You can outline the wound on the original photo and save the record.")
        XCTAssertEqual(a["送出此筆照片供服務辨識"], "Send this saved photo for analysis")
        XCTAssertNotNil(a["無法核對這筆服務紀錄。請先重讀本機服務紀錄。"])
        XCTAssertEqual(a["都不符合，改用手動圈選"], "None of these fit. Draw an outline")
        XCTAssertEqual(b["都不符合，改用手動圈選"], "都不符合，改用手動圈選")
        XCTAssertEqual(a[LiteRecognitionAccountMismatch.message],
                       "Switch back to the original Personal Service account to continue with this photo.")
        XCTAssertEqual(a["核對雲端收據（不傳照片）"], "Check cloud receipt without sending the photo")
        XCTAssertEqual(a["選擇要繼續的拍攝"], "Choose a capture")
        XCTAssertEqual(a["關閉清單"], "Close list")
        XCTAssertEqual(en.format("照片 %@", "2"), "Photo 2")
        XCTAssertEqual(zh.format("照片 %@", "2"), "照片 2")
        let savedRequest = "手機已保存本人申請。請到設定的「服務登入、訂閱與刪帳」查看下一步。收到核對完成通知後再登入。"
        XCTAssertEqual(b[savedRequest], savedRequest)
        XCTAssertEqual(a[savedRequest], "Your request is saved on this phone. Open Settings → Sign-in, subscriptions and account deletion for next steps. Sign in again after you receive confirmation.")
        let queryUnavailable = "暫時無法確認辨識進度。請稍後再查詢，查詢不會重送照片。"
        XCTAssertEqual(b[queryUnavailable], queryUnavailable)
        XCTAssertEqual(a[queryUnavailable], "We couldn't check the analysis status. Try again later. Checking won't resend your photo.")
        XCTAssertEqual(a.count, 206); XCTAssertEqual(Set(a.keys), Set(b.keys))
        for (key, value) in a {
            XCTAssertEqual(b[key],key); XCTAssertFalse(value.isEmpty)
            XCTAssertEqual(key.components(separatedBy: "%@").count,value.components(separatedBy: "%@").count)
            XCTAssertFalse(value.unicodeScalars.contains { (0x4E00...0x9FFF).contains($0.value) },key)
        }
    }
    func testSaveProgressAndRetryNameTheActionInBothLanguages() {
        let saving = "正在確認傷口名額並存入紀錄…"
        let roster = "正在讀取追蹤名單…"
        let retry = "暫時無法確認追蹤名額。這次拍攝仍在，可稍後再按「存入紀錄」。"
        XCTAssertEqual(zh.text(saving), saving)
        XCTAssertEqual(zh.text(roster), roster)
        XCTAssertEqual(en.text(saving), "Checking your wound limit and saving…")
        XCTAssertEqual(en.text(roster), "Reading your tracked wounds…")
        for copy in [en, zh] {
            XCTAssertTrue(copy.message(retry).contains(copy.text("存入紀錄")))
        }
    }
    func testPersonalAnalysisNoticeMatchesInstalledResearchScopeInBothLanguages() {
        let en = LiteCaptureCopy(locale: Locale(identifier: "en_US"), presentation: .sandbox)
        let zh = LiteCaptureCopy(locale: Locale(identifier: "zh_Hant_TW"), presentation: .sandbox)
        if LiteNativeBuild.includesService,
           Bundle.main.object(forInfoDictionaryKey: "LiteResearchCaptureEnabled") as? String != "YES" {
            XCTAssertTrue(en.personalAnalysisNotice.contains("paper targets or artificial models"))
            XCTAssertTrue(zh.personalAnalysisNotice.contains("紙上標靶或人造模型"))
            XCTAssertTrue(en.personalAnalysisNotice.contains("only this photo is sent"))
            XCTAssertTrue(en.personalAnalysisNotice.contains("The depth map stays on your device."))
            XCTAssertTrue(en.personalAnalysisNotice.contains("does not send new photos or depth maps to the research service"))
            XCTAssertTrue(zh.personalAnalysisNotice.contains("僅送出這張照片"))
            XCTAssertTrue(zh.personalAnalysisNotice.contains("深度圖留在手機"))
            XCTAssertTrue(zh.personalAnalysisNotice.contains("不會將新拍的照片或深度圖送往研究服務"))
            return
        }
        XCTAssertEqual(en.personalAnalysisNotice, "Send only photos of paper targets or artificial models. Personal cloud analysis sends this photo and checks your allowance. You can also trace the outline on your device. Research upload requires separate consent.")
        XCTAssertEqual(zh.personalAnalysisNotice, "請只送出紙上標靶或人造模型的照片。個人雲端辨識會傳送這張照片並核對您的額度。您也可以在手機上自行圈選。研究上傳須另行同意。")
    }
    func testVerifiedProductionAndSandboxHaveSeparateCopyInBothLanguages() throws {
        for language in ["en", "zh-Hant"] {
            let english = language == "en"
            let locale = Locale(identifier: language)
            let store = LiteCaptureCopy(locale: locale, presentation: .production)
            let beta = LiteCaptureCopy(locale: locale, presentation: .sandbox)
            let unresolved = LiteCaptureCopy(locale: locale, presentation: .unverified)
            let research = LiteResearchCopy(locale: locale)
            XCTAssertNil(store.presentation.consentWarning)
            let caution = try XCTUnwrap(beta.presentation.consentWarning)
            XCTAssertTrue(research.text(caution).contains(english ? "Do not photograph or upload" : "請勿拍攝或上傳"))
            let warning = try XCTUnwrap(unresolved.presentation.consentWarning)
            XCTAssertTrue(research.text(warning).contains(english ? "not been verified" : "尚未確認"))
            XCTAssertEqual(unresolved.personalAnalysisNotice, research.text(warning))
            XCTAssertTrue(store.personalAnalysisNotice.contains(english ? "only this photo is sent" : "僅送出這張照片"))
            XCTAssertTrue(store.personalAnalysisNotice.contains(english ? "depth map stays" : "深度圖留在手機"))
            let limited = LiteResearchCopy.limitedCaptureNotice != nil
            XCTAssertEqual(store.personalAnalysisNotice.contains(english ? "does not send new photos" : "不會將新拍的照片"), limited)
            XCTAssertEqual(store.personalAnalysisNotice.contains(english ? "separate consent" : "另行同意"), !limited)
            for inCamera in [false, true] {
                let hint = store.captureHint(inCamera: inCamera)
                XCTAssertTrue(hint.contains(english ? "wound" : "傷口"))
                XCTAssertTrue(beta.captureHint(inCamera: inCamera).contains(english ? "paper target" : "紙上標靶"))
                XCTAssertTrue(unresolved.captureHint(inCamera: inCamera).contains(english ? "Do not photograph" : "請勿拍攝"))
                for term in ["標靶", "人造模型", "真人傷口", "測試", "paper target", "artificial model", "beta", "Sandbox"] {
                    XCTAssertFalse((hint + store.personalAnalysisNotice).contains(term))
                }
            }
        }
    }

    func testCaptureGuidanceMatchesBuildForBothLanguages() {
        #if WOUND_LITE_STORE_DISTRIBUTION
        XCTAssertEqual(LitePresentationScope.initial, .unverified)
        #elseif WOUND_LITE_NATIVE_SANDBOX
        XCTAssertEqual(LitePresentationScope.initial, .sandbox)
        #else
        XCTAssertEqual(LitePresentationScope.initial, .local)
        #endif
        for insideCamera in [false, true] {
            let english = en.captureHint(inCamera: insideCamera)
            let chinese = zh.captureHint(inCamera: insideCamera)
            XCTAssertEqual(english.contains("only a paper target or an artificial model"), LitePresentationScope.initial == .sandbox)
            XCTAssertEqual(chinese.contains("只拍攝紙上標靶或人造模型"), LitePresentationScope.initial == .sandbox)
            XCTAssertTrue(english.contains("25–40 cm")); XCTAssertTrue(chinese.contains("25–40 公分"))
        }
    }
    func testConfirmationPreservesActualNameLocationAndSelection() throws {
        let location = LiteWoundLocation(side: "right", site: "heel")
        let group = LiteWoundGroup(id: "original-id",name: "新增傷口 %@\n原名",location: location)
        let target = try XCTUnwrap(LiteWoundSaveTarget.resolve(addingNew:false,selectedID:group.id,entered:.init(side:"left",site:"heel"),groups:[group]))
        let before = target
        XCTAssertTrue(en.confirmation(target).contains(group.name))
        XCTAssertTrue(en.confirmation(target).contains("Right, Heel"))
        XCTAssertEqual(zh.confirmation(target),target.confirmationMessage)
        XCTAssertEqual(target,before)
        let new = try XCTUnwrap(LiteWoundSaveTarget.resolve(addingNew:true,selectedID:group.id,entered:location,groups:[group]))
        XCTAssertTrue(en.confirmation(new).hasPrefix("Wound: New wound"))
        XCTAssertEqual(new.name,"新增傷口"); XCTAssertTrue(new.woundID.isEmpty)
        XCTAssertNil(LiteWoundSaveTarget.resolve(addingNew:true,selectedID:"",entered:.init(side:"",site:""),groups:[]))
    }
    func testMissingDepthTranslationRetainsCaptureAndCannotSaveOrClear() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:folder) }
        try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true)
        let store = LiteStore(fileURL: folder.appendingPathComponent("records.json"))
        let vm = LiteMeasureVM(captureParticipation: { nil })
        XCTAssertEqual(en.text(vm.captureButtonTitle(for: .production)), "Photograph wound")
        XCTAssertEqual(en.text(vm.captureButtonTitle(for: .sandbox)), "Photograph test target")
        XCTAssertEqual(en.text(vm.captureButtonTitle(for: .unverified)), "Take a new photo")
        _ = await vm.ingest(photo(),depth:nil)
        let bytes = try XCTUnwrap(vm.captureJPEG), note = try XCTUnwrap(vm.note)
        for copy in [en,zh,en] {
            XCTAssertFalse(copy.message(note).isEmpty)
            XCTAssertNil(vm.finishSavedCapture(in:store))
            XCTAssertEqual(vm.captureJPEG,bytes); XCTAssertEqual(vm.note,note)
            XCTAssertNil(vm.depth); XCTAssertNil(vm.estimate); XCTAssertNil(vm.cloudBinding)
        }
        XCTAssertEqual(en.text(vm.captureButtonTitle(for: .initial)),"Retake photo")
        XCTAssertTrue(en.message(note).contains("has no LiDAR depth")); XCTAssertTrue(store.records.isEmpty)
    }
    func testMismatchedDepthRemainsUnboundAfterRenderingError() async throws {
        let vm = LiteMeasureVM(captureParticipation: { nil })
        let depth = DepthCapture(map: Array(repeating: 0.3,count:64),width:8,height:8,fx:8,fy:8,cx:4,cy:4,
            refWidth:8,refHeight:8,accuracy:"absolute",filtered:false,rgbWidth:16,rgbHeight:16,sourceExifOrientation:6)
        _ = await vm.ingest(photo(),depth:depth) // upright photo / rotated depth
        let note = try XCTUnwrap(vm.note), bytes = try XCTUnwrap(vm.captureJPEG)
        XCTAssertTrue(en.message(note).contains("could not be matched"))
        XCTAssertEqual(zh.message(note),note); XCTAssertEqual(vm.captureJPEG,bytes)
        XCTAssertNil(vm.depth); XCTAssertNil(vm.estimate); XCTAssertNil(vm.cloudBinding)
    }
    func testQualityMessagesRetainNumbersAndNeverReplaceMissingWithZero() {
        var e = result(); let original = liteVerdict(e)
        XCTAssertTrue(original.usable)
        XCTAssertTrue(en.projection(e).contains("9.91 cm²")); XCTAssertTrue(en.projection(e).contains("30 cm"))
        XCTAssertTrue(en.projection(e).contains("95%")); XCTAssertFalse(en.projection(e).contains("95%%"))
        XCTAssertTrue(original.warnings.allSatisfy { en.message($0) != $0 })
        XCTAssertEqual(liteVerdict(e).warnings,original.warnings)
        for fault in 0..<4 {
            e = result()
            switch fault { case 0:e.surfaceAreaCm2 = .nan; case 1:e.medianDistanceM = 0.2; case 2:e.coverage = 0.3; default:e.surfaceAreaCm2 = 15 }
            let v = liteVerdict(e); XCTAssertFalse(v.usable)
            XCTAssertNotNil(v.blocker); XCTAssertNotEqual(en.message(v.blocker!),v.blocker!)
        }
        XCTAssertTrue(en.text("本次沒有可提供的深度／體積參考值，不以零代替。").contains("not shown as zero"))
        XCTAssertTrue(en.text("通過方向、尺寸及深度覆蓋檢查，只表示資料具備計算條件，並不保證深度與照片在每一處都精確對齊。").contains("does not guarantee"))
    }
    func testUnknownErrorsAreNotRewrittenAsSuccessOrNewConsent() {
        let custom = "UNKNOWN_CAPTURE: 使用者名稱 %@；未確認"
        XCTAssertEqual(en.message(custom),custom)
        let known = "有 3 筆拍攝尚待核對。請解鎖後點「重新核對本機拍攝」。"
        XCTAssertTrue(en.message(known).contains("3 captures"))
        XCTAssertEqual(en.message("prefix " + known),"prefix " + known)
        XCTAssertTrue(en.message("已套用個人服務圈選。請確認邊界後存入紀錄；這次辨識不代表同意研究或已上傳研究資料。").contains("does not imply research consent"))
        XCTAssertTrue(en.message("此操作無法復原，不退還已使用的辨識額度，也不會撤回已傳送的研究資料。服務回執仍保留供核對。").contains("not withdrawn"))
    }
    func testPausedContinuationNamesTheVisibleActionInBothLanguages() throws {
        let id = String(repeating: "a", count: 32)
        var row = LiteServiceRecord(captureID: id, operation: id, origin: "https://service.invalid",
                                    installation: "synthetic", imageSHA256: String(repeating: "b", count: 64),
                                    width: 16, height: 16)
        row.note = "ready"
        row.next = "run"
        XCTAssertEqual(LiteNativeSession.SavedRecordAction(displayed: row), .status)
        let query = LiteNativeSession.SavedRecordAction.status.rawValue
        XCTAssertTrue(zh.message(row.message).contains("「" + zh.text(query) + "」"))
        XCTAssertTrue(en.message(row.message).contains("“" + en.text(query) + "”"))
        row.dispatchAccountSHA256 = String(repeating: "c", count: 64)
        let button = LiteNativeSession.SavedRecordAction.send.rawValue
        for (note, next) in [("local", "prepare"), ("ready", "prepare"), ("ready", "run"),
                             ("recovering", "recover"), ("recovering", "prepare"), ("resubmitting", "resubmit")] {
            row.note = note
            row.next = next
            let before = row
            XCTAssertEqual(LiteNativeSession.SavedRecordAction(displayed: row), .send)
            XCTAssertTrue(zh.message(row.message).contains("「" + zh.text(button) + "」"), row.message)
            XCTAssertTrue(en.message(row.message).contains("“" + en.text(button) + "”"), row.message)
            XCTAssertEqual(row, before)
            XCTAssertFalse(row.canResubmit)
        }
        for (note, next) in [("quota", "prepare"), ("capacity", "prepare"), ("unavailable", "status"),
                             ("checking", "status"), ("pending", "status"), ("expired", "none"),
                             ("rejected", "none"), ("review", "none"), ("reservationExpired", "none")] {
            row.note = note
            row.next = next
            XCTAssertFalse(row.message.contains(button))
            XCTAssertFalse(en.message(row.message).contains(en.text(button)))
        }
    }

    func testRenderingServiceStateDoesNotChangeOperationDeadlineOrResubmitEligibility() throws {
        var r = LiteServiceRecord(captureID:String(repeating:"a",count:32),operation:String(repeating:"a",count:32),origin:"https://service.invalid",installation:"synthetic",imageSHA256:String(repeating:"b",count:64),width:16,height:16)
        r.retryAt = 1794379000
        for note in ["local","pending","quota","capacity","unavailable","expired","rejected","reservationExpired","cancelled","review"] {
            r.note = note
            let before = r, encoded = try JSONEncoder().encode(r), allowed = r.canResubmit
            XCTAssertNotEqual(en.message(r.message),r.message)
            XCTAssertEqual(zh.message(r.message),r.message)
            XCTAssertEqual(r,before); XCTAssertEqual(try JSONDecoder().decode(LiteServiceRecord.self,from:encoded),r)
            XCTAssertEqual(r.canResubmit,allowed); XCTAssertFalse(r.canResubmit,"A message must not authorize a new operation")
        }
    }
    func testResultCardRendersBothLanguagesWithoutChangingEstimate() throws {
        let e = result()
        for locale in [Locale(identifier:"en_US"), Locale(identifier:"zh_Hant_TW")] {
            let view = LiteResultCard(e:e,verdict:liteVerdict(e)).padding().frame(width:393).background(Color.white)
                .environment(\.locale,locale).environment(\.colorScheme,.light)
            let renderer = ImageRenderer(content:view); renderer.scale = 2
            let image = try XCTUnwrap(renderer.uiImage)
            XCTAssertGreaterThan(image.size.height,150)
            let attachment = XCTAttachment(image:image); attachment.name = "capture-result-"+locale.identifier
            attachment.lifetime = .keepAlways; add(attachment)
        }
        XCTAssertEqual(e.surfaceAreaCm2,10.08); XCTAssertEqual(e.coverage,0.95); XCTAssertNil(e.maxDepthMm)
    }
}
