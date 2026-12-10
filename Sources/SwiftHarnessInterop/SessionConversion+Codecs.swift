import Foundation

extension SessionConversion {
    static func records(_ data: Data) throws -> [[String: Any]] {
        try data.split(separator: 10).map {
            guard let record = try JSONSerialization.jsonObject(with: Data($0)) as? [String: Any] else {
                throw SessionConversionError("The transcript contains an incomplete record. Try again when the agent is idle.")
            }
            return record
        }
    }

    static func date(_ value: Any?) -> Date {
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
            case "image", "input_image": return TransferConversation.Block.imagePlaceholder
            default:
                if imageBlock(part) != nil { return TransferConversation.Block.imagePlaceholder }
                return "[Attachment omitted: \(part["filename"] as? String ?? part["type"] as? String ?? "file")]"
            }
        }.joined(separator: "\n\n")
    }

    /// An image content part in any harness's shape: Claude's base64 source,
    /// an MCP image, Codex's `input_image` data URL, or an OpenCode file.
    static func imageBlock(_ part: [String: Any]) -> TransferConversation.Block? {
        switch part["type"] as? String {
        case "image":
            if let source = part["source"] as? [String: Any], source["type"] as? String == "base64",
               let mediaType = source["media_type"] as? String, let data = source["data"] as? String {
                return .image(mediaType: mediaType, data: data)
            }
            guard let mediaType = part["mimeType"] as? String, mediaType.hasPrefix("image/"),
                  let data = part["data"] as? String else { return nil }
            return .image(mediaType: mediaType, data: data)
        case "input_image":
            return (part["image_url"] as? String).flatMap(TransferConversation.Block.image(dataURL:))
        case "file":
            guard let mediaType = part["mime"] as? String, mediaType.hasPrefix("image/") else { return nil }
            if let data = part["data"] as? String, !data.hasPrefix("data:") { return .image(mediaType: mediaType, data: data) }
            return (part["url"] as? String ?? part["uri"] as? String ?? part["data"] as? String)
                .flatMap(TransferConversation.Block.image(dataURL:))
        default:
            return nil
        }
    }

    static func imageBlocks(_ value: Any?) -> [TransferConversation.Block] {
        (value as? [[String: Any]] ?? []).compactMap(imageBlock)
    }

    /// The text of content parts whose images become blocks of their own.
    static func textContent(_ value: Any?) -> String {
        guard let parts = value as? [[String: Any]] else { return content(value) }
        return content(parts.filter { imageBlock($0) == nil })
    }

    static func dataURL(_ mediaType: String, _ data: String) -> String {
        "data:\(mediaType);base64,\(data)"
    }

    static func toolInput(_ text: String) -> [String: Any] {
        (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any] ?? ["input": text]
    }

    /// Codex sends arguments to the model as a JSON object string.
    private static func codexArguments(_ input: String) -> String {
        if let object = try? JSONSerialization.jsonObject(with: Data(input.utf8)), object is [String: Any] { return input }
        return json(["input": input])
    }

    static func toolName(_ name: String) -> String {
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
        let blocks: [TransferConversation.Block] = parts.flatMap { part -> [TransferConversation.Block] in
            switch part["type"] as? String {
            case "tool_use":
                guard let id = part["id"] as? String, let name = part["name"] as? String else { return [] }
                let input = inputs[id].flatMap { json(toolInput($0)) == json(part["input"]) ? $0 : nil } ?? json(part["input"])
                let originalName = names[id].flatMap { toolName($0) == name ? $0 : nil } ?? name
                return [.toolUse(id: id, name: originalName, input: input)]
            case "tool_result":
                guard let id = part["tool_use_id"] as? String else { return [] }
                let result = TransferConversation.Block.toolResult(
                    id: id, text: textContent(part["content"]), isError: part["is_error"] as? Bool == true)
                return [result] + imageBlocks(part["content"])
            case "thinking", "redacted_thinking", "reasoning": return []
            default:
                if let image = imageBlock(part) { return [image] }
                if role == "user", provenance["ordinal"] as? Int == nil, part["type"] as? String == "text",
                   let raw = part["text"] as? String, isClaudeBookkeepingUserText(raw) { return [] }
                let text = content([part])
                return text.isEmpty ? [] : [.text(text)]
            }
        }
        let structured = blocks.contains { if case .text = $0 { return false }; return true }
        return structured ? TransferConversation.Block.canonicalImageOrder(blocks) : []
    }

    static func claude(_ archive: ArchivedTranscript) throws -> [TransferConversation.Message] {
        let rows = try claudeMainRows(archive)
        return claudeThread(rows, companions: archive.files, walk: claudeContext).messages.map(\.message)
    }

    static func claudeMainRows(_ archive: ArchivedTranscript) throws -> [[String: Any]] {
        guard let file = archive.files.first(where: { $0.path.lowercased().hasSuffix("/\(archive.agentSessionID.lowercased()).jsonl") }) else {
            throw SessionConversionError("The main Claude transcript is missing.")
        }
        return try records(file.data)
    }

    /// Chooses the rows of a thread that belong to the conversation and ranks
    /// them, given the leaf, the rows by id, their file positions and the
    /// thread's rows in file order.
    typealias ClaudeWalk = (String?, [String: [String: Any]], [String: Int], [(index: Int, id: String)]) -> [String: Double]

    /// One thread's rows as messages in conversation order, each with the
    /// file row it came from, and the rank the walk gave every row it kept.
    /// `claudeContext` keeps what the model has in context; a history walks
    /// further (`claudeHistoryContext`).
    static func claudeThread(
        _ rows: [[String: Any]],
        companions: [ArchivedTranscript.File],
        walk: ClaudeWalk
    ) -> (messages: [(row: Int, message: TransferConversation.Message)], ranks: [String: Double]) {
        let indexed = Dictionary(rows.compactMap { row -> (String, [String: Any])? in
            guard let id = row["uuid"] as? String else { return nil }; return (id, row)
        }, uniquingKeysWith: { _, new in new })
        let latestIndexes = Dictionary(rows.enumerated().compactMap { index, row in
            (row["uuid"] as? String).map { ($0, index) }
        }, uniquingKeysWith: { _, new in new })
        let hasParentPointers = rows.contains { $0.keys.contains("parentUuid") }
        let leaf = rows.last(where: {
            ["user", "assistant"].contains($0["type"] as? String ?? "")
                && $0["isSidechain"] as? Bool != true
                && $0["isMeta"] as? Bool != true
                && $0["isVirtual"] as? Bool != true
                && !($0["uuid"] as? String ?? "").isEmpty
        })?["uuid"] as? String
        let mainline = rows.enumerated().compactMap { index, row -> (index: Int, id: String)? in
            guard row["isSidechain"] as? Bool != true, let id = row["uuid"] as? String else { return nil }
            return (index, id)
        }
        var context = hasParentPointers ? walk(leaf, indexed, latestIndexes, mainline) : [:]
        if hasParentPointers {
            context.merge(claudeOffBranchResults(rows, branch: context, positions: latestIndexes)) { current, _ in current }
        }
        let decoded: [(order: Double, row: Int, message: TransferConversation.Message)] = rows.enumerated().compactMap { index, row in
            // Virtual rows are display-only copies of tool calls made inside a
            // REPL script; the model saw only the script's own call and result.
            guard row["isMeta"] as? Bool != true, row["isSidechain"] as? Bool != true, row["isVirtual"] as? Bool != true,
                  let role = row["type"] as? String, ["user", "assistant"].contains(role),
                  var message = row["message"] as? [String: Any] else { return nil }
            let provenance = row["kandoTransfer"] as? [String: Any] ?? [:]
            let transferred = provenance["ordinal"] as? Int != nil
            if !transferred, role == "user", let text = message["content"] as? String {
                if let command = claudeCommandText(text) {
                    guard !command.isEmpty else { return nil }
                    message["content"] = command
                } else if isClaudeBookkeepingUserText(text) {
                    return nil
                }
            }
            var rank = Double(index)
            if let id = row["uuid"] as? String {
                if hasParentPointers {
                    guard let position = context[id] else { return nil }
                    rank = position
                }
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
            var text = blocks.isEmpty ? content(rawContent) : TransferConversation.Block.readableText(blocks, separator: separator)
            let originalText = text
            let originalBlocks = blocks
            // A saved full output belongs to the result that points at it, not to
            // a later call whose input happens to name the file.
            for companion in companions where role == "user" && companion.path.contains("/tool-results/") {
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
            if !blocks.isEmpty { text = TransferConversation.Block.readableText(blocks, separator: separator) }
            return text.isEmpty ? nil : (provenance["ordinal"].flatMap { $0 as? Int }.map(Double.init) ?? rank, index,
                .init(role: role, text: text, date: date(row["timestamp"]), blocks: blocks))
        }
        return (decoded.sorted { $0.order < $1.order }.map { ($0.row, $0.message) }, context)
    }

    /// Walks the active branch back from its leaf, ranking each row by file
    /// position. A compaction boundary ends the branch, but Claude keeps the
    /// boundary's preserved segment in context directly after the summary
    /// (the anchor), so those earlier rows are ranked just after it. A session
    /// forked from a compacted one copies the segment after its anchor, where
    /// file position already orders it alongside the rows the walk reached.
    ///
    /// A parent missing from the file (a row Claude never wrote, such as the
    /// result of a `Poll` sent beside a REPL call) would end the branch and
    /// drop everything before it, though the model saw all of it; the walk
    /// continues from the main-thread row written just before the orphan.
    private static func claudeContext(
        from leaf: String?,
        indexed: [String: [String: Any]],
        positions: [String: Int],
        mainline: [(index: Int, id: String)]
    ) -> [String: Double] {
        var ranks: [String: Double] = [:]
        var next = leaf
        while let id = next, ranks[id] == nil {
            ranks[id] = Double(positions[id] ?? 0)
            let row = indexed[id]
            if row?["subtype"] as? String == "compact_boundary",
               let metadata = row?["compactMetadata"] as? [String: Any] {
                let segment = metadata["preservedSegment"] as? [String: Any] ?? [:]
                let messages = metadata["preservedMessages"] as? [String: Any] ?? [:]
                if let anchor = segment["anchorUuid"] as? String ?? messages["anchorUuid"] as? String,
                   let anchorRank = ranks[anchor] {
                    var preserved = messages["uuids"] as? [String] ?? []
                    if preserved.isEmpty, let head = segment["headUuid"] as? String, var cursor = segment["tailUuid"] as? String {
                        var seen: Set<String> = []
                        while seen.insert(cursor).inserted {
                            preserved.insert(cursor, at: 0)
                            guard cursor != head, let parent = indexed[cursor]?["parentUuid"] as? String else { break }
                            cursor = parent
                        }
                    }
                    let anchorPosition = positions[anchor] ?? 0
                    for (offset, uuid) in preserved.enumerated() where ranks[uuid] == nil {
                        if let position = positions[uuid], position > anchorPosition {
                            ranks[uuid] = Double(position)
                        } else {
                            ranks[uuid] = anchorRank + Double(offset + 1) / Double(preserved.count + 1)
                        }
                    }
                }
            }
            next = row?["parentUuid"] as? String
            if let parent = next, indexed[parent] == nil, let position = positions[id] {
                next = mainline.last { $0.index < position }?.id
            }
        }
        return ranks
    }

    /// REPL mode records a script call and the `Poll` sent with it as two
    /// assistant rows, the second parented to the first, but parents the
    /// script's result to the first while the branch continues from the
    /// `Poll` result. The model saw that result, so it rejoins the branch:
    /// ranked at its file position after its call, or just after a call in a
    /// compaction's preserved segment, whose ranks are not file positions.
    /// Only rows answering every call they name, each on the branch and
    /// unanswered there, rejoin; a rewound or edited branch's calls are off it.
    private static func claudeOffBranchResults(
        _ rows: [[String: Any]],
        branch: [String: Double],
        positions: [String: Int]
    ) -> [String: Double] {
        func current(_ index: Int, _ row: [String: Any]) -> (id: String, parts: [[String: Any]])? {
            guard row["isSidechain"] as? Bool != true, row["isMeta"] as? Bool != true, row["isVirtual"] as? Bool != true,
                  let id = row["uuid"] as? String, positions[id] == index,
                  let parts = (row["message"] as? [String: Any])?["content"] as? [[String: Any]] else { return nil }
            return (id, parts)
        }
        var calls: [String: (rank: Double, index: Int)] = [:]
        var answered: Set<String> = []
        for (index, row) in rows.enumerated() {
            guard let (id, parts) = current(index, row), let rank = branch[id] else { continue }
            for part in parts {
                if part["type"] as? String == "tool_use", let call = part["id"] as? String { calls[call] = (rank, index) }
                if part["type"] as? String == "tool_result", let call = part["tool_use_id"] as? String { answered.insert(call) }
            }
        }
        var ranks: [String: Double] = [:]
        for (index, row) in rows.enumerated() where row["type"] as? String == "user" {
            guard let (id, parts) = current(index, row), branch[id] == nil, !parts.isEmpty else { continue }
            let answers = parts.compactMap { $0["type"] as? String == "tool_result" ? $0["tool_use_id"] as? String : nil }
            guard answers.count == parts.count, Set(answers).isDisjoint(with: answered),
                  let call = answers.compactMap({ calls[$0] }).max(by: { $0.rank < $1.rank }),
                  answers.allSatisfy({ calls[$0] != nil }), index > call.index else { continue }
            let atFilePosition = call.rank == Double(call.index)
            ranks[id] = atFilePosition ? Double(index) : call.rank + Double(index - call.index) * 1e-9
            answered.formUnion(answers)
        }
        return ranks
    }

    /// Slash commands are recorded as markup. A command with arguments carries
    /// the person's request (`/review the parser`); one without is
    /// bookkeeping such as `/model` or `/compact`, returned empty. Nil when
    /// the text is not a command.
    private static func claudeCommandText(_ text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("<command-name>") || trimmed.hasPrefix("<command-message>"),
              let name = claudeTag("command-name", in: trimmed) else { return nil }
        let arguments = claudeTag("command-args", in: trimmed)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return arguments.isEmpty ? "" : name + " " + arguments
    }

    private static func claudeTag(_ tag: String, in text: String) -> String? {
        guard let open = text.range(of: "<\(tag)>"),
              let close = text.range(of: "</\(tag)>", range: open.upperBound..<text.endIndex) else { return nil }
        return String(text[open.upperBound..<close.lowerBound])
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
        try codexThread(try codexRollouts(archive), id: archive.agentSessionID).messages
    }

    /// Every rollout in the archive by thread id: the session's own, the
    /// threads it was forked from and the subagents it spawned.
    static func codexRollouts(_ archive: ArchivedTranscript) throws -> [String: [[String: Any]]] {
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
        return sessions
    }

    /// One thread's messages and where it compacted. A subagent forked with
    /// its parent's turns starts at `start`, the ordinal of its own first row.
    static func codexThread(
        _ sessions: [String: [[String: Any]]],
        id thread: String,
        from start: Int? = nil
    ) throws -> (messages: [TransferConversation.Message], compactions: [SessionHistory.Compaction]) {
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
        var compactions: [SessionHistory.Compaction] = []
        var emitted: Set<String> = []
        var rows = try expanded(thread)
        if let start { rows.removeAll { ($0["ordinal"] as? Int).map { $0 < start } ?? false } }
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
        func appendResult(_ block: TransferConversation.Block, id: String, date: Date, images: [TransferConversation.Block] = []) {
            let blocks = [block] + images
            let message = TransferConversation.Message(
                role: "user", text: TransferConversation.Block.readableText(blocks, separator: "\n\n"), date: date, blocks: blocks)
            if !emitted.contains("call:" + id), rawCalls.contains(id) || presentationCalls.contains(id) {
                pendingResults[id] = message
            } else {
                result.append(message)
            }
        }
        // Calls a code-mode script makes while its own call runs are shown to
        // the person, but the model sees only the script's call and output.
        var running: Set<String> = []
        for row in rows {
            guard let payload = row["payload"] as? [String: Any] else { continue }
            let stamp = date(row["timestamp"])
            if row["type"] as? String == "compacted" {
                // The rows before it stay in the rollout; only the model's context was replaced.
                let summary = (payload["message"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                compactions.append(.init(messageIndex: result.count, date: stamp, summary: summary))
                continue
            }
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
                    var parts = payload["content"] as? [[String: Any]]
                    if role == "user", kinds.contains(where: isSetup) {
                        guard let all = parts, all.count == kinds.count else {
                            if kinds.contains(where: { $0.hasPrefix("user.") }) {
                                throw SessionConversionError("The Codex message mixes setup and user content without matching item metadata.")
                            }
                            continue
                        }
                        parts = zip(all, kinds).filter { !isSetup($0.1) }.map(\.0)
                    }
                    // Codex wraps an attached image in <image …> markers of its own.
                    let images = imageBlocks(parts)
                    if !images.isEmpty {
                        parts = parts?.filter { part in
                            guard part["type"] as? String == "input_text", let text = part["text"] as? String else { return true }
                            return !(text == "</image>" || (text.hasPrefix("<image ") && text.hasSuffix(">") && !text.contains("\n")))
                        }
                    }
                    let prose = parts.map { textContent($0) } ?? content(payload["content"])
                    let text = ([prose].filter { !$0.isEmpty } + images.map(\.text)).joined(separator: "\n\n")
                    if role == "user", !kinds.contains("user.text") && (text.hasPrefix("# AGENTS.md instructions")
                        || text.hasPrefix("<environment_context>")
                        || text.hasPrefix("<permissions instructions>")
                        || text.hasPrefix("<turn_aborted>")) { continue }
                    let blocks: [TransferConversation.Block] = images.isEmpty ? [] : [prose].filter { !$0.isEmpty }.map { .text($0) } + images
                    if !text.isEmpty { result.append(.init(role: role, text: text, date: stamp, blocks: blocks)) }
                case "function_call", "custom_tool_call":
                    running.insert(id)
                    if emitted.insert("call:" + id).inserted {
                        let provenance = row["kando_transfer"] as? [String: Any] ?? [:]
                        let block = TransferConversation.Block.toolUse(
                            id: id, name: provenance["name"] as? String ?? payload["name"] as? String ?? "tool",
                            input: provenance["input"] as? String ?? json(payload["arguments"] ?? payload["input"]))
                        appendCall(block, id: id, date: stamp)
                    }
                case "function_call_output", "custom_tool_call_output":
                    running.remove(id)
                    if emitted.insert("result:" + id).inserted {
                        let provenance = row["kando_transfer"] as? [String: Any] ?? [:]
                        let failed = provenance["isError"] as? Bool ?? isCodexToolError(payload["output"], payload: payload)
                        let block = TransferConversation.Block.toolResult(id: id, text: textContent(payload["output"]), isError: failed)
                        appendResult(block, id: id, date: stamp, images: imageBlocks(payload["output"]))
                    }
                case "web_search_call":
                    result.append(.init(role: "assistant", text: "[Historical web search]\n\(json(payload["action"]))", date: stamp))
                default: break
                }
            } else if row["type"] as? String == "event_msg", payload["type"] as? String == "item_completed",
                      let item = payload["item"] as? [String: Any], let id = item["id"] as? String {
                if !rawCalls.contains(id), !running.isEmpty { continue }
                let name: String, input: String, output: String
                var images: [TransferConversation.Block] = []
                let resultObject = item["result"] as? [String: Any]
                let failed = isCodexToolError(resultObject ?? item["result"], payload: item)
                switch item["type"] as? String {
                case "McpToolCall":
                    name = "\(item["server"] as? String ?? "").\(item["tool"] as? String ?? "")"
                    input = json(item["arguments"])
                    output = textContent(resultObject?["content"] ?? item["result"])
                    images = imageBlocks(resultObject?["content"])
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
                    appendResult(block, id: id, date: stamp, images: images)
                }
            }
        }
        return (result, compactions)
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
        }.flatMap { row -> [TransferConversation.Message] in
            guard let info = row["info"] as? [String: Any], let role = info["role"] as? String,
                  ["user", "assistant"].contains(role), let parts = row["parts"] as? [[String: Any]] else { return [] }
            if let revertID, let id = info["id"] as? String, compareOpenCodeIDs(id, revertID) != .orderedAscending { return [] }
            let milliseconds = ((info["time"] as? [String: Any])?["created"] as? Double) ?? 0
            let created = Date(timeIntervalSince1970: milliseconds / 1000)
            func stamp(_ value: Any?) -> Date? { (value as? Double).map { Date(timeIntervalSince1970: $0 / 1000) } }
            func text(_ part: [String: Any]) -> String? {
                switch part["type"] as? String {
                case "text": return part["ignored"] as? Bool == true || part["synthetic"] as? Bool == true ? nil : part["text"] as? String
                case "file": return "[Attachment omitted: \(part["filename"] as? String ?? "file")]"
                default: return nil
                }
            }
            guard role == "assistant", parts.contains(where: { $0["type"] as? String == "tool" }) else {
                let images = parts.compactMap(imageBlock)
                guard !images.isEmpty else {
                    let joined = parts.compactMap(text).joined(separator: "\n\n")
                    return joined.isEmpty ? [] : [.init(role: role, text: joined, date: created)]
                }
                let prose = parts.filter { imageBlock($0) == nil }.compactMap(text).filter { !$0.isEmpty }
                let blocks = prose.map(TransferConversation.Block.text) + images
                return [.init(role: role, text: TransferConversation.Block.readableText(blocks, separator: "\n\n"), date: created, blocks: blocks)]
            }
            // A step's calls come first and its outputs follow it, each with
            // its own time, as the model saw them.
            var messages: [TransferConversation.Message] = [], outputs: [TransferConversation.Message] = []
            for part in parts {
                switch part["type"] as? String {
                case "tool":
                    let state = part["state"] as? [String: Any] ?? [:]
                    let time = state["time"] as? [String: Any] ?? [:]
                    let provenance = (state["metadata"] as? [String: Any])?["kandoTransfer"] as? [String: Any] ?? [:]
                    let id = part["callID"] as? String ?? part["id"] as? String ?? ""
                    let call = TransferConversation.Block.toolUse(
                        id: id, name: provenance["name"] as? String ?? part["tool"] as? String ?? "tool",
                        input: provenance["input"] as? String ?? json(state["input"]))
                    messages.append(.init(role: "assistant", text: call.text, date: stamp(time["start"]) ?? created, blocks: [call]))
                    let status = state["status"] as? String
                    guard status == "completed" || status == "error" else { continue }
                    let result = TransferConversation.Block.toolResult(
                        id: id, text: status == "error" ? json(state["error"]) : content(state["output"]), isError: status == "error")
                    let blocks = [result] + imageBlocks(state["attachments"])
                    outputs.append(.init(role: "user", text: TransferConversation.Block.readableText(blocks, separator: "\n\n"),
                                         date: stamp(time["end"]) ?? created, blocks: blocks))
                case "step-start", "step-finish":
                    messages += completionOrder(outputs)
                    outputs.removeAll()
                default:
                    guard let value = text(part), !value.isEmpty else { continue }
                    let time = part["time"] as? [String: Any] ?? [:]
                    messages.append(.init(role: "assistant", text: value, date: stamp(time["start"] ?? time["created"]) ?? created))
                }
            }
            return messages + completionOrder(outputs)
        }
    }

    /// Parallel calls return in their own order; a stable sort keeps ties as called.
    private static func completionOrder(_ outputs: [TransferConversation.Message]) -> [TransferConversation.Message] {
        outputs.enumerated().sorted { ($0.element.date, $0.offset) < ($1.element.date, $1.offset) }.map(\.element)
    }

    /// OpenCode v2 keeps a tool's output inside the assistant step that called
    /// it. Completed pairs become native tool parts; consecutive calling
    /// messages share one step, as parallel calls do natively. Original names
    /// and inputs that the provider schema forced to change stay in metadata.
    private static func openCodeV2Messages(
        _ items: [TransferConversation.Message], model: [String: Any], tokens: [String: Any], now milliseconds: Int64
    ) -> [[String: Any]] {
        let native = toolSteps(items)
        let results = toolResults(items, in: native)
        func ms(_ date: Date) -> Int64 { Int64((date.timeIntervalSince1970 * 1000).rounded()) }
        var rows: [[String: Any]] = []
        func nextID() -> String {
            openCodeID("msg", milliseconds: milliseconds - Int64(items.count) - 1000 + Int64(rows.count))
        }
        func file(_ image: TransferConversation.Block) -> [String: Any]? {
            guard case .image(let mediaType, let data) = image else { return nil }
            let name = "image-\(rows.count).\(mediaType.split(separator: "/").last ?? "png")"
            return ["data": data, "mime": mediaType, "name": name]
        }
        func user(_ text: String, _ date: Date, images: [TransferConversation.Block] = []) {
            let files = images.compactMap(file).map { $0.merging(["source": ["type": "inline"]]) { _, new in new } }
            rows.append(["id": nextID(), "type": "user", "time": ["created": ms(date)], "text": text, "files": files])
        }
        // A result's images travel inside its tool part.
        var resultImages: [String: [TransferConversation.Block]] = [:]
        for index in native.sorted() where items[index].role == "user" {
            var owner: String?
            for block in items[index].blocks {
                switch block {
                case .toolResult(let id, _, _): owner = id
                case .image: if let owner { resultImages[owner, default: []].append(block) }
                case .text, .toolUse: owner = nil
                }
            }
        }
        var step: (content: [[String: Any]], created: Date, completed: Date)?
        func flush() {
            guard let current = step else { return }
            step = nil
            let calls = current.content.contains { $0["type"] as? String == "tool" }
            rows.append(["id": nextID(), "type": "assistant", "time": ["created": ms(current.created), "completed": ms(current.completed)],
                         "agent": "build", "model": model, "content": current.content,
                         "finish": calls ? "tool-calls" : "stop", "cost": 0, "tokens": tokens])
        }
        for (index, item) in items.enumerated() {
            guard native.contains(index) else {
                flush()
                let images = item.blocks.filter(\.isImage)
                if item.role == "user", !images.isEmpty {
                    user(item.blocks.filter { !$0.isImage }.map(\.text).joined(separator: "\n\n"), item.date, images: images)
                } else if item.role == "user" { user(item.text, item.date) }
                else { step = ([["type": "text", "text": item.text]], item.date, item.date); flush() }
                continue
            }
            if item.role == "user" {
                let texts = item.blocks.compactMap { block -> String? in if case .text(let text) = block { return text }; return nil }
                var owned = false
                let images = item.blocks.filter { block in
                    switch block {
                    case .toolResult: owned = true; return false
                    case .image: return !owned
                    case .text, .toolUse: owned = false; return false
                    }
                }
                // A result ends the step: whatever the model did next, it did
                // after seeing it.
                flush()
                if !texts.isEmpty || !images.isEmpty { user(texts.joined(separator: "\n\n"), item.date, images: images) }
                continue
            }
            var current = step ?? ([], item.date, item.date)
            for block in item.blocks {
                switch block {
                case .text(let text):
                    current.content.append(["type": "text", "text": text])
                case .toolUse(let id, let name, let input):
                    guard let result = results[id] else { continue }
                    let object = toolInput(input)
                    var provenance: [String: Any] = [:]
                    if json(object) != input { provenance["input"] = input }
                    if toolName(name) != name { provenance["name"] = name }
                    let metadata: [String: Any] = provenance.isEmpty ? [:] : ["kandoTransfer": provenance]
                    let status = result.isError ? "error" : "completed"
                    var state: [String: Any] = ["status": status, "input": object, "metadata": metadata]
                    if result.isError { state["error"] = ["type": "tool.execution", "message": result.text] }
                    else {
                        let files = (resultImages[id] ?? []).compactMap { image -> [String: Any]? in
                            guard case .image(let mediaType, let data) = image, var part = file(image) else { return nil }
                            part["data"] = nil
                            return part.merging(["type": "file", "uri": dataURL(mediaType, data)]) { _, new in new }
                        }
                        state["content"] = [["type": "text", "text": result.text]] + files
                    }
                    current.content.append(["type": "tool", "id": id, "name": toolName(name), "executed": false, "state": state,
                                            "time": ["created": ms(item.date), "ran": ms(item.date), "completed": ms(result.date)]])
                    current.completed = max(current.completed, result.date)
                case .toolResult, .image: continue
                }
            }
            step = current
        }
        flush()
        return rows
    }

    /// The completed tool history a step-based harness (Antigravity, Junie,
    /// OpenCode v2) can write in place. Those keep a call's output with the
    /// step that made it, so a tool group interrupted by other messages, such
    /// as a call that never returned, stays labelled text.
    static func toolSteps(_ messages: [TransferConversation.Message]) -> Set<Int> {
        var native = Set(completedToolHistory(messages).filter(\.nativeTools).map(\.ordinal))
        var parent: [Int: Int] = [:]
        func root(_ index: Int) -> Int {
            var current = index
            while let next = parent[current], next != current { current = next }
            return current
        }
        var owners: [String: Int] = [:]
        for index in native.sorted() {
            parent[index] = index
            for block in messages[index].blocks {
                let id: String
                switch block {
                case .toolUse(let call, _, _): id = call
                case .toolResult(let call, _, _): id = call
                case .text, .image: continue
                }
                if let owner = owners[id] { parent[root(index)] = root(owner) } else { owners[id] = index }
            }
        }
        var changed = true
        while changed {
            changed = false
            let groups = Dictionary(grouping: native, by: root)
            for members in groups.values {
                guard let low = members.min(), let high = members.max(),
                      (low...high).contains(where: { !native.contains($0) }) else { continue }
                native.subtract(members)
                changed = true
            }
        }
        return native
    }

    /// Each completed result in the order the conversation received it.
    static func toolResults(
        _ messages: [TransferConversation.Message], in native: Set<Int>
    ) -> [String: (text: String, isError: Bool, date: Date, order: Int)] {
        var results: [String: (text: String, isError: Bool, date: Date, order: Int)] = [:]
        for index in native.sorted() {
            for case .toolResult(let id, let text, let isError) in messages[index].blocks {
                results[id] = (text, isError, messages[index].date, results.count)
            }
        }
        return results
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
                case .text, .image: break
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

    /// Writes completed tool history as each destination's native tool calls.
    /// Where a destination cannot hold some history exactly as it was, the
    /// whole conversation is written with tools labelled as text instead, so
    /// a conversion never fails the readable-history check it passed before.
    public static func encode(
        _ conversation: TransferConversation, for agent: HarnessAgent, sessionID: String,
        directory: String, title: String, model: String? = nil, now: Date = Date(),
        openCodeFormat: String = HarnessTranscriptFormat.openCodeExportV1
    ) throws -> ArchivedTranscript {
        func write(_ conversation: TransferConversation) throws -> ArchivedTranscript {
            try encodeNatively(
                conversation, for: agent, sessionID: sessionID, directory: directory, title: title,
                model: model, now: now, openCodeFormat: openCodeFormat
            )
        }
        let portable = TransferConversation(messages: conversation.messages.map {
            .init(role: $0.role, text: $0.text, date: $0.date, blocks: $0.blocks.map(\.withPortableID))
        })
        let withImages = holdsImages(agent, openCodeFormat: openCodeFormat)
            ? portable.keepingPortableImages()
            : TransferConversation(messages: portable.messages.map { $0.foldingImages() })
        let native = try write(withImages)
        guard conversation.messages.contains(where: { !$0.blocks.isEmpty }) else { return native }
        func holds(_ written: ArchivedTranscript, _ intended: TransferConversation) -> Bool {
            guard let decoded = try? decode(written, requireReadableConversation: false) else { return false }
            return matchesReadableHistory(decoded, conversation) && decoded.images == intended.images
        }
        if holds(native, withImages) { return native }
        // Images the destination could not hold exactly become placeholders
        // before tool history gives up its native form.
        var attempt = withImages
        var written = native
        if !withImages.images.isEmpty {
            attempt = TransferConversation(messages: portable.messages.map { $0.foldingImages() })
            written = try write(attempt)
            if holds(written, attempt) { return written }
        }
        // A step-based destination keeps each output with its call, so results
        // that arrived out of call order come back reordered. Only the tool
        // group where history first changes becomes labelled text, one group at
        // a time, so the rest keeps its native form.
        while attempt.messages.contains(where: { $0.blocks.contains(where: \.isTool) }) {
            attempt = labellingToolGroup(at: readableDifference(written, conversation), in: attempt)
            written = try write(attempt)
            if holds(written, attempt) { return written }
        }
        return try write(TransferConversation(messages: conversation.messages.map {
            .init(role: $0.role, text: $0.text, date: $0.date)
        }))
    }

    /// Where a written transcript's readable history first departs from the
    /// conversation, or the start when it cannot be read back.
    private static func readableDifference(_ written: ArchivedTranscript, _ conversation: TransferConversation) -> Int {
        guard let decoded = try? decode(written, requireReadableConversation: false) else { return 0 }
        return firstReadableDifference(decoded, conversation) ?? conversation.messages.count
    }

    /// Writes as labelled text every message of the tool group that spans
    /// `index`, or of the last group before it. A group is the messages joined
    /// by shared call ids, with every message between its first and last.
    private static func labellingToolGroup(at index: Int, in conversation: TransferConversation) -> TransferConversation {
        let messages = conversation.messages
        var spans: [String: ClosedRange<Int>] = [:]
        for (position, message) in messages.enumerated() {
            for block in message.blocks {
                switch block {
                case .toolUse(let id, _, _), .toolResult(let id, _, _):
                    spans[id] = spans[id].map { min($0.lowerBound, position)...max($0.upperBound, position) } ?? position...position
                case .text, .image: break
                }
            }
        }
        var group = spans.values.filter { $0.contains(index) }.reduce(nil as ClosedRange<Int>?) { merged, span in
            merged.map { min($0.lowerBound, span.lowerBound)...max($0.upperBound, span.upperBound) } ?? span
        }
        if group == nil, let last = spans.values.filter({ $0.upperBound < index }).max(by: { $0.upperBound < $1.upperBound }) {
            group = last
        }
        guard var range = group else {
            return TransferConversation(messages: messages.map { .init(role: $0.role, text: $0.text, date: $0.date) })
        }
        // Calls that overlap the group belong to it too.
        var grew = true
        while grew {
            grew = false
            for span in spans.values where span.overlaps(range) && !(range.contains(span.lowerBound) && range.contains(span.upperBound)) {
                range = min(range.lowerBound, span.lowerBound)...max(range.upperBound, span.upperBound)
                grew = true
            }
        }
        return TransferConversation(messages: messages.enumerated().map { position, message in
            guard range.contains(position), message.blocks.contains(where: \.isTool) else { return message }
            return .init(role: message.role, text: message.text, date: message.date)
        })
    }

    /// Destinations whose transcripts carry images to the model. OpenCode's
    /// v1 export keeps labelled tool text, so its images stay placeholders too.
    static func holdsImages(_ agent: HarnessAgent, openCodeFormat: String) -> Bool {
        switch agent {
        case .claudeCode, .codex, .kiro, .agentHarness: return true
        case .openCode: return openCodeFormat == HarnessTranscriptFormat.openCodeExportV2
        case .junie, .antigravity: return false
        }
    }

    private static func encodeNatively(
        _ conversation: TransferConversation, for agent: HarnessAgent, sessionID: String,
        directory: String, title: String, model: String?, now: Date, openCodeFormat: String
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
        case .agentHarness:
            return try AgentHarnessTranscriptCodec.encode(
                conversation, id: sessionID, directory: directory, title: title, model: model, now: now
            )
        case .claudeCode:
            var parent: String?
            let rows: [[String: Any]] = completedToolHistory(conversation.messages).map { ordinal, nativeTools in
                let item = conversation.messages[ordinal]
                let id = UUID().uuidString.lowercased()
                var provenance: [String: Any] = ["ordinal": ordinal]
                var inputs: [String: String] = [:], names: [String: String] = [:]
                // A result's images go inside it; the message's own follow it.
                var blocks: [[String: Any]] = []
                var resultIndex: Int?
                for block in nativeTools || item.blocks.contains(where: \.isImage) ? item.blocks : [.text(item.text)] {
                    switch block {
                    case .image(let mediaType, let data):
                        let image: [String: Any] = ["type": "image",
                            "source": ["type": "base64", "media_type": mediaType, "data": data]]
                        if let index = resultIndex {
                            var content = blocks[index]["content"] as? [[String: Any]] ?? []
                            if content.isEmpty, let text = blocks[index]["content"] as? String, !text.isEmpty {
                                content = [["type": "text", "text": text]]
                            }
                            blocks[index]["content"] = content + [image]
                        } else {
                            blocks.append(image)
                        }
                        continue
                    case .text(let text): blocks.append(["type": "text", "text": text])
                    case .toolUse(let id, let name, let input):
                        guard nativeTools else { blocks.append(["type": "text", "text": block.text]); break }
                        inputs[id] = input; names[id] = name
                        blocks.append(["type": "tool_use", "id": id, "name": toolName(name), "input": toolInput(input)])
                    case .toolResult(let id, let text, let isError):
                        guard nativeTools else { blocks.append(["type": "text", "text": block.text]); break }
                        blocks.append(["type": "tool_result", "tool_use_id": id, "content": text, "is_error": isError])
                        resultIndex = blocks.count - 1
                        continue
                    }
                    resultIndex = nil
                }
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
                   item.text == TransferConversation.Block.readableText(item.blocks, separator: "\n") {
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
            func message(_ role: String, _ text: String, _ date: Date, images: [TransferConversation.Block] = []) {
                var content: [[String: Any]] = text.isEmpty && !images.isEmpty ? []
                    : [["type": role == "user" ? "input_text" : "output_text", "text": text]]
                var kinds = content.map { _ in "user.text" }
                for case .image(let mediaType, let data) in images where role == "user" {
                    content.append(["type": "input_image", "image_url": dataURL(mediaType, data), "detail": "high"])
                    kinds.append("user.image")
                }
                var payload: [String: Any] = ["type": "message", "role": role, "content": content]
                if role == "user" {
                    payload["internal_chat_message_metadata_passthrough"] = ["content_item_kinds": kinds]
                }
                rows.append(["timestamp": stamp(date), "type": "response_item", "payload": payload])
                let event: [String: Any] = role == "user"
                    ? ["type": "user_message", "message": text, "images": [], "local_images": [],
                       "audio": [], "local_audio": [], "text_elements": []]
                    : ["type": "agent_message", "message": text, "phase": NSNull(), "memory_citation": NSNull()]
                rows.append(["timestamp": stamp(date), "type": "event_msg", "payload": event])
            }
            // Completed tool pairs become native calls and outputs, so the model
            // sees its own earlier tool use rather than labelled user text.
            // Codex requires a JSON arguments string and a plain tool name; the
            // originals ride along as provenance only when they had to change.
            let native = Set(completedToolHistory(conversation.messages).filter(\.nativeTools).map(\.ordinal))
            for (index, item) in conversation.messages.enumerated() {
                guard native.contains(index) else {
                    let images = item.blocks.filter(\.isImage)
                    let prose = images.isEmpty ? item.text
                        : item.blocks.filter { !$0.isImage }.map(\.text).joined(separator: "\n\n")
                    message(item.role, prose, item.date, images: images)
                    continue
                }
                var resultRow: Int?
                for block in item.blocks {
                    var provenance: [String: Any] = [:]
                    let payload: [String: Any]
                    switch block {
                    case .image(let mediaType, let data):
                        let image: [String: Any] = ["type": "input_image", "image_url": dataURL(mediaType, data), "detail": "high"]
                        if let row = resultRow, var output = rows[row]["payload"] as? [String: Any] {
                            var items = output["output"] as? [[String: Any]] ?? []
                            if items.isEmpty, let text = output["output"] as? String, !text.isEmpty {
                                items = [["type": "input_text", "text": text]]
                            }
                            output["output"] = items + [image]
                            rows[row]["payload"] = output
                        } else {
                            message(item.role, "", item.date, images: [block])
                        }
                        continue
                    case .text(let text):
                        message(item.role, text, item.date)
                        resultRow = nil
                        continue
                    case .toolUse(let id, let name, let input):
                        let arguments = codexArguments(input)
                        if arguments != input { provenance["input"] = input }
                        if toolName(name) != name { provenance["name"] = name }
                        payload = ["type": "function_call", "name": toolName(name), "arguments": arguments, "call_id": id]
                    case .toolResult(let id, let text, let isError):
                        payload = ["type": "function_call_output", "call_id": id, "output": text]
                        if isError != isCodexToolError(text, payload: payload) { provenance["isError"] = isError }
                    }
                    var row: [String: Any] = ["timestamp": stamp(item.date), "type": "response_item", "payload": payload]
                    if !provenance.isEmpty { row["kando_transfer"] = provenance }
                    rows.append(row)
                    if case .toolResult = block { resultRow = rows.count - 1 } else { resultRow = nil }
                }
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
                let messages = openCodeV2Messages(conversation.messages, model: nativeModel, tokens: tokens, now: milliseconds)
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
