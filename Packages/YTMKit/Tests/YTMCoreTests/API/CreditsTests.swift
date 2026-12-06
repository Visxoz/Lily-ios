import Testing
@testable import YTMCore

/// An MPTC answer trimmed to its sections, each a role and its subtitle runs
private func dialog(_ sections: [(role: String, runs: [String])]?) throws -> JSON {
    let list = sections.map { sections in
        let items = sections.map { section in
            let runs = section.runs.map { #"{"text":"\#($0)"}"# }.joined(separator: ",")
            return #"{"dismissableDialogContentSectionRenderer":{"title":{"runs":[{"text":"\#(section.role)"}]},"subtitle":{"runs":[\#(runs)]}}}"#
        }
        return #","sections":[\#(items.joined(separator: ","))]"#
    } ?? ""
    return try json(#"{"onResponseReceivedActions":[{"openPopupAction":{"popup":{"dismissableDialogRenderer":{"title":"Song credits"\#(list)}}}}]}"#)
}

@Suite struct CreditsTests {
    @Test func readsEachRoleAndItsNames() throws {
        let credits = Credit.list(in: try dialog([
            ("Performed by", ["Daft Punk", #"\n"#, "Pharrell Williams", #"\n"#, "Nile Rodgers"]),
            ("Written by", ["Tyler, The Creator"]),
            (" ", ["Nobody"]),
            ("Produced by", [#"\n"#, " "]),
            ("Music metadata provided by", ["Columbia"]),
        ]))
        #expect(credits == [
            Credit(role: "Performed by", names: ["Daft Punk", "Pharrell Williams", "Nile Rodgers"]),
            Credit(role: "Written by", names: ["Tyler, The Creator"]),
            Credit(role: "Music metadata provided by", names: ["Columbia"]),
        ], "a comma stays within a name, and a role or names left blank drop the section")
    }

    @Test func aVideoHasNone() throws {
        #expect(Credit.list(in: try dialog(nil)).isEmpty, "a music video answers with no sections")
        #expect(Credit.list(in: try json("{}")).isEmpty)
    }
}
