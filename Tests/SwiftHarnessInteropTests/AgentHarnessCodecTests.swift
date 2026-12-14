import Foundation
import Testing
@testable import SwiftHarnessInterop

@Suite struct AgentHarnessCodecTests {
    private let capture = "agent-harness-0.1.0"

    @Test(.requiresCaptures) func contextIsTheLastSummaryAndWhatFollowedIt() throws {
        let archive = try NativeTranscriptCorpus.archive(capture)
        let conversation = try SessionConversion.decode(archive)
        let history = try SessionConversion.history(archive)

        #expect(history.messages.count == 12)
        #expect(history.compactions.map(\.messageIndex) == [4])
        #expect(conversation.messages.first?.text == history.compactions.first?.summary)
        #expect(Array(conversation.messages.dropFirst()) == Array(history.messages[4...]))
        #expect(try SessionConversion.history(SessionConversion.export(archive)) == history)
        #expect(history.messages[10].blocks == [
            .toolResult(id: "call_edit_3", text: "ERROR: Sources/Model.swift is read-only.", isError: true)
        ])
    }

    @Test func writesTheHarnessLayoutWithoutItsContext() throws {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let conversation = TransferConversation(messages: [
            .init(role: "user", text: "Count the repos.", date: start),
            .init(role: "assistant", text: "", date: start + 1, blocks: [.toolUse(id: "call_1", name: "repos", input: "{}")]),
            .init(role: "user", text: "", date: start + 2, blocks: [.toolResult(id: "call_1", text: "3", isError: false)]),
            .init(role: "assistant", text: "", date: start + 3, blocks: [.toolUse(id: "call_2", name: "repos", input: "{}")]),
            .init(role: "user", text: "Never mind.", date: start + 4),
        ])
        let id = SessionConversion.newSessionID(for: .agentHarness)
        let archive = try SessionConversion.encode(
            conversation, for: .agentHarness, sessionID: id, directory: "/tmp/my project", title: "Repos", model: "a/b"
        )

        #expect(id.hasPrefix("harness-"))
        #expect(archive.format == HarnessTranscriptFormat.agentHarnessSessionV1)
        #expect(archive.files.map(\.path) == ["-tmp-my-project/\(id).json"])
        let object = try #require(try JSONSerialization.jsonObject(with: archive.files[0].data) as? [String: Any])
        #expect(object["context"] == nil)
        #expect(object["schema"] as? String == AgentHarnessTranscriptCodec.schema)
        #expect(object["title"] as? String == "Repos")
        #expect(object["messageCount"] as? Int == 5)

        let history = try SessionConversion.history(archive)
        #expect(history.messages[1].blocks == [.toolUse(id: "call_1", name: "repos", input: "{}")])
        // A call that never returned would be rejected by the provider, so it is written as text.
        #expect(history.messages[3].blocks == [.text(conversation.messages[3].blocks[0].text)])
        #expect(SessionConversion.matchesReadableHistory(try SessionConversion.decode(archive), conversation))
    }

    @Test(.requiresCaptures) func rejectsAFileThatIsNotTheSessionItNames() throws {
        var archive = try NativeTranscriptCorpus.archive(capture)
        archive.agentSessionID = "harness-other"
        #expect(throws: SessionConversionError.self) { try SessionConversion.decode(archive) }

        var foreign = try NativeTranscriptCorpus.archive(capture)
        foreign.files[0].data = Data(#"{"schema":"kando.session","version":1}"#.utf8)
        #expect(throws: SessionConversionError.self) { try SessionConversion.decode(foreign) }
    }
}
