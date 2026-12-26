import Foundation
import os
import Synchronization
import Testing
@testable import YTMCore

@Suite struct AppReleaseTests {
    @Test func offersOnlyANewerRelease() {
        #expect(AppRelease.isNewer("v1.0.10", than: "1.0.9"))
        #expect(!AppRelease.isNewer("v1.0.4", than: "1.0.4"))
        #expect(!AppRelease.isNewer("v1.0.3", than: "1.0.4"))
        #expect(AppRelease.isNewer("1.1", than: "1.0.4"))
    }

    @Test func notesDropTheBannerAndInstallSteps() {
        let body = "<img src=\"banner.svg\">\r\n\r\n## Top Features\r\n\r\n- **Bold** and `code`.\r\n\r\n## Install\r\n\r\n<p>buttons</p>"
        #expect(AppRelease.readableNotes(body) == "## Top Features\n\n- **Bold** and `code`.")
        #expect(AppRelease.readableNotes("<img>\n\n").isEmpty)
    }

    @Test func notesSplitAtHeadingsKeepingOnlyWebLinks() {
        let notes = "Intro\n\n## Top Features\n\n- **Fast** [site](https://a.com) [bad](javascript:alert(1))\n- Two\n\n## Changelog\n\n- Fixed."
        let sections = AppRelease.sections(of: notes)
        #expect(sections.map { $0.heading } == [nil, "Top Features", "Changelog"])
        #expect(String(sections[0].body.characters) == "Intro")
        #expect(String(sections[1].body.characters) == "• Fast site bad\n• Two")
        #expect(sections[1].body.runs.compactMap { $0.link?.absoluteString } == ["https://a.com"], "a script link is dropped")
        #expect(String(sections[2].body.characters) == "• Fixed.")
        #expect(AppRelease.sections(of: "## Only\n\n- One").map { $0.heading } == ["Only"])
        let bare = AppRelease.sections(of: "Changes: https://b.com/c...d.")[0].body
        #expect(String(bare.characters) == "Changes: https://b.com/c...d.")
        #expect(bare.runs.compactMap { $0.link?.absoluteString } == ["https://b.com/c...d"], "a bare address links, without the full stop")
    }
}
