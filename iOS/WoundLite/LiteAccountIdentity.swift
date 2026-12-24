import Foundation
import AuthenticationServices

enum LiteAccountFailure: Error, Equatable { case invalid, unavailable, cancelled, conflict, grantRecoveryRequired, ownerReviewRequired, freshSignInRequired }

/// One admission response can apply before Apple sign-in or to a saved confirmation.
struct LiteSignInBudgetNotice {
    enum Action { case signIn, confirm, freshSignIn }
    let seconds: Int
    let action: Action

    func copy(restoring: Bool = false) -> LiteServiceCopy.Message {
        let instruction: String
        switch action {
        case .signIn:
            instruction = restoring ? "再按「恢復購買」開始登入。" : "再試一次登入。"
        case .confirm:
            instruction = restoring ? "再按「恢復購買」以繼續已開始的登入。" : "再繼續已開始的登入。"
        case .freshSignIn:
            instruction = "原 Apple 授權屆時已到期，請重新登入。"
        }
        let wait: LiteServiceCopy.Piece
        if seconds == 1 {
            wait = .init("登入服務忙碌，請等 1 秒。")
        } else if seconds >= 7200 && seconds % 3600 == 0 {
            wait = .init("登入服務忙碌，請等 %@ 小時。", [String(seconds / 3600)])
        } else if seconds >= 120 {
            wait = .init("登入服務忙碌，請等約 %@ 分鐘。", [String((seconds + 59) / 60)])
        } else {
            wait = .init("登入服務忙碌，請等 %@ 秒。", [String(seconds)])
        }
        return LiteServiceCopy.Message(pieces: [wait, .init(instruction)])
    }
}

struct LiteAccountChallenge: Codable, Equatable {
    let v: Int, installation: String, operation: String, nonce: String, state: String
    let created_at: Int, expires_at: Int, audience: String
    var authorization_code_required: Bool? = nil
    func validate() throws {
        guard v == 1, LiteAttestClient.matches(installation,"[A-Za-z0-9_-]{1,128}"),
              LiteServiceBytes.hex(operation,32), LiteServiceBytes.hex(nonce), LiteServiceBytes.hex(state),
              created_at >= 0, expires_at-created_at == 300, audience == "com.woundai.lite" else { throw LiteAccountFailure.invalid }
    }
}

struct LiteAccountSession: Codable, Equatable, Sendable {
    let v: Int, state: String, installation: String, operation: String, account_sha256: String, app_account_token: String
    let expires_at: Int
    var renewal_generation:Int?=nil,renewed_at:Int?=nil,family_expires_at:Int?=nil
    func validate(_ c:LiteAccountChallenge) throws {
        try c.validate()
        guard v == 1, state == "signed_in", installation == c.installation, operation == c.operation,
              LiteServiceBytes.hex(account_sha256), let token=UUID(uuidString:app_account_token),
              token.uuidString.lowercased()==app_account_token, token != UUID(uuidString:"00000000-0000-0000-0000-000000000000"),
              expires_at > c.created_at else { throw LiteAccountFailure.invalid }
        if let generation=renewal_generation,let renewed=renewed_at,let family=family_expires_at {
            guard (0...10000).contains(generation),renewed>=c.created_at,family==c.created_at+30*86400,
                  expires_at<=family,expires_at<=renewed+(generation==0 ? 1200:900),expires_at>renewed else{throw LiteAccountFailure.invalid}
        } else {
            guard renewal_generation==nil,renewed_at==nil,family_expires_at==nil,expires_at<=c.expires_at+900 else{throw LiteAccountFailure.invalid}
        }
    }
}

struct LiteAppleIdentity: Codable, Equatable {
    let identityToken: String, state: String, user: String
    var authorizationCode: String? = nil
    func validate(_ c:LiteAccountChallenge, requireAuthorizationCode:Bool = true) throws {
        guard state==c.state, (1...16000).contains(identityToken.utf8.count),
              (1...255).contains(user.utf8.count) else { throw LiteAccountFailure.invalid }
        if let code=authorizationCode {
            guard (1...4096).contains(code.utf8.count),code.unicodeScalars.allSatisfy({(32...126).contains($0.value)}) else {throw LiteAccountFailure.invalid}
        }
        if requireAuthorizationCode && c.authorization_code_required == true && authorizationCode == nil {throw LiteAccountFailure.invalid}
    }
}

@MainActor protocol LiteAccountIdentityService {
    var origin: URL { get }
    func installation() async throws -> String
    func challenge(operation:String) async throws -> LiteAccountChallenge
    func confirm(_ challenge:LiteAccountChallenge,credential:LiteAppleIdentity) async throws -> LiteAccountSession
    func status(_ challenge:LiteAccountChallenge) async throws -> LiteAccountSession
    func logout(_ challenge:LiteAccountChallenge) async throws
    func renew(_ challenge:LiteAccountChallenge,operation:String,generation:Int) async throws ->LiteAccountSession
}
extension LiteAccountIdentityService {
    func renew(_ challenge:LiteAccountChallenge,operation:String,generation:Int) async throws ->LiteAccountSession {throw LiteAccountFailure.unavailable}
}

@MainActor protocol LiteAppleIdentityProvider {
    func signIn(_ challenge:LiteAccountChallenge) async throws -> LiteAppleIdentity
    func authorized(user:String) async throws -> Bool
}

struct LiteSignedAccountTransport:LiteAuthenticatedTransport {
    let client:LiteAttestClient
    let allowService:@Sendable () async ->Bool
    func installation() async throws ->String {
        guard await allowService(), let owner=try await client.existingInstallation() else { throw LiteAccountFailure.unavailable }
        return owner
    }
    func send(_ request:URLRequest,installation:String) async throws ->(Data,HTTPURLResponse) {
        guard try await self.installation()==installation,
              ["challenge","confirm","status","logout","renew"].map({"/api/v1/lite/account/"+$0}).contains(request.url?.path ?? "") else { throw LiteAccountFailure.invalid }
        return try await client.send(request,installation:installation,requestID:UUID(),allowSending:allowService)
    }
}

enum LiteTestAccessDenial: String, Error, Codable, Sendable {
    case closed = "lite_owner_review_closed"
    case restricted = "lite_internal_owner_required"

    /// Registration and an existing login can survive a change in the permitted test audience.
    /// Only classify either exact two-field response. Leave other 403s to their original handling.
    static func match(_ response: HTTPURLResponse, body: Data) -> Self? {
        guard response.statusCode == 403, body.count <= 2048,
              response.mimeType == nil || response.mimeType == "application/json",
              let text = String(data: body, encoding: .utf8) else { return nil }
        for reason in [Self.closed, Self.restricted] {
            let error = ["\"error\"", ":", "\"\(reason.rawValue)\""]
            let keep = ["\"keep_local\"", ":", "true"]
            for fields in [error + [","] + keep, keep + [","] + error] {
                let scanner = Scanner(string: text)
                scanner.caseSensitive = true
                scanner.charactersToBeSkipped = CharacterSet(charactersIn: " \t\r\n")
                if (["{"] + fields + ["}"]).allSatisfy({ scanner.scanString($0) != nil }), scanner.isAtEnd {
                    return reason
                }
            }
        }
        return nil
    }

    var balanceMessage: String {
        switch self {
        case .closed: return "測試時段已結束。下次開放後可再查看方案與額度。"
        case .restricted: return "個人服務尚未對這部裝置開放。收到開放通知後可再查看方案與額度。"
        }
    }

    var photoMessage: String {
        switch self {
        case .closed: return "測試時段已結束。原照片已保留，可先在手機圈選，或等下次開放再查詢。"
        case .restricted: return "個人服務尚未對這部裝置開放。原照片已保留，可先在手機圈選。"
        }
    }

    var beforePaymentMessage: String {
        switch self {
        case .closed: return "測試時段已結束。這次未開啟 Apple 付款。"
        case .restricted: return "個人服務尚未對這部裝置開放。這次未開啟 Apple 付款。"
        }
    }

    var beforeRestoreMessage: String {
        switch self {
        case .closed: return "測試時段已結束。下次開放後可再恢復購買。"
        case .restricted: return "個人服務尚未對這部裝置開放。收到開放通知後可再恢復購買。"
        }
    }

    var transactionMessage: String {
        switch self {
        case .closed: return "測試時段已結束。請保留原交易，待下次開放再確認，請勿重複購買。"
        case .restricted: return "個人服務尚未對這部裝置開放。請保留原交易，待開放後再確認，請勿重複購買。"
        }
    }

    var message: String {
        switch self {
        case .closed: return "測試時段已結束。請等候下一次開放通知再登入。"
        case .restricted: return "個人服務尚未對這部裝置開放。請等候測試邀請再登入。"
        }
    }
}

@MainActor final class LiteAccountHTTPService:LiteAccountIdentityService {
    let origin:URL, transport:any LiteAuthenticatedTransport
    init(origin:URL,transport:any LiteAuthenticatedTransport) throws {
        guard origin.scheme=="https",origin.host != nil,origin.user==nil,origin.password==nil,
              origin.query==nil,origin.fragment==nil,["","/"].contains(origin.path) else { throw LiteAccountFailure.invalid }
        self.origin=origin;self.transport=transport
    }
    func installation() async throws ->String {try await transport.installation()}
    private func send(_ kind:String,owner:String,body:[String:Any])async throws ->Data {
        guard try await installation()==owner else {throw LiteAccountFailure.conflict}
        var r=URLRequest(url:origin.appendingPathComponent("api/v1/lite/account/"+kind))
        r.httpMethod="POST";r.setValue("application/json",forHTTPHeaderField:"Content-Type");r.httpBody=try JSONSerialization.data(withJSONObject:body,options:[.sortedKeys]);r.timeoutInterval=30
        let(data,response)=try await transport.send(r,installation:owner)
        guard try await installation()==owner,data.count<=20000,
              response.url==r.url else {throw LiteAccountFailure.unavailable}
        if ["challenge", "confirm", "status", "renew"].contains(kind),
           let wait = LiteServiceBudgetWait(response: response, data: data) {
            throw wait
        }
        if ["challenge", "confirm", "renew", "status"].contains(kind), LiteAppVerificationFailure.matches(response, body: data) {
            throw LiteAppVerificationFailure.rejected
        }
        if (kind == "challenge" || kind == "confirm"),
           let denial = LiteTestAccessDenial.match(response, body: data) { throw denial }
        if kind=="confirm",response.statusCode==202 {
            struct Review:Decodable {let error:String,keep_local:Bool,operation:String,explicit_sign_in_required:Bool,retry_saved_code:Bool}
            if let r=try? JSONDecoder().decode(Review.self,from:data),r.error=="lite_owner_review_pending",
               r.keep_local,r.operation==body["operation"] as? String,r.explicit_sign_in_required,!r.retry_saved_code {
                throw LiteAccountFailure.ownerReviewRequired
            }
        }
        if ["confirm","renew"].contains(kind),response.statusCode==409 {
            struct Recovery:Decodable {let error:String,keep_local:Bool,explicit_sign_in_required:Bool,retry_saved_code:Bool}
            if let r=try? JSONDecoder().decode(Recovery.self,from:data),r.error=="lite_apple_grant_recovery_required",
               r.keep_local,r.explicit_sign_in_required,!r.retry_saved_code {throw LiteAccountFailure.grantRecoveryRequired}
        }
        if kind == "confirm", LiteServiceBytes.signInRequired(data, response) {
            throw LiteAccountFailure.freshSignInRequired
        }
        if kind=="renew",response.statusCode==401 {
            struct Expired:Decodable {let error:String,keep_local:Bool}
            if let r=try? JSONDecoder().decode(Expired.self,from:data),r.error=="lite_sign_in_required",r.keep_local {
                throw LiteAccountFailure.grantRecoveryRequired
            }
        }
        guard response.statusCode==200 else {throw LiteAccountFailure.unavailable}
        return data
    }
    func challenge(operation:String)async throws ->LiteAccountChallenge {
        let owner=try await installation()
        let c=try JSONDecoder().decode(LiteAccountChallenge.self,from:await send("challenge",owner:owner,body:["anon_id":owner,"operation":operation]))
        try c.validate();guard c.installation==owner,c.operation==operation else {throw LiteAccountFailure.conflict};return c
    }
    func confirm(_ c:LiteAccountChallenge,credential:LiteAppleIdentity)async throws ->LiteAccountSession {
        try c.validate();try credential.validate(c)
        var body=["anon_id":c.installation,"operation":c.operation,"state":credential.state,"identity_token":credential.identityToken]
        if c.authorization_code_required == true {body["authorization_code"]=credential.authorizationCode}
        let r=try JSONDecoder().decode(LiteAccountSession.self,from:await send("confirm",owner:c.installation,
            body:body))
        try r.validate(c);return r
    }
    func logout(_ c:LiteAccountChallenge)async throws {
        struct Receipt:Decodable {let v:Int,state:String,installation:String,operation:String}
        let r=try JSONDecoder().decode(Receipt.self,from:await send("logout",owner:c.installation,body:["anon_id":c.installation,"operation":c.operation]))
        guard r.v==1,r.state=="signed_out",r.installation==c.installation,r.operation==c.operation else {throw LiteAccountFailure.conflict}
    }
    func renew(_ c:LiteAccountChallenge,operation:String,generation:Int)async throws ->LiteAccountSession {
        try c.validate();guard LiteServiceBytes.hex(operation,32),(0..<10000).contains(generation) else{throw LiteAccountFailure.invalid}
        let r=try JSONDecoder().decode(LiteAccountSession.self,from:await send("renew",owner:c.installation,
            body:["anon_id":c.installation,"operation":c.operation,"renewal_operation":operation,"expected_generation":generation]))
        try r.validate(c);guard r.renewal_generation==generation+1 else{throw LiteAccountFailure.conflict};return r
    }
    func status(_ c:LiteAccountChallenge)async throws ->LiteAccountSession {
        let r=try JSONDecoder().decode(LiteAccountSession.self,from:await send("status",owner:c.installation,body:["anon_id":c.installation]))
        try r.validate(c);return r
    }
}

/// Explicit native provider: no scopes for name/email, no token decoding as identity.
@MainActor final class LiteAppleSignInProvider:NSObject,LiteAppleIdentityProvider,ASAuthorizationControllerDelegate {
    private final class Presentation: NSObject, ASAuthorizationControllerPresentationContextProviding {
        let window: ASPresentationAnchor
        init(_ window: ASPresentationAnchor) { self.window = window }
        func presentationAnchor(for controller: ASAuthorizationController) -> ASPresentationAnchor { window }
    }
    private let resolveWindow: () -> ASPresentationAnchor?
    private var presentation: Presentation?
    private var continuation:CheckedContinuation<LiteAppleIdentity,Error>?
    private var challenge:LiteAccountChallenge?
    private var controller:ASAuthorizationController?
    init(window: @escaping () -> ASPresentationAnchor?) { resolveWindow = window }
    func signIn(_ c:LiteAccountChallenge)async throws ->LiteAppleIdentity {
        try c.validate();guard continuation==nil else {throw LiteAccountFailure.conflict}
        guard let window = resolveWindow(), window.isKeyWindow,
              window.windowScene?.activationState == .foregroundActive else { throw LiteAccountFailure.unavailable }
        return try await withCheckedThrowingContinuation { continuation in
            self.continuation=continuation;self.challenge=c
            let request=ASAuthorizationAppleIDProvider().createRequest()
            request.nonce=c.nonce;request.state=c.state;request.requestedScopes=[]
            let controller=ASAuthorizationController(authorizationRequests:[request])
            let presentation = Presentation(window)
            self.presentation = presentation
            self.controller=controller;controller.delegate=self;controller.presentationContextProvider=presentation;controller.performRequests()
        }
    }
    func authorizationController(controller:ASAuthorizationController,didCompleteWithAuthorization authorization:ASAuthorization) {
        do {
            guard let c=challenge,let apple=authorization.credential as? ASAuthorizationAppleIDCredential,
                  let data=apple.identityToken,let token=String(data:data,encoding:.utf8),let state=apple.state else {throw LiteAccountFailure.invalid}
            var result=LiteAppleIdentity(identityToken:token,state:state,user:apple.user)
            if c.authorization_code_required == true,let code=apple.authorizationCode {result.authorizationCode=String(data:code,encoding:.utf8)}
            try result.validate(c)
            finish(.success(result))
        } catch {finish(.failure(error))}
    }
    func authorizationController(controller:ASAuthorizationController,didCompleteWithError error:Error) {
        finish(.failure((error as? ASAuthorizationError)?.code == .canceled ? LiteAccountFailure.cancelled:error))
    }
    private func finish(_ result:Result<LiteAppleIdentity,Error>) {
        let c=continuation;continuation=nil;challenge=nil;controller=nil;presentation=nil;c?.resume(with:result)
    }
    func authorized(user:String)async throws ->Bool {
        try await withCheckedThrowingContinuation { continuation in
            ASAuthorizationAppleIDProvider().getCredentialState(forUserID:user) { state,error in
                if let error{continuation.resume(throwing:error)}else{continuation.resume(returning:state == .authorized)}
            }
        }
    }
}

struct LiteAccountCheckpoint:Codable,Equatable {
    let version:Int,origin:String,challenge:LiteAccountChallenge
    var phase:String
    var credential:LiteAppleIdentity?=nil,session:LiteAccountSession?=nil
    // A bare "apple" row can also mean an interruption or an account change.
    // Only an explicit cancellation without a prior account restores local tracking.
    var cancelledInitialSignIn: Bool? = nil
    var renewalOperation:String?=nil,renewalGeneration:Int?=nil
    var deletionOperation:String?=nil
    struct ConfirmationWait: Codable, Equatable {
        let receivedAt: Int, seconds: Int
        var until: Int { receivedAt + seconds }
    }
    var confirmationWait: ConfirmationWait? = nil
    func validate()throws {
        try challenge.validate()
        guard version==1,URL(string:origin)?.scheme=="https",["apple","confirm","active","logout","ended","reauthenticate","owner_review","renew","deleting"].contains(phase) else {throw LiteAccountFailure.invalid}
        if let cancelledInitialSignIn {
            guard cancelledInitialSignIn, phase == "apple", credential == nil, session == nil else {
                throw LiteAccountFailure.invalid
            }
        }
        if phase=="deleting" {
            guard let op=deletionOperation,LiteServiceBytes.hex(op,32),session != nil,credential==nil else{throw LiteAccountFailure.invalid}
        } else if deletionOperation != nil {throw LiteAccountFailure.invalid}
        if let credential{try credential.validate(challenge,requireAuthorizationCode:phase=="confirm")}
        if ["reauthenticate","owner_review"].contains(phase) && (credential != nil || session != nil) {throw LiteAccountFailure.invalid}
        if let session{try session.validate(challenge)}
        if let wait = confirmationWait {
            guard ["confirm", "reauthenticate"].contains(phase), (1...86400).contains(wait.seconds),
                  wait.receivedAt >= 0, wait.receivedAt <= Int.max - wait.seconds else { throw LiteAccountFailure.invalid }
        }
        if phase=="confirm" && credential==nil{throw LiteAccountFailure.invalid}
        if ["active","renew"].contains(phase) && (credential==nil || session==nil){throw LiteAccountFailure.invalid}
        if phase=="renew" {
            guard let op=renewalOperation,LiteServiceBytes.hex(op,32),let n=renewalGeneration,
                  (0..<10000).contains(n),session?.renewal_generation==n else{throw LiteAccountFailure.invalid}
        } else if renewalOperation != nil || renewalGeneration != nil {throw LiteAccountFailure.invalid}
    }
}

/// Exported only on an explicit request in the owner-review build. Never encode the checkpoint.
struct LiteOwnerReviewReference: Encodable, Equatable {
    let schema = "lite-owner-reference/1"
    let origin: String
    let installation_sha256: String
    let installation: String?
    let operation: String?
}

/// Candidate only: injection and a protected journal required; not a production tab.
@MainActor final class LiteAccountIdentityStore:ObservableObject,LiteDeletionIdentity {
    static let appVerificationHint = "服務無法驗證這部裝置上的 App。請檢查是否有可用更新，再試一次。"
    static let pendingSignInVerificationHint = "Apple 已回覆登入，服務仍無法驗證這部裝置上的 App。請檢查更新，再核對未完成登入。"
    static let savedOwnerRequest = "手機已保存本人申請。若還沒匯出，請到「服務帳號與刪除」點「匯出本人核對資料」。收到核對完成通知後再登入。"
    @Published private(set) var message="服務帳號登入與研究同意分開處理。"
    private(set) var budgetNotice: LiteSignInBudgetNotice?
    private var challengeWait: (owner: String, until: Int)?
    @Published private(set) var busy=false
    let service:any LiteAccountIdentityService,provider:any LiteAppleIdentityProvider,journal:any LiteServiceJournal
    private var blocked=false
    @Published private(set) var generation=0
    let now:()->Date
    init(service:any LiteAccountIdentityService,provider:any LiteAppleIdentityProvider,journal:any LiteServiceJournal,now:@escaping ()->Date=Date.init){
        self.service=service;self.provider=provider;self.journal=journal;self.now=now
    }
    private func key(_ owner:String)->String{String(LiteServiceBytes.hash(Data((service.origin.absoluteString+"\0"+owner+"\0account").utf8)).prefix(32))}
    private func hasDeletionIntent(_ owner:String)async throws->Bool {
        try await journal.load(LiteAccountDeletionCheckpoint.key(origin:service.origin.absoluteString,owner:owner)) != nil
    }
    /// Snapshot from the local service registration and protected journal. The operator checks live state separately.
    func ownerReviewReference() async throws -> LiteOwnerReviewReference {
        let start = generation
        guard !busy else { throw LiteAccountFailure.conflict }
        let owner = try await service.installation()
        guard LiteServiceBytes.hex(owner, 32) else { throw LiteAccountFailure.invalid }
        let (bytes, record) = try await read(owner)
        guard try await !hasDeletionIntent(owner),
              try await service.installation() == owner, try await journal.load(key(owner)) == bytes,
              try await !hasDeletionIntent(owner), generation == start, !busy, !Task.isCancelled else { throw LiteAccountFailure.conflict }
        let hash = LiteServiceBytes.hash(Data(owner.utf8))
        if record == nil {
            return LiteOwnerReviewReference(origin: service.origin.absoluteString, installation_sha256: hash,
                                           installation: nil, operation: nil)
        }
        guard let record, record.phase == "owner_review" else { throw LiteAccountFailure.unavailable }
        return LiteOwnerReviewReference(origin: record.origin, installation_sha256: hash,
                                       installation: owner, operation: record.challenge.operation)
    }

    func hasTrackingAccount(owner: String) async throws -> Bool {
        let initial = generation
        guard !busy, try await !hasDeletionIntent(owner) else { throw LiteAccountFailure.conflict }
        let (bytes, record) = try await read(owner)
        guard initial == generation else { throw LiteAccountFailure.conflict }
        if record == nil || record?.phase == "ended" { return false }
        if record?.cancelledInitialSignIn == true {
            guard try await service.installation() == owner, try await !hasDeletionIntent(owner),
                  try await journal.load(key(owner)) == bytes, initial == generation, !busy else {
                throw LiteAccountFailure.conflict
            }
            // The normal signed-out path still rejects bound wounds and enforces the local slot.
            return false
        }
        guard !blocked, let record, ["active", "renew"].contains(record.phase) else { throw LiteAccountFailure.unavailable }
        return true
    }
    enum RecognitionAccess { case available, signedOut, checking, unavailable }

    /// A local read can establish expiry or absence. A locked journal or a
    /// deletion in progress does not establish that a fresh login is appropriate.
    func readRecognitionAccess() async -> RecognitionAccess {
        let start = generation
        guard !busy else { return .checking }
        do {
            let owner = try await service.installation()
            let record = try await read(owner).1
            guard try await !hasDeletionIntent(owner), try await service.installation() == owner,
                  start == generation else { return .unavailable }
            guard !busy else { return .checking }
            guard let record else { return .signedOut }
            switch record.phase {
            case "ended", "reauthenticate", "apple": return .signedOut
            case "active", "renew":
                guard !blocked, let session = record.session else { return .unavailable }
                let expires = session.family_expires_at ?? session.expires_at
                return Double(expires) > now().timeIntervalSince1970 ? .available : .signedOut
            default: return .unavailable
            }
        } catch { return .unavailable }
    }

    enum PurchaseAccessRead: Equatable {
        case available(token: String, deadline: Date), checking(token: String, deadline: Date), unavailable
    }

    /// A routine service check may become busy while the journal read is suspended.
    func readPurchaseAccess() async -> PurchaseAccessRead {
        let start = generation
        do {
            let owner = try await service.installation()
            guard let record = try await read(owner).1, ["active", "renew"].contains(record.phase),
                  let session = record.session, try await !hasDeletionIntent(owner),
                  !blocked, generation == start else { return .unavailable }
            let deadline = Date(timeIntervalSince1970: Double(session.family_expires_at ?? session.expires_at))
            guard deadline > now() else { return .unavailable }
            return busy ? .checking(token: session.app_account_token, deadline: deadline)
                        : .available(token: session.app_account_token, deadline: deadline)
        } catch { return .unavailable }
    }

    func localPurchaseAccess() async -> (token: String, deadline: Date)? {
        guard case let .available(token, deadline) = await readPurchaseAccess() else { return nil }
        return (token, deadline)
    }
    func purchaseAccessDeadline() async -> Date? {
        await localPurchaseAccess()?.deadline
    }

    func deletionContext() async throws -> LiteDeletionContext {
        try await activeServiceContext()
    }
    func activeServiceContext() async throws -> LiteDeletionContext {
        let start = generation
        switch await serviceAdmission() {
        case .allowed: break
        case .denied: throw LiteAccountFailure.unavailable
        case .appVerificationRejected: throw LiteAppVerificationFailure.rejected
        }
        let owner=try await service.installation();let(_,r)=try await read(owner)
        guard generation == start, let r,r.phase=="active",let account=r.session?.account_sha256 else{throw LiteAccountFailure.invalid}
        return LiteDeletionContext(origin:service.origin.absoluteString,installation:owner,account:account)
    }

    /// Pin the signed-in account at capture time without an Apple or service request.
    /// Transport authorization is checked again immediately before later dispatch.
    func savedResearchContext() async throws -> LiteDeletionContext {
        try await localServiceContext()
    }

    /// Local identity pin only. Never authorizes a network request.
    func localServiceContext() async throws -> LiteDeletionContext {
        let start = generation
        let owner = try await service.installation()
        guard !blocked, try await !hasDeletionIntent(owner),
              let checkpoint = try await read(owner).1, ["active", "renew"].contains(checkpoint.phase),
              let account = checkpoint.session?.account_sha256, start == generation else {
            throw LiteAccountFailure.unavailable
        }
        return LiteDeletionContext(origin: service.origin.absoluteString, installation: owner, account: account)
    }

    /// Check a known installation while its App Attest signing lane is occupied.
    /// This operation may read the identity journal, but must never request a
    /// device registration, renew a session, or send an account HTTP request.
    func dispatchSession(for owner: String) async -> LiteAccountSession? {
        let start = generation
        do {
            guard !busy, !blocked, try await !hasDeletionIntent(owner),
                  let record = try await read(owner).1, record.phase == "active",
                  let session = record.session, session.installation == owner,
                  session.expires_at > Int(now().timeIntervalSince1970),
                  let credential = record.credential,
                  try await provider.authorized(user: credential.user),
                  try await !hasDeletionIntent(owner), start == generation, !busy, !blocked
            else { return nil }
            return session
        } catch { return nil }
    }
    func suspendForDeletion(_ context:LiteDeletionContext,operation:String)async throws {
        try context.validate();guard context.origin==service.origin.absoluteString,LiteServiceBytes.hex(operation,32),
            try await service.installation()==context.installation else{throw LiteAccountFailure.conflict}
        let(owner,op)=(context.installation,operation)
        guard let intent=try await journal.load(LiteAccountDeletionCheckpoint.key(origin:context.origin,owner:owner)) else{throw LiteAccountFailure.invalid}
        let deletion=try JSONDecoder().decode(LiteAccountDeletionCheckpoint.self,from:intent);try deletion.validate()
        guard deletion.context==context,deletion.operation==op else{throw LiteAccountFailure.conflict}
        generation+=1;blocked=true
        let(old,r)=try await read(owner)
        guard let r,r.session?.account_sha256==context.account else{throw LiteAccountFailure.conflict}
        if r.phase=="deleting" {guard r.deletionOperation==op else{throw LiteAccountFailure.conflict};return}
        guard ["active","renew"].contains(r.phase) else{throw LiteAccountFailure.conflict}
        var next=r;next.phase="deleting";next.deletionOperation=op;next.credential=nil
        next.renewalOperation=nil;next.renewalGeneration=nil
        _=try await save(owner,old,next)
        message="刪帳要求處理中；一般服務已暫停，請至刪帳頁核對原進度。手機紀錄保留。"
    }
    func authenticateDeletion(_ challenge:LiteDeletionChallenge,context:LiteDeletionContext)async throws->String {
        guard !busy else{throw LiteAccountFailure.conflict};busy=true;defer{busy=false}
        try challenge.validate(context,operation:challenge.operation,attempt:challenge.reauth_operation)
        try await suspendForDeletion(context,operation:challenge.operation)
        let started=generation
        let key=LiteAccountDeletionCheckpoint.key(origin:context.origin,owner:context.installation)
        guard let saved=try await journal.load(key) else{throw LiteAccountFailure.conflict}
        let intent=try JSONDecoder().decode(LiteAccountDeletionCheckpoint.self,from:saved);try intent.validate()
        guard intent.context==context,intent.operation==challenge.operation,intent.receipt==nil,
              intent.recovery?.challenge==challenge,challenge.expires_at>Int(now().timeIntervalSince1970) else{throw LiteAccountFailure.conflict}
        let credential=try await provider.signIn(challenge.appleChallenge)
        try credential.validate(challenge.appleChallenge,requireAuthorizationCode:false)
        guard generation==started,try await service.installation()==context.installation,
              try await journal.load(key)==saved else{throw LiteAccountFailure.conflict}
        // Return only the ID token. Never exchange/persist a new authorization
        // code, create a refresh grant, or change the ordinary session state.
        return credential.identityToken
    }
    private func read(_ owner:String)async throws ->(Data?,LiteAccountCheckpoint?) {
        let data=try await journal.load(key(owner));guard let data else{return(nil,nil)}
        let r=try JSONDecoder().decode(LiteAccountCheckpoint.self,from:data);try r.validate()
        guard r.origin==service.origin.absoluteString,r.challenge.installation==owner else{throw LiteAccountFailure.conflict}
        return(data,r)
    }
    private func save(_ owner:String,_ old:Data?,_ record:LiteAccountCheckpoint)async throws ->Data {
        try record.validate();guard try await service.installation()==owner else{throw LiteAccountFailure.conflict}
        let d=try JSONEncoder().encode(record);try await journal.replace(key(owner),expected:old,with:d);return d
    }
    private var timestamp: Int { Int(ceil(now().timeIntervalSince1970)) }

    func presentationMessage(_ source: String, locale: Locale) -> String {
        budgetNotice?.copy().render(matching: source, locale: locale) ?? LiteServiceCopy.text(source, locale: locale)
    }

    private func showBudgetWait(until: Int, challenge: LiteAccountChallenge? = nil) {
        let action: LiteSignInBudgetNotice.Action = challenge.map { until >= $0.expires_at ? .freshSignIn : .confirm } ?? .signIn
        let notice = LiteSignInBudgetNotice(seconds: max(1, until - timestamp), action: action)
        budgetNotice = notice
        message = notice.copy().source
    }

    private func requireFreshSignIn(_ owner: String, _ old: Data, _ record: LiteAccountCheckpoint, restoring: Bool = false,
                                    denial: LiteTestAccessDenial? = nil) async throws {
        let started = generation
        var next = record
        next.phase = "reauthenticate"; next.credential = nil; next.session = nil; next.confirmationWait = nil
        _ = try await save(owner, old, next)
        guard generation == started else { throw LiteAccountFailure.conflict }
        if let denial { message = denial.message; return }
        message = restoring ? "請重新登入原服務帳號，再按「恢復購買」。"
            : "請按重新登入以取得新的 Apple 授權；不會重送舊授權碼。"
    }

    private func resumeConfirmation(_ owner: String, _ old: Data, _ record: LiteAccountCheckpoint, restoring: Bool) async throws {
        guard let credential = record.credential else { throw LiteAccountFailure.invalid }
        let started = generation
        let authorized = try await provider.authorized(user: credential.user)
        guard try await service.installation() == owner, try await journal.load(key(owner)) == old,
              try await !hasDeletionIntent(owner), generation == started else { throw LiteAccountFailure.conflict }
        guard !Task.isCancelled else { return }
        guard authorized, record.challenge.expires_at > Int(now().timeIntervalSince1970) else {
            if record.confirmationWait != nil {
                try await requireFreshSignIn(owner, old, record, restoring: restoring)
            } else {
                message = "請重新登入原服務帳號，再按「恢復購買」。"
            }
            return
        }
        try await confirm(owner, old, record)
    }

    private func confirm(_ owner:String,_ old:Data,_ record:LiteAccountCheckpoint)async throws {
        guard let credential=record.credential,record.phase=="confirm" else{throw LiteAccountFailure.invalid}
        guard record.challenge.expires_at > Int(now().timeIntervalSince1970) else {
            try await requireFreshSignIn(owner, old, record)
            return
        }
        let started=generation
        let session:LiteAccountSession
        do {session=try await service.confirm(record.challenge,credential:credential)}
        catch let wait as LiteServiceBudgetWait {
            guard generation == started, try await service.installation() == owner,
                  try await !hasDeletionIntent(owner), generation == started else { throw LiteAccountFailure.conflict }
            let hold = LiteAccountCheckpoint.ConfirmationWait(receivedAt: timestamp, seconds: wait.seconds)
            var next = record
            if hold.until >= record.challenge.expires_at {
                next.phase = "reauthenticate"; next.credential = nil; next.session = nil
            }
            next.confirmationWait = hold
            _ = try await save(owner, old, next)
            guard generation == started else { throw LiteAccountFailure.conflict }
            showBudgetWait(until: hold.until, challenge: record.challenge)
            return
        }
        catch LiteAppVerificationFailure.rejected {
            guard generation == started, try await !hasDeletionIntent(owner),
                  try await journal.load(key(owner)) == old, generation == started else { throw LiteAccountFailure.conflict }
            message = Self.pendingSignInVerificationHint
            return
        }
        catch let denial as LiteTestAccessDenial {
            // Access may close while the Apple sheet is open. A new login must use a fresh code.
            guard generation == started, try await !hasDeletionIntent(owner),
                  generation == started else { throw LiteAccountFailure.conflict }
            try await requireFreshSignIn(owner, old, record, denial: denial)
            return
        }
        catch LiteAccountFailure.freshSignInRequired {
            // The service definitively rejected this confirmation. A retry must
            // not reuse the same code, including after restarting the App.
            guard generation == started, try await !hasDeletionIntent(owner),
                  generation == started else { throw LiteAccountFailure.conflict }
            try await requireFreshSignIn(owner, old, record)
            message = "請重新登入。若曾在這部裝置使用個人服務，請選原來的 Apple 帳號。"
            return
        }
        catch LiteAccountFailure.ownerReviewRequired {
            guard generation==started,try await !hasDeletionIntent(owner) else{throw LiteAccountFailure.conflict}
            var next=record;next.phase="owner_review";next.credential=nil;next.session=nil;next.confirmationWait=nil
            _=try await save(owner,old,next)
            guard generation==started else{throw LiteAccountFailure.conflict}
            message = LiteNativeBuild.showsOwnerReview ? "本人申請已送出，服務尚未開通。請到「服務帳號與刪除」點「匯出本人核對資料」。收到核對完成通知後再登入。" : "本人帳號核對已送出，服務尚未開通。收到核對完成通知後再按登入；原紀錄保留，本次不會購買或使用辨識額度。"
            return
        }
        catch LiteAccountFailure.grantRecoveryRequired {
            guard generation==started else{throw LiteAccountFailure.conflict}
            var next=record;next.phase="reauthenticate";next.credential=nil;next.session=nil;next.confirmationWait=nil
            _=try await save(owner,old,next)
            guard generation==started else{throw LiteAccountFailure.conflict}
            message="Apple 登入回覆無法確認，請按重新登入。不會重送舊授權碼；原紀錄與額度保留。"
            return
        }
        try session.validate(record.challenge)
        guard generation==started,try await !hasDeletionIntent(owner) else{throw LiteAccountFailure.conflict}
        guard session.expires_at>Int(now().timeIntervalSince1970) else{throw LiteAccountFailure.invalid}
        var next=record;next.phase="active";next.session=session;next.confirmationWait=nil
        next.credential?.authorizationCode=nil // Single-use code is no longer needed after acknowledgment.
        _=try await save(owner,old,next) // logout racing with the response makes CAS fail
        guard generation==started else{throw LiteAccountFailure.conflict};blocked=false
        message="服務帳號已確認；原紀錄、研究同意及今日已用次數不變。"
    }
    // Requesting a challenge supersedes the old application on the server,
    // even if Apple authentication is subsequently cancelled. Confirm first.
    struct PendingReview: Equatable {
        let generation: Int
        fileprivate let installation: String
        fileprivate let operation: String
    }

    // A lookup invalidated by logout must not be interpreted as "no pending request".
    func resolveOwnerSignInTap(at tap: Int, reply: (PendingReview?) -> Void) async {
        guard LiteNativeBuild.showsOwnerReview, !busy, generation == tap, !Task.isCancelled else { return }
        let request = await pendingReviewForSignIn()
        guard !busy, generation == tap, !Task.isCancelled else { return }
        reply(request)
    }

    func pendingReviewForSignIn() async -> PendingReview? {
        guard LiteNativeBuild.showsOwnerReview, !busy else { return nil }
        let start = generation
        guard let owner = try? await service.installation(),
              let record = try? await read(owner).1, record.phase == "owner_review",
              (try? await hasDeletionIntent(owner)) == false, start == generation,
              !busy, !Task.isCancelled else { return nil }
        return PendingReview(generation: start, installation: owner, operation: record.challenge.operation)
    }

    func signIn(resumeConfirmationForRestore: Bool = false, replacing pending: PendingReview? = nil) async {
        guard !busy, !Task.isCancelled else { return }
        if let pending, pending.generation != generation { return }
        busy=true;defer{busy=false}
        generation+=1;let started=generation;blocked=true
        do {
            let owner=try await service.installation();let(old,previous)=try await read(owner)
            guard try await !hasDeletionIntent(owner),previous?.phase != "deleting" else{message="刪帳要求處理中；請核對原刪帳進度，不能重新開啟登入。";return}
            guard generation==started else{throw LiteAccountFailure.conflict}
            if let pending {
                guard LiteNativeBuild.showsOwnerReview, pending.generation == started - 1,
                      pending.installation == owner, previous?.phase == "owner_review",
                      previous?.challenge.operation == pending.operation else {
                    throw LiteAccountFailure.conflict
                }
            } else if LiteNativeBuild.showsOwnerReview && previous?.phase == "owner_review" {
                budgetNotice = nil
                message = "本人申請仍待核對。收到通知後，請到「服務帳號與刪除」使用 Apple 登入。"
                return
            }
            if let wait = challengeWait, wait.owner == owner, previous?.phase != "confirm", wait.until > Int(now().timeIntervalSince1970) {
                showBudgetWait(until: wait.until)
                return
            }
            challengeWait = nil
            budgetNotice = nil
            if let previous, ["confirm", "reauthenticate"].contains(previous.phase), let until = previous.confirmationWait?.until,
               until > Int(now().timeIntervalSince1970) {
                showBudgetWait(until: until, challenge: previous.challenge)
                return
            }
            if resumeConfirmationForRestore || previous?.confirmationWait != nil,
               let old, let previous, previous.phase == "confirm",
               previous.challenge.expires_at > Int(now().timeIntervalSince1970) {
                try await resumeConfirmation(owner, old, previous, restoring: resumeConfirmationForRestore)
                return
            }
            guard (previous?.phase != "confirm" || (previous?.challenge.expires_at ?? 0)<=Int(now().timeIntervalSince1970)),previous?.phase != "logout",previous?.phase != "renew" else{message="上次登入或登出尚未確認，請先按重試；不用重新購買。";return}
            let c: LiteAccountChallenge
            do {
                c = try await service.challenge(operation: UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased())
            } catch let wait as LiteServiceBudgetWait {
                guard generation == started, try await service.installation() == owner,
                      try await journal.load(key(owner)) == old, try await !hasDeletionIntent(owner), generation == started else { return }
                let until = timestamp + wait.seconds
                challengeWait = (owner, until)
                showBudgetWait(until: until)
                return
            } catch let denial as LiteTestAccessDenial {
                if generation == started { message = denial.message }
                return
            } catch LiteAppVerificationFailure.rejected {
                if generation == started { message = Self.appVerificationHint }
                return
            } catch where (error as? LiteAccountFailure) == .unavailable || error is URLError {
                message = "目前無法連上訂閱服務。請稍後再試。"
                return
            }
            try c.validate()
            guard generation==started else{try? await service.logout(c);throw LiteAccountFailure.conflict}
            guard c.installation==owner,c.created_at<=Int(now().timeIntervalSince1970),c.expires_at>Int(now().timeIntervalSince1970) else{throw LiteAccountFailure.invalid}
            var r=LiteAccountCheckpoint(version:1,origin:service.origin.absoluteString,challenge:c,phase:"apple")
            var saved=try await save(owner,old,r) // persist before displaying Apple authorization
            guard generation==started else{throw LiteAccountFailure.conflict}
            var credential: LiteAppleIdentity
            do {
                credential = try await provider.signIn(c)
            } catch LiteAccountFailure.cancelled {
                if previous == nil || previous?.cancelledInitialSignIn == true {
                    guard generation == started, try await !hasDeletionIntent(owner), generation == started else {
                        throw LiteAccountFailure.conflict
                    }
                    r.cancelledInitialSignIn = true
                    _ = try await save(owner, saved, r)
                }
                throw LiteAccountFailure.cancelled
            }
            try credential.validate(c)
            if c.authorization_code_required != true {credential.authorizationCode=nil}
            guard generation==started else{throw LiteAccountFailure.conflict}
            r.credential=credential;r.phase="confirm";saved=try await save(owner,saved,r)
            try await confirm(owner,saved,r)
        } catch {
            guard generation == started else { return }
            message=(error as? LiteAccountFailure) == .cancelled ? "已取消登入；原紀錄與研究同意不變。":"登入尚未確認，請保留原紀錄並重試；未移轉帳號或增加額度。"
        }
    }
    func retry()async {
        guard !busy else{return};busy=true;defer{busy=false}
        let started = generation
        do {
            let owner=try await service.installation();let(old,r)=try await read(owner)
            let deletionPending = try await hasDeletionIntent(owner)
            guard generation == started else { return }
            guard !deletionPending, r?.phase != "deleting" else{message="請至刪帳頁核對原進度；不會重送登入或續期。";return}
            if r == nil || r?.phase == "ended" {
                guard try await service.installation() == owner,
                      try await journal.load(key(owner)) == old else { throw LiteAccountFailure.conflict }
                let closing = try await hasDeletionIntent(owner)
                guard generation == started else { return }
                message = closing ? "請至刪帳頁核對原進度；不會重送登入或續期。" : "目前沒有待確認的登入。若要登入，請點選「使用 Apple 登入」。"
                return
            }
            guard let old,let r else { throw LiteAccountFailure.invalid }
            if let until = r.confirmationWait?.until, until > Int(now().timeIntervalSince1970) {
                showBudgetWait(until: until, challenge: r.challenge)
                return
            }
            if r.phase == "confirm" {
                if r.confirmationWait != nil { try await resumeConfirmation(owner, old, r, restoring: false) }
                else { try await confirm(owner, old, r) }
            }
            else if r.phase=="logout"{try await finishLogout(owner,old,r)}
            else if r.phase=="renew"{try await renew(owner,old,r)}
            else if r.phase=="reauthenticate"{message="請按重新登入以取得新的 Apple 授權；不會重送舊授權碼。"}
            else if r.phase=="owner_review"{message="本人帳號仍待核對。收到核對完成通知後再按登入；不會重送舊授權碼。"}
            else{message="目前沒有待確認的登入操作。"}
        } catch {
            guard generation == started else { return }
            message = error is LiteAppVerificationFailure ? Self.appVerificationHint : "帳號核對尚未完成，請稍後重試；本機紀錄仍保留。"
        }
    }
    private func finishLogout(_ owner:String,_ old:Data,_ r:LiteAccountCheckpoint)async throws {
        try await service.logout(r.challenge);var ended=r;ended.phase="ended";ended.credential=nil;ended.session=nil
        _=try await save(owner,old,ended);message="已登出服務帳號；未刪除紀錄，也未撤回研究資料。"
    }
    func signOut()async {
        generation+=1;blocked=true
        do {
            let owner=try await service.installation();let(old,r)=try await read(owner)
            guard try await !hasDeletionIntent(owner),r?.phase != "deleting" else{message="刪帳要求處理中；請核對原刪帳進度。";return}
            guard let r else{return};var next=r;next.phase="logout";next.confirmationWait=nil;next.renewalOperation=nil;next.renewalGeneration=nil
            next.cancelledInitialSignIn = nil
            let saved:Data
            do {saved=try await save(owner,old,next)} // local service closes before network
            catch {
                // Even when local storage fails, attempt server revocation. On
                // restart status must still be confirmed before service use.
                try? await service.logout(r.challenge)
                throw error
            }
            try await finishLogout(owner,saved,next)
        } catch {message="本次服務連線已暫停；登出尚未完成，請按重試。原紀錄保留。"}
    }
    private func renew(_ owner:String,_ old:Data,_ record:LiteAccountCheckpoint)async throws {
        guard record.phase=="renew",let operation=record.renewalOperation,let n=record.renewalGeneration,
              let previous=record.session else{throw LiteAccountFailure.invalid}
        let started=generation
        let session:LiteAccountSession
        do{session=try await service.renew(record.challenge,operation:operation,generation:n)}
        catch LiteAppVerificationFailure.rejected {
            guard try await service.installation() == owner, try await journal.load(key(owner)) == old,
                  try await !hasDeletionIntent(owner), generation == started else { throw LiteAccountFailure.conflict }
            throw LiteAppVerificationFailure.rejected
        }
        catch LiteAccountFailure.grantRecoveryRequired {
            guard generation==started else{throw LiteAccountFailure.conflict}
            var next=record;next.phase="reauthenticate";next.credential=nil;next.session=nil;next.confirmationWait=nil
            next.renewalOperation=nil;next.renewalGeneration=nil
            _=try await save(owner,old,next)
            guard generation==started else{throw LiteAccountFailure.conflict}
            message="Apple 授權需要重新確認，請按重新登入。原紀錄與已用次數保留。"
            throw LiteAccountFailure.grantRecoveryRequired
        }
        try session.validate(record.challenge)
        guard generation==started,try await !hasDeletionIntent(owner),session.renewal_generation==n+1,
              (session.renewed_at ?? Int.max)<=Int(now().timeIntervalSince1970),
              session.account_sha256==previous.account_sha256,session.app_account_token==previous.app_account_token,
              session.family_expires_at==previous.family_expires_at else{throw LiteAccountFailure.conflict}
        var next=record;next.phase="active";next.session=session;next.renewalOperation=nil;next.renewalGeneration=nil
        _=try await save(owner,old,next)
        guard generation==started else{throw LiteAccountFailure.conflict}
        message="服務連線已更新；原紀錄、研究同意與今日已用次數不變。"
    }
    enum ServiceAdmission { case allowed, denied, appVerificationRejected }

    func canUseService() async -> Bool {
        await serviceAdmission() == .allowed
    }

    func serviceAdmission() async -> ServiceAdmission {
        (try? await admissionReportingBudget()) ?? .denied
    }

    func admissionReportingBudget() async throws -> ServiceAdmission {
        guard !blocked,!busy else{return .denied}
        busy=true;defer{busy=false};let started=generation
        do {
            let owner=try await service.installation();var(old,r)=try await read(owner)
            guard try await !hasDeletionIntent(owner) else{return .denied}
            guard let record=r,["active","renew"].contains(record.phase),let credential=record.credential else{return .denied}
            guard try await provider.authorized(user:credential.user) else{await signOut();return .denied}
            guard !blocked,generation==started else{return .denied}
            if record.phase=="renew",let saved=old {try await renew(owner,saved,record);(old,r)=try await read(owner)}
            guard var current=r,current.phase=="active",let session=current.session else{return .denied}
            let time=Int(now().timeIntervalSince1970)
            if let n=session.renewal_generation,time>=session.expires_at-60,time<(session.family_expires_at ?? 0),let saved=old {
                current.phase="renew";current.renewalGeneration=n
                current.renewalOperation=UUID().uuidString.replacingOccurrences(of:"-",with:"").lowercased()
                let pending=try await save(owner,saved,current) // persist before dispatch; retries reuse this operation
                guard !blocked,generation==started else{return .denied}
                try await renew(owner,pending,current);(old,r)=try await read(owner)
            }
            guard let final=r,final.phase=="active",let confirmed=final.session,
                  confirmed.expires_at>Int(now().timeIntervalSince1970) else{return .denied}
            let admission: ServiceAdmission
            do {
                guard try await service.status(final.challenge) == confirmed else { return .denied }
                admission = .allowed
            } catch LiteAppVerificationFailure.rejected {
                admission = .appVerificationRejected
            }
            let saved=try await journal.load(key(owner));let currentOwner=try await service.installation()
            let deletionPending=try await hasDeletionIntent(owner)
            guard !blocked, generation == started, currentOwner == owner, saved == old, !deletionPending else { return .denied }
            return admission
        } catch LiteAppVerificationFailure.rejected {
            return !blocked && generation == started ? .appVerificationRejected : .denied
        } catch let wait as LiteServiceBudgetWait {
            guard !blocked, generation == started else { return .denied }
            throw wait
        } catch {return .denied}
    }
}
