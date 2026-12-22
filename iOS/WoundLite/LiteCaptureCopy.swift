import Foundation

/// Read-only capture presentation. Never modify the capture/journal for a language change.
struct LiteCaptureCopy {
    let locale: Locale
    var presentation: LitePresentationScope = .initial
    var history: LiteHistoryCopy { LiteHistoryCopy(locale: locale) }
    var english: Bool { history.english }
    func text(_ source: String) -> String {
        if let path = Bundle.main.path(forResource: english ? "en" : "zh-Hant", ofType: "lproj"),
           let bundle = Bundle(path: path) {
            let value = bundle.localizedString(forKey: source, value: source, table: "LiteCapture")
            if value != source { return value }
        }
        return history.text(source)
    }
    var personalAnalysisNotice: String {
        if presentation == .unverified, let warning = presentation.consentWarning {
            return LiteResearchCopy(locale: locale).text(warning)
        }
        if presentation == .production {
            return text(LiteResearchCopy.limitedCaptureNotice != nil
                ? "您可在手機上圈選。若選擇個人雲端辨識，僅送出這張照片並核對額度，深度圖留在手機。本版不會將新拍的照片或深度圖送往研究服務。"
                : "您可在手機上圈選。若選擇個人雲端辨識，僅送出這張照片並核對額度，深度圖留在手機。研究上傳須另行同意。")
        }
        if LiteResearchCopy.limitedCaptureNotice != nil {
            return text("請只使用紙上標靶或人造模型。您可在手機上圈選。若選擇個人雲端辨識，僅送出這張照片並核對額度，深度圖留在手機。本版不會將新拍的照片或深度圖送往研究服務。")
        }
        return text("請只送出紙上標靶或人造模型的照片。個人雲端辨識會傳送這張照片並核對您的額度。您也可以在手機上自行圈選。研究上傳須另行同意。")
    }
    func captureHint(inCamera: Bool) -> String {
        if presentation == .unverified {
            return text("尚未確認 App 版本。請勿拍攝或傳送真人影像。請正對目標，距離 25–40 公分，等對焦框變綠再拍。")
        }
        if presentation == .sandbox {
            return text("本次測試只拍攝紙上標靶或人造模型。請正對目標，距離 25–40 公分，等對焦框變綠再拍。")
        }
        return text(inCamera
            ? "請正對傷口、距離 25–40 公分，框變綠再拍。畫面只拍傷口部位，避免臉部或可辨識個人的物品入鏡。"
            : "正對傷口、距離 25–40 公分，等中央對焦框變綠再拍。")
    }
    func format(_ source: String, _ arguments: String...) -> String {
        String(format: text(source), locale: locale, arguments: arguments)
    }
    func confirmation(_ target: LiteWoundSaveTarget) -> String {
        // Only an empty target ID identifies the generated "new wound" label.
        // An existing user name with exactly the same spelling stays verbatim.
        let name = target.woundID.isEmpty ? text("新增傷口") : target.name
        return format("傷口：%@\n位置：%@\n\n請確認本次拍攝的是這一處傷口，再存入紀錄。", name, history.location(target.location))
    }
    func message(_ source: String) -> String {
        guard english else { return source }
        let known = text(source)
        if known != source { return known }
        for template in [
            "已自動取畫面中央的傷口（偵測到 %@ 處，其餘忽略）。可用「修正圈選」微調。",
            "有 %@ 筆拍攝尚待核對。請解鎖後點「重新核對本機拍攝」。"
        ] {
            let pattern = "\\A" + NSRegularExpression.escapedPattern(for: template)
                .replacingOccurrences(of: "%@", with: "([0-9]{1,16})") + "\\z"
            guard let regex = try? NSRegularExpression(pattern: pattern),
                  let match = regex.firstMatch(in: source, range: NSRange(source.startIndex..., in: source)),
                  let range = Range(match.range(at: 1), in: source) else { continue }
            return format(template, String(source[range]))
        }
        let historical = history.message(source)
        if historical != source { return historical }
        // Legacy receipts are concatenated with these two fixed instructions.
        // Translate them only when the entire receipt remainder is recognized.
        let prefix = "雲端未辨識到傷口，請手動圈選。", suffix = "可於設定停止未來上傳。"
        if source.hasPrefix(prefix) {
            let remainder = String(source.dropFirst(prefix.count)), rendered = message(remainder)
            if rendered != remainder { return text(prefix) + " " + rendered }
        }
        if source.hasSuffix(suffix) {
            let remainder = String(source.dropLast(suffix.count)), rendered = message(remainder)
            if rendered != remainder { return rendered + " " + text(suffix) }
        }
        if source.contains("\n") { return source.components(separatedBy: "\n").map { message($0) }.joined(separator: "\n") }
        return source // Preserve unknown error details rather than claiming success.
    }
    func projection(_ e: DepthAreaResult) -> String {
        format("相機方向投影估算 %@ cm²・攝距 %@ cm・深度覆蓋 %@%%", history.decimal(e.projectedAreaCm2),
               String(format: "%.0f", locale: Locale(identifier: "en_US_POSIX"), e.medianDistanceM * 100),
               String(Int(e.coverage * 100)))
    }
}
