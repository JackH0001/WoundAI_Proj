import Foundation
import SwiftUI
import UIKit
import AuthenticationServices

/// One explicit Sandbox composition. Ordinary startup does not construct this.
/// Account/revocation requests remain usable when ordinary service is fenced.
struct LiteSandboxPermit: Equatable, Sendable {
    let generation: Int
    let session: LiteAccountSession
}

/// Kept only in process, never a permit to send a request. The reference
/// identifies the specific read so a late reply cannot refill a newer slot.
@MainActor private final class LiteBalanceRead {
    let context: LiteDeletionContext
    let generation: Int
    let purchases: Int
    let started = ContinuousClock.now
    var permit: LiteSandboxPermit?
    var value: LitePersonalBalance?

    init(context: LiteDeletionContext, generation: Int, purchases: Int) {
        self.context = context
        self.generation = generation
        self.purchases = purchases
    }
}

@MainActor final class LiteSandboxAccess {
    fileprivate var lastBalance: LiteBalanceRead?
    fileprivate var changingBalance = 0
    weak var identity: LiteAccountIdentityStore?
    func authorize(owner: String, ordinary: Bool, reportBudget: Bool = false) async throws -> LiteSandboxPermit? {
        if !ordinary { return nil }
        guard let identity else { throw LiteAccountFailure.unavailable }
        let generation = identity.generation
        // Fresh remote admission (and renewal if needed) for EACH request.
        let admission = reportBudget ? try await identity.admissionReportingBudget() : await identity.serviceAdmission()
        switch admission {
        case .allowed: break
        case .denied: throw LiteAccountFailure.conflict
        case .appVerificationRejected: throw LiteAppVerificationFailure.rejected
        }
        guard let session = await identity.dispatchSession(for: owner),
              identity.generation == generation else { throw LiteAccountFailure.conflict }
        return LiteSandboxPermit(generation: generation, session: session)
    }
    func matches(_ permit: LiteSandboxPermit, owner: String) async -> Bool {
        guard let identity, identity.generation == permit.generation else { return false }
        // This response belongs to the same locally active session, not merely
        // any session that happens to be signed in now. No second status HTTP
        // call: the backend separately authorizes the protected request itself.
        let current = await identity.dispatchSession(for: owner)
        return current == permit.session && identity.generation == permit.generation
    }
}

private struct LiteSandboxScopeTransport: LiteAccountBoundServiceTransport {
    let origin: URL
    let base: any LiteAuthenticatedTransport
    let paths: Set<String>
    let access: LiteSandboxAccess
    let ordinary: Bool
    var balanceBinding: LiteBalanceRead?

    func installation() async throws -> String {
        // Reading the already registered installation never enrolls or renews.
        // Admission is checked around HTTP, not repeatedly for local identity reads.
        try await base.installation()
    }
    func send(_ request: URLRequest, installation owner: String) async throws -> (Data, HTTPURLResponse) {
        let (data, http, _) = try await sendScoped(request, installation: owner, expectedAccount: nil)
        return (data, http)
    }
    @MainActor func localRecognitionAccount(installation owner: String) async throws -> String {
        guard ordinary, let identity = access.identity else { throw LiteAccountFailure.unavailable }
        let context = try await identity.localServiceContext()
        guard context.installation == owner, context.origin == origin.absoluteString,
              LiteServiceBytes.hex(context.account) else { throw LiteServiceFailure.conflict }
        return context.account
    }
    func verifyRecognitionAccount(_ expected: String, installation owner: String) async throws {
        guard ordinary, let permit = try await access.authorize(owner: owner, ordinary: true, reportBudget: true),
              permit.session.account_sha256 == expected else { throw LiteServiceFailure.conflict }
    }
    func sendRecognition(_ request: URLRequest, installation owner: String, expectedAccount: String?,
                         mayBeUnsubmitted: Bool) async throws
        -> (data: Data, http: HTTPURLResponse, accountSHA256: String) {
        guard ordinary else { throw LiteServiceFailure.conflict }
        let (data, http, permit) = try await sendScoped(request, installation: owner, expectedAccount: expectedAccount,
                                                        recognition: true, mayBeUnsubmitted: mayBeUnsubmitted)
        guard let permit else { throw LiteServiceFailure.conflict }
        return (data, http, permit.session.account_sha256)
    }
    @MainActor private func sendScoped(_ request: URLRequest, installation owner: String, expectedAccount: String?,
                                       recognition: Bool = false, mayBeUnsubmitted: Bool = false) async throws
        -> (Data, HTTPURLResponse, LiteSandboxPermit?) {
        guard let url = request.url, request.httpMethod == "POST", paths.contains(url.path),
              url == origin.appendingPathComponent(String(url.path.dropFirst())),
              try await installation() == owner else { throw LiteAccountFailure.conflict }
        // Includes saved-photo recognition, status recovery and purchase confirmation.
        // A lost reply can still have changed the server. Fence both sides of the await.
        let mayChange = ordinary && balanceBinding == nil
        let probing = mayChange && mayBeUnsubmitted && url.path == "/api/v1/lite/service/status"
            && (expectedAccount == nil || expectedAccount == access.lastBalance?.context.account)
            && access.changingBalance == 0 && access.lastBalance?.value != nil
        var unchanged = false
        if mayChange {
            // Freeze the old slot during a probe. Never put it back if another request clears it.
            if !probing { access.lastBalance = nil }
            access.changingBalance += 1
        }
        defer {
            if mayChange {
                if !unchanged { access.lastBalance = nil }
                access.changingBalance -= 1
            }
        }
        // A wait during account status/renewal occurs before the purchase request.
        // Preserve it so the purchase store can defer the original account's action.
        let purchase = url.path == "/api/v1/lite/purchase/context" || url.path == "/api/v1/lite/purchase/confirm"
        let permit: LiteSandboxPermit?
        do {
            permit = try await access.authorize(owner: owner, ordinary: ordinary,
                                                reportBudget: recognition || balanceBinding != nil || purchase)
        } catch let wait as LiteServiceBudgetWait where recognition {
            // Only admission is known to precede dispatch. Never infer this from a lost response.
            throw LiteRecognitionAdmissionWait(seconds: wait.seconds)
        }
        if let binding = balanceBinding {
            guard url.path == LitePersonalBalance.path, permit?.generation == binding.generation,
                  permit?.session.account_sha256 == binding.context.account else { throw LiteAccountFailure.conflict }
        }
        if let expectedAccount, permit?.session.account_sha256 != expectedAccount { throw LiteServiceFailure.conflict }
        let reply: (Data, HTTPURLResponse)
        if let permit, let signed = base as? LiteSandboxSignedTransport {
            reply = try await signed.send(request, installation: owner, permit: permit)
        } else {
            reply = try await base.send(request, installation: owner)
        }
        guard reply.1.url == url, try await installation() == owner else { throw LiteAccountFailure.conflict }
        if ordinary {
            guard let permit, await access.matches(permit, owner: owner) else { throw LiteAccountFailure.conflict }
        }
        unchanged = probing && !Task.isCancelled && LiteServiceBytes.unsubmitted(reply.0, reply.1)
        balanceBinding?.permit = permit
        return (reply.0, reply.1, permit)
    }
}

/// Purpose-separated keys, while identity and deletion deliberately share a
/// namespace so a saved deletion intent fences all ordinary clients after restart.
private struct LiteSandboxJournal: LiteServiceJournal {
    let base: any LiteServiceJournal
    let scope: String
    private func key(_ id: String) throws -> String {
        guard LiteServiceBytes.hex(id, 32) else { throw LiteServiceFailure.invalidState }
        return String(LiteServiceBytes.hash(Data((scope + "\0" + id).utf8)).prefix(32))
    }
    func load(_ id: String) async throws -> Data? { try await base.load(key(id)) }
    func replace(_ id: String, expected: Data?, with data: Data) async throws {
        try await base.replace(key(id), expected: expected, with: data)
    }
}

struct LiteSandboxSignedTransport: LiteAuthenticatedTransport {
    let client: LiteAttestClient
    let access: LiteSandboxAccess
    func installation() async throws -> String {
        guard let owner = try await client.existingInstallation() else { throw LiteAccountFailure.unavailable }
        return owner
    }
    /// Recheck the very same authorization inside the App Attest signing lane.
    func send(_ request: URLRequest, installation: String, permit: LiteSandboxPermit) async throws -> (Data, HTTPURLResponse) {
        try await client.send(request, installation: installation, requestID: UUID(), allowSending: {
            await access.matches(permit, owner: installation)
        })
    }
    func send(_ request: URLRequest, installation: String) async throws -> (Data, HTTPURLResponse) {
        let path = request.url?.path ?? ""
        let ordinary = path.hasPrefix("/api/v1/lite/service/") || path.hasPrefix("/api/v1/lite/purchase/")
        // Session renewal runs before signing. Inside the signing lane, only
        // validate the captured session and deletion journal using the supplied
        // owner. Asking this same client for its installation here would deadlock.
        let permit = ordinary ? await access.identity?.dispatchSession(for: installation) : nil
        guard !ordinary || permit != nil else { throw LiteAccountFailure.unavailable }
        return try await client.send(request, installation: installation, requestID: UUID(), reportSessionBudget: true,
            allowSending: {
                if !ordinary { return true }
                return await access.identity?.dispatchSession(for: installation) == permit
            })
    }
}

@MainActor final class LiteNativeSession: ObservableObject {
    enum Registration { case checking, required, pending, confirmed, unreadable }
    let origin: URL
    let identity: LiteAccountIdentityStore
    let purchases: LiteNativePurchaseStore
    let service: LiteServiceClient
    let captures: LiteCaptureDraftStore
    var researchDelivery: LiteResearchCaptureDelivery?
    let deletionService: LiteAccountDeletionHTTPService
    private let balanceTransport: LiteSandboxScopeTransport
    private struct BalanceHold {
        let generation: Int
        let context: LiteDeletionContext
        let deadline: Date
    }
    @Published private var balanceHold: BalanceHold?
    var balanceRetryDeadline: Date? {
        guard let hold = balanceHold, hold.generation == identity.generation, hold.deadline > identity.now()
        else { return nil }
        return hold.deadline
    }
    let woundTransport: any LiteAuthenticatedTransport
    private var researchLink: LiteResearchDeletionLink?
    private var deletingLocalRecords = Set<String>()
    private let access: LiteSandboxAccess
    private let register: @Sendable () async throws -> String
    private let existing: @Sendable () async throws -> String?
    private let resumableEnrollment: LiteAttestClient?
    private var enrollmentKeyID: (@Sendable () async throws -> String)?
    @Published private(set) var preparedEnrollmentKeyID: String?
    @Published private(set) var registration: Registration = .checking
    @Published private(set) var registering = false
    @Published private(set) var preparingAccount = false
    struct PurchaseAccount: Equatable {
        let generation: Int
        let token: String
    }
    private struct ObservedPurchaseAccess: Equatable {
        let account: PurchaseAccount
        let deadline: Date
    }
    @Published private var observedPurchaseAccess: ObservedPurchaseAccess?
    var purchaseObservationAccount: PurchaseAccount? {
        guard registration == .confirmed, let access = observedPurchaseAccess,
              access.account.generation == identity.generation, access.deadline > identity.now() else { return nil }
        return access.account
    }

    /// Only a completed, local account check can expose a new purchasing identity.
    /// If a live service check overlaps that read, keep the existing display until its deadline.
    func trackPurchaseAccess(foreground: Bool) async {
        guard foreground, registration == .confirmed else { observedPurchaseAccess = nil; return }
        let generation = identity.generation
        let result = await identity.readPurchaseAccess()
        guard !Task.isCancelled, generation == identity.generation else { return }
        switch result {
        case let .available(token, deadline):
            let access = ObservedPurchaseAccess(account: PurchaseAccount(generation: generation, token: token), deadline: deadline)
            if observedPurchaseAccess != access { observedPurchaseAccess = access }
        case .unavailable:
            access.lastBalance = nil
            observedPurchaseAccess = nil
            return
        case .checking:
            break
        }
        guard let access = observedPurchaseAccess, access.account.generation == generation else { return }
        do { try await Task.sleep(for: .seconds(max(0, access.deadline.timeIntervalSince(identity.now())))) }
        catch { return }
        if !Task.isCancelled, observedPurchaseAccess == access { observedPurchaseAccess = nil }
    }
    private static let initialPurchasePrompt = "先登入服務帳號，再確認月費並訂閱；登入不會付款或開啟研究上傳。"
    @Published private(set) var purchasePreparationMessage = LiteNativeSession.initialPurchasePrompt
    private var registrationNotBefore: Date?
    private var registrationWait: LiteSignInBudgetNotice? {
        guard let deadline = registrationNotBefore else { return nil }
        let seconds = Int(ceil(deadline.timeIntervalSince(identity.now())))
        return seconds > 0 ? LiteSignInBudgetNotice(seconds: seconds, action: .signIn) : nil
    }
    var showingRegistrationBudget: Bool { registrationBudgetCopy?.source == message }
    private var registrationBudgetCopy: LiteServiceCopy.Message?
    func presentationSignInStatus(_ source: String, locale: Locale) -> String {
        if let copy = registrationBudgetCopy, copy.source == source { return copy.render(locale: locale) }
        return identity.presentationMessage(source, locale: locale)
    }

    private var preparationCopy: LiteServiceCopy.Message?
    private var preparedPurchaseAccount: PurchaseAccount?
    func presentationPurchasePreparation(locale: Locale) -> String {
        // A completed sign-in belongs only to the currently observed, unexpired account.
        if let preparedPurchaseAccount, purchaseObservationAccount != preparedPurchaseAccount {
            return LiteServiceCopy.text(Self.initialPurchasePrompt, locale: locale)
        }
        return preparationCopy?.render(matching: purchasePreparationMessage, locale: locale)
            ?? LiteServiceCopy.text(purchasePreparationMessage, locale: locale)
    }
    @Published private(set) var message: String

    /// Explicit injected transport also permits signed synthetic HTTP replay.
    /// No credentials, enrollment or request is made during construction.
    convenience init(origin: URL, transport: any LiteAuthenticatedTransport,
                     identityProvider: any LiteAppleIdentityProvider, purchaseProvider: any LitePurchaseProvider,
                     journal: any LiteServiceJournal,
                     captures: LiteCaptureDraftStore? = nil,
                     register: @escaping @Sendable () async throws -> String,
                     existing: (@Sendable () async throws -> String?)? = nil,
                     resumableEnrollment: LiteAttestClient? = nil,
                     now: @escaping @Sendable () -> Date = { Date() }) throws {
        try self.init(origin: origin, transport: transport, identityProvider: identityProvider,
                      purchaseProvider: purchaseProvider, journal: journal, register: register,
                      existing: existing ?? { try await transport.installation() }, resumableEnrollment: resumableEnrollment,
                      captures: captures, access: LiteSandboxAccess(), now: now)
    }

    private init(origin: URL, transport: any LiteAuthenticatedTransport,
                 identityProvider: any LiteAppleIdentityProvider, purchaseProvider: any LitePurchaseProvider,
                 journal: any LiteServiceJournal, register: @escaping @Sendable () async throws -> String,
                 existing: @escaping @Sendable () async throws -> String?,
                 resumableEnrollment: LiteAttestClient?,
                 captures: LiteCaptureDraftStore? = nil, serviceEnvironment: LiteNativePurchaseEnvironment = .sandbox, access: LiteSandboxAccess, now: @escaping @Sendable () -> Date) throws {
        guard origin.scheme == "https", origin.host != nil, origin.port == nil, origin.path.isEmpty,
              origin.user == nil, origin.password == nil, origin.query == nil, origin.fragment == nil,
              !origin.absoluteString.contains("%"),
              resumableEnrollment == nil || resumableEnrollment?.origin == origin else { throw LiteAccountFailure.invalid }
        self.message = serviceEnvironment == .production
            ? "登入個人服務、訂閱與參與研究可分別決定。"
            : "內部 Sandbox 驗收；服務登入、訂閱與研究同意分開處理。"
        // The owner-only enrollment window is pinned to a pre-approved key.
        self.resumableEnrollment = LiteNativeBuild.showsOwnerReview ? nil : resumableEnrollment
        self.captures = captures ?? LiteCaptureDraftStore(directory:
            FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("lite-capture-drafts")
                .appendingPathComponent(LiteServiceBytes.hash(Data(origin.absoluteString.utf8))))
        self.origin = origin; self.access = access; self.register = register; self.existing = existing
        func scoped(_ prefix: String, _ actions: [String], ordinary: Bool) -> LiteSandboxScopeTransport {
            LiteSandboxScopeTransport(origin: origin, base: transport,
                paths: Set(actions.map { "/api/v1/lite/" + prefix + "/" + $0 }),
                access: access, ordinary: ordinary)
        }
        func storage(_ purpose: String) -> LiteSandboxJournal {
            LiteSandboxJournal(base: journal, scope: origin.absoluteString + "\0" + purpose)
        }
        identity = LiteAccountIdentityStore(service: try LiteAccountHTTPService(origin: origin,
            transport: scoped("account", ["challenge", "confirm", "status", "logout", "renew"], ordinary: false)),
            provider: identityProvider, journal: storage("identity-deletion"), now: now)
        access.identity = identity
        purchases = LiteNativePurchaseStore(service: try LitePurchaseHTTPService(origin: origin, environment: serviceEnvironment.rawValue,
            transport: scoped("purchase", ["context", "confirm"], ordinary: true)),
            provider: purchaseProvider, journal: storage("purchases"), accountGeneration: { [identity] in identity.generation }, now: now)
        service = try LiteServiceClient(origin: origin,
            transport: scoped("service", ["prepare", "run", "status", "recover", "resubmit"], ordinary: true),
            journal: storage("recognition"), now: now)
        balanceTransport = scoped("service", ["balance"], ordinary: true)
        woundTransport = scoped("service", ["wounds"], ordinary: true)
        deletionService = try LiteAccountDeletionHTTPService(origin: origin,
            transport: scoped("account/deletion", ["request", "status", "reauth/challenge", "reauth/confirm"], ordinary: false))
    }

    /// Uses the caller's already configured App Attest origin and audience.
    /// Never silently enrolls on startup, retry, purchase, deletion or inspection.
    static func sandbox(client: LiteAttestClient, anchor: ASPresentationAnchor, directory: URL) throws -> LiteNativeSession {
        try sandbox(client: client, window: { [weak anchor] in anchor }, directory: directory)
    }
    static func sandbox(client: LiteAttestClient, window: @escaping () -> ASPresentationAnchor?, directory: URL) throws -> LiteNativeSession {
        try compose(client: client, window: window, directory: directory, environment: .sandbox)
    }

    /// A personal service always constructs its StoreKit provider and its HTTP
    /// verifier with the same environment. Callers supply an environment-specific directory.
    private static func compose(client: LiteAttestClient, window: @escaping () -> ASPresentationAnchor?,
                                directory: URL, environment: LiteNativePurchaseEnvironment) throws -> LiteNativeSession {
        let access = LiteSandboxAccess()
        let session = try LiteNativeSession(origin: client.origin,
            transport: LiteSandboxSignedTransport(client: client, access: access),
            identityProvider: LiteAppleSignInProvider(window: window), purchaseProvider: LiteStoreKitPurchaseProvider(serviceEnvironment: environment),
            journal: LiteServiceFileJournal(directory: directory), register: { try await client.registeredInstallation(personalServiceBudget: true) },
            existing: { try await client.existingInstallation() }, resumableEnrollment: client,
            captures: LiteCaptureDraftStore(directory: directory.appendingPathComponent("capture-drafts")), serviceEnvironment: environment, access: access, now: { Date() })
        session.enrollmentKeyID = { try await client.prepareEnrollmentKeyID() }
        // Create the transport lazily. Viewing account settings never registers
        // an installation, re-enables research or sends an association request.
        let configured = AppSettings.backendURL()
        if environment == .sandbox, configured == LiteBackendConfiguration.dedicatedOrigin, let original = URL(string: configured) {
            session.researchLink = try LiteResearchDeletionLink(nativeOrigin: client.origin, researchOrigin: original,
                native: LiteSandboxSignedTransport(client: client, access: access),
                research: LiteExistingResearchTransport(origin: original), journal: session.identity.journal)
            if Bundle.main.object(forInfoDictionaryKey: "LiteResearchCaptureEnabled") as? String == "YES" {
                let native = LiteSandboxScopeTransport(origin: client.origin,
                    base: LiteSandboxSignedTransport(client: client, access: access),
                    paths: ["/api/v1/lite/service/research-source"], access: access, ordinary: true)
                session.researchDelivery = LiteResearchCaptureDelivery(source: native,
                    currentAccount: { [identity = session.identity] in try await identity.savedResearchContext() },
                    researchOwner: { server in
                        guard server == original.absoluteString else { throw LiteAttestFailure.serviceChanged }
                        return try await LiteExistingResearchTransport(origin: original).installation()
                    },
                    permits: { $0.permits(server: AppSettings.backendURL(), consent: LitePrefs.researchConsent == true) },
                    researchTransport: { pin, guardScope in
                        LiteSignedCloudTransport(baseURL: pin.scope.origin, scopeGuard: guardScope)
                    })
            }
        }
        return session
    }

    #if WOUND_LITE_NATIVE_SANDBOX
    static func bound(client: LiteAttestClient, scope: LiteNativeCandidateBinding,
                      window: @escaping () -> ASPresentationAnchor?, support: URL) throws -> LiteNativeSession {
        guard client.origin == scope.origin, client.audience == scope.environment.audience else {
            throw LiteAttestFailure.invalidConfiguration
        }
        return try compose(client: client, window: window,
            directory: support.appendingPathComponent(scope.environment.storageDirectory, isDirectory: true),
            environment: scope.environment)
    }
    #endif

    /// A fresh installation is expected. Never turn a missing local identity into
    /// a deletion warning, or a locked/corrupt identity into a new registration.
    func checkExistingRegistration() async {
        guard !registering else { return }
        registering = true; defer { registering = false }
        do {
            guard let owner = try await existing() else {
                if try await resumableEnrollment?.canResumePendingRegistration() == true {
                    showPendingRegistration()
                } else {
                    registration = .required
                    message = "請先核對這部裝置的登記，之後即可使用 Apple 登入。"
                }
                return
            }
            guard try await identity.service.installation() == owner else { throw LiteAccountFailure.conflict }
            // Only report an exportable request from this installation. This is
            // a local read, not a retry of the Apple sign-in or a live approval.
            let request = LiteNativeBuild.showsOwnerReview ? try? await identity.ownerReviewReference() : nil
            registration = .confirmed
            if request?.installation == owner, request?.operation != nil {
                message = LiteAccountIdentityStore.savedOwnerRequest
            } else {
                message = "已讀取這部裝置的登記。"
            }
        } catch {
            registration = .unreadable
            message = "暫時無法讀取原裝置登記。請解鎖後重新核對。"
        }
    }

    func prepareOwnerEnrollment() async {
        guard LiteNativeBuild.showsOwnerReview, registration == .required, !registering,
              let enrollmentKeyID else { return }
        registering = true
        defer { registering = false }
        preparedEnrollmentKeyID = nil
        do { preparedEnrollmentKeyID = try await enrollmentKeyID() }
        catch { message = "暫時無法準備裝置登記識別碼。請解鎖後再試。" }
    }

    private func showPendingRegistration() {
        registration = .pending
        message = "原裝置登記正等待確認。"
    }

    func registerDevice(resumePending: Bool = false) async {
        guard !registering, registration != .unreadable,
              (registration == .pending) == resumePending else { return }
        if let wait = registrationWait {
            registrationBudgetCopy = wait.copy()
            message = wait.copy().source
            return
        }
        registrationNotBefore = nil; registrationBudgetCopy = nil
        registering = true; defer { registering = false }
        preparedEnrollmentKeyID = nil
        do {
            if resumePending {
                guard let resumableEnrollment, !identity.busy, !purchases.busy else { return }
                let generation = identity.generation
                _ = try await resumableEnrollment.recoverUnregisteredIdentity(personalServiceBudget: true) {
                    await MainActor.run {
                        self.identity.generation == generation && !self.identity.busy && !self.purchases.busy
                    }
                }
                guard generation == identity.generation, !identity.busy, !purchases.busy else {
                    throw LiteAccountFailure.conflict
                }
            }
            let owner = try await register()
            guard try await identity.service.installation() == owner else { throw LiteAccountFailure.conflict }
            registration = .confirmed
            message = "裝置登記已核對；可接續 Apple 服務帳號登入。尚未送出照片或變更研究同意。"
        } catch let wait as LiteServiceBudgetWait {
            do {
                registration = try await resumableEnrollment?.canResumePendingRegistration() == true ? .pending : .required
            } catch {
                registration = .unreadable
                message = "暫時無法讀取原裝置登記。請解鎖後重新核對。"
                return
            }
            registrationNotBefore = identity.now().addingTimeInterval(Double(wait.seconds))
            let detail = LiteSignInBudgetNotice(seconds: wait.seconds, action: .signIn).copy()
            registrationBudgetCopy = detail
            message = detail.source
        } catch let failure as LiteAttestFailure where !resumePending && registration == .required &&
                    (failure == .appleTemporarilyUnavailable || failure == .unsupported) {
            // This device check failed before a registration proof could be sent.
            // Keep the original key for a later explicit retry.
            message = failure == .unsupported
                ? "這部裝置不支援個人服務所需的驗證。仍可查看手機上的紀錄。"
                : "Apple 裝置驗證暫時無法使用。請稍後再試。"
        } catch {
            if (try? await resumableEnrollment?.canResumePendingRegistration()) == true {
                showPendingRegistration()
                if resumePending { message = "服務尚未確認這次登記。原登記資料已保留，請稍後再續接。" }
            } else {
                registration = .unreadable
                message = "請先檢查手機儲存的登記資料，再繼續登入。"
            }
        }
    }

    private enum SignInPreparation {
        case ready(PurchaseAccount)
        case registrationWait(LiteSignInBudgetNotice)
        case changed, unreadable, pending, deviceVerification, unavailable, unconfirmed
    }

    // Both entry points use the same installation and identity checks. A pending
    // registration is resumed only through its dedicated, user-initiated action.
    private func authenticateForTap(resumePending: Bool = false, allowFreshRegistration: Bool = true,
                                    restoring: Bool = false, replacing review: LiteAccountIdentityStore.PendingReview?,
                                    willSignIn: () -> Void) async -> SignInPreparation {
        let started = identity.generation
        if let review, review.generation != started { return .changed }
        await checkExistingRegistration()
        guard !Task.isCancelled, started == identity.generation, !identity.busy else { return .changed }
        guard registration != .unreadable else { return .unreadable }
        if resumePending {
            // The combined action must never fall back to a fresh enrollment.
            guard registration == .pending else { return .unavailable }
            await registerDevice(resumePending: true)
            guard started == identity.generation, !identity.busy else { return .changed }
            if registration == .unreadable { return .unreadable }
        } else if registration == .required {
            guard allowFreshRegistration else { return .unavailable }
            await registerDevice()
            if registration == .required, registrationWait == nil { return .deviceVerification }
        }
        if registration != .confirmed, let wait = registrationWait { return .registrationWait(wait) }
        if registration == .pending { return .pending }
        guard registration == .confirmed else { return .unavailable }
        guard started == identity.generation, !identity.busy else { return .changed }
        var expectedGeneration = started
        if await identity.purchaseAccessDeadline() == nil {
            guard !Task.isCancelled, started == identity.generation, !identity.busy else { return .changed }
            willSignIn()
            expectedGeneration = started + 1
            await identity.signIn(resumeConfirmationForRestore: restoring, replacing: review)
        }
        let access = await identity.localPurchaseAccess()
        guard identity.generation == expectedGeneration else { return .changed }
        guard let access else { return .unconfirmed }
        return .ready(PurchaseAccount(generation: expectedGeneration, token: access.token))
    }

    private var canPrepareAccount: Bool { !preparingAccount && !registering && !identity.busy && !purchases.busy }

    func signInFromSettings(resumePending: Bool = false, replacing review: LiteAccountIdentityStore.PendingReview? = nil,
                            returnToCapture: (() -> Void)? = nil) async -> String? {
        // Owner Settings may use a previously observed enrollment only. Recheck it
        // on tap below, without creating or resuming any owner registration.
        guard canPrepareAccount else { return nil }
        if LiteNativeBuild.showsOwnerReview, returnToCapture == nil {
            guard registration == .confirmed, !resumePending else { return nil }
        }
        preparingAccount = true
        defer { preparingAccount = false }
        switch await authenticateForTap(resumePending: resumePending,
                                       allowFreshRegistration: !LiteNativeBuild.showsOwnerReview, replacing: review, willSignIn: {}) {
        case .ready:
            if !Task.isCancelled { returnToCapture?() }
            return "已登入個人服務。"
        case .registrationWait(let wait):
            registrationBudgetCopy = wait.copy()
            return wait.copy().source
        case .changed: return "帳號已變更，請再登入一次。"
        case .unreadable, .pending, .deviceVerification: return message
        case .unavailable: return "目前無法連上個人服務。請稍後再試。"
        case .unconfirmed:
            return identity.message == "目前無法連上訂閱服務。請稍後再試。" ? "目前無法連上個人服務。請稍後再試。" : identity.message
        }
    }

    enum OfferAction { case subscribe, resumeRegistrationAndSignIn, restore, resumeRegistrationAndRestore }

    /// Identify the recipient of completed restore feedback while an allowance check is in flight.
    /// Starting another purchase still requires available access.
    func accountForRestoreFeedback() async -> PurchaseAccount? {
        let generation = identity.generation
        let state = await identity.readPurchaseAccess()
        guard !Task.isCancelled, generation == identity.generation else { return nil }
        switch state {
        case let .available(token, deadline), let .checking(token, deadline):
            guard deadline > identity.now() else { return nil }
            return PurchaseAccount(generation: generation, token: token)
        case .unavailable:
            return nil
        }
    }

    func restorePurchases(for account: PurchaseAccount) async {
        await purchases.restore(for: account) {
            await self.accountForRestoreFeedback()
        }
    }

    func prepareForPurchase(_ action: OfferAction = .subscribe,
                            replacing review: LiteAccountIdentityStore.PendingReview? = nil) async {
        guard purchases.supportsNewSubscriptions || action == .restore || action == .resumeRegistrationAndRestore else {
            purchasePreparationMessage = LiteNativePurchaseStore.restoreOnlyMessage
            return
        }
        guard canPrepareAccount else { return }
        purchases.clearRestoreSignInHint()
        preparingAccount = true
        defer { preparingAccount = false }
        preparedPurchaseAccount = nil
        preparationCopy = nil
        let restoring = action == .restore || action == .resumeRegistrationAndRestore
        let resuming = action == .resumeRegistrationAndSignIn || action == .resumeRegistrationAndRestore
        purchasePreparationMessage = "正在確認裝置登記…"
        let result = await authenticateForTap(resumePending: resuming, restoring: restoring, replacing: review) {
            purchasePreparationMessage = "請完成 Apple 登入，以確認服務帳號。"
        }
        switch result {
        case .ready(let account):
            if restoring {
                purchasePreparationMessage = "正在恢復既有訂閱…"
                await restorePurchases(for: account)
                purchasePreparationMessage = Self.initialPurchasePrompt
            } else {
                preparedPurchaseAccount = account
                purchasePreparationMessage = "服務帳號已確認。請核對月費，再按訂閱並在 Apple 確認；已有訂閱請使用恢復購買。"
            }
        case .registrationWait(let wait):
            let detail = wait.copy(restoring: restoring)
            preparationCopy = detail
            purchasePreparationMessage = detail.source
        case .changed:
            purchasePreparationMessage = "帳號狀態已變更，請重新核對後再繼續；尚未付款。"
        case .unreadable:
            let detail = LiteServiceCopy.Message(pieces: [.init(message), .init(" 尚未付款。")])
            preparationCopy = detail
            purchasePreparationMessage = detail.source
        case .pending, .deviceVerification:
            purchasePreparationMessage = message
        case .unavailable:
            purchasePreparationMessage = "目前無法連上訂閱服務。請稍後再試。"
        case .unconfirmed:
            if let notice = identity.budgetNotice, notice.copy().source == identity.message {
                let detail = notice.copy(restoring: restoring)
                preparationCopy = detail
                purchasePreparationMessage = detail.source
            } else if restoring, identity.message == LiteAccountIdentityStore.pendingSignInVerificationHint {
                purchasePreparationMessage = "Apple 已回覆登入，服務仍無法驗證這部裝置上的 App。請檢查更新，再按「恢復購買」繼續。"
            } else if [LiteAccountIdentityStore.appVerificationHint, LiteAccountIdentityStore.pendingSignInVerificationHint,
                       "目前無法連上訂閱服務。請稍後再試。"].contains(identity.message) {
                purchasePreparationMessage = identity.message
            } else {
                let detail = LiteServiceCopy.Message(pieces: [.init(identity.message), .init(" 尚未付款，也未開啟 Apple 購買。")])
                preparationCopy = detail
                purchasePreparationMessage = detail.source
            }
        }
    }

    func trackingContext() async throws -> LiteDeletionContext? {
        let start = identity.generation
        guard let owner = try await existing() else {
            guard start == identity.generation else { throw LiteAccountFailure.conflict }
            return nil
        }
        guard try await identity.hasTrackingAccount(owner: owner) else {
            guard start == identity.generation else { throw LiteAccountFailure.conflict }
            return nil
        }
        let context = try await identity.activeServiceContext()
        guard context.installation == owner, start == identity.generation else { throw LiteAccountFailure.conflict }
        return context
    }

    /// Display only. Returning to Settings can check the same short-lived snapshot as
    /// Measure without fetching a balance or refreshing the lifetime of the snapshot.
    func recentBalanceForDisplay() async throws -> LitePersonalBalance? {
        if access.changingBalance == 0, let read = access.lastBalance, let value = read.value,
           let permit = read.permit, let account = purchaseObservationAccount,
           account.generation == read.generation, account.token == permit.session.app_account_token,
           balanceRetryDeadline == nil, !purchases.busy, !identity.busy,
           try await identity.localServiceContext() == read.context,
           await access.matches(permit, owner: read.context.installation),
           access.changingBalance == 0, access.lastBalance === read, purchaseObservationAccount == account,
           read.purchases == purchases.confirmedUpdates, !purchases.busy,
           balanceRetryDeadline == nil,
           read.started.duration(to: .now) < .seconds(30),
           value.canReuseForDisplay(at: identity.now(), session: permit.session) {
            try Task.checkCancellation()
            return value
        }
        return nil
    }

    func measurementBalance(automatic: Bool) async throws -> (value: LitePersonalBalance, reused: Bool) {
        let generation = identity.generation
        if automatic, let value = try await recentBalanceForDisplay() {
            return (value, true)
        }
        try Task.checkCancellation()
        guard identity.generation == generation else { throw LiteAccountFailure.conflict }
        return (try await personalBalance(forDisplayWhile: { true }), false)
    }

    // Other consumers (Plus and sponsorship) neither consult nor populate the display.
    func personalBalance(forDisplayWhile visible: () -> Bool = { false }) async throws -> LitePersonalBalance {
        access.lastBalance = nil
        let generation = identity.generation
        // Only the scoped transport admits this request. It checks the live account
        // (including renewal), then matches the exact permit before and after dispatch.
        let context = try await identity.localServiceContext()
        guard generation == identity.generation else { throw LiteAccountFailure.conflict }
        try Task.checkCancellation()
        if let hold = balanceHold {
            if hold.context == context, hold.generation == generation,
               let wait = LiteServiceBudgetWait(until: hold.deadline, now: identity.now()) { throw wait }
            balanceHold = nil
        }
        var transport = balanceTransport
        let read = LiteBalanceRead(context: context, generation: generation, purchases: purchases.confirmedUpdates)
        transport.balanceBinding = read
        if access.changingBalance == 0, visible() { access.lastBalance = read }
        defer {
            if access.lastBalance === read, read.value == nil { access.lastBalance = nil }
        }
        do {
            let value = try await LitePersonalBalance.fetch(context: context, transport: transport, now: identity.now)
            try Task.checkCancellation()
            guard try await identity.localServiceContext() == context, identity.generation == generation else {
                throw LiteAccountFailure.conflict
            }
            try Task.checkCancellation()
            if access.lastBalance === read, visible(), let permit = read.permit,
               value.canReuseForDisplay(at: identity.now(), session: permit.session) {
                read.value = value
            }
            return value
        } catch let wait as LiteServiceBudgetWait {
            // A failed challenge can precede the transport's normal reply checks.
            // Never start a new status request to decide whether to keep the wait.
            let deadline = identity.now().addingTimeInterval(Double(wait.seconds))
            guard try await identity.localServiceContext() == context, identity.generation == generation else {
                throw LiteAccountFailure.conflict
            }
            if balanceHold?.context != context || (balanceRetryDeadline ?? .distantPast) < deadline {
                balanceHold = BalanceHold(generation: generation, context: context, deadline: deadline)
            }
            throw wait
        }
    }

    func accountView() throws -> LiteAccountManagementView {
        try LiteAccountManagementView(identity: identity, service: deletionService, researchLink: researchLink)
    }

    /// Retire unfinished RGB-D before the history index is removed. The store's
    /// durable marker also prevents resurrection if another view/restart races.
    func deleteLocalRecord(_ record: LiteRecord, in store: LiteStore) async -> Bool {
        guard deletingLocalRecords.insert(record.id).inserted else { return false }
        defer { deletingLocalRecords.remove(record.id) }
        guard store.retireCapture(record.id, requireSavedRecord: true) else { return false }
        do { try await captures.retire([record.id]) }
        catch { store.captureCleanupFailed(); return false }
        return store.delete(record)
    }
    func deletion(pauseResearch: @escaping () throws -> Void = LitePrefs.pauseResearchForAccountDeletion) -> LiteAccountDeletionStore {
        LiteAccountDeletionStore(service: deletionService, identity: identity, journal: identity.journal, pauseResearch:pauseResearch, now: identity.now)
    }

    static func captureID(recordID: String) throws -> String {
        guard let id = UUID(uuidString: recordID) else { throw LiteServiceFailure.invalidState }
        return id.uuidString.lowercased().replacingOccurrences(of: "-", with: "")
    }

    /// User-selected, already saved image only. Retrying this record never invents
    /// another operation, alters its original annotation/depth, or opts into research.
    func recognizeSaved(recordID: String, jpeg: Data) async throws -> LiteServiceRecord {
        let id = try Self.captureID(recordID: recordID)
        _ = try await service.enqueue(captureID: id, jpeg: jpeg)
        return try await service.resume(id) { _ in jpeg }
    }

    enum SavedRecordAction: String {
        case first = "送出此筆照片供服務辨識"
        case status = "查詢這次辨識結果"
        case send = "送出原照片繼續辨識"

        init?(displayed: LiteServiceRecord?) {
            guard let displayed else { self = .first; return }
            if displayed.needsStatusCheck { self = .status; return }
            guard !displayed.canResubmit else { return nil }
            switch displayed.next {
            case "prepare", "run", "recover", "resubmit": self = .send
            default: return nil
            }
        }
    }

    /// The button owns the displayed intent. A newly ready journal needs another tap to send a photo.
    func performSavedRecordAction(recordID: String, displayed: LiteServiceRecord?, jpeg: Data) async throws -> LiteServiceRecord {
        let id = try Self.captureID(recordID: recordID)
        guard let action = SavedRecordAction(displayed: displayed) else { throw LiteServiceFailure.invalidState }
        let stored = try await service.storedIfPresent(id)
        if let stored {
            guard stored.imageSHA256 == LiteServiceBytes.hash(jpeg) else { throw LiteServiceFailure.conflict }
            guard let displayed else { return stored }
            guard displayed.captureID == id, displayed.operation == stored.operation else { throw LiteServiceFailure.conflict }
            guard displayed == stored else { return stored }
        } else if displayed != nil {
            throw LiteServiceFailure.conflict
        }
        switch action {
        case .status:
            return try await service.resume(id, statusOnly: true, expectedOperation: displayed?.operation) { _ in
                throw LiteServiceFailure.invalidState
            }
        case .first:
            let new = try await service.enqueue(captureID: id, jpeg: jpeg)
            guard new.revision == 1, new.next == "prepare", new.operation == id else { return new }
            return try await service.resume(id, expectedOperation: id) { _ in jpeg }
        case .send:
            return try await service.resume(id, expectedOperation: displayed?.operation) { _ in jpeg }
        }
    }
}

struct LiteNativeSessionView: View {
    @ObservedObject var session: LiteNativeSession
    var returnToCapture: (() -> Void)? = nil
    private enum CaptureSignIn: Equatable {
        case signIn(LiteAccountIdentityStore.PendingReview?), resumeRegistration
    }
    @State private var captureSignIn: CaptureSignIn?
    @State private var signInStatus: String?
    @Environment(\.liteRearLiDARAvailable) private var canCapture
    @Environment(\.locale) private var locale
    private func copy(_ source: String) -> String { LiteServiceCopy.text(source, locale: locale) }
    var body: some View {
        Form {
            if returnToCapture != nil {
                Text(copy("登入後會回到這張照片。準備好時，再按辨識送出。"))
            } else if !LiteNativeBuild.showsOwnerReview {
                NavigationLink(LiteNativePurchaseView.title(canCapture: canCapture, locale: locale)) { LiteNativePurchaseView(session: session) }
            }
            Section(copy("服務連線")) {
                if LiteNativeBuild.showsOwnerReview && session.registration == .required {
                    Text(copy("先核對裝置，再登入同一服務帳號。此入口不會自動開啟研究上傳或清除手機紀錄。"))
                    Text(session.presentationSignInStatus(session.message, locale: locale)).font(.footnote)
                } else if session.preparingAccount {
                    ProgressView(copy("正在登入個人服務…"))
                } else if session.purchaseObservationAccount != nil {
                    Text(copy("已登入個人服務。"))
                    if returnToCapture == nil {
                        NavigationLink(LiteResearchCopy(locale: locale).text("查看個人帳號今日額度")) {
                            LitePersonalBalanceView(session: session)
                        }
                    }
                } else if let signInStatus, signInStatus != "已登入個人服務。" {
                    Text(session.presentationSignInStatus(signInStatus, locale: locale)).accessibilityIdentifier("lite.settings.signInStatus")
                } else if session.registration == .pending || session.registration == .unreadable ||
                            (LiteNativeBuild.showsOwnerReview && session.registration == .confirmed && returnToCapture == nil) {
                    Text(session.presentationSignInStatus(session.message, locale: locale)).font(.footnote)
                } else if session.registration == .checking {
                    ProgressView()
                } else if session.registration == .required {
                    Text(copy("登入即可使用個人服務，研究上傳可另外選擇。"))
                }
                if LiteNativeBuild.showsOwnerReview && session.registration == .required {
                    Button(copy("準備本人裝置登記識別碼")) { Task { await session.prepareOwnerEnrollment() } }
                        .disabled(session.registering)
                    if let digest = session.preparedEnrollmentKeyID {
                        Text(copy("請將這個登記識別碼私下交給自己的 Mac，待登記時段確認後再核對裝置登記。"))
                        Text(verbatim: digest).font(.footnote.monospaced()).textSelection(.enabled)
                        ShareLink(item: digest) { Text(copy("分享裝置登記識別碼")) }
                    }
                    Button(copy("核對裝置登記（不傳照片）")) { Task { await session.registerDevice() } }
                        .disabled(session.registering)
                } else if !session.preparingAccount,
                          session.registration == .confirmed || (!LiteNativeBuild.showsOwnerReview && session.registration == .required),
                          session.purchaseObservationAccount == nil {
                    LiteAppleSignInButton(identifier: "lite.settings.signIn", identity: session.identity) { review in
                        if returnToCapture != nil { captureSignIn = .signIn(review) }
                        else { Task { signInStatus = await session.signInFromSettings(replacing: review) } }
                    }.disabled(session.registering)
                } else if session.registration == .pending, returnToCapture != nil {
                    Button(copy("續接裝置登記並以 Apple 登入")) { captureSignIn = .resumeRegistration }
                        .disabled(session.registering || session.preparingAccount)
                        .accessibilityIdentifier("lite.capture.resumeSignIn")
                } else if session.registration == .pending {
                    Button(copy("續接裝置登記")) { Task { signInStatus = nil; await session.registerDevice(resumePending: true) } }
                        .disabled(session.registering)
                } else if session.registration == .unreadable {
                    Button(copy("檢查手機上的登記資料")) { Task { signInStatus = nil; await session.checkExistingRegistration() } }
                        .disabled(session.registering)
                        .accessibilityIdentifier("lite.settings.checkLocalRegistration")
                }
                if returnToCapture == nil, session.registration == .confirmed, !session.preparingAccount, let account = try? session.accountView() {
                    NavigationLink(copy("服務帳號與刪除")) { account }
                } else if returnToCapture == nil, LiteNativeBuild.showsOwnerReview, session.registration == .required {
                    Text(copy("可先查看方案。完成裝置登記後，可登入服務帳號使用訂閱或恢復購買。"))
                }
            }
            if returnToCapture == nil, LiteNativeBuild.showsOwnerReview {
                NavigationLink(LiteNativePurchaseView.title(canCapture: canCapture, locale: locale)) { LiteNativePurchaseView(session: session) }
            }
            Text(copy("拍攝後可自行選擇個人雲端辨識。使用個人服務或恢復購買不會開啟研究上傳。"))
                .font(.footnote).foregroundStyle(.secondary)
        }.navigationTitle(copy("個人服務"))
        .task(id: captureSignIn) {
            guard let action = captureSignIn, let returnToCapture else { return }
            switch action {
            case .signIn(let review):
                signInStatus = await session.signInFromSettings(replacing: review, returnToCapture: returnToCapture)
            case .resumeRegistration:
                signInStatus = await session.signInFromSettings(resumePending: true, returnToCapture: returnToCapture)
            }
            captureSignIn = nil
        }
        .task {
            signInStatus = nil
            await session.checkExistingRegistration()
        }
    }
}

/// Existing saved records provide durable RGB-D before the first service request.
/// Opening this view only reads the local journal; transmission needs a button.
/// Owner QA only. No automatic lookup on navigation, foreground, or sign-in.
struct LiteOwnerReceiptCheck: View {
    let record: LiteServiceRecord
    let service: LiteServiceClient
    @ObservedObject var identity: LiteAccountIdentityStore
    var compareSaved: (@MainActor () async throws -> Void)? = nil
    @Environment(\.locale) private var locale
    @State private var request: Task<Void,Never>?
    @State private var response: String?
    private var copy: LiteCaptureCopy { LiteCaptureCopy(locale:locale) }

    var body: some View {
        if LiteNativeBuild.showsOwnerReview && record.note == "confirmed" &&
            record.next == "none" && record.expectedAccount != nil && record.reply?.state == "completed" {
            VStack(alignment:.leading,spacing:6) {
                Button {
                    guard request == nil else { return }
                    response = nil
                    let start = identity.generation
                    request = Task { @MainActor in
                        defer { if !Task.isCancelled { request = nil } }
                        let message: String
                        do {
                            switch await identity.readRecognitionAccess() {
                            case .available: break
                            case .signedOut: throw LiteReceiptCheckFailure.signIn
                            case .checking, .unavailable: throw LiteReceiptCheckFailure.unavailable
                            }
                            guard start == identity.generation, !Task.isCancelled else { return }
                            if let compareSaved {
                                try await compareSaved()
                            } else {
                                try await service.compareStoredReceipt(record)
                            }
                            message = "雲端收據與手機保存的原始辨識結果相符。手繪圈選不變。"
                        } catch LiteReceiptCheckFailure.expired {
                            message = "雲端結果已過期。手機上的圈選仍保留。"
                        } catch is LiteRecognitionAccountMismatch {
                            message = "請用原本的個人服務帳號登入後再核對。"
                        } catch LiteReceiptCheckFailure.signIn {
                            message = "請用原本的個人服務帳號登入後再核對。"
                        } catch LiteReceiptCheckFailure.mismatch {
                            message = "雲端結果與手機紀錄不一致，已保留手機原紀錄。"
                        } catch {
                            message = "暫時無法核對雲端結果，已保留手機原紀錄。"
                        }
                        if !Task.isCancelled && start == identity.generation { response = message }
                    }
                } label: {
                    HStack {
                        if request != nil { ProgressView() }
                        Text(copy.text(request == nil ? "核對雲端收據（不傳照片）" : "正在核對雲端收據…"))
                    }
                }
                .disabled(request != nil)
                .accessibilityIdentifier("lite.owner.compareReceipt")
                if let response {
                    Text(copy.text(response)).font(.footnote).accessibilityIdentifier("lite.owner.receiptResult")
                }
            }
            .onChange(of: identity.generation) { _, _ in reset() }
            .onChange(of: record) { _, _ in reset() }
            .onDisappear { reset() }
        }
    }
    private func reset() {
        request?.cancel()
        request = nil
        response = nil
    }
}


struct LiteSavedServiceView: View {
    let recordID: String
    @ObservedObject var records: LiteStore
    @ObservedObject var session: LiteNativeSession
    @State private var result: LiteServiceRecord?
    @State private var busy = false
    @State private var reviewed = false
    @State private var failureMessage: String?
    @Environment(\.locale) private var locale
    private var record: LiteRecord? { records.records.first { $0.id == recordID } }
    private var jpeg: Data? { record.flatMap { records.images.rawBytes($0.imageName) } }
    private func reload() async {
        do {
            let id = try LiteNativeSession.captureID(recordID: recordID)
            result = try await session.service.storedIfPresent(id); reviewed = true; failureMessage = nil
        } catch { reviewed = false; failureMessage = "服務紀錄無法讀取；原檔保留，未建立新辨識。" }
    }
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Text("僅供內部服務驗收").font(.headline)
                Text("按下送出才會傳送這筆已保存的照片供辨識，可能使用服務額度。原面積、圈選、深度與研究同意不變；結果另存服務紀錄，不表示已送入研究庫。")
                if session.registration != .confirmed {
                    Text("請先到設定的「服務登入、訂閱與刪帳」核對裝置登記。已保存的結果仍可查看。")
                        .font(.footnote)
                }
                if let result {
                    LiteServiceStatusView(record: result, client: session.service,
                        loadJPEG: { _ in await MainActor.run { jpeg } }, onRecord: { self.result = $0 })
                        .disabled(session.registration != .confirmed)
                    if LiteNativeBuild.showsOwnerReview, reviewed, !records.needsReload, record != nil,
                       result.captureID == (try? LiteNativeSession.captureID(recordID: recordID)) {
                        LiteOwnerReceiptCheck(record: result, service: session.service, identity: session.identity)
                            .id(result.operation).disabled(busy || session.registration != .confirmed)
                    }
                    if let answer = result.reply?.result {
                        LiteSavedServicePreview(journal: result, answer: answer, images: records.images,
                                                name: record?.imageName)
                            .id([result.captureID, String(result.revision), record?.imageName ?? ""])
                    }
                }
                if let action = LiteNativeSession.SavedRecordAction(displayed: result) {
                    let displayed = result
                    LiteRecognitionRetryButton(record: displayed, title: LiteCaptureCopy(locale: locale).text(action.rawValue)) {
                        guard !busy, let jpeg else { return }; busy = true
                        Task { @MainActor in
                            defer { busy = false }
                            do {
                                result = try await session.performSavedRecordAction(recordID: recordID, displayed: displayed, jpeg: jpeg)
                                failureMessage = nil
                            } catch is LiteRecognitionAccountMismatch {
                                failureMessage = LiteRecognitionAccountMismatch.message
                            } catch { failureMessage = "無法核對這筆服務紀錄。請先重讀本機服務紀錄。" }
                        }
                    }.buttonStyle(.borderedProminent)
                        .disabled(session.registration != .confirmed || busy || !reviewed || records.needsReload ||
                                  record.map { records.images.exists($0.imageName) } != true)
                }
                if busy { ProgressView() }
                if let failureMessage { Text(LiteCaptureCopy(locale: locale).message(failureMessage)).foregroundStyle(.orange) }
                Button("重讀本機服務紀錄（不連網）") { Task { await reload() } }.disabled(busy)
            }.padding()
        }.navigationTitle("服務辨識驗收").task {
            await reload()
            await session.checkExistingRegistration()
        }
    }
}

extension ImageLoadQueue {
    func verifiedServiceImage(journal: LiteServiceRecord, store: LocalImageStore, name: String) -> UIImage? {
        guard !Task.isCancelled, journal.note == "confirmed", (try? journal.validate()) != nil else { return nil }
        return autoreleasepool {
            guard let bytes = store.rawBytes(name), let size = try? LiteServiceBytes.imageSize(bytes),
                  size.0 == journal.width, size.1 == journal.height,
                  LiteServiceBytes.hash(bytes) == journal.imageSHA256 else { return nil }
            return UIImage(data: bytes)
        }
    }
}

struct LiteSavedServicePreview: View {
    @Environment(\.locale) private var locale
    private var copy: LiteHistoryCopy { LiteHistoryCopy(locale: locale) }
    let journal: LiteServiceRecord
    let answer: LiteServiceResult
    let images: LocalImageStore
    let name: String?
    @State private var image: UIImage?
    @State private var checked = false

    var body: some View {
        Group {
            if let image {
                LitePreview(image: image, polys: answer.wound_polygons.map { $0.map { $0.map(Int.init) } },
                            imageW: answer.image_w, imageH: answer.image_h)
                Text(copy.text("雲端圈選僅供對照，紀錄中的手繪與面積不變。"))
            } else if checked {
                Text(copy.text("無法核對原照片，這次不顯示服務圈選。原紀錄與辨識回執保留。"))
            } else {
                ProgressView(copy.text("正在核對原照片…"))
            }
        }.task {
            if let name {
                let verified = await ImageLoadQueue.shared.verifiedServiceImage(journal: journal, store: images, name: name)
                guard !Task.isCancelled else { return }
                image = verified
            }
            checked = true
        }
    }
}
