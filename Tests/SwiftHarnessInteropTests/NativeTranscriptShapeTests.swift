import Foundation
import Testing
@testable import SwiftHarnessInterop

/// Shapes real transcripts take that the reviewed captures do not: forked
/// branches, missing rows, failed and background tool steps, code-mode
/// scripts, and results that arrive out of call order.
@Suite struct NativeTranscriptShapeTests {
    // MARK: - Pairing

    /// Every capture's calls each have exactly one result, after the call.
    @Test(.requiresCaptures, arguments: SwiftHarnessInteropTests.captures + [
        "claude-2.1.289-fork", "codex-0.160.0-fork", "opencode-2.0.20-fork",
        "claude-2.1.289-compacted", "claude-2.1.289-large"
    ])
    func everyCaptureCallHasOneResultAfterIt(_ capture: String) throws {
        let conversation = try SessionConversion.decode(NativeTranscriptCorpus.archive(capture))
        try Self.expectPaired(conversation)
    }

    @Test(.requiresCaptures) func compactedCaptureKeepsOnlyTheSummary() throws {
        let conversation = try SessionConversion.decode(NativeTranscriptCorpus.archive("claude-2.1.289-compacted"))
        #expect(conversation.messages.map(\.role) == ["user"])
        #expect(conversation.messages.first?.text.contains("TOOL_74836fdb481b4e8caf33b00180511f40") == true)
        #expect(!conversation.messages.contains { $0.text.contains("before compaction") })
    }

    @Test(.requiresCaptures) func spilledToolOutputJoinsItsResult() throws {
        let conversation = try SessionConversion.decode(NativeTranscriptCorpus.archive("claude-2.1.289-large"))
        let results = conversation.messages.flatMap(\.blocks).compactMap { block -> String? in
            if case .toolResult(let id, let text, _) = block, id == "toolu_large_1" { return text }
            return nil
        }
        try #require(results.count == 1)
        #expect(results[0].contains("[Archived full tool result]\nLARGE_BEGIN"))
        try Self.expectPaired(conversation)
    }

    // MARK: - Claude branches

    /// REPL mode parents a script's result to the script's call while the
    /// branch continues from the `Poll` sent beside it, leaving the result off
    /// the branch. A result answering a call off the branch stays out.
    @Test func claudeReplResultOffTheActiveBranchStaysPaired() throws {
        let rows = [
            Self.row("user", "u1", nil, "Run the script"),
            Self.row("assistant", "a2", "u1", [Self.call("toolu_repl", "REPL")]),
            Self.row("assistant", "a3", "a2", [Self.call("toolu_poll", "Poll")]),
            Self.row("user", "u4", "a2", [Self.result("toolu_repl", "SCRIPT_RESULT")]),
            Self.row("user", "u5", "a3", [Self.result("toolu_poll", "POLL_RESULT")]),
            Self.row("user", "u6", "x9", [Self.result("toolu_rewound", "REWOUND_RESULT")]),
            Self.row("assistant", "a7", "u5", [["type": "text", "text": "Done"]]),
        ]
        let conversation = try SessionConversion.decode(Self.claude(rows))
        #expect(Self.results(conversation) == ["SCRIPT_RESULT", "POLL_RESULT"])
        #expect(conversation.messages.map(\.role) == ["user", "assistant", "assistant", "user", "user", "assistant"])
        #expect(conversation.messages.last?.text == "Done")
        try Self.expectPaired(conversation)
    }

    /// A row whose parent Claude never wrote must not cut off the history
    /// before it.
    @Test func claudeMissingParentKeepsEarlierHistory() throws {
        let rows = [
            Self.row("user", "u1", nil, "FIRST_PROMPT"),
            Self.row("assistant", "a2", "u1", [Self.call("toolu_repl", "REPL")]),
            Self.row("user", "u3", "a2", [Self.result("toolu_repl", "SCRIPT_RESULT")]),
            Self.row("assistant", "a4", "never-written", [["type": "text", "text": "AFTER_GAP"]]),
            Self.row("user", "u5", "a4", "SECOND_PROMPT"),
            Self.row("assistant", "a6", "u5", [["type": "text", "text": "Done"]]),
        ]
        let conversation = try SessionConversion.decode(Self.claude(rows))
        #expect(conversation.messages.map(\.text).first == "FIRST_PROMPT")
        #expect(conversation.messages.map(\.role) == ["user", "assistant", "user", "assistant", "user", "assistant"])
        try Self.expectPaired(conversation)
    }

    /// A session forked from a compacted one starts with the boundary and
    /// copies the preserved segment after its anchor, where a REPL fork leaves
    /// the script's result off the branch.
    @Test func claudeForkOfCompactedSessionKeepsResultsAfterTheirCalls() throws {
        var boundary = Self.row("system", "b0", nil, "")
        boundary["subtype"] = "compact_boundary"
        boundary["compactMetadata"] = [
            "preservedSegment": ["headUuid": "a2", "anchorUuid": "s1", "tailUuid": "u5"],
            "preservedMessages": ["anchorUuid": "s1", "uuids": ["a2", "a3", "u4", "u5"]],
        ]
        let rows = [
            boundary,
            Self.row("user", "s1", "b0", "This session is being continued. SUMMARY"),
            Self.row("assistant", "a2", "s1", [Self.call("toolu_repl", "REPL")]),
            Self.row("assistant", "a3", "a2", [Self.call("toolu_poll", "Poll")]),
            Self.row("user", "u4", "a2", [Self.result("toolu_repl", "SCRIPT_RESULT")]),
            Self.row("user", "u5", "a3", [Self.result("toolu_poll", "POLL_RESULT")]),
            Self.row("assistant", "a6", "u5", [["type": "text", "text": "Done"]]),
        ]
        let conversation = try SessionConversion.decode(Self.claude(rows))
        #expect(Self.results(conversation) == ["SCRIPT_RESULT", "POLL_RESULT"])
        #expect(conversation.messages.last?.text == "Done")
        try Self.expectPaired(conversation)
    }

    // MARK: - Antigravity steps

    /// A failed step keeps only its error, which answers the call.
    @Test(.requiresCaptures) func antigravityFailedStepAnswersItsCall() throws {
        let error = AntigravityWire.field(2, "file does not exist") + AntigravityWire.field(3, "file does not exist")
        let conversation = try Self.antigravity(status: 7) { step in
            step.replace(140, with: nil)
            step.replace(47, with: nil)
            step.replace(31, with: error)
        }
        let result = try #require(Self.resultBlocks(conversation).first)
        #expect(result.text == "file does not exist")
        #expect(result.isError)
        try Self.expectPaired(conversation)
    }

    /// A command moved to a background task answers with the runtime's notice.
    @Test(.requiresCaptures) func antigravityBackgroundTaskAnswersItsCall() throws {
        let task = AntigravityWire.field(1, "trajectory/task-2")
            + AntigravityWire.field(2, "file:///brain/task-2.log")
            + AntigravityWire.field(4, "printf probe")
        let conversation = try Self.antigravity(status: 3) { step in
            step.replace(140, with: nil)
            step.replace(47, with: nil)
            step.replace(148, with: task)
        }
        let result = try #require(Self.resultBlocks(conversation).first)
        #expect(result.text == """
            Tool is running as a background task with task id: trajectory/task-2
            Task Description: printf probe
            Task logs are available at: file:///brain/task-2.log
            """)
        try Self.expectPaired(conversation)
    }

    // MARK: - Codex code mode

    /// The tools a code-mode script runs are shown beside it, but the model
    /// saw only the script's own call and output.
    @Test func codexCodeModeKeepsOnlyTheScriptCall() throws {
        let session = "0199b000-0172-7000-8000-00000000c0de"
        let rows: [[String: Any]] = [
            ["timestamp": "2026-12-03T10:00:00.000Z", "type": "session_meta", "payload": ["id": session, "cwd": "/tmp/code-mode"]],
            Self.codex("2026-12-03T10:00:01.000Z", ["type": "message", "role": "user",
                "content": [["type": "input_text", "text": "Read the notes"]]]),
            Self.codex("2026-12-03T10:00:02.000Z", ["type": "custom_tool_call", "call_id": "call_exec", "name": "exec",
                "input": "await tools.memory_search({query: 'notes'})", "status": "completed"]),
            ["timestamp": "2026-12-03T10:00:03.000Z", "type": "event_msg", "payload": [
                "type": "item_completed", "thread_id": session, "item": [
                    "type": "McpToolCall", "id": "exec-nested", "server": "memory", "tool": "memory_search",
                    "arguments": ["query": "notes"], "status": "completed",
                    "result": ["content": [["type": "text", "text": "NESTED_RESULT"]]],
                ],
            ]],
            Self.codex("2026-12-03T10:00:04.000Z", ["type": "custom_tool_call_output", "call_id": "call_exec",
                "output": [["type": "input_text", "text": "Script completed\nOutput:\nSCRIPT_OUTPUT"]]]),
            Self.codex("2026-12-03T10:00:05.000Z", ["type": "message", "role": "assistant",
                "content": [["type": "output_text", "text": "Done"]]]),
        ]
        let archive = ArchivedTranscript(
            format: HarnessTranscriptFormat.codexRolloutV1,
            agentSessionID: session,
            files: [.init(path: "sessions/2026/12/03/rollout-2026-12-03T10-00-00-\(session).jsonl", data: try Self.jsonl(rows))]
        )
        let conversation = try SessionConversion.decode(archive)
        let calls = conversation.messages.flatMap(\.blocks).compactMap { block -> String? in
            if case .toolUse(_, let name, _) = block { return name }
            return nil
        }
        #expect(calls == ["exec"])
        #expect(Self.results(conversation).first?.contains("SCRIPT_OUTPUT") == true)
        #expect(!conversation.messages.contains { $0.text.contains("NESTED_RESULT") })
        try Self.expectPaired(conversation)
    }

    // MARK: - Out-of-order results

    /// A step-based destination keeps each output with its call, so a group
    /// whose results arrived out of call order is written as labelled text,
    /// and only that group.
    @Test func outOfOrderResultsLabelOnlyTheirGroup() throws {
        let start = Date(timeIntervalSince1970: 1_796_000_000)
        func message(_ role: String, _ blocks: [TransferConversation.Block], _ offset: Double) -> TransferConversation.Message {
            .init(role: role, text: TransferConversation.Block.readableText(blocks), date: start.addingTimeInterval(offset), blocks: blocks)
        }
        let source = TransferConversation(messages: [
            .init(role: "user", text: "Look around", date: start),
            message("assistant", [.toolUse(id: "call_a", name: "Read", input: #"{"path":"a"}"#)], 1),
            message("user", [.toolResult(id: "call_a", text: "A", isError: false)], 2),
            // Junie records whole seconds, so a fast group shares one time.
            message("assistant", [.toolUse(id: "call_b", name: "Read", input: #"{"path":"b"}"#),
                                  .toolUse(id: "call_c", name: "Search", input: #"{"query":"c"}"#)], 3),
            message("user", [.toolResult(id: "call_c", text: "C", isError: false)], 3),
            message("user", [.toolResult(id: "call_b", text: "B", isError: false)], 3),
            .init(role: "assistant", text: "Done", date: start.addingTimeInterval(6)),
        ])
        let written = try SessionConversion.encode(
            source, for: .openCode, sessionID: SessionConversion.newSessionID(for: .openCode),
            directory: "/tmp/out-of-order", title: "Out of order", model: "provider/model",
            openCodeFormat: HarnessTranscriptFormat.openCodeExportV2
        )
        let decoded = try SessionConversion.decode(written)
        #expect(SessionConversion.matchesReadableHistory(decoded, source))
        let native = decoded.messages.flatMap(\.blocks).filter(\.isTool)
        #expect(native.count == 2)
    }

    // MARK: - Helpers

    static func expectPaired(_ conversation: TransferConversation, sourceLocation: SourceLocation = #_sourceLocation) throws {
        var calls: [String: Int] = [:], results: [String: [Int]] = [:]
        for (index, message) in conversation.messages.enumerated() {
            for block in message.blocks {
                switch block {
                case .toolUse(let id, _, _): calls[id] = index
                case .toolResult(let id, _, _): results[id, default: []].append(index)
                case .text, .image: break
                }
            }
        }
        #expect(Set(calls.keys) == Set(results.keys), "calls and results differ", sourceLocation: sourceLocation)
        for (id, positions) in results {
            #expect(positions.count == 1, "\(id) has \(positions.count) results", sourceLocation: sourceLocation)
            if let call = calls[id], let position = positions.first {
                #expect(call < position, "\(id) result comes before its call", sourceLocation: sourceLocation)
            }
        }
    }

    private static func results(_ conversation: TransferConversation) -> [String] {
        resultBlocks(conversation).map(\.text)
    }

    private static func resultBlocks(_ conversation: TransferConversation) -> [(text: String, isError: Bool)] {
        conversation.messages.flatMap(\.blocks).compactMap { block in
            if case .toolResult(_, let text, let isError) = block { return (text, isError) }
            return nil
        }
    }

    private static let claudeSession = "6f1c2a4e-0000-4000-8000-000000000001"

    private static func row(_ type: String, _ id: String, _ parent: String?, _ content: Any) -> [String: Any] {
        ["type": type, "uuid": id, "parentUuid": parent as Any? ?? NSNull(), "sessionId": claudeSession,
         "timestamp": "2026-12-03T10:00:0\(id.suffix(1))Z", "message": ["role": type, "content": content]]
    }

    private static func call(_ id: String, _ name: String) -> [String: Any] {
        ["type": "tool_use", "id": id, "name": name, "input": [:] as [String: Any]]
    }

    private static func result(_ id: String, _ text: String) -> [String: Any] {
        ["type": "tool_result", "tool_use_id": id, "content": text]
    }

    private static func codex(_ timestamp: String, _ payload: [String: Any]) -> [String: Any] {
        ["timestamp": timestamp, "type": "response_item", "payload": payload]
    }

    private static func jsonl(_ rows: [[String: Any]]) throws -> Data {
        Data(try rows.map { String(decoding: try JSONSerialization.data(withJSONObject: $0), as: UTF8.self) }
            .joined(separator: "\n").utf8)
    }

    private static func claude(_ rows: [[String: Any]]) throws -> ArchivedTranscript {
        ArchivedTranscript(
            format: HarnessTranscriptFormat.claudeSessionV1,
            agentSessionID: claudeSession,
            files: [.init(path: "project/\(claudeSession).jsonl", data: try jsonl(rows))]
        )
    }

    /// The Antigravity capture with its one tool step rewritten.
    private static func antigravity(
        status: Int64,
        _ rewrite: (inout AntigravityWire) -> Void
    ) throws -> TransferConversation {
        var archive = try NativeTranscriptCorpus.archive("antigravity-1.3.4")
        let index = try #require(archive.files.firstIndex { $0.path.hasSuffix(".db") })
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("agy-shape-\(UUID()).db")
        defer { try? FileManager.default.removeItem(at: url) }
        try archive.files[index].data.write(to: url)
        do {
            let db = try InteropSQLiteConnection(url: url)
            var payload: Data?
            try db.query("SELECT step_payload FROM steps WHERE step_type = 132") { payload = $0.blob(0) }
            var step = try AntigravityWire(try #require(payload))
            rewrite(&step)
            try db.run("UPDATE steps SET step_payload = ?, status = ? WHERE step_type = 132",
                       [.blob(step.data), .integer(status)])
        }
        archive.files[index].data = try Data(contentsOf: url)
        return try SessionConversion.decode(archive)
    }
}
