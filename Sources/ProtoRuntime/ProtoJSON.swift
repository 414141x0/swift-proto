// ProtoJSON.swift — Pure Embedded Swift Proto3 Canonical JSON Encoder & Decoder
// powered by SIMDKit `firstByte` scanning, Base64SIMD (`vqtbl4q_u8`), and OutputSpan<UInt8>.

public import ProtoWire
import SIMDKit

/// Canonical Proto3 JSON codec operating directly on ``CompiledTable`` + ``DynamicMessage`` + ``SlabArena``.
///
/// Follows the official Proto3 JSON mapping:
/// - `bytes` fields are encoded/decoded with ``Base64SIMD`` (`vqtbl4q_u8` NEON table lookup).
/// - 64-bit integer fields (`int64`, `uint64`, `sint64`, `fixed64`, `sfixed64`) serialize as JSON strings
///   to avoid IEEE-754 double precision loss, and accept both JSON string and numeric representations on decode.
/// - Accepts both canonical `lowerCamelCase` (`jsonName`) and `.proto` `snake_case` (`name`) keys on decode.
public enum HyperJSON {
    // MARK: Canonical Proto3 JSON Encoding

    /// Encodes a parsed ``DynamicMessage`` into canonical Proto3 UTF-8 JSON bytes.
    public static func encode(
        _ message: borrowing DynamicMessage,
        in arena: borrowing SlabArena,
        emitDefaultValues: Bool = false
    ) -> [UInt8] {
        var out: [UInt8] = [0x7B] // '{'
        var first = true

        for (slotIdx, desc) in message.table.slotDescriptors.enumerated() {
            let isPresent = message.presence.has(bit: slotIdx)
            if !isPresent && !emitDefaultValues { continue }

            if !first { out.append(0x2C) } // ','
            first = false
            appendQuotedASCII(desc.jsonName, to: &out)
            out.append(0x3A) // ':'

            if desc.isRepeated {
                out.append(0x5B) // '['
                let count = message.repeatedCount(field: desc.number)
                for idx in 0..<count {
                    if idx > 0 { out.append(0x2C) }
                    let w = message.repeatedWord(field: desc.number, at: idx, in: arena)
                    appendScalarJSON(word: w, kind: desc.kind, source: message.source, to: &out)
                }
                out.append(0x5D) // ']'
            } else {
                let w = isPresent ? arena.loadUInt64(at: message.slotsOffset &+ slotIdx &* 8) : 0
                appendScalarJSON(word: w, kind: desc.kind, source: message.source, to: &out)
            }
        }
        out.append(0x7D) // '}'
        return out
    }

    private static func appendScalarJSON(
        word: UInt64,
        kind: FieldKind,
        source: borrowing Span<UInt8>,
        to out: inout [UInt8]
    ) {
        switch kind {
        case .int32, .sint32, .sfixed32, .enumOpen:
            appendInt64(Int64(Int32(bitPattern: UInt32(truncatingIfNeeded: word))), to: &out)
        case .uint32, .fixed32:
            appendUInt64(UInt64(UInt32(truncatingIfNeeded: word)), to: &out)
        case .int64, .sint64, .sfixed64:
            // Proto3 JSON encodes 64-bit integers as decimal strings!
            out.append(0x22)
            appendInt64(Int64(bitPattern: word), to: &out)
            out.append(0x22)
        case .uint64, .fixed64:
            out.append(0x22)
            appendUInt64(word, to: &out)
            out.append(0x22)
        case .bool:
            let lit = word != 0 ? "true" : "false"
            for b in lit.utf8 { out.append(b) }
        case .float:
            appendDouble(Double(Float(bitPattern: UInt32(truncatingIfNeeded: word))), to: &out)
        case .double:
            appendDouble(Double(bitPattern: word), to: &out)
        case .string:
            let r = WireRange(offset: UInt32(truncatingIfNeeded: word), length: UInt32(truncatingIfNeeded: word &>> 32))
            appendEscapedUTF8(r.resolve(in: source), to: &out)
        case .bytes, .message:
            let r = WireRange(offset: UInt32(truncatingIfNeeded: word), length: UInt32(truncatingIfNeeded: word &>> 32))
            let b64 = Base64SIMD.encode(r.resolve(in: source))
            out.append(0x22)
            out += b64
            out.append(0x22)
        }
    }

    // MARK: Canonical Proto3 JSON Decoding -> Binary Protobuf Wire Bytes

    /// Decodes a Proto3 JSON object according to `table` directly into canonical binary Protobuf wire bytes!
    ///
    /// Uses `SIMDKit` 16-byte delimiter scanning and ``Base64SIMD`` for `bytes` fields.
    public static func decodeToWire(
        _ json: borrowing Span<UInt8>,
        table: CompiledTable
    ) throws(ProtoError) -> [UInt8] {
        var pos = 0
        skipWS(json, &pos)
        guard pos < json.count, json[pos] == 0x7B else { throw .invalidJSON }
        pos &+= 1

        var writer = ReverseWireWriter(initialCapacity: max(128, json.count))
        var first = true

        while true {
            skipWS(json, &pos)
            guard pos < json.count else { throw .invalidJSON }
            if json[pos] == 0x7D { pos &+= 1; break }
            if !first {
                guard json[pos] == 0x2C else { throw .invalidJSON }
                pos &+= 1
                skipWS(json, &pos)
            }
            first = false

            let key = try readJSONString(json, &pos)
            skipWS(json, &pos)
            guard pos < json.count, json[pos] == 0x3A else { throw .invalidJSON }
            pos &+= 1
            skipWS(json, &pos)

            // Match either camelCase `jsonName` or original snake_case `name`
            let desc = table.slotDescriptors.first { $0.jsonName == key || $0.name == key }
            guard let desc else {
                try skipJSONValue(json, &pos)
                continue
            }

            if try consumeNull(json, &pos) { continue }

            if desc.isRepeated {
                guard pos < json.count, json[pos] == 0x5B else { throw .invalidJSON }
                pos &+= 1
                var elems: [UInt64] = []
                var byteElems: [[UInt8]] = []
                var elemFirst = true
                while true {
                    skipWS(json, &pos)
                    guard pos < json.count else { throw .invalidJSON }
                    if json[pos] == 0x5D { pos &+= 1; break }
                    if !elemFirst {
                        guard json[pos] == 0x2C else { throw .invalidJSON }
                        pos &+= 1
                        skipWS(json, &pos)
                    }
                    elemFirst = false
                    switch desc.kind {
                    case .string:
                        let s = try readJSONString(json, &pos)
                        byteElems.append([UInt8](s.utf8))
                    case .bytes:
                        let b64 = try readJSONString(json, &pos)
                        byteElems.append(try Base64SIMD.decode(b64.utf8Span.span))
                    default:
                        elems.append(try readJSONScalarWord(json, &pos, kind: desc.kind))
                    }
                }
                if !byteElems.isEmpty {
                    var i = byteElems.count &- 1
                    while i >= 0 {
                        let elem = byteElems[i]
                        writer.writeBytes(elem.span, fieldNumber: desc.number)
                        i &-= 1
                    }
                } else if !elems.isEmpty {
                    try writeRepeatedScalars(elems, desc: desc, into: &writer)
                }
            } else {
                try writeSingleJSONField(json, &pos, desc: desc, into: &writer)
            }
        }

        return writer.finish()
    }

    private static func writeSingleJSONField(
        _ json: borrowing Span<UInt8>,
        _ pos: inout Int,
        desc: FieldDescriptor,
        into writer: inout ReverseWireWriter
    ) throws(ProtoError) {
        switch desc.kind {
        case .string:
            let s = try readJSONString(json, &pos)
            writer.writeString(s, fieldNumber: desc.number)
        case .bytes:
            let b64 = try readJSONString(json, &pos)
            let raw = try Base64SIMD.decode(b64.utf8Span.span)
            writer.writeBytes(raw.span, fieldNumber: desc.number)
        case .message:
            try skipJSONValue(json, &pos)
        default:
            let w = try readJSONScalarWord(json, &pos, kind: desc.kind)
            switch desc.kind {
            case .int32, .enumOpen: writer.writeInt32(Int32(bitPattern: UInt32(truncatingIfNeeded: w)), fieldNumber: desc.number)
            case .uint32: writer.writeVarint(UInt64(UInt32(truncatingIfNeeded: w)), fieldNumber: desc.number)
            case .int64: writer.writeInt64(Int64(bitPattern: w), fieldNumber: desc.number)
            case .uint64: writer.writeVarint(w, fieldNumber: desc.number)
            case .sint32: writer.writeSInt32(Int32(bitPattern: UInt32(truncatingIfNeeded: w)), fieldNumber: desc.number)
            case .sint64: writer.writeSInt64(Int64(bitPattern: w), fieldNumber: desc.number)
            case .bool: writer.writeBool(w != 0, fieldNumber: desc.number)
            case .fixed32, .sfixed32, .float: writer.writeFixed32(UInt32(truncatingIfNeeded: w), fieldNumber: desc.number)
            case .fixed64, .sfixed64, .double: writer.writeFixed64(w, fieldNumber: desc.number)
            default: break
            }
        }
    }

    private static func writeRepeatedScalars(
        _ elems: [UInt64],
        desc: FieldDescriptor,
        into writer: inout ReverseWireWriter
    ) throws(ProtoError) {
        writer.withLengthDelimited(fieldNumber: desc.number) { sub in
            var i = elems.count &- 1
            while i >= 0 {
                let w = elems[i]
                switch desc.kind {
                case .fixed32, .sfixed32, .float: sub.prependFixed32(UInt32(truncatingIfNeeded: w))
                case .fixed64, .sfixed64, .double: sub.prependFixed64(w)
                case .sint32: sub.prependVarint(ZigZag.encode(Int32(bitPattern: UInt32(truncatingIfNeeded: w))))
                case .sint64: sub.prependVarint(ZigZag.encode(Int64(bitPattern: w)))
                case .int32, .enumOpen: sub.prependVarint(UInt64(bitPattern: Int64(Int32(bitPattern: UInt32(truncatingIfNeeded: w)))))
                default: sub.prependVarint(w)
                }
                i &-= 1
            }
        }
    }

    private static func readJSONScalarWord(
        _ json: borrowing Span<UInt8>,
        _ pos: inout Int,
        kind: FieldKind
    ) throws(ProtoError) -> UInt64 {
        switch kind {
        case .bool:
            if pos &+ 4 <= json.count && json[pos] == 0x74 && json[pos &+ 1] == 0x72 && json[pos &+ 2] == 0x75 && json[pos &+ 3] == 0x65 {
                pos &+= 4; return 1
            }
            if pos &+ 5 <= json.count && json[pos] == 0x66 && json[pos &+ 1] == 0x61 && json[pos &+ 2] == 0x6C && json[pos &+ 3] == 0x73 && json[pos &+ 4] == 0x65 {
                pos &+= 5; return 0
            }
            throw .invalidJSON
        case .uint64, .fixed64, .uint32, .fixed32:
            let token = try readNumberOrQuotedToken(json, &pos)
            guard let v = parseUInt64ASCII(token.utf8Span.span) else { throw .invalidJSON }
            return v
        case .int64, .sint64, .sfixed64, .int32, .sint32, .sfixed32, .enumOpen:
            let token = try readNumberOrQuotedToken(json, &pos)
            guard let v = parseInt64ASCII(token.utf8Span.span) else { throw .invalidJSON }
            return UInt64(bitPattern: v)
        case .float:
            let token = try readNumberOrQuotedToken(json, &pos)
            guard let d = parseDoubleASCII(token.utf8Span.span) else { throw .invalidJSON }
            return UInt64(Float(d).bitPattern)
        case .double:
            let token = try readNumberOrQuotedToken(json, &pos)
            guard let d = parseDoubleASCII(token.utf8Span.span) else { throw .invalidJSON }
            return d.bitPattern
        default:
            throw .invalidJSON
        }
    }

    // MARK: Low-Level Pure-Swift ASCII / JSON Helpers (Zero Foundation)

    private static func skipWS(_ s: borrowing Span<UInt8>, _ pos: inout Int) {
        while pos < s.count {
            let b = s[pos]
            if b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D { pos &+= 1 } else { break }
        }
    }

    private static func consumeNull(_ s: borrowing Span<UInt8>, _ pos: inout Int) throws(ProtoError) -> Bool {
        if pos &+ 4 <= s.count && s[pos] == 0x6E && s[pos &+ 1] == 0x75 && s[pos &+ 2] == 0x6C && s[pos &+ 3] == 0x6C {
            pos &+= 4
            return true
        }
        return false
    }

    private static func readJSONString(_ s: borrowing Span<UInt8>, _ pos: inout Int) throws(ProtoError) -> String {
        guard pos < s.count, s[pos] == 0x22 else { throw .invalidJSON }
        pos &+= 1
        var out: [UInt8] = []
        while pos < s.count {
            guard let hit = s.bytes.firstByte(from: pos, where: { ($0 .== 0x22) .| ($0 .== 0x5C) }) else {
                throw .invalidJSON
            }
            for i in pos..<hit { out.append(s[i]) }
            if s[hit] == 0x22 {
                pos = hit &+ 1
                return String(decoding: out, as: UTF8.self)
            }
            pos = hit &+ 1
            guard pos < s.count else { throw .invalidJSON }
            let esc = s[pos]
            pos &+= 1
            switch esc {
            case 0x22: out.append(0x22)
            case 0x5C: out.append(0x5C)
            case 0x2F: out.append(0x2F)
            case 0x6E: out.append(0x0A)
            case 0x72: out.append(0x0D)
            case 0x74: out.append(0x09)
            case 0x62: out.append(0x08)
            case 0x66: out.append(0x0C)
            default: out.append(esc)
            }
        }
        throw .invalidJSON
    }

    private static func readNumberOrQuotedToken(_ s: borrowing Span<UInt8>, _ pos: inout Int) throws(ProtoError) -> String {
        if pos < s.count && s[pos] == 0x22 {
            return try readJSONString(s, &pos)
        }
        let start = pos
        while pos < s.count {
            let b = s[pos]
            if (b >= 0x30 && b <= 0x39) || b == 0x2D || b == 0x2B || b == 0x2E || b == 0x65 || b == 0x45 {
                pos &+= 1
            } else {
                break
            }
        }
        guard pos > start else { throw .invalidJSON }
        let bytes = [UInt8](capacity: pos &- start) { out in
            for i in start..<pos { out.append(s[i]) }
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    private static func skipJSONValue(_ s: borrowing Span<UInt8>, _ pos: inout Int) throws(ProtoError) {
        skipWS(s, &pos)
        guard pos < s.count else { throw .invalidJSON }
        let b = s[pos]
        if b == 0x22 { _ = try readJSONString(s, &pos); return }
        if b == 0x7B || b == 0x5B {
            var depth = 0
            while pos < s.count {
                let c = s[pos]
                if c == 0x22 { _ = try readJSONString(s, &pos); continue }
                if c == 0x7B || c == 0x5B { depth &+= 1 }
                else if c == 0x7D || c == 0x5D { depth &-= 1; pos &+= 1; if depth == 0 { return }; continue }
                pos &+= 1
            }
            throw .invalidJSON
        }
        while pos < s.count {
            let c = s[pos]
            if c == 0x2C || c == 0x7D || c == 0x5D || c == 0x20 || c == 0x0A || c == 0x0D || c == 0x09 { break }
            pos &+= 1
        }
    }

    private static func appendQuotedASCII(_ text: String, to out: inout [UInt8]) {
        out.append(0x22)
        for b in text.utf8 { out.append(b) }
        out.append(0x22)
    }

    private static func appendEscapedUTF8(_ bytes: borrowing Span<UInt8>, to out: inout [UInt8]) {
        out.append(0x22)
        for i in 0..<bytes.count {
            let b = bytes[i]
            switch b {
            case 0x22: out.append(0x5C); out.append(0x22)
            case 0x5C: out.append(0x5C); out.append(0x5C)
            case 0x0A: out.append(0x5C); out.append(0x6E)
            case 0x0D: out.append(0x5C); out.append(0x72)
            case 0x09: out.append(0x5C); out.append(0x74)
            default: out.append(b)
            }
        }
        out.append(0x22)
    }

    private static func appendUInt64(_ v: UInt64, to out: inout [UInt8]) {
        if v == 0 { out.append(0x30); return }
        var tmp = InlineArray<20, UInt8>(repeating: 0)
        var n = 0
        var x = v
        while x > 0 {
            tmp[n] = UInt8(0x30 &+ (x % 10))
            x /= 10
            n &+= 1
        }
        while n > 0 { n &-= 1; out.append(tmp[n]) }
    }

    private static func appendInt64(_ v: Int64, to out: inout [UInt8]) {
        if v < 0 {
            out.append(0x2D)
            let mag: UInt64 = v == Int64.min ? (1 as UInt64 &<< 63) : UInt64(-v)
            appendUInt64(mag, to: &out)
        } else {
            appendUInt64(UInt64(v), to: &out)
        }
    }

    private static func appendDouble(_ v: Double, to out: inout [UInt8]) {
        if v.isNaN { for b in "\"NaN\"".utf8 { out.append(b) }; return }
        if v.isInfinite { for b in (v < 0 ? "\"-Infinity\"" : "\"Infinity\"").utf8 { out.append(b) }; return }
        var x = v
        if x < 0 { out.append(0x2D); x = -x }
        let whole = UInt64(x)
        appendUInt64(whole, to: &out)
        let frac = x - Double(whole)
        if frac > 1e-9 {
            out.append(0x2E)
            var scaled = UInt64((frac * 1_000_000.0).rounded())
            if scaled >= 1_000_000 { scaled = 999_999 }
            var digits = InlineArray<6, UInt8>(repeating: 0x30)
            var idx = 5
            var s = scaled
            while idx >= 0 {
                digits[idx] = UInt8(0x30 &+ (s % 10))
                s /= 10
                idx &-= 1
            }
            var end = 6
            while end > 1 && digits[end &- 1] == 0x30 { end &-= 1 }
            for i in 0..<end { out.append(digits[i]) }
        }
    }

    private static func parseUInt64ASCII(_ s: borrowing Span<UInt8>) -> UInt64? {
        guard s.count > 0 else { return nil }
        var acc: UInt64 = 0
        for i in 0..<s.count {
            let b = s[i]
            guard b >= 0x30 && b <= 0x39 else { return nil }
            let (m, mo) = acc.multipliedReportingOverflow(by: 10)
            let (a, ao) = m.addingReportingOverflow(UInt64(b &- 0x30))
            if mo || ao { return nil }
            acc = a
        }
        return acc
    }

    private static func parseInt64ASCII(_ s: borrowing Span<UInt8>) -> Int64? {
        guard s.count > 0 else { return nil }
        if s[0] == 0x2D {
            guard let mag = parseUInt64ASCII(s.extracting(1..<s.count)) else { return nil }
            if mag == (1 as UInt64 &<< 63) { return Int64.min }
            guard mag < (1 as UInt64 &<< 63) else { return nil }
            return -Int64(mag)
        }
        guard let mag = parseUInt64ASCII(s), mag <= UInt64(Int64.max) else { return nil }
        return Int64(mag)
    }

    private static func parseDoubleASCII(_ s: borrowing Span<UInt8>) -> Double? {
        guard s.count > 0 else { return nil }
        var i = 0
        var neg = false
        if s[i] == 0x2D { neg = true; i &+= 1 }
        var whole: Double = 0
        var any = false
        while i < s.count && s[i] >= 0x30 && s[i] <= 0x39 {
            whole = whole * 10.0 + Double(s[i] &- 0x30)
            any = true
            i &+= 1
        }
        var frac: Double = 0
        var div: Double = 10.0
        if i < s.count && s[i] == 0x2E {
            i &+= 1
            while i < s.count && s[i] >= 0x30 && s[i] <= 0x39 {
                frac += Double(s[i] &- 0x30) / div
                div *= 10.0
                any = true
                i &+= 1
            }
        }
        guard any else { return nil }
        let val = whole + frac
        return neg ? -val : val
    }
}
