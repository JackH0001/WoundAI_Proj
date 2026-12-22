import XCTest
import PDFKit
@testable import WoundLite

final class LitePDFReportTests: XCTestCase {
    private let english = Locale(identifier: "en_US")
    private func normalized(_ document: PDFDocument) -> String {
        (document.string ?? "").replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
    }
    func testReportTranslationsKeepOriginalTablesAndFormatArguments() throws {
        func table(_ language: String) throws -> [String: String] {
            let url = try XCTUnwrap(Bundle.main.url(forResource: "LiteReport", withExtension: "strings", subdirectory: nil, localization: language))
            return try XCTUnwrap(PropertyListSerialization.propertyList(from: Data(contentsOf: url), format: nil) as? [String: String])
        }
        let en = try table("en"), zh = try table("zh-Hant")
        XCTAssertEqual(Set(en.keys), Set(zh.keys)); XCTAssertEqual(en.count, 146)
        for (key,value) in zh { XCTAssertEqual(key,value) }
        for (key,value) in en {
            XCTAssertFalse(value.isEmpty)
            XCTAssertEqual(key.components(separatedBy: "%@").count, value.components(separatedBy: "%@").count)
        }
    }
    func testNumericWarningsAreTranslatedOnlyWhenTheEntireKnownMessageMatches() {
        let copy = LiteReportCopy(locale: english)
        let warning = "拍攝略斜（估計約 17°）。建議正對傷口拍攝，並確認圈選邊界。"
        XCTAssertTrue(copy.warning(warning).contains("about 17°"))
        XCTAssertEqual(copy.warning(warning + " 私人備註"), warning + " 私人備註")
        XCTAssertTrue(copy.warning("距離偏遠（約 65 公分），建議 25–40 公分。").contains("about 65 cm"))
        XCTAssertTrue(copy.warning("拍攝角度偏斜（估計約 30°），辨識邊界與面積誤差可能增加。結果僅供參考，建議正對傷口重拍。").contains("about 30°"))
        XCTAssertEqual(copy.warning("My own 100% note %@"), "My own 100% note %@")
    }
    func testEnglishSingleReportPreservesNamesAreaSourceAndPrivacyWithoutMutatingRecord() throws {
        var row = record(); row.woundName = "Personal name 手動圈選 %@"; row.source = "cloud"; row.contourOrigin = nil
        let encoder = JSONEncoder(); encoder.outputFormatting = .sortedKeys
        let before = try encoder.encode(row)
        let data = LitePDFReport.render(record: row, image: image(), locale: english)
        let doc = try XCTUnwrap(PDFDocument(data: data)), text = normalized(doc)
        for value in ["Personal name 手動圈選 %@", "Right, Heel", "LiDAR surface area estimate: 10.08", "Camera-projected area estimate: 9.91", "may be underestimated", "not diagnosis", "do not determine healing"] { XCTAssertTrue(text.contains(value), value) }
        for value in ["private-", "9.87", "6.54", "appAccountToken"] { XCTAssertFalse(text.contains(value),value) }
        XCTAssertEqual(before, try encoder.encode(row))
        let attachment = XCTAttachment(data: data, uniformTypeIdentifier: "com.adobe.pdf")
        attachment.name = "WoundAILite-English-single.pdf"; attachment.lifetime = .keepAlways; add(attachment)
    }
    func testLocaleDoesNotChangeTimelineDatesGroupMembershipOrOriginalValues() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "Asia/Taipei"))
        var row = record(); row.woundID = "A"
        let day = try XCTUnwrap(LiteRecord.captureDate(row.dateISO))
        let group = LiteWoundGroup(id: "A", name: "Original name")
        let zh = try LiteTimelineSelection(group: group, records: [row], first: day, last: day, calendar: calendar)
        let en = try LiteTimelineSelection(group: group, records: [row], first: day, last: day, calendar: calendar, locale: english)
        XCTAssertEqual(zh.rows.map(\.id), en.rows.map(\.id)); XCTAssertEqual(zh.rows.map(\.surfaceCm2), en.rows.map(\.surfaceCm2))
        XCTAssertEqual(zh.date(of: row), en.date(of: row)); XCTAssertEqual(zh.displayDate(row.dateISO), en.displayDate(row.dateISO))
        XCTAssertEqual(en.period, "2026/10/28 to 2026/10/28")
    }
    func testEnglishTimelineKeepsChartAndPhotoDetailsWithSeparateProjection() throws {
        var first = record(); first.id = "one"; first.woundID = "A"; first.woundName = "Paper target"
        var second = first; second.id = "two"; second.dateISO = "2026-10-29T01:00:00Z"; second.surfaceCm2 = 8.25
        second.projectedCm2 = 8.10
        let group = LiteWoundGroup(id: "A", name: "Paper target", location: first.woundLocation)
        let selection = try LiteTimelineSelection(group: group, records: [second,first], locale: english)
        let file = try LiteTimelinePDF.export(selection, photos: true) { _ in self.image() }; defer { file.remove() }
        let doc = try XCTUnwrap(PDFDocument(url: file.url)), text = normalized(doc)
        for value in ["Observation index", "2 / 2 plotted", "10.08", "8.25", "Camera-projected area estimate", "Thin teal line", "not diagnosis", "do not determine healing"] { XCTAssertTrue(text.contains(value),value) }
        XCTAssertEqual(doc.pageCount,3)
        let attachment = XCTAttachment(data: try Data(contentsOf: file.url), uniformTypeIdentifier: "com.adobe.pdf")
        attachment.name = "WoundAILite-English-timeline.pdf"; attachment.lifetime = .keepAlways; add(attachment)
    }
    func testEnglishTimelineMovesLongAndAdditionalQualityNotesWithoutLosingThem() throws {
        var row = record(); row.woundID = "A"
        row.measurementContext?.warnings = [String(repeating: "Original note about lighting. ", count: 16) + "END-FIRST", "Second original note END-SECOND"]
        let selection = try LiteTimelineSelection(group: .init(id: "A", name: "Paper target"), records: [row], locale: english)
        let file = try LiteTimelinePDF.export(selection, photos: true) { _ in self.image() }; defer { file.remove() }
        let doc = try XCTUnwrap(PDFDocument(url: file.url)), text = normalized(doc)
        for value in ["Full text: note", "Additional report notes", "END-FIRST", "END-SECOND"] { XCTAssertTrue(text.contains(value),value) }
        XCTAssertGreaterThan(doc.pageCount,1)
        let attachment = XCTAttachment(data: try Data(contentsOf: file.url), uniformTypeIdentifier: "com.adobe.pdf")
        attachment.name = "WoundAILite-English-long-notes.pdf"; attachment.lifetime = .keepAlways; add(attachment)
    }
    func testEnglishRejectedAreaKeepsTheSavedMaskAndDoesNotInventAValue() throws {
        var row = record(); row.measurementContext?.coverage = 0.1
        let doc = try XCTUnwrap(PDFDocument(data: LitePDFReport.render(record: row, image: image(), locale: english)))
        let text = normalized(doc)
        XCTAssertTrue(text.contains("Too little depth data")); XCTAssertTrue(text.contains("thin teal line"))
        XCTAssertFalse(text.contains("10.08")); XCTAssertEqual(row.surfaceCm2,10.08)
        XCTAssertEqual(LitePDFReport.polygons(row, image: image())?.count,1)
    }
    private func image() -> UIImage {
        let f = UIGraphicsImageRendererFormat(); f.scale = 1
        return UIGraphicsImageRenderer(size: CGSize(width: 800, height: 600), format: f).image { c in
            UIColor(white: 0.96, alpha: 1).setFill(); c.fill(CGRect(x: 0, y: 0, width: 800, height: 600))
            UIColor.systemPink.setFill(); c.fill(CGRect(x: 240, y: 160, width: 320, height: 280))
            ("合成紙上標靶 / SYNTHETIC ONLY" as NSString).draw(at: CGPoint(x: 80, y: 520),
                withAttributes: [.font: UIFont.systemFont(ofSize: 24), .foregroundColor: UIColor.black])
        }
    }
    private func record() -> LiteRecord {
        let d = DepthCapture(map: Array(repeating: 0.3, count: 32*24), width: 32, height: 24,
            fx: 30, fy: 31, cx: 15, cy: 11, refWidth: 32, refHeight: 24,
            accuracy: "absolute", filtered: false, rgbWidth: 800, rgbHeight: 600, sourceExifOrientation: 1)
        let r = DepthAreaResult(surfaceAreaCm2: 10.08, projectedAreaCm2: 9.91,
            coverage: 1, medianDistanceM: 0.3, tiltDeg: 0)
        return LiteRecord(id: "private-record-secret", dateISO: "2026-10-28T01:00:00Z",
            surfaceCm2: 10.08, projectedCm2: 9.91, tiltDeg: 0, volumeMl: 9.87, maxDepthMm: 6.54,
            quality: "ok", imageName: "private-image-secret", source: "manual",
            polysJson: "[[[240,160],[560,160],[560,440],[240,440]]]", depthName: "private-depth-secret",
            woundID: "private-group-secret", woundName: "合成驗收紀錄",
            woundLocation: LiteWoundLocation(side: "right", site: "heel"),
            measurementContext: LiteMeasurementContext(depth: d, result: r, warnings: []), contourOrigin: .manual)
    }
    private func archivedOutlineOnlyRecord() throws -> LiteRecord {
        var row = record()
        row.id = "private-outline"
        row.dateISO = "2026-10-29T01:00:00Z"
        row.quality = LiteRecord.outlineOnlyQuality
        row.surfaceCm2 = nil; row.projectedCm2 = nil; row.measurementContext = nil
        row.tiltDeg = nil; row.volumeMl = nil; row.maxDepthMm = nil
        // Exercise the same numeric archive representation used after reopening.
        return try JSONDecoder().decode(LiteRecord.self, from: JSONEncoder().encode(row))
    }

    /// Sample a small rectangle in printed points, measured from the page's top left.
    /// The existing synthetic photo is pink on grey. Only its saved outline is teal.
    private func renderedInk(_ page: PDFPage, in rect: CGRect) throws -> (pink: Int, teal: Int) {
        let pdf = try XCTUnwrap(page.pageRef)
        let scale: CGFloat = 3
        let w = Int(rect.width * scale), h = Int(rect.height * scale)
        var pixels = [UInt8](repeating: 0, count: w * h * 4)
        try pixels.withUnsafeMutableBytes { raw in
            let bitmap = try XCTUnwrap(CGContext(data: raw.baseAddress, width: w, height: h,
                bitsPerComponent: 8, bytesPerRow: w * 4, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue))
            bitmap.scaleBy(x: scale, y: scale)
            bitmap.translateBy(x: -rect.minX, y: rect.maxY - pdf.getBoxRect(.mediaBox).maxY)
            bitmap.drawPDFPage(pdf)
        }
        var pink = 0, teal = 0
        for i in stride(from: 0, to: pixels.count, by: 4) {
            let r = Int(pixels[i]), g = Int(pixels[i+1]), b = Int(pixels[i+2])
            if r > 180 && r - g > 90 && r - b > 60 { pink += 1 }
            if g - r > 45 && b - r > 45 { teal += 1 }
        }
        return (pink, teal)
    }

    private func assertOutlineOnlyPhotoPage(_ page: PDFPage, english: Bool) throws {
        let text = try XCTUnwrap(page.string)
        XCTAssertTrue(text.contains(english ? "Area unavailable" : "未提供面積"))
        XCTAssertTrue(text.lowercased().contains(english ? "thin teal line" : "青色細線"))
        for value in ["cm²", "10.08", "9.91", "private-", LiteRecord.outlineOnlyQuality] {
            XCTAssertFalse(text.contains(value), value)
        }
        XCTAssertNil(text.range(of: #"(?<![0-9.,])(?:[-−]1|0)[.,]00(?![0-9])"#, options: .regularExpression))
        let ink = try renderedInk(page, in: CGRect(x: 276, y: 145, width: 44, height: 470))
        XCTAssertGreaterThan(ink.pink, 1000, "Missing synthetic photograph")
        XCTAssertGreaterThan(ink.teal, 30, "Missing drawn outline")
    }

    func testOutlineOnlySinglePDFRendersPhotoAndOutlineWithoutNumericArea() throws {
        let row = try archivedOutlineOnlyRecord(), photo = image()
        for locale in [LiteReportCopy.originalLocale, english] {
            let data = LitePDFReport.render(record: row, image: photo, locale: locale)
            let pdf = try XCTUnwrap(PDFDocument(data: data))
            XCTAssertEqual(pdf.pageCount, 1)
            try assertOutlineOnlyPhotoPage(XCTUnwrap(pdf.page(at: 0)), english: locale == english)
        }
    }

    func testOutlineOnlyTimelinePDFRendersPhotoAndBreaksThePrintedTrend() throws {
        let first = record(), gap = try archivedOutlineOnlyRecord(), photo = image()
        var last = first
        last.id = "private-last"; last.dateISO = "2026-10-30T01:00:00Z"
        last.surfaceCm2 = 8.25; last.projectedCm2 = 8.10
        let group = LiteWoundGroup(id: try XCTUnwrap(first.woundID), name: "Synthetic", location: first.woundLocation)
        func render(_ rows: [LiteRecord], photos: Bool = true) throws -> PDFDocument {
            let selection = try LiteTimelineSelection(group: group, records: rows, locale: english)
            let file = try LiteTimelinePDF.export(selection, photos: photos) { _ in photo }
            defer { file.remove() }
            return try XCTUnwrap(PDFDocument(data: Data(contentsOf: file.url)))
        }
        let report = try render([last, gap, first])
        XCTAssertEqual(report.pageCount, 4)
        let index = try XCTUnwrap(report.page(at: 0))
        let text = try XCTUnwrap(index.string).replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
        for value in ["2 / 3 plotted", "10.08", "Area not available", "8.25"] {
            XCTAssertTrue(text.contains(value), value)
        }
        XCTAssertNil(text.range(of: #"(?<![0-9.,])(?:[-−]1|0)[.,]00(?![0-9])"#, options: .regularExpression))
        try assertOutlineOnlyPhotoPage(XCTUnwrap(report.page(at: 2)), english: true)

        // The plot on the photo index runs from x=86 to x=535 at y=208...274.
        // Use the two measured rows alone as a positive control for the line detector.
        let middle = CGRect(x: 285, y: 202, width: 50, height: 78)
        let control = try render([first, last])
        XCTAssertGreaterThan(try renderedInk(XCTUnwrap(control.page(at: 0)), in: middle).teal, 30)
        for x in [CGFloat(78), 527] {
            XCTAssertGreaterThan(try renderedInk(index, in: CGRect(x: x, y: 202, width: 16, height: 78)).teal, 30)
        }
        XCTAssertEqual(try renderedInk(index, in: middle).teal, 0, "Line bridges an unmeasured observation")

        let hidden = try render([gap], photos: false)
        XCTAssertTrue(normalized(hidden).contains("Photos and outlines omitted by selection"))
        XCTAssertTrue(normalized(hidden).contains("0 / 1 plotted"))
        let body = try renderedInk(XCTUnwrap(hidden.page(at: 0)), in: CGRect(x: 276, y: 380, width: 44, height: 340))
        XCTAssertEqual(body.pink, 0); XCTAssertEqual(body.teal, 0)
    }

    func testSingleReportLabelsVerifiedAndHistoricalContourVersions() throws {
        var row = record()
        row.contourOrigin = .cloud(route: "student", contract: LiteContourOrigin.studentV1)
        let current = try XCTUnwrap(PDFDocument(data: LitePDFReport.render(record: row, image: image()))?.string)
        XCTAssertTrue(current.contains("Student 第 1 版"))
        row.contourOrigin = nil
        let historical = try XCTUnwrap(PDFDocument(data: LitePDFReport.render(record: row, image: image()))?.string)
        XCTAssertTrue(historical.contains("圈選版本未確認"))
    }

    func testManualCorrectionAndOriginalModelAreBothVisibleInSingleAndTimelinePDFs() throws {
        var row = record()
        row.manuallyConfirmed = true
        row.contourOrigin = .cloud(route: "cloud_escalated(AU)", contract: LiteContourOrigin.studentV1)
        let group = LiteWoundGroup(id: try XCTUnwrap(row.woundID), name: "Paper target")
        for (locale, saved, origin) in [
            (english, "Manually traced", "Cloud ensemble outline (Student v1)"),
            (LiteReportCopy.originalLocale, "手動圈選後保存", "雲端集成圈選（Student 第 1 版）")
        ] {
            let selection = try LiteTimelineSelection(group: group, records: [row], locale: locale)
            let single = try XCTUnwrap(PDFDocument(data: LitePDFReport.render(record: row, image: image(), locale: locale)))
            var texts = [normalized(single)]
            for photos in [true, false] {
                let file = try LiteTimelinePDF.export(selection, photos: photos) { _ in self.image() }
                defer { file.remove() }
                texts.append(normalized(try XCTUnwrap(PDFDocument(url: file.url))))
            }
            for text in texts {
                XCTAssertTrue(text.contains(saved), saved)
                XCTAssertTrue(text.contains(origin), origin)
                XCTAssertTrue(text.contains("10.08"))
            }
        }
    }

    func testSavedOutlineAttributionRequiresEvidenceOfManualEditing() {
        let copy = LiteReportCopy(locale: english)
        var row = record()
        row.manuallyConfirmed = true
        XCTAssertEqual(copy.contourAttribution(row), copy.format("原始圈選：%@", copy.text("手動圈選")))
        row.contourOrigin = nil
        XCTAssertEqual(copy.contourAttribution(row), "Manually traced · Original contour: Contour version unconfirmed")
        for confirmed in [false, nil] as [Bool?] {
            row.manuallyConfirmed = confirmed
            XCTAssertEqual(copy.contourAttribution(row), "Original contour: Contour version unconfirmed")
        }
        row.source = "cloud"; row.manuallyConfirmed = true
        XCTAssertFalse(copy.contourAttribution(row).contains("Manually traced"))
    }

    func testUnversionedCloudWarningPersistsThroughManualCorrectionAndPDF() throws {
        var row = record()
        row.source = "cloud"; row.contourOrigin = nil
        let original = row.surfaceCm2
        XCTAssertNotNil(row.contourUncertaintyNotice)
        var report = try XCTUnwrap(PDFDocument(data: LitePDFReport.render(record: row, image: image()))?.string)
        XCTAssertTrue(report.contains("可能偏小"))
        row.source = "manual"; row.contourOrigin = .cloud(route: "student", contract: nil)
        XCTAssertNotNil(row.contourUncertaintyNotice)
        report = try XCTUnwrap(PDFDocument(data: LitePDFReport.render(record: row, image: image()))?.string)
        XCTAssertTrue(report.contains("可能偏小"))
        XCTAssertEqual(row.surfaceCm2, original)
        row.contourOrigin = .cloud(route: "student", contract: LiteContourOrigin.studentV1)
        XCTAssertNil(row.contourUncertaintyNotice)
        row.contourOrigin = .manual
        XCTAssertNil(row.contourUncertaintyNotice)
    }

    func testTimelinePDFIsChronologicalPaginatedAndIsolatedToOneWound() throws {
        let group = LiteWoundGroup(id:"A",name:"合成標靶 A",location:.init(side:"right", site:"heel"))
        var entries = (1...4).map { day -> LiteRecord in
            var row = record()
            row.id = "private-\(day)"
            row.woundID = group.id
            row.dateISO = "2026-10-2\(day)T01:00:00Z"
            return row
        }
        entries[1].surfaceCm2 = 8.50
        entries[1].projectedCm2 = 8.30
        entries[2].measurementContext?.coverage = 0.1
        entries[2].surfaceCm2 = 123.45
        entries[3].measurementContext = nil
        entries[3].surfaceCm2 = 7.25
        entries[3].projectedCm2 = 7.03
        entries[3].contourOrigin = nil
        entries[3].source = "cloud"
        var foreign = record()
        foreign.woundID = "B"
        foreign.surfaceCm2 = 678.91
        let selection = try LiteTimelineSelection(group:group,records:[foreign]+entries.reversed())
        XCTAssertEqual(selection.rows.map(\.id), entries.map(\.id))
        let img = image()
        let file = try LiteTimelinePDF.export(selection,photos:true) { _ in img }
        defer { file.remove() }
        let data = try Data(contentsOf:file.url), pdf = try XCTUnwrap(PDFDocument(data:data))
        XCTAssertEqual(pdf.pageCount,entries.count+1)
        let text = try XCTUnwrap(pdf.string)
        for value in ["10.08","9.91","8.50","未提供面積","免貼紙","合成標靶 A","2026/10/24",
                      "表面積趨勢","可繪 3 / 4 筆","舊版 LiDAR 表面積：7.25","青色細線標示已存傷口輪廓","可能偏小"] {
            XCTAssertTrue(text.contains(value),value)
        }
        for value in ["123.45","678.91","private-","9.87","6.54"] { XCTAssertFalse(text.contains(value),value) }
        let attachment = XCTAttachment(data:data,uniformTypeIdentifier:"com.adobe.pdf")
        attachment.name = "WoundAILite-synthetic-wound-timeline.pdf"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    func testTimelineDateRangeUsesLocalDaysAndDoesNotGuessMissingDates() throws {
        var calendar = Calendar(identifier:.gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier:"Asia/Taipei"))
        let day = try XCTUnwrap(ISO8601DateFormatter().date(from:"2026-10-21T01:00:00Z"))
        var rows = ["2026-10-20T15:59:59Z","2026-10-20T16:00:00Z","2026-10-21T15:59:59.500Z",
                    "2026-10-21T16:00:00Z","unknown"].map { date -> LiteRecord in
            var row = record(); row.id = date; row.dateISO = date; row.woundID = "A"; return row
        }
        rows.reverse()
        let group = LiteWoundGroup(id:"A",name:"A")
        let selected = try LiteTimelineSelection(group:group,records:rows,first:day,last:day,calendar:calendar)
        XCTAssertEqual(selected.rows.map(\.id), ["2026-10-20T16:00:00Z","2026-10-21T15:59:59.500Z"])
        XCTAssertEqual(selected.missingDates,1)
        XCTAssertEqual(try LiteTimelineSelection(group:group,records:rows).rows.last?.id,"unknown")
        let file = try LiteTimelinePDF.export(selected,photos:false) { _ in self.image() }
        defer { file.remove() }
        XCTAssertEqual(PDFDocument(url:file.url)?.pageCount,1)
        XCTAssertThrowsError(try LiteTimelineSelection(group:group,records:rows,first:day,last:day.addingTimeInterval(-86400)))
    }

    func testOnePageChineseReportContainsCorrectSourcesWithoutInternalIdentifiersOrVolume() throws {
        let data = LitePDFReport.render(record: record(), image: image())
        let pdf = try XCTUnwrap(PDFDocument(data: data)); let text = try XCTUnwrap(pdf.string)
        XCTAssertEqual(pdf.pageCount, 1)
        for value in ["WoundAILite", "10.08", "9.91", "LiDAR", "相機方向投影估算", "免貼紙", "不提供診斷"] {
            XCTAssertTrue(text.contains(value), value)
        }
        for value in ["private-", "9.87", "6.54", "appAccountToken", "雲端已確認"] { XCTAssertFalse(text.contains(value), value) }
        XCTAssertLessThan(data.count, 2_000_000)
        let attachment = XCTAttachment(data: data, uniformTypeIdentifier: "com.adobe.pdf")
        attachment.name = "WoundAILite-synthetic-single-record.pdf"; attachment.lifetime = .keepAlways; add(attachment)
    }
    func testLegacyOrUnknownScaleDoesNotExportAnUnverifiedNumber() {
        var r = record(); r.measurementContext = nil; r.depthName = nil
        XCTAssertTrue(LitePDFReport.areaLines(r, image: image()).joined().contains("未提供面積"))
        r = record(); r.measurementContext?.areaSource = "sticker_plane"
        XCTAssertFalse(LitePDFReport.areaLines(r, image: image()).joined().contains("10.08"))
        XCTAssertEqual(r.surfaceCm2, 10.08)
    }
    func testLegacyReportUsesOriginalNumbersWithAnExplicitHistoryLabel() throws {
        var r = record(); r.measurementContext = nil; r.contourOrigin = nil
        let original = r.polysJson
        let img = image()
        r.cloudSync = LiteCloudSyncState(binding: .init(server:"fixture", anonID:"fixture", imageID:"fixture",
                                                        imageW:800, imageH:600))
        let lines = LitePDFReport.areaLines(r, image: img)
        XCTAssertTrue(lines.contains("舊版 LiDAR 表面積：10.08 cm²"))
        XCTAssertTrue(lines.contains("舊版相機方向投影：9.91 cm²"))
        XCTAssertEqual(LitePDFReport.polygons(r, image: img)?.first?.count, 4)
        r.cloudSync?.binding.imageW = 801
        XCTAssertNil(LitePDFReport.polygons(r, image: img))
        XCTAssertFalse(LitePDFReport.areaLines(r, image: img).joined().contains("10.08"))
        XCTAssertEqual(r.polysJson, original)
    }

    func testChartBreaksAtMissingDataAndKeepsLegacySeparate() throws {
        var rows = (0...5).map { i in
            var r = record(); r.id = "r\(i)"; r.dateISO = "2026-10-2\(i)T01:02:03.500Z"; return r
        }
        rows[4].measurementContext = nil
        rows[5].contourOrigin = nil
        let wound = try XCTUnwrap(rows[0].woundID)
        let current = LiteWoundTrend.points(woundID: wound, records: rows, series: .current,
                                            include: { $0.id != "r2" })
        XCTAssertEqual(current.map(\.id), ["r0","r1","r3","r5"])
        XCTAssertEqual(current.map(\.lineGroup), ["r0","r0","r3",nil])
        XCTAssertEqual(LiteWoundTrend.points(woundID: wound, records: rows, series: .legacy).map(\.id), ["r4"])
    }

    func testUnknownAreaKeepsMaskAndSinglePointIsNotLostWhenPhotosHidden() throws {
        var row = record()
        let img = image(), group = LiteWoundGroup(id:try XCTUnwrap(row.woundID), name:"合成標靶")
        func exportText(photos: Bool) throws -> String {
            let selection = try LiteTimelineSelection(group: group, records: [row])
            let file = try LiteTimelinePDF.export(selection, photos: photos) { _ in img }
            defer { file.remove() }
            return try XCTUnwrap(PDFDocument(url: file.url)?.string)
        }
        let value = try exportText(photos: false)
        XCTAssertTrue(value.contains("可繪 1 / 1 筆"))
        XCTAssertTrue(value.contains("10.08"))
        XCTAssertTrue(value.contains("照片與圈選依選項省略"))
        row.measurementContext?.coverage = 0.1
        let rejected = try exportText(photos: true)
        XCTAssertTrue(rejected.contains("可繪 0 / 1 筆"))
        XCTAssertTrue(rejected.contains("青色細線標示已存傷口輪廓"))
        XCTAssertFalse(rejected.contains("10.08"))
    }

    func testTimelineExportRetainsBothObservationsAtTheSameInstant() throws {
        let base = record()
        let group = LiteWoundGroup(id: try XCTUnwrap(base.woundID), name: "Synthetic target")
        let observations = [(1, 3.0), (2, 7.0), (2, 2.0), (3, 5.0), (4, 10.0)]
        let records = observations.enumerated().map { index, observation in
            var row = base
            row.id = "r\(index)"
            row.dateISO = String(format: "2026-10-%02dT10:00:00Z", observation.0)
            row.surfaceCm2 = observation.1
            row.projectedCm2 = observation.1 * 0.95
            return row
        }
        let selection = try LiteTimelineSelection(group: group, records: records, locale: english)
        let photo = image()
        let file = try LiteTimelinePDF.export(selection, photos: false) { _ in photo }
        defer { file.remove() }
        let document = try XCTUnwrap(PDFDocument(url: file.url))
        let text = normalized(document)
        for value in ["3.00", "7.00", "2.00", "5.00", "10.00"] {
            XCTAssertTrue(text.contains(value), value)
        }
        let attachment = XCTAttachment(data: try Data(contentsOf: file.url), uniformTypeIdentifier: "com.adobe.pdf")
        attachment.name = "same-capture-time-trend.pdf"
        attachment.lifetime = .keepAlways
        add(attachment)
    }
    func testInvalidDepthNumbersAndInsufficientCoverageAreNotPublished() {
        var r = record(); r.measurementContext?.coverage = 0.1
        XCTAssertFalse(LitePDFReport.areaLines(r, image: image()).joined().contains("10.08"))
        r = record(); r.surfaceCm2 = .nan
        XCTAssertTrue(LitePDFReport.areaLines(r, image: image()).joined().contains("未提供面積"))
    }
    func testLowCoverageCannotSupplyAHistoryPointOrPercentageBaseline() throws {
        var first = record()
        first.id = "first"; first.dateISO = "2026-10-26T01:00:00Z"
        var bad = first
        bad.id = "bad"; bad.dateISO = "2026-10-27T01:00:00Z"
        bad.surfaceCm2 = 20; bad.projectedCm2 = 20
        bad.measurementContext?.coverage = 0.1
        let latest = record()
        let records = [latest, bad, first]
        let original = try JSONEncoder().encode(bad)

        XCTAssertTrue(LitePDFReport.areaLines(bad, image: image()).joined().contains("未提供面積"))
        XCTAssertNil(bad.areaSeries)
        XCTAssertNil(LiteGrouping.changePercent(bad, in: records))
        XCTAssertEqual(LiteGrouping.changePercent(latest, in: records), 0)
        XCTAssertEqual(LiteWoundTrend.points(woundID: try XCTUnwrap(first.woundID), records: records).map(\.id),
                       [first.id, latest.id])
        XCTAssertEqual(try JSONDecoder().decode(LiteRecord.self, from: original).surfaceCm2, 20)
    }

    func testUnknownOrientationAndInvalidDepthDimensionsCannotBeReportedAsCurrentArea() {
        var bad = record()
        bad.measurementContext?.orientation = "unknown"
        XCTAssertNil(bad.areaSeries)
        XCTAssertTrue(LitePDFReport.areaLines(bad, image: image()).joined().contains("未提供面積"))
        bad = record(); bad.measurementContext?.depthHeight = 1
        XCTAssertNil(bad.areaSeries)
        XCTAssertTrue(LitePDFReport.areaLines(bad, image: image()).joined().contains("未提供面積"))
    }

    func testIncompatibleAspectAndImpossibleStoredDistanceAreWithheldWithoutChangingTheRecord() {
        var r = record()
        r.measurementContext?.depthHeight = 32
        XCTAssertNil(r.areaSeries)
        XCTAssertTrue(LitePDFReport.areaLines(r, image: image()).joined().contains("未提供面積"))
        r = record(); r.measurementContext?.distanceM = .greatestFiniteMagnitude
        XCTAssertNil(r.areaSeries)
        XCTAssertFalse(LitePDFReport.areaLines(r, image: image()).joined().contains("10.08"))
        XCTAssertEqual(r.surfaceCm2, 10.08)
    }

    @MainActor
    func testReadingAndExportingHistoryLeavesSavedIndexIntactAndDoesNotQueueResearch() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let index = directory.appendingPathComponent("records.json")
        let store = LiteStore(fileURL: index)
        var r = record(); r.measurementContext?.coverage = 0.7
        XCTAssertTrue(store.add(r))
        r.id = "low-coverage"; r.measurementContext?.coverage = 0.1
        XCTAssertTrue(store.add(r))
        let before = try Data(contentsOf: index)
        let reloaded = LiteStore(fileURL: index)
        let points = LiteWoundTrend.points(woundID: try XCTUnwrap(r.woundID), records: reloaded.records)
        XCTAssertEqual(points.map(\.area), [10.08])
        for row in reloaded.records {
            let document = try XCTUnwrap(PDFDocument(data: LitePDFReport.render(record: row, image: image())))
            let text = try XCTUnwrap(document.string)
            if row.id == "low-coverage" {
                XCTAssertNil(row.areaSeries)
                XCTAssertFalse(text.contains("10.08"))
            } else {
                XCTAssertEqual(row.areaSeries, .current)
                XCTAssertTrue(text.contains("10.08"))
                XCTAssertTrue(text.contains("補值"))
            }
            XCTAssertNil(row.cloudSync)
        }
        XCTAssertEqual(try Data(contentsOf: index), before)
        XCTAssertTrue(reloaded.syncingRecordIDs.isEmpty)
    }
    func testWrongDimensionsOrOrientationNeverMisplaceAnOutline() {
        var r = record(); r.measurementContext?.imageWidth = 801
        XCTAssertNil(LitePDFReport.polygons(r, image: image()))
        let rotated = UIImage(cgImage: image().cgImage!, scale: 1, orientation: .right)
        XCTAssertNil(LitePDFReport.polygons(record(), image: rotated))
        XCTAssertFalse(LitePDFReport.areaLines(record(), image: rotated).joined().contains("10.08"))
    }
    func testSavedOutlinePreservesInteriorColourAndRemainsThinAtItsRegisteredEdge() throws {
        let row = record()
        let pageSize = CGSize(width: 595.28, height: 841.89)
        let photo = image()
        let selection = try LiteTimelineSelection(group:.init(id:try XCTUnwrap(row.woundID), name:"TEST"),
                                                  records:[row])
        let file = try LiteTimelinePDF.export(selection, photos:true) { _ in photo }
        defer { file.remove() }
        let page = try XCTUnwrap(PDFDocument(url:file.url)?.page(at:0))
        let scale: CGFloat = 4
        let raster = CGSize(width:pageSize.width * scale,height:pageSize.height * scale)
        let thumb = page.thumbnail(of:raster, for:.mediaBox)
        func pixel(_ image: UIImage, _ x: CGFloat, _ y: CGFloat, size: CGSize) throws -> [UInt8] {
            var bytes = [UInt8](repeating:0, count:4)
            try bytes.withUnsafeMutableBytes { raw in
                let ctx = try XCTUnwrap(CGContext(data:raw.baseAddress, width:1, height:1, bitsPerComponent:8,
                    bytesPerRow:4, space:CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue))
                ctx.draw(try XCTUnwrap(image.cgImage), in:CGRect(x:-x, y:y-size.height,
                                                                 width:size.width, height:size.height))
            }
            return bytes
        }
        let inside = try pixel(thumb,297 * scale,504 * scale,size:raster)
        let original = try pixel(photo,400,300,size:photo.size)
        for channel in 0..<3 {
            XCTAssertLessThanOrEqual(abs(Int(inside[channel]) - Int(original[channel])),12)
        }
        let outside = try pixel(thumb,163 * scale,405 * scale,size:raster)
        XCTAssertGreaterThan(outside[0],228)
        XCTAssertLessThan(abs(Int(outside[0]) - Int(outside[1])),5)
        // At four rendered pixels per printed point, the left edge of this
        // 800 × 600 fixture is near x=232 pt. The outline must not fill the box.
        let samples = try (912...946).map { try pixel(thumb,CGFloat($0),504 * scale,size:raster) }
        let teal = samples.filter { Int($0[1]) - Int($0[0]) > 40 && Int($0[2]) - Int($0[0]) > 40 }
        XCTAssertGreaterThanOrEqual(teal.count,1)
        XCTAssertLessThanOrEqual(teal.count,5)
    }
    func testReportPhotoUsesSourcePixelsAndBoundsLargePhotographs() throws {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 3
        let portrait = UIGraphicsImageRenderer(size: CGSize(width:240,height:640), format:format).image { c in
            UIColor.darkGray.setFill()
            c.fill(CGRect(x:0,y:0,width:240,height:640))
        }
        let raster = try XCTUnwrap(LitePDFReport.reportPhoto(portrait).cgImage)
        XCTAssertEqual(raster.width,600)
        XCTAssertEqual(raster.height,1600)
        let small = try XCTUnwrap(LitePDFReport.reportPhoto(image()).cgImage)
        XCTAssertEqual(small.width,800)
        XCTAssertEqual(small.height,600)
    }

    func testDetailReportKeepsEachDatedPhotoOnItsOwnPage() throws {
        func target(dark: Bool) -> UIImage {
            let f = UIGraphicsImageRendererFormat()
            f.scale = 1
            return UIGraphicsImageRenderer(size: CGSize(width:800,height:600),format:f).image { painter in
                UIColor(white:dark ? 0.16 : 0.95,alpha:1).setFill()
                painter.fill(CGRect(x:0,y:0,width:800,height:600))
                let box = CGRect(x:240,y:160,width:320,height:280)
                UIColor(red:0.62,green:0.22,blue:0.27,alpha:1).setFill()
                painter.fill(box)
                painter.cgContext.saveGState()
                painter.cgContext.clip(to:box)
                for i in 0..<95 {
                    let x = 240 + (i * 71) % 320, y = 160 + (i * 37) % 280
                    UIColor(red:0.84,green:0.43,blue:0.45,alpha:0.85).setFill()
                    painter.cgContext.fillEllipse(in:CGRect(x:x,y:y,width:6+i%9,height:3+i%5))
                }
                painter.cgContext.restoreGState()
                let ink = dark ? UIColor.white : UIColor.black
                ("合成材質標靶  |  SYNTHETIC" as NSString).draw(at:CGPoint(x:70,y:502),
                    withAttributes:[.font:UIFont.systemFont(ofSize:22),.foregroundColor:ink])
            }
        }
        var first=record(), last=record()
        first.id="detail-A"; first.dateISO="2026-10-21T01:00:00Z"
        last.id="detail-B"; last.dateISO="2026-10-22T01:00:00Z"
        last.surfaceCm2=8.25; last.projectedCm2=8.02
        let group=LiteWoundGroup(id:try XCTUnwrap(first.woundID),name:"合成材質標靶",location:first.woundLocation)
        let selection=try LiteTimelineSelection(group:group,records:[last,first])
        let photos=[first.id:target(dark:false),last.id:target(dark:true)]
        let copy=try LiteTimelinePDF.export(selection,photos:true) { photos[$0.id] }
        defer { copy.remove() }
        let doc=try XCTUnwrap(PDFDocument(url:copy.url))
        XCTAssertEqual(doc.pageCount,3)
        XCTAssertTrue(try XCTUnwrap(doc.page(at:0)?.string).contains("觀察紀錄索引"))
        XCTAssertTrue(try XCTUnwrap(doc.page(at:1)?.string).contains("10.08"))
        XCTAssertTrue(try XCTUnwrap(doc.page(at:2)?.string).contains("8.25"))
        let attachment=XCTAttachment(data:try Data(contentsOf:copy.url),uniformTypeIdentifier:"com.adobe.pdf")
        attachment.name="WoundAILite-timeline-photo-detail.pdf"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    func testMalformedAndOutOfBoundsContoursAreRejectedWithoutInventingAnotherMask() {
        for json in ["[[[240],[560,160],[560,440]]]", "[[[240,160],[800,160],[560,440]]]", "[]", "broken"] {
            var r = record(); r.polysJson = json
            XCTAssertNil(LitePDFReport.polygons(r, image: image()))
        }
        XCTAssertEqual(LitePDFReport.polygons(record(), image: image())?.first?.first, [240,160])
    }
    func testMissingPhotoStillProducesATruthfulReportWithoutCloudDownload() throws {
        let pdf = try XCTUnwrap(PDFDocument(data: LitePDFReport.render(record: record(), image: nil)))
        XCTAssertTrue(pdf.string?.contains("本機照片已不存在") == true)
        XCTAssertFalse(pdf.string?.contains("10.08") == true)
    }
    func testQualityWarningsAreKeptAndLongNotesPaginate() throws {
        var r = record()
        r.measurementContext?.warnings = (1...12).map { "第\($0)項拍攝備註：" + String(repeating: "光線不足時請留意圈選範圍。", count: 8) }
        let pdf = try XCTUnwrap(PDFDocument(data: LitePDFReport.render(record: r, image: image())))
        XCTAssertGreaterThan(pdf.pageCount, 1)
        XCTAssertTrue(pdf.string?.contains("第12項拍攝備註") == true)
    }
    @MainActor
    func testExportDoesNotWriteRecordIndexOrCreateRevision() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("records.json")
        let store = LiteStore(fileURL: file); XCTAssertTrue(store.add(record()))
        let before = try Data(contentsOf: file)
        _ = LitePDFReport.render(record: store.records[0], image: image())
        XCTAssertEqual(try Data(contentsOf: file), before)
        XCTAssertTrue(store.syncingRecordIDs.isEmpty)
    }
    func testTemporaryCopyIsExcludedFromBackupAndCleanupPreservesOtherFiles() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let first = try LitePDFShare(data: LitePDFReport.render(record: record(), image: nil), directory: directory)
        let second = try LitePDFShare(data: LitePDFReport.render(record: record(), image: image()), directory: directory)
        XCTAssertNotEqual(first.url, second.url)
        XCTAssertEqual(try first.url.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
        let original = directory.appendingPathComponent("original.enc"); try Data("preserve".utf8).write(to: original)
        first.remove(); XCTAssertFalse(FileManager.default.fileExists(atPath: first.url.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: second.url.path))
        LitePDFShare.purgeAfterLaunch(directory: directory)
        XCTAssertFalse(FileManager.default.fileExists(atPath: second.url.path))
        XCTAssertEqual(try Data(contentsOf: original), Data("preserve".utf8))
    }
    func testNonPDFBytesCannotBeSharedAsAReport() {
        XCTAssertThrowsError(try LitePDFShare(data: Data("invalid".utf8)))
    }
}

extension LitePDFReportTests {
    private func timelineRequest(photos: Bool = LiteTimelineExportRequest.defaultPhotos,
                                 language: Locale = LiteReportCopy.originalLocale) throws -> LiteTimelineExportRequest {
        var row = record()
        row.woundID = "sample"
        var other = row
        other.id = "other"; other.woundID = "excluded"
        let selection = try LiteTimelineSelection(group: .init(id: "sample", name: "Paper"),
                                                   records: [row, other], locale: language)
        return LiteTimelineExportRequest(selection: selection, photos: photos)
    }

    func testTimelineSummaryUsesTheSelectedCountAndPhotoOptionInBothLanguages() throws {
        for language in [english, LiteReportCopy.originalLocale] {
            let en = language == english
            let included = try timelineRequest(language: language)
            let omitted = try timelineRequest(photos: false, language: language)
            XCTAssertTrue(included.photos)
            for request in [included, omitted] {
                XCTAssertEqual(request.selection.rows.count, 1)
                XCTAssertTrue(request.summary.contains(en ? "Records: 1" : "共 1 筆"))
                XCTAssertTrue(request.summary.contains(en ? "All dates" : "全部日期"))
                XCTAssertFalse(request.summary.contains("private-"))
            }
            XCTAssertEqual(included.shareTitle, en ? "Share PDF (1) with photos" : "分享 1 筆 PDF・含照片")
            XCTAssertEqual(omitted.shareTitle, en ? "Share PDF (1) without photos" : "分享 1 筆 PDF・不含照片")
            XCTAssertTrue(included.summary.contains(en ? "Includes available photos and outlines" : "附上可讀取的照片與圈選"))
            XCTAssertTrue(omitted.summary.contains(en ? "No photos or outlines" : "不附照片與圈選"))
            XCTAssertEqual(included.selection.copy.text("取消製作"), en ? "Cancel export" : "取消製作")
            let changed = "報告內容已變更，請重新確認後再產生 PDF。"
            XCTAssertEqual(included.selection.copy.text(changed),
                           en ? "Report contents changed. Review your selection and create the PDF again." : changed)
        }
    }

    func testTimelineRequestRejectsChangedPhotosDatesOrSameCountReplacements() throws {
        let request = try timelineRequest()
        let old = request.selection
        XCTAssertTrue(request.matches(old, photos: true))
        XCTAssertFalse(request.matches(old, photos: false))
        let first = try XCTUnwrap(old.rows.first)
        let day = try XCTUnwrap(old.date(of: first))
        let changedRange = try LiteTimelineSelection(group: old.group, records: [first], first: day, last: day)
        XCTAssertFalse(request.matches(changedRange, photos: true))
        var revised = first; revised.polysJson = nil
        let replaced = try LiteTimelineSelection(group: old.group, records: [revised])
        XCTAssertFalse(request.matches(replaced, photos: true))
        var newPhoto = first; newPhoto.imageName = "replacement.jpg"
        let other = try LiteTimelineSelection(group: old.group, records: [newPhoto])
        XCTAssertFalse(request.matches(other, photos: true))
    }

    @MainActor
    func testTimelineCancelAndStaleCompletionNeverOfferAFileAndRetryIsUnlocked() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let flow = LiteTimelineExportFlow()
        let request = try timelineRequest()
        let pdf = LitePDFReport.render(record: record(), image: image())
        let cancelled = try LitePDFShare(data: pdf, directory: directory)
        let stale = try LitePDFShare(data: pdf, directory: directory)
        let other = try LitePDFShare(data: pdf, directory: directory)
        let first = try XCTUnwrap(flow.begin(request, stillCurrent: { true }, render: { _ in cancelled }))
        XCTAssertTrue(flow.creating)
        XCTAssertTrue(flow.locked)
        XCTAssertEqual(flow.active?.summary, request.summary)
        XCTAssertNil(flow.begin(request, stillCurrent: { true }, render: { _ in other }))
        flow.cancel()
        await first.value
        XCTAssertNil(flow.share)
        XCTAssertFalse(flow.locked)
        XCTAssertNil(flow.problem)
        XCTAssertFalse(FileManager.default.fileExists(atPath: cancelled.url.path))
        let second = try XCTUnwrap(flow.begin(request, stillCurrent: { false }, render: { _ in stale }))
        await second.value
        XCTAssertFalse(flow.locked)
        XCTAssertNil(flow.share)
        XCTAssertNotNil(flow.problem)
        XCTAssertFalse(FileManager.default.fileExists(atPath: stale.url.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: other.url.path))
    }

    @MainActor
    func testTimelineRenderFailureThenRetryUsesNewOptionUntilSheetDismissal() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let flow = LiteTimelineExportFlow()
        let included = try timelineRequest(), omitted = try timelineRequest(photos: false)
        let first = try XCTUnwrap(flow.begin(included, stillCurrent: { true }, render: { _ in
            throw LiteTimelineError.invalidSelection
        }))
        await first.value
        XCTAssertFalse(flow.locked)
        XCTAssertNotNil(flow.problem)
        XCTAssertNil(flow.share)
        let retry = try XCTUnwrap(flow.begin(omitted, stillCurrent: { true }, render: { request in
            try LiteTimelinePDF.export(request.selection, photos: request.photos, image: { _ in nil }, directory: directory)
        }))
        await retry.value
        let item = try XCTUnwrap(flow.share)
        XCTAssertTrue(flow.locked)
        XCTAssertFalse(flow.creating)
        XCTAssertNil(flow.problem)
        let doc = try XCTUnwrap(PDFDocument(url: item.url))
        XCTAssertTrue(doc.string?.contains("照片與圈選依選項省略") == true)
        flow.share = nil
        XCTAssertTrue(flow.locked)
        flow.finishSharing()
        XCTAssertFalse(flow.locked)
        XCTAssertFalse(FileManager.default.fileExists(atPath: item.url.path))
    }
}

extension LitePDFReportTests {
    @MainActor
    func testTimelineMissingPhotosRequireOneDecisionUsingTheCompletedReport() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let flow = LiteTimelineExportFlow()
        for locale in [english, LiteReportCopy.originalLocale] {
            var one = record()
            one.woundID = "sample"
            var two = one
            two.id = "second"; two.imageName = "another-photo"
            let selection = try LiteTimelineSelection(group: .init(id: "sample", name: "Paper"),
                                                       records: [one, two], locale: locale)
            let request = LiteTimelineExportRequest(selection: selection, photos: true)
            let file = try LiteTimelinePDF.export(selection, photos: true, image: { row in
                row.id == one.id ? self.image() : nil
            }, directory: directory)
            XCTAssertEqual(file.missingTimelinePhotos, 1)
            let task = try XCTUnwrap(flow.begin(request, stillCurrent: { true }, render: { _ in file }))
            await task.value
            XCTAssertTrue(flow.locked)
            XCTAssertFalse(flow.creating)
            XCTAssertNil(flow.share)
            XCTAssertEqual(flow.photoNotice, locale == english
                ? "Records: 2. Photos included: 1. Unreadable photos: 1. Share this PDF anyway?"
                : "共 2 筆紀錄，PDF 已附 1 張照片。另有 1 張無法讀取，仍要分享嗎？")
            XCTAssertNil(flow.begin(request, stillCurrent: { true }))
            flow.confirmPartial { $0.matches(selection, photos: true) }
            XCTAssertNil(flow.photoNotice)
            XCTAssertEqual(flow.share?.id, file.id)
            flow.confirmPartial { _ in XCTFail("duplicate confirmation"); return false }
            flow.finishSharing()
            XCTAssertFalse(FileManager.default.fileExists(atPath: file.url.path))
        }
    }

    @MainActor
    func testTimelineMissingAllPhotosCancelOrSelectionChangeCleansFileAndAllowsCompleteRetry() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let flow = LiteTimelineExportFlow()
        let request = try timelineRequest()
        for cancel in [true, false] {
            let file = try LiteTimelinePDF.export(request.selection, photos: true, image: { _ in nil }, directory: directory)
            let task = try XCTUnwrap(flow.begin(request, stillCurrent: { true }, render: { _ in file }))
            await task.value
            XCTAssertEqual(flow.photoNotice, "共 1 筆紀錄，PDF 已附 0 張照片。另有 1 張無法讀取，仍要分享嗎？")
            if cancel { flow.cancel() } else { flow.confirmPartial { _ in false } }
            XCTAssertNil(flow.share)
            XCTAssertNil(flow.photoNotice)
            XCTAssertFalse(flow.locked)
            XCTAssertEqual(flow.problem == nil, cancel)
            XCTAssertFalse(FileManager.default.fileExists(atPath: file.url.path))
        }
        let complete = try LiteTimelinePDF.export(request.selection, photos: true, image: { _ in self.image() }, directory: directory)
        let task = try XCTUnwrap(flow.begin(request, stillCurrent: { true }, render: { _ in complete }))
        await task.value
        XCTAssertNil(flow.photoNotice)
        XCTAssertNil(flow.problem)
        XCTAssertEqual(flow.share?.id, complete.id)
        flow.finishSharing()
    }
}
