import Combine
import SwiftUI
import UIKit

/**
 民眾版量測流程：拍照（LiDAR）→ 輪廓（雲端辨識或手動圈選）→ 深度幾何 → 結果。

 主數字＝LiDAR 輔助表面積估算；品質不足直接不給數字。
 所有重計算（影像正規化、深度估算）都在背景緒——醫療版 2026-08-18 的
 「畫面凍住 10 秒」教訓，這裡從第一天就不犯。
 */
@MainActor
final class LiteMeasureVM: ObservableObject {
    private(set) var native: LiteNativeSession?
    private let captureParticipation: @MainActor () -> LiteCaptureResearchScope?
    init(native: LiteNativeSession? = nil, captureParticipation: @escaping @MainActor () -> LiteCaptureResearchScope? = {
        try? LiteCaptureResearchScope.capture(server: AppSettings.backendURL(), consent: LitePrefs.researchConsent == true)
    }) {
        self.native = native
        self.captureParticipation = captureParticipation
    }
    /// Candidate startup prepares one session per scene. A photo already in
    /// progress keeps the workflow selected at capture, even if setup finishes.
    func attachNativeSession(_ session: LiteNativeSession?) {
        if native == nil { native = session }
    }
    var usesServiceDraft: Bool { draftIdentity != nil }
    @Published private(set) var draft: LiteCaptureDraft?
    /// Invalidate the prior wound selection only after a different draft was actually opened.
    @Published private(set) var draftSwitchCount = 0
    @Published private(set) var pendingCaptures: [LiteCaptureDraftSummary] = []
    func latestUnfinished(in store: LiteStore) -> LiteCaptureDraftSummary? {
        guard image == nil, !busy, !store.needsReload else { return nil }
        return pendingCaptures.first { item in
            !store.retiredCaptureIDs.contains(item.id) && !store.records.contains(where: { $0.id == item.id })
        }
    }
    @Published var showRecognitionAccount = false
    struct ManualEditor: Identifiable {
        let id = UUID()
        let image: UIImage
        let polygons: [[[Int]]]
        fileprivate let generation: Int
        fileprivate let draftID: String?
        fileprivate let revision: Int?
    }
    @Published var manualEditor: ManualEditor?
    @Published private(set) var manualSaveProblem: String?
    private var recognitionAwaitingTap: Int?
    // Presentation only. Returning from sign-in never grants permission to send a photo.
    private var recognitionReturnAccountGeneration: Int?
    private static let recognitionSignInPrompt = "請先開啟個人服務完成登入。回到量測後，可用同一張照片繼續辨識。"
    private static let pendingRegistrationPrompt = "請續接裝置登記並登入，完成後會回到這張照片。"
    private static let unreadableRegistrationPrompt = "暫時無法讀取這部裝置的登記。請解鎖後再點辨識，或先在手機圈選。"
    @Published private(set) var serviceResult: LiteServiceRecord?
    // Confirmed service records are validated before publication. Use the same
    // pixel-space outlines for the button and the durable draft update.
    private var savedAnalysisContours: [[[Int]]] {
        guard let result = serviceResult?.reply?.result else { return [] }
        return result.wound_polygons.compactMap { contour in
            let pixels = contour.map { $0.map { Int($0.rounded(.down)) } }
            guard DepthCapture.polygonsFit([pixels], width: imageW, height: imageH),
                  var previous = pixels.last else { return nil }
            var twiceArea = 0
            for point in pixels {
                twiceArea += previous[0] * point[1] - point[0] * previous[1]
                previous = point
            }
            return twiceArea == 0 ? nil : pixels
        }
    }

    var canOfferSavedOutline: Bool {
        serviceResult?.note == "confirmed" && (resultApplicationPending || hasManualContour || polys.isEmpty)
            && !savedAnalysisContours.isEmpty
    }

    private func showEmptyAnalysisResult() {
        verifiedTargets = nil
        presentedTargets = nil
        resultApplicationPending = false
        note = "未找到可用圈選；照片與深度已保留，可自行圈選。"
    }

    private var targetAccountChanges: AnyCancellable?
    @Published private var verifiedTargets: LiteContourTargets?
    @Published var presentedTargets: LiteContourTargets?
    var availableTargets: LiteContourTargets? {
        guard let targets = verifiedTargets, let draft, savedId == nil,
              !draftNeedsReload, !serviceUnreadable, manualEditor == nil,
              targets.captureID == draft.id, targets.revision == draft.revision,
              targets.accountGeneration == native?.identity.generation,
              targets.operation == serviceResult?.operation,
              targets.resultHash == serviceResult?.reply?.receipt?.result_sha256 else { return nil }
        return targets
    }
    @Published private(set) var draftNotice: String?
    @Published private(set) var serviceUnreadable = false
    @Published private(set) var draftNeedsReload = false
    @Published private(set) var resultApplicationPending = false
    private var draftIdentity: (UUID, Date)?
    private var draftResearchPin: LiteResearchCapturePin?
    private weak var recordStore: LiteStore?
    private var latestDraftRead = UUID()
    @Published var image: UIImage?
    /// The exact normalized JPEG used by the cloud and the local RGB-D sidecar.
    private(set) var captureJPEG: Data?
    @Published var polys: [[[Int]]] = []
    @Published var imageW = 0
    @Published var imageH = 0
    @Published var depth: DepthCapture?
    @Published var estimate: DepthAreaResult?
    @Published private var captureBusy = false
    @Published private var queryingRecognitionStatus = false
    var busy: Bool { captureBusy || queryingRecognitionStatus }
    var canEditOutline: Bool { !captureBusy && (!usesServiceDraft || draft != nil) }
    var activityHint: String {
        queryingRecognitionStatus && !captureBusy ? "正在核對個人雲端辨識…" : busyHint
    }
    @Published var busyHint = ""
    @Published var note: String?
    @Published var savedId: String?
    @Published var uploadMessage: String?
    /// 輪廓來源（存進紀錄）："manual" / "cloud"
    @Published var source = "manual"
    /// 這張影像在 lite/segment 落地後的 image_id（lay label 回收的綁定鍵）。
    private(set) var cloudImageId: String?
    private(set) var cloudBinding: LiteCloudBinding?
    var hasManualContour: Bool { userEdited }
    /// 雲端當時有沒有給出輪廓（lay label 的 source 語意：有→edited、無→manual）。
    private(set) var contourOrigin = LiteContourOrigin.manual
    private var cloudHadPolys = false
    /// 是否真的改過輪廓。AI 量測也可同步，但不可當成人工標註。
    private var userEdited = false
    private var gen = 0

    func captureButtonTitle(for presentation: LitePresentationScope) -> String {
        image == nil ? presentation.firstPhotoTitle : "重新拍攝"
    }

    /// Clear only after the durable index contains this capture. Pending sync belongs
    /// to the store, not this transient screen, and survives navigation/relaunch.
    func finishSavedCapture(in store: LiteStore) -> String? {
        guard !busy, let id = savedId,
              store.records.contains(where: { $0.id == id }) else { return nil }
        clearCapture()
        return id
    }

    private func clearCapture() {
        gen += 1
        draftNeedsReload = false; resultApplicationPending = false
        image = nil; captureJPEG = nil; depth = nil; polys = []
        imageW = 0; imageH = 0; estimate = nil
        busyHint = ""; note = nil; uploadMessage = nil; savedId = nil
        cloudImageId = nil; cloudBinding = nil; cloudHadPolys = false
        showRecognitionAccount = false
        draft = nil; serviceResult = nil; draftIdentity = nil; serviceUnreadable = false
        draftResearchPin = nil
        userEdited = false; source = "manual"; contourOrigin = .manual
    }

    /// 長邊 ≤2048＋方向烘進像素（與醫療版 `normalizeForBackend` 同規則；
    /// 座標空間正確性的前提，詳見該處註解）。
    nonisolated static func normalize(_ img: UIImage, maxDim: CGFloat = 2048) -> UIImage {
        let pw = CGFloat(img.cgImage?.width ?? Int(img.size.width))
        let ph = CGFloat(img.cgImage?.height ?? Int(img.size.height))
        let needRedraw = img.imageOrientation != .up || max(pw, ph) > maxDim
        if !needRedraw { return img }
        let dw = img.size.width, dh = img.size.height
        let sc = min(1, maxDim / max(dw, dh))
        let target = CGSize(width: (dw * sc).rounded(), height: (dh * sc).rounded())
        let fmt = UIGraphicsImageRendererFormat()
        fmt.scale = 1
        return UIGraphicsImageRenderer(size: target, format: fmt).image { _ in
            img.draw(in: CGRect(origin: .zero, size: target))
        }
    }

    /// 拍照回來：先核對 RGB-D，再保存候選版草稿或走既有輪廓流程。
    /// - Returns: false＝立即開手動圈選；true＝留在量測頁選擇下一步。
    func ingest(_ raw: UIImage, depth d: DepthCapture?) async -> Bool {
        guard !busy, unsavedPairID == nil else { return true }
        let native = self.native
        let researchScope = captureParticipation()
        gen += 1
        draftNeedsReload = false; resultApplicationPending = false
        captureBusy = true
        busyHint = "影像處理中…"
        defer { captureBusy = false }
        savedId = nil
        draft = nil; serviceResult = nil; draftNotice = nil; serviceUnreadable = false
        draftIdentity = native == nil ? nil : (UUID(), Date())
        draftResearchPin = nil
        if let researchScope, let delivery = native?.researchDelivery {
            draftResearchPin = await delivery.pin(researchScope)
        }
        uploadMessage = nil
        note = nil
        estimate = nil
        polys = []
        cloudImageId = nil
        cloudBinding = nil
        cloudHadPolys = false
        source = "manual"; contourOrigin = .manual
        userEdited = false
        let capture = await Task.detached(priority: .userInitiated) {
            let image = Self.normalize(raw)
            return (image, image.jpegData(compressionQuality: 0.92))
        }.value
        let work = capture.0
        captureJPEG = capture.1
        image = work
        imageW = work.cgImage?.width ?? Int(work.size.width)
        imageH = work.cgImage?.height ?? Int(work.size.height)
        depth = nil
        guard var dd = d else {
            note = "⚠ 這張照片沒有取得 LiDAR 深度，無法量測。請重拍（勿遮擋鏡頭旁的 LiDAR 感測器）。"
            return true   // 沒深度就不必進圈選——圈了也算不出來
        }

        // Check the delivered pair before binding a fresh camera map to the
        // normalized JPEG. Existing dimensions must not be silently replaced.
        guard let orientation = DepthCapture.exifOrientation(raw.imageOrientation),
              dd.sourceExifOrientation == Int(orientation.rawValue),
              dd.geometryIssue(imageW: imageW, imageH: imageH, requireOrientation: true) == nil else {
            note = "照片、深度或相機校正資料無法對應，未送出辨識或計算。請重新拍攝。"
            return true
        }
        dd.rgbWidth = imageW
        dd.rgbHeight = imageH
        depth = dd
        if let native {
            do {
                guard let jpeg = captureJPEG, let (id, date) = draftIdentity else { throw LiteServiceFailure.missingImage }
                draft = try await native.captures.create(jpeg: jpeg, depth: dd, id: id, now: date, researchPin: draftResearchPin)
                note = "照片與原始深度已保存在手機，尚未傳送。可選擇個人雲端辨識，或自行圈選後存入紀錄。"
            } catch {
                note = "照片與深度尚未完整保存，未送出辨識。請保留此畫面並重試保存。"
            }
            return true
        }

        // 輪廓來源優先序（2026-08-18 規劃）：
        //   ① 地端模型（成熟上線後把 .mlmodel 丟進 WoundLite/Models/ 即自動啟用，離線可用）
        //   ② 雲端辨識（研究同意＋連線設定）
        //   ③ 手動圈選（永遠可用的保底，也是①②結果的微調入口）
        if LiteLocalSeg.available {
            busyHint = "本地辨識中…"
            if let local = await LiteLocalSeg.segment(work) {
                let picked = Self.centerWound(local, w: imageW, h: imageH)
                if !picked.isEmpty {
                    polys = picked
                    source = "local"; contourOrigin = .local
                    note = "已由裝置端模型自動圈選（未連網）。可用「修正圈選」微調。"
                    await runEstimate()
                    return true
                }
            }
        }
        if !LiteNativeBuild.includesService, let researchScope,
           researchScope.permits(server: AppSettings.backendURL(), consent: LitePrefs.researchConsent == true) {
            busyHint = "雲端辨識中…（約數秒）"
            switch await liteCloudSegment(work, depth: dd, researchScope: researchScope) {
            case .ok(let cloud, let stored, let route, let contract, let raw, let receipt):
                cloudHadPolys = !cloud.isEmpty
                // Debug 組建把路由與輪廓數直接掛在畫面上：route 說出後端走哪條路、
                // 「後端 N・解析 M」不一致＝客戶端解析問題——兩種病一眼分開。
                var dbg: String? = nil
                #if DEBUG
                dbg = "🔧 route=\(route ?? "—")・後端輪廓 \(raw)・解析成功 \(cloud.count)"
                #endif
                let picked = Self.centerWound(cloud, w: imageW, h: imageH)
                if !picked.isEmpty {
                    polys = picked
                    source = "cloud"
                    contourOrigin = .cloud(route: route, contract: contract)
                    var lines: [String] = []
                    if cloud.count > 1 {
                        lines.append("已自動取畫面中央的傷口（偵測到 \(cloud.count) 處，其餘忽略）。可用「修正圈選」微調。")
                    }
                    // 據實告知有沒有上傳——同意分流講給人聽才有意義（後端 stored 欄位）。
                    if let status = LiteStorageReceipt.message(imageStored: stored, receipt: receipt) {
                        lines.append(status + "可於設定停止未來上傳。")
                    }
                    if let d = dbg { lines.append(d) }
                    note = lines.isEmpty ? nil : lines.joined(separator: "\n")
                    await runEstimate()
                    return true
                }
                // 空輪廓時後端照樣落地（同意者）——難例正是研究最需要的樣本，
                // 而「有沒有上傳」必須據實告知，不因辨識失敗而略過。
                var msg = "雲端未辨識到傷口，請手動圈選。"
                if let status = LiteStorageReceipt.message(imageStored: stored, receipt: receipt) { msg += status }
                if let d = dbg { msg += "\n" + d }
                note = msg
                return false
            case .softFail(let message):
                // 429 配額／人臉退件：不是錯誤，是流程分流。訊息照後端的說法給。
                note = message
                return false
            case .hardFail:
                note = "雲端辨識未成功（連線或服務問題），請手動圈選傷口。"
                return false
            }
        }
        return false   // 未同意研究 → 一律手動，資料不離機
    }

    /// Reconcile this installation's saved and retired drafts without starting service work.
    func reloadDrafts(in store: LiteStore) async {
        recordStore = store
        guard let native else { return }
        let request = UUID()
        latestDraftRead = request
        guard store.confirmCaptureIndex() else {
            pendingCaptures = []
            draftNotice = "請先完整重讀紀錄，再恢復尚未存入的拍攝；原始檔案保留。"
            return
        }
        do {
            let saved = Set(store.records.map(\.id))
            let inventory = try await native.captures.inventory(saved: saved, retired: store.retiredCaptureIDs)
            var unresolved = inventory.unresolvedCount
            for id in inventory.needsFinalization {
                guard request == latestDraftRead else { return }
                do {
                    if let value = try await native.captures.unfinishedDraft(id) {
                        try await finalizeDraft(value, in: store)
                    }
                } catch { unresolved += 1 }
            }
            guard request == latestDraftRead else { return }
            guard store.confirmCaptureIndex() else { throw LiteServiceFailure.invalidState }
            let excluded = store.retiredCaptureIDs.union(store.records.map(\.id))
            pendingCaptures = inventory.pending.filter { !excluded.contains($0.id) }
            draftNotice = unresolved == 0 ? nil : "有 \(unresolved) 筆拍攝尚待核對。請解鎖後點「重新核對本機拍攝」。"
        } catch {
            if request == latestDraftRead {
                pendingCaptures = []
                draftNotice = store.needsReload ? store.storageError : "拍攝清單暫時無法核對。請解鎖後重讀；原檔保留。"
            }
        }
    }

    func retryDraftSave() async {
        guard let native, !busy, draft == nil, let jpeg = captureJPEG, let depth,
              let (id, date) = draftIdentity else { return }
        guard recordStore?.captureCanResume(id.uuidString) != false else {
            note = "這次拍攝已捨棄或紀錄尚待核對，未重新存入。"
            return
        }
        captureBusy = true; busyHint = "正在保存照片與深度…"; defer { captureBusy = false }
        do {
            draft = try await native.captures.create(jpeg: jpeg, depth: depth, id: id, now: date, researchPin: draftResearchPin)
            note = "照片與原始深度已保存在手機，尚未傳送。"
        } catch { note = "仍未完成本機保存，未送出照片。請保留此畫面。" }
    }

    var hasUnstoredCapture: Bool { image != nil && draft == nil && savedId == nil }

    /// Only a validated native RGB-D pair awaiting its first durable write blocks
    /// replacement. Invalid depth still permits retakes, as does legacy local mode.
    var unsavedPairID: String? {
        guard hasUnstoredCapture, depth != nil else { return nil }
        return draftIdentity?.0.uuidString
    }

    @discardableResult
    func restoreDraft(_ id: String, in store: LiteStore, pending scope: LitePendingCaptureScope? = nil,
                      operation: String? = nil) async -> Bool {
        recordStore = store
        guard let native, !busy, unsavedPairID == nil,
              store.captureCanResume(id), !store.records.contains(where: { $0.id == id }),
              scope == nil || !hasUnstoredCapture else { return false }
        captureBusy = true; busyHint = "正在讀回原拍攝…"; defer { captureBusy = false }
        do {
            let value = try await native.captures.load(id)
            guard value.savedRecordID == nil, let img = UIImage(data: value.jpeg) else { throw LiteServiceFailure.invalidState }
            let d = try value.depth()
            if let scope, (try? await native.identity.savedResearchContext()) != scope.context { return false }
            var journal: LiteServiceRecord?, unreadable = false
            do {
                journal = try await readRecognitionRecord(native, draft: value, width: d.rgbWidth, height: d.rgbHeight)
            }
            catch { unreadable = true }
            if let scope {
                guard let journal, journal.operation == operation, scope.contains(journal),
                      scope.isCurrent(in: native), !Task.isCancelled else { return false }
            }
            guard store.captureCanResume(id), !store.records.contains(where: { $0.id == id }) else { return false }
            gen += 1
            draftNeedsReload = false; resultApplicationPending = false
            if draft?.id != value.id { draftSwitchCount += 1 }
            image = img; captureJPEG = value.jpeg; depth = d
            imageW = d.rgbWidth; imageH = d.rgbHeight
            polys = value.polygons; source = value.source; contourOrigin = value.origin
            userEdited = value.manuallyEdited; draft = value; serviceResult = journal
            serviceUnreadable = unreadable; draftIdentity = (UUID(uuidString: value.id)!, value.createdAt)
            savedId = nil; cloudImageId = nil; cloudBinding = nil; cloudHadPolys = false
            estimate = nil; uploadMessage = nil
            if unreadable {
                note = "照片、深度與圈選已讀回；辨識回執無法核對，已停止雲端續傳。可繼續自行圈選並存入手機，原回執保留。"
            } else if let journal, journal.next == "none", journal.note == "review" {
                note = "這筆辨識已停止續傳。可在原照片上圈選傷口，再存入紀錄。"
            } else if let journal, journal.requiresManualStatusCheck || (journal.next == "none" && journal.note != "confirmed") {
                note = journal.message
            } else {
                note = journal?.continuationPrompt ?? "已讀回尚未存入紀錄的拍攝；照片、深度與圈選保留，未重新送出辨識。"
            }
            if !polys.isEmpty { await runEstimate() }
            if !unreadable, journal?.note == "confirmed" {
                if savedAnalysisContours.isEmpty {
                    showEmptyAnalysisResult()
                } else if !userEdited {
                    do { try await useNativeResult() }
                    catch is LiteRecognitionAccountMismatch {
                        resultApplicationPending = true
                        note = LiteRecognitionAccountMismatch.message
                    }
                    catch { resultApplicationPending = true; note = Self.applySavedHint }
                }
            }
            return true
        } catch {
            note = "無法完整核對這筆拍攝，未取代目前畫面或送出資料。原檔保留。"
            return false
        }
    }

    private static let applySavedHint = "原拍攝已讀回；辨識圈選尚未完整保存，可再次套用已保存的結果，不需重新辨識。"
    private static let serviceUnavailableHint = "個人服務暫時無法使用。可稍後再試，或在手機圈選。"
    private static let savedRequestHint = "手機已保存本人申請。請到設定的「服務登入、訂閱與刪帳」查看下一步。收到核對完成通知後再登入。"
    private enum CaptureAccess {
        case account(LiteAccountIdentityStore.RecognitionAccess)
        case pendingRegistration, unreadableRegistration, savedOwnerRequest
    }

    private func recognitionAccess(_ session: LiteNativeSession) async -> CaptureAccess {
        guard !session.registering else { return .account(.checking) }
        await session.checkExistingRegistration()
        switch session.registration {
        case .required: return .account(.signedOut)
        case .confirmed:
            let access = await session.identity.readRecognitionAccess()
            // Only an exportable request on this installation warrants the owner instructions.
            // Never treat a pending request as permission to submit or to start another sign-in.
            if case .unavailable = access, LiteNativeBuild.showsOwnerReview,
               let request = try? await session.identity.ownerReviewReference(),
               request.installation != nil, request.operation != nil {
                return .savedOwnerRequest
            }
            return .account(access)
        case .checking: return .account(.checking)
        case .pending: return .pendingRegistration
        case .unreadable: return .unreadableRegistration
        }
    }

    private func readRecognitionRecord(_ session: LiteNativeSession, draft: LiteCaptureDraft,
                                       width: Int, height: Int) async throws -> LiteServiceRecord? {
        let id = try LiteNativeSession.captureID(recordID: draft.id)
        let saved = try await session.service.storedIfPresent(id)
        if let saved {
            guard saved.imageSHA256 == LiteServiceBytes.hash(draft.jpeg),
                  saved.width == width, saved.height == height else { throw LiteServiceFailure.conflict }
        }
        return saved
    }

    var recognitionButtonTitle: String {
        if serviceResult?.needsStatusCheck == true { return "查詢這次辨識結果" }
        switch serviceResult?.next {
        case "run", "prepare", "recover", "resubmit": return "送出原照片繼續辨識"
        case nil:
            if recognitionAwaitingTap == gen, let account = recognitionReturnAccountGeneration,
               native?.identity.generation == account { return "送出原照片繼續辨識" }
            return "使用個人雲端辨識"
        default: return "繼續辨識這張照片"
        }
    }

    /// Only the user's explicit resubmission can request a replacement operation.
    func recognizeNative(resubmit: Bool = false, fromButton: Bool = false, queryOperation: String? = nil) async {
        guard let native, let draft, !busy, manualEditor == nil, !serviceUnreadable, !draftNeedsReload else { return }
        if let queryOperation, resubmit || serviceResult?.operation != queryOperation { return }
        guard recordStore?.captureCanResume(draft.id) != false else { note = "這次拍攝已捨棄或紀錄尚待核對，未再送出辨識。"; return }
        captureBusy = true; busyHint = "正在核對個人雲端辨識…"
        var statusOnly = false
        defer {
            if statusOnly { queryingRecognitionStatus = false }
            else { captureBusy = false }
        }
        let generation = gen
        let captureImage = image
        let queryRequested = queryOperation != nil || serviceResult?.needsStatusCheck == true
        func sameCapture() -> Bool {
            // Local outline edits can increment gen while a read for the same JPEG is in flight.
            self.draft?.id == draft.id && recordStore?.captureCanResume(draft.id) != false
                && (statusOnly ? image === captureImage : generation == gen)
        }
        func presentCurrentResult() async {
            guard let result = serviceResult else { return }
            note = result.message
            if result.note == "confirmed", savedAnalysisContours.isEmpty {
                showEmptyAnalysisResult()
            } else if result.note == "confirmed", !userEdited {
                // Keep the durable receipt. A canvas already open owns its geometry, including unsaved edits.
                guard manualEditor == nil, !statusOnly || !captureBusy else {
                    resultApplicationPending = true
                    return
                }
                if statusOnly {
                    captureBusy = true
                    queryingRecognitionStatus = false
                    statusOnly = false
                }
                do { try await useNativeResult() }
                catch {
                    if sameCapture() {
                        resultApplicationPending = true
                        note = error is LiteRecognitionAccountMismatch ? LiteRecognitionAccountMismatch.message : Self.applySavedHint
                    }
                }
            }
        }
        guard (try? await native.captures.load(draft.id)) == draft else {
            if sameCapture() {
                draftNeedsReload = true
                note = "本機拍攝資料暫時無法核對。請重新讀取這次拍攝。"
            }
            return
        }
        do {
            let saved = try await readRecognitionRecord(native, draft: draft, width: imageW, height: imageH)
            guard sameCapture() else { return }
            guard saved != nil || serviceResult == nil else { throw LiteServiceFailure.conflict }
            let changed = saved != serviceResult
            serviceResult = saved
            if let queryOperation, let saved {
                // A prior view may have advanced the journal since this query button was drawn.
                // Show that local outcome without turning the old tap into a prepare or upload.
                guard saved.operation == queryOperation else {
                    note = saved.message
                    return
                }
                if !saved.needsStatusCheck {
                    if changed { await presentCurrentResult() }
                    return
                }
            }
        } catch {
            if sameCapture() { serviceUnreadable = true; note = "辨識回執無法核對，暫停雲端處理；仍可保存本機圈選。" }
            return
        }
        if fromButton {
            let accountGeneration = native.identity.generation
            let access = await recognitionAccess(native)
            guard sameCapture(), accountGeneration == native.identity.generation else { return }
            switch access {
            case .account(.signedOut), .pendingRegistration:
                recognitionReturnAccountGeneration = nil
                recognitionAwaitingTap = generation
                if case .pendingRegistration = access { note = Self.pendingRegistrationPrompt }
                else { note = Self.recognitionSignInPrompt }
                showRecognitionAccount = true
                return
            case .unreadableRegistration: note = Self.unreadableRegistrationPrompt; return
            case .account(.checking): note = "正在確認個人服務帳號，請稍候再點一次辨識。"; return
            case .savedOwnerRequest: note = Self.savedRequestHint; return
            case .account(.unavailable): note = Self.serviceUnavailableHint; return
            case .account(.available): recognitionAwaitingTap = nil
            }
        }
        do {
            let id = try LiteNativeSession.captureID(recordID: draft.id)
            let result: LiteServiceRecord
            if (queryRequested || serviceResult?.needsStatusCheck == true) && !resubmit {
                // Only this original-operation read can overlap hand drawing. Prepare/run stay exclusive.
                statusOnly = true
                queryingRecognitionStatus = true
                captureBusy = false
                result = try await native.service.resume(id, statusOnly: true, expectedOperation: queryOperation ?? serviceResult?.operation) { _ in
                    throw LiteServiceFailure.invalidState
                }
            } else {
                if resubmit {
                    let intent = try await native.service.requestResubmission(id)
                    guard intent.resubmitRequested == true else {
                        if sameCapture() { serviceResult = intent; note = intent.message }
                        return
                    }
                }
                result = try await native.recognizeSaved(recordID: draft.id, jpeg: draft.jpeg)
            }
            guard sameCapture() else { return }
            serviceResult = result
        } catch is LiteRecognitionAccountMismatch {
            if sameCapture(), manualEditor == nil { note = LiteRecognitionAccountMismatch.message }
            return
        } catch {
            do {
                let saved = try await readRecognitionRecord(native, draft: draft, width: imageW, height: imageH)
                guard sameCapture() else { return }
                guard saved != nil || serviceResult == nil else { throw LiteServiceFailure.conflict }
                serviceResult = saved
                if saved?.note != "confirmed" {
                    if error is LiteAppVerificationFailure { note = LiteAppVerificationFailure.message }
                    else if let saved, saved.next == "none" || saved.requiresManualStatusCheck { note = saved.message }
                    else { note = Self.serviceUnavailableHint }
                    return
                }
            } catch {
                if sameCapture() { serviceUnreadable = true; note = "辨識回執無法核對，暫停雲端處理；仍可保存本機圈選。" }
                return
            }
        }
        await presentCurrentResult()
    }

    /// Both ways of closing the sheet return to the same draft without dispatching a photo.
    func recognitionAccountDismissed() async {
        guard !showRecognitionAccount, recognitionAwaitingTap == gen, !busy, let initialNote = note,
              initialNote == Self.recognitionSignInPrompt || initialNote == Self.pendingRegistrationPrompt,
              let draft, let native else { return }
        let captureGeneration = gen
        let accountGeneration = native.identity.generation
        let access = await recognitionAccess(native)
        guard gen == captureGeneration, native.identity.generation == accountGeneration,
              !showRecognitionAccount, !busy, self.draft?.id == draft.id, self.draft?.revision == draft.revision,
              recordStore?.captureCanResume(draft.id) != false, note == initialNote else { return }
        switch access {
        case .account(.available):
            if let result = serviceResult, result.needsStatusCheck {
                note = result.requiresManualStatusCheck || result.retryAt > native.identity.now().timeIntervalSince1970
                    ? result.message : "請點「查詢這次辨識結果」查看進度。查詢不會重送照片。"
            } else {
                if let serviceResult {
                    note = serviceResult.continuationPrompt
                } else {
                    recognitionReturnAccountGeneration = accountGeneration
                    note = "已登入，照片尚未送出。您可以送出辨識，也可以在手機圈選。"
                }
            }
        case .account(.signedOut): note = "照片已保存在手機。可自行圈選，或登入後使用雲端辨識。"
        case .pendingRegistration: note = "裝置登記仍待續接。照片已存在手機，可先圈選，或點辨識返回個人服務。"
        case .unreadableRegistration: note = Self.unreadableRegistrationPrompt
        case .savedOwnerRequest: note = Self.savedRequestHint
        case .account(.unavailable): note = Self.serviceUnavailableHint
        case .account(.checking): note = "正在確認個人服務帳號，請稍候再點一次辨識。"
        }
    }

    /// Foreground continuation of an already requested operation only. Never
    /// creates a first job or a successor, and honors the durable retry deadline.
    func resumePendingRecognition() async {
        guard let native, !busy, manualEditor == nil, recognitionAwaitingTap != gen, let result = serviceResult, !serviceUnreadable,
              result.next == "status", !result.pausesAutomaticReads,
              result.retryAt <= native.identity.now().timeIntervalSince1970 else { return }
        // An unauthenticated poll would fail locally and keep postponing the user's first query.
        // Do not touch the receipt or disable the button while reading the local account.
        let captureGeneration = gen
        let accountGeneration = native.identity.generation
        guard !native.registering, !showRecognitionAccount,
              case .available = await native.identity.readRecognitionAccess(),
              !Task.isCancelled, native.identity.generation == accountGeneration,
              !native.registering, !showRecognitionAccount, captureGeneration == gen,
              recognitionAwaitingTap != gen, serviceResult == result else { return }
        await recognizeNative(queryOperation: result.operation)
    }

    /// Explicit replacement is required after a manual edit. Service result hashes
    /// and geometry are checked before changing the draft or estimating an area.
    func useNativeResult(selecting index: Int? = nil) async throws {
        guard let native, let draft, let r = serviceResult, r.note == "confirmed",
              recordStore?.captureCanResume(draft.id) != false,
              r.captureID == (try LiteNativeSession.captureID(recordID: draft.id)),
              r.origin == native.origin.absoluteString, r.imageSHA256 == LiteServiceBytes.hash(draft.jpeg),
              r.width == imageW, r.height == imageH, let answer = r.reply?.result else { throw LiteServiceFailure.conflict }
        try r.validate()
        let candidates = savedAnalysisContours
        guard !candidates.isEmpty else {
            showEmptyAnalysisResult()
            return
        }
        let targetGeneration = native.identity.generation
        func verifyLocalOwner() async throws {
            // An explicit apply can arrive after an account switch. Verify the
            // local identity without renewing, uploading, or changing the draft.
            if let expected = r.expectedAccount {
                let identity = native.identity
                let generation = identity.generation
                guard try await identity.service.installation() == r.installation else {
                    throw LiteRecognitionAccountMismatch()
                }
                if try await identity.hasTrackingAccount(owner: r.installation) {
                    let context = try await identity.localServiceContext()
                    guard context.account == expected, context.installation == r.installation,
                          context.origin == r.origin else { throw LiteRecognitionAccountMismatch() }
                }
                guard !Task.isCancelled, generation == identity.generation, !identity.busy,
                      self.draft == draft, serviceResult == r,
                      recordStore?.captureCanResume(draft.id) != false else { throw LiteServiceFailure.conflict }
            }
        }
        var targets: LiteContourTargets?
        var chosen = candidates
        if candidates.count > 1 {
            // Showing options exposes the model output even before a selection is applied.
            try await verifyLocalOwner()
            if targetAccountChanges == nil {
                targetAccountChanges = native.identity.$generation.dropFirst().sink { [weak self] _ in
                    self?.verifiedTargets = nil
                    self?.presentedTargets = nil
                }
            }
            guard let hash = r.reply?.receipt?.result_sha256 else { throw LiteServiceFailure.conflict }
            targets = LiteContourTargets(captureID: draft.id, revision: draft.revision, accountGeneration: targetGeneration, operation: r.operation,
                                         resultHash: hash, polygons: candidates, width: imageW, height: imageH)
            let saved = draft.source == "cloud" && !draft.manuallyEdited && draft.polygons.count == 1
                ? candidates.firstIndex(of: draft.polygons[0]) : nil
            guard let selected = index ?? saved else {
                verifiedTargets = targets
                resultApplicationPending = false
                note = "辨識到多個輪廓。請在照片中選擇這次要量測的一處。"
                return
            }
            guard candidates.indices.contains(selected) else { throw LiteServiceFailure.conflict }
            chosen = [candidates[selected]]
        }
        var next = draft
        next.polygons = chosen; next.source = "cloud"; next.manuallyEdited = false
        next.origin = .cloud(route: answer.route, contract: answer.student_output_contract)
        if next != draft {
            if targets == nil { try await verifyLocalOwner() }
            do { self.draft = try await native.captures.update(next, previous: draft) }
            catch {
                guard index != nil else { throw error }
                // A failed acknowledgement can still leave the exact chosen outline on disk.
                next.revision += 1
                guard let readback = try? await native.captures.load(draft.id), readback == next else {
                    draftNeedsReload = true
                    estimate = nil
                    throw error
                }
                self.draft = readback
            }
        }
        if let revision = self.draft?.revision { targets?.revision = revision }
        // Account changes while the local draft write was suspended invalidate the picker.
        verifiedTargets = targetGeneration == native.identity.generation ? targets : nil
        resultApplicationPending = false
        polys = chosen; source = next.source; contourOrigin = next.origin; userEdited = false
        note = "已套用個人服務圈選。請確認邊界後存入紀錄；這次辨識不代表同意研究或已上傳研究資料。"
        await runEstimate()
    }

    func replaceWithNativeResult() async {
        guard !busy else { return }
        captureBusy = true; busyHint = "正在套用已保存的辨識結果…"; defer { captureBusy = false }
        do {
            try await useNativeResult()
            if let targets = availableTargets { presentedTargets = targets }
        }
        catch is LiteRecognitionAccountMismatch { note = LiteRecognitionAccountMismatch.message }
        catch { note = "辨識結果與原拍攝無法核對，未取代圈選。" }
    }

    func confirmNativeTarget(_ index: Int, from offered: LiteContourTargets) async {
        guard !busy, offered == availableTargets, offered.polygons.indices.contains(index) else { return }
        captureBusy = true; busyHint = "正在套用已保存的辨識結果…"; defer { captureBusy = false }
        do {
            try await useNativeResult(selecting: index)
            presentedTargets = nil
        } catch {
            presentedTargets = nil
            note = error is LiteRecognitionAccountMismatch ? LiteRecognitionAccountMismatch.message
                : "輪廓尚未套用。請重新讀取這次拍攝後再選擇。"
        }
    }

    func markDraftSaved(_ value: LiteCaptureDraft, in store: LiteStore) async {
        do { try await finalizeDraft(value, in: store) }
        catch { draftNotice = "量測已存入紀錄，拍攝草稿的結案標記尚待核對。原檔保留。" }
    }

    private func finalizeDraft(_ value: LiteCaptureDraft, in store: LiteStore) async throws {
        guard let native, store.confirmCaptureIndex(), let row = store.records.first(where: { $0.id == value.id }),
              store.images.rawBytes(row.imageName) == value.jpeg,
              let depthName = row.depthName,
              store.images.rawBytes(depthName) == value.encodedDepth else { throw LiteServiceFailure.conflict }
        // The saved record may already have a later mask revision. Exact RGB-D
        // identity is enough to retire the old capture copy, never to overwrite it.
        try await native.captures.finalize(value)
    }

    // A nil estimate alone also means "not computed", a changed draft or a failed
    // restore. Offer a local-only save solely for an evaluated, bound RGB-D pair.
    private var evaluatedGeneration: Int?
    var canSaveOutlineOnly: Bool {
        guard evaluatedGeneration == gen, !busy, !draftNeedsReload,
              savedId == nil, manualEditor == nil,
              estimate.map({ !liteVerdict($0).usable }) ?? true,
              let depth, let image, captureJPEG != nil,
              image.cgImage?.width == imageW, image.cgImage?.height == imageH,
              depth.geometryIssue(imageW: imageW, imageH: imageH, requireOrientation: true) == nil,
              polys.count == 1, let outline = polys.first, outline.count <= 20_000,
              DepthCapture.polygonsFit(polys, width: imageW, height: imageH),
              outline.allSatisfy({ $0[0] < imageW && $0[1] < imageH }),
              var previous = outline.last else { return false }
        if usesServiceDraft {
            guard let draft, draft.jpeg == captureJPEG, draft.polygons == polys else { return false }
        }
        var twiceArea = 0
        for point in outline {
            twiceArea += previous[0] * point[1] - point[0] * previous[1]
            previous = point
        }
        return twiceArea != 0
    }
    /// An alert or slot lookup cannot authorize a different photo or save mode.
    var saveGeneration: Int { gen }
    // Confirmation ends the wait, not the association with this capture's account.
    private var recognitionForSave: LiteServiceRecord? {
        guard draft != nil, let result = serviceResult,
              result.next == "status" || result.note == "confirmed" else { return nil }
        return result
    }
    var pendingSaveOperation: String? {
        guard hasManualContour, let result = recognitionForSave, result.next == "status" else { return nil }
        return result.operation
    }
    var recognitionOwnerForSave: String? { recognitionForSave?.expectedAccount }
    var saveLocallyOnly: Bool {
        serviceUnreadable || (recognitionForSave != nil && recognitionOwnerForSave == nil)
    }

    /// The UI and recovery tests use this same commit path. Photos/depth stay
    /// intact on an uncertain index write; only a verified save clears the UI.
    func saveCapture(in store: LiteStore, selectedWoundID: String,
                     location: LiteWoundLocation, permit: LiteWoundPermit? = nil,
                     outlineOnly: Bool = false) -> LiteRecord? {
        recordStore = store
        guard savedId == nil, !busy, !store.needsReload,
              !usesServiceDraft || draft != nil,
              let jpeg = captureJPEG, let depth else { return nil }
        let measured = estimate.flatMap { liteVerdict($0).usable ? $0 : nil }
        guard outlineOnly ? canSaveOutlineOnly : measured != nil else { return nil }
        guard draft.map({ store.captureCanResume($0.id) }) != false else {
            note = "這次拍攝已捨棄或紀錄尚待核對，未重新存入。"; return nil
        }
        if let draft, store.records.contains(where: { $0.id == draft.id }) {
            note = "這次拍攝已存入紀錄，請從紀錄頁繼續；未建立重複資料。"
            return nil
        }
        if permit != nil, saveLocallyOnly {
            note = "辨識回執無法核對，暫停雲端處理；仍可保存本機圈選。"
            return nil
        }
        if let permit, let expected = recognitionOwnerForSave, permit.account != expected {
            note = LiteRecognitionAccountMismatch.message
            return nil
        }
        guard let name = store.images.save(jpeg: jpeg),
              let depthName = store.saveDepth(depth, matchingJPEG: jpeg) else {
            note = "照片與深度尚未完整存入紀錄，請保留此畫面並重試存檔。"
            return nil
        }
        let warnings = measured.map { liteVerdict($0).warnings } ?? []
        guard let data = try? JSONEncoder().encode(polys),
              let polysJSON = String(data: data, encoding: .utf8) else { return nil }
        var record = LiteRecord(id: draft?.id ?? UUID().uuidString,
            dateISO: ISO8601DateFormatter().string(from: draft?.createdAt ?? Date()),
            surfaceCm2: measured?.surfaceAreaCm2, projectedCm2: measured?.projectedAreaCm2,
            tiltDeg: measured?.tiltDeg, volumeMl: measured?.volumeMl, maxDepthMm: measured?.maxDepthMm,
            quality: outlineOnly ? LiteRecord.outlineOnlyQuality : (warnings.isEmpty ? "ok" : "注意"),
            imageName: name, source: source,
            polysJson: polysJSON, depthName: depthName)
        // Keep the exact completed operation for the owner's read-only receipt check.
        let ownerReceipt = LiteNativeBuild.showsOwnerReview && source == "cloud" && recognitionForSave?.note == "confirmed"
        record.savedRecognitionOperation = hasManualContour || ownerReceipt ? recognitionForSave?.operation : nil
        record.savedRecognitionAccount = recognitionOwnerForSave
        record.cloudSync = cloudBinding.map { LiteCloudSyncState(binding: $0) }
        record.measurementContext = measured.map { LiteMeasurementContext(depth: depth, result: $0, warnings: warnings) }
        record.contourOrigin = contourOrigin
        // Older builds require a non-nil confirmation to generate an upload.
        // Keep source and original receipt, but do not grant revision eligibility.
        record.manuallyConfirmed = outlineOnly ? nil : hasManualContour
        if !outlineOnly, let pin = draft?.researchPin, pin.scope == captureParticipation(), native?.researchDelivery?.permits(pin.scope) == true,
           let cameraID = depth.captureProvenance?.id.uuidString.lowercased(), !serviceUnreadable {
            let result = serviceResult
            let hash = LiteServiceBytes.hash(jpeg)
            let recognized = result?.note == "confirmed" && result?.reply?.result != nil
                && result?.reply?.receipt?.result_sha256 != nil && result?.imageSHA256 == hash
                && result?.installation == pin.account.installation && result?.origin == pin.account.origin
            if recognized || (result == nil && source == "manual" && hasManualContour) {
                record.researchCapture = LitePendingResearchCapture(pin: pin, captureID: cameraID,
                    imageHash: hash, operation: recognized ? result?.operation : nil,
                    resultHash: recognized ? result?.reply?.receipt?.result_sha256 : nil, width: imageW, height: imageH)
            }
        }
        guard let saved = store.saveMeasurement(record, selectedWoundID: selectedWoundID,
            enteredLocation: location, queueResearchSync: !outlineOnly && (usesServiceDraft ? record.researchCapture != nil : LitePrefs.researchConsent == true),
            permit: permit) else {
            let message = store.storageError
            // A write may have committed before reporting an error. Read back
            // this exact newly allocated pair instead of deleting referenced data.
            if store.reload(), let committed = store.records.first(where: { $0.id == record.id }),
               committed.imageName == name, committed.depthName == depthName,
               committed.polysJson == polysJSON, committed.isOutlineOnly == outlineOnly,
               committed.surfaceCm2 == record.surfaceCm2, committed.projectedCm2 == record.projectedCm2,
               committed.quality == record.quality,
               store.images.rawBytes(name) == jpeg,
               store.loadDepth(depthName, matchingImage: name) != nil {
                savedId = committed.id
                return committed
            }
            note = message ?? "紀錄尚未確認存入；照片與深度保留，未清空量測。"
            return nil
        }
        savedId = saved.id
        return saved
    }

    /// User-confirmed local discard. No service call, quota change, or research
    /// withdrawal is implied. A durable fence precedes removal of the raw copy.
    func discardDraft(_ id: String, in store: LiteStore) async {
        guard let native, !busy, !store.needsReload,
              !store.records.contains(where: { $0.id == id }) else { return }
        recordStore = store
        captureBusy = true; busyHint = "正在捨棄本機拍攝…"; defer { captureBusy = false }
        guard store.retireCapture(id, requireSavedRecord: false) else {
            note = store.storageError; return
        }
        do {
            try await native.captures.retire([id])
            if draft?.id == id || unsavedPairID == id { clearCapture() }
            await reloadDrafts(in: store)
            note = "已捨棄這次拍攝草稿；服務回執保留，未更動研究同意。"
        } catch {
            note = "捨棄要求已保存，但本機檔案尚未確認清理完成；已停止此筆續傳，請重試捨棄。"
        }
    }

    func discardDisplayedDraft(_ id: String, in store: LiteStore) async {
        guard id == (draft?.id ?? unsavedPairID) else { return }
        await discardDraft(id, in: store)
    }

    func beginManualEditing(insteadOf offered: LiteContourTargets? = nil) {
        guard manualEditor == nil, canEditOutline, let image else { return }
        if let offered, availableTargets != offered { return }
        let initial = offered != nil && !hasManualContour ? [] : polys
        manualSaveProblem = nil
        manualEditor = ManualEditor(image: image, polygons: initial, generation: gen, draftID: draft?.id, revision: draft?.revision)
    }

    private func matchesManualEditor(_ editor: ManualEditor) -> Bool {
        manualEditor?.id == editor.id && gen == editor.generation && image === editor.image
            && draft?.id == editor.draftID && draft?.revision == editor.revision
            && (editor.draftID.map { recordStore?.captureCanResume($0) != false } ?? true)
    }

    /// Finish only after the edit has been committed to the same capture.
    @discardableResult
    func applyManual(_ traced: [[[Int]]], correctionIoU: Double? = nil, editor: ManualEditor? = nil) async -> Bool {
        func failed(_ text: String) -> Bool {
            if let editor {
                if manualEditor?.id == editor.id { manualSaveProblem = text }
            } else { note = text }
            return false
        }
        let changedCapture = "原草稿已變更。請取消圈選，再從原拍攝開啟。"
        if let editor, !matchesManualEditor(editor) { return failed(changedCapture) }
        guard !captureBusy else { return failed("正在處理這次拍攝。請稍候再按「完成圈選」。") }
        manualSaveProblem = nil
        captureBusy = true; busyHint = "正在保存圈選…"; defer { captureBusy = false }
        if correctionIoU == 1, !polys.isEmpty {
            if let editor, let native, let draft {
                guard let original = try? await native.captures.load(draft.id) else {
                    return failed("原草稿目前無法讀取。請解鎖手機後再按「完成圈選」。")
                }
                guard original == draft, matchesManualEditor(editor) else { return failed(changedCapture) }
            }
            return true
        }
        let picked = Self.centerWound(traced, w: imageW, h: imageH)
        if usesServiceDraft, let native {
            guard let draft else { return failed("請先完成照片與深度的本機保存，再修正圈選。") }
            var next = draft; next.polygons = picked; next.source = "manual"; next.manuallyEdited = true
            let saved: LiteCaptureDraft
            do { saved = try await native.captures.update(next, previous: draft) }
            catch {
                // A write may have committed even when its acknowledgement was lost.
                next.revision += 1
                let current = try? await native.captures.load(draft.id)
                if let current, current == next { saved = current }
                else if let current, current != draft { return failed(changedCapture) }
                else { return failed("圈選尚未保存。請保留畫布，確認手機儲存空間後再按「完成圈選」。") }
            }
            if let editor, !matchesManualEditor(editor) { return failed(changedCapture) }
            self.draft = saved
        }
        polys = picked
        source = "manual"
        userEdited = true
        if traced.count > 1, picked.count == 1 {
            note = "圈選含多個分離區塊，已取最靠近畫面中央的一塊。"
        }
        await runEstimate()
        return true
    }

    /// 單一中心傷口：取質心最靠近畫面中央的輪廓（民眾版產品決策 2026-08-18）。
    nonisolated static func centerWound(_ all: [[[Int]]], w: Int, h: Int) -> [[[Int]]] {
        let valid = all.filter { DepthCapture.polygonsFit([$0], width: w, height: h) }
        guard valid.count > 1 else { return valid }
        let cx = Double(w) / 2, cy = Double(h) / 2
        let best = valid.min { a, b in
            func d2(_ p: [[Int]]) -> Double {
                let mx = Double(p.reduce(0) { $0 + $1[0] }) / Double(p.count)
                let my = Double(p.reduce(0) { $0 + $1[1] }) / Double(p.count)
                return (mx - cx) * (mx - cx) + (my - cy) * (my - cy)
            }
            return d2(a) < d2(b)
        }
        return best.map { [$0] } ?? []
    }

    private func runEstimate() async {
        guard let d = depth, !polys.isEmpty, imageW > 0 else { estimate = nil; return }
        gen += 1
        let g = gen
        let alreadyBusy = captureBusy
        captureBusy = true
        busyHint = "深度幾何計算中…"
        defer { captureBusy = alreadyBusy }
        let p = polys, iw = imageW, ih = imageH
        let est = await Task.detached(priority: .userInitiated) {
            DepthAreaEstimator.estimate(polygons: p, depth: d, imageW: iw, imageH: ih)
        }.value
        if gen == g { estimate = est; evaluatedGeneration = g }
    }

    /// The segmentation service must reply in the exact submitted JPEG space.
    /// Do not silently resize/crop depth or replace its bound RGB dimensions.
    func acceptsCloudGeometry(_ result: BackendClient.LiteSegmentResult) -> Bool {
        result.imageW == imageW && result.imageH == imageH && imageW > 0 && imageH > 0
            && DepthCapture.polygonsFit(result.polygons, width: imageW, height: imageH)
    }

    func submitLayLabel(store: LiteStore) {
        guard let recordID = savedId else { return }
        uploadMessage = "本機已保存；正在核對同步狀態…"
        Task {
            await store.syncRevision(recordID: recordID)
            guard savedId == recordID else { return }
            uploadMessage = LitePrefs.researchConsent == true
                ? store.records.first(where: { $0.id == recordID })?.cloudSyncDescription
                : "僅更新此裝置；研究上傳未開啟。"
        }
    }

    enum LiteCloudOutcome {
        case ok([[[Int]]], stored: Bool, route: String?, contract: String?, raw: Int, receipt: LiteStorageReceipt?)
        case softFail(String)     // 429 配額／人臉退件：後端給的可讀訊息
        case hardFail
    }

    /**
     匿名辨識（`/api/v1/lite/segment`，2026-08-19 切換；免帳號免登入）。

     同意研究時附上同一次 JPEG 與原始 Float32 深度資料包。缺少方向等
     必要資訊時保留舊 PNG 路徑，但不宣稱原始深度或感測器信心值已保存。
     編碼是 MB 級工作，照例移出主執行緒。
     */
    private func liteCloudSegment(_ work: UIImage, depth d: DepthCapture?, researchScope: LiteCaptureResearchScope) async -> LiteCloudOutcome {
        guard let jpeg = captureJPEG else { return .hardFail }
        let payload: (jpeg: Data, dep: String?, conf: String?, k: [String: Double]?, raw: LiteRawDepthPacket?)? =
            await Task.detached(priority: .userInitiated) {
                if let d, let packet = try? LiteRawDepthPacket.make(depth: d, jpeg: jpeg) {
                    return (jpeg, nil, nil, nil, packet)
                }
                guard let d, let enc = DepthAreaEstimator.encodePng16mm(d) else {
                    return (jpeg, nil, nil, nil, nil)
                }
                return (jpeg,
                        enc.depthPng.base64EncodedString(),
                        enc.confPng.base64EncodedString(),
                        DepthAreaEstimator.intrinsicsForUpload(d), nil)
            }.value
        guard let payload else { return .hardFail }
        let server = researchScope.origin
        let c = BackendClient(baseUrl: server, liteTransport: LiteSignedCloudTransport(baseURL: server, scopeGuard: {
            await MainActor.run {
                researchScope.permits(server: AppSettings.backendURL(), consent: LitePrefs.researchConsent == true)
            }
        }))
        do {
            let anonId = try await c.liteInstallation()
            let researchEpoch = try LiteWithdrawalJournal.standard.epoch(server: server, owner: anonId)
            guard researchEpoch == researchScope.epoch else { return .softFail("研究同意已變更，此張保留在手機，請手動圈選。") }
            let r = try await c.liteSegment(jpeg: payload.jpeg,
                                            anonId: anonId,
                                            consentVersion: LitePrefs.consentVersion,
                                            depthMapPngBase64: payload.dep,
                                            depthConfPngBase64: payload.conf,
                                            cameraIntrinsics: payload.k, rawCapture: payload.raw,
                                            researchEpoch: researchEpoch)
            LiteUsageState.shared.record(r.quota, server: server, anonId: anonId, epoch: researchEpoch)
            if let m = r.userMessage { return .softFail(m) }
            guard acceptsCloudGeometry(r) else {
                return .softFail("辨識回傳的影像尺寸或輪廓與原照片不符，未套用結果。請在原照片手動圈選；這不代表先前送出的影像已撤回。")
            }
            cloudImageId = r.imageId   // 落地鍵（stored=false 時後端本來就回 nil）
            if r.stored, let imageID = r.imageId, !imageID.isEmpty,
               r.imageW == work.cgImage?.width, r.imageH == work.cgImage?.height {
                cloudBinding = LiteCloudBinding(server: server, anonID: anonId, imageID: imageID,
                    imageW: r.imageW > 0 ? r.imageW : imageW, imageH: r.imageH > 0 ? r.imageH : imageH,
                    storageReceipt: r.storageReceipt, researchEpoch: researchEpoch)
            }
            // Keep the original JPEG/depth coordinate binding unchanged.
            return .ok(r.polygons, stored: r.stored, route: r.route, contract: r.studentOutputContract, raw: r.rawPolyCount, receipt: r.storageReceipt)
        } catch {
            if let message = (error as? LiteAttestFailure)?.captureFailureMessage {
                return .softFail(message)
            }
            // Debug 組建把確切錯誤（HTTP 狀態＋伺服器訊息／逾時）掛上畫面——
            // 「連線或服務問題」六個字對排錯毫無鑑別力（2026-08-19 教訓：
            // 端點 500、404、逾時、DNS 全都長這樣）。
            #if DEBUG
            return .softFail("雲端辨識未成功，請手動圈選。\n🔧 \(String(describing: error))")
            #else
            return .hardFail
            #endif
        }
    }
}

// MARK: - 品質判定（民眾版比醫療版更嚴：不合格就不給數字）

struct LiteVerdict {
    var usable: Bool
    var blocker: String?      // usable=false 的原因（請重拍文案）
    var warnings: [String]    // usable=true 時的注意事項
}

func liteVerdict(_ e: DepthAreaResult) -> LiteVerdict {
    guard [e.surfaceAreaCm2, e.projectedAreaCm2, e.coverage, e.medianDistanceM].allSatisfy(\.isFinite),
          e.surfaceAreaCm2 > 0, e.projectedAreaCm2 > 0, (0...1).contains(e.coverage),
          e.medianDistanceM > 0, e.medianDistanceM < 5, // Upper bound of captured samples used by DepthAreaEstimator.
          e.tiltDeg.map({ $0.isFinite && (0...90).contains($0) }) ?? true else {
        return LiteVerdict(usable: false, blocker: "量測資料不完整，無法提供面積。請保留原紀錄並重新拍攝。", warnings: [])
    }
    let ratio = e.projectedAreaCm2 > 0 ? e.surfaceAreaCm2 / e.projectedAreaCm2 : 99
    if ratio > 1.25, (e.tiltDeg ?? 0) < 25 {
        return LiteVerdict(usable: false,
                           blocker: "深度品質不足（表面雜訊偏高）。請補光、避免反光與濕亮面，保持 25–40 公分重拍。",
                           warnings: [])
    }
    if e.medianDistanceM < 0.22 {
        return LiteVerdict(usable: false,
                           blocker: "拍攝距離太近，低於目前使用的距離檢查範圍。請退後至約 25–40 公分重拍。",
                           warnings: [])
    }
    if e.coverage < 0.5 {
        return LiteVerdict(usable: false,
                           blocker: "傷口區域的深度資料太少（可能反光或濕潤）。請調整光線與角度重拍。",
                           warnings: [])
    }
    var warns: [String] = []
    if let t = e.tiltDeg, t > 25 {
        warns.append("拍攝角度偏斜（估計約 \(Int(t))°），辨識邊界與面積誤差可能增加。結果僅供參考，建議正對傷口重拍。")
    } else if let t = e.tiltDeg, t > 10 {
        warns.append("拍攝略斜（估計約 \(Int(t))°）。建議正對傷口拍攝，並確認圈選邊界。")
    }
    if e.medianDistanceM > 0.5 {
        warns.append("距離偏遠（約 \(Int(e.medianDistanceM * 100)) 公分），建議 25–40 公分。")
    }
    if e.coverage < 1 {
        warns.append("部分區域缺少深度，面積含補值估算；缺漏可能造成偏差，無法保證誤差大小。")
    }
    if e.tiltDeg == nil { warns.append("無法估計周邊參考面與拍攝傾角；請正對傷口，勿把未知傾角視為零度。") }
    if e.surfaceAreaCm2 < 1.0 {
        warns.append("傷口小於 1 cm²，相對誤差較大，數字僅供趨勢參考。")
    }
    return LiteVerdict(usable: true, blocker: nil, warnings: warns)
}

// MARK: - 量測頁

/// Assign the visible number before filtering. Opening a photo always uses its ID.
struct LiteDraftChoice: Identifiable, Equatable {
    let draft: LiteCaptureDraftSummary
    let number: Int
    var id: String { draft.id }

    static func list(_ all: [LiteCaptureDraftSummary], matching subset: [LiteCaptureDraftSummary]? = nil) -> [Self] {
        all.enumerated().compactMap { index, item in
            guard subset?.contains(item) != false else { return nil }
            return Self(draft: item, number: index + 1)
        }
    }
}

/// Keep the choice local. The only action here is to open a specific draft;
/// discard remains on the full photo, with its own confirmation.
struct LiteDraftPicker: View {
    let title: String
    let identifier: String
    let choices: [LiteDraftChoice]
    let captures: LiteCaptureDraftStore
    let choose: (LiteCaptureDraftSummary) -> Void
    @State private var showing = false
    @Environment(\.locale) private var locale
    @Environment(\.scenePhase) private var phase

    var body: some View {
        Button(title) { showing = true }
            .accessibilityIdentifier(identifier)
            .sheet(isPresented: $showing) {
                let copy = LiteCaptureCopy(locale: locale)
                NavigationStack {
                    List {
                        Section {
                            if phase == .active {
                                ForEach(choices) { choice in
                                    Button {
                                        guard showing, phase == .active, choices.contains(choice) else { return }
                                        showing = false
                                        choose(choice.draft)
                                    } label: {
                                        LiteDraftRow(item: choice.draft, number: choice.number, captures: captures)
                                    }
                                    .accessibilityIdentifier("lite.capture.draft.\(choice.number)")
                                }
                            }
                        } footer: {
                            Text(copy.text("先在手機開啟，不會送出照片。"))
                        }
                    }
                    .navigationTitle(copy.text("選擇要繼續的拍攝"))
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button { showing = false } label: { Label(copy.text("關閉清單"), systemImage: "xmark").labelStyle(.iconOnly) }
                                .accessibilityIdentifier("lite.capture.closeDrafts")
                        }
                    }
                }
            }
            .onChange(of: phase) { _, next in
                if next != .active { showing = false }
            }
    }
}

private struct LiteDraftRow: View {
    let item: LiteCaptureDraftSummary
    let number: Int
    let captures: LiteCaptureDraftStore
    @Environment(\.locale) private var locale
    @State private var thumbnail: CGImage?

    var body: some View {
        let copy = LiteCaptureCopy(locale: locale)
        HStack(spacing: 14) {
            Group {
                if let thumbnail {
                    Image(decorative: thumbnail, scale: 1).resizable().scaledToFit()
                } else {
                    Image(systemName: "photo").foregroundStyle(.secondary)
                }
            }
            .frame(width: 76, height: 76)
            .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
            .clipShape(RoundedRectangle(cornerRadius: 10))
            .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(copy.format("照片 %@", String(number))).font(.headline).foregroundStyle(Color(uiColor: .label))
                Text(item.createdAt, format: .dateTime.year().month().day().hour().minute().second())
                    .font(.subheadline).foregroundStyle(Color(uiColor: .label).opacity(0.75))
            }
            .multilineTextAlignment(.leading)
            Spacer(minLength: 0)
            Image(systemName: "chevron.right").font(.footnote).accessibilityHidden(true)
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
        .task(id: item) {
            thumbnail = nil
            guard let value = try? await captures.preview(item), !Task.isCancelled else { return }
            thumbnail = value.image
        }
        .onDisappear { thumbnail = nil }
    }
}

struct LiteMeasureView: View {
    @Environment(\.locale) private var locale
    @Environment(\.litePresentation) private var presentation
    private var copy: LiteCaptureCopy { LiteCaptureCopy(locale: locale, presentation: presentation) }
    @ObservedObject var store: LiteStore
    var onSaved: (String) -> Void = { _ in }
    @StateObject private var vm: LiteMeasureVM
    let nativeSession: LiteNativeSession?
    init(store: LiteStore, nativeSession: LiteNativeSession? = nil, onSaved: @escaping (String) -> Void = { _ in }) {
        self.store = store; self.nativeSession = nativeSession; self.onSaved = onSaved
        _vm = StateObject(wrappedValue: LiteMeasureVM(native: nativeSession))
    }
    @Environment(\.scenePhase) private var scenePhase
    @State private var preview: (id: String, image: CGImage, outlined: Bool)?
    @State private var confirmServiceReplacement = false
    @State private var manualAfterTargetPicker: LiteContourTargets?
    @State private var discardCaptureID: String?
    @State private var showCamera = false
    @State private var savingTrace = false
    @State private var woundID = ""
    @State private var woundSide = ""
    @State private var woundSite = ""
    @State private var addingNewWound = false
    @State private var saveTarget: LiteWoundSaveTarget?
    @State private var showSaveConfirmation = false
    @State private var saveGeneration = -1
    @State private var saveWithoutArea = false
    @State private var saveOperation: String?
    @State private var saveNotice: String?
    @State private var blockedSave: (image: UIImage, target: LiteWoundSaveTarget, generation: Int?, limit: LiteWoundSlotLimit?)?
    private enum SlotDestination: String, Identifiable {
        case tracking, plus
        var id: Self { self }
    }
    @State private var slotDestination: SlotDestination?
    @State private var confirmRetake = false
    private enum WoundCheck { case readingRoster, saving }
    @State private var woundCheck: WoundCheck?
    @State private var measureVisible = false
    @State private var roster: LiteWoundRoster?

    private var availableGroups: [LiteWoundGroup] {
        let local = store.wounds
        return roster?.selectableGroups(in: local) ?? local.filter { !$0.ended }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    let recent = vm.latestUnfinished(in: store)
                    if let recent, let nativeSession, scenePhase == .active {
                        let thumbnail = preview?.id == recent.id ? preview : nil
                        Button {
                            guard vm.latestUnfinished(in: store) == recent else { return }
                            Task { await vm.restoreDraft(recent.id, in: store) }
                        } label: {
                            HStack(spacing: 12) {
                                if let thumbnail {
                                    Image(decorative: thumbnail.image, scale: 1)
                                        .renderingMode(.original)
                                        .resizable().scaledToFill().frame(width: 62, height: 62)
                                        .clipShape(RoundedRectangle(cornerRadius: 8))
                                        .accessibilityHidden(true)
                                }
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(copy.text(thumbnail?.outlined == true ? "檢查圈選與面積" : "繼續這次拍攝"))
                                        .font(.headline)
                                    Text(recent.createdAt.formatted(date: .abbreviated, time: .shortened))
                                        .font(.subheadline)
                                    Text(copy.text("先在手機開啟，不會送出照片。")).font(.footnote)
                                }.multilineTextAlignment(.leading)
                                Spacer()
                                Image(systemName: "chevron.right").accessibilityHidden(true)
                            }.frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 5)
                        }
                        .buttonStyle(.borderedProminent)
                        .buttonBorderShape(.roundedRectangle(radius: 16))
                        .accessibilityIdentifier("lite.capture.resumeLatest")
                        .task(id: recent.id) {
                            preview = nil
                            guard let value = try? await nativeSession.captures.preview(recent),
                                  !Task.isCancelled, scenePhase == .active,
                                  vm.latestUnfinished(in: store) == recent,
                                  store.captureCanResume(recent.id) else { return }
                            preview = (recent.id, value.image, value.outlined)
                        }
                        .onDisappear { preview = nil }
                    }
                    if vm.unsavedPairID != nil && !vm.busy {
                        measurementFeedback
                        Button(copy.text("重試保存這次拍攝")) {
                            Task { await vm.retryDraftSave(); await vm.reloadDrafts(in: store) }
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(vm.busy)
                        .accessibilityIdentifier("lite.capture.retryDraftSave")
                    } else {
                        let shutter = Button {
                            if vm.image != nil, vm.savedId == nil { confirmRetake = true }
                            else { showCamera = true }
                        } label: {
                            Label(copy.text(recent == nil ? vm.captureButtonTitle(for: presentation) : "拍新照片"), systemImage: "camera.fill")
                                .frame(maxWidth: .infinity).padding(.vertical, 10)
                        }
                        .disabled(vm.busy)
                        .accessibilityIdentifier("lite.capture")
                        if recent == nil {
                            shutter.buttonStyle(.borderedProminent)
                        } else {
                            shutter.buttonStyle(.bordered)
                        }

                        Text(copy.captureHint(inCamera: false))
                            .font(.footnote).foregroundStyle(.secondary)
                            .accessibilityIdentifier("lite.capture.instructions")
                    }

                    if let nativeSession {
                        LiteMeasureAllowanceView(session: nativeSession, measure: vm, store: store)
                        // The latest card already opens a single unfinished capture.
                        if !vm.pendingCaptures.isEmpty &&
                            (vm.pendingCaptures.count > 1 || recent == nil || preview?.id != recent?.id) {
                            LiteDraftPicker(
                                title: copy.format("繼續尚未存入的拍攝（%@）", String(vm.pendingCaptures.count)),
                                identifier: "lite.capture.chooseDraft",
                                choices: LiteDraftChoice.list(vm.pendingCaptures), captures: nativeSession.captures
                            ) { item in
                                Task { await vm.restoreDraft(item.id, in: store) }
                            }
                            .disabled(vm.busy || store.needsReload || vm.unsavedPairID != nil)
                        }
                        if let notice = vm.draftNotice {
                            Text(copy.message(notice)).font(.footnote).foregroundStyle(.orange)
                            Button(copy.text("重新核對本機拍攝")) { Task { await vm.reloadDrafts(in: store) } }.disabled(vm.busy)
                        }
                    } else if !LiteNativeBuild.includesService, LitePrefs.researchConsent == true {
                        LiteResearchQuotaView()
                    }
                    if vm.image == nil || !vm.usesServiceDraft { measurementFeedback }

                    if let img = vm.image {
                        LitePreview(image: img, polys: vm.polys.isEmpty ? vm.availableTargets?.polygons ?? [] : vm.polys,
                                    imageW: vm.imageW, imageH: vm.imageH)
                        if vm.usesServiceDraft && (vm.unsavedPairID == nil || vm.busy) {
                            measurementFeedback
                            nativeRecognition
                        }
                        if vm.depth != nil {
                            Button(copy.text(vm.polys.isEmpty ? "圈選傷口" : "修正圈選")) { vm.beginManualEditing() }
                                .buttonStyle(.bordered)
                                .disabled(!vm.canEditOutline)
                        }
                    }

                    if let e = vm.estimate {
                        if let notice = vm.contourOrigin.uncertaintyNotice {
                            Text(copy.message(notice)).font(.footnote).foregroundStyle(.orange)
                        }
                        LiteResultCard(e: e, verdict: liteVerdict(e))
                    }
                    if vm.canSaveOutlineOnly {
                        Text(copy.text("深度不足以估算面積。可先保留照片與圈選，或重新拍攝。這筆不列入面積趨勢，存檔不會重送照片。"))
                            .font(.footnote).foregroundStyle(.secondary)
                            .accessibilityIdentifier("lite.capture.outlineOnlyHint")
                    }
                    saveRow()
                    if let id = vm.draft?.id ?? vm.unsavedPairID {
                        Button(copy.text("捨棄這次拍攝"), role: .destructive) { discardCaptureID = id }
                            .disabled(vm.busy)
                    }
                }
                .padding()
            }
            .disabled(woundCheck != nil)
            .navigationTitle(copy.text("量測"))
            .alert(copy.text("重新拍攝？"), isPresented: $confirmRetake) {
                Button(copy.text("保留目前量測"), role: .cancel) { }
                Button(copy.text("重新拍攝")) { showCamera = true }
            } message: {
                Text(copy.text("目前量測尚未存入紀錄。拍下新照片後會取代這個畫面；已存入的紀錄不受影響。取消相機可回到目前量測。"))
            }
            .onAppear {
                measureVisible = true
                if vm.image == nil { selectLastWound() }
            }
            .sheet(item: $vm.presentedTargets, onDismiss: {
                guard let offered = manualAfterTargetPicker else { return }
                manualAfterTargetPicker = nil
                vm.beginManualEditing(insteadOf: offered)
            }) { targets in
                if let image = vm.image, targets == vm.availableTargets {
                    LiteContourTargetPicker(image: image, targets: targets,
                                            original: vm.hasManualContour ? [] : vm.polys,
                                            busy: vm.busy, drawManually: {
                        manualAfterTargetPicker = targets
                        vm.presentedTargets = nil
                    }) { index in
                        await vm.confirmNativeTarget(index, from: targets)
                    }
                }
            }
            .task(id: nativeSession.map(ObjectIdentifier.init)) {
                vm.attachNativeSession(nativeSession)
                await vm.reloadDrafts(in: store)
            }
            .onChange(of: vm.image.map(ObjectIdentifier.init)) { _, _ in blockedSave = nil }
            .onChange(of: vm.draftSwitchCount) { _, _ in
                // A resumed photo may belong to a different wound, even if the
                // preceding photo has the same timestamp or identical pixels.
                resetWoundSelection()
                showSaveConfirmation = false
                roster = nil
            }
            .onChange(of: scenePhase) { _, phase in
                if phase != .active { blockedSave = nil }
            }
            .sheet(item: $slotDestination, onDismiss: { blockedSave = nil; roster = nil }) { destination in
                switch destination {
                case .tracking:
                    LiteTrackingManager(store: store, session: nativeSession)
                case .plus:
                    if let nativeSession {
                        NavigationStack {
                            LiteNativePurchaseView(session: nativeSession)
                                .toolbar {
                                    ToolbarItem(placement: .confirmationAction) {
                                        Button(copy.text("返回這次拍攝")) { slotDestination = nil }
                                    }
                                }
                        }
                    }
                }
            }
            .sheet(isPresented: $vm.showRecognitionAccount, onDismiss: {
                Task { await vm.recognitionAccountDismissed() }
            }) {
                if let nativeSession {
                    NavigationStack {
                        LiteNativeSessionView(session: nativeSession, returnToCapture: { vm.showRecognitionAccount = false })
                            .toolbar {
                                ToolbarItem(placement: .confirmationAction) {
                                    Button(copy.text("返回這次拍攝")) { vm.showRecognitionAccount = false }
                                        .accessibilityIdentifier("lite.capture.returnFromAccount")
                                }
                            }
                    }
                }
            }
            // A popover can hide the cancel action. Keep an explicit way to
            // retain the visible photo, even when the system dismisses the alert.
            .alert(copy.text("捨棄尚未存入的拍攝？"), isPresented: Binding(
                get: { discardCaptureID != nil }, set: { if !$0 { discardCaptureID = nil } }),
                presenting: discardCaptureID) { id in
                Button(copy.text("保留"), role: .cancel) { discardCaptureID = nil }
                Button(copy.text("捨棄草稿照片與深度"), role: .destructive) {
                    discardCaptureID = nil
                    Task { await vm.discardDisplayedDraft(id, in: store) }
                }
            } message: { _ in
                Text(copy.text("此操作無法復原，不退還已使用的辨識額度，也不會撤回已傳送的研究資料。服務回執仍保留供核對。"))
            }
            .task(id: nativeSession != nil && scenePhase == .active) {
                guard nativeSession != nil, scenePhase == .active else { return }
                while !Task.isCancelled {
                    do { try await Task.sleep(nanoseconds: 5_000_000_000) } catch { return }
                    await vm.resumePendingRecognition()
                }
            }
            .alert(copy.text("以辨識結果取代目前圈選？"), isPresented: $confirmServiceReplacement) {
                Button(copy.text("保留目前圈選"), role: .cancel) { }
                Button(copy.text("套用已保存的辨識結果")) { Task { await vm.replaceWithNativeResult() } }
            } message: {
                Text(copy.text("這會取代這次拍攝尚未存入紀錄的圈選，不會重新辨識或使用額度。"))
            }
            .alert(copy.text("確認傷口位置"), isPresented: $showSaveConfirmation, presenting: saveTarget) { target in
                if saveOperation != nil {
                    Button(copy.text("繼續等待"), role: .cancel) { saveTarget = nil }
                    Button(copy.text(saveWithoutArea ? "先存手繪（無面積）" : "先存手繪")) { saveConfirmed(target) }
                } else {
                    Button(copy.text("返回修改"), role: .cancel) { saveTarget = nil }
                    Button(copy.text(saveWithoutArea ? "確認存成無面積紀錄" : "確認並存入")) { saveConfirmed(target) }
                }
            } message: { target in
                Text(copy.confirmation(target) + (saveOperation == nil ? "" : "\n\n" + copy.text("雲端辨識尚未確認。先存手繪不會取消辨識，完成時仍可能扣額。可在紀錄頁查詢原結果，手繪不會被取代。")))
            }
            .fullScreenCover(isPresented: $showCamera) {
                CameraCaptureView(
                    // 「只拍傷口」不只是構圖建議，是去識別化的一環：協定層去得掉 EXIF 與
                    // 檔名身分，去不掉畫面裡的臉、證件與環境——那只能靠拍攝當下不要入鏡。
                    hintText: copy.captureHint(inCamera: true),
                    displayText: LiteCaptureControlsCopy(locale: locale).camera,
                    onCapture: { img, dep in
                        showCamera = false
                        guard vm.unsavedPairID == nil else { return }
                        selectLastWound()
                        Task {
                            vm.attachNativeSession(nativeSession)
                            let done = await vm.ingest(img, depth: dep)
                            if !done { vm.beginManualEditing() }
                            await vm.reloadDrafts(in: store)
                        }
                    },
                    onCancel: { showCamera = false })
            }
            .fullScreenCover(item: $vm.manualEditor) { editor in
                WoundEditView(image: editor.image, initialPolygons: editor.polygons,
                              originalArea: nil, tissueFrac: [:], exudate: nil,
                              mmPerPx: nil, resume: nil, wbGains: nil, boundaryOnly: true,
                              displayText: LiteCaptureControlsCopy(locale: locale).text,
                              onCancel: { if !savingTrace { vm.manualEditor = nil } },
                              onDone: { _, all, iou, _, _, _ in
                                  guard !savingTrace else { return }
                                  savingTrace = true
                                  Task { @MainActor in
                                      defer { savingTrace = false }
                                      let saved = await vm.applyManual(all, correctionIoU: iou, editor: editor)
                                      if saved, vm.manualEditor?.id == editor.id { vm.manualEditor = nil }
                                  }
                              })
                    .disabled(savingTrace)
                    .interactiveDismissDisabled(savingTrace)
                    .overlay(alignment: .top) {
                        if let issue = vm.manualSaveProblem {
                            Text(copy.message(issue)).font(.footnote)
                                .padding(8).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
                                .accessibilityIdentifier("lite.capture.manualSaveProblem")
                                .allowsHitTesting(false)
                        }
                    }
            }
        }
        .onDisappear { measureVisible = false }
    }

    @ViewBuilder
    private var measurementFeedback: some View {
        if vm.busy {
            HStack(spacing: 8) { ProgressView(); Text(copy.message(vm.activityHint)).font(.footnote) }
        }
        if let n = vm.note {
            Text(copy.message(n)).font(.footnote)
                .padding(10).frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.orange.opacity(0.15)).cornerRadius(8)
        }
    }

    @ViewBuilder
    private var nativeRecognition: some View {
        if vm.draft != nil {
            Text(copy.personalAnalysisNotice)
                .font(.footnote).foregroundStyle(.secondary)
            if vm.draftNeedsReload || vm.serviceUnreadable {
                Button(copy.text("重新讀取這次拍攝")) {
                    if let id = vm.draft?.id { Task { await vm.restoreDraft(id, in: store) } }
                }.disabled(vm.busy)
            } else if vm.serviceResult?.note == "confirmed" {
                if LiteNativeBuild.showsOwnerReview, let native = vm.native, let journal = vm.serviceResult {
                    LiteOwnerReceiptCheck(record: journal, service: native.service, identity: native.identity)
                        .id(journal.operation).disabled(vm.busy)
                }
                if let targets = vm.availableTargets, !vm.hasManualContour {
                    Button(copy.format("選擇本次量測的輪廓（%@ 處）", String(targets.polygons.count))) {
                        vm.presentedTargets = targets
                    }.buttonStyle(.borderedProminent).disabled(vm.busy)
                        .accessibilityIdentifier("lite.capture.chooseTarget")
                } else if vm.canOfferSavedOutline {
                    Button(copy.text("套用已保存的辨識圈選")) { confirmServiceReplacement = true }
                        .disabled(vm.busy)
                }
            } else if let record = vm.serviceResult, record.canResubmit, !record.needsStatusCheck {
                LiteRecognitionRetryButton(record: record, title: copy.text("預留已逾時：重新送出")) {
                    Task { await vm.recognizeNative(resubmit: true, fromButton: true) }
                }.disabled(vm.busy)
            } else if let record = vm.serviceResult, record.needsStatusCheck || record.note == "quota" || record.note == "capacity" {
                LiteRecognitionRetryButton(record: record, title: copy.text(vm.recognitionButtonTitle)) {
                    Task { await vm.recognizeNative(fromButton: true, queryOperation: record.needsStatusCheck ? record.operation : nil) }
                }.buttonStyle(.borderedProminent).disabled(vm.busy)
                    .accessibilityIdentifier("lite.capture.personalRecognition")
            } else if vm.serviceResult?.next != "none" {
                Button(copy.text(vm.recognitionButtonTitle)) {
                    Task { await vm.recognizeNative(fromButton: true) }
                }.buttonStyle(.borderedProminent).disabled(vm.busy)
                    .accessibilityIdentifier("lite.capture.personalRecognition")
            }
        }
    }

    @ViewBuilder
    private func saveRow() -> some View {
        let outlineOnly = vm.canSaveOutlineOnly
        if outlineOnly || vm.estimate.map({ liteVerdict($0).usable }) == true {
            let selected = availableGroups.first { $0.id == woundID }
            let target = currentSaveTarget
            HStack(alignment: .top, spacing: 10) {
                Menu {
                    ForEach(availableGroups) { wound in
                        Button {
                            woundID = wound.id
                            addingNewWound = false
                            woundSide = ""; woundSite = ""
                            saveNotice = nil
                        } label: {
                            if !addingNewWound && woundID == wound.id {
                                Label(copy.history.trackingLabel(wound), systemImage: "checkmark")
                            } else {
                                Text(copy.history.trackingLabel(wound))
                            }
                        }
                    }
                } label: {
                    HStack {
                        Text(addingNewWound ? copy.text("選擇已紀錄傷口") : (selected?.name ?? copy.text("選擇已紀錄傷口")))
                            .multilineTextAlignment(.leading)
                        Image(systemName: "chevron.down")
                    }
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .padding(.horizontal, 10)
                    .background(Color.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
                }
                .disabled(availableGroups.isEmpty)
                .accessibilityLabel(copy.text("選擇已紀錄傷口"))
                Button {
                    addingNewWound = true
                    woundSide = ""; woundSite = ""
                    saveNotice = nil
                } label: {
                    Text(copy.text("新增紀錄傷口＋"))
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .padding(.horizontal, 10)
                        .foregroundStyle(addingNewWound ? Color.white : Color.accentColor)
                        .background(addingNewWound ? Color.accentColor : Color.secondary.opacity(0.12),
                                    in: RoundedRectangle(cornerRadius: 10))
                }
                .accessibilityAddTraits(addingNewWound ? .isSelected : [])
            }
            .buttonStyle(.plain)
            .disabled(vm.savedId != nil || vm.busy)
            if !addingNewWound, let existingLocation = selected?.location {
                Label(copy.history.location(existingLocation), systemImage: "mappin.and.ellipse")
                    .font(.subheadline)
                Text(copy.text("沿用此傷口的位置，不需重填。"))
                    .font(.caption).foregroundStyle(.secondary)
            } else if addingNewWound || selected != nil {
                LiteLocationFields(side: $woundSide, site: $woundSite)
                    .disabled(vm.savedId != nil || vm.busy)
                Text(copy.text(addingNewWound ? "側別與詳細部位皆為必填。" : "此傷口的位置尚未齊全；補填會套用到同組舊紀錄。"))
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                Text(copy.text("請選擇已紀錄傷口，或點右側「新增紀錄傷口＋」。"))
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let nativeSession {
                Button(copy.text(woundCheck == .readingRoster ? "正在讀取追蹤名單…" : "核對帳戶正在追蹤的傷口")) {
                    guard woundCheck == nil else { return }
                    blockedSave = nil
                    woundCheck = .readingRoster
                    Task { @MainActor in
                        defer { woundCheck = nil }
                        do {
                            roster = try await store.refreshTracking(from: nativeSession)
                            saveNotice = roster?.summary
                                ?? "目前使用本機免費追蹤。"
                        } catch { roster = nil; saveNotice = LiteWoundTrackingError.unavailable.localizedDescription }
                    }
                }
            }
            Text(copy.text("追蹤同一處傷口時，請選擇原有傷口；不同傷口的紀錄會分開顯示。"))
                .font(.caption).foregroundStyle(.secondary)
            if let error = store.storageError { Text(copy.message(error)).font(.footnote).foregroundStyle(.orange) }
            if let blockedSave, vm.savedId == nil, blockedSave.image === vm.image, blockedSave.target == target {
                if let nativeSession {
                    LiteWoundSlotActions(session: nativeSession, generation: blockedSave.generation, limit: blockedSave.limit) {
                        slotDestination = .tracking
                    } plus: { slotDestination = .plus }
                } else {
                    LiteWoundSlotControls { slotDestination = .tracking }
                }
            }
            if let saveNotice { Text(roster?.summary == saveNotice ? copy.history.roster(roster) : copy.message(saveNotice)).font(.footnote).foregroundStyle(.orange) }
            Button {
                guard woundCheck == nil, let target = currentSaveTarget else { return }
                saveTarget = target
                saveGeneration = vm.saveGeneration
                saveWithoutArea = outlineOnly
                saveOperation = vm.pendingSaveOperation
                showSaveConfirmation = true
            } label: {
                if woundCheck == .saving {
                    HStack {
                        ProgressView().accessibilityHidden(true)
                        Text(copy.text("正在確認傷口名額並存入紀錄…"))
                    }
                } else {
                    Text(copy.text(outlineOnly ? "存入照片與圈選（無面積）" : (vm.savedId == nil ? "存入紀錄" : "✓ 已存入紀錄")))
                }
            }
            .buttonStyle(.bordered)
            .disabled(vm.savedId != nil || vm.busy || target == nil || store.needsReload)
            .accessibilityIdentifier("lite.capture.saveRecord")
            if let message = vm.uploadMessage {
                Text(copy.message(message)).font(.footnote).foregroundStyle(.secondary)
            }
        }
    }

    private var currentSaveTarget: LiteWoundSaveTarget? {
        LiteWoundSaveTarget.resolve(addingNew: addingNewWound, selectedID: woundID,
            entered: LiteWoundLocation(side: woundSide, site: woundSite), groups: availableGroups)
    }

    private func selectLastWound() {
        resetWoundSelection()
        woundID = LiteGrouping.mostRecentWoundID(store.records.filter { $0.woundEnded != true }) ?? ""
    }

    private func resetWoundSelection() {
        woundID = ""
        addingNewWound = false
        woundSide = ""; woundSite = ""
        saveTarget = nil; saveNotice = nil
    }

    private func saveConfirmed(_ target: LiteWoundSaveTarget) {
        defer { saveTarget = nil }
        let generation = saveGeneration
        let outlineOnly = saveWithoutArea
        let operation = saveOperation
        let recognitionOwner = vm.recognitionOwnerForSave
        let localOnly = vm.saveLocallyOnly
        guard operation == vm.pendingSaveOperation else {
            saveNotice = "辨識狀態已更新，請重新確認後存入。"
            return
        }
        guard vm.savedId == nil, !vm.busy, !store.needsReload, generation == vm.saveGeneration,
              outlineOnly ? vm.canSaveOutlineOnly : vm.estimate.map({ liteVerdict($0).usable }) == true else { return }
        guard currentSaveTarget == target else {
            saveNotice = "傷口或位置已變更，請重新確認後存入。"
            return
        }
        guard woundCheck == nil else { return }
        woundCheck = .saving
        blockedSave = nil
        saveNotice = nil
        let draftID = vm.draft?.id
        let image = vm.image
        let accountGeneration = nativeSession?.identity.generation
        let account = nativeSession?.purchaseObservationAccount
        let checkedAt = nativeSession?.identity.now()
        let purchaseRevision = nativeSession?.purchases.confirmedUpdates
        let owner = availableGroups.first(where: { $0.id == target.woundID })?.account
        Task { @MainActor in
            defer { woundCheck = nil }
            var fullRoster: LiteWoundRoster?
            var hitLocalLimit = false
            do {
                let id = target.woundID.isEmpty
                    ? try LiteWoundRoster.newID(for: draftID ?? UUID().uuidString) : target.woundID
                let permit = try await nativeSession?.woundPermit(id: id, owner: owner,
                    recognitionOwner: recognitionOwner, localOnly: localOnly, store: store) { fullRoster = $0 }
                guard nativeSession?.identity.generation == accountGeneration, vm.image === image,
                      vm.draft?.id == draftID, currentSaveTarget == target, vm.pendingSaveOperation == operation,
                      vm.recognitionOwnerForSave == recognitionOwner, vm.saveLocallyOnly == localOnly,
                      vm.saveGeneration == generation, !store.needsReload, !vm.busy, vm.savedId == nil else { throw LiteWoundTrackingError.changed }
                guard store.maySave(to: id, permit: permit) else {
                    if permit == nil {
                        hitLocalLimit = true
                        throw LiteWoundTrackingError.full(1)
                    }
                    throw LiteWoundTrackingError.changed
                }
                persistConfirmed(target, permit: permit, outlineOnly: outlineOnly)
            } catch {
                let failure = (error as? LiteWoundTrackingError) ?? .unavailable
                if case .full = failure, target.woundID.isEmpty, let image {
                    var limit: LiteWoundSlotLimit?
                    if let nativeSession, let checkedAt, let purchaseRevision {
                        limit = await nativeSession.confirmedSlotLimit(for: fullRoster, account: account,
                                                             checkedAt: checkedAt, purchaseRevision: purchaseRevision)
                    }
                    guard measureVisible, scenePhase == .active, vm.image === image, vm.draft?.id == draftID,
                          currentSaveTarget == target, vm.savedId == nil,
                          nativeSession?.identity.generation == accountGeneration else { return }
                    if hitLocalLimit || limit != nil {
                        blockedSave = (image, target, accountGeneration, limit)
                    } else {
                        saveNotice = "暫時無法確認追蹤名額。這次拍攝仍在，可稍後再按「存入紀錄」。"
                    }
                } else if case .unavailable = failure {
                    saveNotice = "暫時無法確認追蹤名額。這次拍攝仍在，可稍後再按「存入紀錄」。"
                } else {
                    saveNotice = failure.localizedDescription
                }
            }
        }
    }

    private func persistConfirmed(_ target: LiteWoundSaveTarget, permit: LiteWoundPermit?, outlineOnly: Bool) {
        guard let saved = vm.saveCapture(in: store, selectedWoundID: target.woundID,
                                        location: target.location, permit: permit, outlineOnly: outlineOnly) else { return }
        woundID = saved.woundID ?? ""
        addingNewWound = false
        vm.savedId = saved.id
        // Only the server receipt confirms annotation delivery; local saving stays independent.
        if !saved.isOutlineOnly { vm.submitLayLabel(store: store) }
        // The durable measurement is authoritative even if draft finalization
        // is interrupted. Recovery excludes IDs already present in the index.
        let committedDraft = vm.draft
        if let id = vm.finishSavedCapture(in: store) {
            saveNotice = nil
            if measureVisible { onSaved(id) }
        }
        Task { @MainActor in
            if let committedDraft { await vm.markDraftSaved(committedDraft, in: store) }
            await vm.reloadDrafts(in: store)
        }
    }
}

private struct LiteWoundSlotControls: View {
    @Environment(\.locale) private var locale
    let manage: () -> Void
    var plus: (() -> Void)? = nil

    var body: some View {
        let copy = LiteCaptureCopy(locale: locale)
        Text(copy.text("請管理目前追蹤的傷口以騰出名額，再回來存入這次拍攝。")).font(.footnote)
        Button(copy.history.text("管理追蹤傷口"), action: manage)
            .accessibilityIdentifier("lite.capture.manageWounds")
        if let plus {
            Button(copy.text("查看 Plus：同時追蹤最多 5 處傷口"), action: plus)
                .accessibilityIdentifier("lite.capture.woundPlus")
        }
    }
}

/// Invalidate both actions when the original login or its verified limit changes.
private struct LiteWoundSlotActions: View {
    @ObservedObject private var session: LiteNativeSession
    @ObservedObject private var identity: LiteAccountIdentityStore
    @ObservedObject private var purchases: LiteNativePurchaseStore
    let generation: Int?
    let limit: LiteWoundSlotLimit?
    let manage: () -> Void
    let plus: () -> Void

    init(session: LiteNativeSession, generation: Int?, limit: LiteWoundSlotLimit?,
         manage: @escaping () -> Void, plus: @escaping () -> Void) {
        self.session = session
        identity = session.identity
        purchases = session.purchases
        self.generation = generation
        self.limit = limit
        self.manage = manage
        self.plus = plus
    }

    private var current: Bool {
        identity.generation == generation && (limit?.isCurrent(in: session) ?? (session.purchaseObservationAccount == nil))
    }

    var body: some View {
        TimelineView(.explicit([Date.now] + (limit.map { [$0.deadline] } ?? []))) { _ in
            if current {
                LiteWoundSlotControls(manage: { if current { manage() } },
                                      plus: limit?.canGainSlotWithPlus == true ? { if current { plus() } } : nil)
            }
        }
    }
}

// MARK: - 影像＋輪廓預覽

struct LitePreview: View {
    @Environment(\.locale) private var locale
    let image: UIImage
    let polys: [[[Int]]]
    let imageW: Int
    let imageH: Int

    var body: some View {
        let copy = LiteHistoryCopy(locale: locale)
        WoundImagePreview(image: image, polygons: polys, imageW: imageW, imageH: imageH, height: 280,
                          gestureHint: copy.text("雙指縮放與移動，檢查圈選邊界。"), resetTitle: copy.text("重設檢視"))
    }
}

/// A local view of one verified service reply. Indices refer to that reply only.
struct LiteContourTargets: Identifiable, Equatable {
    let captureID: String
    var revision: Int
    let accountGeneration: Int
    let operation: String
    let resultHash: String
    let polygons: [[[Int]]]
    let width: Int, height: Int
    var id: String { "\(captureID)/\(operation)/\(resultHash)/\(revision)/\(accountGeneration)" }

    func relativeCenter(_ index: Int) -> CGPoint {
        let points = polygons[index]
        let count = CGFloat(points.count)
        return CGPoint(x: CGFloat(points.reduce(0) { $0 + $1[0] }) / count / CGFloat(width),
                       y: CGFloat(points.reduce(0) { $0 + $1[1] }) / count / CGFloat(height))
    }
}

private struct LiteContourTargetPicker: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale
    private var copy: LiteCaptureCopy { LiteCaptureCopy(locale: locale) }
    let image: UIImage
    let targets: LiteContourTargets
    let busy: Bool
    let drawManually: () -> Void
    let apply: (Int) async -> Void
    @State private var selected: Int?
    init(image: UIImage, targets: LiteContourTargets, original: [[[Int]]], busy: Bool,
         drawManually: @escaping () -> Void, apply: @escaping (Int) async -> Void) {
        self.image = image; self.targets = targets; self.busy = busy
        self.drawManually = drawManually; self.apply = apply
        _selected = State(initialValue: original.count == 1 ? targets.polygons.firstIndex(of: original[0]) : nil)
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Text(copy.text("點照片上的編號或下方選項，查看輪廓後再確認。切換目標不另計辨識次數。"))
                    Image(uiImage: image).resizable().aspectRatio(contentMode: .fit)
                        .overlay {
                            GeometryReader { geometry in
                                let size = geometry.size
                                ZStack(alignment: .topLeading) {
                                    Canvas { context, _ in
                                        for i in targets.polygons.indices {
                                            let points = targets.polygons[i].map {
                                                CGPoint(x: CGFloat($0[0]) / CGFloat(targets.width) * size.width,
                                                        y: CGFloat($0[1]) / CGFloat(targets.height) * size.height)
                                            }
                                            var path = Path()
                                            path.addLines(points); path.closeSubpath()
                                            let active = selected == i
                                            let style = StrokeStyle(lineWidth: active ? 3 : 2,
                                                                    dash: active ? [] : [5, 3])
                                            context.stroke(path, with: .color(.black), lineWidth: active ? 5 : 3)
                                            context.stroke(path, with: .color(active ? .cyan : .white), style: style)
                                        }
                                    }
                                    ForEach(targets.polygons.indices, id: \.self) { i in
                                        let point = targets.relativeCenter(i)
                                        Button { selected = i } label: {
                                            Text(String(i + 1)).font(.footnote.bold().monospacedDigit())
                                                .foregroundStyle(selected == i ? .black : .white)
                                                .frame(minWidth: 24, minHeight: 24)
                                                .background(selected == i ? Color.cyan : .black, in: Circle())
                                                .overlay(Circle().stroke(.white))
                                                .padding(8)
                                        }.buttonStyle(.plain)
                                            .position(x: min(max(12, point.x * size.width), max(12, size.width - 12)),
                                                      y: min(max(12, point.y * size.height), max(12, size.height - 12)))
                                            .accessibilityHidden(true)
                                    }
                                }
                            }
                        }
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 130))], alignment: .leading) {
                        ForEach(targets.polygons.indices, id: \.self) { i in
                            let point = targets.relativeCenter(i)
                            let vertical = point.y < 1/3 ? "上方" : point.y > 2/3 ? "下方" : "中間"
                            let horizontal = point.x < 1/3 ? "左側" : point.x > 2/3 ? "右側" : "中央"
                            Button {
                                selected = i
                            } label: {
                                Label(copy.format("輪廓 %@（%@、%@）", String(i + 1), copy.text(vertical), copy.text(horizontal)),
                                      systemImage: selected == i ? "checkmark.circle.fill" : "circle")
                            }.buttonStyle(.bordered)
                                .accessibilityAddTraits(selected == i ? .isSelected : [])
                                .accessibilityIdentifier("lite.capture.target.\(i + 1)")
                        }
                    }
                    Button(copy.text("確認量測所選輪廓")) {
                        if let selected { Task { await apply(selected) } }
                    }.buttonStyle(.borderedProminent).disabled(selected == nil || busy)
                        .accessibilityIdentifier("lite.capture.confirmTarget")
                    Button(copy.text("都不符合，改用手動圈選"), action: drawManually)
                        .buttonStyle(.bordered)
                        .accessibilityIdentifier("lite.capture.drawInstead")
                }.padding()
            }
            .disabled(busy)
            .navigationTitle(copy.text("選擇量測目標"))
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(copy.text("取消")) { dismiss() }.disabled(busy)
                }
            }
            .interactiveDismissDisabled(busy)
        }
    }
}

// MARK: - 結果卡（表面積為主）

struct LiteResultCard: View {
    @Environment(\.locale) private var locale
    private var copy: LiteCaptureCopy { LiteCaptureCopy(locale: locale) }
    let e: DepthAreaResult
    let verdict: LiteVerdict

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if verdict.usable {
                Text(copy.format("LiDAR 表面積估算：%@ cm²", copy.history.decimal(e.surfaceAreaCm2)))
                    .font(.title3).bold()
                    .fixedSize(horizontal: false, vertical: true)
                Text(copy.text("（LiDAR 輔助表面積估算，僅供個人紀錄參考）"))
                    .font(.caption).foregroundStyle(.secondary)
                LiteVolumeReferenceView(volume: e.volumeMl, depth: e.maxDepthMm)
                Text(copy.projection(e))
                    .font(.caption2).foregroundStyle(.secondary)
                Text(copy.text("免貼紙深度估算；投影面積與表面積不同。深度覆蓋完整也不代表小凹凸已量準。"))
                    .font(.caption).foregroundStyle(.secondary)
                ForEach(verdict.warnings, id: \.self) { w in
                    Text("⚠ " + copy.message(w)).font(.footnote).foregroundStyle(.orange)
                }
            } else {
                Text(copy.text("這次拍攝品質不足，未計算面積")).font(.headline)
                if let b = verdict.blocker {
                    Text(copy.message(b)).font(.footnote).foregroundStyle(.orange)
                }
            }
            Text(copy.text("健康參考工具，非醫療診斷。傷口惡化、發燒或大量滲液請就醫。"))
                .font(.caption2).foregroundStyle(.secondary)
            NavigationLink(copy.text("精確度與限制")) { LiteMeasurementInfoView() }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background((verdict.usable ? Color.blue : Color.orange).opacity(0.08))
        .cornerRadius(10)
    }
}
