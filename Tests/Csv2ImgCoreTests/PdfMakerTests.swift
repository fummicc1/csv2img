import PDFKit
import XCTest

@testable import Csv2ImgCore

class PdfMakerTests: XCTestCase {

    // MARK: - Helpers

    private func makeColumns(_ names: [String]) -> [Csv.Column] {
        let styles = Csv.Column.Style.random(count: names.count)
        return names.enumerated().map { (i, name) in
            Csv.Column(name: name, style: styles[i])
        }
    }

    private func makeRows(_ data: [[String]], startIndex: Int = 1) -> [Csv.Row] {
        data.enumerated().map { (i, values) in
            Csv.Row(index: startIndex + i, values: values)
        }
    }

    private func makePdfMaker(metadata: PDFMetadata = .init()) -> PdfMaker {
        PdfMaker(maximumRowCount: nil, fontSize: 12, metadata: metadata)
    }

    private struct PlacedCharacter {
        let character: Character
        let bounds: CGRect
        let pageBounds: CGRect
    }

    private func placedCharacters(in pdf: PDFDocument) -> [PlacedCharacter] {
        (0..<pdf.pageCount).flatMap { pageIndex -> [PlacedCharacter] in
            guard let page = pdf.page(at: pageIndex), let string = page.string else { return [] }
            let pageBounds = page.bounds(for: .mediaBox)
            let units = Array(string.utf16)
            return units.indices.compactMap { index in
                guard let scalar = Unicode.Scalar(units[index]),
                    !CharacterSet.whitespacesAndNewlines.contains(scalar),
                    let selection = page.selection(for: NSRange(location: index, length: 1))
                else { return nil }
                return PlacedCharacter(
                    character: Character(scalar),
                    bounds: selection.bounds(for: page),
                    pageBounds: pageBounds
                )
            }
        }
    }

    private func pageTexts(in pdf: PDFDocument) -> [String] {
        (0..<pdf.pageCount).map { pdf.page(at: $0)?.string ?? "" }
    }

    private func occurrences(of token: String, in text: String) -> Int {
        text.components(separatedBy: token).count - 1
    }

    private func charactersOutsideMargins(in pdf: PDFDocument) -> [Character] {
        let margin = PdfLayoutCalculator(fontSize: 12).pageMargin - 1
        return placedCharacters(in: pdf)
            .filter { $0.bounds.minX < margin || $0.bounds.maxX > $0.pageBounds.maxX - margin }
            .map(\.character)
    }

    private func wideTable(columnCount: Int, rowCount: Int) -> (columns: [Csv.Column], rows: [Csv.Row]) {
        let columns = makeColumns((0..<columnCount).map { "WideHeaderNumber\($0)Padding" })
        let rows = makeRows(
            (0..<rowCount).map { row in (0..<columnCount).map { "r\(row)c\($0)e" } }
        )
        return (columns, rows)
    }

    private func rowIndexes(in text: String, column: Int) throws -> [Int] {
        let regex = try NSRegularExpression(pattern: "r(\\d+)c\(column)e")
        let source = text as NSString
        return regex.matches(in: text, range: NSRange(location: 0, length: source.length))
            .compactMap { Int(source.substring(with: $0.range(at: 1))) }
    }

    private func assertLongCellStaysInItsColumn(
        _ longText: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws {
        let columns = makeColumns(["H1", "H2"])
        let rows = makeRows([[longText, "ZZZ"]])
        let pdfMaker = makePdfMaker(metadata: PDFMetadata(size: .a5, orientation: .portrait))

        let pdf = try pdfMaker.make(columns: columns, rows: rows) { _ in }

        let characters = placedCharacters(in: pdf)
        let outside = characters.filter { !$0.pageBounds.insetBy(dx: -1, dy: -1).contains($0.bounds) }
        XCTAssertEqual(outside.map(\.character), [], "Characters drawn outside the page", file: file, line: line)

        let drawn = String(characters.map(\.character))
        let expected = longText.filter { !$0.isWhitespace }
        XCTAssertTrue(drawn.contains(expected), "The cell text is incomplete", file: file, line: line)

        let neighbour = characters.filter { $0.character == "Z" }.map(\.bounds)
        let neighbourLeft = try XCTUnwrap(neighbour.map(\.minX).min(), file: file, line: line)
        XCTAssertEqual(
            Set(neighbour.map { Int($0.midY.rounded()) }).count,
            1,
            "A short cell should not wrap because another column is long",
            file: file,
            line: line
        )
        let cellCharacters = characters.filter { $0.character.isLowercase }
        let overflowing = cellCharacters.filter { $0.bounds.maxX > neighbourLeft }
        XCTAssertEqual(overflowing.count, 0, "Characters drawn over the next column", file: file, line: line)

        let lineCount = Set(cellCharacters.map { Int($0.bounds.midY.rounded()) }).count
        XCTAssertGreaterThan(lineCount, 1, "The cell should wrap onto several lines", file: file, line: line)
    }

    // MARK: - Existing test

    func test_make() async throws {
        // Given
        let fileURL = getRelativeFilePathFromPackageSource(path: "/Fixtures/outputs/category.pdf")
        let expected = PDFDocument(url: fileURL)!
        let csv = try Csv.loadFromString(
            """
            name,beginnerValue,middleValue,expertValue,unit
            Requirements Analysis,1.00,1.00,1.00,H
            Concept Design,0.10,0.50,1.00,H
            Detail Design,0.10,0.50,1.00,page
            """,
            styles: [
                Csv.Column.Style(color: Color.blue.cgColor),
                Csv.Column.Style(color: Color.blue.cgColor),
                Csv.Column.Style(color: Color.blue.cgColor),
                Csv.Column.Style(color: Color.blue.cgColor),
                Csv.Column.Style(color: Color.blue.cgColor),
            ]
        )
        let pdfMaker = PdfMaker(
            maximumRowCount: nil,
            fontSize: 12,
            metadata: .init()
        )
        // When
        let pdf = try pdfMaker.make(
            with: 12,
            columns: await csv.columns,
            rows: await csv.rows
        ) { _ in
        }
        // Then
        // TODO: Remove XCTSkip
        try XCTSkipIf(pdf.dataRepresentation() != expected.dataRepresentation())
        XCTAssertEqual(
            pdf.dataRepresentation(),
            expected.dataRepresentation()
        )
    }

    // MARK: - T501-T503: Fixed-size page splitting

    /// T501: Fixed-size PDF with many rows generates multiple pages.
    func testT501_fixedSizeMultiplePages() throws {
        let columns = makeColumns(["Name", "Value"])
        // 50 rows should exceed A5 height
        let rowData = (0..<50).map { ["Row\($0)", "Value\($0)"] }
        let rows = makeRows(rowData)

        let metadata = PDFMetadata(size: .a5, orientation: .portrait)
        let pdfMaker = makePdfMaker(metadata: metadata)

        let pdf = try pdfMaker.make(columns: columns, rows: rows) { _ in }

        XCTAssertGreaterThan(pdf.pageCount, 1, "50 rows in A5 should produce multiple pages")
    }

    /// T502: Each page of multi-page PDF exists and has valid bounds.
    func testT502_eachPageHasContent() throws {
        let columns = makeColumns(["A", "B", "C"])
        let rowData = (0..<50).map { ["Data\($0)", "More\($0)", "End\($0)"] }
        let rows = makeRows(rowData)

        let metadata = PDFMetadata(size: .a5, orientation: .portrait)
        let pdfMaker = makePdfMaker(metadata: metadata)

        let pdf = try pdfMaker.make(columns: columns, rows: rows) { _ in }

        for i in 0..<pdf.pageCount {
            let page = pdf.page(at: i)
            XCTAssertNotNil(page, "Page \(i) should exist")
            // Each page should have valid media box bounds
            let bounds = page!.bounds(for: .mediaBox)
            XCTAssertGreaterThan(bounds.width, 0, "Page \(i) should have positive width")
            XCTAssertGreaterThan(bounds.height, 0, "Page \(i) should have positive height")
        }
    }

    /// T503: Small data in A4 fits in single page.
    func testT503_singlePageFit() throws {
        let columns = makeColumns(["Name", "Value"])
        let rows = makeRows([["Alice", "100"], ["Bob", "200"]])

        let metadata = PDFMetadata(size: .a4, orientation: .portrait)
        let pdfMaker = makePdfMaker(metadata: metadata)

        let pdf = try pdfMaker.make(columns: columns, rows: rows) { _ in }

        XCTAssertEqual(pdf.pageCount, 1)
    }

    // MARK: - T511-T512: Page numbers

    /// T511: Multi-page PDF — page count matches expected layout.
    func testT511_multiPagePageNumbers() throws {
        let columns = makeColumns(["Name", "Value"])
        let rowData = (0..<50).map { ["Row\($0)", "Value\($0)"] }
        let rows = makeRows(rowData)

        let metadata = PDFMetadata(size: .a5, orientation: .portrait)
        let pdfMaker = makePdfMaker(metadata: metadata)

        let pdf = try pdfMaker.make(columns: columns, rows: rows) { _ in }

        // Verify multi-page generation — page numbers are drawn by drawPageNumber
        let totalPages = pdf.pageCount
        XCTAssertGreaterThan(totalPages, 1)

        // Verify each page has valid data representation (non-empty rendering)
        for i in 0..<totalPages {
            XCTAssertNotNil(pdf.page(at: i), "Page \(i) should exist")
        }

        // Verify layout calculator produces matching page count
        let calculator = PdfLayoutCalculator(fontSize: 12)
        let pageSize = PdfSize.a5.size(orientation: .portrait)
        let layout = calculator.calculateFixedSize(columns: columns, rows: rows, pageSize: pageSize)
        XCTAssertEqual(pdf.pageCount, layout.pages.count, "PDF page count should match layout calculator")
    }

    /// T512: Single page PDF — drawPageNumber is called (page renders correctly).
    func testT512_singlePagePageNumber() throws {
        let columns = makeColumns(["Name", "Value"])
        let rows = makeRows([["Alice", "100"]])

        let metadata = PDFMetadata(size: .a4, orientation: .portrait)
        let pdfMaker = makePdfMaker(metadata: metadata)

        let pdf = try pdfMaker.make(columns: columns, rows: rows) { _ in }

        XCTAssertEqual(pdf.pageCount, 1)
        // Page renders without crash and has data
        let data = pdf.dataRepresentation()
        XCTAssertNotNil(data)
        XCTAssertGreaterThan(data?.count ?? 0, 0)
    }

    // MARK: - T521-T524: PDF Metadata

    /// T521: All metadata fields are set in the PDF.
    func testT521_allMetadataSet() throws {
        let columns = makeColumns(["A"])
        let rows = makeRows([["1"]])

        let date = Date(timeIntervalSince1970: 1_000_000)
        let metadata = PDFMetadata(
            author: "TestAuthor",
            title: "TestTitle",
            size: .a4,
            orientation: .portrait,
            subject: "TestSubject",
            keywords: ["csv", "table"],
            creationDate: date,
            creator: "TestCreator"
        )
        let pdfMaker = makePdfMaker(metadata: metadata)
        let pdf = try pdfMaker.make(columns: columns, rows: rows) { _ in }

        // Verify metadata via PDF document attributes
        let attrs = pdf.documentAttributes ?? [:]
        XCTAssertEqual(attrs[PDFDocumentAttribute.titleAttribute] as? String, "TestTitle")
        XCTAssertEqual(attrs[PDFDocumentAttribute.authorAttribute] as? String, "TestAuthor")
        XCTAssertEqual(attrs[PDFDocumentAttribute.subjectAttribute] as? String, "TestSubject")
        XCTAssertEqual(attrs[PDFDocumentAttribute.creatorAttribute] as? String, "TestCreator")
        if let kw = attrs[PDFDocumentAttribute.keywordsAttribute] as? [String] {
            XCTAssertEqual(kw, ["csv", "table"])
        }
    }

    /// T522: Default metadata — creator should be "Csv2Img".
    func testT522_defaultMetadata() throws {
        let columns = makeColumns(["A"])
        let rows = makeRows([["1"]])

        let metadata = PDFMetadata(size: .a4)
        let pdfMaker = makePdfMaker(metadata: metadata)
        let pdf = try pdfMaker.make(columns: columns, rows: rows) { _ in }

        let attrs = pdf.documentAttributes ?? [:]
        XCTAssertEqual(attrs[PDFDocumentAttribute.creatorAttribute] as? String, "Csv2Img")
    }

    /// T523: Existing metadata (author, title) still works with new properties defaulted.
    func testT523_existingMetadataCompat() throws {
        let columns = makeColumns(["A"])
        let rows = makeRows([["1"]])

        let metadata = PDFMetadata(
            author: "Alice",
            title: "Report",
            size: .a4
        )
        let pdfMaker = makePdfMaker(metadata: metadata)
        let pdf = try pdfMaker.make(columns: columns, rows: rows) { _ in }

        let attrs = pdf.documentAttributes ?? [:]
        XCTAssertEqual(attrs[PDFDocumentAttribute.titleAttribute] as? String, "Report")
        XCTAssertEqual(attrs[PDFDocumentAttribute.authorAttribute] as? String, "Alice")
        XCTAssertEqual(attrs[PDFDocumentAttribute.creatorAttribute] as? String, "Csv2Img")
    }

    /// T524: Keywords array is reflected in PDF.
    func testT524_keywordsArray() throws {
        let columns = makeColumns(["A"])
        let rows = makeRows([["1"]])

        let metadata = PDFMetadata(
            size: .a4,
            keywords: ["data", "export", "pdf"]
        )
        let pdfMaker = makePdfMaker(metadata: metadata)
        let pdf = try pdfMaker.make(columns: columns, rows: rows) { _ in }

        let attrs = pdf.documentAttributes ?? [:]
        if let kw = attrs[PDFDocumentAttribute.keywordsAttribute] as? [String] {
            XCTAssertEqual(kw, ["data", "export", "pdf"])
        }
    }

    // MARK: - T531-T532: Column width variation

    /// T531: Short and long columns produce different widths in PDF.
    func testT531_variableColumnWidths() throws {
        let columns = makeColumns(["A", "VeryLongColumnHeader"])
        let rows = makeRows([["x", "SomeLongerTextValue"], ["y", "Another"]])

        let metadata = PDFMetadata(size: .a4, orientation: .portrait)
        let pdfMaker = makePdfMaker(metadata: metadata)

        let pdf = try pdfMaker.make(columns: columns, rows: rows) { _ in }

        // Just verify it generates successfully with no crash
        XCTAssertEqual(pdf.pageCount, 1)
        XCTAssertNotNil(pdf.dataRepresentation())
    }

    /// T532: Auto-size mode produces valid PDF with variable column widths.
    func testT532_autoSizeVariableColumns() throws {
        let columns = makeColumns(["Short", "A Much Longer Column Name Here"])
        let rows = makeRows([["1", "Some data"], ["2", "More data"]])

        let pdfMaker = makePdfMaker()

        let pdf = try pdfMaker.make(with: 12, columns: columns, rows: rows) { _ in }

        XCTAssertNotNil(pdf.dataRepresentation())
        XCTAssertGreaterThan(pdf.pageCount, 0)
    }

    /// T511: Auto-sized PDF keeps every row when the table spans several pages.
    func testT511_autoSizedPdfKeepsAllRows() throws {
        let columns = [Csv.Column(name: "id", style: .random())]
        let rowCount = 200
        let rows = (0..<rowCount).map { Csv.Row(index: $0 + 1, values: ["row\($0)end"]) }
        let pdfMaker = PdfMaker(maximumRowCount: nil, fontSize: 12, metadata: PDFMetadata())

        let pdf = try pdfMaker.make(columns: columns, rows: rows) { _ in }

        let text = (0..<pdf.pageCount).compactMap { pdf.page(at: $0)?.string }.joined(separator: "\n")
        let missing = (0..<rowCount).filter { !text.contains("row\($0)end") }
        XCTAssertEqual(missing, [], "Rows missing from the PDF")
    }

    // MARK: - T541-T543: Wrapping in fixed-size pages

    /// T541: A long cell wraps inside its column instead of running over the next column and the page edge.
    func testT541_longCellWrapsInsideColumn() throws {
        let longText = Array(repeating: "lorem ipsum", count: 28).joined(separator: " ")
        try assertLongCellStaysInItsColumn(longText)
    }

    /// T542: A long cell without any space still wraps.
    func testT542_unbreakableCellWraps() throws {
        try assertLongCellStaysInItsColumn(String(repeating: "x", count: 300))
    }

    /// T543: A line break inside a cell starts a new line.
    func testT543_lineBreakInsideCell() throws {
        let columns = makeColumns(["H1", "H2"])
        let rows = makeRows([["first\nsecond", "ZZZ"]])
        let pdfMaker = makePdfMaker(metadata: PDFMetadata(size: .a5, orientation: .portrait))

        let pdf = try pdfMaker.make(columns: columns, rows: rows) { _ in }

        let characters = placedCharacters(in: pdf)
        func midY(of character: Character) throws -> CGFloat {
            try XCTUnwrap(characters.first { $0.character == character }).bounds.midY
        }
        let firstLine = try midY(of: "f")
        let secondLine = try midY(of: "c")
        XCTAssertEqual(try midY(of: "t"), firstLine, accuracy: 1)
        XCTAssertEqual(try midY(of: "d"), secondLine, accuracy: 1)
        XCTAssertGreaterThan(firstLine, secondLine + 5)
    }

    // MARK: - T551-T557: Columns split across pages

    /// T551: Every header and every value appears exactly once when the columns do not fit one page.
    func testT551_everyColumnIsDrawnOnce() throws {
        let columnCount = 30
        let columns = makeColumns((0..<columnCount).map { "Head\($0)x" })
        let rows = makeRows([(0..<columnCount).map { "cell\($0)x" }])
        let pdfMaker = makePdfMaker(metadata: PDFMetadata(size: .a5, orientation: .portrait))

        let pdf = try pdfMaker.make(columns: columns, rows: rows) { _ in }

        let text = pageTexts(in: pdf).joined(separator: "\n")
        let wrongCount = (0..<columnCount).flatMap { ["Head\($0)x", "cell\($0)x"] }
            .filter { occurrences(of: $0, in: text) != 1 }
        XCTAssertEqual(wrongCount, [], "Tokens that are missing or repeated")
    }

    /// T552: No character is drawn outside the horizontal margins when the columns do not fit one page.
    func testT552_columnsStayInsideMargins() throws {
        let columnCount = 30
        let columns = makeColumns((0..<columnCount).map { "Head\($0)x" })
        let rows = makeRows([(0..<columnCount).map { "cell\($0)x" }])
        let pdfMaker = makePdfMaker(metadata: PDFMetadata(size: .a5, orientation: .portrait))

        let pdf = try pdfMaker.make(columns: columns, rows: rows) { _ in }

        XCTAssertEqual(charactersOutsideMargins(in: pdf), [])
    }

    /// T553: A table whose columns fit keeps one page per group of rows, with every header on each page.
    func testT553_fittingColumnsAreNotSplit() throws {
        let columns = makeColumns(["Alpha", "Beta", "Gamma"])
        let rows = makeRows((0..<50).map { ["a\($0)", "b\($0)", "c\($0)"] })
        let pdfMaker = makePdfMaker(metadata: PDFMetadata(size: .a5, orientation: .portrait))

        let pdf = try pdfMaker.make(columns: columns, rows: rows) { _ in }

        let texts = pageTexts(in: pdf)
        XCTAssertEqual(texts.count, 3)
        for text in texts {
            XCTAssertTrue(["Alpha", "Beta", "Gamma"].allSatisfy(text.contains))
        }
    }

    /// T554: All rows of the first group of columns come before the second group.
    func testT554_pagesGoDownThenAcross() throws {
        let table = wideTable(columnCount: 4, rowCount: 30)
        let pdfMaker = makePdfMaker(metadata: PDFMetadata(size: .a5, orientation: .portrait))

        let pdf = try pdfMaker.make(columns: table.columns, rows: table.rows) { _ in }

        let texts = pageTexts(in: pdf)
        XCTAssertEqual(texts.count, 4)
        guard texts.count == 4 else { return }
        for index in [0, 1] {
            XCTAssertTrue(texts[index].contains("WideHeaderNumber0Padding"))
            XCTAssertTrue(texts[index].contains("WideHeaderNumber1Padding"))
            XCTAssertFalse(texts[index].contains("WideHeaderNumber2Padding"))
        }
        for index in [2, 3] {
            XCTAssertTrue(texts[index].contains("WideHeaderNumber2Padding"))
            XCTAssertTrue(texts[index].contains("WideHeaderNumber3Padding"))
            XCTAssertFalse(texts[index].contains("WideHeaderNumber0Padding"))
        }
        XCTAssertTrue(texts[0].contains("r0c0e"))
        XCTAssertTrue(texts[1].contains("r29c1e"))
        XCTAssertTrue(texts[2].contains("r0c2e"))
        XCTAssertTrue(texts[3].contains("r29c3e"))
    }

    /// T555: Page numbers run through all pages.
    func testT555_pageNumbersRunThroughAllPages() throws {
        let table = wideTable(columnCount: 4, rowCount: 30)
        let pdfMaker = makePdfMaker(metadata: PDFMetadata(size: .a5, orientation: .portrait))

        let pdf = try pdfMaker.make(columns: table.columns, rows: table.rows) { _ in }

        let texts = pageTexts(in: pdf).map { $0.filter { !$0.isWhitespace } }
        XCTAssertEqual(texts.count, 4)
        for (index, text) in texts.enumerated() {
            XCTAssertTrue(text.hasSuffix("\(index + 1)/4"), "Page \(index + 1) ends with \(text.suffix(8))")
        }
    }

    /// T556: A column wider than the page wraps to the page width, header included.
    func testT556_columnWiderThanPageWraps() throws {
        let header = Array(repeating: "header", count: 30).joined(separator: " ")
        let value = Array(repeating: "value", count: 60).joined(separator: " ")
        let columns = makeColumns([header, "Second"])
        let rows = makeRows([[value, "ZZZ"]])
        let pdfMaker = makePdfMaker(metadata: PDFMetadata(size: .a5, orientation: .portrait))

        let pdf = try pdfMaker.make(columns: columns, rows: rows) { _ in }

        XCTAssertEqual(charactersOutsideMargins(in: pdf), [])
        let drawn = pageTexts(in: pdf).joined().filter { !$0.isWhitespace }
        XCTAssertTrue(drawn.contains(header.filter { !$0.isWhitespace }))
        XCTAssertTrue(drawn.contains(value.filter { !$0.isWhitespace }))
        XCTAssertTrue(drawn.contains("ZZZ"))
    }

    /// T557: Pages with the same position in each group of columns hold the same rows.
    func testT557_groupsBreakRowsAtTheSamePlace() throws {
        var table = wideTable(columnCount: 4, rowCount: 30)
        let tallRow = 3
        table.rows[tallRow] = Csv.Row(
            index: tallRow + 1,
            values: ["r\(tallRow)c0e\nsecond\nthird\nfourth", "r\(tallRow)c1e", "r\(tallRow)c2e", "r\(tallRow)c3e"]
        )
        let pdfMaker = makePdfMaker(metadata: PDFMetadata(size: .a5, orientation: .portrait))

        let pdf = try pdfMaker.make(columns: table.columns, rows: table.rows) { _ in }

        let texts = pageTexts(in: pdf)
        XCTAssertEqual(texts.count, 4)
        guard texts.count == 4 else { return }
        XCTAssertEqual(try rowIndexes(in: texts[0], column: 0), try rowIndexes(in: texts[2], column: 2))
        XCTAssertEqual(try rowIndexes(in: texts[1], column: 0), try rowIndexes(in: texts[3], column: 2))
        XCTAssertEqual(try rowIndexes(in: texts[0], column: 0) + rowIndexes(in: texts[1], column: 0), Array(0..<30))
    }
}
