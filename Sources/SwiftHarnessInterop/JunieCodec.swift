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

    /// Prefer the presentation log, whose events carry real timestamps. Batch
    /// runs omit prompts there, so fall back to model memory, dated from any
    /// log entries that match it in order.
    public static func decode(_ archive: ArchivedTranscript) throws -> TransferConversation {
        let prefix = "sessions/\(archive.agentSessionID)/"
        guard let events = archive.files.first(where: { $0.path == prefix + "events.jsonl" }) else {
            throw SessionConversionError("The Junie event transcript is missing.")
        }
        var transcript = JunieEventTranscript()
        try transcript.append(events.data, requireComplete: true)
        let displayed = transcript.entries.map(\.message)
        if let state = archive.files.first(where: { $0.path == prefix + "state.json" }),
           let memory = try? JunieNativeHistory.decode(state.data),
           memory.filter({ $0.role == "user" && $0.blocks.isEmpty }).count > displayed.filter({ $0.role == "user" && $0.blocks.isEmpty }).count {
            var enriched = memory
            var displayCursor = 0
            for index in enriched.indices where enriched[index].date == .distantPast {
                if let match = displayed[displayCursor...].firstIndex(where: { $0.role == enriched[index].role && $0.text == enriched[index].text }) {
                    enriched[index].date = displayed[match].date
                    displayCursor = match + 1
                }
            }
            return .init(messages: enriched)
        }
        return .init(messages: displayed)
    }

    /// Both native model memory and native replay events are necessary. The
    /// empty patch is significant: null tells Junie there is no prior task.
    public static func encode(
        _ conversation: TransferConversation, id: String, directory: String, title: String,
        model: String? = nil, now: Date = Date()
    ) throws -> ArchivedTranscript {
        try validateID(id)
        let messages = conversation.messages.filter { ["user", "assistant"].contains($0.role) }
        guard messages.contains(where: { $0.role == "user" }) else { throw SessionConversionError("Junie needs a user message to continue.") }
        let namespace = "com.intellij.ml.llm.matterhorn."
        var observations: [[String: Any]] = [], rows: [[String: Any]] = []
        func stamp(_ date: Date) -> Int64 { Int64(date.timeIntervalSince1970 * 1000) }
        let agent: [String: Any] = ["kind": "MainAgent", "id": "main", "name": "main", "type": "LINEAR"]
        func userTurn(_ text: String, _ date: Date) {
            let index = rows.count
            observations.append([
                "assistantRequest": ["type": namespace + "llm.MatterhornAssistantSimpleMessage", "content": ""],
                "observerMessages": [["type": "issue_description"]],
                "records": [["request": ["type": namespace + "agent.actions.SimpleActionRequest", "name": "issue_description",
                                           "arguments": "", "thought": "", "content": "", "isTerminalAction": false],
                             "result": ["content": text, "images": [String](), "text": text], "useSummary": false]]
            ])
            rows.append(["kind": "UserPromptEvent", "requestId": "kando-\(index)", "prompt": text,
                         "presentablePrompt": text, "requiresConfirmation": false, "timestampMs": stamp(date)])
        }
        func answer(_ text: String, _ date: Date) {
            let index = rows.count
            let tool: [String: Any] = ["id": "kando-\(index)", "callId": "kando-call-\(index)", "name": "submit", "provider": "OpenAI"]
            let input: [String: Any] = ["rawJsonObject": ["solution_summary": text]]
            observations.append([
                "assistantRequest": ["type": namespace + "llm.MatterhornAssistantChatMessageWithToolUses",
                                     "toolUses": [["toolCallId": tool, "input": input]], "content": ""],
                "observerMessages": [String](),
                "records": [["request": ["type": namespace + "agent.actions.ToolActionRequest", "toolCallId": tool,
                                           "inputParams": input, "thought": "", "content": text, "isTerminalAction": true, "id": "kando-\(index)"],
                             "result": ["content": text, "images": [String](), "text": text], "useSummary": false, "group": "SUBMIT"]]
            ])
            rows.append(result(text, step: "kando-\(index)", date))
        }
        func result(_ text: String, step: String, _ date: Date) -> [String: Any] {
            ["kind": "SessionA2uxEvent", "taskId": "kando-history", "timestampMs": stamp(date),
             "event": ["state": "COMPLETED", "agentEvent": ["kind": "ResultBlockUpdatedEvent", "agent": agent,
                        "stepId": step, "result": text, "title": "Result", "changes": [String]()]]]
        }
        // Completed tool pairs become one native step per calling turn: the
        // model's tool uses with a result record for each. The presentation
        // log shows them as tool blocks and carries the exact originals.
        let native = SessionConversion.toolSteps(messages)
        let results = SessionConversion.toolResults(messages, in: native)
        var step: (texts: [String], calls: [(id: String, name: String, input: String, date: Date)], date: Date)?
        func flush() {
            guard let current = step else { return }
            step = nil
            let index = rows.count
            var uses: [[String: Any]] = [], records: [[String: Any]] = [], calls: [[String: Any]] = [], outputs: [[String: Any]] = []
            if !current.texts.isEmpty { rows.append(result(current.texts.joined(separator: "\n\n"), step: "kando-\(index)", current.date)) }
            for call in current.calls {
                guard let output = results[call.id] else { continue }
                let name = SessionConversion.toolName(call.name)
                let object = SessionConversion.toolInput(call.input)
                let tool: [String: Any] = ["id": call.id, "callId": "callid_" + UUID().uuidString.lowercased(), "name": name, "provider": "OpenAI"]
                let parameters = object.keys.sorted().map { key -> String in
                    let value = object[key].map { $0 as? String ?? JunieJSON.text($0) } ?? ""
                    return " - \"\(key)\"=" + (object[key] is String ? "\"\(value)\"" : value)
                }
                uses.append(["toolCallId": tool, "input": ["rawJsonObject": object]])
                records.append(["request": ["type": namespace + "agent.actions.ToolActionRequest", "toolCallId": tool,
                                            "inputParams": ["rawJsonObject": object], "thought": "",
                                            "content": "\ntool name: \(name)\ntool parameters:\n" + parameters.joined(separator: ",\n"),
                                            "isTerminalAction": false, "id": call.id],
                                "result": ["content": output.text, "images": [String](), "text": output.text], "useSummary": false,
                                "group": junieGroup(name)])
                let blockID = "kando-tool-" + call.id
                calls.append(["kind": "SessionA2uxEvent", "taskId": "kando-history", "timestampMs": stamp(call.date),
                              "kandoTransfer": ["id": call.id, "name": call.name, "input": call.input],
                              "event": ["state": "IN_PROGRESS", "agentEvent": ["kind": "ToolBlockUpdatedEvent", "agent": agent,
                                        "stepId": blockID, "status": "IN_PROGRESS", "toolType": name, "text": call.input, "details": ""]]])
                let status = output.isError ? "FAILED" : "COMPLETED"
                outputs.append(["kandoOrder": output.order, "kind": "SessionA2uxEvent", "taskId": "kando-history", "timestampMs": stamp(output.date),
                                "kandoTransfer": ["id": call.id, "output": output.text, "isError": output.isError],
                                "event": ["state": "COMPLETED", "agentEvent": ["kind": "ToolBlockUpdatedEvent", "agent": agent,
                                          "stepId": blockID, "status": status, "toolType": name, "text": call.input,
                                          "details": "", "output": output.text]]])
            }
            observations.append([
                "assistantRequest": ["type": namespace + "llm.MatterhornAssistantChatMessageWithToolUses",
                                     "toolUses": uses, "content": current.texts.joined(separator: "\n\n")],
                "observerMessages": [String](), "records": records
            ])
            rows += calls + outputs.sorted { ($0["kandoOrder"] as? Int ?? 0) < ($1["kandoOrder"] as? Int ?? 0) }
                .map { var row = $0; row["kandoOrder"] = nil; return row }
        }
        for (index, message) in messages.enumerated() {
            if native.contains(index) {
                if message.role == "assistant" {
                    var current = step ?? ([], [], message.date)
                    for block in message.blocks {
                        switch block {
                        case .text(let text): current.texts.append(text)
                        case .toolUse(let id, let name, let input): current.calls.append((id, name, input, message.date))
                        case .toolResult, .image: break
                        }
                    }
                    step = current
                } else {
                    flush()
                    let texts = message.blocks.compactMap { block -> String? in if case .text(let text) = block { return text }; return nil }
                    if !texts.isEmpty { userTurn(texts.joined(separator: "\n\n"), message.date) }
                }
                continue
            }
            flush()
            let text = message.text.isEmpty ? message.blocks.map(\.text).joined(separator: "\n") : message.text
            if message.role == "user" { userTurn(text, message.date) } else { answer(text, message.date) }
        }
        flush()
        let history: [String: Any] = ["viewedFiles": [String](), "viewedImports": [String](), "shownCode": [String: String](),
                                      "currentDirectory": directory, "env": [String: String](), "lastCachedRequest": -1, "pendingSummaries": [String: String]()]
        let state: [String: Any] = [
            "currentDirectory": directory,
            "lastAgentState": ["type": namespace + "agent.states.AgentState", "issue": ["name": title, "description": messages.first(where: { $0.role == "user" })?.text ?? ""],
                               "observations": observations, "isFinished": true],
            "lastSessionHistorySnapshot": history, "lastAgentPatch": "", "lastAgentName": "issue",
            "lastAgentParameters": ["model_parameters": ["model": ["name": model ?? "gpt-6.1-sol", "provider": "OpenAI", "jbai": model ?? "gpt-6.1-sol"]]],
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
                // The runtime reports its environment this way, wrapped in one
                // tag (`<terminal_status>`, `<language_detection>`); that is
                // setup for the model, never something the person wrote.
                if let text = observer["message"] as? String, !text.isEmpty, !isRuntimeReport(text) {
                    result.append(.init(role: "user", text: text, date: date))
                }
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
                    // Native's first description is already represented by
                    // issue; converted subsequent user turns remain records.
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

extension JunieTranscriptCodec {
    /// Junie's history processor keeps a previous task's tools by group when it
    /// compresses that task for a follow-up; a record without one is dropped.
    /// Foreign tools have no native group, so shells count as commands and
    /// everything else as an external (MCP) tool.
    static func junieGroup(_ name: String) -> String {
        let lower = name.lowercased()
        let shells = ["bash", "shell", "exec_command", "run_command", "run_shell_command", "execute_command", "local_shell", "terminal"]
        return shells.contains(lower) || lower.hasSuffix("_shell") || lower.hasSuffix("bash") ? "BASH" : "MCP"
    }
}

extension JunieNativeHistory {
    static func isRuntimeReport(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("<"), let end = trimmed.firstIndex(of: ">") else { return false }
        let tag = trimmed[trimmed.index(after: trimmed.startIndex)..<end]
        guard !tag.isEmpty, tag.allSatisfy({ $0.isLetter || $0 == "_" || $0 == "-" }) else { return false }
        return trimmed.hasSuffix("</\(tag)>")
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
    private(set) var task = "initial"
    private var output: [String: String] = [:]
    /// The subagent whose events become entries; the main agent's when nil.
    private var subagent: (task: String, id: String)?

    public init() {}

    /// Reads one subagent's turns out of the same event stream.
    init(following id: String, inTask task: String) {
        subagent = (task, id)
    }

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
            // A person prompts the main agent; a subagent's prompt comes from the agent that spawned it.
            if !text.isEmpty, subagent == nil {
                put("user:" + id, role: "user", text: text, date: date)
            }
        case "TaskStartedEvent":
            task = row["taskId"] as? String ?? "task-\(endOffset)"
        case "SessionA2uxEvent":
            guard let event = row["event"] as? [String: Any], let native = event["agentEvent"] as? [String: Any] else { return }
            let eventTask = (row["taskId"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? task
            let agent = native["agent"] as? [String: Any]
            let isMain = agent.map { $0["kind"] as? String == "MainAgent" } ?? true
            if let subagent {
                guard !isMain, agent?["id"] as? String == subagent.id, eventTask == subagent.task else { return }
            } else if !isMain {
                return
            }
            let step = eventTask + ":" + (native["stepId"] as? String ?? "main")
            if let transfer = row["kandoTransfer"] as? [String: Any], let id = transfer["id"] as? String {
                if let name = transfer["name"] as? String, let input = transfer["input"] as? String {
                    let block = TransferConversation.Block.toolUse(id: id, name: name, input: input)
                    put("call:" + step, role: "assistant", text: block.text, date: date, blocks: [block])
                } else if let text = transfer["output"] as? String {
                    let block = TransferConversation.Block.toolResult(id: id, text: text, isError: transfer["isError"] as? Bool ?? false)
                    put("output:" + step, role: "user", text: block.text, date: date, blocks: [block])
                }
                return
            }
            let status = native["status"] as? String ?? ""
            let complete = ["COMPLETED", "DONE", "FINISHED", "SUCCESS", "FAILED", "ERROR", "CANCELLED", "CANCELED", "REJECTED"].contains(status.uppercased())
            switch native["kind"] as? String {
            case "ResultBlockUpdatedEvent":
                let text = native["result"] as? String ?? ""
                put("result:" + step, role: "assistant", text: text, date: date)
            case "MarkdownBlockUpdatedEvent":
                // A subagent's prompt and its reply arrive as Markdown blocks.
                guard subagent != nil else { break }
                let isRequest = (native["stepId"] as? String ?? "").hasSuffix("-request")
                put((isRequest ? "user:" : "result:") + step, role: isRequest ? "user" : "assistant",
                    text: native["text"] as? String ?? "", date: date)
            case "TerminalBlockUpdatedEvent", "ToolBlockUpdatedEvent", "ViewFilesBlockUpdatedEvent", "FileChangesBlockUpdatedEvent",
                 "McpBlockUpdatedEvent":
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
                } else if kind == "McpBlockUpdatedEvent" {
                    // The input is the call's JSON as text; `details` ends as Junie's account of the result.
                    let text = native["input"] as? String ?? ""
                    name = native["toolName"] as? String ?? "mcp"
                    input = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any] ?? ["input": text]
                    hasInput = !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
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
