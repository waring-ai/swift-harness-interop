import Foundation

extension SessionConversion {
    private static func records(_ data: Data) throws -> [[String: Any]] {
        try data.split(separator: 10).map {
            guard let record = try JSONSerialization.jsonObject(with: Data($0)) as? [String: Any] else {
                throw SessionConversionError("The transcript contains an incomplete record. Try again when the agent is idle.")
            }
            return record
        }
    }

    private static func date(_ value: Any?) -> Date {
        (value as? String).flatMap(HarnessDate.parse) ?? Date(timeIntervalSince1970: 0)
    }

    private static func json(_ value: Any?) -> String {
        guard let value else { return "" }
        if let text = value as? String { return text }
        guard JSONSerialization.isValidJSONObject(value),
              let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .fragmentsAllowed, .withoutEscapingSlashes]) else { return "" }
        return String(decoding: data, as: UTF8.self)
    }

    private static func content(_ value: Any?) -> String {
        if let text = value as? String { return text }
        guard let parts = value as? [[String: Any]] else { return json(value) }
        return parts.compactMap { part -> String? in
            switch part["type"] as? String {
            case "text", "input_text", "output_text": return part["text"] as? String
            case "tool_use":
                return "[Historical tool call: \(part["name"] as? String ?? "tool") · \(part["id"] as? String ?? "")]\n\(json(part["input"]))"
            case "tool_result":
                return "[Historical tool result: \(part["tool_use_id"] as? String ?? "")\(part["is_error"] as? Bool == true ? " · error" : "")]\n\(content(part["content"]))"
            case "thinking", "redacted_thinking", "reasoning": return nil
            default: return "[Attachment omitted: \(part["filename"] as? String ?? part["type"] as? String ?? "file")]"
            }
        }.joined(separator: "\n\n")
    }

    private static func toolInput(_ text: String) -> [String: Any] {
        (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any] ?? ["input": text]
    }

    private static func toolName(_ name: String) -> String {
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-")
        let clean = name.unicodeScalars.map { allowed.contains($0) ? String($0) : "_" }.joined()
        return String((clean.isEmpty ? "tool" : clean).prefix(200))
    }

    private static func isClaudeBookkeepingUserText(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return true }
        let tag = trimmed.prefix { !$0.isWhitespace && $0 != ">" }
        if tag == "<agent-message" || tag == "<task-notification" { return true }
        if trimmed.hasPrefix("Caveat:") { return true }
        if trimmed.hasPrefix("<command-name>") || trimmed.hasPrefix("<local-command") { return true }
        return false
    }

    private static func claudeBlocks(_ value: Any?, provenance: [String: Any], role: String = "assistant") -> [TransferConversation.Block] {
        guard var parts = value as? [[String: Any]] else { return [] }
        if let order = provenance["blockOrder"] as? [Int], order.sorted() == Array(parts.indices) {
            parts = zip(order, parts).sorted { $0.0 < $1.0 }.map(\.1)
        }
        let inputs = provenance["inputs"] as? [String: String] ?? [:]
        let names = provenance["names"] as? [String: String] ?? [:]
        let blocks: [TransferConversation.Block] = parts.compactMap { part in
            switch part["type"] as? String {
            case "tool_use":
                guard let id = part["id"] as? String, let name = part["name"] as? String else { return nil }
                let input = inputs[id].flatMap { json(toolInput($0)) == json(part["input"]) ? $0 : nil } ?? json(part["input"])
                let originalName = names[id].flatMap { toolName($0) == name ? $0 : nil } ?? name
                return .toolUse(id: id, name: originalName, input: input)
            case "tool_result":
                guard let id = part["tool_use_id"] as? String else { return nil }
                return .toolResult(id: id, text: content(part["content"]), isError: part["is_error"] as? Bool == true)
            case "thinking", "redacted_thinking", "reasoning": return nil
            default:
                if role == "user", provenance["ordinal"] as? Int == nil, part["type"] as? String == "text",
                   let raw = part["text"] as? String, isClaudeBookkeepingUserText(raw) { return nil }
                let text = content([part])
                return text.isEmpty ? nil : .text(text)
            }
        }
        return blocks.contains { if case .text = $0 { return false }; return true } ? blocks : []
    }

    static func claude(_ archive: ArchivedTranscript) throws -> [TransferConversation.Message] {
        guard let file = archive.files.first(where: { $0.path.lowercased().hasSuffix("/\(archive.agentSessionID.lowercased()).jsonl") }) else {
            throw SessionConversionError("The main Claude transcript is missing.")
        }
        let rows = try records(file.data)
        let indexed = Dictionary(rows.compactMap { row -> (String, [String: Any])? in
            guard let id = row["uuid"] as? String else { return nil }; return (id, row)
        }, uniquingKeysWith: { _, new in new })
        let latestIndexes = Dictionary(rows.enumerated().compactMap { index, row in
            (row["uuid"] as? String).map { ($0, index) }
        }, uniquingKeysWith: { _, new in new })
        let hasParentPointers = rows.contains { $0.keys.contains("parentUuid") }
        var chain: Set<String> = []
        var next = rows.last(where: {
            ["user", "assistant"].contains($0["type"] as? String ?? "")
                && $0["isSidechain"] as? Bool != true
                && $0["isMeta"] as? Bool != true
                && !($0["uuid"] as? String ?? "").isEmpty
        })?["uuid"] as? String
        while let id = next, chain.insert(id).inserted { next = indexed[id]?["parentUuid"] as? String }
        let decoded: [(order: Int, message: TransferConversation.Message)] = rows.enumerated().compactMap { index, row in
            guard row["isMeta"] as? Bool != true, row["isSidechain"] as? Bool != true,
                  let role = row["type"] as? String, ["user", "assistant"].contains(role),
                  let message = row["message"] as? [String: Any] else { return nil }
            let provenance = row["kandoTransfer"] as? [String: Any] ?? [:]
            let transferred = provenance["ordinal"] as? Int != nil
            if !transferred, role == "user", let text = message["content"] as? String, isClaudeBookkeepingUserText(text) { return nil }
            if let id = row["uuid"] as? String {
                if hasParentPointers && !chain.contains(id) { return nil }
                if latestIndexes[id] != index { return nil }
            }
            var blocks = claudeBlocks(message["content"], provenance: provenance, role: role)
            let separator = provenance["blockSeparator"] as? String == "\n" ? "\n" : "\n\n"
            let rawContent: Any?
            if !transferred, role == "user", let parts = message["content"] as? [[String: Any]] {
                rawContent = parts.filter { part in
                    guard part["type"] as? String == "text", let text = part["text"] as? String else { return true }
                    return !isClaudeBookkeepingUserText(text)
                }
            } else {
                rawContent = message["content"]
            }
            var text = blocks.isEmpty ? content(rawContent) : blocks.map(\.text).joined(separator: separator)
            let originalText = text
            let originalBlocks = blocks
            for companion in archive.files where companion.path.contains("/tool-results/") {
                let suffix = companion.path.split(separator: "/").dropFirst().joined(separator: "/")
                if originalText.contains(suffix), let full = String(data: companion.data, encoding: .utf8) {
                    let supplement = "[Archived full tool result]\n" + full
                    text += "\n\n" + supplement
                    if !blocks.isEmpty {
                        let toolID = URL(fileURLWithPath: companion.path).deletingPathExtension().lastPathComponent
                        if let matchIndex = originalBlocks.firstIndex(where: {
                            if case .toolResult(let id, let resultText, _) = $0 {
                                return id == toolID || resultText.contains(suffix)
                            }
                            return false
                        }), case .toolResult(let id, let resultText, let isError) = blocks[matchIndex] {
                            blocks[matchIndex] = .toolResult(id: id, text: resultText + "\n\n" + supplement, isError: isError)
                        } else if let lastResult = blocks.lastIndex(where: { if case .toolResult = $0 { return true }; return false }),
                                  case .toolResult(let id, let resultText, let isError) = blocks[lastResult] {
                            blocks[lastResult] = .toolResult(id: id, text: resultText + "\n\n" + supplement, isError: isError)
                        } else {
                            blocks.append(.text(supplement))
                        }
                    }
                }
            }
            if !blocks.isEmpty { text = blocks.map(\.text).joined(separator: separator) }
            return text.isEmpty ? nil : (provenance["ordinal"] as? Int ?? index,
                .init(role: role, text: text, date: date(row["timestamp"]), blocks: blocks))
        }
        return decoded.sorted { $0.order < $1.order }.map(\.message)
    }

    private static func isCodexToolError(_ value: Any?, payload: [String: Any] = [:]) -> Bool {
        if payload["is_error"] as? Bool == true || payload["isError"] as? Bool == true { return true }
        if let status = (payload["status"] as? String)?.lowercased(),
           ["failed", "error", "declined", "cancelled", "canceled"].contains(status) { return true }
        if let exitCode = payload["exit_code"] as? Int, exitCode != 0 { return true }
        if let error = payload["error"], !(error is NSNull) { return true }
        if let object = value as? [String: Any] {
            if object["isError"] as? Bool == true || object["is_error"] as? Bool == true { return true }
            if let exitCode = object["exit_code"] as? Int, exitCode != 0 { return true }
        }
        if let text = value as? String {
            return text.contains("Process exited with code ") && !text.contains("Process exited with code 0")
        }
        return false
    }

    static func codex(_ archive: ArchivedTranscript) throws -> [TransferConversation.Message] {
        var sessions: [String: [[String: Any]]] = [:]
        for file in archive.files where file.path.hasSuffix(".jsonl") || file.path.hasSuffix(".jsonl.zst") {
            guard let data = file.path.hasSuffix(".zst") ? CodexRollout.decodeCompressed(file.data) : file.data else {
                throw SessionConversionError("The compressed Codex transcript could not be decoded.")
            }
            let rows = try records(data)
            if let meta = rows.first?["payload"] as? [String: Any], let id = meta["id"] as? String ?? meta["session_id"] as? String {
                sessions[id] = rows
            }
        }
        func expanded(_ id: String, before: Int? = nil, seen: Set<String> = []) throws -> [[String: Any]] {
            guard !seen.contains(id), let rows = sessions[id] else { throw SessionConversionError("A Codex fork ancestor is missing or cyclic.") }
            var result: [[String: Any]] = []
            if let meta = rows.first?["payload"] as? [String: Any], let base = meta["history_base"] as? [String: Any],
               let parent = base["thread_id"] as? String, let end = base["end_ordinal_exclusive"] as? Int {
                result = try expanded(parent, before: min(before ?? end, end), seen: seen.union([id]))
            }
            result += rows.filter { row in
                guard let before else { return true }
                return (row["ordinal"] as? Int).map { $0 < before } ?? false
            }
            return result
        }
        var result: [TransferConversation.Message] = []
        var emitted: Set<String> = []
        let rows = try expanded(archive.agentSessionID)
        var rawCalls: Set<String> = [], rawResults: Set<String> = [], presentationCalls: Set<String> = []
        for row in rows {
            guard let payload = row["payload"] as? [String: Any] else { continue }
            if row["type"] as? String == "response_item",
               let id = payload["call_id"] as? String ?? payload["id"] as? String {
                switch payload["type"] as? String {
                case "function_call", "custom_tool_call": rawCalls.insert(id)
                case "function_call_output", "custom_tool_call_output": rawResults.insert(id)
                default: break
                }
            } else if row["type"] as? String == "event_msg", payload["type"] as? String == "item_completed",
                      let item = payload["item"] as? [String: Any], let id = item["id"] as? String,
                      let type = item["type"] as? String, ["McpToolCall", "CommandExecution", "FileChange"].contains(type) {
                presentationCalls.insert(id)
            }
        }
        var pendingResults: [String: TransferConversation.Message] = [:]
        func appendCall(_ block: TransferConversation.Block, id: String, date: Date) {
            result.append(.init(role: "assistant", text: block.text, date: date, blocks: [block]))
            if let pending = pendingResults.removeValue(forKey: id) { result.append(pending) }
        }
        func appendResult(_ block: TransferConversation.Block, id: String, date: Date) {
            let message = TransferConversation.Message(role: "user", text: block.text, date: date, blocks: [block])
            if !emitted.contains("call:" + id), rawCalls.contains(id) || presentationCalls.contains(id) {
                pendingResults[id] = message
            } else {
                result.append(message)
            }
        }
        for row in rows {
            guard let payload = row["payload"] as? [String: Any] else { continue }
            let stamp = date(row["timestamp"])
            if row["type"] as? String == "response_item" {
                let type = payload["type"] as? String ?? ""
                let id = payload["call_id"] as? String ?? payload["id"] as? String ?? UUID().uuidString
                switch type {
                case "message":
                    guard let role = payload["role"] as? String, ["user", "assistant"].contains(role) else { continue }
                    let metadata = payload["internal_chat_message_metadata_passthrough"] as? [String: Any]
                    let kinds = metadata?["content_item_kinds"] as? [String] ?? []
                    func isSetup(_ kind: String) -> Bool {
                        kind.hasPrefix("environments.") || kind == "agents_md.instructions"
                    }
                    let text: String
                    if role == "user", kinds.contains(where: isSetup) {
                        guard let parts = payload["content"] as? [[String: Any]], parts.count == kinds.count else {
                            if kinds.contains(where: { $0.hasPrefix("user.") }) {
                                throw SessionConversionError("The Codex message mixes setup and user content without matching item metadata.")
                            }
                            continue
                        }
                        text = content(zip(parts, kinds).filter { !isSetup($0.1) }.map(\.0))
                    } else {
                        text = content(payload["content"])
                    }
                    if role == "user", !kinds.contains("user.text") && (text.hasPrefix("# AGENTS.md instructions")
                        || text.hasPrefix("<environment_context>")
                        || text.hasPrefix("<permissions instructions>")) { continue }
                    if !text.isEmpty { result.append(.init(role: role, text: text, date: stamp)) }
                case "function_call", "custom_tool_call":
                    if emitted.insert("call:" + id).inserted {
                        let block = TransferConversation.Block.toolUse(id: id, name: payload["name"] as? String ?? "tool", input: json(payload["arguments"] ?? payload["input"]))
                        appendCall(block, id: id, date: stamp)
                    }
                case "function_call_output", "custom_tool_call_output":
                    if emitted.insert("result:" + id).inserted {
                        let failed = isCodexToolError(payload["output"], payload: payload)
                        let block = TransferConversation.Block.toolResult(id: id, text: content(payload["output"]), isError: failed)
                        appendResult(block, id: id, date: stamp)
                    }
                case "web_search_call":
                    result.append(.init(role: "assistant", text: "[Historical web search]\n\(json(payload["action"]))", date: stamp))
                default: break
                }
            } else if row["type"] as? String == "event_msg", payload["type"] as? String == "item_completed",
                      let item = payload["item"] as? [String: Any], let id = item["id"] as? String {
                let name: String, input: String, output: String
                let resultObject = item["result"] as? [String: Any]
                let failed = isCodexToolError(resultObject ?? item["result"], payload: item)
                switch item["type"] as? String {
                case "McpToolCall":
                    name = "\(item["server"] as? String ?? "").\(item["tool"] as? String ?? "")"
                    input = json(item["arguments"])
                    output = content(resultObject?["content"] ?? item["result"])
                case "CommandExecution":
                    name = "shell"; input = json(item["command"]); output = json(item["aggregated_output"] ?? item["formatted_output"])
                case "FileChange":
                    name = "apply_patch"; input = json(item["changes"])
                    let stdout = json(item["stdout"])
                    let stderr = json(item["stderr"])
                    output = [stdout, stderr].filter { !$0.isEmpty }.joined(separator: "\n")
                default: continue
                }
                if !rawCalls.contains(id), emitted.insert("call:" + id).inserted {
                    let block = TransferConversation.Block.toolUse(id: id, name: name, input: input)
                    appendCall(block, id: id, date: stamp)
                }
                if !rawResults.contains(id), emitted.insert("result:" + id).inserted {
                    let block = TransferConversation.Block.toolResult(id: id, text: output, isError: failed)
                    appendResult(block, id: id, date: stamp)
                }
            }
        }
        return result
    }

    private static func compareOpenCodeIDs(_ lhs: String, _ rhs: String) -> ComparisonResult {
        if lhs.count >= 16, rhs.count >= 16, lhs.hasPrefix("msg_"), rhs.hasPrefix("msg_") {
            return lhs == rhs ? .orderedSame : (lhs < rhs ? .orderedAscending : .orderedDescending)
        }
        return lhs.compare(rhs, options: .numeric)
    }

    static func openCode(_ archive: ArchivedTranscript) throws -> [TransferConversation.Message] {
        guard let file = archive.files.first(where: { $0.path == "\(archive.agentSessionID).json" }),
              let object = try JSONSerialization.jsonObject(with: file.data) as? [String: Any],
              let messages = object["messages"] as? [[String: Any]] else { throw SessionConversionError("The OpenCode export is incomplete.") }
        let v2 = archive.format == HarnessTranscriptFormat.openCodeExportV2
        let readable = v2 ? messages.map { ["info": OpenCodeV2Transcript.info($0), "parts": OpenCodeV2Transcript.parts($0)] } : messages
        let revertID = ((object["info"] as? [String: Any])?["revert"] as? [String: Any])?["messageID"] as? String
        return readable.sorted {
            let lhs = (($0["info"] as? [String: Any])?["id"] as? String) ?? ""
            let rhs = (($1["info"] as? [String: Any])?["id"] as? String) ?? ""
            return compareOpenCodeIDs(lhs, rhs) == .orderedAscending
        }.compactMap { row in
            guard let info = row["info"] as? [String: Any], let role = info["role"] as? String,
                  ["user", "assistant"].contains(role), let parts = row["parts"] as? [[String: Any]] else { return nil }
            if let revertID, let id = info["id"] as? String, compareOpenCodeIDs(id, revertID) != .orderedAscending { return nil }
            let texts = parts.compactMap { part -> String? in
                switch part["type"] as? String {
                case "text": return part["ignored"] as? Bool == true || part["synthetic"] as? Bool == true ? nil : part["text"] as? String
                case "file": return "[Attachment omitted: \(part["filename"] as? String ?? "file")]"
                case "tool":
                    let state = part["state"] as? [String: Any] ?? [:]
                    let status = state["status"] as? String ?? "incomplete"
                    return "[Historical tool call: \(part["tool"] as? String ?? "tool")]\n\(json(state["input"]))\n[Historical tool result: \(status)]\n\(json(state["output"] ?? state["error"]))"
                default: return nil
                }
            }
            let text = texts.joined(separator: "\n\n")
            let milliseconds = ((info["time"] as? [String: Any])?["created"] as? Double) ?? 0
            return text.isEmpty ? nil : .init(role: role, text: text, date: Date(timeIntervalSince1970: milliseconds / 1000))
        }
    }

    public static func completedToolHistory(_ messages: [TransferConversation.Message]) -> [(ordinal: Int, nativeTools: Bool)] {
        var calls: [String: Int] = [:], results: [String: Int] = [:]
        var ids: [Int: Set<String>] = [:], invalid: Set<String> = []
        for (index, message) in messages.enumerated() {
            for block in message.blocks {
                switch block {
                case .toolUse(let id, _, _):
                    ids[index, default: []].insert(id)
                    if calls.updateValue(index, forKey: id) != nil || message.role != "assistant" { invalid.insert(id) }
                case .toolResult(let id, _, _):
                    ids[index, default: []].insert(id)
                    if results.updateValue(index, forKey: id) != nil || message.role != "user" { invalid.insert(id) }
                case .text: break
                }
            }
        }
        var visited: Set<Int> = [], scheduled: [Int: [Int]] = [:], native: Set<Int> = []
        for start in ids.keys.sorted() where !visited.contains(start) {
            var group: Set<Int> = [], stack = [start], complete = true
            while let index = stack.popLast() {
                guard group.insert(index).inserted else { continue }
                for id in ids[index] ?? [] {
                    guard !id.isEmpty, !invalid.contains(id), let call = calls[id], let result = results[id], call < result else {
                        complete = false; continue
                    }
                    stack.append(call); stack.append(result)
                }
            }
            visited.formUnion(group)
            guard complete, let end = group.max() else { continue }
            scheduled[end] = group.sorted().filter { messages[$0].role == "assistant" }
                + group.sorted().filter { messages[$0].role == "user" }
            native.formUnion(group)
        }
        return messages.indices.flatMap { index -> [(Int, Bool)] in
            if let group = scheduled[index] { return group.map { ($0, true) } }
            return native.contains(index) ? [] : [(index, false)]
        }
    }

    public static func encode(
        _ conversation: TransferConversation, for agent: HarnessAgent, sessionID: String,
        directory: String, title: String, model: String? = nil, now: Date = Date(),
        openCodeFormat: String = HarnessTranscriptFormat.openCodeExportV1
    ) throws -> ArchivedTranscript {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        func stamp(_ date: Date) -> String { formatter.string(from: date) }
        func data(_ value: Any) throws -> Data { try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]) }
        func lines(_ values: [[String: Any]]) throws -> Data {
            var result = Data()
            for value in values { result.append(try data(value)); result.append(10) }
            return result
        }
        let version = versions[agent] ?? ""
        switch agent {
        case .antigravity:
            return try AntigravityTranscriptCodec.encode(conversation, id: sessionID, directory: directory, title: title, now: now)
        case .kiro:
            return try KiroTranscriptCodec.encode(conversation, id: sessionID, directory: directory, title: title, model: model, now: now)
        case .junie:
            return try JunieTranscriptCodec.encode(conversation, id: sessionID, directory: directory, title: title, model: model, now: now)
        case .claudeCode:
            var parent: String?
            let rows: [[String: Any]] = completedToolHistory(conversation.messages).map { ordinal, nativeTools in
                let item = conversation.messages[ordinal]
                let id = UUID().uuidString.lowercased()
                var provenance: [String: Any] = ["ordinal": ordinal]
                var inputs: [String: String] = [:], names: [String: String] = [:]
                var blocks: [[String: Any]] = nativeTools ? item.blocks.map { block in
                    switch block {
                    case .text(let text): return ["type": "text", "text": text]
                    case .toolUse(let id, let name, let input):
                        inputs[id] = input; names[id] = name
                        return ["type": "tool_use", "id": id, "name": toolName(name), "input": toolInput(input)]
                    case .toolResult(let id, let text, let isError):
                        return ["type": "tool_result", "tool_use_id": id, "content": text, "is_error": isError]
                    }
                } : [["type": "text", "text": item.text]]
                if nativeTools, item.role == "user" {
                    let order = blocks.indices.filter { blocks[$0]["type"] as? String == "tool_result" }
                        + blocks.indices.filter { blocks[$0]["type"] as? String != "tool_result" }
                    if order != Array(blocks.indices) {
                        provenance["blockOrder"] = order
                        blocks = order.map { blocks[$0] }
                    }
                }
                if !inputs.isEmpty { provenance["inputs"] = inputs; provenance["names"] = names }
                if nativeTools, item.blocks.count > 1,
                   item.text == item.blocks.map(\.text).joined(separator: "\n") {
                    provenance["blockSeparator"] = "\n"
                }
                var message: [String: Any] = ["role": item.role, "content": blocks]
                if item.role == "assistant" {
                    message.merge(["id": "msg_" + id, "type": "message", "model": "<synthetic>",
                                   "stop_reason": blocks.contains { $0["type"] as? String == "tool_use" } ? "tool_use" : "end_turn",
                                   "stop_sequence": NSNull(), "usage": ["input_tokens": 0, "output_tokens": 0]]) { _, new in new }
                }
                let row: [String: Any] = ["type": item.role, "uuid": id, "parentUuid": parent as Any? ?? NSNull(),
                    "sessionId": sessionID, "cwd": directory, "version": version, "isSidechain": false,
                    "userType": "external", "timestamp": stamp(item.date), "message": message, "kandoTransfer": provenance]
                parent = id
                return row
            }
            let folder = directory.map { $0.isLetter || $0.isNumber ? String($0) : "-" }.joined()
            return .init(format: HarnessTranscriptFormat.claudeSessionV1, agentSessionID: sessionID,
                         files: [.init(path: "\(folder)/\(sessionID).jsonl", data: try lines(rows))])
        case .codex:
            var rows: [[String: Any]] = [["timestamp": stamp(now), "type": "session_meta", "payload": [
                "id": sessionID, "session_id": sessionID, "timestamp": stamp(now), "cwd": directory,
                "originator": "codex-tui", "cli_version": version, "source": "cli", "model_provider": "openai",
                "base_instructions": ["text": ""], "title": title]]]
            for item in conversation.messages {
                var payload: [String: Any] = ["type": "message", "role": item.role,
                    "content": [["type": item.role == "user" ? "input_text" : "output_text", "text": item.text]]]
                if item.role == "user" {
                    payload["internal_chat_message_metadata_passthrough"] = ["content_item_kinds": ["user.text"]]
                }
                rows.append(["timestamp": stamp(item.date), "type": "response_item", "payload": payload])
                let event: [String: Any] = item.role == "user"
                    ? ["type": "user_message", "message": item.text, "images": [], "local_images": [],
                       "audio": [], "local_audio": [], "text_elements": []]
                    : ["type": "agent_message", "message": item.text, "phase": NSNull(), "memory_citation": NSNull()]
                rows.append(["timestamp": stamp(item.date), "type": "event_msg", "payload": event])
            }
            let day = String(stamp(now).prefix(10)).replacingOccurrences(of: "-", with: "/")
            let name = stamp(now).replacingOccurrences(of: ":", with: "-")
            return .init(format: HarnessTranscriptFormat.codexRolloutV1, agentSessionID: sessionID,
                         files: [.init(path: "sessions/\(day)/rollout-\(name)-\(sessionID).jsonl", data: try lines(rows))])
        case .openCode:
            guard let model, let slash = model.firstIndex(of: "/"), slash != model.startIndex,
                  model.index(after: slash) != model.endIndex else {
                throw SessionConversionError("Select an OpenCode model in its settings or start an OpenCode session before converting.")
            }
            let providerID = String(model[..<slash]), modelID = String(model[model.index(after: slash)...])
            let milliseconds = Int64(now.timeIntervalSince1970 * 1000)
            if openCodeFormat == HarnessTranscriptFormat.openCodeExportV2 {
                let modelComponents = modelID.split(separator: "#", maxSplits: 1).map(String.init)
                let nativeModel = ["providerID": providerID, "id": modelComponents[0],
                                   "variant": modelComponents.count == 2 ? modelComponents[1] : "default"]
                let tokens: [String: Any] = ["input": 0, "output": 0, "reasoning": 0, "cache": ["read": 0, "write": 0]]
                let messages: [[String: Any]] = conversation.messages.enumerated().map { offset, item in
                    let id = openCodeID("msg", milliseconds: milliseconds - Int64(conversation.messages.count) - 1000 + Int64(offset))
                    let time = Int64((item.date.timeIntervalSince1970 * 1000).rounded())
                    if item.role == "user" {
                        return ["id": id, "type": "user", "time": ["created": time], "text": item.text, "files": []]
                    }
                    return ["id": id, "type": "assistant", "time": ["created": time, "completed": time],
                            "agent": "build", "model": nativeModel, "content": [["type": "text", "text": item.text]],
                            "finish": "stop", "cost": 0, "tokens": tokens]
                }
                let info: [String: Any] = ["id": sessionID, "projectID": "global", "location": ["directory": directory],
                    "title": title, "model": nativeModel, "cost": 0, "tokens": tokens, "outcome": "succeeded",
                    "time": ["created": milliseconds, "updated": milliseconds, "idle": milliseconds]]
                return .init(format: HarnessTranscriptFormat.openCodeExportV2, agentSessionID: sessionID,
                    files: [.init(path: "\(sessionID).json", data: try data(["info": info, "messages": messages]))])
            }
            guard openCodeFormat == HarnessTranscriptFormat.openCodeExportV1 else {
                throw SessionConversionError("This OpenCode transcript format cannot be written.")
            }
            var parent = ""
            let messages: [[String: Any]] = conversation.messages.enumerated().map { offset, item in
                let orderingTime = milliseconds - Int64(conversation.messages.count) - 1000 + Int64(offset)
                let id = openCodeID("msg", milliseconds: orderingTime)
                let time = Int64((item.date.timeIntervalSince1970 * 1000).rounded())
                var info: [String: Any] = ["id": id, "sessionID": sessionID, "role": item.role,
                    "time": ["created": time], "agent": "build"]
                if item.role == "user" {
                    parent = id
                    info["model"] = ["providerID": providerID, "modelID": modelID]
                } else {
                    info.merge(["parentID": parent, "modelID": modelID, "providerID": providerID,
                        "mode": "build", "path": ["cwd": directory, "root": directory], "cost": 0,
                        "tokens": ["input": 0, "output": 0, "reasoning": 0, "cache": ["read": 0, "write": 0]],
                        "time": ["created": time, "completed": time], "finish": "stop"]) { _, new in new }
                }
                return ["info": info, "parts": [["id": openCodeID("prt", milliseconds: orderingTime), "sessionID": sessionID, "messageID": id,
                    "type": "text", "text": item.text, "time": ["start": time, "end": time]]]]
            }
            let info: [String: Any] = ["id": sessionID, "slug": "kando-conversion", "projectID": "global",
                "directory": directory, "title": title, "version": version,
                "time": ["created": milliseconds, "updated": milliseconds]]
            return .init(format: HarnessTranscriptFormat.openCodeExportV1, agentSessionID: sessionID,
                         files: [.init(path: "\(sessionID).json", data: try data(["info": info, "messages": messages]))])
        }
    }
}
