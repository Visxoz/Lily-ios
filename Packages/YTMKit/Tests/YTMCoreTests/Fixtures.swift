import Foundation
@testable import YTMCore

func json(_ text: String) throws -> JSON {
    try JSON(data: Data(text.utf8))
}

func settings(_ json: String) throws -> Settings {
    try JSONDecoder().decode(Settings.self, from: Data(json.utf8))
}

func roundTripped(_ original: Settings) throws -> Settings {
    try JSONDecoder().decode(Settings.self, from: JSONEncoder().encode(original))
}

func column(_ runs: String) -> String {
    #"{"musicResponsiveListItemFlexColumnRenderer":{"text":{"runs":[\#(runs)]}}}"#
}

func row(_ n: Int) -> String {
    #"{"musicResponsiveListItemRenderer":{"playlistItemData":{"videoId":"v\#(n)"},"flexColumns":[{"musicResponsiveListItemFlexColumnRenderer":{"text":{"runs":[{"text":"Song \#(n)"}]}}}]}}"#
}

func browse(_ id: String, _ pageType: String) -> String {
    #"{"browseEndpoint":{"browseId":"\#(id)","browseEndpointContextSupportedConfigs":{"browseEndpointContextMusicConfig":{"pageType":"\#(pageType)"}}}}"#
}

func watchConfig(_ type: String) -> String {
    #""watchEndpointMusicSupportedConfigs":{"watchEndpointMusicConfig":{"musicVideoType":"\#(type)"}}"#
}
