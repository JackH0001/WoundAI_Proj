import SwiftUI

extension ImageLoadQueue {
    func matchesRecognition(_ row: LiteServiceRecord, images: LocalImageStore, name: String) -> Bool {
        guard !Task.isCancelled, let bytes = images.rawBytes(name),
              let size = try? LiteServiceBytes.imageSize(bytes) else { return false }
        return row.width == size.0 && row.height == size.1 && row.imageSHA256 == LiteServiceBytes.hash(bytes)
    }
}

/// A saved manual record can outlive its capture draft. The protected service
/// journal is keyed by capture UUID, including on builds predating the operation pin.
@MainActor
enum LiteHistoryRecognition {
    static func unavailableMessage(for result: LiteServiceRecord) -> String {
        if result.note == "ready", result.next == "run", result.reply?.state == "ready" {
            return "上次查詢時仍需送圖才能辨識。手繪圈選已保留，紀錄頁不會重送照片。"
        }
        return result.note == "expired" ? "雲端結果已過查詢期限，手繪紀錄不變。" : "查無可用的辨識結果。手繪紀錄仍在，沒有重送照片。"
    }

    // A saved capture may predate operation pins. Only its original verified
    // ready receipt can explain why there is no result. Never follow a successor.
    static func isOriginalReady(_ row: LiteServiceRecord, captureID: String) -> Bool {
        row.captureID == captureID && row.operation == captureID && (row.recoveryHistory ?? []).isEmpty
            && row.note == "ready" && row.next == "run" && row.reply?.state == "ready"
            && row.reply?.receipt != nil && row.expectedAccount != nil
    }

    static func canInspect(_ record: LiteRecord) -> Bool {
        if record.source == "manual" { return true }
        return LiteNativeBuild.showsOwnerReview && record.source == "cloud"
            && record.cloudSync == nil && record.savedRecognitionAccount != nil
    }

    /// Revalidate the saved photo and account on both sides of an explicit status check.
    static func compare(_ displayed: LiteServiceRecord, for record: LiteRecord, store: LiteStore,
                        identity: LiteAccountIdentityStore, service: LiteServiceClient) async throws {
        let generation = identity.generation
        func unchanged() async throws {
            guard LiteNativeBuild.showsOwnerReview, !store.needsReload,
                  try await read(record, store: store, identity: identity, service: service) == displayed,
                  identity.generation == generation else { throw LiteServiceFailure.conflict }
            try Task.checkCancellation()
        }
        try await unchanged()
        try await service.compareStoredReceipt(displayed)
        try await unchanged()
    }

    static func read(_ record: LiteRecord, store: LiteStore, identity: LiteAccountIdentityStore,
                     service: LiteServiceClient, querying displayed: LiteServiceRecord? = nil) async throws -> LiteServiceRecord? {
        let start = identity.generation
        let pin = record.savedRecognitionOperation
        guard canInspect(record) else { return nil }
        let cloud = record.source == "cloud"
        guard !cloud || displayed == nil else { throw LiteServiceFailure.conflict }
        guard let id = try? LiteNativeSession.captureID(recordID: record.id),
              let row = try await service.storedIfPresent(id) else {
            guard pin == nil, displayed == nil else { throw LiteServiceFailure.conflict }
            return nil
        }
        // An older cloud save can only match its original capture, never a later replacement job.
        if cloud {
            guard row.note == "confirmed", row.next == "none", row.reply?.state == "completed",
                  row.reply?.receipt != nil, row.operation == (pin ?? id) else { return nil }
        }
        // Older manual saves did not store operation IDs. Never infer a match
        // from a photo alone or fall back to a fresh operation.
        let hintOnly = pin == nil && displayed == nil && row.next != "status" && row.note != "confirmed"
        if hintOnly {
            guard record.source == "manual", isOriginalReady(row, captureID: id) else { return nil }
        }
        guard pin == nil || pin == row.operation, row.expectedAccount != nil,
              await ImageLoadQueue.shared.matchesRecognition(row, images: store.images, name: record.imageName)
        else {
            if hintOnly { return nil }
            throw LiteServiceFailure.conflict
        }

        func verify(_ value: LiteServiceRecord) async throws {
            switch await identity.readRecognitionAccess() {
            case .checking, .unavailable: throw LiteServiceFailure.busy
            case .signedOut: throw LiteRecognitionAccountMismatch()
            case .available: break
            }
            guard let context = try? await identity.localServiceContext(),
                  context.account == value.expectedAccount,
                  record.savedRecognitionAccount == nil || record.savedRecognitionAccount == context.account,
                  context.installation == value.installation, context.origin == value.origin,
                  record.woundAccount == nil || record.woundAccount == context.account
            else { throw LiteRecognitionAccountMismatch() }
            try Task.checkCancellation()
            guard start == identity.generation, value.operation == row.operation, value.captureID == id,
                  value.imageSHA256 == row.imageSHA256, store.confirmCaptureIndex(),
                  !store.retiredCaptureIDs.contains(record.id),
                  let current = store.records.first(where: { $0.id == record.id }),
                  canInspect(current), current.source == record.source, current.imageName == record.imageName,
                  current.woundAccount == record.woundAccount, current.savedRecognitionOperation == pin,
                  current.savedRecognitionAccount == record.savedRecognitionAccount
            else { throw LiteServiceFailure.conflict }
        }
        if hintOnly {
            // This path was silent for unrelated jobs. Preserve that privacy,
            // including when the record or signed-in account changes mid-read.
            guard try await service.storedIfPresent(id) == row else { return nil }
            do { try await verify(row) }
            catch is CancellationError { throw CancellationError() }
            catch { return nil }
            return row
        }
        try await verify(row)
        guard let displayed else { return row }
        guard displayed == row, row.next == "status" else { throw LiteServiceFailure.conflict }
        // A status reply can require a fresh photo or successor. Never follow it here.
        let result = try await service.resume(id, statusOnly: true, expectedOperation: row.operation) { _ in
            throw LiteServiceFailure.invalidState
        }
        try await verify(result)
        return result
    }
}

struct LiteHistoryRecognitionPanel: View {
    let record: LiteRecord
    @ObservedObject var store: LiteStore
    @ObservedObject var identity: LiteAccountIdentityStore
    let service: LiteServiceClient
    @Environment(\.locale) private var locale
    @State private var loadedGeneration: Int?
    @State private var result: LiteServiceRecord?
    @State private var problem: String?
    @State private var request: Task<Void, Never>?
    @State private var checked = false

    var body: some View {
        let copy = LiteHistoryCopy(locale: locale)
        VStack(alignment: .leading, spacing: 8) {
            if loadedGeneration == identity.generation {
                if let problem {
                    Text(copy.text(problem)).font(.footnote).foregroundStyle(.secondary)
                    Button(copy.text("重讀手機上的辨識狀態")) { startReading(nil) }
                        .disabled(request != nil)
                } else if let result {
                    Text(copy.text("原照片的個人雲端辨識")).font(.headline)
                    if result.next == "status" {
                        Text(copy.text(checked ? "辨識結果尚未確認，可稍後再查。" : "只查詢原工作，不重送照片。")).font(.footnote)
                        LiteRecognitionRetryButton(record: result,
                            title: copy.text(request == nil ? "查詢原辨識結果" : "正在查詢原辨識結果…")) {
                            startReading(result)
                        }
                        .disabled(request != nil)
                        .accessibilityIdentifier("lite.record.queryRecognition")
                    } else if result.note == "confirmed", let answer = result.reply?.result {
                        if LiteNativeBuild.showsOwnerReview {
                            LiteOwnerReceiptCheck(record: result, service: service, identity: identity,
                                compareSaved: {
                                    try await LiteHistoryRecognition.compare(result, for: record, store: store,
                                        identity: identity, service: service)
                                })
                                .id(result.operation)
                        }
                        if record.source == "manual", answer.wound_polygons.isEmpty {
                            Text(copy.text("這次辨識沒有找到圈選，手繪紀錄不變。"))
                        } else if record.source == "manual" {
                            LiteSavedServicePreview(journal: result, answer: answer, images: store.images, name: record.imageName)
                                .id(result.revision)
                        }
                    } else {
                        Text(copy.text(LiteHistoryRecognition.unavailableMessage(for: result)))
                    }
                }
            }
        }
        .onChange(of: identity.generation, initial: true) { _, _ in
            request?.cancel()
            request = nil
            loadedGeneration = nil
            startReading(nil)
        }
        .onDisappear { request?.cancel(); request = nil }
    }

    private func startReading(_ displayed: LiteServiceRecord?) {
        guard request == nil else { return }
        let start = identity.generation
        request = Task { @MainActor in
            defer { if !Task.isCancelled { request = nil } }
            let value: LiteServiceRecord?, errorMessage: String?
            do {
                value = try await LiteHistoryRecognition.read(record, store: store, identity: identity,
                                                             service: service, querying: displayed)
                errorMessage = nil
            } catch is LiteRecognitionAccountMismatch {
                value = nil
                errorMessage = "請登入原本的個人服務帳號，再查詢這筆辨識。"
            } catch {
                value = nil
                errorMessage = "暫時無法確認這筆辨識，原紀錄已保留。"
            }
            guard !Task.isCancelled, start == identity.generation else { return }
            checked = displayed != nil
            result = value
            problem = errorMessage
            loadedGeneration = start
        }
    }
}
