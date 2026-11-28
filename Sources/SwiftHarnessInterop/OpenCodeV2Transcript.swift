import Foundation

/// Adapts OpenCode v2's typed session messages to the readable message/part shape
/// consumed by the transcript reader. No native data is rewritten.
public nonisolated enum OpenCodeV2Transcript {
    /// V2's importer rejects the v1 export schema. Keep the archived bytes
    /// intact and import its portable history under the original session ID.
    /// Tool calls become historical text, so old tool protocols cannot run.
    public static func migratedImport(_ data: Data, directory: String?) throws -> Data? {
        guard let export = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let messages = export["messages"] as? [[String: Any]],
              messages.contains(where: { $0["info"] != nil }) else { return nil }
        guard let header = export["info"] as? [String: Any], let id = header["id"] as? String else {
            throw SessionConversionError("The legacy OpenCode archive has no session identity.")
        }
        let model = messages.reversed().compactMap { row -> String? in
            guard let info = row["info"] as? [String: Any] else { return nil }
            let reference = info["model"] as? [String: Any] ?? info
            guard let provider = reference["providerID"] as? String, let model = reference["modelID"] as? String else { return nil }
            return provider + "/" + model
        }.first
        let archive = ArchivedTranscript(
            format: HarnessTranscriptFormat.openCodeExportV1,
            agentSessionID: id,
            files: [.init(path: "\(id).json", data: data)]
        )
        let converted = try SessionConversion.encode(
            SessionConversion.decode(archive),
            for: .openCode,
            sessionID: id,
            directory: directory ?? header["directory"] as? String ?? "/",
            title: header["title"] as? String ?? "Restored conversation",
            model: model,
            openCodeFormat: HarnessTranscriptFormat.openCodeExportV2
        )
        return converted.files[0].data
    }

    public static func info(_ message: [String: Any]) -> [String: Any] {
        var info = message
        info["role"] = message["type"]
        if let model = message["model"] as? [String: Any] {
            info["providerID"] = model["providerID"]
            info["modelID"] = model["id"]
        }
        return info
    }

    public static func parts(_ message: [String: Any]) -> [[String: Any]] {
        if message["type"] as? String == "user" {
            var parts: [[String: Any]] = []
            if let text = message["text"] as? String { parts.append(["type": "text", "text": text]) }
            if let content = message["content"] as? [[String: Any]] { parts += content }
            parts += (message["files"] as? [[String: Any]] ?? []).map { file in
                var part = file; part["type"] = "file"; return part
            }
            return parts
        }
        return (message["content"] as? [[String: Any]] ?? []).map { part in
            guard part["type"] as? String == "tool" else { return part }
            var result = part
            result["tool"] = part["name"] ?? part["tool"]
            result["callID"] = part["id"] ?? part["callID"]
            var state = part["state"] as? [String: Any] ?? [:]
            if let content = state["content"] as? [[String: Any]] {
                let images = content.filter { SessionConversion.imageBlock($0) != nil }
                if !images.isEmpty { state["attachments"] = images }
                state["output"] = content.filter { SessionConversion.imageBlock($0) == nil }.compactMap { item -> String? in
                    if item["type"] as? String == "text" { return item["text"] as? String }
                    if item["type"] as? String == "reasoning" { return nil }
                    return "[Attachment omitted: \(item["filename"] as? String ?? item["type"] as? String ?? "file")]"
                }.joined(separator: "\n")
            } else if state["output"] == nil, let content = state["content"] as? String {
                state["output"] = content
            }
            if let error = state["error"] as? [String: Any] {
                state["error"] = error["message"] as? String ?? error["error"] as? String ?? "Error"
            }
            let time = part["time"] as? [String: Any] ?? [:]
            var legacyTime: [String: Any] = [:]
            legacyTime["start"] = time["ran"] ?? time["created"]
            legacyTime["end"] = time["completed"]
            state["time"] = legacyTime
            result["state"] = state
            return result
        }
    }
}
