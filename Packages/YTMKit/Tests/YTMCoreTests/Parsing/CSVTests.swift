import Foundation
import Testing
@testable import YTMCore

@Suite struct CSVTests {
    private func records(_ data: Data) -> [[String]] {
        var records: [[String]] = []
        CSV.forEachRecord(in: data) { records.append($0); return true }
        return records
    }

    private func records(_ text: String) -> [[String]] { records(Data(text.utf8)) }

    @Test func quotedFieldsKeepCommasQuotesAndLineBreaks() {
        #expect(records("a,\"b, c\",\"say \"\"hi\"\"\"\n\"two\nlines\",x,") == [["a", "b, c", "say \"hi\""], ["two\nlines", "x", ""]])
    }

    @Test func lineEndingsAndBlankLines() {
        #expect(records("a,b\r\nc,d\r\n\r\ne,f") == [["a", "b"], ["c", "d"], ["e", "f"]])
        #expect(records("a\rb\n") == [["a"], ["b"]])
    }

    @Test func byteOrderMarksAreRead() throws {
        #expect(records(Data([0xEF, 0xBB, 0xBF] + Array("Name,Ré".utf8))) == [["Name", "Ré"]])
        let utf16 = try #require("Name,Ré\r\nSong,Band".data(using: .utf16))
        #expect(records(utf16) == [["Name", "Ré"], ["Song", "Band"]])
    }

    @Test func strayQuotesAreKept() {
        #expect(records("12\" single,b\n\"a\"x,c") == [["12\" single", "b"], ["ax", "c"]])
    }

    @Test func emptyQuotedFieldEndsTheFile() {
        #expect(records("a,\"\"") == [["a", ""]])
    }

    @Test func readingStopsWhenAsked() {
        var seen = 0
        CSV.forEachRecord(in: Data("a\nb\nc\n".utf8)) { _ in
            seen += 1
            return seen < 2
        }
        #expect(seen == 2)
    }

    @Test func aRecordPastTheCapEndsTheReadingAndTheFile() {
        var read: [[String]] = []
        let wide = "a,b\n" + String(repeating: ",", count: CSV.maxFields) + "\nc,d\n"
        let whole = CSV.forEachRecord(in: Data(wide.utf8)) { read.append($0); return true }
        #expect(!whole && read == [["a", "b"]], "nothing from the wide record on")
        #expect(records(String(repeating: ",", count: CSV.maxFields - 1)).first?.count == CSV.maxFields, "the cap itself is read")
        #expect(ImportRow.rows(in: Data(("Title,Artist\nSong,Band\n" + String(repeating: ",", count: 10_000)).utf8)).rows.isEmpty)
    }

    @Test func writtenRecordsReadBackTheSame() {
        let fields = ["plain", "a, b", "say \"hi\"", "\"quoted\"", "two\r\nlines", ""]
        #expect(records(CSV.record(fields) + CSV.record(["x"])) == [fields, ["x"]])
    }

    @Test func aWideRecordLeavesLaterOnesSmall() {
        let file = String(repeating: ",", count: CSV.maxFields - 1) + "\n" + String(repeating: "a,b\n", count: 1000)
        var widest = 0, count = 0
        CSV.forEachRecord(in: Data(file.utf8)) { record in
            count += 1
            if count > 1 { widest = max(widest, record.capacity) }
            return true
        }
        #expect(count == 1001)
        #expect(widest < 100, "each record has room for its own fields alone")
    }

    @Test func semicolonFilesAreSplitBySemicolons() {
        #expect(records("\u{FEFF}Title;\"Art;ist\";Duration\r\n\"a; b\";\"c, d\";3,5\r\n") == [["Title", "Art;ist", "Duration"], ["a; b", "c, d", "3,5"]])
    }

    @Test func quotedSemicolonsLeaveACommaFileAlone() {
        #expect(records("\"a;b;c\",d\ne;f,g\n") == [["a;b;c", "d"], ["e;f", "g"]])
    }
}
