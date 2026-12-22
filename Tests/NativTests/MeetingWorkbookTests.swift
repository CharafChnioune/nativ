import XCTest

/// An action list that lives in an Excel file. Every workbook here is made in the test.
@MainActor
final class MeetingWorkbookTests: XCTestCase {
    private typealias Role = MeetingWorkbookLink.Role

    /// A workbook with one tab. A whole number is stored as a number, "d:46000" as a date; every cell has style 1.
    private func workbook(_ rows: [Int: [String]], table: String? = nil) throws -> Data {
        let main = "http://schemas.openxmlformats.org/spreadsheetml/2006/main"
        let relations = "http://schemas.openxmlformats.org/package/2006/relationships"
        let office = "http://schemas.openxmlformats.org/officeDocument/2006/relationships"
        let width = rows.values.map(\.count).max() ?? 1
        let sheetRows = rows.sorted { $0.key < $1.key }.map { number, cells in
            "<row r=\"\(number)\" ht=\"30\" customHeight=\"1\">" + cells.enumerated().map { column, text in
                let address = ExcelTemplate.address(row: number, column: column + 1)
                if text.isEmpty { return "<c r=\"\(address)\" s=\"1\"/>" }
                if text.hasPrefix("d:") { return "<c r=\"\(address)\" s=\"2\"><v>\(text.dropFirst(2))</v></c>" }
                if text.hasPrefix("f:") { return "<c r=\"\(address)\" s=\"1\" t=\"str\"><f>T(\"\(text.dropFirst(2))\")</f><v>\(text.dropFirst(2))</v></c>" }
                if Int(text) != nil { return "<c r=\"\(address)\" s=\"1\"><v>\(text)</v></c>" }
                return "<c r=\"\(address)\" s=\"1\" t=\"inlineStr\"><is><t>\(text)</t></is></c>"
            }.joined() + "</row>"
        }.joined()
        var files = [
            ("[Content_Types].xml", "<Types xmlns=\"http://schemas.openxmlformats.org/package/2006/content-types\">"
                + "<Default Extension=\"rels\" ContentType=\"application/vnd.openxmlformats-package.relationships+xml\"/>"
                + "<Default Extension=\"xml\" ContentType=\"application/xml\"/></Types>"),
            ("_rels/.rels", "<Relationships xmlns=\"\(relations)\"><Relationship Id=\"rId1\" Type=\"\(office)/officeDocument\" Target=\"xl/workbook.xml\"/></Relationships>"),
            ("xl/workbook.xml", "<workbook xmlns=\"\(main)\" xmlns:r=\"\(office)\"><sheets><sheet name=\"Acties\" sheetId=\"1\" r:id=\"rId1\"/></sheets></workbook>"),
            ("xl/_rels/workbook.xml.rels", "<Relationships xmlns=\"\(relations)\"><Relationship Id=\"rId1\" Type=\"\(office)/worksheet\" Target=\"worksheets/sheet1.xml\"/></Relationships>"),
            ("xl/styles.xml", "<styleSheet xmlns=\"\(main)\"><cellXfs count=\"3\"><xf numFmtId=\"0\"/><xf numFmtId=\"0\"/><xf numFmtId=\"14\"/></cellXfs></styleSheet>"),
            ("xl/worksheets/sheet1.xml", "<worksheet xmlns=\"\(main)\" xmlns:r=\"\(office)\">"
                + "<dimension ref=\"A1:\(ExcelTemplate.address(row: rows.keys.max() ?? 1, column: width))\"/><sheetData>\(sheetRows)</sheetData>"
                + (table == nil ? "" : "<tableParts count=\"1\"><tablePart r:id=\"rId1\"/></tableParts>") + "</worksheet>"),
        ]
        if let table {
            files.append(("xl/worksheets/_rels/sheet1.xml.rels", "<Relationships xmlns=\"\(relations)\"><Relationship Id=\"rId1\" Type=\"\(office)/table\" Target=\"../tables/table1.xml\"/></Relationships>"))
            files.append(("xl/tables/table1.xml", "<table xmlns=\"\(main)\" id=\"1\" name=\"Acties\" displayName=\"Acties\" ref=\"\(table)\"><autoFilter ref=\"\(table)\"/></table>"))
        }
        var package = OfficePackage()
        for (path, content) in files {
            package.set(path, Data(("<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"yes\"?>" + content).utf8))
        }
        return try package.data()
    }

    private func link(_ data: Data, path: String = "/tmp/lijst.xlsx") throws -> MeetingWorkbookLink {
        let tabs = try MeetingWorkbook.tabs(of: data)
        let found = try XCTUnwrap(MeetingWorkbook.proposal(for: tabs, path: path))
        return MeetingWorkbook.named(found, in: tabs.first { $0.name == found.sheet }?.grid ?? [:])
    }

    private func grid(_ data: Data) throws -> MeetingWorkbook.Grid { try MeetingWorkbook.tabs(of: data)[0].grid }

    private let day = Calendar.current.date(from: DateComponents(year: 2026, month: 12, day: 22, hour: 12))!

    /// The ten layouts of real action lists: where the header is and what each column is called.
    func testTheColumnsOfTenLayoutsAreFound() {
        let layouts: [(header: [String], row: Int, columns: [Role: Int])] = [
            (["Datum", "Actie", "Actiehouder", "Vervaldatum", "Status inputs", "Priority", "Weightage"], 1, [.date: 1, .text: 2, .owner: 3, .due: 4, .status: 5]),
            (["deadline / afgerond", "Actie", "doelgroep", "wie", "Opmerking"], 2, [.due: 1, .text: 2, .owner: 4, .remark: 5]),
            (["ActieID", "Actiehouder", "Onderwerp", "Actie omschrijving", "Opmerking", "Status", "Deadline"], 3,
             [.number: 1, .owner: 2, .text: 4, .remark: 5, .status: 6, .due: 7]),
            (["Nr", "Beschrijving", "Wie", "Extra info", "Status"], 6, [.number: 1, .text: 2, .owner: 3, .remark: 4, .status: 5]),
            (["#", "Datum", "Actie", "Actiehouder", "Status", "Onderwerp", "Issue nr. JIRA", "Opmerking op datum"], 2,
             [.number: 1, .date: 2, .text: 3, .owner: 4, .status: 5, .remark: 8]),
            (["#", "Datum", "Besluit", "Genomen door", "Opmerking"], 1, [.number: 1, .date: 2, .text: 3, .owner: 4, .remark: 5]),
            (["Actie", "Actiehouder", "Gereed?"], 1, [.text: 1, .owner: 2, .done: 3]),
            (["Actie", "Opmerking", "opdracht", "Uitgevoerd"], 3, [.text: 1, .remark: 2, .done: 4]),
            (["Onderdeel", "actie", "actiehouder"], 1, [.text: 2, .owner: 3]),
            // No column is called an action here: it is the one with the most text.
            (["Uitzoekwerk", "", "ruimte", "aktiehouder", "gereed"], 1, [.text: 1, .owner: 4, .done: 5]),
        ]
        for layout in layouts {
            var grid: MeetingWorkbook.Grid = [:]
            if layout.row > 1 { grid[1] = [1: "Actielijst bouwteam"] }
            grid[layout.row] = Dictionary(uniqueKeysWithValues: layout.header.enumerated().filter { !$0.element.isEmpty }.map { ($0.offset + 1, $0.element) })
            let text = layout.columns[.text] ?? 1
            for row in layout.row + 1...layout.row + 3 {
                grid[row] = Dictionary(uniqueKeysWithValues: layout.header.indices.map { ($0 + 1, $0 + 1 == text ? "De tekening van de kelder nakijken" : "Done") })
            }
            let found = MeetingWorkbook.proposal(for: [.init(name: "Blad1", grid: grid)], path: "/tmp/a.xlsx")
            XCTAssertEqual(found?.headerRow, layout.row, "\(layout.header)")
            XCTAssertEqual(found?.columns, Dictionary(uniqueKeysWithValues: layout.columns.map { ($0.key.rawValue, $0.value) }), "\(layout.header)")
        }
    }

    func testLinkingReadsTheRowsAndUpdatingWritesOnlyWhatChanged() throws {
        let data = try workbook([
            1: ["Actielijst bouwteam"],
            3: ["Nr", "Actie", "Actiehouder", "Status", "Opmerking"],
            4: ["1", "Tekening nakijken", "Sam", "Open", ""],
            5: ["2", "Offerte opvragen", "Noor", "Done", "Binnen"],
            6: ["3", "Planning rondsturen", "", "Open", ""],
        ])
        let link = try link(data)
        XCTAssertEqual(link.headerRow, 3)
        var (items, _, written, report, _) = try MeetingWorkbook.sync([], with: data, link: link, write: false)
        XCTAssertNil(written)
        XCTAssertEqual(items.map(\.text), ["Tekening nakijken", "Offerte opvragen", "Planning rondsturen"])
        XCTAssertEqual(items.map(\.status), [.open, .done, .open])
        XCTAssertEqual(items.map(\.owner), ["Sam", "Noor", nil])
        XCTAssertEqual(items.map { $0.place?.row }, [4, 5, 6])
        XCTAssertEqual(report, .init())

        // A meeting closes the first action, adds a remark to the third, and brings a new action and a decision.
        items[0].status = .done
        items[2].remark = "Besproken"
        items.append(MeetingItem(kind: .action, text: "Vergunning aanvragen", owner: "Sam", due: "2027-01-15"))
        items.append(MeetingItem(kind: .decision, text: "We starten in maart", status: .done))
        let waiting = try MeetingWorkbook.sync(items, with: data, link: link, write: false)
        XCTAssertNil(waiting.data)
        XCTAssertEqual(waiting.report, .init(changed: 2, added: 1, kept: 1))

        let updated = try MeetingWorkbook.sync(items, with: data, link: link, write: true, date: day)
        XCTAssertEqual(updated.report, .init(changed: 2, added: 1, kept: 1))
        let after = try grid(try XCTUnwrap(updated.data))
        // "Done" is the file's own word; the new row has the next number and the file's word for open.
        XCTAssertEqual(after[4], [1: "1", 2: "Tekening nakijken", 3: "Sam", 4: "Done"])
        XCTAssertEqual(after[5], try grid(data)[5])
        XCTAssertEqual(after[6]?[5], "Besproken")
        XCTAssertEqual(after[7], [1: "4", 2: "Vergunning aanvragen", 3: "Sam", 4: "Open"])
        XCTAssertNil(after[8])
        XCTAssertEqual(updated.items.first { $0.text == "Vergunning aanvragen" }?.place?.row, 7)
        XCTAssertNil(updated.items.first { $0.kind == .decision }?.place)

        // The new row looks like the last one, and the tab says how far it reaches now.
        let sheet = try XCTUnwrap(OfficePackage(try XCTUnwrap(updated.data)).xml("xl/worksheets/sheet1.xml").rootElement())
        let row = try XCTUnwrap(sheet.elements.first { $0.localName == "sheetData" }?.elements.first { $0.integer("r") == 7 })
        XCTAssertEqual(row.attribute(forName: "ht")?.stringValue, "30")
        XCTAssertEqual(row.elements.map { $0.integer("s") }, [1, 1, 1, 1, 1])
        XCTAssertEqual(sheet.elements.first { $0.localName == "dimension" }?.attribute(forName: "ref")?.stringValue, "A1:E7")

        // Nothing is left to do: a second round writes nothing.
        let again = try MeetingWorkbook.sync(updated.items, with: try XCTUnwrap(updated.data), link: updated.link, write: true, date: day)
        XCTAssertNil(again.data)
        XCTAssertEqual(again.report, .init(kept: 1))
        XCTAssertEqual(again.items.map(\.id), updated.items.map(\.id))
    }

    func testAColleaguesChangeIsTakenOverAndAChangeOnBothSidesIsLeftAlone() throws {
        let rows = [
            1: ["Actie", "Wie", "Status"],
            2: ["Tekening nakijken", "Sam", "Open"],
            3: ["Offerte opvragen", "Noor", "Open"],
        ]
        let link = try link(try workbook(rows))
        var items = try MeetingWorkbook.sync([], with: try workbook(rows), link: link, write: false).items

        // In the file a colleague drops the first action and hands the second to someone else; the meeting closed the first.
        var theirs = rows
        theirs[2] = ["Tekening nakijken", "Sam", "Vervallen"]
        theirs[3] = ["Offerte opvragen", "Ravi", "Open"]
        items[0].status = .done
        let result = try MeetingWorkbook.sync(items, with: try workbook(theirs), link: link, write: true)
        XCTAssertNil(result.data)
        XCTAssertEqual(result.report.skipped.count, 1)
        XCTAssertTrue(result.report.skipped[0].contains("2"))
        XCTAssertEqual(result.items[0].status, .done)
        XCTAssertEqual(result.items[1].owner, "Ravi")
    }

    func testRowsThatMovedAreFoundAndARowThatLeftTheFileLeavesTheList() throws {
        let rows = [
            1: ["Actie", "Wie", "Status"],
            2: ["Tekening nakijken", "Sam", "Open"],
            3: ["Offerte opvragen", "Noor", "Open"],
            4: ["Planning rondsturen", "Sam", "Open"],
        ]
        let link = try link(try workbook(rows))
        var items = try MeetingWorkbook.sync([], with: try workbook(rows), link: link, write: false).items
        // A title was put above the list, the second row was removed and a new one was added at the top.
        let moved = [
            1: ["Bouwteam", "december"],
            2: ["Actie", "Wie", "Status"],
            3: ["Sleutels ophalen", "Ravi", "Open"],
            4: ["Planning rondsturen", "Sam", "Open"],
            5: ["Tekening nakijken", "Sam", "Open"],
        ]
        items[0].status = .done
        let result = try MeetingWorkbook.sync(items, with: try workbook(moved), link: link, write: true)
        XCTAssertEqual(result.link.headerRow, 2)
        XCTAssertEqual(result.items.map(\.text), ["Sleutels ophalen", "Planning rondsturen", "Tekening nakijken"])
        XCTAssertEqual(result.items[2].id, items[0].id)
        XCTAssertEqual(result.items[1].id, items[2].id)
        XCTAssertEqual(try grid(try XCTUnwrap(result.data))[5]?[3], "Gereed")
        XCTAssertEqual(result.report, .init(changed: 1))

        // Without its header the list is not guessed at.
        XCTAssertThrowsError(try MeetingWorkbook.sync(items, with: try workbook([1: ["Iets", "anders"], 2: ["a", "b"]]), link: link, write: true))
    }

    func testATableGrowsAndADoneColumnGetsTheFilesOwnMark() throws {
        let ticks = try workbook([1: ["Actie", "Actiehouder", "Gereed?"], 2: ["Tekening nakijken", "Sam", "ja"], 3: ["Offerte opvragen", "Noor", ""]], table: "A1:C3")
        let link = try link(ticks)
        XCTAssertEqual(link.column(.done), 3)
        var items = try MeetingWorkbook.sync([], with: ticks, link: link, write: false).items
        XCTAssertEqual(items.map(\.status), [.done, .open])
        items[1].status = .done
        items.append(MeetingItem(kind: .action, text: "Vergunning aanvragen"))
        let result = try MeetingWorkbook.sync(items, with: ticks, link: link, write: true, date: day)
        let data = try XCTUnwrap(result.data)
        XCTAssertEqual(try grid(data)[3]?[3], "ja")
        XCTAssertEqual(try grid(data)[4], [1: "Vergunning aanvragen"])
        let table = try XCTUnwrap(OfficePackage(data).xml("xl/tables/table1.xml").rootElement())
        XCTAssertEqual(table.attribute(forName: "ref")?.stringValue, "A1:C4")
        XCTAssertEqual(table.elements.first?.attribute(forName: "ref")?.stringValue, "A1:C4")

        // A column of dates gets the day of the meeting; an empty one gets a cross.
        for (mark, expected) in [("d:46000", "22-12-2026"), ("", "x")] {
            let file = try workbook([1: ["Actie", "Gereed"], 2: ["Tekening nakijken", mark], 3: ["Offerte opvragen", ""]])
            var items = try MeetingWorkbook.sync([], with: file, link: try self.link(file), write: false).items
            items[1].status = .done
            let written = try MeetingWorkbook.sync(items, with: file, link: try self.link(file), write: true, date: day)
            XCTAssertEqual(try grid(try XCTUnwrap(written.data))[3]?[2], expected)
        }
    }

    /// Opt-in check on a real list: set NATIV_ACTIONS_TEST_WORKBOOK to a copy of the file. Prints its shape only,
    /// never its text, and writes the updated copy beside it.
    func testARealListKeepsItsShape() throws {
        guard let path = ProcessInfo.processInfo.environment["NATIV_ACTIONS_TEST_WORKBOOK"] else {
            throw XCTSkip("Set NATIV_ACTIONS_TEST_WORKBOOK to a copy of an action list")
        }
        let data = try Data(contentsOf: URL(fileURLWithPath: path))
        let link = try link(data, path: path)
        var items = try MeetingWorkbook.sync([], with: data, link: link, write: false).items
        print("WORKBOOK header row \(link.headerRow), columns \(link.columns.sorted { $0.value < $1.value }), "
            + "items \(items.count), done \(items.filter { $0.status == .done }.count)")
        let open = items.indices.filter { items[$0].status == .open }
        if let first = open.first { items[first].status = .done }
        if open.count > 1 { items[open[1]].owner = "Proef" }
        items.append(MeetingItem(kind: .action, text: "Proefactie uit de testvergadering", owner: "Proef", due: "2027-01-15"))
        let result = try MeetingWorkbook.sync(items, with: data, link: link, write: true)
        print("WORKBOOK report \(result.report.changed) changed, \(result.report.added) added, \(result.report.skipped.count) skipped")
        let written = try XCTUnwrap(result.data)
        try written.write(to: URL(fileURLWithPath: path).deletingPathExtension().appendingPathExtension("bijgewerkt.xlsx"))
        let again = try MeetingWorkbook.sync(result.items, with: written, link: result.link, write: true)
        XCTAssertNil(again.data)
        XCTAssertEqual(again.items.count, items.count)
    }

    /// What a second reader found: rows that share a text, a formula, a tick beside "in progress", a hidden last row
    /// and a deadline in a cell without a look.
    func testAChangeNeverLandsInAnotherRowOrOverAFormula() throws {
        // Two rows with the same text; the first is deleted in the file while its item is done in the list.
        let twins = try workbook([1: ["Actie", "Wie", "Status"], 2: ["Offerte opvragen", "Piet", "Open"], 3: ["Offerte opvragen", "Jan", "Open"]])
        var (items, link, _, _, _) = try MeetingWorkbook.sync([], with: twins, link: link(twins), write: false)
        items[0].status = .done
        let jan = try workbook([1: ["Actie", "Wie", "Status"], 2: ["Offerte opvragen", "Jan", "Open"]])
        let moved = try MeetingWorkbook.sync(items, with: jan, link: link, write: true)
        XCTAssertTrue(moved.cells.isEmpty, "Piet's done must not land in Jan's row")
        XCTAssertEqual(moved.report.skipped.count, 1)
        XCTAssertEqual(moved.items.first { $0.owner == "Jan" }?.place?.row, 2)

        // A status worked out by a formula stays a formula.
        let computed = try workbook([1: ["Actie", "Wie", "Status"], 2: ["Tekening nakijken", "Sam", "f:Open"]])
        (items, link, _, _, _) = try MeetingWorkbook.sync([], with: computed, link: self.link(computed), write: false)
        items[0].status = .done
        items[0].owner = "Noor"
        let kept = try MeetingWorkbook.sync(items, with: computed, link: link, write: true)
        XCTAssertEqual(kept.cells.map(\.address), ["B2"])
        XCTAssertEqual(kept.report.skipped.count, 1)
        XCTAssertEqual(kept.report.changed, 1)

        // A tick column cannot say "in progress": a colleague's tick is taken, the row is not stuck.
        let ticks = try workbook([1: ["Actie", "Wie", "Gereed"], 2: ["Tekening nakijken", "Sam", ""]])
        (items, link, _, _, _) = try MeetingWorkbook.sync([], with: ticks, link: self.link(ticks), write: false)
        items[0].status = .inProgress
        let ticked = try workbook([1: ["Actie", "Wie", "Gereed"], 2: ["Tekening nakijken", "Sam", "x"]])
        let taken = try MeetingWorkbook.sync(items, with: ticked, link: link, write: true)
        XCTAssertEqual(taken.items[0].status, .done)
        XCTAssertTrue(taken.report.skipped.isEmpty)

        // The last row is hidden by a filter: a new row shows. A deadline in a cell without a look is a date like the one above.
        var package = try OfficePackage(try workbook([1: ["Actie", "Wie", "Deadline"], 2: ["Tekening nakijken", "Sam", "d:46000"], 3: ["Offerte opvragen", "Noor"]]))
        let sheet = try package.xml("xl/worksheets/sheet1.xml")
        sheet.rootElement()?.elements.first { $0.localName == "sheetData" }?.elements.last?.set("hidden", "1")
        package.set("xl/worksheets/sheet1.xml", sheet)
        let hidden = try package.data()
        (items, link, _, _, _) = try MeetingWorkbook.sync([], with: hidden, link: self.link(hidden), write: false)
        items[1].due = "2027-03-14"
        let written = try MeetingWorkbook.sync(items + [MeetingItem(kind: .action, text: "Vergunning aanvragen")], with: hidden, link: link, write: true)
        let result = try OfficePackage(try XCTUnwrap(written.data)).xml("xl/worksheets/sheet1.xml")
        let rows = result.rootElement()?.elements.first { $0.localName == "sheetData" }?.elements ?? []
        XCTAssertEqual(rows.map { $0.attribute(forName: "hidden")?.stringValue }, [nil, nil, "1", nil])
        let deadline = rows[2].elements.first { $0.attribute(forName: "r")?.stringValue == "C3" }
        XCTAssertEqual(deadline?.attribute(forName: "s")?.stringValue, "2")
        XCTAssertEqual(deadline?.elements.first { $0.localName == "v" }?.stringValue, "\(try XCTUnwrap(ExcelTemplate.serialDay("2027-03-14")))")
    }

    func testEveryValueIsTypedAsTextInItsOwnCell() {
        XCTAssertEqual(MeetingWorkbook.strokes(for: TemplateCell(row: 4, column: 28, value: "Gereed"), sheet: "Sam's lijst"),
                       [.key("ctrl+g"), .text("'Sam''s lijst'!AB4"), .key("return"), .text("Gereed"), .key("forwarddelete"), .key("return")])
        // Nothing typed runs as a formula, a line break stays inside the cell, and an empty value clears the cell.
        XCTAssertEqual(MeetingWorkbook.strokes(for: TemplateCell(row: 2, column: 1, value: "=SOM(A1)\n-2"), sheet: "A")[3...],
                       [.text("'=SOM(A1)"), .key("alt+return"), .text("-2"), .key("forwarddelete"), .key("return")])
        XCTAssertEqual(MeetingWorkbook.strokes(for: TemplateCell(row: 2, column: 1, value: ""), sheet: "A").last, .key("forwarddelete"))
        // A tab would carry the rest to the next cell, and a formula behind spaces or a line break is still one.
        XCTAssertEqual(MeetingWorkbook.strokes(for: TemplateCell(row: 2, column: 1, value: "a\tb\r\nc\u{1B}"), sheet: "A")[3...],
                       [.text("a b"), .key("alt+return"), .text("c"), .key("forwarddelete"), .key("return")])
        XCTAssertEqual(MeetingWorkbook.strokes(for: TemplateCell(row: 2, column: 1, value: " \t=1+1"), sheet: "A")[3], .text("'=1+1"))
        XCTAssertEqual(MeetingWorkbook.strokes(for: TemplateCell(row: 2, column: 1, value: "x\u{2028} @y"), sheet: "A")[3...5],
                       [.text("x"), .key("alt+return"), .text(" @y")])
        // A tab name that would act as keys, or that Excel does not allow, is refused before anything is typed.
        XCTAssertEqual(["Acties", "Sam's lijst", "Acties\nA1", "A\tB", "a/b", "[x]", "", String(repeating: "a", count: 32)].map(MeetingWorkbook.typable),
                       [true, true, false, false, false, false, false, false])
        XCTAssertEqual(MeetingWorkbook.downloadAddress(URL(string: "https://example.org/sites/a/Lijst.xlsx?d=w1&web=1")!).absoluteString,
                       "https://example.org/sites/a/Lijst.xlsx?d=w1&download=1")
    }

    /// The file on SharePoint, played by a workbook in memory: typing either lands in it or does not.
    func testAListOnSharePointKeepsWhatDidNotArriveWaiting() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("online-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        var online = try workbook([1: ["Actie", "Wie", "Status"], 2: ["Tekening nakijken", "Sam", "Open"]])
        let copy = folder.appendingPathComponent("lijst.xlsx")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try online.write(to: copy)
        var link = try link(online, path: copy.path)
        link.url = "https://example.org/sites/a/lijst.xlsx"
        let store = MeetingActionStore(storageURL: folder.appendingPathComponent("store/Meeting Actions.json"))
        let series = try store.createSeries(linkedTo: link)
        var item = series.items[0]
        item.status = .done
        store.updateItem(item, in: series.id)
        store.addItem(MeetingItem(kind: .action, text: "Vergunning aanvragen", owner: "Noor"), to: series.id)

        // The window was not there: nothing was typed. Both changes stay waiting, and nothing is lost or doubled.
        var typed: [TemplateCell] = []
        let lost = try await store.syncWorkbookOnline(series.id, date: day, download: { _ in online }, type: { cells, _ in typed = cells })
        XCTAssertEqual(typed.map(\.address), ["C2", "A3", "B3", "C3"])
        XCTAssertEqual(lost.changed + lost.added, 0)
        XCTAssertEqual(lost.skipped.count, 1)
        XCTAssertEqual(store.series[0].items.map(\.text), ["Tekening nakijken", "Vergunning aanvragen"])
        XCTAssertNil(store.series[0].items[1].place)

        // Now the keys land: the second copy holds them, and the list knows both rows.
        let arrived = try await store.syncWorkbookOnline(series.id, date: day, download: { _ in online }, type: { cells, _ in
            var package = try OfficePackage(online)
            let sheet = try package.xml("xl/worksheets/sheet1.xml")
            try ExcelWriter.write(cells, into: sheet, styles: ExcelStyles(package))
            package.set("xl/worksheets/sheet1.xml", sheet)
            online = try package.data()
        })
        XCTAssertEqual(arrived, .init(changed: 1, added: 1))
        XCTAssertEqual(store.series[0].items.map { $0.place?.row }, [2, 3])
        XCTAssertEqual(store.series[0].items.map(\.status), [.done, .open])
        XCTAssertEqual(try grid(try Data(contentsOf: copy))[3], [1: "Vergunning aanvragen", 2: "Noor", 3: "Open"])
        // An update cut short after a new row's text: the next round finds that row and types only what is missing.
        store.addItem(MeetingItem(kind: .action, text: "Steiger\tbestellen", owner: "Sam"), to: series.id)
        var package = try OfficePackage(online)
        let sheet = try package.xml("xl/worksheets/sheet1.xml")
        try ExcelWriter.write([TemplateCell(row: 4, column: 1, value: "Steiger bestellen")], into: sheet, styles: ExcelStyles(package))
        package.set("xl/worksheets/sheet1.xml", sheet)
        online = try package.data()
        typed = []
        _ = try await store.syncWorkbookOnline(series.id, date: day, download: { _ in online }, type: { cells, _ in typed = cells })
        // The empty status cell already says "open", so only the owner is missing.
        XCTAssertEqual(typed.map(\.address), ["B4"])
        store.deleteItem(store.series[0].items[2].id, in: series.id)
        // In a numbered list that row also gets the next number.
        let numbered = try workbook([1: ["Nr", "Actie", "Wie"], 2: ["1", "Tekening nakijken", "Sam"], 3: ["", "Steiger bestellen", ""]])
        let rest = try MeetingWorkbook.sync([MeetingItem(kind: .action, text: "Steiger bestellen", owner: "Sam")], with: numbered,
                                            link: self.link(numbered), write: true)
        XCTAssertEqual(rest.cells.map { $0.address + "=" + ($0.value ?? "") }.sorted(), ["A3=2", "C3=Sam"])
        XCTAssertEqual(rest.report, .init(changed: 1))

        // A third round has nothing to type.
        let quiet = try await store.syncWorkbookOnline(series.id, date: day, download: { _ in online }, type: { _, _ in XCTFail("typed") })
        XCTAssertEqual(quiet, .init())
    }

    func testTheStoreWritesTheFileKeepsACopyAndWaitsForExcel() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("workbook-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("lijst.xlsx")
        let original = try workbook([1: ["Actie", "Wie", "Status"], 2: ["Tekening nakijken", "Sam", "Open"]])
        try original.write(to: file)
        let store = MeetingActionStore(storageURL: folder.appendingPathComponent("store/Meeting Actions.json"))
        let series = try store.createSeries(linkedTo: try link(original, path: file.path))
        XCTAssertEqual(series.name, "lijst")
        XCTAssertEqual(series.items.map(\.text), ["Tekening nakijken"])

        var item = series.items[0]
        item.status = .done
        store.updateItem(item, in: series.id)
        // Excel has the file open: nothing is written.
        let lock = folder.appendingPathComponent("~$lijst.xlsx")
        try Data().write(to: lock)
        XCTAssertThrowsError(try store.syncWorkbook(series.id, write: true))
        XCTAssertEqual(try Data(contentsOf: file), original)
        try FileManager.default.removeItem(at: lock)

        XCTAssertEqual(try store.syncWorkbook(series.id, write: true, date: Date(timeIntervalSince1970: 0)), .init(changed: 1))
        XCTAssertEqual(try grid(try Data(contentsOf: file))[2]?[3], "Gereed")
        let backups = folder.appendingPathComponent("store/Meeting Action Backups/\(series.id)")
        let copies = try FileManager.default.contentsOfDirectory(atPath: backups.path)
        XCTAssertEqual(copies.count, 1)
        // The copy carries the moment of writing, not the meeting's day: two updates from one meeting are two copies.
        XCTAssertFalse(copies[0].hasPrefix("1970"))
        XCTAssertEqual(try Data(contentsOf: backups.appendingPathComponent(copies[0])), original)

        // The last five copies stay.
        for second in 0..<7 { try MeetingWorkbook.backUp(original, named: "lijst.xlsx", in: backups, at: Date(timeIntervalSince1970: Double(second))) }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: backups.path).count, 5)
    }
}
