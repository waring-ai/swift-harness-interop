import Foundation

extension SessionConversion {
    /// Everything the archived session recorded: the main thread with the
    /// turns compaction dropped from context, a marker for each compaction,
    /// and each subagent's transcript.
    ///
    /// Use it to show, search or index a session. `decode` stays the
    /// conversation a transfer or resume carries; this never feeds one.
    /// OpenCode and Kiro archives hold neither compaction markers nor
    /// subagent transcripts, so their history is the decoded conversation.
    public static func history(_ archive: ArchivedTranscript) throws -> SessionHistory {
        switch archive.format {
        case SessionTransferDocument.format:
            return try history(SessionTransferDocument(archive: archive).native)
        case HarnessTranscriptFormat.claudeSessionV1:
            return try claudeHistory(archive)
        case HarnessTranscriptFormat.codexRolloutV1:
            return try codexHistory(archive)
        case HarnessTranscriptFormat.antigravitySessionV1:
            return try AntigravityTranscriptCodec.history(archive)
        case HarnessTranscriptFormat.junieSessionV1:
            return try JunieTranscriptCodec.history(archive)
        case HarnessTranscriptFormat.agentHarnessSessionV1:
            return try AgentHarnessTranscriptCodec.history(archive)
        default:
            return SessionHistory(messages: try decode(archive, requireReadableConversation: false).messages)
        }
    }

    /// Where among a parent's messages a subagent started: after the message
    /// holding the call that started it, or failing that after everything
    /// said by the time it began.
    static func startIndex(in messages: [TransferConversation.Message], call: String?, date: Date?) -> Int? {
        let holdsCall: (TransferConversation.Message) -> Bool = { message in
            message.blocks.contains { block in
                if case .toolUse(let id, _, _) = block { return id == call }
                return false
            }
        }
        if call != nil, let index = messages.firstIndex(where: holdsCall) { return index + 1 }
        guard let date else { return nil }
        return messages.firstIndex { $0.date > date } ?? messages.count
    }

    static func inStartOrder(_ subagents: [(started: Date?, agent: SessionHistory.Subagent)]) -> [SessionHistory.Subagent] {
        subagents.sorted { lhs, rhs in
            let left = (lhs.agent.messageIndex ?? Int.max, lhs.started ?? .distantFuture, lhs.agent.id)
            let right = (rhs.agent.messageIndex ?? Int.max, rhs.started ?? .distantFuture, rhs.agent.id)
            return left < right
        }.map(\.agent)
    }

    // MARK: - Claude

    private struct ClaudeAgent {
        var id: String
        var meta: [String: Any] = [:]
        var history = SessionHistory(messages: [])
        /// The tool calls it made, any of which may have started another agent.
        var calls: Set<String> = []
        var started: Date?
    }

    static func claudeHistory(_ archive: ArchivedTranscript) throws -> SessionHistory {
        let companions = archive.files.filter { $0.path.contains("/tool-results/") }
        let rows = try claudeMainRows(archive)
        var history = claudeHistory(rows, companions: companions)
        let agents = claudeAgents(archive, companions: companions)
        guard !agents.isEmpty else { return history }

        // An agent belongs to the agent its meta names, else to whichever
        // thread made the call that started it, else to the main thread.
        let mainCalls = claudeCalls(rows)
        var children: [String?: [String]] = [:]
        for agent in agents.values.sorted(by: { $0.id < $1.id }) {
            let call = agent.meta["toolUseId"] as? String
            var parent = (agent.meta["parentAgentId"] as? String).flatMap { $0 != agent.id && agents[$0] != nil ? $0 : nil }
            if parent == nil, let call, !mainCalls.contains(call) {
                parent = agents.values.filter { $0.id != agent.id && $0.calls.contains(call) }.map(\.id).min()
            }
            children[parent, default: []].append(agent.id)
        }
        var placed: Set<String> = []
        func subagents(of parent: String?, among messages: [TransferConversation.Message]) -> [SessionHistory.Subagent] {
            inStartOrder((children[parent] ?? []).filter { placed.insert($0).inserted }.compactMap { id in
                guard var agent = agents[id] else { return nil }
                agent.history.subagents = subagents(of: id, among: agent.history.messages)
                let call = agent.meta["toolUseId"] as? String
                return (agent.started, SessionHistory.Subagent(
                    id: id,
                    toolCallID: call,
                    messageIndex: startIndex(in: messages, call: call, date: agent.started),
                    kind: agent.meta["agentType"] as? String,
                    title: agent.meta["description"] as? String,
                    history: agent.history
                ))
            })
        }
        history.subagents = subagents(of: nil, among: history.messages)
        // Agents that name each other as parents hang from nothing; keep
        // their transcripts at the top rather than lose them.
        for id in agents.keys.sorted() where !placed.contains(id) {
            children[nil] = [id]
            history.subagents += subagents(of: nil, among: history.messages)
        }
        return history
    }

    /// One thread in full. A summary row stands in for the turns before its
    /// boundary, so it leaves the messages and becomes the marker's summary.
    private static func claudeHistory(_ rows: [[String: Any]], companions: [ArchivedTranscript.File]) -> SessionHistory {
        let thread = claudeThread(rows, companions: companions, walk: claudeHistoryContext)
        let hasParentPointers = rows.contains { $0.keys.contains("parentUuid") }
        let boundaries = rows.indices.filter { index in
            let row = rows[index]
            guard row["subtype"] as? String == "compact_boundary", row["isSidechain"] as? Bool != true else { return false }
            guard hasParentPointers, let id = row["uuid"] as? String else { return true }
            return thread.ranks[id] != nil
        }
        guard !boundaries.isEmpty else { return SessionHistory(messages: thread.messages.map(\.message)) }

        let positions = Dictionary(rows.enumerated().compactMap { index, row in
            (row["uuid"] as? String).map { ($0, index) }
        }, uniquingKeysWith: { _, new in new })
        var summaries: [Int: Int] = [:]
        for (item, entry) in thread.messages.enumerated() where entry.message.role == "user" {
            let row = rows[entry.row]
            // Rows such as attachments can sit between a summary and its boundary.
            var parent = (row["parentUuid"] as? String).flatMap { positions[$0] }
            var hops = row["isCompactSummary"] as? Bool == true ? 8 : 1
            while let position = parent, hops > 0 {
                if boundaries.contains(position) {
                    if summaries[position] == nil { summaries[position] = item }
                    break
                }
                parent = (rows[position]["parentUuid"] as? String).flatMap { positions[$0] }
                hops -= 1
            }
        }
        let dropped = Set(summaries.values)
        let kept = thread.messages.enumerated().filter { !dropped.contains($0.offset) }.map(\.element)
        let compactions = boundaries.map { boundary in
            SessionHistory.Compaction(
                messageIndex: kept.firstIndex { $0.row > boundary } ?? kept.count,
                date: (rows[boundary]["timestamp"] as? String).flatMap(HarnessDate.parse),
                summary: summaries[boundary].map { thread.messages[$0].message.text }
            )
        }
        return SessionHistory(messages: kept.map(\.message), compactions: compactions)
    }

    /// The walk a history takes. Unlike `claudeContext`, a compaction
    /// boundary does not end it: the boundary's `logicalParentUuid` names the
    /// row the conversation had reached, so the walk goes on through the
    /// turns the compaction dropped, and still leaves abandoned branches
    /// out. Every row keeps its file position, so a preserved segment is
    /// ranked where it was said, once, and not again after the summary.
    private static func claudeHistoryContext(
        from leaf: String?,
        indexed: [String: [String: Any]],
        positions: [String: Int],
        mainline: [(index: Int, id: String)]
    ) -> [String: Double] {
        var ranks: [String: Double] = [:]
        var preserved: [String] = []
        var next = leaf
        while let id = next, ranks[id] == nil {
            ranks[id] = Double(positions[id] ?? 0)
            let row = indexed[id]
            next = row?["parentUuid"] as? String
            if row?["subtype"] as? String == "compact_boundary" {
                preserved += claudePreservedRows(row?["compactMetadata"] as? [String: Any] ?? [:], indexed: indexed)
                // Older boundaries name no logical parent; the row written before one is the turn it followed.
                if next == nil {
                    next = row?["logicalParentUuid"] as? String
                        ?? positions[id].flatMap { position in mainline.last { $0.index < position }?.id }
                }
            }
            if let parent = next, indexed[parent] == nil, let position = positions[id] {
                next = mainline.last { $0.index < position }?.id
            }
        }
        // A session forked from a compacted one copies the preserved segment
        // after the boundary, where no parent link leads back to it.
        for id in preserved where ranks[id] == nil {
            if let position = positions[id] { ranks[id] = Double(position) }
        }
        return ranks
    }

    private static func claudePreservedRows(_ metadata: [String: Any], indexed: [String: [String: Any]]) -> [String] {
        let listed = (metadata["preservedMessages"] as? [String: Any])?["uuids"] as? [String] ?? []
        let segment = metadata["preservedSegment"] as? [String: Any] ?? [:]
        guard listed.isEmpty, let head = segment["headUuid"] as? String, var cursor = segment["tailUuid"] as? String else {
            return listed
        }
        var rows: [String] = []
        var seen: Set<String> = []
        while seen.insert(cursor).inserted {
            rows.insert(cursor, at: 0)
            guard cursor != head, let parent = indexed[cursor]?["parentUuid"] as? String else { break }
            cursor = parent
        }
        return rows
    }

    /// Each agent's own thread, from `<session>/subagents/agent-<id>.jsonl` and
    /// its `.meta.json`. Either file alone still names an agent: one without
    /// a meta has no call to hang from, one without a transcript has no turns.
    private static func claudeAgents(_ archive: ArchivedTranscript, companions: [ArchivedTranscript.File]) -> [String: ClaudeAgent] {
        let folder = "/" + archive.agentSessionID.lowercased() + "/subagents/"
        var agents: [String: ClaudeAgent] = [:]
        for file in archive.files where file.path.lowercased().contains(folder) {
            let name = file.path.split(separator: "/").last.map(String.init) ?? ""
            guard name.hasPrefix("agent-") else { continue }
            if name.hasSuffix(".meta.json") {
                let id = String(name.dropFirst(6).dropLast(10))
                let meta = (try? JSONSerialization.jsonObject(with: file.data)) as? [String: Any] ?? [:]
                agents[id, default: ClaudeAgent(id: id)].meta = meta
            } else if name.hasSuffix(".jsonl") {
                let id = String(name.dropFirst(6).dropLast(6))
                // Every row of an agent's file is a sidechain row; here it is the thread.
                let rows = file.data.split(separator: 10).compactMap { line -> [String: Any]? in
                    guard var row = (try? JSONSerialization.jsonObject(with: Data(line))) as? [String: Any] else { return nil }
                    row["isSidechain"] = false
                    return row
                }
                // Matching every saved output against every agent's rows is quadratic
                // in a session with hundreds of each; an agent's rows name the few it has.
                let names = claudeSavedOutputNames(in: file.data)
                let saved = names.isEmpty ? [] : companions.filter { names.contains($0.path.split(separator: "/").last.map(String.init) ?? "") }
                var agent = agents[id] ?? ClaudeAgent(id: id)
                agent.history = claudeHistory(rows, companions: saved)
                agent.calls = claudeCalls(rows)
                agent.started = rows.lazy.compactMap { ($0["timestamp"] as? String).flatMap(HarnessDate.parse) }.first
                agents[id] = agent
            }
        }
        return agents
    }

    /// The file names of the saved tool outputs a transcript points at.
    private static func claudeSavedOutputNames(in data: Data) -> Set<String> {
        let marker = Data("/tool-results/".utf8)
        // A path ends at a quote, an escape, a space, a line break or a closing bracket.
        let ends: Set<UInt8> = [0x22, 0x27, 0x5C, 0x20, 0x0A, 0x0D, 0x29, 0x5D, 0x3C]
        var names: Set<String> = []
        var cursor = data.startIndex
        while let found = data.range(of: marker, in: cursor..<data.endIndex) {
            let end = data[found.upperBound...].firstIndex { ends.contains($0) } ?? data.endIndex
            names.insert(String(decoding: data[found.upperBound..<end], as: UTF8.self))
            cursor = end
        }
        return names
    }

    private static func claudeCalls(_ rows: [[String: Any]]) -> Set<String> {
        var calls: Set<String> = []
        for row in rows where row["type"] as? String == "assistant" {
            for part in (row["message"] as? [String: Any])?["content"] as? [[String: Any]] ?? [] {
                if part["type"] as? String == "tool_use", let id = part["id"] as? String { calls.insert(id) }
            }
        }
        return calls
    }

    // MARK: - Codex

    static func codexHistory(_ archive: ArchivedTranscript) throws -> SessionHistory {
        try codexHistory(try codexRollouts(archive), id: archive.agentSessionID, from: nil, above: [])
    }

    /// A subagent is a rollout of its own whose first row names its parent
    /// thread. Its `agent_path` is the `task_name` the parent's `spawn_agent`
    /// call returned, which is the only link to that call.
    private static func codexHistory(
        _ sessions: [String: [[String: Any]]],
        id: String,
        from start: Int?,
        above: Set<String>
    ) throws -> SessionHistory {
        let thread = try codexThread(sessions, id: id, from: start)
        var history = SessionHistory(messages: thread.messages, compactions: thread.compactions)
        func meta(_ thread: String) -> [String: Any] { sessions[thread]?.first?["payload"] as? [String: Any] ?? [:] }

        var spawned: Set<String> = []
        var calls: [String: String] = [:]
        for block in thread.messages.flatMap(\.blocks) {
            if case .toolUse(let call, "spawn_agent", _) = block { spawned.insert(call) }
            if case .toolResult(let call, let text, _) = block, spawned.contains(call),
               let path = toolInput(text)["task_name"] as? String { calls[path] = call }
        }
        // A fork repeats its ancestors' turns, and with them the agents those turns started.
        var ancestors: Set<String> = []
        var cursor = id
        while let base = (meta(cursor)["history_base"] as? [String: Any])?["thread_id"] as? String,
              ancestors.insert(base).inserted { cursor = base }

        var subagents: [(started: Date?, agent: SessionHistory.Subagent)] = []
        for child in sessions.keys.sorted() where child != id && !above.contains(child) {
            let info = meta(child)
            let source = (info["source"] as? [String: Any])?["subagent"] as? [String: Any] ?? [:]
            let spawn = source["thread_spawn"] as? [String: Any] ?? [:]
            guard let parent = info["parent_thread_id"] as? String ?? spawn["parent_thread_id"] as? String else { continue }
            let path = info["agent_path"] as? String ?? spawn["agent_path"] as? String
            let call = path.flatMap { calls[$0] }
            guard parent == id || (ancestors.contains(parent) && call != nil) else { continue }
            let started = (info["timestamp"] as? String ?? sessions[child]?.first?["timestamp"] as? String).flatMap(HarnessDate.parse)
            let own = try? codexHistory(
                sessions, id: child, from: info["subagent_history_start_ordinal"] as? Int, above: above.union([id]))
            subagents.append((started, SessionHistory.Subagent(
                id: child,
                toolCallID: call,
                messageIndex: startIndex(in: history.messages, call: call, date: started),
                kind: info["agent_role"] as? String ?? spawn["agent_role"] as? String ?? source["other"] as? String,
                title: info["agent_nickname"] as? String ?? spawn["agent_nickname"] as? String ?? path,
                history: own ?? SessionHistory(messages: [])
            )))
        }
        history.subagents = inStartOrder(subagents)
        return history
    }
}
