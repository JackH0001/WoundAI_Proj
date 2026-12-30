import SwiftUI

/// A server snapshot for one signed-in account, not the research installation quota.
struct LitePersonalBalance: Decodable, Equatable {
    static let path = "/api/v1/lite/service/balance"
    let v, as_of, resets_at, used, pending, limit, remaining: Int
    let account_sha256: String
    let attempt_limit_reached: Bool
    enum Plan: String, Decodable { case free, plus }
    let plan: Plan
    let plusLimit: Int?

    func validate(account: String, at date: Date) throws {
        let now = date.timeIntervalSince1970
        guard v == 1, LiteServiceBytes.hex(account), account_sha256 == account,
              (0...253402214399).contains(as_of), Double(as_of) <= now + 60,
              resets_at == (as_of / 86400 + 1) * 86400, now < Double(resets_at), now < Double(as_of) + 300,
              limit > 0, used >= 0, (0...30).contains(pending),
              remaining == max(0, max(0, limit - used) - pending) else { throw LiteAccountFailure.invalid }
    }

    func availabilityMessage(locale: Locale) -> String {
        let available: String
        if attempt_limit_reached {
            available = LiteServiceCopy.text("今日辨識嘗試已達上限", locale: locale)
        } else if remaining > 0 {
            available = LiteServiceCopy.format("今天還可辨識 %@ 次", locale: locale, String(remaining))
        } else if pending > 0 {
            available = LiteServiceCopy.text("目前沒有可用次數。", locale: locale)
        } else {
            available = LiteServiceCopy.text("今天的辨識額度已用完。", locale: locale)
        }
        // A balance is account-wide. It cannot tell us which photo ran or whether it succeeded.
        guard pending > 0 else { return available }
        let split = LiteServiceCopy.format("已用 %@ 次，預留 %@ 次。預留不代表辨識成功。",
                                           locale: locale, String(used), String(pending))
        return available + "\n" + split
    }

    var waitingForReservedUses: Bool {
        remaining == 0 && used < limit && pending > 0 && !attempt_limit_reached
    }

    var canGainUsesWithPlus: Bool {
        guard plan == .free, let plusLimit else { return false }
        return used >= limit && used < plusLimit && pending == 0 && remaining == 0 && !attempt_limit_reached
    }

    var expiresAt: Date {
        Date(timeIntervalSince1970: min(Double(resets_at), Double(as_of) + 300))
    }

    func isFresh(at date: Date) -> Bool {
        let now = date.timeIntervalSince1970
        return now >= Double(as_of) - 60 && now < expiresAt.timeIntervalSince1970
    }

    // Bound reuse by server time as well as elapsed time in the current app.
    // Avoid the renewal window even if the account generation did not change.
    func canReuseForDisplay(at date: Date, session: LiteAccountSession) -> Bool {
        let now = date.timeIntervalSince1970
        return remaining > 0 && pending == 0 && !attempt_limit_reached
            && account_sha256 == session.account_sha256 && isFresh(at: date)
            && now >= Double(as_of) && now < Double(as_of) + 30
            && now < Double(session.expires_at) - 60
    }

    static func fetch(context: LiteDeletionContext, transport: any LiteAuthenticatedTransport,
                      now: @escaping () -> Date) async throws -> Self {
        try context.validate()
        guard let origin = URL(string: context.origin), try await transport.installation() == context.installation
        else { throw LiteAccountFailure.conflict }
        let url = origin.appendingPathComponent(String(path.dropFirst()))
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(["anon_id":context.installation, "account_sha256":context.account])
        let (data, response) = try await transport.send(request, installation: context.installation)
        guard response.url == url, data.count <= 2048,
              try await transport.installation() == context.installation else { throw LiteAccountFailure.unavailable }
        if LiteAppVerificationFailure.matches(response, body: data) { throw LiteAppVerificationFailure.rejected }
        if let wait = LiteServiceBudgetWait(response: response, data: data, now: now()) { throw wait }
        if let denial = LiteTestAccessDenial.match(response, body: data) { throw denial }
        guard response.statusCode == 200 else { throw LiteAccountFailure.unavailable }
        let value = try JSONDecoder().decode(Self.self, from: data)
        try value.validate(account: context.account, at: now())
        return value
    }
}

extension LitePersonalBalance {
    private enum Keys: String, CodingKey {
        case v, as_of, resets_at, used, pending, limit, remaining, account_sha256, attempt_limit_reached, plan
        case plusLimit = "plus_limit"
    }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: Keys.self)
        let v = try fields.decode(Int.self, forKey: .v)
        let limit = try fields.decode(Int.self, forKey: .limit)
        let plan: Plan
        let plusLimit: Int?
        if fields.contains(.plan) {
            // An explicit null or unknown plan must not revive the legacy fallback.
            plan = try fields.decode(Plan.self, forKey: .plan)
            if fields.contains(.plusLimit) {
                let total = try fields.decode(Int.self, forKey: .plusLimit)
                guard total > 0, plan != .plus || total == limit else { throw LiteAccountFailure.invalid }
                plusLimit = total
            } else {
                // The plan is known, but another allowance cannot be promised.
                plusLimit = nil
            }
        } else {
            // A pre-plan v1 server could only issue free2-plus10 balances.
            guard v == 1, !fields.contains(.plusLimit) else { throw LiteAccountFailure.invalid }
            switch limit {
            case 2: plan = .free
            case 10: plan = .plus
            default: throw LiteAccountFailure.invalid
            }
            plusLimit = 10
        }
        self.init(v: v, as_of: try fields.decode(Int.self, forKey: .as_of),
                  resets_at: try fields.decode(Int.self, forKey: .resets_at),
                  used: try fields.decode(Int.self, forKey: .used),
                  pending: try fields.decode(Int.self, forKey: .pending),
                  limit: limit, remaining: try fields.decode(Int.self, forKey: .remaining),
                  account_sha256: try fields.decode(String.self, forKey: .account_sha256),
                  attempt_limit_reached: try fields.decode(Bool.self, forKey: .attempt_limit_reached),
                  plan: plan, plusLimit: plusLimit)
    }
}

/// The timer only reveals the manual retry. It never sends a request itself.
struct LiteBalanceRetryNotice<Retry: View>: View {
    let deadline: Date
    @ViewBuilder let retry: () -> Retry
    @Environment(\.locale) private var locale
    @State private var reached: Date?

    static func message(deadline: Date, locale: Locale) -> String {
        let when = Date.FormatStyle(date: .numeric, time: .standard).locale(locale).format(deadline)
        return LiteServiceCopy.format("查詢次數較多，請在 %@ 後再查詢方案與額度。", locale: locale, when)
    }

    var body: some View {
        Group {
            if reached == deadline {
                retry()
            } else {
                Text(Self.message(deadline: deadline, locale: locale))
                    .font(.footnote).accessibilityIdentifier("lite.balance.wait")
            }
        }
        .task(id: deadline) {
            // A one-shot TimelineView update can be deferred inside the tab.
            // Re-evaluate the wall clock when waking, including after suspension.
            do {
                while !Task.isCancelled {
                    let remaining = deadline.timeIntervalSinceNow
                    if remaining <= 0 { reached = deadline; return }
                    try await Task.sleep(for: .seconds(remaining))
                }
            } catch { return }
        }
    }
}

/// An account-level balance cannot identify a photo. Only a locally accepted
/// operation for the same session, installation and UTC day can appear here.
struct LitePendingCaptureScope: Equatable {
    let balance: LitePersonalBalance
    let account: LiteNativeSession.PurchaseAccount
    let context: LiteDeletionContext

    @MainActor func isCurrent(in session: LiteNativeSession) -> Bool {
        session.purchaseObservationAccount == account && context.origin == session.origin.absoluteString
            && context.account == balance.account_sha256 && balance.waitingForReservedUses
            && balance.isFresh(at: session.identity.now())
    }

    func contains(_ record: LiteServiceRecord) -> Bool {
        guard record.accountSHA256 == context.account, record.origin == context.origin,
              record.installation == context.installation, record.day == balance.as_of / 86400,
              ["run", "status"].contains(record.next), let reply = record.reply,
              let receipt = reply.receipt, receipt.operation == record.operation,
              receipt.day == record.day else { return false }
        return (reply.state == "ready" && receipt.outcome == "reserved")
            || (reply.state == "pending" && receipt.outcome == "running")
    }
}

extension LiteServiceRecord {
    /// A service wait on this photo should not immediately trigger another automatic read.
    /// Never interpret a personal quota limit as a service outage.
    func capacityDeadline(at date: Date) -> Date? {
        let delay = retryAt - date.timeIntervalSince1970
        guard (note == "capacity" && next != "none") || (canResubmit && serviceBudget == true),
              delay > 0, delay <= maximumRetryDelay else { return nil }
        return Date(timeIntervalSince1970: retryAt)
    }

    /// Only stable photos can display a recent positive allowance. An in-flight job,
    /// a hold or an ambiguous result needs a fresh read, even on a foreground return.
    func permitsRecentAllowance(at date: Date) -> Bool {
        guard retryAt <= date.timeIntervalSince1970, attemptLimitReached != true, successQuotaState != .pending,
              !requiresManualStatusCheck, lastRequestWasOffline != true,
              resubmitRequested != true else { return false }
        switch (note, next) {
        case ("local", "prepare"):
            return operation == captureID && day == nil && reply == nil && requestDigest == nil
                && accountSHA256 == nil && (recoveryHistory?.isEmpty ?? true)
        case ("confirmed", "none"):
            return reply?.state == "completed" && reply?.receipt?.operation == operation
        default: return false
        }
    }
}

/// Only controls the measurement screen's automatic balance read. A completed
/// result still needs local account checks and a durable outline write before
/// the next account-status request can take the identity store's busy slot.
enum LiteAllowanceCaptureChange: Equatable {
    case applying
    case changed(operation: String?, revision: Int?)
    indirect case running(LiteServiceRecord)

    init(record: LiteServiceRecord?, busy: Bool) {
        if busy, record?.note == "confirmed" {
            self = .applying
            return
        }
        guard var pending = record, pending.note == "pending", pending.next == "status",
              pending.expectedAccount != nil, pending.reply?.state == "pending",
              pending.reply?.receipt?.outcome == "running", !pending.pausesAutomaticReads,
              pending.attemptLimitReached != true, pending.successQuotaState == nil,
              pending.serviceBudget != true, pending.resubmitRequested != true else {
            self = .changed(operation: record?.operation, revision: record?.revision)
            return
        }
        // Same validated running receipt. A poll only moves its retry time and
        // journal revision. Never mutate the persisted record or its deadline.
        pending.revision = 0
        pending.retryAt = 0
        self = .running(pending)
    }
}


/// The measurement tab reads the personal allowance only for its current signed-in session.
struct LiteMeasureAllowanceView: View {
    @Environment(\.liteRearLiDARAvailable) private var canCapture
    @Environment(\.locale) private var locale
    @Environment(\.scenePhase) private var phase
    @ObservedObject private var session: LiteNativeSession
    @ObservedObject private var identity: LiteAccountIdentityStore
    @ObservedObject private var purchases: LiteNativePurchaseStore
    let operation: String?
    let operationRevision: Int?

    @ObservedObject var measure: LiteMeasureVM
    @ObservedObject var store: LiteStore

    init(session: LiteNativeSession, measure: LiteMeasureVM, store: LiteStore) {
        self.measure = measure
        self.store = store
        let record = measure.serviceResult
        self.session = session
        self.identity = session.identity
        self.purchases = session.purchases
        operation = record?.operation
        operationRevision = record?.revision
    }

    private struct Query: Equatable {
        let account: LiteNativeSession.PurchaseAccount?
        let capture: LiteAllowanceCaptureChange
        let purchases: Int, refresh: Int
    }
    @State private var refresh = 0
    private var captureWait: Date? {
        guard let record = measure.serviceResult, record.operation == operation,
              record.revision == operationRevision else { return nil }
        return record.capacityDeadline(at: identity.now())
    }
    private var refreshDeadline: Date? {
        [session.balanceRetryDeadline, captureWait].compactMap { $0 }.max()
    }
    @State private var checked: Query?
    @State private var requestedRefresh = 0
    @State private var reused = false
    @State private var balance: LitePersonalBalance?
    @State private var captureChanged = false
    @State private var accessDenial: LiteTestAccessDenial?
    private var query: Query {
        Query(account: phase == .active ? session.purchaseObservationAccount : nil,
              capture: LiteAllowanceCaptureChange(record: measure.serviceResult, busy: measure.busy),
              purchases: purchases.confirmedUpdates, refresh: refresh)
    }
    private var copy: LiteResearchCopy { LiteResearchCopy(locale: locale) }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if phase != .active {
                EmptyView()
            } else if query.account == nil {
                NavigationLink(LiteCaptureCopy(locale: locale).text("個人服務登入")) { LiteNativeSessionView(session: session) }
            } else {
                Text(copy.text("今日個人辨識額度")).font(.subheadline.weight(.semibold))
                if captureChanged {
                    Text(LiteServiceCopy.text("目前無法開啟這筆待確認的拍攝，請查看最新額度與本機拍攝清單。", locale: locale))
                        .font(.footnote)
                }
                if checked != query {
                    ProgressView(copy.text("正在核對…"))
                } else if let deadline = refreshDeadline {
                    LiteBalanceRetryNotice(deadline: deadline) { refreshButton }
                } else if let accessDenial {
                    Text(LiteServiceCopy.text(accessDenial.balanceMessage, locale: locale)).font(.footnote)
                        .accessibilityIdentifier("lite.measure.accessDenied")
                    refreshButton
                } else if let balance, balance.isFresh(at: Date()) {
                    Text(balance.availabilityMessage(locale: locale))
                        .accessibilityIdentifier("lite.measure.allowance")
                    if balance.waitingForReservedUses, let account = query.account {
                        pendingCaptures(balance: balance, account: account)
                    }
                    if canCapture && purchases.supportsNewSubscriptions && balance.canGainUsesWithPlus {
                        NavigationLink(LiteServiceCopy.text("Plus 方案與價格", locale: locale)) {
                            LiteNativePurchaseView(session: session)
                        }.accessibilityIdentifier("lite.measure.plus")
                    }
                    if balance.pending > 0 || balance.attempt_limit_reached || balance.remaining == 0 {
                        Text(copy.format("額度重置時間：%@", copy.date(Date(timeIntervalSince1970: Double(balance.resets_at)))))
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    if reused {
                        Text(copy.format("核對於 %@；%@ 重置。",
                                         copy.date(Date(timeIntervalSince1970: Double(balance.as_of)), includesDate: false),
                                         copy.date(Date(timeIntervalSince1970: Double(balance.resets_at)))))
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    if balance.pending > 0 || reused { refreshButton }
                } else {
                    Text(copy.text("今日額度尚未確認。")).font(.footnote)
                    refreshButton
                }
            }
        }
        .onChange(of: query.account) { _, _ in captureChanged = false }
        .task(id: query) {
            let request = query
            balance = nil
            checked = nil
            accessDenial = nil
            guard request.account != nil, request.account?.generation == identity.generation,
                  request.capture != .applying else { return }
            if captureWait != nil {
                checked = request
                return
            }
            let record = measure.serviceResult
            let explicitRefresh = request.refresh != requestedRefresh
            requestedRefresh = request.refresh
            // A foreground change is not consent to retry an unavailable query.
            // Leave the balance unknown until the user refreshes it or the job settles.
            if !explicitRefresh && record?.pausesAutomaticReads == true {
                checked = request
                return
            }
            let automatic = !explicitRefresh && !captureChanged
                && !measure.serviceUnreadable && !measure.draftNeedsReload
                && record?.operation == operation && record?.revision == operationRevision
                && (record?.permitsRecentAllowance(at: identity.now()) ?? true)
            let reply: (value: LitePersonalBalance, reused: Bool)
            do { reply = try await session.measurementBalance(automatic: automatic) }
            catch {
                guard !Task.isCancelled, query == request else { return }
                accessDenial = error as? LiteTestAccessDenial
                checked = request
                return
            }
            guard !Task.isCancelled, query == request else { return }
            checked = request
            reused = reply.reused
            let result = reply.value
            balance = result
            // Expire on the UTC boundary or at the snapshot's freshness limit, without polling.
            do { try await Task.sleep(for: .seconds(max(0, result.expiresAt.timeIntervalSinceNow))) }
            catch { return }
            if !Task.isCancelled, query == request { balance = nil }
        }
    }

    private struct CaptureQuery: Equatable {
        let balance: LitePersonalBalance
        let account: LiteNativeSession.PurchaseAccount
        let drafts: [LiteCaptureDraftSummary]
    }
    private struct Match: Identifiable {
        let draft: LiteCaptureDraftSummary
        let operation: String
        var id: String { draft.id }
    }
    @State private var matchedQuery: CaptureQuery?
    @State private var matchedScope: LitePendingCaptureScope?
    @State private var matches: [Match] = []

    private func pendingCaptures(balance: LitePersonalBalance, account: LiteNativeSession.PurchaseAccount) -> some View {
        let request = CaptureQuery(balance: balance, account: account,
                                   drafts: measure.pendingCaptures.filter { $0.id != measure.draft?.id })
        let title = LiteServiceCopy.text("查看本機待確認的拍攝", locale: locale)
        return VStack(alignment: .leading) {
            if matchedQuery == request, let scope = matchedScope, scope.isCurrent(in: session) {
                if matches.count == 1, let item = matches.first {
                    Button(title) { open(item, scope: scope) }
                        .accessibilityIdentifier("lite.measure.resumePendingCapture")
                } else if matches.count > 1 {
                    LiteDraftPicker(
                        title: title, identifier: "lite.measure.resumePendingCapture",
                        choices: LiteDraftChoice.list(measure.pendingCaptures, matching: matches.map(\.draft)),
                        captures: session.captures
                    ) { draft in
                        guard matchedQuery == request, scope.isCurrent(in: session),
                              let item = matches.first(where: { $0.draft == draft }) else { return }
                        open(item, scope: scope)
                    }
                }
            }
        }
        .disabled(measure.busy || store.needsReload || measure.hasUnstoredCapture)
        .task(id: request) {
            matchedQuery = nil
            guard !request.drafts.isEmpty, let context = try? await identity.savedResearchContext() else { return }
            let scope = LitePendingCaptureScope(balance: balance, account: account, context: context)
            guard scope.isCurrent(in: session) else { return }
            var found: [Match] = []
            for draft in request.drafts {
                guard !Task.isCancelled else { return }
                guard let id = try? LiteNativeSession.captureID(recordID: draft.id),
                      let record = try? await session.service.storedIfPresent(id), scope.contains(record) else { continue }
                found.append(Match(draft: draft, operation: record.operation))
            }
            guard !Task.isCancelled, scope.isCurrent(in: session) else { return }
            matches = found
            matchedScope = scope
            matchedQuery = request
        }
    }

    private func open(_ item: Match, scope: LitePendingCaptureScope) {
        Task {
            let opened = await measure.restoreDraft(item.id, in: store, pending: scope, operation: item.operation)
            captureChanged = !opened && query.account == scope.account
            if captureChanged { refresh += 1 }
        }
    }

    private var refreshButton: some View {
        Button(copy.text("核對今日額度")) { captureChanged = false; refresh += 1 }
            .accessibilityIdentifier("lite.measure.refreshAllowance")
    }
}

struct LitePersonalBalanceView: View {
    @Environment(\.locale) private var locale
    private var copy: LiteResearchCopy { LiteResearchCopy(locale: locale) }
    @ObservedObject private var session: LiteNativeSession
    @ObservedObject private var identity: LiteAccountIdentityStore
    @Environment(\.scenePhase) private var phase
    @State private var value: LitePersonalBalance?
    @State private var verifiedGeneration: Int?
    @State private var denial: LiteTestAccessDenial?
    @State private var currentRead: UUID?
    @State private var message: String?
    @State private var signInFeedback: String?

    init(session: LiteNativeSession) {
        self.session = session
        self.identity = session.identity
    }

    var body: some View {
        Form {
            Section(copy.text("今日個人辨識額度")) {
                if phase != .active || session.preparingAccount {
                    ProgressView(copy.text("正在核對…"))
                } else if session.purchaseObservationAccount == nil {
                    if session.registration == .confirmed, let signInFeedback, signInFeedback != "已登入個人服務。" {
                        Text(session.presentationSignInStatus(signInFeedback, locale: locale))
                            .accessibilityIdentifier("lite.quota.signInStatus")
                    } else {
                        Text(copy.text("登入個人帳號後，可核對今天還能辨識幾次。"))
                    }
                    if session.registration == .confirmed {
                        LiteAppleSignInButton(identifier: "lite.quota.signIn", identity: identity) { review in
                            Task { signInFeedback = await session.signInFromSettings(replacing: review) }
                        }.disabled(session.registering || identity.busy)
                        // An interrupted confirmation may need the original sign-in
                        // checked. Keep that action available across page re-entry.
                        if let account = try? session.accountView() {
                            NavigationLink(LiteServiceCopy.text("服務帳號與刪除", locale: locale)) { account }
                                .accessibilityIdentifier("lite.quota.account")
                        }
                    } else {
                        NavigationLink(LiteCaptureCopy(locale: locale).text("個人服務登入")) {
                            LiteNativeSessionView(session: session)
                        }.accessibilityIdentifier("lite.quota.signIn")
                    }
                } else if let deadline = session.balanceRetryDeadline {
                    LiteBalanceRetryNotice(deadline: deadline) { checkButton }
                } else {
                    balanceDetails
                    checkButton
                }
                Text(copy.text("個人服務與研究上傳分開計算。核對額度不傳照片，也不會預留或扣除辨識次數。"))
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
        .navigationTitle(copy.text("個人辨識額度"))
        .task {
            // TabView retains this page while the user is working on a photo. Never
            // restore the old number or start a network request just for switching tabs.
            guard phase == .active, let previous = verifiedGeneration,
                  previous == identity.generation, currentRead == nil, value == nil else { return }
            let id = UUID()
            currentRead = id
            let recent = try? await session.recentBalanceForDisplay()
            guard currentRead == id else { return }
            currentRead = nil
            guard !Task.isCancelled, phase == .active, previous == identity.generation else { return }
            value = recent
        }
        .onDisappear { invalidateRead() }
        .onChange(of: identity.generation) { _, _ in
            invalidateRead()
            verifiedGeneration = nil
            denial = nil
            message = nil
        }
        .onChange(of: phase) { _, state in
            if state != .active { invalidateRead(); verifiedGeneration = nil }
        }
    }

    private func invalidateRead() {
        currentRead = nil
        value = nil
    }

    private var balanceDetails: some View {
        TimelineView(.periodic(from: .now, by: 15)) { clock in
            if phase == .active, let value, verifiedGeneration == identity.generation, value.isFresh(at: clock.date) {
                LabeledContent(copy.text("可用次數"), value: value.attempt_limit_reached ? copy.text("今日嘗試已達上限") : copy.format("%@ 次", String(value.remaining)))
                LabeledContent(copy.text("每日方案總額"), value: copy.format("%@ 次", String(value.limit)))
                LabeledContent(LiteServiceCopy.text("已用次數", locale: locale), value: copy.format("%@ 次", String(value.used)))
                if value.pending > 0 {
                    LabeledContent(LiteServiceCopy.text("預留次數", locale: locale), value: copy.format("%@ 次", String(value.pending)))
                    Text(LiteServiceCopy.text("預留會暫時減少可用次數，尚未計入已用次數。", locale: locale))
                        .font(.footnote).foregroundStyle(.secondary)
                }
                Text(copy.format("核對於 %@；%@ 重置。", copy.date(Date(timeIntervalSince1970: Double(value.as_of)), includesDate: false), copy.date(Date(timeIntervalSince1970: Double(value.resets_at)))))
                    .font(.footnote).foregroundStyle(.secondary)
            } else if currentRead != nil {
                ProgressView(copy.text("正在核對…"))
            } else if value != nil || verifiedGeneration != nil {
                Text(copy.text("請重新核對目前帳號的今日額度。"))
            } else if let denial {
                Text(LiteServiceCopy.text(denial.balanceMessage, locale: locale))
            } else if let message {
                Text(copy.text(message))
            } else {
                Text(LiteServiceCopy.text("已登入個人服務。", locale: locale))
            }
        }
    }

    private var checkButton: some View {
        Button(copy.text(currentRead == nil ? "核對今日額度" : "正在核對…")) {
            guard currentRead == nil, phase == .active, session.purchaseObservationAccount != nil else { return }
            let id = UUID()
            currentRead = id
            value = nil
            verifiedGeneration = nil
            message = nil
            denial = nil
            let generation = identity.generation
            Task { await refresh(id, generation: generation) }
        }
        .disabled(currentRead != nil || phase != .active).accessibilityIdentifier("personalQuotaCheck")
    }

    @MainActor private func refresh(_ id: UUID, generation start: Int) async {
        defer { if currentRead == id { currentRead = nil } }
        func active() -> Bool { currentRead == id && phase == .active && identity.generation == start }
        guard active() else { return }
        do {
            let balance = try await session.personalBalance(forDisplayWhile: active)
            guard active() else { return }
            value = balance
            verifiedGeneration = start
        } catch let denial as LiteTestAccessDenial {
            guard active() else { return }
            self.denial = denial
        } catch is LiteServiceBudgetWait {
            guard active() else { return }
            message = "今日額度尚未確認。"
        } catch {
            guard active() else { return }
            message = "今日額度尚未確認。請先核對個人服務登入，或稍後再試。"
        }
    }

}
