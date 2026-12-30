// The JSON of Protocol Buffers, from messages and back.

public import ProtoWire
import SIMDKit

/// Writes messages as the JSON that Protocol Buffers prescribe, and reads that back.
///
/// Integers of 64 bits are strings, bytes are Base64, and names are written in camelCase. Numbers come back as exactly what they were.
/// A message in a message needs its fields in the schema: see ``FieldDescriptor/fields``.
public enum HyperJSON {
    /// - Parameter emitDefaultValues: Whether to write fields that aren't there, with 0, "" or []. Messages that aren't there are always left out.
    public static func encode(_ message: borrowing DynamicMessage, in arena: borrowing SlabArena, emitDefaultValues: Bool = false) throws(ProtoError) -> [UInt8] {
        var out: [UInt8] = [0x7B]
        for (slot, field) in message.table.slotDescriptors.enumerated() {
            let isThere = message.presence.has(bit: slot)
            guard isThere || emitDefaultValues && (field.isRepeated || field.kind != .message) else { continue }
            if out.count > 1 { out.append(0x2C) }
            write(string: field.jsonName.utf8Span.span, to: &out)
            out.append(0x3A)
            if field.isRepeated {
                out.append(0x5B)
                for i in 0..<message.repeatedCount(field: field.number) {
                    if i > 0 { out.append(0x2C) }
                    try write(message.repeatedWord(field: field.number, at: i, in: arena), field, message.table.nested[slot], message.source, emitDefaultValues, to: &out)
                }
                out.append(0x5D)
            } else {
                try write(isThere ? arena.loadUInt64(at: message.slotsOffset &+ slot &* 8) : 0, field, message.table.nested[slot], message.source, emitDefaultValues, to: &out)
            }
        }
        out.append(0x7D)
        return out
    }

    private static func write(_ word: UInt64, _ field: FieldDescriptor, _ table: CompiledTable?, _ source: borrowing Span<UInt8>, _ emitsDefaults: Bool, to out: inout [UInt8]) throws(ProtoError) {
        let range = WireRange(offset: UInt32(truncatingIfNeeded: word), length: UInt32(truncatingIfNeeded: word &>> 32))
        func quoted(_ s: String) { out.append(0x22); out += s.utf8; out.append(0x22) }
        switch field.kind {
        case .int32, .sint32, .sfixed32, .enumOpen: out += "\(Int32(truncatingIfNeeded: word))".utf8
        case .uint32, .fixed32: out += "\(UInt32(truncatingIfNeeded: word))".utf8
        case .int64, .sint64, .sfixed64: quoted("\(Int64(bitPattern: word))")
        case .uint64, .fixed64: quoted("\(word)")
        case .bool: out += (word != 0 ? "true" : "false").utf8
        case .float, .double:
            let f = Float(bitPattern: UInt32(truncatingIfNeeded: word)), d = field.kind == .float ? Double(f) : Double(bitPattern: word)
            if d.isNaN { quoted("NaN") } else if d.isInfinite { quoted(d < 0 ? "-Infinity" : "Infinity") } else { out += (field.kind == .float ? f.description : d.description).utf8 }
        case .string: write(string: range.resolve(in: source), to: &out)
        case .bytes:
            out.append(0x22)
            out += Base64SIMD.encode(range.resolve(in: source))
            out.append(0x22)
        case .message:
            guard let table else { throw .invalidSchema }
            var arena = SlabArena(capacity: 1024)
            let inner = try HyperParser.parse(bytes: range.resolve(in: source), table: table, arena: &arena)
            out += try encode(inner, in: arena, emitDefaultValues: emitsDefaults)
        }
    }

    private static func write(string s: Span<UInt8>, to out: inout [UInt8]) {
        out.append(0x22)
        for i in s.indices {
            let b = s[i]
            switch b {
            case 0x22, 0x5C: out += [0x5C, b]
            case 0x0A: out += [0x5C, 0x6E]
            case 0x0D: out += [0x5C, 0x72]
            case 0x09: out += [0x5C, 0x74]
            case ..<0x20: out += [0x5C, 0x75, 0x30, 0x30, 0x30 | b &>> 4, b & 15 < 10 ? 0x30 | b & 15 : 0x57 &+ b & 15]
            default: out.append(b)
            }
        }
        out.append(0x22)
    }

    /// Reads JSON, and gives it in the binary form. Fields that the schema doesn't know are skipped; everything else that isn't right is an error.
    public static func decodeToWire(_ json: borrowing Span<UInt8>, table: CompiledTable) throws(ProtoError) -> [UInt8] {
        var r = JSONReader(copy json)
        let out = try object(&r, table)
        r.skipSpace()
        guard r.at == r.s.count else { throw .invalidJSON }
        return out
    }

    private static func object(_ r: inout JSONReader, _ table: CompiledTable) throws(ProtoError) -> [UInt8] {
        // From the end to the start, so the order of the fields turns around. That is allowed, but none may come twice.
        var writer = ReverseWireWriter(initialCapacity: 128), seen = FieldPresence<4>()
        try r.list(0x7B, 0x7D) { r throws(ProtoError) in
            let name = try r.string()
            try r.take(0x3A)
            guard let slot = table.slotDescriptors.firstIndex(where: { $0.jsonName == name || $0.name == name }) else { return try r.skipValue() }
            let field = table.slotDescriptors[slot], inner = table.nested[slot]
            guard !seen.has(bit: slot) else { throw .invalidJSON }
            seen.set(bit: slot)
            if r.takes("null") { return }
            guard field.isRepeated else { return write(try value(&r, field, inner), field, isTagged: true, to: &writer) }
            var all: [Value] = []
            try r.list(0x5B, 0x5D) { r throws(ProtoError) in all.append(try value(&r, field, inner)) }
            if field.kind.isPackable, !all.isEmpty {
                writer.withLengthDelimited(fieldNumber: field.number) { w in for v in all.reversed() { write(v, field, isTagged: false, to: &w) } }
            } else {
                for v in all.reversed() { write(v, field, isTagged: true, to: &writer) }
            }
        }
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

    private static func value(_ r: inout JSONReader, _ field: FieldDescriptor, _ table: CompiledTable?) throws(ProtoError) -> Value {
        switch field.kind {
        case .string: return .bytes(Array(try r.string().utf8))
        case .bytes: return .bytes(try Base64SIMD.decode(Array(try r.string().utf8).span))
        case .message:
            guard let table else { throw .invalidSchema }
            return .bytes(try object(&r, table))
        case .bool:
            if r.takes("true") { return .word(1) }
            guard r.takes("false") else { throw .invalidJSON }
            return .word(0)
        case .int32, .sint32, .sfixed32, .enumOpen: return .word(UInt64(bitPattern: Int64(try integer(&r) as Int32)))
        case .int64, .sint64, .sfixed64: return .word(UInt64(bitPattern: try integer(&r)))
        case .uint32, .fixed32: return .word(UInt64(try integer(&r) as UInt32))
        case .uint64, .fixed64: return .word(try integer(&r))
        case .float, .double:
            let t = try r.number(), isFloat = field.kind == .float
            let named: Double? = switch t { case "NaN": .nan; case "Infinity": .infinity; case "-Infinity": -.infinity; default: nil }
            // Read as what it is: by way of a double, some floats would be rounded twice.
            guard named != nil || JSONReader.isNumber(t), let d = named ?? (isFloat ? Float(t).map { Double($0) } : Double(t)), named != nil || d.isFinite else { throw .invalidJSON }
            return .word(isFloat ? UInt64(Float(d).bitPattern) : d.bitPattern)
        }
    }

    /// Also as 1.0 or 1e3, which are whole numbers, too.
    private static func integer<I: FixedWidthInteger>(_ r: inout JSONReader) throws(ProtoError) -> I {
        let t = try r.number()
        guard JSONReader.isNumber(t) else { throw .invalidJSON }
        if let i = I(t) { return i }
        guard let d = Double(t), abs(d) <= 9_007_199_254_740_992, let i = I(exactly: d) else { throw .invalidJSON }
        return i
    }
}

/// Reads JSON from the start to the end.
struct JSONReader: ~Escapable {
    let s: Span<UInt8>
    var at = 0
    private var depth = 0

    @_lifetime(copy s)
    init(_ s: Span<UInt8>) { self.s = s }

    mutating func skipSpace() { while at < s.count, s[at] == 0x20 || s[at] == 0x0A || s[at] == 0x0D || s[at] == 0x09 { at &+= 1 } }
    private mutating func next() throws(ProtoError) -> UInt8 {
        skipSpace()
        guard at < s.count else { throw .invalidJSON }
        return s[at]
    }
    mutating func take(_ c: UInt8) throws(ProtoError) {
        guard try next() == c else { throw .invalidJSON }
        at &+= 1
    }
    mutating func takes(_ word: StaticString) -> Bool {
        skipSpace()
        let w = word.description.utf8
        guard at &+ w.count <= s.count else { return false }
        var i = at
        for c in w { if s[i] != c { return false }; i &+= 1 }
        at = i
        return true
    }

    /// What is between two brackets, with commas between.
    mutating func list(_ open: UInt8, _ close: UInt8, _ one: (inout JSONReader) throws(ProtoError) -> Void) throws(ProtoError) {
        try take(open)
        guard depth < WireReader.defaultRecursionLimit else { throw .recursionLimitExceeded }
        depth &+= 1
        defer { depth &-= 1 }
        if try next() == close { at &+= 1; return }
        while true {
            try one(&self)
            if try next() == close { at &+= 1; return }
            try take(0x2C)
        }
    }

    mutating func string() throws(ProtoError) -> String {
        try take(0x22)
        var out: [UInt8] = []
        while at < s.count {
            guard let hit = s.bytes.firstByte(from: at, where: { ($0 .== 0x22) .| ($0 .== 0x5C) .| ($0 .< 0x20) }) else { break }
            out.append(addingCapacity: hit &- at) { for i in at..<hit { $0.append(s[i]) } }
            at = hit &+ 1
            if s[hit] == 0x22 {
                guard let text = String(validating: out, as: UTF8.self) else { throw .invalidUTF8 }
                return text
            }
            guard s[hit] == 0x5C, at < s.count else { throw .invalidJSON }
            let c = s[at]
            at &+= 1
            switch c {
            case 0x22, 0x5C, 0x2F: out.append(c)
            case 0x6E: out.append(0x0A)
            case 0x72: out.append(0x0D)
            case 0x74: out.append(0x09)
            case 0x62: out.append(0x08)
            case 0x66: out.append(0x0C)
            case 0x75:
                var u = try hex()
                if u &>> 10 == 0x36 { // The first of two, which make one letter.
                    guard at &+ 6 <= s.count, s[at] == 0x5C, s[at &+ 1] == 0x75 else { throw .invalidJSON }
                    at &+= 2
                    let second = try hex()
                    guard second &>> 10 == 0x37 else { throw .invalidJSON }
                    u = 0x10000 &+ (u & 0x3FF) &<< 10 | second & 0x3FF
                }
                guard let letter = Unicode.Scalar(u) else { throw .invalidJSON }
                out += String(Character(letter)).utf8
            default: throw .invalidJSON
            }
        }
        throw .invalidJSON
    }
    private mutating func hex() throws(ProtoError) -> UInt32 {
        guard at &+ 4 <= s.count else { throw .invalidJSON }
        var u: UInt32 = 0
        for _ in 0..<4 {
            guard let d = Character(Unicode.Scalar(s[at])).hexDigitValue else { throw .invalidJSON }
            u = u &<< 4 | UInt32(d)
            at &+= 1
        }
        return u
    }

    /// The text of a number, which can also be a string.
    mutating func number() throws(ProtoError) -> String {
        if try next() == 0x22 { return try string() }
        var out: [UInt8] = []
        while at < s.count, s[at] >= 0x30 && s[at] <= 0x39 || s[at] == 0x2D || s[at] == 0x2B || s[at] == 0x2E || s[at] | 0x20 == 0x65 { out.append(s[at]); at &+= 1 }
        return String(decoding: out, as: UTF8.self)
    }
    /// Whether it is one as JSON has them: `-?(0|[1-9][0-9]*)(\.[0-9]+)?([eE][+-]?[0-9]+)?`
    static func isNumber(_ text: String) -> Bool {
        let t = Array(text.utf8)
        var i = 0
        func digits() -> Int { let start = i; while i < t.count, t[i] >= 0x30, t[i] <= 0x39 { i &+= 1 }; return i &- start }
        if t.first == 0x2D { i = 1 }
        let first = i, whole = digits()
        guard whole == 1 || whole > 1 && t[first] != 0x30 else { return false }
        if i < t.count, t[i] == 0x2E { i &+= 1; if digits() == 0 { return false } }
        if i < t.count, t[i] | 0x20 == 0x65 {
            i &+= 1
            if i < t.count, t[i] == 0x2B || t[i] == 0x2D { i &+= 1 }
            if digits() == 0 { return false }
        }
        return i == t.count
    }

    mutating func skipValue() throws(ProtoError) {
        switch try next() {
        case 0x22: _ = try string()
        case 0x5B: try list(0x5B, 0x5D) { r throws(ProtoError) in try r.skipValue() }
        case 0x7B: try list(0x7B, 0x7D) { r throws(ProtoError) in _ = try r.string(); try r.take(0x3A); try r.skipValue() }
        default:
            if takes("true") || takes("false") || takes("null") { return }
            guard Self.isNumber(try number()) else { throw .invalidJSON }
        }
    }
}
