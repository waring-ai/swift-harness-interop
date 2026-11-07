import Foundation

/// Pure codec for Junie (`junie-session-v1`, format reference 3813.7) session archives.
/// Junie stores model state (`state.json`) separately from its presentation
/// event log (`events.jsonl`).
public nonisolated enum JunieTranscriptCodec {
    public static let format = HarnessTranscriptFormat.junieSessionV1
    public static let formatReferenceVersion = "3813.7"

    public static func validateID(_ id: String) throws {
        guard !id.isEmpty, id.utf8.count <= 128, id != ".", id != "..",
              id.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "_-".contains($0)) }) else {
            throw SessionConversionError("Invalid Junie session identifier.")
        }
    }

    public static func newID(now: Date = Date()) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyMMdd-HHmmss"
        return "session-" + formatter.string(from: now) + "-" + UUID().uuidString.lowercased().replacingOccurrences(of: "-", with: "").prefix(12)
    }

    public static func decode(_ archive: ArchivedTranscript) throws -> TransferConversation {
        let prefix = "sessions/\(archive.agentSessionID)/"
        var transcript = JunieEventTranscript()
        if let file = archive.files.first(where: { $0.path == prefix + "events.jsonl" }) {
            try transcript.append(file.data, requireComplete: true)
        }
        let logMessages = transcript.entries.map(\.message)
        let stateMessages = try archive.files.first(where: { $0.path == prefix + "state.json" }).map {
            try JunieNativeHistory.decode($0.data)
        } ?? []
        if logMessages.contains(where: { $0.role == "user" && $0.blocks.isEmpty }) || stateMessages.isEmpty {
            return .init(messages: logMessages)
        }
        return .init(messages: stateMessages)
    }

    public static func encode(
        _ conversation: TransferConversation, id: String, directory: String, title: String,
        model: String? = nil, now: Date = Date()
    ) throws -> ArchivedTranscript {
        try validateID(id)
        let messages = conversation.messages.filter { ["user", "assistant"].contains($0.role) }
        var rows: [[String: Any]] = []
        var records: [[String: Any]] = []
        var sawFirstUser = false
        for (index, message) in messages.enumerated() {
            let ms = (message.date.timeIntervalSince1970 * 1000).rounded()
            let text = message.text.isEmpty ? message.blocks.map(\.text).joined(separator: "\n") : message.text
            if message.role == "user" {
                rows.append(["kind": "UserPromptEvent", "requestId": "req-\(index)", "prompt": text,
                             "presentablePrompt": text, "timestampMs": ms])
                if sawFirstUser {
                    records.append(["request": ["name": "issue_description",
                                                "toolCallId": ["id": "user-\(index)", "name": "issue_description"],
                                                "inputParams": ["rawJsonObject": [String: Any]()]],
                                    "result": ["kind": "SimpleToolResult", "text": text, "content": text, "isError": false]])
                }
                sawFirstUser = true
            } else {
                rows.append(["kind": "SessionA2uxEvent", "taskId": "task-\(index)", "timestampMs": ms,
                             "event": ["state": "COMPLETED", "agentEvent": ["kind": "ResultBlockUpdatedEvent",
                                       "stepId": "step-\(index)", "status": "DONE", "result": text]]])
                records.append(["request": ["name": "answer", "toolCallId": ["id": "assistant-\(index)", "name": "answer"],
                                            "inputParams": ["rawJsonObject": ["solution_summary": text]]],
                                "result": ["kind": "SimpleToolResult", "text": text, "content": text, "isError": false]])
            }
        }
        let first = messages.first(where: { $0.role == "user" })?.text ?? title
        let state: [String: Any] = [
            "lastAgentState": ["issue": ["description": first], "observations": [["element": NSNull(),
                "action": ["rawJsonObject": [String: Any]()], "records": records, "observerMessages": [String]()]], "ideState": [String: Any]()],
            "observations": [String](), "isProcessed": false
        ]
        let envelope: [String: Any] = ["kind": "SessionA2uxEvent", "event": ["state": "COMPLETED",
            "agentEvent": ["kind": "AgentStateUpdatedEvent", "blob": String(decoding: try JunieJSON.data(state), as: UTF8.self)]]]
        var events = Data()
        for row in rows { events.append(try JunieJSON.data(row)); events.append(10) }
        let summary: [String: Any] = ["sessionId": id, "createdAt": Int64((messages.first?.date ?? now).timeIntervalSince1970 * 1000),
                                     "updatedAt": Int64((messages.last?.date ?? now).timeIntervalSince1970 * 1000),
                                     "projectDir": directory, "taskName": title, "lifecycle": "COMPLETED"]
        let prefix = "sessions/\(id)/"
        return .init(format: format, agentSessionID: id, files: [
            .init(path: prefix + "summary.json", data: try JunieJSON.data(summary)),
            .init(path: prefix + "state.json", data: try JunieJSON.data(envelope)),
            .init(path: prefix + "events.jsonl", data: events)
        ])
    }
}

/// Batch runs omit `UserPromptEvent`. Read their persisted model state without
/// transferring setup messages, private thoughts, environment or credentials.
public nonisolated enum JunieNativeHistory {
    public static func decode(_ data: Data) throws -> [TransferConversation.Message] {
        let envelope = try JunieJSON.object(data)
        guard let event = envelope["event"] as? [String: Any],
              let native = event["agentEvent"] as? [String: Any], native["kind"] as? String == "AgentStateUpdatedEvent",
              let blob = native["blob"] as? String else { throw SessionConversionError("Unsupported Junie model memory.") }
        let memory = try JunieJSON.object(Data(blob.utf8))
        guard let state = memory["lastAgentState"] as? [String: Any] else { return [] }
        var count = 0
        return try messages(state, depth: 0, count: &count)
    }

    private static func messages(_ state: [String: Any], depth: Int, count: inout Int) throws -> [TransferConversation.Message] {
        guard depth < 256, count < 100_000 else { throw SessionConversionError("Junie history nesting exceeds the supported limit.") }
        let issue = state["issue"] as? [String: Any] ?? [:]
        var result: [TransferConversation.Message] = []
        if let previous = (issue["previousTasksInfo"] as? [String: Any])?["agentState"] as? [String: Any] {
            result += try messages(previous, depth: depth + 1, count: &count)
        }
        let date = Date.distantPast
        if let prompt = issue["description"] as? String, !prompt.isEmpty { result.append(.init(role: "user", text: prompt, date: date)) }
        var skippedDescription = false
        for observation in state["observations"] as? [[String: Any]] ?? [] {
            count += 1
            for observer in observation["observerMessages"] as? [[String: Any]] ?? [] where observer["type"] == nil {
                if let text = observer["message"] as? String, !text.isEmpty { result.append(.init(role: "user", text: text, date: date)) }
            }
            for record in observation["records"] as? [[String: Any]] ?? [] {
                let request = record["request"] as? [String: Any] ?? [:]
                let tool = request["toolCallId"] as? [String: Any] ?? [:]
                let name = tool["name"] as? String ?? request["name"] as? String ?? ""
                let body = record["result"] as? [String: Any] ?? [:]
                let input = (request["inputParams"] as? [String: Any])?["rawJsonObject"] as? [String: Any] ?? [:]
                let text = body["text"] as? String ?? body["content"] as? String ?? ""
                if ["submit", "answer"].contains(name) {
                    let answer = input["solution_summary"] as? String ?? input["text"] as? String ?? text
                    if !answer.isEmpty { result.append(.init(role: "assistant", text: answer, date: date)) }
                } else if name == "issue_description" {
                    if !skippedDescription { skippedDescription = true }
                    else if !text.isEmpty {
                        result.append(.init(role: "user", text: text, date: date))
                    }
                } else if !name.isEmpty, !["project", "capabilities", "guidelines", "update_status", "thought", "plan"].contains(name) {
                    let id = tool["id"] as? String ?? request["id"] as? String ?? "junie-history-\(count)-\(result.count)"
                    let call = TransferConversation.Block.toolUse(id: id, name: name, input: input.isEmpty ? JunieJSON.text(request["arguments"]) : JunieJSON.text(input))
                    let output = TransferConversation.Block.toolResult(id: id, text: text, isError: body["isError"] as? Bool ?? false)
                    result += [.init(role: "assistant", text: call.text, date: date, blocks: [call]),
                               .init(role: "user", text: output.text, date: date, blocks: [output])]
                }
            }
        }
        return result
    }
}

public nonisolated enum JunieJSON {
    public static func object(_ data: Data) throws -> [String: Any] {
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw SessionConversionError("Invalid Junie native record.")
        }
        return object
    }

    public static func data(_ value: Any) throws -> Data {
        try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .fragmentsAllowed, .withoutEscapingSlashes])
    }

    public static func text(_ value: Any?) -> String {
        guard let value else { return "" }
        return value as? String ?? (try? String(decoding: data(value), as: UTF8.self)) ?? ""
    }

    public static func date(_ value: Any?) -> Date {
        if let milliseconds = value as? Double { return Date(timeIntervalSince1970: milliseconds / 1000) }
        return (value as? String).flatMap(HarnessDate.parse) ?? .distantPast
    }
}

/// Append-only Junie presentation event stream parser with updates coalesced by native step ID.
public nonisolated struct JunieEventTranscript: Sendable {
    public struct Entry: Sendable {
        public var id: String
        public var message: TransferConversation.Message

        public init(id: String, message: TransferConversation.Message) {
            self.id = id
            self.message = message
        }
    }

    public var entries: [Entry] = []
    private var positions: [String: Int] = [:]
    private var partial = Data()
    public private(set) var offset: UInt64 = 0
    private var task = "initial"
    private var output: [String: String] = [:]

    public init() {}

    public mutating func append(_ data: Data, requireComplete: Bool = false) throws {
        partial.append(data)
        while let end = partial.firstIndex(of: 10) {
            let line = Data(partial[..<end])
            let consumed = partial.distance(from: partial.startIndex, to: end) + 1
            if !line.isEmpty { try consume(JunieJSON.object(line), endOffset: offset + UInt64(consumed)) }
            partial.removeFirst(consumed)
            offset += UInt64(consumed)
        }
        if requireComplete, !partial.isEmpty {
            let count = partial.count
            try consume(JunieJSON.object(partial), endOffset: offset + UInt64(count))
            partial.removeAll()
            offset += UInt64(count)
        }
    }

    private mutating func put(
        _ id: String, role: String, text: String, date: Date,
        blocks: [TransferConversation.Block] = []
    ) {
        guard !text.isEmpty || !blocks.isEmpty else { return }
        let entry = Entry(id: id, message: .init(role: role, text: text, date: date, blocks: blocks))
        if let index = positions[id] { entries[index] = entry }
        else { positions[id] = entries.count; entries.append(entry) }
    }

    public mutating func consume(_ row: [String: Any], endOffset: UInt64) throws {
        let date = JunieJSON.date(row["timestampMs"])
        switch row["kind"] as? String {
        case "UserPromptEvent":
            let text = row["presentablePrompt"] as? String ?? row["prompt"] as? String ?? ""
            let id = row["requestId"] as? String ?? "prompt-\(endOffset)"
            if !text.isEmpty {
                put("user:" + id, role: "user", text: text, date: date)
            }
        case "TaskStartedEvent":
            task = row["taskId"] as? String ?? "task-\(endOffset)"
        case "SessionA2uxEvent":
            guard let event = row["event"] as? [String: Any], let native = event["agentEvent"] as? [String: Any] else { return }
            if let agent = native["agent"] as? [String: Any],
               agent["kind"] as? String != "MainAgent" { return }
            let eventTask = (row["taskId"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? task
            let step = eventTask + ":" + (native["stepId"] as? String ?? "main")
            let status = native["status"] as? String ?? ""
            let complete = ["COMPLETED", "DONE", "FINISHED", "SUCCESS", "FAILED", "ERROR", "CANCELLED", "CANCELED", "REJECTED"].contains(status.uppercased())
            switch native["kind"] as? String {
            case "ResultBlockUpdatedEvent":
                let text = native["result"] as? String ?? ""
                put("result:" + step, role: "assistant", text: text, date: date)
            case "TerminalBlockUpdatedEvent", "ToolBlockUpdatedEvent", "ViewFilesBlockUpdatedEvent", "FileChangesBlockUpdatedEvent":
                let kind = native["kind"] as? String ?? ""
                let name: String, input: [String: Any]
                let hasInput: Bool
                if kind == "TerminalBlockUpdatedEvent" {
                    name = "Bash"; input = ["command": native["command"] ?? ""]
                    hasInput = !(native["command"] as? String ?? "").isEmpty
                } else if kind == "ViewFilesBlockUpdatedEvent" {
                    name = "Read"; input = ["files": native["files"] ?? [], "file_path": JunieJSON.text((native["files"] as? [String])?.first)]
                    hasInput = !((native["files"] as? [String]) ?? []).isEmpty
                } else if kind == "FileChangesBlockUpdatedEvent" {
                    name = "Edit"; input = ["changes": native["changes"] ?? []]
                    hasInput = !((native["changes"] as? [Any]) ?? []).isEmpty
                } else {
                    name = native["toolType"] as? String ?? "Tool"
                    input = ["input": native["text"] ?? "", "details": native["details"] ?? ""]
                    hasInput = !(native["text"] as? String ?? "").isEmpty || !(native["details"] as? String ?? "").isEmpty
                }
                let callID = "junie:" + step
                if !hasInput, let existingIndex = positions["call:" + step], let existingBlock = entries[existingIndex].message.blocks.first {
                    put("call:" + step, role: "assistant", text: existingBlock.text, date: date, blocks: [existingBlock])
                } else {
                    let block = TransferConversation.Block.toolUse(id: callID, name: name, input: JunieJSON.text(input))
                    put("call:" + step, role: "assistant", text: block.text, date: date, blocks: [block])
                }
                if let text = native["output"] as? String { output[step] = text }
                else if let delta = native["outputDelta"] as? String { output[step, default: ""] += delta }
                if complete || output[step] != nil {
                    let result = TransferConversation.Block.toolResult(
                        id: callID,
                        text: output[step] ?? JunieJSON.text(native["details"]),
                        isError: ["FAILED", "ERROR", "CANCELLED", "CANCELED", "REJECTED"].contains(status.uppercased()) || (native["exitCode"] as? Int ?? 0) != 0
                    )
                    put("output:" + step, role: "user", text: result.text, date: date, blocks: [result])
                }
            default:
                break
            }
        default:
            break
        }
    }
}
