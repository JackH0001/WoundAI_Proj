import SwiftUI

struct LiteAppleSubscriptionLink: View {
    @Environment(\.locale) private var locale
    private func copy(_ source: String) -> String { LiteServiceCopy.text(source, locale: locale) }
    var body: some View {
        Link(copy("管理 Apple 訂閱"), destination: URL(string: "https://apps.apple.com/account/subscriptions")!)
            .accessibilityIdentifier("lite.billing.manage")
    }
}

/// Mounted on the home screen, including when the offer has never been opened.
struct LitePurchaseObservation: View {
    @ObservedObject private var session: LiteNativeSession
    @ObservedObject private var identity: LiteAccountIdentityStore
    @Environment(\.scenePhase) private var scene

    init(session: LiteNativeSession) {
        self.session = session
        self.identity = session.identity
    }

    private struct AccountCheck: Equatable {
        let registered: Bool, busy: Bool, active: Bool
        let generation: Int
    }

    var body: some View {
        Color.clear
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .task(id: scene) {
                if scene == .active { await session.checkExistingRegistration() }
            }
            .task(id: AccountCheck(registered: session.registration == .confirmed, busy: identity.busy,
                                   active: scene != .background, generation: identity.generation)) {
                await session.trackPurchaseAccess(foreground: scene != .background)
            }
            .task(id: session.preparingAccount ? nil : session.purchaseObservationAccount) {
                let account = session.preparingAccount ? nil : session.purchaseObservationAccount
                await session.purchases.observePurchases(accountToken: account?.token)
            }
            .onDisappear { session.purchases.stopObserving() }
    }
}

enum LiteOfferPlanStatus: Equatable {
    case accessDenied(LiteTestAccessDenial)
    case checking, available(LitePersonalBalance), appleStatusUnknown(LitePersonalBalance), unavailable, appVerificationRequired, expired

    /// The purchase tap may arrive just after the displayed plan expires. Refreshing
    /// only changes what is displayed. A separate tap accepts the refreshed offer.
    @MainActor func handlePurchaseTap(displayed: LitePersonalBalance, at date: Date,
                                      refresh: () -> Void, purchase: () async -> Void) async {
        guard self == .available(displayed), displayed.plan == .free, displayed.isFresh(at: date) else {
            refresh()
            return
        }
        await purchase()
    }

    /// One automatic recheck per visit, account change, transaction update or explicit retry.
    @MainActor static func observe(
        fetch: () async throws -> LitePersonalBalance,
        checkSavedPurchase: () async throws -> Void = {},
        waitUntil: (Date) async throws -> Void = { deadline in
            try await Task.sleep(for: .seconds(max(0, deadline.timeIntervalSinceNow)))
        },
        publish: (Self) -> Void
    ) async {
        for _ in 0..<2 {
            guard !Task.isCancelled else { return }
            publish(.checking)
            do {
                let balance = try await fetch()
                try Task.checkCancellation()
                if balance.plan == .free {
                    do {
                        try await checkSavedPurchase()
                        try Task.checkCancellation()
                        publish(.available(balance))
                    } catch {
                        try Task.checkCancellation()
                        publish(.appleStatusUnknown(balance))
                    }
                } else {
                    publish(.available(balance))
                }
                try await waitUntil(balance.expiresAt)
            } catch let denial as LiteTestAccessDenial {
                if !Task.isCancelled { publish(.accessDenied(denial)) }
                return
            } catch LiteAppVerificationFailure.rejected {
                if !Task.isCancelled { publish(.appVerificationRequired) }
                return
            } catch {
                if !Task.isCancelled { publish(.unavailable) }
                return
            }
        }
        if !Task.isCancelled { publish(.expired) }
    }
}

/// Only a pending payment prompt belongs to this page. Never cancel a transaction
/// already handed to StoreKit when the sheet itself takes the scene out of focus.
struct LiteCheckoutLifetime: ViewModifier {
    @Environment(\.scenePhase) private var phase
    @Binding var pending: UUID?

    func body(content: Content) -> some View {
        content
            .onDisappear { pending = nil }
            .onChange(of: phase) { _, next in
                if next != .active { pending = nil }
            }
    }
}

/// The candidate injects a trusted service bridge. Reading the disclosures needs no service access.
struct LiteNativePurchaseView: View {
    @Environment(\.liteRearLiDARAvailable) private var canCapture
    @ObservedObject var store: LiteNativePurchaseStore
    @ObservedObject private var session: LiteNativeSession
    @ObservedObject private var identity: LiteAccountIdentityStore
    init(session: LiteNativeSession) {
        self.session = session
        self.identity = session.identity
        self.store = session.purchases
    }

    private struct PlanQuery: Equatable {
        let account: LiteNativeSession.PurchaseAccount?
        let confirmedUpdates: Int
        let retry: Int
    }
    @Environment(\.scenePhase) private var phase
    @Environment(\.locale) private var locale
    @State private var pendingCheckout: UUID?
    @State private var plan = LiteOfferPlanStatus.checking
    @State private var finishedInitialPriceCheck = false
    @State private var ownerPreparationNotice: String?
    @State private var recheckForPurchase: LiteNativeSession.PurchaseAccount?
    @State private var restoreFailureGeneration: Int?
    @State private var checked: PlanQuery?
    @State private var retry = 0
    @State private var elapsedWait: Date?
    private var purchaseWait: Date? {
        guard let account = session.purchaseObservationAccount,
              let end = store.budgetDeadline(for: account), end != elapsedWait else { return nil }
        return end
    }
    private var transactionDisabled: Bool { busy || purchaseWait != nil }
    private var query: PlanQuery {
        PlanQuery(account: phase == .active && !session.preparingAccount ? session.purchaseObservationAccount : nil,
                  confirmedUpdates: store.confirmedUpdates, retry: retry)
    }
    private var busy: Bool { identity.busy || session.preparingAccount || session.registering || store.busy }
    private func copy(_ source: String) -> String { LiteServiceCopy.text(source, locale: locale) }

    static func title(canCapture: Bool, locale: Locale) -> String {
        LiteServiceCopy.text(canCapture ? "Plus 方案與價格" : "恢復與管理訂閱", locale: locale)
    }
    private var canSubscribe: Bool { canCapture && store.supportsNewSubscriptions }

    var body: some View {
        let end = purchaseWait
        Group {
            if canSubscribe {
                subscriptionForm
            } else {
                Form {
                    Section {
                        Text(copy(LiteNativePurchaseStore.restoreOnlyMessage))
                            .accessibilityIdentifier("lite.offer.captureRequirement")
                        Text(copy(LiteNativePurchaseStore.restoreInstructions))
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    existingSubscription
                    if let account = session.purchaseObservationAccount {
                        transactionStatus(for: account)
                    } else if let activity = store.activity {
                        ProgressView(copy(activity.progress)).accessibilityIdentifier("lite.offer.transactionProgress")
                    } else if session.preparingAccount {
                        ProgressView(copy("正在恢復既有訂閱…")).accessibilityIdentifier("lite.offer.transactionProgress")
                    } else if let hint = store.restoreSignInHint {
                        Text(copy(hint)).accessibilityIdentifier("lite.offer.restoreSignInAgain")
                    } else if restoreFailureGeneration == identity.generation {
                        Text(session.presentationPurchasePreparation(locale: locale))
                            .accessibilityIdentifier("lite.offer.preparationStatus")
                    }
                }
                .navigationBarTitleDisplayMode(.inline)
            }
        }
        .navigationTitle(Self.title(canCapture: canSubscribe, locale: locale))
        .modifier(LiteCheckoutLifetime(pending: $pendingCheckout))
        .task(id: end) {
            // A one-shot TimelineView can miss the deadline inside Form. Wake the
            // entire page together and leave the retry to the account holder.
            guard let end else { return }
            do {
                while !Task.isCancelled {
                    let remaining = end.timeIntervalSinceNow
                    if remaining <= 0 { elapsedWait = end; return }
                    try await Task.sleep(for: .seconds(remaining))
                }
            } catch { return }
        }
    }

    private var subscriptionForm: some View {
        Form {
            Section(copy("每月自動續訂")) {
                Text(copy("Plus 每天共 10 次辨識，可同時追蹤 5 處傷口。"))
                if let offer = store.offer {
                    Text(verbatim: offer.name)
                        .font(.headline).accessibilityIdentifier("lite.offer.productTitle")
                    Text(LiteServiceCopy.format("%@／月", locale: locale, offer.displayPrice))
                        .font(.title2.weight(.semibold)).accessibilityIdentifier("lite.offer.price")
                    Text(copy("每月自動續訂，可在 Apple 訂閱設定取消。購買會綁定目前的服務帳號。")).font(.footnote)
                } else if store.loadingOffer || !finishedInitialPriceCheck {
                    ProgressView(copy("正在讀取 Apple 的商品與價格…"))
                } else {
                    Text(copy("目前沒有可顯示的 Apple 月費。請重新讀取價格。"))
                        .font(.footnote).accessibilityIdentifier("lite.offer.priceUnavailable")
                    Button(copy("重新讀取 Apple 商品")) { Task { await store.loadOffer() } }
                        .disabled(busy).accessibilityIdentifier("lite.offer.reloadPrice")
                }
                Text(copy("拍攝新的傷口紀錄需使用配備後置 LiDAR 的 iPhone 或 iPad。請先在量測頁確認這部裝置可拍攝，再決定是否訂閱。"))
                    .font(.footnote).accessibilityIdentifier("lite.offer.captureRequirement")

                if let account = session.purchaseObservationAccount {
                    if recheckForPurchase == account {
                        Text(copy("請查看更新後的方案與月費，再決定是否訂閱。"))
                            .font(.footnote).accessibilityIdentifier("lite.offer.recheckForPurchase")
                    }
                    TimelineView(.periodic(from: .now, by: 15)) { clock in
                        if query.account == account, let deadline = session.balanceRetryDeadline {
                            LiteBalanceRetryNotice(deadline: deadline) {
                                Button(copy("重新查詢方案")) { retry += 1 }.disabled(busy)
                            }
                        } else if query.account == account {
                            currentPlan(for: account, at: clock.date)
                        }
                    }
                    transactionStatus(for: account)
                } else {
                    if LiteNativeBuild.showsOwnerReview && session.registration == .required {
                        Text(copy("本人內測首次登記：請將這部裝置的登記識別碼私下傳到自己的 Mac。收到登記時段通知後，再按 Apple 登入。"))
                            .font(.footnote).accessibilityIdentifier("lite.offer.ownerSetup")
                        if let keyID = session.preparedEnrollmentKeyID {
                            ShareLink(item: keyID) { Text(copy("分享裝置登記識別碼")) }
                                .accessibilityIdentifier("lite.offer.shareOwnerID")
                        } else {
                            Button(copy("準備本人裝置登記識別碼")) {
                                Task {
                                    await session.prepareOwnerEnrollment()
                                    ownerPreparationNotice = session.preparedEnrollmentKeyID == nil ? session.message : nil
                                }
                            }.disabled(busy).accessibilityIdentifier("lite.offer.prepareOwnerID")
                            if let ownerPreparationNotice {
                                Text(copy(ownerPreparationNotice)).font(.footnote)
                            }
                        }
                    }
                    if session.registration == .pending {
                        Text(copy("續接裝置登記並以 Apple 登入")).font(.subheadline)
                        LiteAppleSignInButton(identifier: "lite.offer.resumeRegistration", identity: identity) { review in
                            Task { await session.prepareForPurchase(.resumeRegistrationAndSignIn, replacing: review) }
                        }.disabled(busy)
                    } else {
                        LiteAppleSignInButton(identifier: "lite.offer.signIn", identity: identity) { review in
                            Task { await session.prepareForPurchase(.subscribe, replacing: review) }
                        }.disabled(busy)
                    }
                    if let activity = store.activity, activity == .restoring || activity == .recheckingEntitlements {
                        ProgressView(copy(activity.progress)).accessibilityIdentifier("lite.offer.transactionProgress")
                    } else if let hint = store.restoreSignInHint {
                        Text(copy(hint)).accessibilityIdentifier("lite.offer.restoreSignInAgain")
                    } else {
                        Text(session.registration == .pending && !session.preparingAccount && !session.showingRegistrationBudget ? copy(session.message) : session.presentationPurchasePreparation(locale: locale))
                            .accessibilityIdentifier("lite.offer.preparationStatus")
                    }
                    if session.registration == .confirmed, let account = try? session.accountView() {
                        NavigationLink(copy("核對未完成登入或帳號狀態")) { account }
                    }
                }
            }
            existingSubscription
            DisclosureGroup(copy("方案內容")) {
                Text(copy("免費方案每日可成功辨識 2 次。Plus 每日共 10 次，包含當日已使用的次數。")).accessibilityIdentifier("lite.offer.quota")
                Text(copy("免費可同時追蹤 1 處傷口，Plus 每帳戶最多 5 處。每日辨識次數由各處傷口合計。結束追蹤可換另一處，舊時間軸仍可查看及匯出 PDF。"))
                Text(copy("額度每日在 UTC 0 時重算，台灣時間為上午 8 時。處理中的辨識會暫時保留名額。查看已保存的結果不扣次數。"))
                Text(copy("研究上傳由您另行決定。"))
            }.accessibilityIdentifier("lite.offer.details")
            Section(copy("訂閱管理與條款")) { LitePrivacyLink(); LiteTermsLink() }
            LiteNativeSponsorSection(session: session)
        }
        .task {
            await store.loadOffer()
            if !Task.isCancelled { finishedInitialPriceCheck = true }
        }
        .onChange(of: query.account) { _, _ in recheckForPurchase = nil }
        .task(id: query) {
            let requested = query
            guard let account = requested.account else { checked = nil; plan = .checking; return }
            await LiteOfferPlanStatus.observe(fetch: {
                guard query == requested, session.purchaseObservationAccount == account else { throw CancellationError() }
                return try await session.personalBalance()
            }, checkSavedPurchase: {
                try await store.checkSavedAssociation(for: account)
            }, publish: { status in
                guard query == requested, session.purchaseObservationAccount == account else { return }
                checked = requested
                plan = status
            })
        }
    }

    private var existingSubscription: some View {
        Section(copy("既有訂閱")) {
            let resumePending = session.registration == .pending
            let account = session.purchaseObservationAccount
            Button(copy(resumePending ? "續接裝置登記並恢復購買" : "恢復購買")) {
                restoreFailureGeneration = nil
                Task {
                    if let account { await session.restorePurchases(for: account) }
                    else {
                        await session.prepareForPurchase(resumePending ? .resumeRegistrationAndRestore : .restore)
                        let generation = identity.generation
                        if !canSubscribe, await session.accountForRestoreFeedback() == nil, generation == identity.generation {
                            restoreFailureGeneration = generation
                        }
                    }
                }
            }.disabled(transactionDisabled).accessibilityIdentifier("lite.offer.restore")
            // Checking a pending transaction never starts a new purchase or requires LiDAR.
            if let account {
                Button(copy("核對未完成購買")) { Task { await store.reconcile(for: account) } }
                    .disabled(transactionDisabled).accessibilityIdentifier("lite.offer.reconcile")
            }
            LiteAppleSubscriptionLink()
        }
    }

    @ViewBuilder private func transactionStatus(for account: LiteNativeSession.PurchaseAccount) -> some View {
        if let progress = store.activity?.progress {
            ProgressView(copy(progress)).accessibilityIdentifier("lite.offer.transactionProgress")
        } else if !session.preparingAccount, let message = store.presentedMessage(for: account, at: Date(), locale: locale) {
            Text(message).font(.footnote).accessibilityIdentifier("nativePurchaseStatus")
        }
    }

    @ViewBuilder private func currentPlan(for account: LiteNativeSession.PurchaseAccount, at date: Date) -> some View {
        switch checked == query ? plan : .checking {
        case .available(let balance) where balance.isFresh(at: date):
            let review = balance.plan == .free ? store.purchaseReview(for: account, at: date) : nil
            Text(copy(review?.title ?? (balance.plan == .plus ? "目前方案：Plus" : "目前方案：免費")))
                .accessibilityIdentifier("lite.offer.currentPlan")
            if review != nil { Text(copy("服務上次確認的方案：免費")) }
            Text(balance.availabilityMessage(locale: locale))
            if canSubscribe, balance.plan == .free, review == nil, let offer = store.offer {
                Button(LiteServiceCopy.format("以 %@／月訂閱", locale: locale, offer.displayPrice)) {
                    guard phase == .active, pendingCheckout == nil else { return }
                    let tap = UUID()
                    pendingCheckout = tap
                    Task { @MainActor in
                        defer { if pendingCheckout == tap { pendingCheckout = nil } }
                        guard pendingCheckout == tap else { return }
                        // A tap may arrive after the last screen update.
                        guard query.account == account, store.purchaseReview(for: account, at: Date()) == nil else { return }
                        let current = checked == query ? plan : .checking
                        await current.handlePurchaseTap(displayed: balance, at: Date(), refresh: {
                            recheckForPurchase = account
                            if checked == query { retry += 1 }
                        }, purchase: {
                            guard canSubscribe, query.account == account else { return }
                            recheckForPurchase = nil
                            await store.purchase(accepting: offer, for: account) {
                                pendingCheckout == tap
                            }
                        })
                    }
                }
                .buttonStyle(.borderedProminent).disabled(transactionDisabled || store.loadingOffer)
                .accessibilityIdentifier("lite.offer.buy")
            }
        case .appleStatusUnknown(let balance) where balance.isFresh(at: date):
            Text(copy("服務上次確認的方案：免費")).accessibilityIdentifier("lite.offer.currentPlan")
            Text(balance.availabilityMessage(locale: locale))
            Text(copy("未能確認 Apple 的既有訂閱。請稍後再按「恢復購買」。"))
            Button(copy("重新查詢方案")) { retry += 1 }.disabled(busy)
        case .checking, .available, .appleStatusUnknown:
            ProgressView(copy("正在讀取目前方案…"))
        case .accessDenied(let denial):
            Text(copy(denial.balanceMessage)).accessibilityIdentifier("lite.offer.accessDenied")
            Button(copy("重新查詢方案")) { retry += 1 }.disabled(busy)
        case .appVerificationRequired:
            Text(copy(LiteNativePurchaseStore.appUpdateMessage))
            Button(copy("重新查詢方案")) { retry += 1 }.disabled(busy)
        case .unavailable, .expired:
            Text(copy(plan == .expired ? "更新方案即可查看最新額度。" : "暫時無法確認目前方案。"))
            Button(copy("重新查詢方案")) { retry += 1 }.disabled(busy)
        }
    }
}
