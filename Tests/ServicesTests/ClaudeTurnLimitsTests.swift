import Brains
import Testing
@testable import Services

/// A turn with tools works as long as a terminal session would (decisions.md D52).
@Suite struct ClaudeTurnLimitsTests {
    // Nothing arrives from the CLI while one command runs, so a limit on silence at or under the longest command
    // would end the turn in the middle of it. That was the fault of the old 5 minutes.
    @Test func aTurnOutlastsItsLongestCommandAndWaitsADay() throws {
        let limits = try ClaudeNativeConversation.workingLimits()
        #expect(limits.inactivity > .seconds(ClaudeReadLaunch.commandSeconds.most))
        #expect(limits.overall == .seconds(24 * 60 * 60))
        #expect(ClaudeReadLaunch.commandSeconds.usual <= ClaudeReadLaunch.commandSeconds.most)
    }
}
