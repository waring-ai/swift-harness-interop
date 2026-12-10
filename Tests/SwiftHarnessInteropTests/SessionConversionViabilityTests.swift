import Foundation
import Testing
@testable import SwiftHarnessInterop

/// `SessionConversion.viability` previews what `restore` would do with a
/// transcript, for each harness, without writing anything.
@Suite struct SessionConversionViabilityTests {
    private static let start = Date(timeIntervalSince1970: 1_795_000_000)

    @Test func readableConversationContinuesEverywhereWithNothingLost() throws {
        let native = try Self.claude(TransferConversation(messages: [
            .init(role: "user", text: "Fix the issue", date: Self.start),
            .init(role: "assistant", text: "Fixed", date: Self.start.addingTimeInterval(1)),
        ]))
        let verdicts = SessionConversion.viability(of: native)
        #expect(Set(verdicts.keys) == Set(HarnessAgent.allCases))
        #expect(verdicts.values.allSatisfy { $0 == .viable(losses: []) })
    }

    @Test func conversationWithoutAUserTurnContinuesNowhere() throws {
        let native = try Self.claude(TransferConversation(messages: [
            .init(role: "assistant", text: "Hello", date: Self.start),
        ]))
        let reason = "The session has no readable conversation to continue."
        #expect(SessionConversion.viability(of: native).values.allSatisfy { $0 == .unavailable(reason: reason) })
        #expect(SessionConversion.viability(of: native, to: .codex) == .unavailable(reason: reason))
    }

    @Test func unknownFormatIsUnavailable() {
        let native = ArchivedTranscript(format: "someone-else-v1", agentSessionID: "x", files: [])
        let verdict = SessionConversion.viability(of: native, to: .claudeCode)
        #expect(!verdict.isViable)
    }

    @Test func imagesAreLostOnlyWhereTheDestinationCannotShowThem() throws {
        let native = try Self.claude(SwiftHarnessInteropTests.imageConversation())
        let verdicts = SessionConversion.viability(of: native)
        for target in HarnessAgent.allCases {
            let shown = [.claudeCode, .codex, .kiro, .agentHarness].contains(target)
            #expect(verdicts[target] == .viable(losses: shown ? [] : [.images]), "\(target)")
        }
        let openCodeV2 = SessionConversion.viability(
            of: native, to: .openCode, openCodeFormat: HarnessTranscriptFormat.openCodeExportV2
        )
        #expect(openCodeV2 == .viable(losses: []))
    }

    /// Every native writer already keeps only the latest twenty, so the
    /// conversation is judged directly.
    @Test func imagesPastTheLimitAreSomeImagesLost() {
        let conversation = SwiftHarnessInteropTests.imageConversation(images: 24)
        let v1 = HarnessTranscriptFormat.openCodeExportV1
        #expect(SessionConversion.viability(of: conversation, to: .codex, openCodeFormat: v1) == .viable(losses: [.someImages]))
        #expect(SessionConversion.viability(of: conversation, to: .junie, openCodeFormat: v1) == .viable(losses: [.images]))
    }

    @Test func commonExportIsJudgedLikeItsNativeSource() throws {
        let native = try Self.claude(SwiftHarnessInteropTests.imageConversation())
        let common = try SessionConversion.export(native)
        #expect(SessionConversion.viability(of: common) == SessionConversion.viability(of: native))
    }

    // MARK: - Helpers

    private static func claude(_ conversation: TransferConversation) throws -> ArchivedTranscript {
        try SessionConversion.encode(
            conversation, for: .claudeCode, sessionID: SessionConversion.newSessionID(for: .claudeCode),
            directory: "/tmp/viability-repo", title: "Viability"
        )
    }
}
