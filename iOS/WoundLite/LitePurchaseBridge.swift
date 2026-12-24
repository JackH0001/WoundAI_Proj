import Foundation

enum LitePurchaseFailure: Error, Equatable { case invalid, accountMismatch, accountChanged, unavailable, journalConflict, offerChanged, contextExpired, contextServiceUnavailable, associationServiceUnavailable, purchaseDistributionUnavailable, captureUnavailable }

/// Only the reviewed one-month product is offered. Storefront belongs to the
/// quote, even where two storefronts use the same currency and display price.
struct LiteMonthlyOffer: Equatable {
    static let productID = "com.woundai.lite.plus.monthly"
    let name: String
    let displayPrice: String
    let price: Decimal
    let currency: String
    let storefront: String
}

struct LitePurchaseContext: Codable, Equatable, Sendable {
    let v: Int, operation: String, installation: String, account_sha256: String
    let app_account_token: String, registration_sha256: String, scope_sha256: String
    let product_id: String, environment: String
    let created_at: Int, expires_at: Int
    func isCurrent(at date: Date) -> Bool {
        let time = Int(date.timeIntervalSince1970)
        return created_at <= time && time < expires_at
    }

    func validate() throws {
        guard v == 1, LiteServiceBytes.hex(operation,32),
              LiteAttestClient.matches(installation,"[A-Za-z0-9_-]{1,128}"),
              [account_sha256,registration_sha256,scope_sha256].allSatisfy({LiteServiceBytes.hex($0)}),
              let token = UUID(uuidString:app_account_token), token.uuidString.lowercased() == app_account_token,
              token != UUID(uuidString:"00000000-0000-0000-0000-000000000000"),
              product_id == LiteMonthlyOffer.productID, ["Sandbox","Production","Xcode"].contains(environment),
              created_at >= 0, expires_at > created_at, expires_at-created_at == 900 else { throw LitePurchaseFailure.invalid }
    }
}

struct LitePurchaseEvent: Codable, Equatable, Sendable {
    let transaction: String, original: String, token: String, product: String, environment: String, signed: String
    func sameTransaction(as other:Self) -> Bool {
        transaction == other.transaction && original == other.original && token == other.token && product == other.product && environment == other.environment
    }
    func validate(_ context: LitePurchaseContext) throws {
        try context.validate()
        guard LiteAttestClient.matches(transaction,"[0-9]{1,32}"), LiteAttestClient.matches(original,"[0-9]{1,32}"),
              token == context.app_account_token, product == context.product_id, environment == context.environment,
              (1...12000).contains(signed.utf8.count) else { throw LitePurchaseFailure.accountMismatch }
    }
}

struct LitePurchaseAcknowledgment: Codable, Equatable, Sendable {
    let v: Int, state: String, account_sha256: String, app_account_token: String
    let transaction_id: String, original_transaction_id: String, product_id: String, environment: String, association_sha256: String
    func validate(_ context: LitePurchaseContext, _ event: LitePurchaseEvent) throws {
        try event.validate(context)
        guard v == 1, state == "associated", account_sha256 == context.account_sha256,
              app_account_token == context.app_account_token, transaction_id == event.transaction,
              original_transaction_id == event.original, product_id == event.product, environment == event.environment,
              LiteServiceBytes.hex(association_sha256) else { throw LitePurchaseFailure.accountMismatch }
    }
}

@MainActor protocol LitePurchaseService {
    var origin: URL { get }
    func installation() async throws -> String
    func context(operation: String, existingOnly: Bool) async throws -> LitePurchaseContext
    func confirm(_ context: LitePurchaseContext, event: LitePurchaseEvent) async throws -> LitePurchaseAcknowledgment
}

struct LiteSignedPurchaseTransport: LiteAuthenticatedTransport {
    let client: LiteAttestClient
    let allowService: @Sendable () async -> Bool
    func installation() async throws -> String {
        guard await allowService(), let owner = try await client.existingInstallation() else { throw LitePurchaseFailure.unavailable }
        return owner
    }
    func send(_ request: URLRequest, installation: String) async throws -> (Data,HTTPURLResponse) {
        guard try await self.installation() == installation,
              ["/api/v1/lite/purchase/context","/api/v1/lite/purchase/confirm"].contains(request.url?.path ?? "") else {
            throw LitePurchaseFailure.accountMismatch
        }
        return try await client.send(request,installation:installation,requestID:UUID(),allowSending:allowService)
    }
}

/// Explicit factory only. No startup routes, anonymous enrollment or credential discovery.
@MainActor final class LitePurchaseHTTPService: LitePurchaseService {
    let origin: URL
    let environment: String
    let transport: any LiteAuthenticatedTransport
    init(origin: URL, environment: String, transport: any LiteAuthenticatedTransport) throws {
        guard origin.scheme == "https", origin.host != nil, origin.user == nil, origin.password == nil,
              origin.query == nil, origin.fragment == nil, ["","/"].contains(origin.path),
              ["Sandbox","Production"].contains(environment) else { throw LitePurchaseFailure.invalid }
        self.origin=origin; self.environment=environment; self.transport=transport
    }
    func installation() async throws -> String { try await transport.installation() }
    private struct ServiceOutage: Decodable {
        let error: String
        let keep_local: Bool
    }
    private func send<T: Decodable>(_ path: String, body: [String:String], owner: String, as type:T.Type) async throws -> T {
        guard try await installation() == owner else { throw LitePurchaseFailure.accountMismatch }
        var request = URLRequest(url:origin.appendingPathComponent("api/v1/lite/purchase/"+path))
        request.httpMethod="POST";request.setValue("application/json",forHTTPHeaderField:"Content-Type")
        request.httpBody=try JSONEncoder().encode(body);request.timeoutInterval=30
        let data: Data, response: HTTPURLResponse
        do {
            (data,response) = try await transport.send(request,installation:owner)
        } catch let error as URLError where path == "confirm" && error.failingURL == request.url &&
            [.timedOut, .networkConnectionLost, .notConnectedToInternet].contains(error.code) {
            throw LitePurchaseFailure.associationServiceUnavailable
        }
        guard try await installation() == owner, data.count <= 20000,
              response.url?.scheme == origin.scheme, response.url?.host == origin.host,
              response.url?.port == origin.port, response.url?.path == request.url?.path,
              response.url?.query == nil, response.url?.fragment == nil, response.url?.user == nil,
              response.url?.password == nil else { throw LitePurchaseFailure.unavailable }
        if LiteAppVerificationFailure.matches(response, body: data) { throw LiteAppVerificationFailure.rejected }
        if response.url == request.url, let denial = LiteTestAccessDenial.match(response, body: data) { throw denial }
        if let wait = LiteServiceBudgetWait(response: response, data: data) { throw wait }
        if response.statusCode == 503, response.mimeType == "application/json",
           let problem = try? JSONDecoder().decode(ServiceOutage.self, from: data),
           problem.error == "lite_purchase_unconfirmed", problem.keep_local {
            if path == "confirm" { throw LitePurchaseFailure.associationServiceUnavailable }
            if path == "context", body["mode"] == nil { throw LitePurchaseFailure.contextServiceUnavailable }
        }
        guard response.statusCode == 200 else { throw LitePurchaseFailure.unavailable }
        return try JSONDecoder().decode(type,from:data)
    }
    func context(operation: String, existingOnly: Bool = false) async throws -> LitePurchaseContext {
        let owner=try await installation()
        var body = ["anon_id": owner, "operation": operation]
        if existingOnly { body["mode"] = "existing" }
        let c=try await send("context",body:body,owner:owner,as:LitePurchaseContext.self)
        try c.validate()
        guard c.installation == owner, c.operation == operation, c.environment == environment else { throw LitePurchaseFailure.accountMismatch }
        return c
    }
    func confirm(_ context: LitePurchaseContext,event: LitePurchaseEvent) async throws -> LitePurchaseAcknowledgment {
        try event.validate(context)
        guard context.environment == environment, try await installation() == context.installation else { throw LitePurchaseFailure.accountMismatch }
        let r=try await send("confirm",body:["anon_id":context.installation,"operation":context.operation,
            "signed_transaction":event.signed],owner:context.installation,as:LitePurchaseAcknowledgment.self)
        try r.validate(context,event);return r
    }
}

struct LitePurchaseCheckpoint: Codable, Equatable {
    let version: Int, origin: String, context: LitePurchaseContext
    var event: LitePurchaseEvent?, acknowledgment: LitePurchaseAcknowledgment?
    var finished = false
    // A per-account lookup record points to the original transaction journal.
    var retryTransaction: String?
    func validate() throws {
        try context.validate()
        guard version == 1, URL(string:origin)?.scheme == "https" else { throw LitePurchaseFailure.invalid }
        if let retryTransaction {
            guard event == nil, acknowledgment == nil, !finished,
                  LiteAttestClient.matches(retryTransaction, "[0-9]{1,32}") else { throw LitePurchaseFailure.invalid }
        }
        if let event { try event.validate(context) }
        if let acknowledgment {
            guard let event else { throw LitePurchaseFailure.invalid }
            try acknowledgment.validate(context,event)
        }
        if finished && acknowledgment == nil { throw LitePurchaseFailure.invalid }
    }
}

enum LitePurchaseOutcome { case completed(LitePurchaseEvent), pending, cancelled }
enum LitePurchaseUpdate: Sendable { case event(LitePurchaseEvent), revoked(LitePurchaseEvent), invalid }

@MainActor protocol LitePurchaseProvider {
    var supportsNewSubscriptions: Bool { get }
    func monthlyOffer() async throws -> LiteMonthlyOffer
    func purchase(offer: LiteMonthlyOffer, token: UUID, checkAccount: @MainActor () throws -> Void) async throws -> LitePurchaseOutcome
    func knownPurchases() async throws -> [LitePurchaseEvent]
    func restore() async throws -> [LitePurchaseEvent]
    func unfinished() async throws -> [LitePurchaseEvent]
    func updates() -> AsyncStream<LitePurchaseUpdate>
    func finish(_ event: LitePurchaseEvent) async throws
    func finishedEntitlementDeadline(for event: LitePurchaseEvent) -> Date?
    func unfinishedEntitlementDeadline(for event: LitePurchaseEvent) -> Date?
}

extension LitePurchaseProvider {
    // Purely synthetic providers have no camera. StoreKit checks the device itself.
    var supportsNewSubscriptions: Bool { true }
    func finishedEntitlementDeadline(for event: LitePurchaseEvent) -> Date? { nil }
    func unfinishedEntitlementDeadline(for event: LitePurchaseEvent) -> Date? { nil }
}

/// Server acknowledgment is persisted before StoreKit finish. No local paid flag.
@MainActor final class LiteNativePurchaseStore: ObservableObject {
    nonisolated static let restoreOnlyMessage = "這部裝置沒有可用的後置 LiDAR 相機，無法拍攝新紀錄或開始新訂閱。您仍可恢復或管理既有訂閱。"
    nonisolated static let restoreInstructions = "請使用原服務帳號和購買時的 Apple 帳號恢復訂閱。管理或取消續訂可直接前往 Apple。"
    var supportsNewSubscriptions: Bool { provider.supportsNewSubscriptions }
    static let appUpdateMessage = "服務無法驗證這部裝置的 App。請檢查是否有更新，再回到 Plus 方案繼續。"
    private static let transactionUpdateMessage = "服務無法驗證這部裝置的 App，訂閱關聯仍待確認。請檢查是否有更新，再用原服務帳號按「恢復購買」。"
    private enum Feedback {
        case general(String)
        case account(LiteNativeSession.PurchaseAccount, String)
        case wait(LiteNativeSession.PurchaseAccount?, BudgetHold)
        case restoreSignInAgain
    }
    /// One scoped retry deadline. It carries no entitlement, purchase acknowledgment or grant.
    private struct BudgetHold: Codable {
        enum Action: String, Codable { case buy, restore, unfinished }
        let action: Action
        let received: Date
        let seconds: Int
        var deadline: Date { received.addingTimeInterval(Double(seconds)) }

        func text(at date: Date, locale: Locale) -> String {
            let left = Int(ceil(max(0, min(deadline.timeIntervalSince(date), Double(seconds)))))
            var parts: [LiteServiceCopy.Piece] = []
            if left == 1 {
                parts.append(.init("訂閱服務忙碌，請等 1 秒。"))
            } else if left >= 7_200 && left % 3_600 == 0 {
                parts.append(.init("訂閱服務忙碌，請等 %@ 小時。", [String(left / 3_600)]))
            } else if left >= 120 {
                parts.append(.init("訂閱服務忙碌，請等約 %@ 分鐘。", [String((left + 59) / 60)]))
            } else if left > 0 {
                parts.append(.init("訂閱服務忙碌，請等 %@ 秒。", [String(left)]))
            }
            switch action {
            case .buy: parts.append(.init("再按「訂閱」確認月費。"))
            case .restore: parts.append(.init("再用原服務帳號按「恢復購買」。"))
            case .unfinished: parts.append(.init("再按「核對未完成購買」接續原交易。"))
            }
            return LiteServiceCopy.Message(pieces: parts).render(locale: locale)
        }
    }
    @Published private var feedback = Feedback.general("")
    private(set) var message: String {
        get {
            switch feedback {
            case .general(let text), .account(_, let text): return text
            case .wait(_, let hold): return hold.text(at: now(), locale: Locale(identifier: "zh-Hant"))
            case .restoreSignInAgain: return "請重新登入原服務帳號，再按「恢復購買」。"
            }
        }
        set { feedback = .general(newValue) }
    }
    func message(for account: LiteNativeSession.PurchaseAccount) -> String? {
        if case .account(let owner, _) = feedback, owner != account { return nil }
        if case .wait(let owner?, _) = feedback, owner != account { return nil }
        return message.isEmpty ? nil : message
    }
    func presentedMessage(for account: LiteNativeSession.PurchaseAccount, at date: Date, locale: Locale) -> String? {
        guard let source = message(for: account) else { return nil }
        if case .wait(_, let hold) = feedback { return hold.text(at: date, locale: locale) }
        return LiteServiceCopy.text(source, locale: locale)
    }
    func budgetDeadline(for account: LiteNativeSession.PurchaseAccount) -> Date? {
        guard case .wait(let owner, let hold) = feedback, owner == nil || owner == account,
              hold.deadline > now() else { return nil }
        return hold.deadline
    }
    var restoreSignInHint: String? {
        if case .restoreSignInAgain = feedback { return message }
        return nil
    }
    func clearRestoreSignInHint() {
        if case .restoreSignInAgain = feedback { message = "" }
    }
    enum Activity {
        case purchasing, restoring, recheckingEntitlements, checkingTransactions, observingTransactions

        var progress: String {
            switch self {
            case .purchasing: return "正在處理訂閱…"
            case .restoring: return "正在恢復既有訂閱…"
            case .recheckingEntitlements: return "已與 Apple 同步，正在再次查看訂閱權益…"
            case .checkingTransactions: return "正在查詢未完成的交易…"
            case .observingTransactions: return "正在查看既有訂閱，完成後即可操作。"
            }
        }
    }

    @Published private(set) var activity: Activity?
    var busy: Bool { activity != nil }
    @Published private(set) var offer: LiteMonthlyOffer?
    @Published private(set) var loadingOffer = false
    @Published private(set) var confirmedUpdates = 0
    enum PurchaseReview: Equatable {
        case activeSubscription, unfinishedTransaction
        var title: String {
            switch self {
            case .activeSubscription: return "Apple 訂閱有效，待服務確認"
            case .unfinishedTransaction: return "交易待核對"
            }
        }
    }
    private struct PendingAssociation {
        let review: PurchaseReview
        let account: LiteNativeSession.PurchaseAccount
        let transaction: String
        let original: String
        let deadline: Date
    }
    @Published private var pendingAssociation: PendingAssociation? { didSet { associationRevision += 1 } }
    private var associationRevision = 0
    // Reject an older entitlement lookup after a verified revocation arrives.
    private var revocationRevision = 0
    func purchaseReview(for account: LiteNativeSession.PurchaseAccount, at date: Date) -> PurchaseReview? {
        guard let pendingAssociation, pendingAssociation.account == account,
              accountGeneration() == account.generation, date < pendingAssociation.deadline else { return nil }
        return pendingAssociation.review
    }
    func awaitsAssociation(for account: LiteNativeSession.PurchaseAccount, at date: Date) -> Bool {
        purchaseReview(for: account, at: date) == .activeSubscription
    }
    private func review(_ event: LitePurchaseEvent, for account: LiteNativeSession.PurchaseAccount) -> PendingAssociation? {
        guard event.token == account.token else { return nil }
        let kind: PurchaseReview, deadline: Date
        if let active = provider.finishedEntitlementDeadline(for: event) {
            kind = .activeSubscription
            deadline = active
        } else if let pending = provider.unfinishedEntitlementDeadline(for: event) {
            kind = .unfinishedTransaction
            deadline = pending
        } else { return nil }
        guard now() < deadline else { return nil }
        return PendingAssociation(review: kind, account: account, transaction: event.transaction,
                                  original: event.original, deadline: deadline)
    }
    let service: any LitePurchaseService, provider: any LitePurchaseProvider, journal: any LiteServiceJournal
    private let now: () -> Date
    private let accountGeneration: () -> Int
    private var processing=Set<String>()
    private var listener: Task<Void,Never>?
    private var listeningToken: String?
    private var listeningGeneration: Int?
    init(service: any LitePurchaseService,provider: any LitePurchaseProvider,journal: any LiteServiceJournal,
         accountGeneration: @escaping () -> Int, now:@escaping ()->Date=Date.init) {
        self.service=service;self.provider=provider;self.journal=journal;self.now=now
        self.accountGeneration = accountGeneration
    }
    private func checkAccount(_ generation: Int) throws {
        guard generation == accountGeneration() else { throw LitePurchaseFailure.accountChanged }
    }
    deinit { listener?.cancel() }
    private func id(_ s:String)->String { String(LiteServiceBytes.hash(Data(s.utf8)).prefix(32)) }
    private func transactionKey(_ transaction: String, environment: String, installation: String) -> String {
        id([service.origin.absoluteString, installation, environment, transaction].joined(separator: "\0"))
    }
    private func savedEvent(_ transaction: String, environment: String, installation: String) async throws -> (Data, LitePurchaseCheckpoint)? {
        let key = transactionKey(transaction, environment: environment, installation: installation)
        guard let data = try await journal.load(key) else { return nil }
        let record = try JSONDecoder().decode(LitePurchaseCheckpoint.self, from: data)
        try record.validate()
        guard record.origin == service.origin.absoluteString, record.context.installation == installation,
              record.context.environment == environment, record.event?.transaction == transaction else {
            throw LitePurchaseFailure.accountMismatch
        }
        return (data, record)
    }
    private func budgetKey(installation: String, token: String) -> String {
        id(["purchase-budget", service.origin.absoluteString, installation, token].joined(separator: "\0"))
    }

    private func remember(_ wait: LiteServiceBudgetWait, for account: LiteNativeSession.PurchaseAccount?, action: BudgetHold.Action) async {
        let hold = BudgetHold(action: action, received: now(), seconds: wait.seconds)
        guard let account else { feedback = .wait(nil, hold); return }
        guard accountGeneration() == account.generation else { return }
        feedback = .wait(account, hold)
        do {
            let installation = try await service.installation()
            try checkAccount(account.generation)
            let key = budgetKey(installation: installation, token: account.token)
            let old = try await journal.load(key)
            if let old, let prior = try? JSONDecoder().decode(BudgetHold.self, from: old),
               (1...86_400).contains(prior.seconds), prior.deadline > hold.deadline,
               prior.deadline.timeIntervalSince(now()) <= 86_400 {
                if accountGeneration() == account.generation { feedback = .wait(account, prior) }
                return
            }
            try await journal.replace(key, expected: old, with: JSONEncoder().encode(hold))
        } catch {
            // Keep the in-memory deadline. The service still enforces its own limit.
        }
    }

    private func waiting(for account: LiteNativeSession.PurchaseAccount?) async -> Bool {
        if case .wait(let owner, let held) = feedback, (owner == nil || owner == account),
           held.deadline > now() { return true }
        guard let account else { return false }
        do {
            let installation = try await service.installation()
            let key = budgetKey(installation: installation, token: account.token)
            guard let raw = try await journal.load(key),
                  accountGeneration() == account.generation else { return false }
            let saved = try JSONDecoder().decode(BudgetHold.self, from: raw)
            guard (1...86_400).contains(saved.seconds), saved.deadline > now(),
                  saved.deadline.timeIntervalSince(now()) <= 86_400 else { return false }
            feedback = .wait(account, saved)
            return true
        } catch {
            // A display-only hold cannot replace the normal service and StoreKit checks.
            return false
        }
    }
    private func save(_ key:String,_ old:Data?,_ record:LitePurchaseCheckpoint) async throws -> Data {
        try record.validate();let data=try JSONEncoder().encode(record)
        try await journal.replace(key,expected:old,with:data);return data
    }
    private func context(for account: LiteNativeSession.PurchaseAccount? = nil, generation: Int) async throws -> LitePurchaseContext {
        try checkAccount(generation)
        let operation=UUID().uuidString.replacingOccurrences(of:"-",with:"").lowercased()
        let c=try await service.context(operation:operation, existingOnly: false);try c.validate()
        guard c.installation == (try await service.installation()), c.operation == operation,
              c.isCurrent(at: now()) else { throw LitePurchaseFailure.invalid }
        try checkAccount(generation)
        if let account, account.token != c.app_account_token { throw LitePurchaseFailure.accountChanged }
        _=try await save(operation,nil,LitePurchaseCheckpoint(version:1,origin:service.origin.absoluteString,context:c))
        try checkAccount(generation)
        return c
    }
    private func process(_ event: LitePurchaseEvent, using supplied: LitePurchaseContext? = nil,
                         generation: Int, restoreRevision: Int? = nil) async throws {
        let account = LiteNativeSession.PurchaseAccount(generation: generation, token: event.token)
        if await waiting(for: account) { return }
        do {
            try await processTransaction(event, using: supplied, generation: generation, restoreRevision: restoreRevision)
        } catch let wait as LiteServiceBudgetWait {
            let finished = provider.finishedEntitlementDeadline(for: event).map { now() < $0 } == true
            await remember(wait, for: account, action: finished ? .restore : .unfinished)
            throw wait
        }
    }
    private func processTransaction(_ event: LitePurchaseEvent, using supplied: LitePurchaseContext?,
                                    generation: Int, restoreRevision: Int?) async throws {
        try checkAccount(generation)
        let owner=try await service.installation()
        // A saved acknowledgment is scoped to the original service account.
        // Even a finished transaction must match today's explicit restore/buy context.
        if let supplied {
            guard supplied.installation == owner else { throw LitePurchaseFailure.accountMismatch }
            try event.validate(supplied)
        }
        let key=transactionKey(event.transaction, environment: event.environment, installation: owner)
        // A listener can be rechecking this very same receipt while the
        // user syncs. Only an explicit restore may follow it, and it must
        // read the completed journal entry rather than retry confirmation.
        let followingListener = processing.contains(key)
        if followingListener {
            guard let revision = restoreRevision, let supplied else { return }
            let deadline = ContinuousClock.now + .seconds(2)
            while processing.contains(key) {
                guard ContinuousClock.now < deadline else { throw LitePurchaseFailure.unavailable }
                try await Task.sleep(for: .milliseconds(25))
            }
            try Task.checkCancellation()
            try checkAccount(generation)
            guard revision == revocationRevision, supplied.isCurrent(at: now()) else {
                throw LitePurchaseFailure.unavailable
            }
        }
        processing.insert(key)
        defer { processing.remove(key) }
        var old: Data?, record: LitePurchaseCheckpoint
        if let saved = try await savedEvent(event.transaction, environment: event.environment, installation: owner) {
            (old, record) = saved
            if followingListener && (!record.finished || record.acknowledgment == nil) {
                throw LitePurchaseFailure.unavailable
            }
            guard record.event?.sameTransaction(as: event) == true else { throw LitePurchaseFailure.accountMismatch }
            if let supplied, record.context.account_sha256 != supplied.account_sha256 {
                throw LitePurchaseFailure.accountMismatch
            }
            if supplied == nil, record.acknowledgment != nil {
                // Recheck the original owner before finishing from a cached
                // receipt. This lookup cannot create a missing context.
                let current = try await service.context(operation: record.context.operation, existingOnly: true)
                guard current == record.context else { throw LitePurchaseFailure.accountMismatch }
            }
        } else {
            guard !followingListener else { throw LitePurchaseFailure.unavailable }
            let c:LitePurchaseContext
            if let supplied { c=supplied } else { c=try await context(generation: generation) }
            try event.validate(c)
            record=LitePurchaseCheckpoint(version:1,origin:service.origin.absoluteString,context:c,event:event)
            old=try await save(key,nil,record)
        }
        guard try await service.installation() == owner else { throw LitePurchaseFailure.accountMismatch }
        if record.acknowledgment == nil {
            try checkAccount(generation)
            try Task.checkCancellation()
            let r=try await service.confirm(record.context,event:record.event!);try r.validate(record.context,event)
            record.acknowledgment=r;old=try await save(key,old,record)
        }
        guard try await service.installation() == owner else { throw LitePurchaseFailure.accountMismatch }
        if !record.finished {
            try checkAccount(generation)
            try Task.checkCancellation()
            try await provider.finish(event)
            record.finished=true;_=try await save(key,old,record)
        } else if let revision = restoreRevision, let supplied, record.acknowledgment != nil,
                  provider.unfinishedEntitlementDeadline(for: event).map({ now() < $0 }) == true {
            // An explicit Apple sync can put an acknowledged purchase back in
            // the queue. Finish only that redelivery, never purchase or confirm again.
            let pending = try await provider.unfinished()
            let matchingID = pending.filter { $0.transaction == event.transaction }
            guard matchingID.allSatisfy({ $0.sameTransaction(as: event) }) else {
                throw LitePurchaseFailure.accountMismatch
            }
            if let redelivery = matchingID.first {
                try redelivery.validate(supplied)
                guard try await service.installation() == owner else { throw LitePurchaseFailure.accountMismatch }
                try checkAccount(generation)
                try Task.checkCancellation()
                guard revision == revocationRevision, supplied.isCurrent(at: now()),
                      provider.unfinishedEntitlementDeadline(for: redelivery).map({ now() < $0 }) == true else {
                    throw LitePurchaseFailure.unavailable
                }
                try await provider.finish(redelivery)
            }
        }
        try checkAccount(generation)
        confirmedUpdates += 1
        let account = LiteNativeSession.PurchaseAccount(generation: generation, token: record.context.app_account_token)
        if pendingAssociation?.account == account, pendingAssociation?.original == event.original { pendingAssociation = nil }
        feedback = .account(account,
                            "購買與服務帳號關聯已確認；可用次數依伺服器核對，不會重設今日已用額度。")
        await persistRetry(nil, original: event.original, context: record.context)
    }
    private func show(_ text: String, for account: LiteNativeSession.PurchaseAccount?) {
        if let account {
            guard accountGeneration() == account.generation else { return }
            feedback = .account(account, text)
        } else {
            message = text
        }
    }
    private func deviceRejected(for account: LiteNativeSession.PurchaseAccount?, hasTransaction: Bool) {
        show(hasTransaction ? Self.transactionUpdateMessage : Self.appUpdateMessage, for: account)
    }
    private func failed(_ e:Error, recoveryMessage: String = "購買關聯尚未確認，原紀錄與交易保留。請按「核對未完成購買」，不要重複購買。",
                        account: LiteNativeSession.PurchaseAccount? = nil) {
        if e is LiteServiceBudgetWait { return }
        if let denial = e as? LiteTestAccessDenial {
            show(denial.transactionMessage, for: account)
            return
        }
        if e is LiteAppVerificationFailure {
            deviceRejected(for: account, hasTransaction: true)
            return
        }
        if (e as? LitePurchaseFailure) == .accountChanged {
            message = "服務帳號已變更。請登入原帳號後核對訂閱狀態。"
            return
        }
        let text = (e as? LitePurchaseFailure) == .accountMismatch ?
            "購買與目前服務帳號不符，未移轉訂閱或增加額度；請保留原紀錄並核對帳號。" : recoveryMessage
        show(text, for: account)
    }
    private func reconcileKnown(_ events: [LitePurchaseEvent], using context: LitePurchaseContext, generation: Int,
                                snapshotRevision: Int, explicitRestore: Bool = false) async {
        let account = LiteNativeSession.PurchaseAccount(generation: generation, token: context.app_account_token)
        do {
            // A complete, verified StoreKit snapshot can invalidate an old local hint
            // even when its only transaction belongs to a different service account.
            if let previous = pendingAssociation, previous.account == account, revocationRevision == snapshotRevision {
                let match = events.first { $0.token == account.token && $0.original == previous.original &&
                    $0.transaction == previous.transaction }
                pendingAssociation = match.flatMap { review($0, for: account) }
                if pendingAssociation == nil {
                    await persistRetry(nil, original: previous.original, context: context)
                }
            }
            // Validate the whole batch before confirming or finishing any transaction.
            for event in events { try event.validate(context) }
            for event in events {
                do {
                    try await process(event, using: context, generation: generation,
                                      restoreRevision: explicitRestore ? snapshotRevision : nil)
                } catch let error where (error as? LitePurchaseFailure) == .associationServiceUnavailable ||
                        error is LiteAppVerificationFailure || error is LiteServiceBudgetWait || error is LiteTestAccessDenial {
                    if !Task.isCancelled, accountGeneration() == generation, revocationRevision == snapshotRevision,
                       context.isCurrent(at: now()),
                       let current = review(event, for: account) {
                        pendingAssociation = current
                        await persistRetry(event.transaction, original: event.original, context: context)
                    }
                    throw error
                } catch LitePurchaseFailure.accountMismatch {
                    if pendingAssociation?.account == account, pendingAssociation?.original == event.original {
                        pendingAssociation = nil
                    }
                    await persistRetry(nil, original: event.original, context: context)
                    throw LitePurchaseFailure.accountMismatch
                }
            }
        } catch {
            // An active entitlement may already be finished on another installation.
            if !Task.isCancelled { failed(error, recoveryMessage: "訂閱與服務帳號的關聯尚待確認。請稍後再按「恢復購買」。", account: account) }
        }
    }
    private func associationKey(installation: String, token: String) -> String {
        id(["association-retry", service.origin.absoluteString, installation, token].joined(separator: "\0"))
    }
    private func persistRetry(_ transaction: String?, original: String, context: LitePurchaseContext) async {
        let revision = associationRevision, revocations = revocationRevision
        let key = associationKey(installation: context.installation, token: context.app_account_token)
        do {
            let old = try await journal.load(key)
            let previous = try old.map { try JSONDecoder().decode(LitePurchaseCheckpoint.self, from: $0) }
            try previous?.validate()
            if let previous, previous.origin != service.origin.absoluteString ||
                previous.context.installation != context.installation || previous.context.app_account_token != context.app_account_token {
                return
            }
            if transaction == nil {
                guard let prior = previous?.retryTransaction else { return }
                let saved = try await savedEvent(prior, environment: context.environment, installation: context.installation)
                guard saved?.1.event?.original == original else { return }
            }
            guard revision == associationRevision, revocations == revocationRevision else { return }
            let pointer = LitePurchaseCheckpoint(version: 1, origin: service.origin.absoluteString, context: context,
                retryTransaction: transaction)
            _ = try await save(key, old, pointer)
        } catch {
            // The transaction journal remains authoritative. A failed hint write must
            // not change the outcome of the explicit restore or acknowledge the purchase.
        }
    }

    /// Rebuild only a display hint after relaunch and only from a fresh
    /// StoreKit snapshot. A saved pointer alone never establishes entitlement.
    func checkSavedAssociation(for account: LiteNativeSession.PurchaseAccount) async throws {
        let revision = associationRevision, revocations = revocationRevision
        try checkAccount(account.generation)
        let owner = try await service.installation()
        let key = associationKey(installation: owner, token: account.token)
        guard let data = try await journal.load(key) else { return }
        let pointer = try JSONDecoder().decode(LitePurchaseCheckpoint.self, from: data)
        try pointer.validate()
        guard pointer.origin == service.origin.absoluteString, pointer.context.installation == owner,
              pointer.context.app_account_token == account.token else { throw LitePurchaseFailure.accountMismatch }
        guard let previous = pointer.retryTransaction else { return }
        guard let (_, record) = try await savedEvent(previous, environment: pointer.context.environment, installation: owner),
              record.context.account_sha256 == pointer.context.account_sha256,
              let original = record.event, original.token == account.token else { throw LitePurchaseFailure.journalConflict }
        if record.acknowledgment != nil {
            if pendingAssociation?.account == account, pendingAssociation?.original == original.original {
                pendingAssociation = nil
            }
            return
        }
        let events = try await provider.knownPurchases()
        var candidate: PendingAssociation?
        for event in events where event.token == account.token && event.original == original.original {
            try event.validate(pointer.context)
            guard let current = review(event, for: account) else { continue }
            candidate = current
            break
        }
        guard try await service.installation() == owner else { throw LitePurchaseFailure.accountMismatch }
        try Task.checkCancellation()
        try checkAccount(account.generation)
        guard revision == associationRevision, revocations == revocationRevision else { return }
        pendingAssociation = candidate
    }
    func observePurchases(accountToken: String?) async {
        guard !Task.isCancelled else { return }
        guard let accountToken else { stopObserving(); return }
        startObserving(accountToken: accountToken)
        await reconcile(reportEmpty: false, accountToken: accountToken)
    }
    func loadOffer() async {
        guard supportsNewSubscriptions else { offer = nil; return }
        // A background transaction lookup does not use the catalog or start a purchase.
        guard !loadingOffer, activity == nil || activity == .observingTransactions else { return }
        loadingOffer = true
        defer { loadingOffer = false }
        offer = try? await provider.monthlyOffer()
    }

    private struct CheckoutDismissed: Error {}

    func purchase(accepting displayed: LiteMonthlyOffer, for account: LiteNativeSession.PurchaseAccount? = nil,
                  canPresentPayment: () -> Bool = { true }) async {
        guard !busy, !loadingOffer, !Task.isCancelled, canPresentPayment() else { return }
        guard supportsNewSubscriptions else {
            offer = nil
            show(Self.restoreOnlyMessage, for: account)
            return
        }
        guard offer == displayed else { return }
        clearRestoreSignInHint()
        let generation = account?.generation ?? accountGeneration()
        activity = .purchasing
        defer { activity = nil }
        if await waiting(for: account) { return }
        guard !Task.isCancelled, canPresentPayment() else { return }
        do {
            try checkAccount(generation)
            let current = try await provider.monthlyOffer()
            guard !Task.isCancelled, canPresentPayment() else { return }
            try checkAccount(generation)
            offer = current
            guard current == displayed else {
                show("Apple 的訂閱方案已變更。請確認畫面上的新方案後再決定是否訂閱。", for: account)
                return
            }
        } catch LitePurchaseFailure.accountChanged {
            failed(LitePurchaseFailure.accountChanged)
            return
        } catch {
            offer = nil
            show("目前無法核對 Apple 的商品與價格，尚未開始購買。", for: account)
            return
        }
        let known: [LitePurchaseEvent]
        let snapshotRevision = revocationRevision
        do { known = try await provider.knownPurchases() }
        catch {
            show("無法核對 Apple 的既有訂閱，尚未發起新的購買。請稍後再試。", for: account)
            return
        }
        // A prior transaction still needs reconciliation even after leaving the offer.
        guard !known.isEmpty || (!Task.isCancelled && canPresentPayment()) else { return }
        let c: LitePurchaseContext
        do { c = try await context(for: account, generation: generation) }
        catch LitePurchaseFailure.accountChanged { failed(LitePurchaseFailure.accountChanged); return }
        catch let denial as LiteTestAccessDenial {
            guard generation == accountGeneration() else { return }
            // StoreKit may already have a transaction before this attempt to buy.
            // Never present another service account's transaction as the caller's.
            let existing = known.contains { account == nil || $0.token == account?.token }
                || account.map { purchaseReview(for: $0, at: now()) != nil } == true
            show(existing ? denial.transactionMessage : denial.beforePaymentMessage, for: account)
            return
        }
        catch let wait as LiteServiceBudgetWait {
            let existing = known.first { $0.token == account?.token }
            let action: BudgetHold.Action = existing.map {
                provider.finishedEntitlementDeadline(for: $0).map { now() < $0 } == true ? .restore : .unfinished
            } ?? .buy
            await remember(wait, for: account, action: action)
            return
        }
        catch LiteAppVerificationFailure.rejected { deviceRejected(for: account, hasTransaction: false); return }
        catch LitePurchaseFailure.contextServiceUnavailable {
            show("訂閱服務暫時無法使用。這次未開啟 Apple 付款，請稍後回到方案頁查看。", for: account)
            return
        } catch {
            show("服務帳號尚未核對，尚未向 Apple 發起購買。請確認連線並登入原服務帳號後再試。", for: account)
            return
        }
        if !known.isEmpty {
            activity = .checkingTransactions
            await reconcileKnown(known, using: c, generation: generation, snapshotRevision: snapshotRevision)
            return
        }
        guard !Task.isCancelled, canPresentPayment() else { return }
        let purchaser = LiteNativeSession.PurchaseAccount(generation: generation, token: c.app_account_token)
        do {
            let outcome = try await provider.purchase(offer: displayed, token: UUID(uuidString:c.app_account_token)!) {
                // Storefront lookup suspends. Check this tap again just before StoreKit.
                guard !Task.isCancelled, canPresentPayment() else { throw CheckoutDismissed() }
                guard self.supportsNewSubscriptions else { throw LitePurchaseFailure.captureUnavailable }
                try self.checkAccount(generation)
                guard c.isCurrent(at: self.now()) else { throw LitePurchaseFailure.contextExpired }
            }
            try checkAccount(generation)
            switch outcome {
            case .completed(let e):try await process(e,using:c,generation:generation)
            case .pending:
                feedback = .account(purchaser, "購買等待核准，尚未增加額度；核准後會核對原交易。")
            case .cancelled:
                feedback = .account(purchaser, "已取消購買；原紀錄、額度與研究同意不變。")
            }
        } catch is CheckoutDismissed {
            return
        } catch LitePurchaseFailure.captureUnavailable {
            offer = nil
            show(Self.restoreOnlyMessage, for: purchaser)
        } catch LitePurchaseFailure.contextExpired {
            show("購買前的帳號核對已逾時。請再按一次訂閱，重新核對帳號與月費。", for: purchaser)
        } catch LitePurchaseFailure.purchaseDistributionUnavailable {
            show("此版本目前無法開始新的訂閱。您仍可查看方案或恢復既有購買。", for: purchaser)
        } catch LitePurchaseFailure.offerChanged {
            offer = nil
            show("商店或商品資料已變更。請重新讀取價格後再決定是否訂閱。", for: purchaser)
        } catch { failed(error, account: purchaser) }
    }
    func restore(for account: LiteNativeSession.PurchaseAccount? = nil,
                 currentAccount: (() async -> LiteNativeSession.PurchaseAccount?)? = nil) async {
        guard !busy else { return }
        activity = .restoring
        defer { activity = nil }
        if await waiting(for: account) { return }
        message = ""
        await restoreTransactions(for: account)
        guard !Task.isCancelled, let account else { return }
        let result = message
        if let currentAccount {
            let current = await currentAccount()
            guard !Task.isCancelled else { return }
            guard current == account, accountGeneration() == account.generation else {
                feedback = .restoreSignInAgain
                return
            }
        }
        if case .wait = feedback { return }
        feedback = .account(account, result)
    }

    private func restoreTransactions(for account: LiteNativeSession.PurchaseAccount?) async {
        let generation = account?.generation ?? accountGeneration()
        let c: LitePurchaseContext
        do { c = try await context(for: account, generation: generation) }
        catch let denial as LiteTestAccessDenial {
            guard generation == accountGeneration() else { return }
            show(denial.beforeRestoreMessage, for: account)
            return
        }
        catch let wait as LiteServiceBudgetWait {
            await remember(wait, for: account, action: .restore)
            return
        }
        catch LitePurchaseFailure.accountChanged { failed(LitePurchaseFailure.accountChanged); return }
        catch LiteAppVerificationFailure.rejected { deviceRejected(for: account, hasTransaction: false); return }
        catch LitePurchaseFailure.contextServiceUnavailable {
            message = "訂閱服務暫時無法使用。這次尚未向 Apple 查詢，請稍後再按「恢復購買」。"
            return
        } catch {
            message = "服務帳號尚未核對，尚未向 Apple 查詢既有訂閱。請確認連線並登入原服務帳號後再試。"
            return
        }
        func checkRestoreContext() async throws {
            try Task.checkCancellation()
            let installation = try await service.installation()
            try Task.checkCancellation()
            try checkAccount(generation)
            guard installation == c.installation else { throw LitePurchaseFailure.accountMismatch }
            guard c.isCurrent(at: now()) else { throw LitePurchaseFailure.contextExpired }
        }
        let snapshotRevision = revocationRevision
        var events: [LitePurchaseEvent]
        do {
            try await checkRestoreContext()
            events = try await provider.restore()
            try await checkRestoreContext()
            if events.isEmpty {
                // StoreKit can briefly return an empty entitlement snapshot after sync.
                // Read it once more without repeating the user-initiated Apple sync.
                activity = .recheckingEntitlements
                try await Task.sleep(for: .milliseconds(500))
                try await checkRestoreContext()
                events = try await provider.knownPurchases()
                try await checkRestoreContext()
            }
        } catch is CancellationError {
            return
        } catch LitePurchaseFailure.contextExpired {
            message = "恢復購買的帳號核對已逾時。請再按一次「恢復購買」。"
            return
        } catch LitePurchaseFailure.accountMismatch {
            failed(LitePurchaseFailure.accountMismatch)
            return
        } catch {
            guard !Task.isCancelled else { return }
            guard generation == accountGeneration() else { failed(LitePurchaseFailure.accountChanged); return }
            message = "未能確認 Apple 的既有訂閱。請稍後再按「恢復購買」。"
            return
        }
        guard !events.isEmpty else {
            let checked = LiteNativeSession.PurchaseAccount(generation: generation, token: c.app_account_token)
            if let prior = pendingAssociation, prior.account == checked {
                pendingAssociation = nil
                await persistRetry(nil, original: prior.original, context: c)
            }
            message = "目前沒有找到可恢復的訂閱。若已訂閱，請在「管理 Apple 訂閱」確認購買帳號後再試。"
            return
        }
        await reconcileKnown(events, using: c, generation: generation, snapshotRevision: snapshotRevision, explicitRestore: true)
    }
    func reconcile(reportEmpty: Bool = true, accountToken: String? = nil,
                   for account: LiteNativeSession.PurchaseAccount? = nil) async {
        let generation = accountGeneration()
        guard !busy, account == nil || account?.generation == generation else { return }
        if reportEmpty { clearRestoreSignInHint() }
        activity = reportEmpty ? .checkingTransactions : .observingTransactions
        defer { activity = nil }
        var requested = account ?? accountToken.map { .init(generation: generation, token: $0) }
        if requested == nil, case .wait(let owner, _) = feedback, owner?.generation == generation {
            requested = owner
        }
        if await waiting(for: requested) { return }
        var eventAccount: LiteNativeSession.PurchaseAccount?
        do {
            let unfinished = try await provider.unfinished()
            guard account == nil || accountGeneration() == generation else { return }
            let events = account.map { current in unfinished.filter { $0.token == current.token } } ?? unfinished
            if events.isEmpty && reportEmpty {
                if let account {
                    feedback = .account(account, "目前服務帳號沒有待完成的交易。若已訂閱，請按「恢復購買」。")
                } else {
                    message = "Apple 目前沒有待完成的交易。要查找既有訂閱，請按「恢復購買」。"
                }
            }
            for event in events {
                try Task.checkCancellation()
                if let accountToken {
                    guard listeningToken == accountToken else { return }
                    guard event.token == accountToken else { continue }
                }
                eventAccount = .init(generation: generation, token: event.token)
                try await process(event, generation: generation)
            }
        }
        catch {
            if !Task.isCancelled, account == nil || accountGeneration() == generation {
                failed(error, account: eventAccount ?? requested)
            }
        }
    }
    func startObserving(accountToken: String) {
        let generation = accountGeneration()
        guard listeningToken != accountToken || listeningGeneration != generation else { return }
        stopObserving()
        if let pendingAssociation, pendingAssociation.account != .init(generation: generation, token: accountToken) {
            self.pendingAssociation = nil
        }
        listeningToken = accountToken
        listeningGeneration = generation
        let updates = provider.updates()
        listener=Task { [weak self] in
            for await update in updates {
                guard !Task.isCancelled else{return}
                do {
                    switch update {
                    case .revoked(let event), .event(let event):
                        guard event.token == accountToken, let self, self.accountGeneration() == generation else { continue }
                        if case .revoked = update {
                            revocationRevision += 1
                            if pendingAssociation?.account == .init(generation: generation, token: accountToken),
                               pendingAssociation?.transaction == event.transaction, pendingAssociation?.original == event.original {
                                pendingAssociation = nil
                            }
                        }
                        try await process(event, generation: generation)
                    case .invalid:throw LitePurchaseFailure.invalid
                    }
                } catch {
                    if !Task.isCancelled { self?.failed(error, account: .init(generation: generation, token: accountToken)) }
                }
            }
        }
    }
    func stopObserving() {
        listener?.cancel()
        listener = nil
        listeningToken = nil
        listeningGeneration = nil
    }
}
