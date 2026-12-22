import Foundation

/// Read-only operation guidance. IDs, user questions and stored records are never translated.
struct LiteGuideCopy {
    let locale: Locale
    var english: Bool { locale.language.languageCode?.identifier == "en" }
    var modelLocale: Locale { Locale(identifier: english ? "en" : "zh-Hant") }

    func text(_ source: String) -> String {
        guard let path = Bundle.main.path(forResource: english ? "en" : "zh-Hant", ofType: "lproj"),
              let bundle = Bundle(path: path) else { return source }
        return bundle.localizedString(forKey: source, value: source, table: "LiteGuide")
    }

    func support(presentation: LitePresentationScope) -> String {
        text(presentation == .sandbox || presentation == .local
            ? "外測問題可從 TestFlight 回報 App 版本與畫面提示。資料撤回問題請到「設定 → 管理研究與撤回 → 聯絡資料處理支援」。請勿傳送照片、身分資料或密碼。"
            : "如有資料撤回問題，請到「設定 → 管理研究與撤回 → 聯絡資料處理支援」。請勿傳送照片、身分資料或密碼。")
    }

    func format(_ source: String, _ arguments: String...) -> String {
        String(format: text(source), locale: locale, arguments: arguments)
    }
}
