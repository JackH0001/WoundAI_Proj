import SwiftUI
import UIKit
import StoreKit

enum LiteNativeBuild {
    #if WOUND_LITE_NATIVE_SANDBOX
    static let includesService = true
    #else
    static let includesService = false
    #endif
    static var showsOwnerReview: Bool {
        includesService && Bundle.main.object(forInfoDictionaryKey: "LiteOwnerReviewEnabled") as? String == "YES"
    }
    static var showsSavedRecordTest: Bool {
        includesService && Bundle.main.object(forInfoDictionaryKey: "LiteSavedRecordTestEnabled") as? String == "YES"
    }
}

/// A store binary runs in both TestFlight and production. This presentation
/// value follows the verified binding. It never grants access or selects a URL.
enum LitePresentationScope: Sendable {
    case local, sandbox, unverified, production

    static var initial: Self {
        #if WOUND_LITE_STORE_DISTRIBUTION
        return .unverified
        #elseif WOUND_LITE_NATIVE_SANDBOX
        return .sandbox
        #else
        return .local
        #endif
    }

    var firstPhotoTitle: String {
        switch self {
        case .sandbox: return "拍攝測試目標"
        case .unverified: return "拍新照片"
        case .local, .production: return "拍攝傷口"
        }
    }

    var consentWarning: String? {
        switch self {
        case .sandbox: return "本次測試只使用紙上標靶或人造模型。請勿拍攝或上傳真人傷口。"
        case .unverified: return "尚未確認 App 版本。請勿拍攝或上傳真人影像。"
        case .local, .production: return nil
        }
    }
}

private struct LitePresentationKey: EnvironmentKey {
    static let defaultValue = LitePresentationScope.initial
}

extension EnvironmentValues {
    var litePresentation: LitePresentationScope {
        get { self[LitePresentationKey.self] }
        set { self[LitePresentationKey.self] = newValue }
    }
}

enum LiteNativeSetupNotice {
    case verifyingDistribution
    case missingConfiguration
    case distributionUnavailable(retry: () -> Void)
    case storageUnavailable(retry: () -> Void)
}

#if WOUND_LITE_NATIVE_SANDBOX
/// The independently deployed candidate has its own App Attest scope. A new
/// deployment URL needs a source review. Never derive it from research settings.
struct LiteNativeCandidateBinding {
    let origin: URL
    let environment: LiteNativePurchaseEnvironment
    var presentation: LitePresentationScope { environment == .production ? .production : .sandbox }
    private init(_ origin: URL, _ environment: LiteNativePurchaseEnvironment) {
        self.origin = origin
        self.environment = environment
    }
    static let address = "https://woundai-lite-native-sandbox-421209514056.asia-east1.run.app"
    static let audience = LiteNativePurchaseEnvironment.sandbox.audience

    static func origin(bundleID: String?, configured: String?) throws -> URL {
        guard bundleID == "com.woundai.lite", configured == address, let url = URL(string: address)
        else { throw LiteAttestFailure.invalidConfiguration }
        return url
    }
    static func candidate(bundleID: String?, configured: String?) throws -> Self {
        try Self(origin(bundleID: bundleID, configured: configured), .sandbox)
    }

    private static func validateStoreBuild(bundleID: String?, ownerOnly: Bool, savedRecordTest: Bool) throws {
        guard bundleID == "com.woundai.lite", !ownerOnly, !savedRecordTest else { throw LiteAttestFailure.invalidConfiguration }
    }

    static func store(verified: AppStore.Environment?, verifiedBundle: String?,
                      bundleID: String?, sandboxOrigin: String?, productionOrigin: String?,
                      ownerOnly: Bool, savedRecordTest: Bool) throws -> Self {
        try validateStoreBuild(bundleID: bundleID, ownerOnly: ownerOnly, savedRecordTest: savedRecordTest)
        guard verifiedBundle == bundleID else { throw LitePurchaseFailure.purchaseDistributionUnavailable }
        if verified == .sandbox { return try candidate(bundleID: bundleID, configured: sandboxOrigin) }
        guard verified == .production else { throw LitePurchaseFailure.purchaseDistributionUnavailable }
        // The tracked, signed resource is the sole production allowlist. A setting,
        // URL from the sandbox, or value returned by the service cannot select it.
        guard let value = productionOrigin, LiteBackendConfiguration.canonicalOrigin(value) == value,
              value != address, value != LiteBackendConfiguration.dedicatedOrigin,
              let components = URLComponents(string: value), let host = components.host,
              host.contains("."), host.range(of: #"^[a-z0-9-]+(?:\.[a-z0-9-]+)+$"#, options: .regularExpression) != nil,
              value == "https://" + host, let url = components.url else { throw LiteAttestFailure.invalidConfiguration }
        return Self(url, .production)
    }

    static func installed() async throws -> Self {
        let bundle = Bundle.main
        let sandbox = bundle.object(forInfoDictionaryKey: "LiteNativeSandboxOrigin") as? String
        #if WOUND_LITE_STORE_DISTRIBUTION
        // An ineligible build cannot select either service. Skip any App Store
        // interaction in that case, including when opening local records.
        try validateStoreBuild(bundleID: bundle.bundleIdentifier,
            ownerOnly: LiteNativeBuild.showsOwnerReview, savedRecordTest: LiteNativeBuild.showsSavedRecordTest)
        let signed = try? await AppTransaction.shared.payloadValue
        let resource = bundle.url(forResource: "PersonalService", withExtension: "plist")
        let production = resource.flatMap { try? Data(contentsOf: $0) }.flatMap {
            try? PropertyListDecoder().decode([String:String].self, from: $0)
        }?["ProductionOrigin"]
        return try store(verified: signed?.environment, verifiedBundle: signed?.bundleID,
            bundleID: bundle.bundleIdentifier, sandboxOrigin: sandbox, productionOrigin: production,
            ownerOnly: LiteNativeBuild.showsOwnerReview, savedRecordTest: LiteNativeBuild.showsSavedRecordTest)
        #else
        return try candidate(bundleID: bundle.bundleIdentifier, configured: sandbox)
        #endif
    }
}

@MainActor private final class CandidatePresentationWindow {
    weak var view: UIView?
}

private struct CandidateWindowProbe: UIViewRepresentable {
    let source: CandidatePresentationWindow
    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.isUserInteractionEnabled = false
        source.view = view
        return view
    }
    func updateUIView(_ view: UIView, context: Context) {}
}

@MainActor private final class NativeCandidateEntry: ObservableObject {
    let presentation = CandidatePresentationWindow()
    @Published private(set) var presentationScope = LitePresentationScope.initial
    @Published private(set) var session: LiteNativeSession?
    @Published private(set) var notice: LiteNativeSetupNotice?
    private var preparing = false

    func prepare() async {
        guard !preparing, session == nil else { return }
        preparing = true
        defer { preparing = false }
        do {
            presentationScope = .initial
            #if WOUND_LITE_STORE_DISTRIBUTION
            // Keep a visible, non-actionable state while StoreKit is confirming the installation.
            notice = .verifyingDistribution
            #endif
            let scope = try await LiteNativeCandidateBinding.installed()
            presentationScope = scope.presentation
            let client = try await LiteAttestClients.shared.client(origin: scope.origin, audience: scope.environment.audience)
            try Task.checkCancellation()
            let support = try FileManager.default.url(for: .applicationSupportDirectory,
                in: .userDomainMask, appropriateFor: nil, create: false)
            session = try LiteNativeSession.bound(client: client, scope: scope,
                window: { [presentation] in presentation.view?.window }, support: support)
            notice = nil
        } catch LitePurchaseFailure.purchaseDistributionUnavailable {
            notice = .distributionUnavailable { [weak self] in Task { await self?.prepare() } }
        } catch LiteAttestFailure.invalidConfiguration {
            notice = .missingConfiguration
        } catch {
            notice = .storageUnavailable { [weak self] in Task { await self?.prepare() } }
        }
    }
}

/// Each scene supplies its own presentation window. Keep the same root view
/// while preparing so a current capture, open record, and tab selection survive.
struct LiteNativeCandidateRoot: View {
    @StateObject private var entry = NativeCandidateEntry()
    var body: some View {
        LiteRootView(nativeSession: entry.session, nativeSetupNotice: entry.notice)
        .environment(\.litePresentation, entry.presentationScope)
        .background(CandidateWindowProbe(source: entry.presentation).frame(width: 0, height: 0))
        .task { await entry.prepare() }
    }
}
#endif
