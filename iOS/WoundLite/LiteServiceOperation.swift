import Foundation
import CryptoKit
import ImageIO
import Darwin

// Opt-in dependencies only. No app startup, research preference, quota reset,
// account enrollment, automatic background task or public UI is changed here.
enum LiteServiceFailure: Error { case invalidState, conflict, busy, missingImage, invalidResponse }

/// The service rejected an app assertion. It does not identify which verification check failed.
enum LiteAppVerificationFailure: Error {
    case rejected
    static let message = "服務無法驗證這部裝置的 App。請確認是否有可用更新，再回到這張照片繼續。"

    static func matches(_ response: HTTPURLResponse, body: Data) -> Bool {
        guard response.statusCode == 401, body.count <= 32_768,
              let text = String(data: body, encoding: .utf8) else { return false }
        return LiteServiceBytes.isSingleFieldJSON(text, key: "error", value: "lite_attestation_required")
    }
}

/// An account check or renewal was throttled before sending the recognition request.
struct LiteRecognitionAdmissionWait: Error {
    let seconds: Int
}

struct LiteRecognitionAccountMismatch: Error {
    static let message = "請切回原本的個人服務帳號，再繼續這張照片。"
}

/// Account-aware transports return the subject that authorized this exact response.
protocol LiteAccountBoundServiceTransport: LiteAuthenticatedTransport {
    /// Local dispatch restriction only. Remote admission still runs at send time.
    func localRecognitionAccount(installation: String) async throws -> String
    func verifyRecognitionAccount(_ expected: String, installation: String) async throws
    func sendRecognition(_ request: URLRequest, installation: String, expectedAccount: String?,
                         mayBeUnsubmitted: Bool) async throws
        -> (data: Data, http: HTTPURLResponse, accountSHA256: String)
}

enum LiteServiceBytes {
    static func hash(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
    static func hex(_ text: String, _ count: Int = 64) -> Bool {
        LiteAttestClient.matches(text, "[0-9a-f]{\(count)}")
    }
    /// Match only known literal fields, in any order. Reject duplicates, coercion and trailing data.
    private static func exactObject(_ text: String, _ fields: [String:String]) -> Bool {
        let scanner = Scanner(string: text)
        scanner.caseSensitive = true
        scanner.charactersToBeSkipped = CharacterSet(charactersIn: " \t\r\n")
        var remaining = fields
        guard scanner.scanString("{") != nil else { return false }
        while !remaining.isEmpty {
            guard let key = remaining.keys.first(where: { scanner.scanString("\"\($0)\"") != nil }),
                  scanner.scanString(":") != nil, let value = remaining.removeValue(forKey:key),
                  scanner.scanString(value) != nil, scanner.scanString(remaining.isEmpty ? "}" : ",") != nil
            else { return false }
        }
        return scanner.isAtEnd
    }
    static func isSingleFieldJSON(_ text: String, key: String, value: String) -> Bool {
        exactObject(text, [key:"\"\(value)\""])
    }
    enum TerminalReply { case expired, imageRejected, resultTooComplex }
    /// Only the service's exact disposition can end the user's recovery path.
    static func terminalReply(_ data: Data, _ response: HTTPURLResponse) -> TerminalReply? {
        guard response.mimeType == "application/json", data.count <= 512,
              let text = String(data:data, encoding:.utf8) else { return nil }
        func matches(_ code: String) -> Bool {
            exactObject(text, ["error":"\"\(code)\"", "keep_local":"true", "retry_action":"\"none\""])
        }
        switch response.statusCode {
        case 410 where matches("lite_operation_expired"): return .expired
        case 422 where matches("lite_image_rejected"): return .imageRejected
        case 422 where matches("lite_result_too_complex"): return .resultTooComplex
        default: return nil
        }
    }
    static func signInRequired(_ data: Data, _ response: HTTPURLResponse) -> Bool {
        guard response.statusCode == 401, response.mimeType == "application/json",
              data.count <= 512, let text = String(data:data,encoding:.utf8) else { return false }
        return exactObject(text, ["error":"\"lite_sign_in_required\"", "keep_local":"true"])
    }
    /// Quota refresh and recognition must agree on what proves a missing operation.
    static func unsubmitted(_ data: Data, _ response: HTTPURLResponse) -> Bool {
        guard response.statusCode == 404, response.mimeType == "application/json",
              data.count <= 512, let text = String(data:data,encoding:.utf8) else { return false }
        return exactObject(text, ["error":"\"lite_operation_unknown\"", "keep_local":"true", "retry_action":"\"prepare\""])
    }
    static func imageSize(_ jpeg: Data) throws -> (Int, Int) {
        guard (1...8*1024*1024).contains(jpeg.count),
              let source = CGImageSourceCreateWithData(jpeg as CFData, nil),
              CGImageSourceGetType(source) as String? == "public.jpeg",
              let p = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let w = p[kCGImagePropertyPixelWidth] as? Int, let h = p[kCGImagePropertyPixelHeight] as? Int,
              (1...8192).contains(w), (1...8192).contains(h), w*h <= 16_000_000,
              (p[kCGImagePropertyOrientation] as? Int ?? 1) == 1 else { throw LiteServiceFailure.invalidState }
        return (w,h)
    }
}

struct LiteServiceResult: Codable, Equatable, Sendable {
    let image_w: Int, image_h: Int
    let wound_polygons: [[[Double]]]
    let confidence: Double
    let route: String
    var student_output_contract: String? = nil
    func validate() throws {
        guard (1...8192).contains(image_w), (1...8192).contains(image_h), image_w*image_h <= 16_000_000,
              confidence.isFinite, (0...1).contains(confidence), (1...64).contains(route.count),
              wound_polygons.count <= 32, wound_polygons.reduce(0, { $0+$1.count }) <= 512 else {
            throw LiteServiceFailure.invalidResponse
        }
        if let contract = student_output_contract {
            guard (1...128).contains(contract.utf8.count),
                  contract.range(of: #"\A[a-z0-9][a-z0-9._/-]*\z"#, options: .regularExpression) != nil
            else { throw LiteServiceFailure.invalidResponse }
        }
        for polygon in wound_polygons {
            guard (3...512).contains(polygon.count) else { throw LiteServiceFailure.invalidResponse }
            for point in polygon {
                guard point.count == 2, point.allSatisfy(\.isFinite), point[0] >= 0, point[1] >= 0,
                      point[0] < Double(image_w), point[1] < Double(image_h) else { throw LiteServiceFailure.invalidResponse }
            }
        }
    }
}

struct LiteServiceReceipt: Codable, Equatable, Sendable {
    let day: Int, operation: String, request_digest: String, outcome: String
    let result_sha256: String?, grant_sha256: String
    let admitted_limit: Int
}

struct LiteServiceRecoveryAuthorization: Codable, Equatable, Sendable {
    let version: Int, parent_operation: String, parent_day: Int, parent_request_digest: String
    let image_sha256: String, fence_sha256: String, successor_operation: String, successor_day: Int
    let authorization_sha256: String
    var reason: String? = nil
    func validate(parent: String, image: String, day: Int?) throws {
        guard (version == 1 && reason == nil) || (version == 2 && reason == "reservation_expired") else {
            throw LiteServiceFailure.invalidResponse
        }
        guard parent_operation == parent, image_sha256 == image,
              LiteServiceBytes.hex(parent,32), LiteServiceBytes.hex(successor_operation,32),
              successor_operation != parent, (0..<100_000_000).contains(parent_day),
              successor_day >= parent_day, (version == 2 || successor_day > parent_day), successor_day < 100_000_000,
              day == nil || day == parent_day,
              [parent_request_digest,image_sha256,fence_sha256,authorization_sha256].allSatisfy({LiteServiceBytes.hex($0)}) else {
            throw LiteServiceFailure.invalidResponse
        }
    }
}

struct LiteServiceRecoveryCheckpoint: Codable, Equatable, Sendable {
    let authorization: LiteServiceRecoveryAuthorization
    let priorRevision: Int, priorNote: String, priorDay: Int?
    let priorNext: String, priorRetryAt: Double, priorRequestDigest: String?
    let priorReply: LiteServiceReply?
}

struct LiteServiceReply: Codable, Equatable, Sendable {
    let state: String, operation: String, day: Int, retry_action: String, research_stored: Bool
    let receipt: LiteServiceReceipt?, result: LiteServiceResult?, result_json: String?
    let service_result_stored: Bool?, result_expires: Int?
    var recovery: LiteServiceRecoveryAuthorization? = nil
    var cancel_reason: String? = nil

    func validate(for record: LiteServiceRecord) throws {
        guard operation == record.operation, (0..<100_000_000).contains(day), !research_stored,
              record.day == nil || record.day == day else { throw LiteServiceFailure.invalidResponse }
        if state == "recovery_available" || state == "new_operation_required" {
            if recovery?.version == 2 {
                guard record.resubmitRequested == true, record.reply?.state == "cancelled",
                      record.reply?.cancel_reason == "reservation_expired", retry_action == "resubmit",
                      record.requestDigest == recovery?.parent_request_digest,
                      record.reply?.receipt?.result_sha256 == recovery?.fence_sha256 else { throw LiteServiceFailure.invalidResponse }
            } else {
                guard record.requestDigest == nil, record.reply?.receipt == nil,
                      retry_action == "recover" else { throw LiteServiceFailure.invalidResponse }
            }
            guard receipt == nil, result == nil, result_json == nil, cancel_reason == nil,
                  service_result_stored != true else { throw LiteServiceFailure.invalidResponse }
            if state == "new_operation_required" {
                guard let recovery else { throw LiteServiceFailure.invalidResponse }
                try recovery.validate(parent:record.operation,image:record.imageSHA256,day:day)
            } else if recovery != nil { throw LiteServiceFailure.invalidResponse }
            return
        }
        guard recovery == nil else { throw LiteServiceFailure.invalidResponse }
        guard cancel_reason == nil || (state == "cancelled" && ["reservation_expired","preflight_rejected","cancelled_unknown"].contains(cancel_reason!)) else {
            throw LiteServiceFailure.invalidResponse
        }
        if state == "awaiting_reservation" {
            guard record.requestDigest == nil, receipt == nil, result == nil, result_json == nil,
                  retry_action == "prepare" else { throw LiteServiceFailure.invalidResponse }
            return
        }
        guard let r = receipt, r.day == day, r.operation == operation,
              LiteServiceBytes.hex(r.request_digest), LiteServiceBytes.hex(r.grant_sha256),
              record.requestDigest == nil || record.requestDigest == r.request_digest,
              [2,10].contains(r.admitted_limit), let expires = result_expires,
              expires > day*86400, expires <= (day+2)*86400 else { throw LiteServiceFailure.invalidResponse }
        if let prior = record.reply?.receipt {
            guard prior.grant_sha256 == r.grant_sha256, prior.admitted_limit == r.admitted_limit,
                  record.reply?.result_expires == result_expires else { throw LiteServiceFailure.invalidResponse }
        }
        if state == "completed" {
            guard retry_action == "none", service_result_stored == true,
                  let result, let raw = result_json, raw.utf8.count <= 8192,
                  let hash = r.result_sha256, LiteServiceBytes.hex(hash),
                  LiteServiceBytes.hash(Data(raw.utf8)) == hash,
                  try JSONDecoder().decode(LiteServiceResult.self, from: Data(raw.utf8)) == result,
                  result.image_w == record.width, result.image_h == record.height,
                  r.outcome == (result.wound_polygons.isEmpty ? "empty" : "succeeded") else {
                throw LiteServiceFailure.invalidResponse
            }
            try result.validate()
        } else {
            guard result == nil, result_json == nil, service_result_stored == false else { throw LiteServiceFailure.invalidResponse }
            let states = ["ready": ("reserved", "run"), "pending": ("running", "status"), "cancelled": ("cancelled", "none")]
            guard let expected = states[state], r.outcome == expected.0, retry_action == expected.1 else {
                throw LiteServiceFailure.invalidResponse
            }
        }
    }
}

struct LiteServiceRecord: Codable, Equatable, Sendable {
    var version = 1
    let captureID: String
    var operation: String
    let origin: String, installation: String, imageSHA256: String
    let width: Int, height: Int
    var revision = 1
    var next = "prepare"
    var note = "local"
    var lastRequestWasOffline: Bool?
    // Optional detail on the existing "unavailable" state keeps old and new journals readable.
    var lastRequestFailedAppVerification: Bool?
    var accessDenial: LiteTestAccessDenial?
    var originalAccountUnconfirmed: Bool?
    var unverifiedStatusReply: Bool?
    var requiresManualStatusCheck: Bool {
        lastRequestFailedAppVerification == true || accessDenial != nil || originalAccountUnconfirmed == true || unverifiedStatusReply == true
    }
    /// Leave the last offline message intact. Neither path needs an automatic
    /// status check or a fresh balance request when the screen reappears.
    var pausesAutomaticReads: Bool {
        requiresManualStatusCheck || lastRequestWasOffline == true
    }
    var attemptLimitReached: Bool?
    enum SuccessQuotaState: String, Codable { case pending, used }
    var successQuotaState: SuccessQuotaState?
    var retryAt: Double = 0
    /// Older journals and generic capacity replies keep their one-hour guard.
    var serviceBudget: Bool? = nil
    var maximumRetryDelay: TimeInterval {
        serviceBudget == true && (note == "capacity" || canResubmit)
            ? LiteServiceBudgetWait.maximumDelay : ResearchCapacityWait.maximumDelay
    }
    var day: Int?
    var requestDigest: String?
    /// Learned only from an admitted prepare response. Existing journals decode as nil.
    var accountSHA256: String?
    /// Local account restriction, saved before prepare can leave the phone.
    /// It cannot establish ownership or replace a verified prepare receipt.
    var dispatchAccountSHA256: String?
    var expectedAccount: String? { accountSHA256 ?? dispatchAccountSHA256 }
    var needsLegacyAccountCheck: Bool {
        expectedAccount == nil && (next == "run" || next == "resubmit" || canResubmit)
    }
    /// A successor already exists when its authorization arrives, even if
    /// the prepare reply is lost and it does not have a quota receipt yet.
    var mayBeUnsubmitted: Bool {
        operation == captureID && (recoveryHistory ?? []).isEmpty && day == nil
            && requestDigest == nil && reply == nil && accountSHA256 == nil
    }
    var needsStatusCheck: Bool { next == "status" || needsLegacyAccountCheck }
    var reply: LiteServiceReply?
    var recoveryHistory: [LiteServiceRecoveryCheckpoint]? = nil
    var resubmitRequested: Bool? = nil

    func validate() throws {
        guard [1,2].contains(version), LiteServiceBytes.hex(captureID,32), LiteServiceBytes.hex(operation,32),
              LiteServiceBytes.hex(imageSHA256), revision > 0,
              accountSHA256.map({ LiteServiceBytes.hex($0) }) ?? true,
              LiteAttestClient.matches(installation,"[A-Za-z0-9_-]{1,128}"),
              (1...8192).contains(width), (1...8192).contains(height), width*height <= 16_000_000,
              ["prepare","run","status","recover","resubmit","none"].contains(next),
              ["local","checking","ready","pending","confirmed","quota","capacity","unavailable","review","expired","rejected","missingImage","recovering","reservationExpired","cancelled","resubmitting","resultTooComplex"].contains(note),
              retryAt.isFinite, retryAt >= 0, day == nil || day! >= 0,
              requestDigest == nil || LiteServiceBytes.hex(requestDigest!) else { throw LiteServiceFailure.invalidState }
        if let dispatchAccountSHA256 {
            guard LiteServiceBytes.hex(dispatchAccountSHA256),
                  accountSHA256 == nil || accountSHA256 == dispatchAccountSHA256 else {
                throw LiteServiceFailure.invalidState
            }
        }
        let history=recoveryHistory ?? []
        if accountSHA256 != nil, reply?.receipt == nil, !history.contains(where: { $0.priorReply?.receipt != nil }) {
            throw LiteServiceFailure.invalidState
        }
        if version == 1 {
            guard history.isEmpty, operation == captureID else { throw LiteServiceFailure.invalidState }
        } else {
            guard (1...8).contains(history.count) else { throw LiteServiceFailure.invalidState }
            var previous=captureID, seen=Set([captureID]), priorRevision=0, priorDay: Int? = nil
            for item in history {
                let auth=item.authorization
                try auth.validate(parent:previous,image:imageSHA256,day:item.priorDay)
                guard item.priorRevision > priorRevision, item.priorRevision < revision,
                      item.priorRetryAt.isFinite, item.priorRetryAt >= 0,
                      ["prepare","run","status","recover","resubmit","none"].contains(item.priorNext),
                      item.priorReply == nil || (item.priorReply?.operation == previous && item.priorReply?.day == auth.parent_day),
                      priorDay == nil || auth.parent_day == priorDay,
                      seen.insert(auth.successor_operation).inserted else { throw LiteServiceFailure.invalidState }
                if auth.version == 2 {
                    guard item.priorReply?.state == "cancelled", item.priorReply?.cancel_reason == "reservation_expired",
                          item.priorRequestDigest == auth.parent_request_digest,
                          item.priorReply?.receipt?.result_sha256 == auth.fence_sha256 else { throw LiteServiceFailure.invalidState }
                } else {
                    guard item.priorReply?.receipt == nil, item.priorRequestDigest == nil else { throw LiteServiceFailure.invalidState }
                }
                priorRevision=item.priorRevision;previous=auth.successor_operation;priorDay=auth.successor_day
            }
            guard operation == previous, day == priorDay else { throw LiteServiceFailure.invalidState }
        }
        if let reply { try reply.validate(for:self) }
        if requestDigest != nil { guard day != nil else { throw LiteServiceFailure.invalidState } }
        if let reply { guard day == reply.day, reply.receipt == nil || requestDigest == reply.receipt?.request_digest else { throw LiteServiceFailure.invalidState } }
        if next == "run" { guard reply?.state == "ready", requestDigest != nil else { throw LiteServiceFailure.invalidState } }
        if resubmitRequested == true || next == "resubmit" {
            guard resubmitRequested == true, reply?.state == "cancelled", reply?.cancel_reason == "reservation_expired" else {
                throw LiteServiceFailure.invalidState
            }
        }
        if accessDenial != nil {
            guard lastRequestFailedAppVerification != true, serviceBudget != true else { throw LiteServiceFailure.invalidState }
        }
        if originalAccountUnconfirmed == true {
            guard expectedAccount == nil, requestDigest != nil, accessDenial == nil, lastRequestFailedAppVerification != true else {
                throw LiteServiceFailure.invalidState
            }
        }
        if requiresManualStatusCheck {
            guard note == "unavailable", next == "status", lastRequestWasOffline != true else { throw LiteServiceFailure.invalidState }
        }
        if note == "resultTooComplex" {
            guard next == "none", reply?.state != "completed" else { throw LiteServiceFailure.invalidState }
        }
        if note == "confirmed" { guard next == "none", reply?.state == "completed" else { throw LiteServiceFailure.invalidState } }
    }

    // A status-only check can stop at any of these steps. Do not imply the
    // client is sending a photo while it is waiting for an explicit tap.
    var continuationPrompt: String? {
        if originalAccountUnconfirmed == true { return LiteRecognitionAccountMismatch.message }
        if unverifiedStatusReply == true { return "暫時無法確認辨識進度。請稍後再查詢，查詢不會重送照片。" }
        if needsLegacyAccountCheck {
            if canResubmit { return "預留已逾時。請先查詢這次辨識結果，確認後才可重新送出。" }
            return "請點「查詢這次辨識結果」查看進度。查詢不會重送照片。"
        }
        switch (note, next) {
        case ("local", "prepare"), ("ready", "prepare"), ("ready", "run"), ("recovering", "prepare"):
            return "原照片已保留。要繼續，請點「送出原照片繼續辨識」。"
        case ("recovering", "recover"):
            return "已跨日。請點「送出原照片繼續辨識」，重新確認今天的額度。"
        case ("resubmitting", "resubmit"):
            return "已保留重送選擇。請點「送出原照片繼續辨識」，重新確認額度。"
        default:
            return nil
        }
    }

    var message: String {
        if let continuationPrompt { return continuationPrompt }
        switch note {
        case "confirmed": return "辨識結果與回執已核對；尚未存入量測紀錄或研究庫。"
        case "quota":
            if attemptLimitReached == true { return "今日辨識嘗試已達上限，請在額度重置後繼續使用這張照片。" }
            switch successQuotaState {
            case .pending: return "其他辨識暫時占用名額。名額釋出後，可繼續辨識這張照片。"
            case .used: return "今天的辨識額度已用完。額度可用時，可繼續辨識這張照片。"
            case nil: return "這次辨識正在等候可用額度，原照片已保留。"
            }
        case "capacity": return "服務忙碌，稍後核對原工作；不需重新拍攝。"
        case "pending", "checking": return "正在核對原辨識工作；尚未確認完成，不會另建一筆重複辨識。"
        case "unavailable":
            if let accessDenial { return accessDenial.photoMessage }
            if lastRequestFailedAppVerification == true {
                return LiteAppVerificationFailure.message
            }
            if lastRequestWasOffline == true {
                return "上次連線時裝置離線。照片已保存，連網後可查詢同一筆，或先在手機圈選。"
            }
            return "個人服務暫時無法確認結果。照片已保存，可稍後查詢同一筆，或在手機圈選傷口。"
        case "expired": return "這次雲端結果已過查詢期限。可在原照片上手動圈選或修改圈選。"
        case "resultTooComplex": return "雲端無法傳回完整輪廓，這次未計入成功辨識次數。可在這張照片上圈選，或重新拍攝。"
        case "rejected": return "本次影像未通過檢查；未執行辨識，原資料保留。"
        case "reservationExpired": return "預留已逾時，尚未執行辨識。原照片保留；按「重新送出」後將重新檢查額度。"
        case "cancelled": return "原工作已取消，但原因尚未確認；資料保留，請先核對，不會自動重送。"
        case "missingImage": return "找不到相符的原照片，已停止傳送；請保留紀錄待核對。"
        case "review": return "服務回覆或資料不一致，已停止傳送；請保留原紀錄待核對。"
        default: return "辨識工作已保存在手機，尚未確認雲端完成。"
        }
    }

    var canResubmit: Bool {
        note == "reservationExpired" && next == "none" && resubmitRequested != true && reply?.state == "cancelled" &&
        reply?.cancel_reason == "reservation_expired" && (recoveryHistory?.count ?? 0) < 8
    }
}

protocol LiteServiceJournal: Sendable {
    func load(_ id: String) async throws -> Data?
    func replace(_ id: String, expected: Data?, with data: Data) async throws
}

/// Atomic protected journal; explicit directory, no singleton or production wiring.
/// OS lock also prevents two actor instances from overwriting one another.
actor LiteServiceFileJournal: LiteServiceJournal {
    let directory: URL
    init(directory: URL) { self.directory = directory }
    private func locked<T>(_ id: String, body: (URL) throws -> T) throws -> T {
        guard LiteServiceBytes.hex(id,32) else { throw LiteServiceFailure.invalidState }
        try HealthDataFiles.prepareDirectory(directory)
        let lock = directory.appendingPathComponent("journal.lock")
        let fd = Darwin.open(lock.path, O_CREAT|O_RDWR|O_NOFOLLOW|O_CLOEXEC, S_IRUSR|S_IWUSR)
        guard fd >= 0 else { throw LiteServiceFailure.invalidState }
        defer { Darwin.close(fd) }
        try HealthDataFiles.excludeExistingFile(lock)
        guard flock(fd, LOCK_EX|LOCK_NB) == 0 else { throw LiteServiceFailure.busy }
        defer { flock(fd,LOCK_UN) }
        return try body(directory.appendingPathComponent(id+".json"))
    }
    private func read(_ file: URL) throws -> Data? {
        do { try HealthDataFiles.excludeExistingFile(file) }
        catch let e as NSError where e.domain == NSCocoaErrorDomain && e.code == NSFileReadNoSuchFileError { return nil }
        let size = try file.resourceValues(forKeys:[.fileSizeKey]).fileSize ?? Int.max
        guard size <= 64_000 else { throw LiteServiceFailure.invalidState }
        let data = try Data(contentsOf:file)
        guard data.count <= 64_000 else { throw LiteServiceFailure.invalidState }; return data
    }
    func load(_ id: String) throws -> Data? { try locked(id) { try read($0) } }
    func replace(_ id: String, expected: Data?, with data: Data) throws {
        guard data.count <= 64_000 else { throw LiteServiceFailure.invalidState }
        try locked(id) { file in
            guard try read(file) == expected else { throw LiteServiceFailure.conflict }
            try HealthDataFiles.write(data,to:file)
            guard try read(file) == data else { throw LiteServiceFailure.invalidState }
        }
    }
}

/// Requires an already registered device and explicit service permission; does
/// not infer permission from research consent or create a new identity on error.
struct LiteSignedServiceTransport: LiteAuthenticatedTransport {
    let client: LiteAttestClient
    let allowService: @Sendable () async -> Bool
    static func recognizes(_ url: URL) -> Bool {
        ["prepare", "run", "status", "recover", "resubmit"].contains(url.lastPathComponent)
            && url.path == "/api/v1/lite/service/" + url.lastPathComponent
    }
    func installation() async throws -> String {
        guard await allowService() else { throw LiteAttestFailure.consentRequired }
        guard let owner = try await client.existingInstallation() else { throw LiteAttestFailure.invalidState }
        guard await allowService() else { throw LiteAttestFailure.consentRequired }; return owner
    }
    func send(_ request: URLRequest, installation: String) async throws -> (Data, HTTPURLResponse) {
        guard let url = request.url, Self.recognizes(url),
              try await self.installation() == installation else { throw LiteAttestFailure.invalidRequest }
        return try await client.send(request,installation:installation,requestID:UUID(),allowSending:allowService)
    }
}

enum LiteReceiptCheckFailure: Error { case expired, signIn, unavailable, mismatch }

actor LiteServiceClient {
    /// One explicit lookup of an already completed job. Never opens a photo,
    /// rewrites local evidence, adopts a changed result or dispatches another action.
    func compareStoredReceipt(_ displayed: LiteServiceRecord) async throws {
        guard !busy else { throw LiteServiceFailure.busy }
        busy = true
        defer { busy = false }
        try Task.checkCancellation()
        guard LiteServiceBytes.hex(displayed.captureID, 32) else { throw LiteServiceFailure.invalidState }
        let (original, record) = try await read(displayed.captureID)
        guard record == displayed, record.note == "confirmed", record.next == "none",
              let expected = record.reply, expected.state == "completed", expected.receipt != nil,
              let account = record.expectedAccount,
              let signed = transport as? any LiteAccountBoundServiceTransport else {
            throw LiteServiceFailure.conflict
        }
        func unchanged() async throws {
            guard try await signed.installation() == record.installation,
                  try await signed.localRecognitionAccount(installation: record.installation) == account else {
                throw LiteRecognitionAccountMismatch()
            }
            guard try await journal.load(record.captureID) == original else { throw LiteServiceFailure.conflict }
            try Task.checkCancellation()
        }
        var request = URLRequest(url: origin.appendingPathComponent("api/v1/lite/service/status"))
        request.httpMethod = "POST"
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject:
            ["anon_id":record.installation, "operation":record.operation], options:.sortedKeys)
        try await unchanged()
        let reply = try await signed.sendRecognition(request, installation: record.installation,
            expectedAccount: account, mayBeUnsubmitted: false)
        try await unchanged()
        guard reply.accountSHA256 == account, reply.http.url == request.url else { throw LiteServiceFailure.conflict }
        if LiteServiceBytes.terminalReply(reply.data, reply.http) == .expired { throw LiteReceiptCheckFailure.expired }
        if LiteServiceBytes.signInRequired(reply.data, reply.http) { throw LiteReceiptCheckFailure.signIn }
        guard reply.http.statusCode == 200, reply.data.count <= 32_768, reply.http.mimeType == "application/json",
              Self.uniqueReceiptFields(reply.data) else { throw LiteReceiptCheckFailure.unavailable }
        let remote = try JSONDecoder().decode(LiteServiceReply.self, from: reply.data)
        guard remote.state == "completed" else { throw LiteReceiptCheckFailure.unavailable }
        guard remote == expected else { throw LiteReceiptCheckFailure.mismatch }
        try remote.validate(for: record)
        try Task.checkCancellation()
    }

    // Foundation can collapse duplicate keys. Compare field counts before and
    // after parsing so even escaped duplicates cannot pass an exact comparison.
    private static func uniqueReceiptFields(_ data: Data) -> Bool {
        guard String(data: data, encoding: .utf8) != nil,
              let decoded = try? JSONSerialization.jsonObject(with: data) as? [String:Any],
              let normalized = try? JSONSerialization.data(withJSONObject: decoded) else { return false }
        func fields(_ bytes: Data) -> Int {
            var quoted = false, escaped = false, count = 0
            for b in bytes {
                if escaped { escaped = false }
                else if b == 92 && quoted { escaped = true }
                else if b == 34 { quoted.toggle() }
                else if b == 58 && !quoted { count += 1 }
            }
            return count
        }
        return fields(data) == fields(normalized)
    }


    let origin: URL
    private let transport: any LiteAuthenticatedTransport
    private let journal: any LiteServiceJournal
    private let now: @Sendable () -> Date
    private var busy = false
    init(origin: URL, transport: any LiteAuthenticatedTransport, journal: any LiteServiceJournal,
         now: @escaping @Sendable () -> Date = { Date() }) throws {
        guard origin.scheme == "https", origin.host != nil, origin.port == nil, origin.path.isEmpty,
              origin.user == nil, origin.password == nil, origin.query == nil, origin.fragment == nil,
              !origin.absoluteString.contains("%") else { throw LiteServiceFailure.invalidState }
        self.origin=origin; self.transport=transport; self.journal=journal; self.now=now
    }
    private func read(_ id: String) async throws -> (Data,LiteServiceRecord) {
        guard let data = try await journal.load(id), data.count <= 64_000 else { throw LiteServiceFailure.invalidState }
        let record = try JSONDecoder().decode(LiteServiceRecord.self,from:data); try record.validate()
        guard record.captureID == id, record.origin == origin.absoluteString else { throw LiteServiceFailure.conflict }
        return (data,record)
    }
    private func save(_ record: inout LiteServiceRecord, previous: inout Data) async throws {
        record.revision += 1; try record.validate()
        let data = try JSONEncoder().encode(record)
        try await journal.replace(record.captureID,expected:previous,with:data); previous=data
    }
    /// Caller has durably retained the normalized JPEG in its existing image store.
    /// Stable capture ID is also the operation ID; never generate a new one on retry.
    func enqueue(captureID: String, jpeg: Data) async throws -> LiteServiceRecord {
        guard !busy else { throw LiteServiceFailure.busy }; busy=true; defer { busy=false }
        let owner = try await transport.installation(), hash=LiteServiceBytes.hash(jpeg)
        let (w,h)=try LiteServiceBytes.imageSize(jpeg)
        if try await journal.load(captureID) != nil {
            let (_,r)=try await read(captureID)
            guard r.imageSHA256 == hash, r.installation == owner else { throw LiteServiceFailure.conflict }; return r
        }
        let r=LiteServiceRecord(captureID:captureID,operation:captureID,origin:origin.absoluteString,
            installation:owner,imageSHA256:hash,width:w,height:h)
        try r.validate(); try await journal.replace(captureID,expected:nil,with:JSONEncoder().encode(r)); return r
    }
    func stored(_ id: String) async throws -> LiteServiceRecord { try await read(id).1 }
    /// Optional only for a missing row. Corruption is never treated as a new job.
    func storedIfPresent(_ id: String) async throws -> LiteServiceRecord? {
        guard LiteServiceBytes.hex(id,32) else { throw LiteServiceFailure.invalidState }
        guard try await journal.load(id) != nil else { return nil }
        return try await read(id).1
    }

    /// Wire only to an explicit user action. Persist intent before any request;
    /// resume/restart/status alone cannot request another inference.
    func requestResubmission(_ id: String) async throws -> LiteServiceRecord {
        guard !busy else { throw LiteServiceFailure.busy }; busy=true; defer { busy=false }
        var (previous,r)=try await read(id)
        guard r.canResubmit, try await transport.installation() == r.installation else { throw LiteServiceFailure.invalidState }
        // A stale resubmit button cannot create intent for an unbound legacy receipt.
        if r.needsLegacyAccountCheck, transport is any LiteAccountBoundServiceTransport { return r }
        let current = now().timeIntervalSince1970
        if r.retryAt > current {
            if r.retryAt > current + r.maximumRetryDelay {
                r.retryAt = current + r.maximumRetryDelay
                try await save(&r, previous: &previous)
            }
            return r
        }
        if let expected = r.expectedAccount {
            guard let verified = transport as? any LiteAccountBoundServiceTransport else { throw LiteServiceFailure.conflict }
            do {
                guard try await verified.localRecognitionAccount(installation: r.installation) == expected else {
                    throw LiteRecognitionAccountMismatch()
                }
                try await verified.verifyRecognitionAccount(expected, installation: r.installation)
            } catch let wait as LiteServiceBudgetWait {
                // Keep the cancelled receipt. A later explicit tap must authorize resubmission.
                r.serviceBudget = true
                r.retryAt = now().timeIntervalSince1970 + Double(wait.seconds)
                try await save(&r, previous: &previous)
                return r
            }
        }
        r.serviceBudget = nil
        r.resubmitRequested=true;r.next="resubmit";r.note="resubmitting";r.retryAt=0
        try await save(&r,previous:&previous);return r
    }

    private static func isHTMLPage(_ data: Data) -> Bool {
        guard let text = String(data: data, encoding: .utf8) else { return false }
        let page = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return page.hasPrefix("<!doctype html") || page.hasPrefix("<html>") || page.hasPrefix("<html ")
    }

    /// Only an intermediary's response is ambiguous. An application error or malformed
    /// receipt stays on the existing review path, even if its HTTP status is the same.
    private static func isGatewayFailure(_ response: HTTPURLResponse, body: Data) -> Bool {
        guard [404, 502, 504].contains(response.statusCode),
              let text = String(data: body, encoding: .utf8) else { return false }
        let mime = response.mimeType?.lowercased()
        // A bare routing 404 can also come from a JSON intermediary.
        // Keep application errors and any account, operation or receipt fields on the review path.
        if response.statusCode == 404, mime == "application/json" {
            return LiteServiceBytes.isSingleFieldJSON(text, key: "detail", value: "Not Found")
        }
        guard mime == nil || mime == "text/html" || mime == "text/plain" else { return false }
        let message = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if message.isEmpty || message.hasPrefix("<html") || message.hasPrefix("<!doctype html") { return true }
        if mime == "text/plain", message.first?.isLetter == true,
           (try? JSONSerialization.jsonObject(with: body, options: .fragmentsAllowed)) == nil { return true }
        return ["not found", "bad gateway", "gateway timeout"].contains(message)
    }

    func resume(_ id: String, statusOnly: Bool = false, expectedOperation: String? = nil,
                loadJPEG: @Sendable (String) async throws -> Data?) async throws -> LiteServiceRecord {
        guard !busy else { throw LiteServiceFailure.busy }; busy=true; defer { busy=false }
        var (previous,r)=try await read(id)
        if let expectedOperation, r.operation != expectedOperation { throw LiteServiceFailure.conflict }
        guard try await transport.installation() == r.installation else { throw LiteAttestFailure.identityMismatch }
        let checkLegacy = r.needsLegacyAccountCheck && transport is any LiteAccountBoundServiceTransport
        guard !statusOnly || r.next == "status" || checkLegacy else { return r }
        let latestDeadline = now().timeIntervalSince1970 + r.maximumRetryDelay
        if r.retryAt > latestDeadline {
            r.retryAt = latestDeadline
            try await save(&r, previous: &previous)
        }
        guard r.next != "none" || (statusOnly && checkLegacy), r.retryAt <= now().timeIntervalSince1970 else { return r }
        // Recheck old ready/expired receipts without creating intent or sending a JPEG.
        if checkLegacy { r.next = "status" }
        // One explicit resume has a bounded prepare/run or status/prepare/run chain.
        for _ in 0..<((statusOnly || checkLegacy) ? 1 : 3) {
            let action=r.next
            var requestAccount = r.expectedAccount
            if let verified = transport as? any LiteAccountBoundServiceTransport {
                let local: String
                do {
                    local = try await verified.localRecognitionAccount(installation: r.installation)
                } catch {
                    // Preserve a pre-login draft's status-only recovery path. Never
                    // dispatch or read its JPEG without a local session.
                    guard r.next == "prepare", r.expectedAccount == nil else { throw error }
                    r.next = "status"; r.note = "unavailable"; r.retryAt = now().timeIntervalSince1970 + 5
                    try await save(&r, previous: &previous)
                    return r
                }
                guard LiteServiceBytes.hex(local) else { throw LiteServiceFailure.invalidState }
                if let expected = r.expectedAccount, expected != local { throw LiteRecognitionAccountMismatch() }
                requestAccount = local
                if r.expectedAccount == nil && action != "status" { r.dispatchAccountSHA256 = local }
            } else if r.expectedAccount != nil {
                return r
            }
            var request=URLRequest(url:origin.appendingPathComponent("api/v1/lite/service/"+action))
            request.httpMethod="POST"
            if action == "run" {
                guard let jpeg=try await loadJPEG(id), LiteServiceBytes.hash(jpeg) == r.imageSHA256 else {
                    r.note="missingImage"; r.next="none"; try await save(&r,previous:&previous); return r
                }
                let boundary="LiteService-"+UUID().uuidString
                var body=Data()
                for (key,value) in [("anon_id",r.installation),("operation",r.operation)] {
                    body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(key)\"\r\n\r\n\(value)\r\n".utf8))
                }
                body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"image\"; filename=\"capture.jpg\"\r\nContent-Type: image/jpeg\r\n\r\n".utf8))
                body.append(jpeg);body.append(Data("\r\n--\(boundary)--\r\n".utf8))
                request.httpBody=body;request.setValue("multipart/form-data; boundary=\(boundary)",forHTTPHeaderField:"Content-Type")
            } else {
                var body=["anon_id":r.installation,"operation":r.operation]
                if action == "prepare" || action == "recover" || action == "resubmit" { body["image_sha256"]=r.imageSHA256 }
                request.httpBody=try JSONSerialization.data(withJSONObject:body,options:.sortedKeys)
                request.setValue("application/json",forHTTPHeaderField:"Content-Type")
            }
            // Durable uncertainty marker BEFORE any media/security network work.
            r.serviceBudget = nil
            r.lastRequestWasOffline = nil
            r.lastRequestFailedAppVerification = nil
            r.accessDenial = nil
            r.originalAccountUnconfirmed = nil
            r.unverifiedStatusReply = nil
            r.next="status";r.note="checking";try await save(&r,previous:&previous)
            let data: Data, http: HTTPURLResponse, account: String?
            do {
                if let verified = transport as? any LiteAccountBoundServiceTransport {
                    let reply = try await verified.sendRecognition(request, installation: r.installation,
                        expectedAccount: requestAccount, mayBeUnsubmitted: r.mayBeUnsubmitted)
                    guard LiteServiceBytes.hex(reply.accountSHA256),
                          requestAccount == reply.accountSHA256 else { throw LiteServiceFailure.conflict }
                    (data, http, account) = (reply.data, reply.http, reply.accountSHA256)
                } else {
                    guard r.expectedAccount == nil else { throw LiteServiceFailure.conflict }
                    (data, http) = try await transport.send(request, installation: r.installation)
                    account = nil
                }
            }
            catch let wait as LiteRecognitionAdmissionWait {
                r.serviceBudget = true
                r.retryAt = now().timeIntervalSince1970 + Double(wait.seconds)
                r.note = "capacity"
                if action == "prepare", r.requestDigest == nil { r.next = "prepare" }
                try await save(&r, previous: &previous)
                return r
            } catch let wait as LiteAttestClient.RecognitionChallengeWait {
                let current = now().timeIntervalSince1970
                r.serviceBudget = wait.serviceBudget ? true : nil
                r.note = "capacity"
                r.retryAt = min(current + r.maximumRetryDelay, max(current, wait.notBefore.timeIntervalSince1970))
                if action == "prepare", r.requestDigest == nil { r.next = "prepare" }
                try await save(&r, previous: &previous)
                return r
            } catch {
                if error is LiteAppVerificationFailure {
                    r.lastRequestFailedAppVerification = true
                } else if (error as? URLError)?.code == .notConnectedToInternet {
                    r.lastRequestWasOffline = true
                } else if action == "status" {
                    // The account check can fail before the status request reaches the service.
                    r.unverifiedStatusReply = true
                }
                r.note="unavailable";r.retryAt=now().timeIntervalSince1970+5
                try await save(&r,previous:&previous); return r
            }
            if http.url == request.url, http.statusCode == 410 || http.statusCode == 422 {
                r.retryAt = 0
                switch LiteServiceBytes.terminalReply(data, http) {
                case .expired: r.next = "none"; r.note = "expired"
                case .imageRejected: r.next = "none"; r.note = "rejected"
                case .resultTooComplex where ["prepare", "run", "status"].contains(action):
                    r.next = "none"; r.note = "resultTooComplex"
                default:
                    // Preserve the original receipt and operation. Only an explicit
                    // status lookup may follow an ambiguous terminal response.
                    r.next = "status"
                    r.note = "unavailable"
                    r.unverifiedStatusReply = true
                }
                try await save(&r, previous: &previous)
                return r
            }
            guard http.url == request.url, data.count <= 32_768 else {
                r.note="review";r.next="none";try await save(&r,previous:&previous);return r
            }
            // Intermediaries sometimes serve an HTML page with a success code.
            // Keep only an existing account-bound reservation eligible for another read.
            let success = http.statusCode == 200 || http.statusCode == 202
            let statusPage = success && action == "status" && http.mimeType == "text/html"
                && r.accountSHA256 != nil && r.reply?.receipt != nil && r.requestDigest != nil
                && Self.isHTMLPage(data)
            if success && !statusPage {
                do {
                    guard Self.uniqueReceiptFields(data) else { throw LiteServiceFailure.invalidResponse }
                    let reply=try JSONDecoder().decode(LiteServiceReply.self,from:data)
                    try reply.validate(for:r)
                    guard (http.statusCode == 202) == (reply.state == "pending") else { throw LiteServiceFailure.invalidResponse }
                    if action == "prepare", reply.receipt != nil, r.accountSHA256 == nil { r.accountSHA256 = account }
                    if action == "status", r.expectedAccount == nil, reply.receipt != nil {
                        r.dispatchAccountSHA256 = account
                    }
                    if reply.state == "new_operation_required" {
                        guard let auth=reply.recovery, (r.recoveryHistory?.count ?? 0) < 8 else { throw LiteServiceFailure.invalidResponse }
                        let checkpoint=LiteServiceRecoveryCheckpoint(authorization:auth,priorRevision:r.revision,
                            priorNote:r.note,priorDay:r.day,priorNext:r.next,priorRetryAt:r.retryAt,
                            priorRequestDigest:r.requestDigest,priorReply:r.reply)
                        r.recoveryHistory=(r.recoveryHistory ?? [])+[checkpoint]
                        r.version=2;r.operation=auth.successor_operation;r.day=auth.successor_day
                        r.requestDigest=nil;r.reply=nil;r.next="prepare";r.note="recovering";r.retryAt=0
                        r.resubmitRequested=nil
                    } else {
                    r.day=reply.day;r.requestDigest=reply.receipt?.request_digest ?? r.requestDigest;r.reply=reply
                    r.next=reply.retry_action;r.retryAt=reply.state == "pending" ? now().timeIntervalSince1970+5 : 0
                    r.note=reply.state == "completed" ? "confirmed" : reply.state == "pending" ? "pending" : reply.state == "recovery_available" ? "recovering" : "ready"
                    if reply.state == "cancelled" {
                        r.note=reply.cancel_reason == "reservation_expired" ? "reservationExpired" : reply.cancel_reason == "preflight_rejected" ? "rejected" : "cancelled"
                        if r.resubmitRequested == true && reply.cancel_reason == "reservation_expired" {
                            r.next="resubmit";r.note="resubmitting"
                        }
                    }
                    }
                } catch { r.next="none";r.note="review" }
                try await save(&r,previous:&previous)
                if ["prepare","run","recover","resubmit"].contains(r.next) { continue }; return r
            }
            let error=(try? JSONSerialization.jsonObject(with:data)) as? [String:Any]
            if http.statusCode == 404, error?["error"] as? String == "lite_operation_unknown" {
                // An unrelated 404 is never permission to repeat prepare or send a photo.
                // Even a valid negative status requires another explicit tap.
                if action != "status" || !LiteServiceBytes.unsubmitted(data, http)
                    || (r.requestDigest == nil && !r.mayBeUnsubmitted) {
                    r.unverifiedStatusReply = true
                    r.note = "unavailable"
                } else if r.mayBeUnsubmitted {
                    r.next = "prepare"; r.note = "local"
                } else if r.expectedAccount == nil, requestAccount != nil {
                    // The old reservation survives an unconfirmed account.
                    r.originalAccountUnconfirmed = true
                    r.note = "unavailable"
                } else {
                    r.next = "none"; r.note = "review"
                }
                r.retryAt = 0
                try await save(&r, previous: &previous)
                return r
            }
            if statusPage || [401, 403, 429, 503].contains(http.statusCode) || Self.isGatewayFailure(http, body: data) {
                let current = now()
                let budget = LiteServiceBudgetWait(response: http, data: data, now: current)
                let wait = budget.map { Double($0.seconds) } ?? Double(http.value(forHTTPHeaderField: "Retry-After") ?? "") ?? 5
                r.serviceBudget = budget == nil ? nil : true
                r.note=http.statusCode == 429 ? (error?["error"] as? String == "lite_usage_limit" ? "quota":"capacity") : "unavailable"
                r.retryAt = current.timeIntervalSince1970 + min(r.maximumRetryDelay, max(1, wait.isFinite ? wait : 5))
                r.accessDenial = LiteTestAccessDenial.match(http, body: data)
                if LiteAppVerificationFailure.matches(http, body: data) { r.lastRequestFailedAppVerification = true }
                // Keep specific access errors and capacity deadlines. A lost prepare/run
                // response can still recover via the first status check.
                if action == "status", r.note == "unavailable", !r.requiresManualStatusCheck {
                    r.unverifiedStatusReply = true
                }
                r.attemptLimitReached = r.note == "quota" && error?["reason"] as? String == "attempt_quota" ? true : nil
                if r.note == "quota", error?["reason"] as? String == "success_quota",
                   let state = error?["success_quota_state"] as? String {
                    r.successQuotaState = LiteServiceRecord.SuccessQuotaState(rawValue: state)
                } else {
                    r.successQuotaState = nil
                }
                // A rejected initial prepare can be retried with the same id/hash.
                if http.statusCode == 429, action == "prepare", r.requestDigest == nil { r.next="prepare" }
            } else {
                r.next = "none"; r.note = "review"
            }
            try await save(&r,previous:&previous);return r
        }
        return r
    }
}
