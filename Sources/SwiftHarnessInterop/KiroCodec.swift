import CryptoKit
import Foundation

/// Pure codec for Kiro (`kiro-session-v1`) session archives.
public nonisolated enum KiroTranscriptCodec {
    public static let format = HarnessTranscriptFormat.kiroSessionV1
    public static let formatReferenceVersion = "2.28.0"

    public struct SessionMetadata: Sendable {
        public var id: String
        public var bucket: String
        public var parent: String?
        public var title: String
        public var directory: String
        public var date: Date
        public var agentMode: String
        public var model: String?

        public init(
            id: String, bucket: String, parent: String? = nil, title: String,
            directory: String, date: Date, agentMode: String = "default", model: String? = nil
        ) {
            self.id = id
            self.bucket = bucket
            self.parent = parent
            self.title = title
            self.directory = directory
            self.date = date
            self.agentMode = agentMode
            self.model = model
        }
    }

    public static func validateID(_ id: String) throws {
        guard !id.isEmpty, id.utf8.count <= 128, id != ".", id != "..",
              id.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-") }) else {
            throw SessionConversionError("Invalid Kiro session identifier.")
        }
    }

    /// Matches Kiro V3's workspace bucket hash (`Vm` in `acp-server.js`):
    /// normalize POSIX paths, sort lexicographically, join with NUL, and
    /// take the first 16 hex characters of the SHA-256 digest.
    public static func workspaceHash(_ paths: [String]) -> String {
        let valid = paths.filter { !$0.isEmpty }
        guard !valid.isEmpty else { return "_global" }
        let normalized = valid.map { raw -> String in
            let forward = raw.replacingOccurrences(of: "\\", with: "/")
            let absolute = forward.hasPrefix("/") ? forward : URL(fileURLWithPath: forward).standardizedFileURL.path
            var parts: [String] = []
            for part in absolute.split(separator: "/", omittingEmptySubsequences: true) {
                if part == "." { continue }
                if part == ".." { _ = parts.popLast(); continue }
                parts.append(String(part))
            }
            return "/" + parts.joined(separator: "/")
        }.sorted().joined(separator: "\0")
        let digest = SHA256.hash(data: Data(normalized.utf8))
        return String(digest.map { String(format: "%02x", $0) }.joined().prefix(16))
    }

    /// Completed tools use native calls/results. Incomplete historical tools
    /// use readable text plus checked provenance, never pending native work.
    public static func encode(
        _ conversation: TransferConversation, id: String, directory: String, title: String,
        model: String? = nil, now: Date = Date()
    ) throws -> ArchivedTranscript {
        try validateID(id)
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        func stamp(_ date: Date) -> String { formatter.string(from: date) }

        let bucket = workspaceHash(directory.isEmpty ? [] : [directory])
        let created = conversation.messages.first?.date ?? now
        let updated = conversation.messages.last?.date ?? now
        var meta: [String: Any] = [
            "schemaVersion": "1.0.0",
            "dataModelVersion": 1,
            "id": id,
            "title": title,
            "agentMode": "default",
            "workspacePaths": directory.isEmpty ? [String]() : [directory],
            "createdAt": stamp(created),
            "lastModifiedAt": stamp(updated),
            "createdReason": "human",
            "status": "idle"
        ]
        if !directory.isEmpty { meta["rootPaths"] = [directory] }
        if let model, !model.isEmpty { meta["modelId"] = model }

        var lines = Data()
        var record = 0
        func append(_ row: [String: Any]) throws {
            lines.append(try JSONSerialization.data(withJSONObject: row, options: [.sortedKeys]))
            lines.append(10)
        }
        // Kiro replays only records that belong to a turn: each prompt opens
        // one, and its replies and tools carry that turn's execution id.
        // Records outside a turn load into the session but never reach the model.
        var execution: (id: String, last: String)?
        func endTurn() throws {
            guard let current = execution else { return }
            execution = nil
            try append(["id": current.id + "-turn-end", "timestamp": current.last,
                        "payload": ["type": "turn_end", "stopReason": "end_turn", "executionId": current.id]])
        }
        func startTurn(_ timestamp: String) throws {
            let id = UUID().uuidString.lowercased()
            execution = (id, timestamp)
            try append(["id": id + "-turn-start", "timestamp": timestamp, "payload": ["type": "turn_start", "executionId": id]])
        }
        for (index, nativeTools) in SessionConversion.completedToolHistory(conversation.messages) {
            let message = conversation.messages[index]
            guard ["user", "assistant"].contains(message.role) else { continue }
            let structured = !message.blocks.isEmpty
            let all = structured ? message.blocks : [.text(message.text)]
            let separator = message.text == TransferConversation.Block.readableText(all, separator: "\n") ? "\n" : "\n\n"
            // Kiro attaches images to a prompt or a result, so each rides on
            // the record before it; a message of images alone gets an empty prompt.
            var blocks: [TransferConversation.Block] = [], images: [Int: [[String: Any]]] = [:]
            for block in all {
                guard case .image(let mediaType, let data) = block else { blocks.append(block); continue }
                images[max(blocks.count - 1, 0), default: []].append(["data": data, "mimeType": mediaType])
            }
            let imageOnly = blocks.isEmpty
            if imageOnly { blocks = [.text("")] }
            var order = Array(blocks.indices)
            if nativeTools, message.role == "user" {
                order = order.filter { if case .toolResult = blocks[$0] { return true }; return false }
                    + order.filter { if case .toolResult = blocks[$0] { return false }; return true }
            }
            for part in order {
                var provenance: [String: Any] = ["ordinal": index, "part": part, "parts": blocks.count,
                    "role": message.role, "structured": structured, "separator": separator,
                    "referenceDate": message.date.timeIntervalSinceReferenceDate]
                let block = blocks[part]
                var payload: [String: Any]
                switch block {
                case .toolUse(let id, let name, let input) where nativeTools:
                    provenance["input"] = input
                    payload = ["type": "tool_call", "toolCallId": id, "toolName": name,
                               "args": KiroTranscript.toolInput(input)]
                case .toolResult(let id, let text, let error) where nativeTools:
                    payload = ["type": "tool_result", "toolCallId": id, "content": text, "success": !error]
                default:
                    if case .text = block {} else {
                        provenance["fallbackBlock"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(block))
                    }
                    payload = message.role == "user"
                        ? ["type": "user", "content": block.text, "source": "chat"]
                        : ["type": "assistant", "content": block.text, "operationType": "Say"]
                }
                if let attached = images[part], payload["type"] as? String != "assistant" {
                    payload["images"] = attached
                    // Kiro shows a result's images to the model after the
                    // result; an empty result would read as no output at all.
                    if payload["type"] as? String == "tool_result", (payload["content"] as? String ?? "").isEmpty {
                        payload["content"] = KiroTranscript.imageResultNote
                        provenance["imageNote"] = true
                    }
                }
                if imageOnly { provenance["imageOnly"] = true }
                if part == 0, structured, message.text != TransferConversation.Block.readableText(all, separator: separator) {
                    provenance["originalText"] = message.text
                    provenance["blocksSHA256"] = try KiroTranscript.fingerprint(all)
                }
                record += 1
                let timestamp = stamp(message.date)
                let prompt = payload["type"] as? String == "user"
                if prompt { try endTurn() } else if execution == nil { try startTurn(timestamp) }
                var turnPayload = payload
                if let current = execution {
                    turnPayload["executionId"] = current.id
                    execution?.last = timestamp
                }
                if turnPayload["type"] as? String == "tool_call" { turnPayload["status"] = "completed" }
                try append(["id": "msg-\(record)", "timestamp": timestamp, "payload": turnPayload, "kandoTransfer": provenance])
                if prompt { try startTurn(timestamp) }
            }
        }
        try endTurn()
        let metaData = try JSONSerialization.data(withJSONObject: meta, options: [.prettyPrinted, .sortedKeys])
        return .init(format: format, agentSessionID: id, files: [
            .init(path: "sessions/\(bucket)/\(id)/messages.jsonl", data: lines),
            .init(path: "sessions/\(bucket)/\(id)/session.json", data: metaData)
        ])
    }

    public static func decode(_ archive: ArchivedTranscript) throws -> TransferConversation {
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("kando-kiro-decode-\(UUID())")
        defer { try? FileManager.default.removeItem(at: scratch) }
        guard try stage(archive, in: scratch),
              let directory = try sessionDirectory(archive.agentSessionID, in: scratch) else {
            throw SessionConversionError("The Kiro transcript archive could not be restored.")
        }
        let url = directory.appendingPathComponent("messages.jsonl")
        guard FileManager.default.fileExists(atPath: url.path) else { return .init(messages: []) }
        return .init(messages: try KiroTranscript.decode(try Data(contentsOf: url), sessionDirectory: directory))
    }

    public static func sessionMetadata(
        _ id: String, in knownDirectory: URL,
        read: (URL) throws -> Data = { try Data(contentsOf: $0) }
    ) throws -> SessionMetadata {
        try validateID(id)
        let metaURL = knownDirectory.appendingPathComponent("session.json")
        guard let data = try? read(metaURL),
              let meta = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              meta["id"] as? String == id else {
            throw SessionConversionError("Invalid Kiro session metadata.")
        }
        if let schema = meta["schemaVersion"] as? String, schema != "1.0.0" {
            throw SessionConversionError("Unsupported Kiro session schema version.")
        }
        if let modelVersion = meta["dataModelVersion"] as? Int, modelVersion != 1 {
            throw SessionConversionError("Unsupported Kiro session data model version.")
        }
        let bucket = knownDirectory.deletingLastPathComponent().lastPathComponent
        let workspacePaths = meta["workspacePaths"] as? [String] ?? []
        let cwd = workspacePaths.first ?? (meta["rootPaths"] as? [String])?.first ?? ""
        let rawTitle = (meta["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let title = rawTitle.isEmpty ? "Kiro session" : rawTitle
        let createdAt = (meta["createdAt"] as? String).flatMap(HarnessDate.parse) ?? .distantPast
        let date = (meta["lastModifiedAt"] as? String).flatMap(HarnessDate.parse) ?? createdAt
        let owner = (((meta["_meta"] as? [String: Any])?["kiro"] as? [String: Any])?["serverSession"] as? [String: Any])?["ownerSessionId"] as? String
        let parent = (meta["parentSessionId"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            ?? owner.flatMap { $0.isEmpty ? nil : $0 }
        return SessionMetadata(
            id: id,
            bucket: bucket,
            parent: parent,
            title: title,
            directory: cwd,
            date: date,
            agentMode: meta["agentMode"] as? String ?? "default",
            model: (meta["modelId"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        )
    }

    public static func stage(_ archive: ArchivedTranscript, in root: URL) throws -> Bool {
        let sessionID = archive.agentSessionID
        guard archive.format == format, !archive.files.isEmpty else { return false }
        try validateID(sessionID)
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("kando-kiro-stage-\(UUID())")
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: scratch) }
        var seen = Set<String>()
        var bucketsByID: [String: String] = [:]
        var hasRootSessionJSON = false
        for file in archive.files {
            let parts = file.path.split(separator: "/", omittingEmptySubsequences: false)
            guard parts.count >= 4, parts[0] == "sessions", !file.path.hasPrefix("/"),
                  !parts.contains(""), !parts.contains("."), !parts.contains(".."),
                  seen.insert(file.path).inserted else { return false }
            let bucket = String(parts[1]), id = String(parts[2])
            try validateID(bucket)
            try validateID(id)
            if let existing = bucketsByID[id], existing != bucket { return false }
            bucketsByID[id] = bucket
            switch parts[3] {
            // Native sessions also persist their event-publishing cursor.
            case "session.json", "messages.jsonl", "session.lock", "publish.cursor":
                guard parts.count == 4 else { return false }
                if id == sessionID && parts[3] == "session.json" { hasRootSessionJSON = true }
            case "tool-outputs", "sub-executions":
                guard parts.count == 5 else { return false }
            default:
                return false
            }
            let staged = try validatedPath(file.path, in: scratch)
            try FileManager.default.createDirectory(at: staged.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try file.data.write(to: staged, options: .atomic)
        }
        guard hasRootSessionJSON else { return false }
        var sessionsByID: [String: SessionMetadata] = [:]
        for (id, bucket) in bucketsByID {
            let dir = scratch.appendingPathComponent("sessions/\(bucket)/\(id)")
            let session = try sessionMetadata(id, in: dir)
            let logURL = dir.appendingPathComponent("messages.jsonl")
            if FileManager.default.fileExists(atPath: logURL.path) {
                _ = try KiroTranscript.entries(Data(contentsOf: logURL), sessionDirectory: dir)
            }
            sessionsByID[id] = session
        }
        var allowed = Set([sessionID])
        var frontier = [sessionID]
        while let current = frontier.popLast() {
            if let parent = sessionsByID[current]?.parent, sessionsByID[parent] != nil, allowed.insert(parent).inserted {
                frontier.append(parent)
            }
            for (id, session) in sessionsByID where session.parent == current && allowed.insert(id).inserted {
                frontier.append(id)
            }
        }
        guard allowed == Set(bucketsByID.keys) else { return false }
        for (id, bucket) in bucketsByID {
            let stagedDir = try validatedPath("sessions/\(bucket)/\(id)", in: scratch)
            let targetDir = try validatedPath("sessions/\(bucket)/\(id)", in: root)
            try FileManager.default.createDirectory(at: targetDir.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            if FileManager.default.fileExists(atPath: targetDir.path) {
                _ = try FileManager.default.replaceItemAt(targetDir, withItemAt: stagedDir)
            } else {
                try FileManager.default.moveItem(at: stagedDir, to: targetDir)
            }
        }
        return true
    }

    public static func sessionDirectory(_ id: String, in root: URL) throws -> URL? {
        try validateID(id)
        let sessionsRoot = root.appendingPathComponent("sessions")
        guard let buckets = try? FileManager.default.contentsOfDirectory(at: sessionsRoot, includingPropertiesForKeys: nil) else { return nil }
        for bucket in buckets.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            guard (try? validateID(bucket.lastPathComponent)) != nil else { continue }
            let candidate = bucket.appendingPathComponent(id)
            if FileManager.default.fileExists(atPath: candidate.appendingPathComponent("session.json").path) {
                return candidate
            }
        }
        return nil
    }

    private static func validatedPath(_ relative: String, in base: URL) throws -> URL {
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let baseReal = base.resolvingSymlinksInPath().standardizedFileURL
        guard baseReal.path == base.standardizedFileURL.path else {
            throw SessionConversionError("The Kiro session directory contains a symbolic link.")
        }
        var current = baseReal
        let parts = relative.split(separator: "/").map(String.init)
        for (index, part) in parts.enumerated() {
            current.appendPathComponent(part, isDirectory: index < parts.count - 1)
            if FileManager.default.fileExists(atPath: current.path) {
                let values = try current.resourceValues(forKeys: [.isSymbolicLinkKey])
                if values.isSymbolicLink == true {
                    throw SessionConversionError("The Kiro session archive contains a symbolic link.")
                }
            }
        }
        guard current.standardizedFileURL.path.hasPrefix(baseReal.path + "/") else {
            throw SessionConversionError("The Kiro session archive path is invalid.")
        }
        return current
    }
}
