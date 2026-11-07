import CryptoKit
import Foundation

/// The common session is a lossless container, not just the readable history.
/// Keep native records, binary companions and unknown extensions untouched.
/// Only `conversation` is eligible to become destination model context.
public nonisolated struct SessionTransferDocument: Codable, Equatable, Sendable {
    public static let format = "kando.session.v1"
    public static let schema = "kando.session"
    public static let version = 1
    public static let filePath = "session.json"

    public var schema: String { Self.schema }
    public var version: Int { Self.version }
    public let native: ArchivedTranscript
    public let conversation: TransferConversation
    public let nativeSHA256: String
    public let conversationSHA256: String

    public init(native: ArchivedTranscript) throws {
        try Self.validateNative(native)
        self.native = native
        conversation = try SessionConversion.decode(native, requireReadableConversation: false)
        nativeSHA256 = try Self.digest(native)
        conversationSHA256 = try Self.digest(conversation)
    }

    private enum CodingKeys: String, CodingKey {
        case schema, version, native, conversation, nativeSHA256, conversationSHA256
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        guard try values.decode(String.self, forKey: .schema) == Self.schema,
              try values.decode(Int.self, forKey: .version) == Self.version else {
            throw SessionConversionError("This common session version is not supported.")
        }
        native = try values.decode(ArchivedTranscript.self, forKey: .native)
        try Self.validateNative(native)
        nativeSHA256 = try values.decode(String.self, forKey: .nativeSHA256)
        guard nativeSHA256 == (try Self.digest(native)) else {
            throw SessionConversionError("The common session's native data failed its integrity check.")
        }
        conversation = try values.decode(TransferConversation.self, forKey: .conversation)
        conversationSHA256 = try values.decode(String.self, forKey: .conversationSHA256)
        guard conversationSHA256 == (try Self.digest(conversation)) else {
            throw SessionConversionError("The common session's conversation failed its integrity check.")
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(Self.schema, forKey: .schema)
        try values.encode(Self.version, forKey: .version)
        try values.encode(native, forKey: .native)
        try values.encode(conversation, forKey: .conversation)
        try values.encode(nativeSHA256, forKey: .nativeSHA256)
        try values.encode(conversationSHA256, forKey: .conversationSHA256)
    }

    public func archive() throws -> ArchivedTranscript {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return .init(
            format: Self.format,
            agentSessionID: native.agentSessionID,
            files: [.init(path: Self.filePath, data: try encoder.encode(self))]
        )
    }

    public func archived() throws -> ArchivedTranscript {
        try archive()
    }

    public init(archive: ArchivedTranscript) throws {
        guard archive.format == Self.format, archive.files.count == 1,
              let file = archive.files.first, file.path == Self.filePath else {
            throw SessionConversionError("The common session document is incomplete.")
        }
        self = try JSONDecoder().decode(Self.self, from: file.data)
        guard archive.agentSessionID == native.agentSessionID else {
            throw SessionConversionError("The common session identity does not match its native data.")
        }
    }

    private static func digest<Value: Encodable>(_ value: Value) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return SHA256.hash(data: try encoder.encode(value)).map { String(format: "%02x", $0) }.joined()
    }

    private static func validateNative(_ archive: ArchivedTranscript) throws {
        guard SessionConversion.agent(forFormat: archive.format) != nil else {
            throw SessionConversionError("The common session has an unsupported native format.")
        }
        var paths: Set<String> = []
        for file in archive.files {
            let components = file.path.split(separator: "/", omittingEmptySubsequences: false)
            guard !components.isEmpty, !components.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }),
                  !file.path.contains("\0"), paths.insert(file.path).inserted else {
                throw SessionConversionError("The common session contains an invalid or duplicate native file path.")
            }
        }
    }
}
