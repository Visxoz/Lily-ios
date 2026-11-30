import Foundation
@testable import YTMCore

func json(_ text: String) throws -> JSON {
    try JSON(data: Data(text.utf8))
}

/// A list item's flex column of `runs`
func column(_ runs: String) -> String {
    #"{"musicResponsiveListItemFlexColumnRenderer":{"text":{"runs":[\#(runs)]}}}"#
}

func browse(_ id: String, _ pageType: String) -> String {
    #"{"browseEndpoint":{"browseId":"\#(id)","browseEndpointContextSupportedConfigs":{"browseEndpointContextMusicConfig":{"pageType":"\#(pageType)"}}}}"#
}

/// A watch endpoint's music video type
func watchConfig(_ type: String) -> String {
    #""watchEndpointMusicSupportedConfigs":{"watchEndpointMusicConfig":{"musicVideoType":"\#(type)"}}"#
}
