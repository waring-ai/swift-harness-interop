import Foundation

/// Pure codec for swift-agent-harness (`agent-harness-session-v1`) sessions.
///
/// The harness saves each conversation as one JSON document at
/// `<directory>/<session id>.json` under `~/.swift-agent-harness/sessions`, where
/// `<directory>` is the working directory with every character but ASCII
/// letters and digits written as `-`. Its `history` field is already a
/// `SessionHistory`, so reading needs no translation. The harness also keeps
/// swift-agent's own record of the context beside it; this codec never reads
/// that and never writes it, and the harness rebuilds it from `history` when a
/// session written here is resumed.
public nonisolated enum AgentHarnessTranscriptCodec {
    public static let format = HarnessTranscriptFormat.agentHarnessSessionV1
    public static let schema = "agent-harness.session"
    public static let version = 1
    public static let formatReferenceVersion = "0.1.0"

    // MARK: - Document

    /// The part of a session file this codec reads and writes. Other fields,
    /// such as the harness's `context`, `spend` and `entryDates`, are left to it.
    struct Document: Codable {
        var schema: String
        var version: Int
        var id: String
        var title: String
        var workingDirectory: String
        var model: String?
        var created: Date
        var updated: Date
        var messageCount: Int
        var history: SessionHistory
    }

    // MARK: - Reading

    /// What the model has in context: after a compaction, its summary as a
    /// user message followed by what came after it.
    public static func decode(_ archive: ArchivedTranscript) throws -> TransferConversation {
        let history = try document(archive).history
        guard let compaction = history.compactions.last else { return TransferConversation(messages: history.messages) }
        let start = min(max(compaction.messageIndex, 0), history.messages.count)
        let kept = Array(history.messages[start...])
        guard let summary = compaction.summary, !summary.isEmpty else { return TransferConversation(messages: kept) }
        let date = compaction.date ?? kept.first?.date ?? history.messages.last?.date ?? Date()
        return TransferConversation(messages: [.init(role: "user", text: summary, date: date)] + kept)
    }

    /// Everything the session recorded, as the harness saved it.
    public static func history(_ archive: ArchivedTranscript) throws -> SessionHistory {
        try document(archive).history
    }

    static func document(_ archive: ArchivedTranscript) throws -> Document {
        try validateID(archive.agentSessionID)
        let name = archive.agentSessionID + ".json"
        let files = archive.files.filter { $0.path.split(separator: "/").last.map(String.init) == name }
        guard files.count == 1, let file = files.first else {
            throw SessionConversionError("The agent harness session file is missing.")
        }
        let document: Document
        do {
            document = try decoder.decode(Document.self, from: file.data)
        } catch {
            throw SessionConversionError("The agent harness session file could not be read.")
        }
        guard document.schema == schema, document.version == version else {
            throw SessionConversionError("This agent harness session version is not supported.")
        }
        guard document.id == archive.agentSessionID else {
            throw SessionConversionError("The agent harness session identity does not match its file.")
        }
        return document
    }

    // MARK: - Writing

    /// Writes completed tool history as tool blocks, in the order the harness
    /// sends them: every call before its results. Other tool blocks become
    /// labelled text, since a provider rejects a call without its result.
    public static func encode(
        _ conversation: TransferConversation,
        id: String,
        directory: String,
        title: String,
        model: String? = nil,
        now: Date = Date()
    ) throws -> ArchivedTranscript {
        try validateID(id)
        let messages = SessionConversion.completedToolHistory(conversation.messages).map { ordinal, nativeTools in
            let message = conversation.messages[ordinal]
            guard !nativeTools else { return message }
            let blocks = message.blocks.map { $0.isTool ? .text($0.text) : $0 }
            return TransferConversation.Message(role: message.role, text: message.text, date: message.date, blocks: blocks)
        }
        let document = Document(
            schema: schema,
            version: version,
            id: id,
            title: title,
            workingDirectory: directory,
            model: model,
            created: messages.first?.date ?? now,
            updated: messages.last?.date ?? now,
            messageCount: messages.count,
            history: SessionHistory(messages: messages)
        )
        return ArchivedTranscript(
            format: format,
            agentSessionID: id,
            files: [.init(path: folder(for: directory) + "/" + id + ".json", data: try encoder.encode(document))]
        )
    }

    /// The harness's own form of session identifier.
    public static func newID() -> String {
        "harness-" + UUID().uuidString.lowercased()
    }

    /// The folder the harness keeps a working directory's sessions in.
    public static func folder(for directory: String) -> String {
        String(directory.map { $0.isASCII && ($0.isLetter || $0.isNumber) ? $0 : "-" })
    }

    /// The id names the session's file, so it may not leave its folder.
    public static func validateID(_ id: String) throws {
        guard !id.isEmpty, id.utf8.count <= 128, id != ".", id != "..",
              id.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" || $0 == ".") }) else {
            throw SessionConversionError("Invalid agent harness session identifier.")
        }
    }

    // MARK: - Private helpers

    /// ISO 8601 with milliseconds, as the harness writes its dates.
    private static var encoder: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .custom { date, encoder in
            var container = encoder.singleValueContainer()
            try container.encode(date.formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true)))
        }
        return encoder
    }

    private static var decoder: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            let text = try container.decode(String.self)
            guard let date = HarnessDate.parse(text) else {
                throw DecodingError.dataCorruptedError(in: container, debugDescription: "Not an ISO 8601 date: \(text)")
            }
            return date
        }
        return decoder
    }
}
