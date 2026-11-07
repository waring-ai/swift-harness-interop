import Foundation

/// Minimal protobuf wire reader and writer for Antigravity trajectory blobs.
/// Unknown fields remain intact inside `fields` and round-trip through `data`.
public nonisolated struct AntigravityWire: Equatable, Sendable {
    public struct Field: Equatable, Sendable {
        public var number: Int
        public var wire: Int
        public var value: Data

        public init(number: Int, wire: Int, value: Data) {
            self.number = number
            self.wire = wire
            self.value = value
        }
    }

    public var fields: [Field] = []

    public init(_ fields: [Field] = []) {
        self.fields = fields
    }

    public init(_ data: Data) throws {
        var index = data.startIndex
        while index < data.endIndex {
            let tag = try Self.readVarint(data, from: &index)
            let number = Int(tag >> 3), wire = Int(tag & 7)
            guard number > 0 else { throw Self.invalid }
            switch wire {
            case 0:
                let start = index
                _ = try Self.readVarint(data, from: &index)
                fields.append(.init(number: number, wire: 0, value: Data(data[start..<index])))
            case 1:
                guard let end = data.index(index, offsetBy: 8, limitedBy: data.endIndex) else { throw Self.invalid }
                fields.append(.init(number: number, wire: 1, value: Data(data[index..<end])))
                index = end
            case 2:
                let count = Int(try Self.readVarint(data, from: &index))
                guard count >= 0, let end = data.index(index, offsetBy: count, limitedBy: data.endIndex) else { throw Self.invalid }
                fields.append(.init(number: number, wire: 2, value: Data(data[index..<end])))
                index = end
            case 5:
                guard let end = data.index(index, offsetBy: 4, limitedBy: data.endIndex) else { throw Self.invalid }
                fields.append(.init(number: number, wire: 5, value: Data(data[index..<end])))
                index = end
            default:
                throw Self.invalid
            }
        }
    }

    public var data: Data {
        var out = Data()
        for field in fields {
            out.append(Self.varint((UInt64(field.number) << 3) | UInt64(field.wire)))
            if field.wire == 2 { out.append(Self.varint(UInt64(field.value.count))) }
            out.append(field.value)
        }
        return out
    }

    public func bytes(_ number: Int) -> Data? {
        fields.first { $0.number == number && $0.wire == 2 }?.value
    }

    public func text(_ number: Int) -> String? {
        bytes(number).flatMap { String(data: $0, encoding: .utf8) }
    }

    public func integer(_ number: Int) -> UInt64? {
        guard let value = fields.first(where: { $0.number == number && $0.wire == 0 })?.value else { return nil }
        var index = value.startIndex
        return try? Self.readVarint(value, from: &index)
    }

    public func message(_ number: Int) -> AntigravityWire? {
        bytes(number).flatMap { try? AntigravityWire($0) }
    }

    public mutating func replace(_ number: Int, with data: Data) {
        fields.removeAll { $0.number == number }
        fields.append(.init(number: number, wire: 2, value: data))
    }

    public mutating func replace(_ number: Int, with text: String) {
        replace(number, with: Data(text.utf8))
    }

    public static func field(_ number: Int, integer: UInt64) -> Data {
        varint((UInt64(number) << 3) | 0) + varint(integer)
    }

    public static func field(_ number: Int, _ data: Data) -> Data {
        varint((UInt64(number) << 3) | 2) + varint(UInt64(data.count)) + data
    }

    public static func field(_ number: Int, _ text: String) -> Data {
        field(number, Data(text.utf8))
    }

    public static func timestamp(_ date: Date) -> Data {
        let whole = floor(date.timeIntervalSince1970)
        let seconds = UInt64(bitPattern: Int64(whole))
        let nanos = UInt64(max(0, Int64(((date.timeIntervalSince1970 - whole) * 1_000_000_000).rounded())))
        return (seconds == 0 ? Data() : field(1, integer: seconds)) + (nanos == 0 ? Data() : field(2, integer: nanos))
    }

    public var date: Date {
        let seconds = Double(Int64(bitPattern: integer(1) ?? 0))
        let nanos = Double(Int64(bitPattern: integer(2) ?? 0)) / 1_000_000_000
        return Date(timeIntervalSince1970: seconds + nanos)
    }

    public static let invalid = SessionConversionError("The Antigravity session database is unreadable.")

    private static func varint(_ value: UInt64) -> Data {
        var rest = value
        var out = Data()
        while rest >= 0x80 {
            out.append(UInt8((rest & 0x7f) | 0x80))
            rest >>= 7
        }
        out.append(UInt8(rest))
        return out
    }

    private static func readVarint(_ data: Data, from index: inout Data.Index) throws -> UInt64 {
        var result: UInt64 = 0, shift: UInt64 = 0
        while index < data.endIndex, shift < 64 {
            let byte = data[index]
            data.formIndex(after: &index)
            result |= UInt64(byte & 0x7f) << shift
            if byte & 0x80 == 0 { return result }
            shift += 7
        }
        throw invalid
    }
}

/// Rewrites only Antigravity trajectory/session identity fields while leaving
/// every other protobuf field and companion file untouched.
public nonisolated struct AntigravityClone {
    public let sessions: [String: String]
    public let trajectories: [String: String]
    public private(set) var steps: [String: String] = [:]

    public init(sessions: [String: String], trajectories: [String: String]) {
        self.sessions = sessions
        self.trajectories = trajectories
    }

    public mutating func stepID(_ old: String) -> String {
        if let existing = steps[old] { return existing }
        let replacement = UUID().uuidString.lowercased()
        steps[old] = replacement
        return replacement
    }

    public func trajectoryMetadata(_ data: Data, root: Bool) throws -> Data {
        var wire = try AntigravityWire(data)
        for index in wire.fields.indices where wire.fields[index].wire == 2 {
            let number = wire.fields[index].number
            guard let text = String(data: wire.fields[index].value, encoding: .utf8) else { continue }
            if number == 5, root { continue }
            if [5, 6].contains(number), let replacement = sessions[text] ?? trajectories[text] {
                wire.fields[index].value = Data(replacement.utf8)
            }
        }
        return wire.data
    }

    public mutating func stepMetadata(_ data: Data) throws -> Data {
        var wire = try AntigravityWire(data)
        for index in wire.fields.indices where wire.fields[index].wire == 2 {
            switch wire.fields[index].number {
            case 12:
                if let old = String(data: wire.fields[index].value, encoding: .utf8), UUID(uuidString: old) != nil {
                    wire.fields[index].value = Data(stepID(old).utf8)
                }
            case 20:
                wire.fields[index].value = try origin(wire.fields[index].value)
            default:
                break
            }
        }
        return wire.data
    }

    public mutating func step(_ data: Data) throws -> Data {
        var wire = try AntigravityWire(data)
        for index in wire.fields.indices where wire.fields[index].wire == 2 {
            switch wire.fields[index].number {
            case 5:
                wire.fields[index].value = try stepMetadata(wire.fields[index].value)
            case 28:
                wire.fields[index].value = try subagent(wire.fields[index].value)
            case 97:
                wire.fields[index].value = try sessionContainer(wire.fields[index].value)
            default:
                break
            }
        }
        return wire.data
    }

    public func reference(_ data: Data) throws -> Data {
        var wire = try AntigravityWire(data)
        for index in wire.fields.indices where wire.fields[index].number == 1 && wire.fields[index].wire == 2 {
            wire.fields[index].value = try origin(wire.fields[index].value)
        }
        return wire.data
    }

    public mutating func generator(_ data: Data) throws -> Data {
        var wire = try AntigravityWire(data)
        for index in wire.fields.indices where wire.fields[index].number == 2 && wire.fields[index].wire == 2 {
            wire.fields[index].value = try promptMetadata(wire.fields[index].value)
        }
        return wire.data
    }

    public func executor(_ data: Data) throws -> Data {
        var wire = try AntigravityWire(data)
        for index in wire.fields.indices where wire.fields[index].number == 4 && wire.fields[index].wire == 2 {
            wire.fields[index].value = try origin(wire.fields[index].value)
        }
        return wire.data
    }

    private func origin(_ data: Data) throws -> Data {
        var wire = try AntigravityWire(data)
        for index in wire.fields.indices where wire.fields[index].wire == 2 {
            guard let text = String(data: wire.fields[index].value, encoding: .utf8) else { continue }
            if wire.fields[index].number == 1, let trajectory = trajectories[text] {
                wire.fields[index].value = Data(trajectory.utf8)
            } else if wire.fields[index].number == 4, let session = sessions[text] {
                wire.fields[index].value = Data(session.utf8)
            }
        }
        return wire.data
    }

    private func subagent(_ data: Data) throws -> Data {
        var wire = try AntigravityWire(data)
        for index in wire.fields.indices where wire.fields[index].number == 1 && wire.fields[index].wire == 2 {
            if let old = String(data: wire.fields[index].value, encoding: .utf8),
               let replacement = sessions[old] ?? trajectories[old] {
                wire.fields[index].value = Data(replacement.utf8)
            }
        }
        return wire.data
    }

    private func sessionContainer(_ data: Data) throws -> Data {
        var wire = try AntigravityWire(data)
        for index in wire.fields.indices where wire.fields[index].number == 1 && wire.fields[index].wire == 2 {
            var nested = try AntigravityWire(wire.fields[index].value)
            for inner in nested.fields.indices where nested.fields[inner].number == 1 && nested.fields[inner].wire == 2 {
                if let old = String(data: nested.fields[inner].value, encoding: .utf8), let session = sessions[old] {
                    nested.fields[inner].value = Data(session.utf8)
                }
            }
            wire.fields[index].value = nested.data
        }
        return wire.data
    }

    private mutating func promptMetadata(_ data: Data) throws -> Data {
        var wire = try AntigravityWire(data)
        for index in wire.fields.indices where wire.fields[index].wire == 2 {
            guard let old = String(data: wire.fields[index].value, encoding: .utf8) else { continue }
            if wire.fields[index].number == 7, let replacement = sessions[old] ?? trajectories[old] {
                wire.fields[index].value = Data(replacement.utf8)
            } else if wire.fields[index].number == 8, let replacement = steps[old] {
                wire.fields[index].value = Data(replacement.utf8)
            }
        }
        return wire.data
    }
}
