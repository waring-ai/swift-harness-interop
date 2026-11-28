import CryptoKit
import Foundation

public nonisolated enum KiroTranscript {
    public struct Entry: Sendable {
        public var step: Int
        public var messageID: String
        public var message: TransferConversation.Message
        public var transfer: TransferPart? = nil

        public init(step: Int, messageID: String, message: TransferConversation.Message, transfer: TransferPart? = nil) {
            self.step = step
            self.messageID = messageID
            self.message = message
            self.transfer = transfer
        }
    }

    public struct TransferPart: Sendable {
        public var ordinal: Int
        public var index: Int
        public var count: Int
        public var role: String
        public var structured: Bool
        public var separator: String
        public var referenceDate: Double?
        public var input: String?
        public var fallback: TransferConversation.Block?
        public var originalText: String?
        public var blocksSHA256: String?
        /// The record carries only images; its empty prompt is not a block.
        public var imageOnly = false
        /// The result's text is the note written for an image-only result.
        public var imageNote = false

        public init?(_ value: Any?) {
            guard let value = value as? [String: Any], let ordinal = value["ordinal"] as? Int, ordinal >= 0,
                  let index = value["part"] as? Int, let count = value["parts"] as? Int,
                  index >= 0, index < count, let role = value["role"] as? String,
                  ["user", "assistant"].contains(role), let structured = value["structured"] as? Bool,
                  let separator = value["separator"] as? String, ["\n", "\n\n"].contains(separator) else { return nil }
            self.ordinal = ordinal; self.index = index; self.count = count
            self.role = role; self.structured = structured; self.separator = separator
            referenceDate = value["referenceDate"] as? Double
            input = value["input"] as? String
            originalText = value["originalText"] as? String
            blocksSHA256 = value["blocksSHA256"] as? String
            imageOnly = value["imageOnly"] as? Bool == true
            imageNote = value["imageNote"] as? Bool == true
            if let block = value["fallbackBlock"], let data = try? JSONSerialization.data(withJSONObject: block) {
                fallback = try? JSONDecoder().decode(TransferConversation.Block.self, from: data)
            }
        }
    }

    /// The content of a result that returned only images.
    static let imageResultNote = "The tool returned the image that follows."

    public static func toolInput(_ text: String) -> [String: Any] {
        (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any] ?? ["input": text]
    }

    public static func fingerprint(_ blocks: [TransferConversation.Block]) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return SHA256.hash(data: try encoder.encode(blocks)).map { String(format: "%02x", $0) }.joined()
    }

    public static func json(_ value: Any) -> String {
        if let text = value as? String { return text }
        return (try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .fragmentsAllowed]))
            .map { String(decoding: $0, as: UTF8.self) } ?? ""
    }

    public static func decode(_ data: Data, sessionDirectory: URL? = nil) throws -> [TransferConversation.Message] {
        try entries(data, sessionDirectory: sessionDirectory).map(\.message)
    }

    public static func entries(_ data: Data, sessionDirectory: URL? = nil) throws -> [Entry] {
        var result: [Entry] = []
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        for (index, line) in data.split(separator: 10).enumerated() {
            guard let row = try JSONSerialization.jsonObject(with: Data(line)) as? [String: Any],
                  let payload = row["payload"] as? [String: Any] else {
                throw SessionConversionError("The Kiro transcript contains an incomplete record.")
            }
            let id = (row["id"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "msg-\(index)"
            let transfer = TransferPart(row["kandoTransfer"])
            let date: Date
            if let original = transfer?.referenceDate, original.isFinite,
               formatter.string(from: Date(timeIntervalSinceReferenceDate: original)) == row["timestamp"] as? String {
                date = Date(timeIntervalSinceReferenceDate: original)
            } else {
                date = (row["timestamp"] as? String).flatMap(HarnessDate.parse) ?? .distantPast
            }
            let previousCount = result.count
            let images = (payload["images"] as? [[String: Any]] ?? []).compactMap { image -> TransferConversation.Block? in
                if let uri = image["uri"] as? String { return .image(dataURL: uri) }
                guard let mediaType = image["mimeType"] as? String, let data = image["data"] as? String else { return nil }
                return .image(mediaType: mediaType, data: data)
            }
            switch payload["type"] as? String {
            case "user":
                let source = payload["source"] as? String ?? "chat"
                let content = payload["content"] as? String ?? ""
                if source == "hook" { continue }
                if transfer == nil, payload["source"] == nil,
                   content.range(of: #"^\s*\[notification/(info|success|warning|error)\]"#, options: .regularExpression) != nil {
                    continue
                }
                if !images.isEmpty {
                    let blocks = (transfer?.imageOnly == true ? [] : [.text(content)]) + images
                    let message = TransferConversation.Message(
                        role: "user", text: TransferConversation.Block.readableText(blocks, separator: "\n\n"), date: date, blocks: blocks)
                    result.append(.init(step: index, messageID: id, message: message))
                } else if !content.isEmpty || transfer != nil {
                    result.append(.init(step: index, messageID: id, message: .init(role: "user", text: content, date: date)))
                }
            case "assistant":
                if payload["operationType"] as? String == "Reasoning" { continue }
                let content = payload["content"] as? String ?? ""
                if !content.isEmpty || transfer != nil {
                    result.append(.init(step: index, messageID: id, message: .init(role: "assistant", text: content, date: date)))
                }
            case "tool_call":
                let callID = (payload["toolCallId"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? id
                let name = (payload["toolName"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "tool"
                let nativeInput = json(payload["args"] ?? [:])
                let input = transfer?.input.flatMap { json(toolInput($0)) == nativeInput ? $0 : nil } ?? nativeInput
                let block = TransferConversation.Block.toolUse(id: callID, name: name, input: input)
                result.append(.init(step: index, messageID: id, message: .init(role: "assistant", text: block.text, date: date, blocks: [block])))
            case "tool_result":
                let callID = (payload["toolCallId"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? id
                var text = payload["content"] as? String ?? ""
                if let sessionDirectory, let range = text.range(of: "tool-outputs/") {
                    let tail = text[range.upperBound...]
                    let nameEnd = tail.firstIndex(where: { $0.isWhitespace || ")]\"'".contains($0) }) ?? tail.endIndex
                    let filename = String(tail[..<nameEnd])
                    if !filename.isEmpty, !filename.contains("/"), filename != ".", filename != ".." {
                        let outputsRoot = sessionDirectory.appendingPathComponent("tool-outputs").resolvingSymlinksInPath()
                        let rawFileURL = sessionDirectory.appendingPathComponent("tool-outputs").appendingPathComponent(filename)
                        let resolvedURL = rawFileURL.resolvingSymlinksInPath()
                        if (try? rawFileURL.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) != true,
                           resolvedURL.path.hasPrefix(outputsRoot.path + "/"),
                           let full = try? String(contentsOf: resolvedURL, encoding: .utf8) {
                            text = full
                        }
                    }
                }
                if transfer?.imageNote == true, text == imageResultNote { text = "" }
                let isError = (payload["success"] as? Bool) == false
                let blocks = [TransferConversation.Block.toolResult(id: callID, text: text, isError: isError)] + images
                let message = TransferConversation.Message(
                    role: "user", text: TransferConversation.Block.readableText(blocks, separator: "\n\n"), date: date, blocks: blocks)
                result.append(.init(step: index, messageID: id, message: message))
            case "tombstone":
                if payload["kind"] as? String == "checkpoint_revert",
                   let fromID = payload["effectiveFromMessageId"] as? String,
                   let start = result.firstIndex(where: { $0.messageID == fromID }) {
                    result.removeSubrange(start...)
                }
            default:
                break
            }
            if result.count == previousCount + 1 {
                let last = result.count - 1
                result[last].transfer = transfer
                if let fallback = transfer?.fallback, result[last].message.blocks.isEmpty,
                   result[last].message.text == fallback.text {
                    result[last].message.blocks = [fallback]
                } else if let fallback = transfer?.fallback, case .text(fallback.text)? = result[last].message.blocks.first {
                    result[last].message.blocks[0] = fallback
                }
            }
        }
        return regroup(result)
    }

    private static func regroup(_ entries: [Entry]) -> [Entry] {
        var result: [Entry] = []
        var cursor = 0
        while cursor < entries.count {
            var first = entries[cursor]
            guard let part = first.transfer, part.count <= entries.count - cursor else {
                first.transfer = nil
                result.append(first); cursor += 1; continue
            }
            let group = Array(entries[cursor..<(cursor + part.count)])
            let indexes = group.compactMap { $0.transfer?.index }.sorted()
            guard indexes == Array(0..<part.count), group.allSatisfy({ entry in
                guard let metadata = entry.transfer else { return false }
                return metadata.ordinal == part.ordinal && metadata.count == part.count
                    && metadata.structured == part.structured && metadata.separator == part.separator
                    && metadata.role == part.role && entry.message.role == part.role
                    && entry.message.date == first.message.date
            }) else {
                first.transfer = nil
                result.append(first); cursor += 1; continue
            }
            let ordered = group.sorted { $0.transfer!.index < $1.transfer!.index }
            let blocks = ordered.flatMap { $0.message.blocks.isEmpty ? [.text($0.message.text)] : $0.message.blocks }
            var text = TransferConversation.Block.readableText(blocks, separator: part.separator)
            if let metadata = ordered.first?.transfer, let original = metadata.originalText,
               let fingerprint = try? fingerprint(blocks), metadata.blocksSHA256 == fingerprint {
                text = original
            }
            var combined = first
            combined.message = .init(role: part.role, text: text, date: first.message.date,
                                     blocks: part.structured ? blocks : [])
            result.append(combined)
            cursor += part.count
        }
        return result.sorted {
            let lhs = $0.transfer?.ordinal ?? $0.step, rhs = $1.transfer?.ordinal ?? $1.step
            return lhs == rhs ? $0.step < $1.step : lhs < rhs
        }
    }
}
