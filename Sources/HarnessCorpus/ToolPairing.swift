import SwiftHarnessInterop

/// How a decoded history's tool calls line up with their results.
///
/// A call without a result is only a loss when the model went on as if it had
/// one. A call the person cut off, or the last one in a session still running,
/// was never answered in the native transcript either.
struct ToolPairing {
    /// Calls the model moved past without a result.
    private(set) var lost: [String] = []
    /// Calls followed only by the person's next message, or by nothing.
    private(set) var interrupted: [String] = []
    /// Results that come before their call.
    private(set) var early: [String] = []
    /// Results whose call is not in the history.
    private(set) var orphaned: [String] = []
    private(set) var calls = 0

    init(_ messages: [TransferConversation.Message]) {
        var callIndex: [String: Int] = [:]
        var resultIndex: [String: Int] = [:]
        for (index, message) in messages.enumerated() {
            for block in message.blocks {
                switch block {
                case .toolUse(let id, _, _): callIndex[id] = callIndex[id] ?? index
                case .toolResult(let id, _, _): resultIndex[id] = resultIndex[id] ?? index
                case .text, .image: break
                }
            }
        }
        calls = callIndex.count
        for (id, index) in resultIndex {
            guard let call = callIndex[id] else {
                orphaned.append(id)
                continue
            }
            if index < call { early.append(id) }
        }
        for (id, index) in callIndex.sorted(by: { $0.value < $1.value }) where resultIndex[id] == nil {
            if Self.modelContinued(after: index, in: messages) { lost.append(id) } else { interrupted.append(id) }
        }
    }

    /// Whether the model spoke again before the person did. Calls sent in the
    /// same turn, and their results, are part of the same step.
    private static func modelContinued(after index: Int, in messages: [TransferConversation.Message]) -> Bool {
        var sawResult = false
        for message in messages.dropFirst(index + 1) {
            let isCallOnly = !message.blocks.isEmpty && message.blocks.allSatisfy {
                if case .toolUse = $0 { return true }
                return false
            }
            let hasResult = message.blocks.contains {
                if case .toolResult = $0 { return true }
                return false
            }
            switch message.role {
            case "assistant":
                if isCallOnly && !sawResult { continue }
                return true
            default:
                if hasResult {
                    sawResult = true
                    continue
                }
                return false
            }
        }
        return false
    }
}
