import CryptoKit
import Foundation

/// Conversation content that can move between CLIs. Native bookkeeping and
/// private reasoning never become instructions for the destination agent.
public nonisolated struct TransferConversation: Codable, Equatable, Sendable {
    public enum Block: Codable, Equatable, Sendable {
        case text(String)
        case toolUse(id: String, name: String, input: String)
        case toolResult(id: String, text: String, isError: Bool)
        /// Base64 image data. An image directly after a tool result belongs to
        /// that result; any other image belongs to the message.
        case image(mediaType: String, data: String)

        public var text: String {
            switch self {
            case .text(let text): return text
            case .image: return Self.imagePlaceholder
            case .toolUse(let id, let name, let input): return "[Historical tool call: \(name) · \(id)]\n\(input)"
            case .toolResult(let id, let text, let isError): return "[Historical tool result: \(id)\(isError ? " · error" : "")]\n\(text)"
            }
        }

        /// The block with its tool id in a form every harness's model API accepts.
        ///
        /// Claude and Bedrock reject a tool id outside `[A-Za-z0-9_-]{1,64}`,
        /// and Junie's ids hold colons and run longer. An id only pairs a call
        /// with its result inside one session, so a deterministic rewrite
        /// loses nothing and keeps a call and its result paired.
        public var withPortableID: Block {
            switch self {
            case .text, .image: return self
            case .toolUse(let id, let name, let input): return .toolUse(id: Self.portable(id), name: name, input: input)
            case .toolResult(let id, let text, let isError):
                return .toolResult(id: Self.portable(id), text: text, isError: isError)
            }
        }

        static func portable(_ id: String) -> String {
            let allowed = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-")
            if !id.isEmpty, id.count <= 64, id.allSatisfy(allowed.contains) { return id }
            let digest = SHA256.hash(data: Data(id.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
            let stem = String(id.map { allowed.contains($0) ? $0 : "_" }.prefix(47))
            return stem + "_" + digest
        }
    }

    public struct Message: Codable, Equatable, Sendable {
        public var role: String
        public var text: String
        public var date: Date
        /// Keep tool identity separately from its portable text. Claude and Kiro can
        /// then render native tools rather than treating outputs as prompts.
        public var blocks: [Block] = []

        public init(role: String, text: String, date: Date, blocks: [Block] = []) {
            self.role = role
            self.text = text
            self.date = date
            self.blocks = blocks
        }
    }

    public var messages: [Message]

    public init(messages: [Message]) {
        self.messages = messages
    }
}

public nonisolated struct SessionConversionError: LocalizedError, Sendable {
    public var message: String
    public var errorDescription: String? { message }
    public init(_ message: String) { self.message = message }
}

/// Reads archive bytes and converts between native harness formats and the
/// common `kando.session.v1` transfer envelope.
public nonisolated enum SessionConversion {
    public static func agent(forFormat format: String) -> HarnessAgent? {
        switch format {
        case HarnessTranscriptFormat.claudeSessionV1: .claudeCode
        case HarnessTranscriptFormat.codexRolloutV1: .codex
        case HarnessTranscriptFormat.openCodeExportV1, HarnessTranscriptFormat.openCodeExportV2: .openCode
        case HarnessTranscriptFormat.antigravitySessionV1: .antigravity
        case HarnessTranscriptFormat.kiroSessionV1: .kiro
        case HarnessTranscriptFormat.junieSessionV1: .junie
        case HarnessTranscriptFormat.agentHarnessSessionV1: .agentHarness
        default: nil
        }
    }

    /// All source bytes belong in the common export, including content the
    /// readable projection cannot yet represent. Re-export is idempotent.
    public static func export(_ native: ArchivedTranscript) throws -> ArchivedTranscript {
        if native.format == SessionTransferDocument.format {
            _ = try SessionTransferDocument(archive: native)
            return native
        }
        return try SessionTransferDocument(native: native).archive()
    }

    /// With no new identity, restoring to the source harness returns its exact
    /// archive. Cross-harness restores use a fresh native session identity.
    public static func restore(
        _ common: ArchivedTranscript, for agent: HarnessAgent, sessionID: String? = nil,
        directory: String, title: String, model: String? = nil,
        openCodeFormat: String = HarnessTranscriptFormat.openCodeExportV1
    ) throws -> ArchivedTranscript {
        let document = try SessionTransferDocument(archive: common)
        return try restore(
            document, for: agent, sessionID: sessionID, directory: directory,
            title: title, model: model, openCodeFormat: openCodeFormat
        )
    }

    public static func restore(
        _ document: SessionTransferDocument, for agent: HarnessAgent, sessionID: String? = nil,
        directory: String, title: String, model: String? = nil,
        openCodeFormat: String = HarnessTranscriptFormat.openCodeExportV1
    ) throws -> ArchivedTranscript {
        if sessionID == nil, Self.agent(forFormat: document.native.format) == agent {
            return document.native
        }
        return try encode(
            document.conversation, for: agent,
            sessionID: sessionID ?? newSessionID(for: agent), directory: directory,
            title: title, model: model, openCodeFormat: openCodeFormat
        )
    }

    /// Writer format provenance; these values do not gate installed CLI versions.
    public static let versions: [HarnessAgent: String] = [
        .antigravity: "1.3.4",
        .claudeCode: "2.1.283",
        .codex: "0.156.1",
        .openCode: "1.18.30",
        .kiro: KiroTranscriptCodec.formatReferenceVersion,
        .junie: JunieTranscriptCodec.formatReferenceVersion,
        .agentHarness: AgentHarnessTranscriptCodec.formatReferenceVersion
    ]

    /// OpenCode sorts messages lexically by a 48-bit time prefix. Random
    /// UUID prefixes can place imported messages after all future turns.
    public static func openCodeID(_ prefix: String, milliseconds: Int64, descending: Bool = false) -> String {
        let value = UInt64(bitPattern: milliseconds &* 4096 &+ 1)
        let time = (descending ? ~value : value) & 0xFFFFFFFFFFFF
        return prefix + "_" + String(format: "%012llx", time)
            + UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(14)
    }

    public static func newSessionID(for agent: HarnessAgent, now: Date = Date()) -> String {
        if agent == .junie { return JunieTranscriptCodec.newID(now: now) }
        if agent == .agentHarness { return AgentHarnessTranscriptCodec.newID() }
        return agent == .openCode
            ? openCodeID("ses", milliseconds: Int64(now.timeIntervalSince1970 * 1000), descending: true)
            : UUID().uuidString.lowercased()
    }

    public static func decode(_ archive: ArchivedTranscript, requireReadableConversation: Bool = true) throws -> TransferConversation {
        let messages: [TransferConversation.Message]
        switch archive.format {
        case SessionTransferDocument.format: messages = try SessionTransferDocument(archive: archive).conversation.messages
        case HarnessTranscriptFormat.antigravitySessionV1: messages = try AntigravityTranscriptCodec.decode(archive).messages
        case HarnessTranscriptFormat.kiroSessionV1: messages = try KiroTranscriptCodec.decode(archive).messages
        case HarnessTranscriptFormat.junieSessionV1: messages = try JunieTranscriptCodec.decode(archive).messages
        case HarnessTranscriptFormat.agentHarnessSessionV1: messages = try AgentHarnessTranscriptCodec.decode(archive).messages
        case HarnessTranscriptFormat.claudeSessionV1: messages = try claude(archive)
        case HarnessTranscriptFormat.codexRolloutV1: messages = try codex(archive)
        case HarnessTranscriptFormat.openCodeExportV1, HarnessTranscriptFormat.openCodeExportV2: messages = try openCode(archive)
        default: throw SessionConversionError("This transcript format cannot be converted.")
        }
        let conversation = TransferConversation(messages: messages)
        if requireReadableConversation { try requireReadable(conversation) }
        return conversation
    }

    public static func requireReadable(_ conversation: TransferConversation) throws {
        guard conversation.messages.contains(where: { $0.role == "user" }), !conversation.messages.isEmpty else {
            throw SessionConversionError("The session has no readable conversation to continue.")
        }
    }

    /// Some native stores keep only integer milliseconds. Reject larger
    /// timestamp changes along with missing, reordered or altered content.
    ///
    /// Harnesses with native tools split or group a turn's blocks their own
    /// way, so an expected message matches either one message with its whole
    /// text (a destination that labels tools as text) or the same blocks, in
    /// order, each carried by a message with the same role and time. Tool ids
    /// compare in their portable form, the one native encoders write, and
    /// images as the placeholder a destination without images shows.
    public static func matchesReadableHistory(_ actual: TransferConversation, _ expected: TransferConversation) -> Bool {
        firstReadableDifference(actual, expected) == nil
    }

    /// The index of the first expected message the actual history does not
    /// carry as `matchesReadableHistory` reads it, `expected.messages.count`
    /// when the actual history has more, or nil when they match.
    static func firstReadableDifference(_ actual: TransferConversation, _ expected: TransferConversation) -> Int? {
        typealias Unit = (role: String, text: String, date: Date)
        func same(_ lhs: Unit, _ rhs: Unit) -> Bool {
            lhs.role == rhs.role && lhs.text == rhs.text && abs(lhs.date.timeIntervalSince(rhs.date)) < 0.001_001
        }
        func units(_ message: TransferConversation.Message) -> [Unit] {
            message.blocks.isEmpty ? [(message.role, message.text, message.date)]
                : message.blocks.map { (message.role, $0.withPortableID.text, message.date) }
        }
        let found = actual.messages.map { $0.foldingImages() }.flatMap(units)
        var cursor = 0
        for (index, message) in expected.messages.map({ $0.foldingImages() }).enumerated() {
            if cursor < found.count, same(found[cursor], (message.role, message.text, message.date)) {
                cursor += 1
                continue
            }
            let wanted = units(message)
            guard cursor + wanted.count <= found.count,
                  zip(found[cursor...], wanted).allSatisfy(same) else { return index }
            cursor += wanted.count
        }
        return cursor == found.count ? nil : expected.messages.count
    }
}
