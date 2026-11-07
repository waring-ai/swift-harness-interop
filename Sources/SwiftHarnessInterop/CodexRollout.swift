import Darwin
import Foundation

/// Pure wire helpers for OpenAI Codex (`codex-rollout-v1`) JSONL and `.jsonl.zst` rollout files.
public nonisolated enum CodexRollout {
    public static func matchesFile(_ name: String, sessionID: String) -> Bool {
        name.hasPrefix("rollout-") && name.contains(sessionID)
            && (name.hasSuffix(".jsonl") || name.hasSuffix(".jsonl.zst"))
    }

    public static func decodeIfNeeded(_ data: Data, path: String) -> Data? {
        path.hasSuffix(".zst") ? decodeCompressed(data) : data
    }

    public static func decodeCompressed(_ data: Data) -> Data? {
        guard data.starts(with: [0x28, 0xb5, 0x2f, 0xfd]) else { return nil }
        guard let zstd = ["/opt/homebrew/bin/zstd", "/usr/local/bin/zstd", "/usr/bin/zstd"]
            .first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
            return nil
        }
        let process = Process()
        let input = Pipe()
        let output = Pipe()
        let limit = 64 * 1024 * 1024
        process.executableURL = URL(fileURLWithPath: zstd)
        process.arguments = ["-d", "-q", "-c"]
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return nil }
        let inputWriter = input.fileHandleForWriting
        let dataCopy = data
        DispatchQueue.global(qos: .userInitiated).async {
            try? inputWriter.write(contentsOf: dataCopy)
            try? inputWriter.close()
        }
        var decoded = Data()
        while true {
            let chunk = output.fileHandleForReading.availableData
            if chunk.isEmpty { break }
            decoded.append(chunk)
            if decoded.count > limit {
                process.terminate()
                process.waitUntilExit()
                return nil
            }
        }
        process.waitUntilExit()
        return process.terminationStatus == 0 ? decoded : nil
    }
}
