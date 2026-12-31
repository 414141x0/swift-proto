// The JSON of Protocol Buffers, from messages and back.

import JSON
public import ProtoWire

/// Writes messages as the JSON that Protocol Buffers prescribe, and reads that back.
///
/// Integers of 64 bits are strings, bytes are Base64, and names are written in camelCase. Numbers come back as exactly what they were.
/// A message in a message needs its fields in the schema: see ``FieldDescriptor/fields``.
public enum HyperJSON {
    /// - Parameter emitDefaultValues: Whether to write fields that aren't there, with 0, "" or []. Messages that aren't there are always left out.
    /// - Throws: ``ProtoError/invalidUTF8`` if a string isn't text, since JSON has no way to write that.
    public static func encode(_ message: borrowing DynamicMessage, in arena: borrowing SlabArena, emitDefaultValues: Bool = false) throws(ProtoError) -> [UInt8] {
        var json = JSONWriter()
        try write(message, in: arena, emitDefaultValues, to: &json)
        return json.bytes
    }

    private static func write(_ message: borrowing DynamicMessage, in arena: borrowing SlabArena, _ emitsDefaults: Bool, to json: inout JSONWriter) throws(ProtoError) {
        try json.object { json throws(ProtoError) in
            for (slot, field) in message.table.slotDescriptors.enumerated() {
                let isThere = message.presence.has(bit: slot)
                guard isThere || emitsDefaults && (field.isRepeated || field.kind != .message) else { continue }
                try json.field(field.jsonName) { json throws(ProtoError) in
                    guard field.isRepeated else {
                        return try write(isThere ? arena.loadUInt64(at: message.slotsOffset &+ slot &* 8) : 0, field, message.table.nested[slot], message.source, emitsDefaults, to: &json)
                    }
                    try json.array { json throws(ProtoError) in
                        for i in 0..<message.repeatedCount(field: field.number) {
                            try write(message.repeatedWord(field: field.number, at: i, in: arena), field, message.table.nested[slot], message.source, emitsDefaults, to: &json)
                        }
                    }
                }
            }
        }
    }

    private static func write(_ word: UInt64, _ field: FieldDescriptor, _ table: CompiledTable?, _ source: borrowing Span<UInt8>, _ emitsDefaults: Bool, to json: inout JSONWriter) throws(ProtoError) {
        let range = WireRange(offset: UInt32(truncatingIfNeeded: word), length: UInt32(truncatingIfNeeded: word &>> 32))
        switch field.kind {
        case .int32, .sint32, .sfixed32, .enumOpen: json.value(Int32(truncatingIfNeeded: word))
        case .uint32, .fixed32: json.value(UInt32(truncatingIfNeeded: word))
        case .int64, .sint64, .sfixed64: json.value(String(Int64(bitPattern: word)))
        case .uint64, .fixed64: json.value(String(word))
        case .bool: json.value(word != 0)
        case .float:
            let f = Float(bitPattern: UInt32(truncatingIfNeeded: word))
            if f.isFinite { json.value(f) } else { json.value(name(of: Double(f))) }
        case .double:
            let d = Double(bitPattern: word)
            if d.isFinite { json.value(d) } else { json.value(name(of: d)) }
        case .string:
            do { json.value(try UTF8Span(validating: range.resolve(in: source))) } catch { throw .invalidUTF8 }
        case .bytes: json.value(base64: range.resolve(in: source))
        case .message:
            guard let table else { throw .invalidSchema }
            var arena = SlabArena(capacity: 1024)
            try write(try HyperParser.parse(bytes: range.resolve(in: source), table: table, arena: &arena), in: arena, emitsDefaults, to: &json)
        }
    }
    private static func name(of number: Double) -> String { number.isNaN ? "NaN" : number < 0 ? "-Infinity" : "Infinity" }

    /// Reads JSON, and gives it in the binary form. Fields that the schema doesn't know are skipped; everything else that isn't right is an error.
    public static func decodeToWire(_ json: borrowing Span<UInt8>, table: CompiledTable) throws(ProtoError) -> [UInt8] {
        // From here on it is known to be JSON, and not too deep.
        guard JSONReader.fault(in: copy json) == nil else { throw .invalidJSON }
        var reader = JSONReader(copy json)
        return try object(&reader, table)
    }

    private static func object(_ json: inout JSONReader, _ table: CompiledTable) throws(ProtoError) -> [UInt8] {
        // From the end to the start, so the order of the fields turns around. That is allowed, but none may come twice.
        var writer = ReverseWireWriter(initialCapacity: 128), seen = FieldPresence<4>()
        let isObject = try json.object { key, json throws(ProtoError) in
            guard let slot = table.slotDescriptors.firstIndex(where: { key == $0.jsonName || key == $0.name }) else { return }
            let field = table.slotDescriptors[slot], inner = table.nested[slot]
            guard !seen.has(bit: slot) else { throw .invalidJSON }
            seen.set(bit: slot)
            if json.null() { return }
            guard field.isRepeated else { return write(try value(&json, field, inner), field, isTagged: true, to: &writer) }
            var all: [Value] = []
            guard try json.array({ json throws(ProtoError) in all.append(try value(&json, field, inner)) }) else { throw .invalidJSON }
            if field.kind.isPackable, !all.isEmpty {
                writer.withLengthDelimited(fieldNumber: field.number) { w in for v in all.reversed() { write(v, field, isTagged: false, to: &w) } }
            } else {
                for v in all.reversed() { write(v, field, isTagged: true, to: &writer) }
            }
        }
        guard isObject else { throw .invalidJSON }
        return writer.finish()
    }

    private enum Value { case word(UInt64), bytes([UInt8]) }

    private static func write(_ v: Value, _ field: FieldDescriptor, isTagged: Bool, to w: inout ReverseWireWriter) {
        switch v {
        case .bytes(let b): return w.writeBytes(b.span, fieldNumber: field.number)
        case .word(let x):
            switch field.kind.wireType {
            case .fixed32: w.prependFixed32(UInt32(truncatingIfNeeded: x))
            case .fixed64: w.prependFixed64(x)
            default: w.prependVarint(field.kind == .sint32 || field.kind == .sint64 ? ZigZag.encode(Int64(bitPattern: x)) : x)
            }
            if isTagged { w.prependTag(fieldNumber: field.number, wireType: field.kind.wireType) }
        }
    }

    private static func value(_ json: inout JSONReader, _ field: FieldDescriptor, _ table: CompiledTable?) throws(ProtoError) -> Value {
        /// What is there, or an error if it is something else.
        func need<T>(_ value: T?) throws(ProtoError) -> T { if let value { value } else { throw .invalidJSON } }
        switch field.kind {
        case .string: return .bytes(Array(try need(json.string()).utf8))
        case .bytes:
            guard let bytes = json.base64() else { throw .invalidBase64 }
            return .bytes(bytes)
        case .message:
            guard let table else { throw .invalidSchema }
            return .bytes(try object(&json, table))
        case .bool: return .word(try need(json.bool()) ? 1 : 0)
        case .int32, .sint32, .sfixed32, .enumOpen: return .word(UInt64(bitPattern: Int64(try need(json.integer(Int32.self)))))
        case .int64, .sint64, .sfixed64: return .word(UInt64(bitPattern: try need(json.integer(Int64.self))))
        case .uint32, .fixed32: return .word(UInt64(try need(json.integer(UInt32.self))))
        case .uint64, .fixed64: return .word(try need(json.integer(UInt64.self)))
        // Each as what it is: by way of a double, some floats would be rounded twice.
        case .float:
            if let f = json.float() { return .word(UInt64(f.bitPattern)) }
            return .word(UInt64(Float(try need(named(&json))).bitPattern))
        case .double:
            if let d = json.double() { return .word(d.bitPattern) }
            return .word(try need(named(&json)).bitPattern)
        }
    }
    private static func named(_ json: inout JSONReader) -> Double? {
        switch json.string() { case "NaN": .nan; case "Infinity": .infinity; case "-Infinity": -.infinity; default: nil }
    }
}
