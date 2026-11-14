import Foundation

/// The small protobuf wire subset used by agy 1.3.4's native SQLite store.
/// Unknown fields are retained verbatim; interpretation is deliberately limited
/// to the versioned trajectory and message fields we have native captures for.
public nonisolated struct AntigravityWire: Equatable, Sendable {
    public struct Field: Equatable, Sendable {
        public var number: Int
        public var wire: UInt64
        public var value: Data
        /// The field's original encoding, so untouched fields round-trip byte for byte.
        public var raw: Data
    }
    public var fields: [Field]

    public init(_ data: Data) throws {
        let bytes = [UInt8](data)
        var offset = 0
        func varint() throws -> UInt64 {
            var value: UInt64 = 0
            for shift in stride(from: 0, through: 63, by: 7) {
                guard offset < bytes.count else { throw Self.invalid }
                let byte = bytes[offset]; offset += 1
                if shift == 63 && byte > 1 { throw Self.invalid }
                value |= UInt64(byte & 127) << shift
                if byte < 128 { return value }
            }
            throw Self.invalid
        }
        var result: [Field] = []
        while offset < bytes.count {
            let start = offset, tag = try varint(), wire = tag & 7
            guard tag >> 3 > 0, tag >> 3 <= 536_870_911 else { throw Self.invalid }
            let value: Data
            switch wire {
            case 0:
                let begin = offset; _ = try varint(); value = Data(bytes[begin..<offset])
            case 1, 2, 5:
                let length = wire == 2 ? try varint() : (wire == 1 ? 8 : 4)
                guard length <= UInt64(bytes.count - offset) else { throw Self.invalid }
                value = Data(bytes[offset..<(offset + Int(length))]); offset += Int(length)
            default: throw Self.invalid
            }
            result.append(.init(number: Int(tag >> 3), wire: wire, value: value, raw: Data(bytes[start..<offset])))
        }
        fields = result
    }

    public static var invalid: SessionConversionError { .init("Invalid Antigravity native record.") }
    public var data: Data { fields.reduce(into: Data()) { $0.append($1.raw) } }
    public func bytes(_ number: Int) -> Data? { fields.last { $0.number == number && $0.wire == 2 }?.value }
    public func text(_ number: Int) -> String? { bytes(number).flatMap { String(data: $0, encoding: .utf8) } }
    public func message(_ number: Int) -> Self? { bytes(number).flatMap { try? Self($0) } }
    public func integer(_ number: Int) -> UInt64? {
        guard let field = fields.last(where: { $0.number == number && $0.wire == 0 }) else { return nil }
        return field.value.enumerated().reduce(UInt64(0)) { $0 | (UInt64($1.element & 127) << ($1.offset * 7)) }
    }
    public mutating func replace(_ number: Int, with data: Data?) {
        fields.removeAll { $0.number == number }
        if let data, let replacement = try? Self(Self.field(number, data)) { fields += replacement.fields }
    }
    public mutating func mapMessages(_ number: Int, _ transform: (Data) throws -> Data) throws {
        for index in fields.indices where fields[index].number == number && fields[index].wire == 2 {
            let value = try transform(fields[index].value)
            fields[index].value = value; fields[index].raw = Self.field(number, value)
        }
    }
    public static func varint(_ value: UInt64) -> Data {
        var n = value, result = Data()
        while n > 127 { result.append(UInt8(n & 127) | 128); n >>= 7 }
        result.append(UInt8(n)); return result
    }
    public static func field(_ number: Int, _ data: Data) -> Data {
        var result = varint(UInt64(number << 3 | 2)); result.append(varint(UInt64(data.count))); result.append(data); return result
    }
    public static func field(_ number: Int, _ text: String) -> Data { field(number, Data(text.utf8)) }
    public static func field(_ number: Int, integer: UInt64) -> Data { varint(UInt64(number << 3)) + varint(integer) }
    public static func timestamp(_ date: Date) -> Data {
        let time = date.timeIntervalSince1970, seconds = floor(time)
        return field(1, integer: UInt64(bitPattern: Int64(seconds))) + field(2, integer: UInt64((time - seconds) * 1_000_000_000))
    }
    public var date: Date { Date(timeIntervalSince1970: TimeInterval(Int64(bitPattern: integer(1) ?? 0)) + Double(integer(2) ?? 0) / 1_000_000_000) }
}

/// Identity fields from the 1.3.4 descriptors. Never substitute UUID-shaped
/// text in prompts, results, reasoning, or unknown protobuf fields.
public nonisolated struct AntigravityClone {
    public let sessions: [String: String]
    public var trajectories: [String: String]
    private var executions: [String: String] = [:]

    public init(sessions: [String: String], trajectories: [String: String]) {
        self.sessions = sessions; self.trajectories = trajectories
    }
    private func replace(_ wire: inout AntigravityWire, _ field: Int, _ map: [String: String]) {
        if let old = wire.text(field), let new = map[old] { wire.replace(field, with: Data(new.utf8)) }
    }
    private mutating func execution(_ data: Data, field: Int) throws -> Data {
        var wire = try AntigravityWire(data)
        if let old = wire.text(field), !old.isEmpty {
            if executions[old] == nil { executions[old] = UUID().uuidString.lowercased() }
            replace(&wire, field, executions)
        }
        return wire.data
    }
    public func reference(_ data: Data) throws -> Data {
        var wire = try AntigravityWire(data)
        replace(&wire, 1, trajectories); replace(&wire, 6, sessions)
        return wire.data
    }
    public func trajectoryMetadata(_ data: Data, root: Bool = false) throws -> Data {
        var wire = try AntigravityWire(data)
        replace(&wire, 5, sessions); replace(&wire, 6, sessions)
        if root { wire.replace(5, with: nil) }
        return wire.data
    }
    public mutating func stepMetadata(_ data: Data) throws -> Data {
        var wire = try AntigravityWire(execution(data, field: 12))
        try wire.mapMessages(20) { data in
            var source = try AntigravityWire(data)
            replace(&source, 1, trajectories); replace(&source, 4, sessions)
            return source.data
        }
        return wire.data
    }
    public mutating func generator(_ data: Data) throws -> Data { try execution(data, field: 4) }
    public mutating func executor(_ data: Data) throws -> Data { try execution(data, field: 9) }
    private func relocated(_ uri: String) -> Data {
        var updated = uri
        for (old, new) in sessions { updated = updated.replacingOccurrences(of: "/" + old + "/", with: "/" + new + "/") }
        return Data(updated.utf8)
    }
    public mutating func step(_ data: Data, depth: Int = 0) throws -> Data {
        guard depth < 64 else { throw AntigravityWire.invalid }
        var wire = try AntigravityWire(data)
        try wire.mapMessages(5) { try stepMetadata($0) }
        try wire.mapMessages(140) { data in
            var generic = try AntigravityWire(data)
            try generic.mapMessages(2) { data in
                var result = try AntigravityWire(data)
                if let uri = result.text(7) { result.replace(7, with: relocated(uri)) }
                try result.mapMessages(6) { data in
                    var payload = try AntigravityWire(data)
                    if payload.text(1) == "type.googleapis.com/gemini_coder.Step" {
                        try payload.mapMessages(2) { try step($0, depth: depth + 1) }
                    }
                    return payload.data
                }
                return result.data
            }
            return generic.data
        }
        try wire.mapMessages(47) { data in
            var mcp = try AntigravityWire(data)
            if let uri = mcp.text(8) { mcp.replace(8, with: relocated(uri)) }
            return mcp.data
        }
        try wire.mapMessages(143) { data in
            var invocation = try AntigravityWire(data)
            replace(&invocation, 5, sessions)
            try invocation.mapMessages(10) { data in
                var result = try AntigravityWire(data)
                replace(&result, 1, sessions)
                // Native log links are metadata, distinct from tool output.
                if let uri = result.text(2) {
                    result.replace(2, with: relocated(uri))
                }
                return result.data
            }
            return invocation.data
        }
        try wire.mapMessages(6) { try trajectory($0, depth: depth + 1) }
        try wire.mapMessages(159) { try step($0, depth: depth + 1) }
        return wire.data
    }
    private mutating func trajectory(_ data: Data, depth: Int) throws -> Data {
        guard depth < 64 else { throw AntigravityWire.invalid }
        var wire = try AntigravityWire(data)
        if let old = wire.text(1), trajectories[old] == nil { trajectories[old] = UUID().uuidString.lowercased() }
        replace(&wire, 1, trajectories); replace(&wire, 6, sessions)
        try wire.mapMessages(2) { try step($0, depth: depth + 1) }
        try wire.mapMessages(5, reference)
        try wire.mapMessages(3) { try generator($0) }
        try wire.mapMessages(9) { try executor($0) }
        try wire.mapMessages(7) { try trajectoryMetadata($0) }
        return wire.data
    }
}
