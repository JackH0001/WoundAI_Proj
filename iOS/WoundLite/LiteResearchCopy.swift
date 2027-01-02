import Foundation

/// Presentation only: research decisions, receipt versions and quota ownership
/// remain independent of the language used to read them.
struct LiteResearchCopy {
    let locale: Locale

    static var limitedCaptureNotice: String? {
        // Native owner and store builds both require explicit opt-in for new research media.
        #if WOUND_LITE_NATIVE_SANDBOX
        if Bundle.main.object(forInfoDictionaryKey: "LiteResearchCaptureEnabled") as? String != "YES" {
            return "本版不會將新拍的照片或深度圖送往研究服務。若原研究同意仍有效，先前已上傳的紀錄仍可同步圈選與量測修訂。"
        }
        #endif
        return nil
    }

    /// The receipt still describes the original consent epoch. This build can
    /// confirm participation without offering uploads of newly captured media.
    func withdrawalStatus(_ source: String) -> String {
        guard Self.limitedCaptureNotice != nil else { return text(source) }
        switch source {
        case "已重新同意：僅啟用新的研究上傳":
            return text("已重新同意研究")
        case "已確認重新加入。僅新的拍攝可研究上傳，先前撤回與手機紀錄保留，舊資料不會自動重傳。",
             "已確認重新加入。僅新的拍攝可研究上傳；先前撤回、舊待傳版本與手機紀錄保留，不會自動重傳。":
            return text("已確認重新加入研究。原撤回及手機紀錄保留，舊資料不會補送。本版仍不傳送新拍的研究照片。")
        case "已保留原撤回與本次重新同意紀錄。這只恢復今後的研究上傳，不代表舊服務資料已刪除或轉移。":
            return text("已保留原撤回及本次重新同意紀錄。舊服務資料未因此刪除或轉移。本版仍不傳送新拍的研究照片。")
        default:
            return text(source)
        }
    }

    func text(_ source: String) -> String {
        let language = locale.language.languageCode?.identifier == "en" ? "en" : "zh-Hant"
        guard let path = Bundle.main.path(forResource: language, ofType: "lproj"),
              let bundle = Bundle(path: path) else { return source }
        let translated = bundle.localizedString(forKey: source, value: source, table: "LiteResearch")
        return translated == source ? LiteServiceCopy.text(source, locale: locale) : translated
    }

    func format(_ source: String, _ arguments: String...) -> String {
        String(format: text(source), locale: locale, arguments: arguments)
    }

    func date(_ value: Date, includesDate: Bool = true) -> String {
        value.formatted(Date.FormatStyle(date: includesDate ? .abbreviated : .omitted,
                                        time: .shortened).locale(locale))
    }
}
