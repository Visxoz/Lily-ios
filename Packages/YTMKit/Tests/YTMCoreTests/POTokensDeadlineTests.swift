import Testing
@testable import YTMCore

@Suite struct POTokensDeadlineTests {
    private struct Broke: Error, Equatable {}

    @Test func passesOnTheAnswerOrError() async throws {
        #expect(try await POTokens.within(.seconds(5)) { 7 } == 7)
        await #expect(throws: Broke()) { try await POTokens.within(.seconds(5)) { () async throws -> Int in throw Broke() } }
    }

    @Test(.timeLimit(.minutes(1))) func givesUpOnWorkThatNeverEnds() async {
        // Ignores cancellation too, as a hung web view would
        await #expect(throws: BotGuardFailure.timedOut) {
            try await POTokens.within(.milliseconds(50)) { await withUnsafeContinuation { (_: UnsafeContinuation<Int, Never>) in } }
        }
    }
}
