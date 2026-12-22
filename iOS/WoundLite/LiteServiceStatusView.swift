import SwiftUI

/// Re-enable the action when the deadline arrives. Never execute it from a timer.
struct LiteRecognitionRetryButton: View {
    let record: LiteServiceRecord?
    let title: String
    let action: () -> Void
    @Environment(\.locale) private var locale
    @State private var elapsed: Date?

    var body: some View {
        let deadline = Date(timeIntervalSince1970: record?.retryAt ?? 0)
        let delay = deadline.timeIntervalSinceNow
        let waiting = delay > 0 && delay <= (record?.maximumRetryDelay ?? 0) && elapsed != deadline
        let style = Date.FormatStyle(date: Calendar.current.isDateInToday(deadline) ? .omitted : .numeric,
                                     time: .standard).locale(locale)
        Button(waiting ? LiteCaptureCopy(locale: locale).format("%@ 後可再試", deadline.formatted(style)) : title,
               action: action)
            .disabled(waiting)
            .task(id: deadline) {
                guard waiting else { return }
                do { try await Task.sleep(for: .seconds(delay)) } catch { return }
                elapsed = deadline
            }
    }
}

/// Opt-in service UI component. No startup/public capture integration is enabled.
struct LiteServiceStatusView: View {
    let record: LiteServiceRecord
    let client: LiteServiceClient
    let loadJPEG: @Sendable (String) async throws -> Data?
    let onRecord: (LiteServiceRecord) -> Void
    @Environment(\.locale) private var locale
    @State private var busy = false
    @State private var message: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(LiteCaptureCopy(locale: locale).message(record.message))
            if record.canResubmit {
                LiteRecognitionRetryButton(record: record, title: busy ? "處理中…" : "重新送出") {
                    guard !busy else { return }
                    busy = true
                    message = nil
                    Task { @MainActor in
                        defer { busy = false }
                        do {
                            let intent = try await client.requestResubmission(record.captureID)
                            onRecord(intent)
                            guard intent.resubmitRequested == true else { return }
                            onRecord(try await client.resume(record.captureID, loadJPEG: loadJPEG))
                        }
                        catch LiteAppVerificationFailure.rejected { message = LiteAppVerificationFailure.message }
                        catch { message = "尚未確認送出；原照片與紀錄保留，請先核對狀態。" }
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(busy)
                .accessibilityIdentifier("lite.service.expired.resubmit")
            }
            if let message { Text(LiteCaptureCopy(locale: locale).message(message)).foregroundStyle(.secondary) }
        }
    }
}
