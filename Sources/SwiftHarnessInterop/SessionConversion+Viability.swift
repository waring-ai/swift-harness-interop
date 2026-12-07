import Foundation

/// What a conversation gives up when it continues in another harness.
///
/// Only losses known from the conversation and the destination before encoding
/// are listed. Tool history a destination cannot hold natively falls back to
/// labelled text, and that is only found while encoding.
public nonisolated enum ConversionLoss: String, Codable, CaseIterable, Sendable {
    /// The destination shows no images, so every image becomes a placeholder.
    case images
    /// The destination shows images, but not all of these: the earliest, or
    /// any too large or in an unsupported format, become placeholders.
    case someImages
}

/// Whether a transcript can continue as a conversation in a harness.
public nonisolated enum ConversionViability: Equatable, Sendable {
    case viable(losses: Set<ConversionLoss>)
    case unavailable(reason: String)

    public var isViable: Bool {
        if case .viable = self { return true }
        return false
    }
}

extension SessionConversion {
    /// Reads the transcript once and judges it against each target.
    ///
    /// This is a preview of `restore`, not a promise: the transcript can change
    /// before it is converted, so a conversion still checks what it wrote.
    /// `openCodeFormat` is the export format the OpenCode target would take.
    public static func viability(
        of native: ArchivedTranscript,
        to targets: [HarnessAgent] = HarnessAgent.allCases,
        openCodeFormat: String = HarnessTranscriptFormat.openCodeExportV1
    ) -> [HarnessAgent: ConversionViability] {
        let verdicts: [(HarnessAgent, ConversionViability)]
        do {
            let conversation = try readableConversation(native)
            verdicts = targets.map { ($0, viability(of: conversation, to: $0, openCodeFormat: openCodeFormat)) }
        } catch {
            let reason = (error as? LocalizedError)?.errorDescription ?? "The transcript could not be read."
            verdicts = targets.map { ($0, .unavailable(reason: reason)) }
        }
        return Dictionary(verdicts) { first, _ in first }
    }

    /// Reads the transcript and judges it against one target.
    public static func viability(
        of native: ArchivedTranscript,
        to target: HarnessAgent,
        openCodeFormat: String = HarnessTranscriptFormat.openCodeExportV1
    ) -> ConversionViability {
        do {
            return viability(of: try readableConversation(native), to: target, openCodeFormat: openCodeFormat)
        } catch {
            return .unavailable(reason: (error as? LocalizedError)?.errorDescription ?? "The transcript could not be read.")
        }
    }

    // MARK: - Helpers

    /// The conversation `restore` would write, read the way a transfer reads it.
    private static func readableConversation(_ native: ArchivedTranscript) throws -> TransferConversation {
        let document = native.format == SessionTransferDocument.format
            ? try SessionTransferDocument(archive: native)
            : try SessionTransferDocument(native: native)
        try requireReadable(document.conversation)
        return document.conversation
    }

    /// A readable conversation always continues; what varies is which of
    /// its images the target can show.
    static func viability(
        of conversation: TransferConversation,
        to target: HarnessAgent,
        openCodeFormat: String
    ) -> ConversionViability {
        let images = conversation.images.count
        guard images > 0 else { return .viable(losses: []) }
        guard holdsImages(target, openCodeFormat: openCodeFormat) else { return .viable(losses: [.images]) }
        let kept = conversation.keepingPortableImages().images.count
        return .viable(losses: kept < images ? [.someImages] : [])
    }
}
