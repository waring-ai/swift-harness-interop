import Foundation
import Testing
@testable import SwiftHarnessInterop

/// `SessionConversion.history` keeps what `decode` leaves out for resume:
/// turns before a compaction, where each compaction happened, and subagents.
@Suite struct SessionHistoryTests {
    // MARK: - Claude compaction

    @Test func severalCompactionsKeepEveryTurnAndMarkEach() throws {
        let archive = try Self.claude([
            Self.row("user", "u1", nil, "first request"),
            Self.row("assistant", "a1", "u1", Self.text("first answer")),
            Self.boundary("b1", logicalParent: "a1", anchor: "s1", preserved: ["a1"]),
            Self.summary("s1", "b1", "SUMMARY ONE"),
            Self.row("user", "u2", "s1", "second request"),
            Self.row("assistant", "a2", "u2", Self.text("second answer")),
            Self.boundary("b2", logicalParent: "a2"),
            Self.summary("s2", "b2", "SUMMARY TWO"),
            Self.row("user", "u3", "s2", "third request"),
            Self.row("assistant", "a3", "u3", Self.text("third answer")),
        ])
        let history = try SessionConversion.history(archive)
        #expect(history.messages.map(\.text) == [
            "first request", "first answer", "second request", "second answer", "third request", "third answer",
        ])
        #expect(history.compactions.map(\.messageIndex) == [2, 4])
        #expect(history.compactions.map(\.summary) == ["SUMMARY ONE", "SUMMARY TWO"])
        #expect(history.compactions.allSatisfy { $0.date != nil })
        // Resume still carries only what the model has in context.
        #expect(try SessionConversion.decode(archive).messages.map(\.text) == ["SUMMARY TWO", "third request", "third answer"])
    }

    /// A session forked from a compacted one opens with the boundary; the
    /// turns before it are in the session it was forked from.
    @Test func transcriptOpeningWithACompactionMarksItFirst() throws {
        let history = try SessionConversion.history(Self.claude([
            Self.boundary("b0", logicalParent: "not-in-this-file", anchor: "s1", preserved: ["a2", "u3"]),
            Self.summary("s1", "b0", "SUMMARY"),
            Self.row("assistant", "a2", "s1", [Self.call("toolu_1", "Read")]),
            Self.row("user", "u3", "a2", [Self.result("toolu_1", "CONTENTS")]),
            Self.row("assistant", "a4", "u3", Self.text("Done")),
        ]))
        #expect(history.compactions == [.init(messageIndex: 0, date: history.compactions.first?.date, summary: "SUMMARY")])
        #expect(history.messages.count == 3)
        #expect(history.messages.last?.text == "Done")
    }

    /// Claude keeps the last turns before a compaction in context after the
    /// summary; a history has them once, where they were said.
    @Test func preservedMessagesAppearOnce() throws {
        let archive = try Self.claude([
            Self.row("user", "u1", nil, "early request"),
            Self.row("assistant", "a1", "u1", Self.text("kept answer")),
            Self.row("user", "u2", "a1", "kept request"),
            Self.boundary("b1", logicalParent: "u2", anchor: "s1", preserved: ["a1", "u2"]),
            Self.summary("s1", "b1", "SUMMARY"),
            Self.row("assistant", "a3", "s1", Self.text("after")),
        ])
        let history = try SessionConversion.history(archive)
        #expect(history.messages.map(\.text) == ["early request", "kept answer", "kept request", "after"])
        #expect(history.compactions.map(\.messageIndex) == [3])
        // In context they follow the summary.
        #expect(try SessionConversion.decode(archive).messages.map(\.text) == ["SUMMARY", "kept answer", "kept request", "after"])
    }

    @Test func abandonedBranchesStayOut() throws {
        let history = try SessionConversion.history(Self.claude([
            Self.row("user", "u1", nil, "request"),
            Self.row("assistant", "a1", "u1", Self.text("answer")),
            Self.row("user", "x1", "a1", "abandoned request"),
            Self.row("assistant", "x2", "x1", Self.text("abandoned answer")),
            Self.row("user", "u2", "a1", "kept request"),
            Self.row("assistant", "a2", "u2", Self.text("kept answer")),
            Self.boundary("b1", logicalParent: "a2"),
            Self.summary("s1", "b1", "SUMMARY"),
            Self.row("user", "u3", "s1", "latest request"),
        ]))
        #expect(history.messages.map(\.text) == ["request", "answer", "kept request", "kept answer", "latest request"])
        #expect(history.compactions.map(\.messageIndex) == [4])
    }

    @Test(.requiresCaptures) func compactedCaptureKeepsTheTurnBeforeItsBoundary() throws {
        let history = try SessionConversion.history(NativeTranscriptCorpus.archive("claude-2.1.289-compacted"))
        #expect(history.messages.map(\.text) == ["We are testing session persistence before compaction"])
        #expect(history.compactions.map(\.messageIndex) == [1])
        #expect(history.compactions.first?.summary?.contains("TOOL_74836fdb481b4e8caf33b00180511f40") == true)
    }

    // MARK: - Claude subagents

    @Test func subagentsHangFromTheCallThatStartedThem() throws {
        var archive = try Self.claude([
            Self.row("user", "u1", nil, "map the code"),
            Self.row("assistant", "a1", "u1", [Self.call("toolu_agent", "Agent")]),
            Self.row("user", "u2", "a1", [Self.result("toolu_agent", "REPORT")]),
            Self.row("assistant", "a2", "u2", Self.text("done")),
        ])
        let folder = "project/\(Self.session)/subagents/"
        let outer = [
            Self.row("user", "p1", nil, "outer prompt"),
            Self.row("assistant", "p2", "p1", [Self.call("toolu_nested", "Agent")]),
            Self.row("user", "p3", "p2", [Self.result("toolu_nested", "NESTED REPORT")]),
            Self.row("assistant", "p4", "p3", Self.text("outer answer")),
        ]
        let inner = [
            Self.row("user", "n1", nil, "inner prompt"),
            Self.row("assistant", "n2", "n1", Self.text("inner answer")),
        ]
        archive.files += [
            .init(path: folder + "agent-outer.jsonl", data: try Self.jsonl(outer.map(Self.sidechain))),
            .init(path: folder + "agent-outer.meta.json", data: try Self.json([
                "agentType": "Explore", "description": "Map the code", "toolUseId": "toolu_agent",
            ])),
            .init(path: folder + "agent-inner.jsonl", data: try Self.jsonl(inner.map(Self.sidechain))),
            .init(path: folder + "agent-inner.meta.json", data: try Self.json([
                "agentType": "general-purpose", "description": "Dig deeper", "toolUseId": "toolu_nested",
            ])),
            // A transcript with no meta and a meta with no transcript.
            .init(path: folder + "agent-nometa.jsonl", data: try Self.jsonl([Self.sidechain(Self.row("user", "m1", nil, "unlinked prompt"))])),
            .init(path: folder + "agent-notranscript.meta.json", data: try Self.json(["agentType": "Plan", "toolUseId": "toolu_lost"])),
            .init(path: folder + "workflows/wf_1/agent-step.jsonl", data: try Self.jsonl([Self.sidechain(Self.row("user", "w1", nil, "workflow prompt"))])),
            .init(path: folder + "workflows/wf_1/agent-step.meta.json", data: try Self.json(["agentType": "workflow-subagent", "description": "metal"])),
        ]
        let history = try SessionConversion.history(archive)
        #expect(history.messages.count == 4)
        #expect(Set(history.subagents.map(\.id)) == ["outer", "nometa", "notranscript", "step"])

        let agent = try #require(history.subagents.first { $0.id == "outer" })
        #expect(agent.toolCallID == "toolu_agent")
        #expect(agent.messageIndex == 2)
        #expect(agent.kind == "Explore")
        #expect(agent.title == "Map the code")
        #expect(agent.history.messages.first?.text == "outer prompt")
        #expect(agent.history.messages.last?.text == "outer answer")

        // A nested agent hangs from the agent that called it, not from the main thread.
        let nested = try #require(agent.history.subagents.first)
        #expect(agent.history.subagents.count == 1)
        #expect(nested.id == "inner")
        #expect(nested.toolCallID == "toolu_nested")
        #expect(nested.messageIndex == 2)
        #expect(nested.history.messages.map(\.text) == ["inner prompt", "inner answer"])
        #expect(history.allSubagents.map(\.id).contains("inner"))

        let unlinked = try #require(history.subagents.first { $0.id == "nometa" })
        #expect(unlinked.toolCallID == nil)
        #expect(unlinked.history.messages.map(\.text) == ["unlinked prompt"])
        let lost = try #require(history.subagents.first { $0.id == "notranscript" })
        #expect(lost.toolCallID == "toolu_lost")
        #expect(lost.messageIndex == nil)
        #expect(lost.history.messages.isEmpty)
        #expect(history.subagents.first { $0.id == "step" }?.kind == "workflow-subagent")

        // None of it reaches the conversation a transfer carries.
        let decoded = try SessionConversion.decode(archive)
        #expect(decoded.messages == history.messages)
    }

    @Test func aMetaNamingItsParentAgentWinsOverTheCall() throws {
        var archive = try Self.claude([
            Self.row("user", "u1", nil, "go"),
            Self.row("assistant", "a1", "u1", [Self.call("toolu_agent", "Agent")]),
        ])
        let folder = "project/\(Self.session)/subagents/"
        archive.files += [
            .init(path: folder + "agent-parent.jsonl", data: try Self.jsonl([Self.sidechain(Self.row("user", "p1", nil, "parent prompt"))])),
            .init(path: folder + "agent-parent.meta.json", data: try Self.json(["toolUseId": "toolu_agent"])),
            .init(path: folder + "agent-child.jsonl", data: try Self.jsonl([Self.sidechain(Self.row("user", "c1", nil, "child prompt"))])),
            .init(path: folder + "agent-child.meta.json", data: try Self.json(["toolUseId": "toolu_elsewhere", "parentAgentId": "parent"])),
        ]
        let history = try SessionConversion.history(archive)
        #expect(history.subagents.map(\.id) == ["parent"])
        #expect(history.subagents.first?.history.subagents.map(\.id) == ["child"])
    }

    // MARK: - Codex

    @Test func codexMarksCompactionsAndReadsSpawnedRollouts() throws {
        let root = "01a10000-0000-7000-8000-000000000001", child = "01a10000-0000-7000-8000-000000000002"
        let main: [[String: Any]] = [
            ["timestamp": "2026-12-03T10:00:00Z", "ordinal": 0, "type": "session_meta", "payload": ["id": root]],
            Self.codex(1, "message", ["role": "user", "content": [["type": "input_text", "text": "one"]]]),
            Self.codex(2, "message", ["role": "assistant", "content": [["type": "output_text", "text": "two"]]]),
            ["timestamp": "2026-12-03T10:00:03Z", "ordinal": 3, "type": "compacted",
             "payload": ["message": "", "replacement_history": [[String: Any]]()]],
            Self.codex(4, "message", ["role": "user", "content": [["type": "input_text", "text": "three"]]]),
            Self.codex(5, "function_call", ["name": "spawn_agent", "call_id": "call_spawn", "arguments": "{\"task_name\":\"scout\"}"]),
            Self.codex(6, "function_call_output", ["call_id": "call_spawn", "output": "{\"task_name\":\"/root/scout\"}"]),
            Self.codex(7, "message", ["role": "assistant", "content": [["type": "output_text", "text": "four"]]]),
        ]
        let spawned: [[String: Any]] = [
            ["timestamp": "2026-12-03T10:00:05Z", "ordinal": 0, "type": "session_meta", "payload": [
                "id": child, "parent_thread_id": root, "agent_path": "/root/scout", "agent_nickname": "Scout",
                "agent_role": "context_explorer", "subagent_history_start_ordinal": 2,
                "source": ["subagent": ["thread_spawn": ["parent_thread_id": root, "depth": 1]]],
            ]],
            // A forked subagent starts with a copy of its parent's turns.
            Self.codex(1, "message", ["role": "user", "content": [["type": "input_text", "text": "one"]]]),
            Self.codex(2, "message", ["role": "user", "content": [["type": "input_text", "text": "scout prompt"]]]),
            Self.codex(3, "message", ["role": "assistant", "content": [["type": "output_text", "text": "scout answer"]]]),
        ]
        let archive = ArchivedTranscript(format: HarnessTranscriptFormat.codexRolloutV1, agentSessionID: root, files: [
            .init(path: "sessions/2026/12/03/rollout-2026-12-03T10-00-00-\(root).jsonl", data: try Self.jsonl(main)),
            .init(path: "sessions/2026/12/03/rollout-2026-12-03T10-00-05-\(child).jsonl", data: try Self.jsonl(spawned)),
        ])
        let history = try SessionConversion.history(archive)
        #expect(history.messages == (try SessionConversion.decode(archive).messages))
        #expect(history.messages.count == 6)
        // Codex encrypts the summary, so only the place is known.
        #expect(history.compactions.map(\.messageIndex) == [2])
        #expect(history.compactions.first?.summary == nil)

        let agent = try #require(history.subagents.first)
        #expect(history.subagents.count == 1)
        #expect(agent.id == child)
        #expect(agent.toolCallID == "call_spawn")
        #expect(agent.messageIndex == 4)
        #expect(agent.kind == "context_explorer")
        #expect(agent.title == "Scout")
        #expect(agent.history.messages.map(\.text) == ["scout prompt", "scout answer"])
    }

    // MARK: - Antigravity

    @Test func antigravityMarksCheckpointsAndReadsSubagentConversations() throws {
        let parent = "0a000000-0000-4000-8000-000000000001", child = "0a000000-0000-4000-8000-000000000002"
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        func conversation(_ texts: [String]) -> TransferConversation {
            .init(messages: texts.enumerated().map { index, text in
                .init(role: index.isMultiple(of: 2) ? "user" : "assistant", text: text, date: date.addingTimeInterval(Double(index)))
            })
        }
        var archive = try AntigravityTranscriptCodec.encode(
            conversation(["one", "two", "three", "four"]), id: parent, directory: "/tmp/repo", title: "Parent", now: date)
        // Spread the steps out so a checkpoint step fits between two messages.
        let database = try #require(archive.files.firstIndex { $0.path.hasSuffix(".db") })
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("agy-history-\(UUID()).db")
        defer { try? FileManager.default.removeItem(at: url) }
        try archive.files[database].data.write(to: url)
        var steps: [Int64] = []
        do {
            let db = try InteropSQLiteConnection(url: url)
            try db.run("UPDATE steps SET idx = idx * 10 + 1000")
            try db.query("SELECT idx FROM steps ORDER BY idx") { steps.append($0.integer(0)) }
            try #require(steps.count >= 4)
            try db.run("INSERT INTO steps (idx, step_type, status, step_payload) VALUES (?, 23, 3, ?)",
                       [.integer(steps[1] + 1), .blob(AntigravityWire.field(1, "checkpoint"))])
        }
        archive.files[database].data = try Data(contentsOf: url)
        let brain = "brain/\(parent)/.system_generated/"
        archive.files += try AntigravityTranscriptCodec.encode(
            conversation(["child prompt", "child answer"]), id: child, directory: "/tmp/repo", title: "Child", now: date).files
        archive.files += [
            .init(path: brain + "logs/transcript.jsonl", data: try Self.jsonl([
                ["step_index": Int(steps[1] + 1), "type": "CHECKPOINT", "content": "# Resuming from a compaction"],
            ])),
            .init(path: brain + "subagents/\(child).json", data: try Self.json([
                "conversationId": child, "spawnStepIndex": Int(steps[2]),
                "subagentDescriptor": ["typeName": "explorer", "role": "Finds things"],
            ])),
            // Its conversation was never stored.
            .init(path: brain + "subagents/0a000000-0000-4000-8000-000000000003.json", data: try Self.json([
                "conversationId": "0a000000-0000-4000-8000-000000000003", "spawnStepIndex": Int(steps[3]),
            ])),
        ]
        let history = try SessionConversion.history(archive)
        #expect(history.messages.map(\.text) == ["one", "two", "three", "four"])
        #expect(history.messages == (try SessionConversion.decode(archive).messages))
        #expect(history.compactions.map(\.messageIndex) == [2])
        #expect(history.compactions.first?.summary == "# Resuming from a compaction")

        #expect(history.subagents.map(\.id) == [child, "0a000000-0000-4000-8000-000000000003"])
        let agent = try #require(history.subagents.first)
        #expect(agent.messageIndex == 3)
        #expect(agent.kind == "explorer")
        #expect(agent.title == "Finds things")
        #expect(agent.history.messages.map(\.text) == ["child prompt", "child answer"])
        #expect(history.subagents.last?.history.messages.isEmpty == true)
    }

    // MARK: - Junie

    @Test func junieReadsSubagentEventsApartFromTheMainAgent() throws {
        let main: [String: Any] = ["kind": "MainAgent", "id": "main", "name": "main"]
        let checker: [String: Any] = ["kind": "BuiltInAgent", "id": "agent-1", "name": "checker"]
        func event(_ time: Int, _ agent: [String: Any], _ native: [String: Any]) -> [String: Any] {
            ["kind": "SessionA2uxEvent", "taskId": "task-1", "timestampMs": time,
             "event": ["state": "IN_PROGRESS", "agentEvent": native.merging(["agent": agent]) { current, _ in current }]]
        }
        let rows: [[String: Any]] = [
            ["kind": "UserPromptEvent", "requestId": "r1", "prompt": "Check the design", "timestampMs": 1_000],
            ["kind": "TaskStartedEvent", "taskId": "task-1", "timestampMs": 1_001],
            event(1_002, main, ["kind": "McpBlockUpdatedEvent", "stepId": "m1", "toolName": "memory/search",
                                "input": "{\"query\":\"design\"}", "status": "IN_PROGRESS", "details": "{\"query\":\"design\"}"]),
            event(1_003, main, ["kind": "McpBlockUpdatedEvent", "stepId": "m1", "toolName": "memory/search",
                                "input": "{\"query\":\"design\"}", "status": "COMPLETED", "details": "Found two notes."]),
            event(1_004, main, ["kind": "SubagentSpawnedEvent", "stepId": "s1-spawned", "name": "checker", "task": "Review it"]),
            event(1_005, checker, ["kind": "MarkdownBlockUpdatedEvent", "stepId": "s1-request", "text": "Review it"]),
            event(1_006, checker, ["kind": "TerminalBlockUpdatedEvent", "stepId": "t1", "command": "ls",
                                   "status": "COMPLETED", "output": "README.md"]),
            event(1_007, checker, ["kind": "MarkdownBlockUpdatedEvent", "stepId": "s1-result", "text": "Looks fine"]),
            event(1_008, main, ["kind": "ResultBlockUpdatedEvent", "stepId": "done", "result": "All good"]),
        ]
        let archive = ArchivedTranscript(format: HarnessTranscriptFormat.junieSessionV1, agentSessionID: "session-history", files: [
            .init(path: "sessions/session-history/events.jsonl", data: try Self.jsonl(rows)),
        ])
        let history = try SessionConversion.history(archive)
        #expect(history.messages == (try SessionConversion.decode(archive).messages))
        #expect(history.messages.map(\.role) == ["user", "assistant", "user", "assistant"])
        #expect(history.messages.last?.text == "All good")
        #expect(history.compactions.isEmpty)
        // An MCP call is a tool call like any other.
        #expect(history.messages[1].blocks == [.toolUse(id: "junie:task-1:m1", name: "memory/search", input: "{\"query\":\"design\"}")])
        #expect(history.messages[2].blocks == [.toolResult(id: "junie:task-1:m1", text: "Found two notes.", isError: false)])

        let agent = try #require(history.subagents.first)
        #expect(history.subagents.count == 1)
        #expect(agent.id == "task-1/agent-1")
        #expect(agent.kind == "checker")
        #expect(agent.messageIndex == 3)
        #expect(agent.history.messages.map(\.role) == ["user", "assistant", "user", "assistant"])
        #expect(agent.history.messages.first?.text == "Review it")
        #expect(agent.history.messages.last?.text == "Looks fine")
    }

    // MARK: - Every format

    /// Harnesses with nothing more to tell return the decoded conversation,
    /// and the common envelope answers for the native archive inside it.
    /// The agent harness capture is compacted, so its history tells more;
    /// `AgentHarnessCodecTests` covers it.
    @Test(.requiresCaptures, arguments: SwiftHarnessInteropTests.captures.filter { !$0.hasPrefix("agent-harness") })
    func historyOfACaptureHoldsItsDecodedConversation(_ capture: String) throws {
        let archive = try NativeTranscriptCorpus.archive(capture)
        let history = try SessionConversion.history(archive)
        #expect(history.messages == (try SessionConversion.decode(archive).messages))
        #expect(history.compactions.isEmpty)
        #expect(history.subagents.isEmpty)
        #expect(try SessionConversion.history(SessionConversion.export(archive)) == history)
    }

    @Test func historyRoundTripsThroughJSON() throws {
        let nested = SessionHistory(
            messages: [.init(role: "user", text: "inner", date: Date(timeIntervalSince1970: 1))],
            compactions: [.init(messageIndex: 0, date: Date(timeIntervalSince1970: 2), summary: "before")])
        let history = SessionHistory(
            messages: [.init(role: "user", text: "outer", date: Date(timeIntervalSince1970: 3))],
            subagents: [.init(id: "a", toolCallID: "call", messageIndex: 1, kind: "Explore", title: "Look", history: nested)])
        let decoded = try JSONDecoder().decode(SessionHistory.self, from: JSONEncoder().encode(history))
        #expect(decoded == history)
    }

    // MARK: - Rows

    private static let session = "6f1c2a4e-0000-4000-8000-0000000000aa"
    private static let clock = RowClock()

    /// Rows are stamped in the order they are built, a second apart.
    private final class RowClock: @unchecked Sendable {
        private let lock = NSLock()
        private var second = 0

        func next() -> String {
            lock.lock()
            defer { lock.unlock() }
            second += 1
            return String(format: "2026-12-03T%02d:%02d:%02dZ", 10 + second / 3600, second / 60 % 60, second % 60)
        }
    }

    private static func row(_ type: String, _ id: String, _ parent: String?, _ content: Any) -> [String: Any] {
        ["type": type, "uuid": id, "parentUuid": parent as Any? ?? NSNull(), "sessionId": session, "isSidechain": false,
         "timestamp": clock.next(), "message": ["role": type, "content": content]]
    }

    private static func sidechain(_ row: [String: Any]) -> [String: Any] {
        row.merging(["isSidechain": true]) { _, new in new }
    }

    private static func summary(_ id: String, _ boundary: String, _ text: String) -> [String: Any] {
        row("user", id, boundary, text).merging(["isCompactSummary": true]) { _, new in new }
    }

    private static func boundary(
        _ id: String,
        logicalParent: String,
        anchor: String? = nil,
        preserved: [String] = []
    ) -> [String: Any] {
        var row: [String: Any] = [
            "type": "system", "subtype": "compact_boundary", "uuid": id, "parentUuid": NSNull(),
            "logicalParentUuid": logicalParent, "sessionId": session, "isSidechain": false, "timestamp": clock.next(),
        ]
        if let anchor, let head = preserved.first, let tail = preserved.last {
            row["compactMetadata"] = [
                "trigger": "auto",
                "preservedSegment": ["headUuid": head, "anchorUuid": anchor, "tailUuid": tail],
                "preservedMessages": ["anchorUuid": anchor, "uuids": preserved],
            ]
        }
        return row
    }

    private static func text(_ text: String) -> [[String: Any]] {
        [["type": "text", "text": text]]
    }

    private static func call(_ id: String, _ name: String) -> [String: Any] {
        ["type": "tool_use", "id": id, "name": name, "input": [:] as [String: Any]]
    }

    private static func result(_ id: String, _ text: String) -> [String: Any] {
        ["type": "tool_result", "tool_use_id": id, "content": text]
    }

    private static func codex(_ ordinal: Int, _ type: String, _ payload: [String: Any]) -> [String: Any] {
        ["timestamp": String(format: "2026-12-03T10:00:%02dZ", ordinal), "ordinal": ordinal, "type": "response_item",
         "payload": payload.merging(["type": type]) { current, _ in current }]
    }

    private static func json(_ value: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: value)
    }

    private static func jsonl(_ rows: [[String: Any]]) throws -> Data {
        Data(try rows.map { String(decoding: try JSONSerialization.data(withJSONObject: $0), as: UTF8.self) }
            .joined(separator: "\n").utf8)
    }

    private static func claude(_ rows: [[String: Any]]) throws -> ArchivedTranscript {
        ArchivedTranscript(
            format: HarnessTranscriptFormat.claudeSessionV1,
            agentSessionID: session,
            files: [.init(path: "project/\(session).jsonl", data: try jsonl(rows))]
        )
    }
}
