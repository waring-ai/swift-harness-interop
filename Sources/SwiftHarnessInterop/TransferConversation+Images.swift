import Foundation

extension TransferConversation.Block {
    /// What a destination without images shows in an image's place.
    public static let imagePlaceholder = "[Attachment omitted: image]"

    public var isImage: Bool {
        if case .image = self { return true }
        return false
    }

    public var isTool: Bool {
        switch self {
        case .toolUse, .toolResult: return true
        case .text, .image: return false
        }
    }

    /// Images in the order every destination can hold them: a result's
    /// images stay directly after it, and the message's own images follow its
    /// other blocks, as Claude places a pasted image after the prompt.
    static func canonicalImageOrder(_ blocks: [Self]) -> [Self] {
        var ordered: [Self] = [], trailing: [Self] = []
        var attached = false
        for block in blocks {
            switch block {
            case .image: if attached { ordered.append(block) } else { trailing.append(block) }
            case .toolResult: ordered.append(block); attached = true
            case .text, .toolUse: ordered.append(block); attached = false
            }
        }
        return ordered + trailing
    }

    /// An image from a `data:` URL, as Codex, Kiro and OpenCode reference them.
    static func image(dataURL: String) -> Self? {
        guard dataURL.hasPrefix("data:"), let comma = dataURL.firstIndex(of: ",") else { return nil }
        let header = dataURL[dataURL.index(dataURL.startIndex, offsetBy: 5)..<comma]
        guard header.hasSuffix(";base64") else { return nil }
        let mediaType = String(header.dropLast(";base64".count))
        guard mediaType.hasPrefix("image/") else { return nil }
        return .image(mediaType: mediaType, data: String(dataURL[dataURL.index(after: comma)...]))
    }
}

extension TransferConversation.Block {
    /// The blocks with images replaced by placeholders: a result's image
    /// joins the result's text, any other becomes a text block.
    static func folding(_ blocks: [Self], keeping kept: Set<Int> = []) -> [Self] {
        let placeholder = imagePlaceholder
        var folded: [Self] = []
        for (index, block) in blocks.enumerated() {
            guard block.isImage, !kept.contains(index) else {
                folded.append(block)
                continue
            }
            if case .toolResult(let id, let text, let isError)? = folded.last {
                folded[folded.count - 1] = .toolResult(
                    id: id, text: text.isEmpty ? placeholder : text + "\n\n" + placeholder, isError: isError
                )
            } else {
                folded.append(.text(placeholder))
            }
        }
        return folded
    }

    /// A message's text for these blocks, which reads the same whether or
    /// not its destination shows the images.
    static func readableText(_ blocks: [Self], separator: String = "\n\n") -> String {
        folding(blocks).map(\.text).joined(separator: separator)
    }
}

extension TransferConversation.Message {
    /// The message with images replaced by placeholders, as a destination
    /// without images holds it; a message left with only text keeps its text
    /// and no blocks.
    /// `kept` names the blocks, by index, that stay images.
    public func foldingImages(keeping kept: Set<Int> = []) -> Self {
        guard blocks.contains(where: \.isImage) else { return self }
        let folded = TransferConversation.Block.folding(blocks, keeping: kept)
        let structured = folded.contains { $0.isTool || $0.isImage }
        return .init(role: role, text: text, date: date, blocks: structured ? folded : [])
    }
}

extension TransferConversation {
    /// Every image, in order, by content.
    var images: [String] {
        messages.flatMap { message in
            message.blocks.compactMap { block -> String? in
                guard case .image(let mediaType, let data) = block else { return nil }
                return mediaType + ";" + data
            }
        }
    }

    /// Keeps the latest images that every image-capable model API accepts in
    /// one request, and folds the rest into placeholders. Claude takes at
    /// most 20 images of 8000 pixels a side before it tightens its limits,
    /// Bedrock 3.75 MB each, and Claude 32 MB for the whole request.
    func keepingPortableImages(count limit: Int = 20, bytes budget: Int = 20_000_000) -> Self {
        let supported: Set<String> = ["image/png", "image/jpeg", "image/gif", "image/webp"]
        var kept: [Int: Set<Int>] = [:], count = 0, used = 0
        search: for (position, message) in messages.enumerated().reversed() {
            for (index, block) in message.blocks.enumerated().reversed() {
                guard count < limit else { break search }
                guard case .image(let mediaType, let data) = block, supported.contains(mediaType),
                      data.utf8.count <= 5_000_000, used + data.utf8.count <= budget,
                      let pixels = Data(base64Encoded: data), ImageSize.fits(pixels, within: 8000) else { continue }
                kept[position, default: []].insert(index)
                count += 1
                used += data.utf8.count
            }
        }
        return .init(messages: messages.enumerated().map { $1.foldingImages(keeping: kept[$0] ?? []) })
    }
}

/// Reads an image's pixel size from its header.
enum ImageSize {
    /// Unknown formats pass: the media type check already limits what reaches here.
    static func fits(_ data: Data, within limit: Int) -> Bool {
        guard let (width, height) = size(data) else { return true }
        return width <= limit && height <= limit
    }

    static func size(_ data: Data) -> (Int, Int)? {
        let bytes = [UInt8](data.prefix(64 * 1024))
        func be16(_ i: Int) -> Int { Int(bytes[i]) << 8 | Int(bytes[i + 1]) }
        func be32(_ i: Int) -> Int { be16(i) << 16 | be16(i + 2) }
        if bytes.count >= 24, bytes.starts(with: [0x89, 0x50, 0x4E, 0x47]) { return (be32(16), be32(20)) }
        if bytes.count >= 10, bytes.starts(with: Array("GIF".utf8)) {
            return (Int(bytes[6]) | Int(bytes[7]) << 8, Int(bytes[8]) | Int(bytes[9]) << 8)
        }
        guard bytes.count > 4, bytes[0] == 0xFF, bytes[1] == 0xD8 else { return nil }
        var index = 2
        while index + 9 < bytes.count, bytes[index] == 0xFF {
            let marker = bytes[index + 1]
            if (0xC0...0xCF).contains(marker), ![0xC4, 0xC8, 0xCC].contains(marker) {
                return (be16(index + 7), be16(index + 5))
            }
            index += 2 + be16(index + 2)
        }
        return nil
    }
}
