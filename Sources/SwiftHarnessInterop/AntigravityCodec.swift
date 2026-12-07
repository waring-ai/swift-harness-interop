import Foundation
import SQLite3

/// Parser for Antigravity's diagnostic JSONL transcript and the entry shape
/// shared with its SQLite step payloads.
public nonisolated enum AntigravityTranscript {
    public struct Entry: Sendable {
        public var step: Int
        public var message: TransferConversation.Message

        public init(step: Int, message: TransferConversation.Message) {
            self.step = step
            self.message = message
        }
    }

    public static func userText(_ text: String) -> String {
        guard let open = text.range(of: "<USER_REQUEST>"),
              let close = text.range(of: "</USER_REQUEST>", range: open.upperBound..<text.endIndex) else { return text }
        var slice = text[open.upperBound..<close.lowerBound]
        if slice.first == "\n" { slice.removeFirst() }
        if slice.last == "\n" { slice.removeLast() }
        return String(slice)
    }

    /// Native tool arguments are JSON-encoded strings; decode each value so
    /// the portable input reads as one JSON object.
    public static func arguments(_ value: Any?) -> [String: Any] {
        guard let object = value as? [String: Any] else { return [:] }
        return object.mapValues { value in
            guard let text = value as? String, let data = text.data(using: .utf8),
                  let decoded = try? JSONSerialization.jsonObject(with: data, options: .fragmentsAllowed) else { return value }
            return decoded
        }
    }

    public static func json(_ value: Any) -> String {
        if let text = value as? String { return text }
        return (try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .fragmentsAllowed]))
            .map { String(decoding: $0, as: UTF8.self) } ?? ""
    }

    public static func decode(_ data: Data) throws -> [TransferConversation.Message] { try entries(data).map(\.message) }

    public static func entries(_ data: Data) throws -> [Entry] {
        var records: [Int: [String: Any]] = [:]
        for line in data.split(separator: 10) {
            guard let record = try JSONSerialization.jsonObject(with: Data(line)) as? [String: Any],
                  let index = record["step_index"] as? Int else { throw AntigravityWire.invalid }
            records[index] = record
        }
        var messages: [Entry] = []
        var pending: [String] = []
        for index in records.keys.sorted() {
            let record = records[index]!
            if record["status"] as? String == "CLEARED" { continue }
            let date = (record["created_at"] as? String).flatMap(HarnessDate.parse) ?? .distantPast
            let content = record["content"] as? String ?? ""
            switch record["type"] as? String {
            case "USER_INPUT":
                pending.removeAll()
                let text = userText(content)
                if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    messages.append(.init(step: index, message: .init(role: "user", text: text, date: date)))
                }
            case "PLANNER_RESPONSE":
                pending.removeAll()
                var blocks: [TransferConversation.Block] = []
                if !content.isEmpty { blocks.append(.text(content)) }
                for (ordinal, call) in (record["tool_calls"] as? [[String: Any]] ?? []).enumerated() {
                    let id = "agy-\(index)-\(ordinal)"
                    blocks.append(.toolUse(id: id, name: call["name"] as? String ?? "tool", input: json(arguments(call["args"]))))
                    pending.append(id)
                }
                if !blocks.isEmpty {
                    messages.append(.init(step: index, message: .init(
                        role: "assistant", text: blocks.map(\.text).joined(separator: "\n"), date: date, blocks: blocks)))
                }
            case "CHECKPOINT", "EPHEMERAL_MESSAGE", "SYSTEM_MESSAGE": break
            default:
                guard !content.isEmpty, !pending.isEmpty else { continue }
                let block = TransferConversation.Block.toolResult(
                    id: pending.removeFirst(), text: content,
                    isError: ["ERROR", "CANCELED", "INTERRUPTED"].contains(record["status"] as? String ?? ""))
                messages.append(.init(step: index, message: .init(role: "user", text: block.text, date: date, blocks: [block])))
            }
        }
        return messages
    }
}

/// Pure codec for Antigravity (`antigravity-sqlite-v1`) session archives.
public nonisolated enum AntigravityTranscriptCodec {
    public static let format = HarnessTranscriptFormat.antigravitySessionV1
    public static let formatReferenceVersion = "1.3.4"

    public static func validateID(_ id: String) throws {
        guard UUID(uuidString: id) != nil, !id.contains("/") else { throw AntigravityWire.invalid }
    }

    /// Portable content is encoded as completed native user/assistant steps.
    /// Historical tools are labelled text, never runnable pending calls.
    public static func encode(
        _ conversation: TransferConversation, id: String, directory: String, title: String,
        now: Date = Date()
    ) throws -> ArchivedTranscript {
        try validateID(id)
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("kando-agy-\(UUID())")
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: scratch) }
        let url = scratch.appendingPathComponent("session.db")
        let db = try InteropSQLiteConnection(url: url)
        try db.execute(schema)
        let trajectory = UUID().uuidString.lowercased()
        let uri = URL(fileURLWithPath: directory).absoluteString
        func f(_ number: Int, _ data: Data) -> Data { AntigravityWire.field(number, data) }
        func f(_ number: Int, _ text: String) -> Data { AntigravityWire.field(number, text) }
        let metadata = f(1, f(1, uri)) + f(2, AntigravityWire.timestamp(now)) + f(6, id) + f(7, uri) + f(18, "default-cli-project")
        let native = SessionConversion.toolSteps(conversation.messages)
        let results = SessionConversion.toolResults(conversation.messages, in: native)
        // Gemini function names allow at most 64 characters.
        func toolName(_ name: String) -> String { String(SessionConversion.toolName(name).prefix(64)) }
        var tools: [String: [String: Any]] = [:], stepCount = 0
        try db.transaction {
            try db.run("INSERT INTO trajectory_meta VALUES (?, ?, 4, 17)", [.text(trajectory), .text(id)])
            try db.run("INSERT INTO trajectory_metadata_blob VALUES ('main', ?)", [.blob(metadata)])
            var index = 0
            func insert(_ type: Int, _ date: Date, user: Bool, call: Data? = nil, payload: Data) throws {
                let timestamp = AntigravityWire.timestamp(date)
                let origin = f(1, trajectory) + AntigravityWire.field(2, integer: UInt64(index)) + f(4, id)
                let meta = f(1, timestamp) + AntigravityWire.field(3, integer: user ? 4 : 2) + (call.map { f(4, $0) } ?? Data())
                    + f(8, timestamp) + f(12, UUID().uuidString.lowercased()) + f(20, origin)
                let step = AntigravityWire.field(1, integer: UInt64(type)) + AntigravityWire.field(4, integer: 3) + f(5, meta) + payload
                try db.run("INSERT INTO steps(idx,step_type,status,has_subtrajectory,metadata,step_payload,step_format) VALUES (?,?,3,0,?,?,0)",
                           [.integer(Int64(index)), .integer(Int64(type)), .blob(meta), .blob(step)])
                index += 1
            }
            func user(_ text: String, _ date: Date) throws { try insert(14, date, user: true, payload: f(19, f(2, text))) }
            // Completed tool pairs become a planner step naming its calls, then
            // one generic tool step per call holding its output, as agy writes
            // them. A calling turn's consecutive messages share one planner step.
            var step: (texts: [String], calls: [(id: String, name: String, input: String, date: Date)], date: Date)?
            func flush() throws {
                guard let current = step else { return }
                step = nil
                let calls = current.calls.compactMap { item in results[item.id].map { (item, $0) } }
                func call(_ item: (id: String, name: String, input: String, date: Date)) -> Data {
                    f(1, item.id) + f(2, toolName(item.name)) + f(3, AntigravityTranscript.json(SessionConversion.toolInput(item.input)))
                }
                let text = current.texts.joined(separator: "\n\n")
                try insert(15, current.date, user: false, payload: f(20, (text.isEmpty ? Data() : f(1, text)) + calls.reduce(Data()) { $0 + f(7, call($1.0)) }))
                for (item, output) in calls.sorted(by: { $0.1.order < $1.1.order }) {
                    let object = SessionConversion.toolInput(item.input)
                    let arguments = object.keys.sorted().reduce(Data()) { data, key in
                        data + f(1, f(1, key) + f(2, object[key] as? String ?? AntigravityTranscript.json(object[key] ?? "")))
                    }
                    try insert(132, output.date, user: false, call: call(item), payload: f(140, arguments + f(2, f(1, output.text))))
                    tools[item.id] = ["name": item.name, "input": item.input, "isError": output.isError,
                                      "date": item.date.timeIntervalSince1970]
                }
            }
            for (ordinal, message) in conversation.messages.enumerated() where ["user", "assistant"].contains(message.role) {
                if native.contains(ordinal) {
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
                        try flush()
                        let texts = message.blocks.compactMap { block -> String? in if case .text(let text) = block { return text }; return nil }
                        if !texts.isEmpty { try user(texts.joined(separator: "\n\n"), message.date) }
                    }
                    continue
                }
                try flush()
                let text = message.text.isEmpty ? message.blocks.map(\.text).joined(separator: "\n") : message.text
                if message.role == "user" { try user(text, message.date) }
                else { try insert(15, message.date, user: false, payload: f(20, f(1, text))) }
            }
            try flush()
            stepCount = index
            // Zero invokes agy's legacy migration and creates a second, invalid
            // trajectory. This marker is required even for an empty import.
            try db.setUserVersion(1)
        }
        let info = try JSONSerialization.data(withJSONObject: [
            "title": title, "directory": directory,
            "version": formatReferenceVersion, "transferredMessageCount": stepCount, "tools": tools
        ])
        return .init(format: format, agentSessionID: id, files: [
            .init(path: "conversations/\(id).db", data: try Data(contentsOf: url)),
            .init(path: "kando-metadata/\(id).json", data: info)
        ])
    }

    public static func decode(_ archive: ArchivedTranscript) throws -> TransferConversation {
        try staged(archive) { root in
            .init(messages: try entries(id: archive.agentSessionID, root: root).map(\.message))
        }
    }

    /// Writes the archive's files under a scratch root for as long as `body` reads them.
    static func staged<Value>(_ archive: ArchivedTranscript, _ body: (URL) throws -> Value) throws -> Value {
        let id = archive.agentSessionID
        guard archive.format == format else { throw AntigravityWire.invalid }
        try validateID(id)
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("kando-agy-decode-\(UUID())")
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: scratch) }

        var seen: Set<String> = [], ids: Set<String> = []
        for file in archive.files {
            let parts = file.path.split(separator: "/", omittingEmptySubsequences: false)
            guard parts.count >= 2, !parts.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }),
                  seen.insert(file.path).inserted else { throw AntigravityWire.invalid }
            let category = String(parts[0])
            let fileID: String
            switch category {
            case "conversations":
                guard parts.count == 2, file.path.hasSuffix(".db") else { throw AntigravityWire.invalid }
                fileID = String(parts[1].dropLast(3)); ids.insert(fileID)
            case "brain":
                guard parts.count >= 3 else { throw AntigravityWire.invalid }; fileID = String(parts[1])
            case "kando-metadata":
                guard parts.count == 2, file.path.hasSuffix(".json") else { throw AntigravityWire.invalid }
                fileID = String(parts[1].dropLast(5))
            default: throw AntigravityWire.invalid
            }
            try validateID(fileID)
            let target = scratch.appendingPathComponent(file.path)
            try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try file.data.write(to: target)
        }
        guard ids.contains(id) else { throw AntigravityWire.invalid }
        return try body(scratch)
    }

    public static func entries(id: String, root: URL) throws -> [AntigravityTranscript.Entry] {
        try validateID(id)
        let dbURL = root.appendingPathComponent("conversations/\(id).db")
        let db = try InteropSQLiteConnection(url: dbURL, readOnly: true, allowsWALRecovery: true)
        guard try db.userVersion() == 1 else { throw SessionConversionError("Unsupported Antigravity database version.") }
        var count = 0
        try db.query("SELECT trajectory_id, cascade_id, trajectory_type FROM trajectory_meta") { row in
            count += 1
            guard row.text(1) == id, row.integer(2) == 4 else { throw AntigravityWire.invalid }
        }
        guard count == 1 else { throw AntigravityWire.invalid }
        let metadata = (try? Data(contentsOf: root.appendingPathComponent("kando-metadata/\(id).json")))
            .flatMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] }
        let transferredMessageCount = metadata?["transferredMessageCount"] as? Int ?? 0
        // Original identities of tools a conversion wrote, keyed by call id.
        let transferredTools = metadata?["tools"] as? [String: [String: Any]] ?? [:]
        var messages: [AntigravityTranscript.Entry] = []
        var calls: [String: String] = [:]
        try db.query("SELECT step_type, metadata, step_payload, idx, status FROM steps WHERE status != 5 ORDER BY idx") { row in
            guard let bytes = row.blob(2) else { return }
            let step = try AntigravityWire(bytes)
            let date = step.message(5)?.message(1)?.date ?? .distantPast
            if row.integer(0) == 14, let user = step.message(19), let raw = user.text(2) ?? user.text(1) {
                // Imported user text is already unwrapped. Native appended
                // steps still use the runtime's USER_REQUEST envelope.
                let text = row.integer(3) >= 0 && row.integer(3) < transferredMessageCount
                    ? raw : AntigravityTranscript.userText(raw)
                if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    messages.append(.init(step: Int(row.integer(3)), message: .init(role: "user", text: text, date: date)))
                }
            } else if row.integer(0) == 15, let planner = step.message(20) {
                var blocks: [TransferConversation.Block] = []
                let transferred = row.integer(3) >= 0 && row.integer(3) < transferredMessageCount
                if let text = planner.text(8) ?? planner.text(1), !text.isEmpty { blocks.append(.text(text)) }
                var split: [TransferConversation.Message] = blocks.map { .init(role: "assistant", text: $0.text, date: date) }
                for (ordinal, field) in planner.fields.filter({ $0.number == 7 && $0.wire == 2 }).enumerated() {
                    let call = try AntigravityWire(field.value), native = call.text(1) ?? ""
                    if transferred, let original = transferredTools[native] {
                        // Each converted call keeps its own identity and time.
                        calls[native] = native
                        let block = TransferConversation.Block.toolUse(
                            id: native, name: original["name"] as? String ?? call.text(2) ?? "tool",
                            input: original["input"] as? String ?? call.text(3) ?? "{}")
                        let callDate = (original["date"] as? Double).map(Date.init(timeIntervalSince1970:)) ?? date
                        split.append(.init(role: "assistant", text: block.text, date: callDate, blocks: [block]))
                        continue
                    }
                    let identity = "agy-\(row.integer(3))-\(ordinal)"
                    if !native.isEmpty { calls[native] = identity }
                    let raw = call.text(3) ?? "{}"
                    let input = (try? JSONSerialization.jsonObject(with: Data(raw.utf8))) ?? [:]
                    blocks.append(.toolUse(id: identity, name: call.text(2) ?? "tool", input: AntigravityTranscript.json(input)))
                }
                if split.count > blocks.count {
                    messages += split.map { .init(step: Int(row.integer(3)), message: $0) }
                } else if !blocks.isEmpty {
                    messages.append(.init(step: Int(row.integer(3)), message: .init(
                        role: "assistant",
                        text: blocks.map(\.text).joined(separator: "\n"),
                        date: date,
                        blocks: blocks.contains { if case .toolUse = $0 { return true }; return false } ? blocks : []
                    )))
                }
            } else if let native = step.message(5)?.message(4)?.text(1), let identity = calls[native] {
                let result = step.message(140)?.message(2)
                // A failed step records no output, only its error (field 31). A
                // command moved to a background task (field 148) answers with
                // the runtime's notice; its output arrives later as a message.
                let failure = step.message(31).flatMap { $0.text(3) ?? $0.text(2) }
                let background = step.message(148).flatMap { task -> String? in
                    guard let taskID = task.text(1) else { return nil }
                    var notice = "Tool is running as a background task with task id: " + taskID
                    if let description = task.text(4) { notice += "\nTask Description: " + description }
                    if let log = task.text(2) { notice += "\nTask logs are available at: " + log }
                    return notice
                }
                var text = result?.text(1) ?? step.message(47)?.text(3) ?? background ?? failure
                if let uri = result?.text(7), let range = uri.range(of: "/brain/" + id + "/") {
                    let path = "brain/" + id + "/" + uri[range.upperBound...]
                    let decoded = path.removingPercentEncoding ?? path
                    let url = root.appendingPathComponent(decoded).standardizedFileURL
                    let brain = root.appendingPathComponent("brain/" + id).standardizedFileURL.path + "/"
                    if url.path.hasPrefix(brain), url.resolvingSymlinksInPath().path == url.path,
                       let full = try? String(contentsOf: url, encoding: .utf8) { text = full }
                }
                if let text {
                    let original = row.integer(3) < transferredMessageCount ? transferredTools[native] : nil
                    let block = TransferConversation.Block.toolResult(
                        id: identity, text: text, isError: original?["isError"] as? Bool ?? (row.integer(4) != 3))
                    messages.append(.init(step: Int(row.integer(3)), message: .init(role: "user", text: block.text, date: date, blocks: [block])))
                }
            }
        }
        return messages
    }

    static let schema = """
    CREATE TABLE trajectory_meta (trajectory_id TEXT PRIMARY KEY, cascade_id TEXT, trajectory_type INTEGER, source INTEGER);
    CREATE TABLE steps (idx INTEGER PRIMARY KEY, step_type INTEGER NOT NULL DEFAULT 0, status INTEGER NOT NULL DEFAULT 0, has_subtrajectory NUMERIC NOT NULL DEFAULT false, metadata BLOB, error_details BLOB, permissions BLOB, task_details BLOB, render_info BLOB, step_payload BLOB, step_format INTEGER NOT NULL DEFAULT 0);
    CREATE TABLE gen_metadata (idx INTEGER PRIMARY KEY, data BLOB, size INTEGER NOT NULL DEFAULT 0);
    CREATE TABLE executor_metadata (idx INTEGER PRIMARY KEY, data BLOB);
    CREATE TABLE parent_references (idx INTEGER PRIMARY KEY, data BLOB);
    CREATE TABLE trajectory_metadata_blob (id TEXT PRIMARY KEY DEFAULT 'main', data BLOB);
    CREATE TABLE battle_mode_infos (idx INTEGER PRIMARY KEY, data BLOB);
    """
}

internal nonisolated final class InteropSQLiteConnection {
    enum Value {
        case integer(Int64)
        case text(String)
        case blob(Data)
    }

    struct Row {
        let statement: OpaquePointer
        func integer(_ column: Int32) -> Int64 { sqlite3_column_int64(statement, column) }
        func text(_ column: Int32) -> String? { sqlite3_column_text(statement, column).map { String(cString: $0) } }
        func blob(_ column: Int32) -> Data? {
            let count = Int(sqlite3_column_bytes(statement, column))
            guard let bytes = sqlite3_column_blob(statement, column), count > 0 else { return count == 0 ? Data() : nil }
            return Data(bytes: bytes, count: count)
        }
    }

    private var handle: OpaquePointer?

    init(url: URL, readOnly: Bool = false, allowsWALRecovery: Bool = false) throws {
        let flags = (readOnly && !allowsWALRecovery)
            ? SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX
            : SQLITE_OPEN_READWRITE | (readOnly ? 0 : SQLITE_OPEN_CREATE) | SQLITE_OPEN_NOMUTEX
        guard sqlite3_open_v2(url.path, &handle, flags, nil) == SQLITE_OK, let handle else {
            let message = handle.flatMap { sqlite3_errmsg($0) }.map { String(cString: $0) } ?? "SQLite open failed"
            sqlite3_close(handle)
            throw SessionConversionError(message)
        }
        sqlite3_busy_timeout(handle, 5_000)
        if readOnly && allowsWALRecovery { try execute("PRAGMA query_only = ON;") }
    }

    deinit { sqlite3_close(handle) }

    func execute(_ sql: String) throws {
        var error: UnsafeMutablePointer<CChar>?
        guard sqlite3_exec(handle, sql, nil, nil, &error) == SQLITE_OK else {
            let message = error.map { String(cString: $0) } ?? "SQLite execution failed"
            sqlite3_free(error)
            throw SessionConversionError(message)
        }
    }

    func transaction<T>(_ body: () throws -> T) throws -> T {
        try execute("BEGIN IMMEDIATE TRANSACTION;")
        do {
            let value = try body()
            try execute("COMMIT;")
            return value
        } catch {
            try? execute("ROLLBACK;")
            throw error
        }
    }

    func query(_ sql: String, _ values: [Value] = [], row: (Row) throws -> Void) throws {
        let statement = try prepare(sql, values)
        defer { sqlite3_finalize(statement) }
        while true {
            let result = sqlite3_step(statement)
            if result == SQLITE_ROW { try row(Row(statement: statement)) }
            else if result == SQLITE_DONE { return }
            else { throw currentError() }
        }
    }

    func run(_ sql: String, _ values: [Value] = []) throws {
        let statement = try prepare(sql, values)
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_DONE else { throw currentError() }
    }

    func userVersion() throws -> Int {
        var version = 0
        try query("PRAGMA user_version;") { version = Int($0.integer(0)) }
        return version
    }

    func setUserVersion(_ version: Int) throws { try execute("PRAGMA user_version = \(version);") }

    private func prepare(_ sql: String, _ values: [Value]) throws -> OpaquePointer {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK, let statement else { throw currentError() }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (index, value) in values.enumerated() {
            let column = Int32(index + 1)
            let code: Int32
            switch value {
            case .integer(let number): code = sqlite3_bind_int64(statement, column, number)
            case .text(let string): code = sqlite3_bind_text(statement, column, string, -1, transient)
            case .blob(let data):
                code = data.withUnsafeBytes { sqlite3_bind_blob(statement, column, $0.baseAddress, Int32(data.count), transient) }
            }
            if code != SQLITE_OK { sqlite3_finalize(statement); throw currentError() }
        }
        return statement
    }

    private func currentError() -> SessionConversionError {
        .init(handle.flatMap { sqlite3_errmsg($0) }.map { String(cString: $0) } ?? "SQLite error")
    }
}
