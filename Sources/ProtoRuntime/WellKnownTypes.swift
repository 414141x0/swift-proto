// WellKnownTypes.swift — Pure Embedded Swift implementations of Google Protobuf Well-Known Types
// (`Timestamp`, `Duration`, `FieldMask`, `Any`, `Empty`) with RFC 3339 civil-date formatting (zero Foundation).

public import ProtoWire

// MARK: - google.protobuf.Timestamp

/// Pure Embedded Swift implementation of `google.protobuf.Timestamp`.
///
/// Represents a point in time independent of any time zone or local calendar,
/// with nanosecond resolution and built-in RFC 3339 formatting/parsing.
public struct ProtoTimestamp: ProtoMessage, Hashable, Sendable {
    public var seconds: Int64
    public var nanos: Int32
    public var unknownFields: UnknownFieldStorage

    public init() {
        self.seconds = 0
        self.nanos = 0
        self.unknownFields = UnknownFieldStorage()
    }

    public init(seconds: Int64, nanos: Int32 = 0) throws(ProtoError) {
        guard nanos >= 0 && nanos < 1_000_000_000, Self.seconds ~= seconds else { throw .invalidWellKnownValue }
        self.seconds = seconds
        self.nanos = nanos
        self.unknownFields = UnknownFieldStorage()
    }

    public mutating func decodeField(tag: FieldTag, from reader: inout WireReader) throws(ProtoError) -> Bool {
        switch tag.fieldNumber {
        case 1:
            guard tag.wireType == .varint else { throw .unexpectedWireType(expected: .varint, actual: tag.wireType) }
            seconds = try reader.readInt64()
            return true
        case 2:
            guard tag.wireType == .varint else { throw .unexpectedWireType(expected: .varint, actual: tag.wireType) }
            nanos = try reader.readInt32()
            return true
        default:
            return false
        }
    }

    public func encodeReverse(into writer: inout ReverseWireWriter) throws(ProtoError) {
        if nanos != 0 { writer.writeInt32(nanos, fieldNumber: 2) }
        if seconds != 0 { writer.writeInt64(seconds, fieldNumber: 1) }
    }

    /// The years from 1 to 9999.
    private static let seconds: ClosedRange<Int64> = -62_135_596_800...253_402_300_799

    /// Such as `2026-12-30T08:00:00.250Z`, or nil if it isn't in the years from 1 to 9999.
    public var rfc3339String: String? {
        guard Self.seconds ~= seconds, 0..<1_000_000_000 ~= nanos else { return nil }
        let daySec: Int64 = 86_400
        var days = seconds / daySec
        var rem = seconds % daySec
        if rem < 0 { rem &+= daySec; days &-= 1 }

        // Howard Hinnant civil_from_days
        let z = days &+ 719_468
        let era = (z >= 0 ? z : z &- 146_096) / 146_097
        let doe = z &- era &* 146_097
        let yoe = (doe &- doe / 1460 &+ doe / 36524 &- doe / 146_096) / 365
        var y = yoe &+ era &* 400
        let doy = doe &- (365 &* yoe &+ yoe / 4 &- yoe / 100)
        let mp = (5 &* doy &+ 2) / 153
        let d = doy &- (153 &* mp &+ 2) / 5 &+ 1
        let m = mp < 10 ? mp &+ 3 : mp &- 9
        if m <= 2 { y &+= 1 }

        let hour = rem / 3600
        let minute = (rem % 3600) / 60
        let sec = rem % 60

        func pad(_ v: Int64, _ width: Int, into out: inout [UInt8]) {
            var tmp = InlineArray<9, UInt8>(repeating: 0x30)
            var x = v
            var idx = width &- 1
            while idx >= 0 {
                tmp[idx] = UInt8(0x30 &+ (x % 10))
                x /= 10
                idx &-= 1
            }
            for i in 0..<width { out.append(tmp[i]) }
        }

        var out: [UInt8] = []
        out.reserveCapacity(30)
        pad(y, 4, into: &out); out.append(0x2D)
        pad(m, 2, into: &out); out.append(0x2D)
        pad(d, 2, into: &out); out.append(0x54)
        pad(hour, 2, into: &out); out.append(0x3A)
        pad(minute, 2, into: &out); out.append(0x3A)
        pad(sec, 2, into: &out)
        if nanos > 0 {
            out.append(0x2E)
            var frac: [UInt8] = []
            pad(Int64(nanos), 9, into: &frac)
            var end = 9
            while end > 3 && frac[end &- 1] == 0x30 && frac[end &- 2] == 0x30 && frac[end &- 3] == 0x30 {
                end &-= 3
            }
            for i in 0..<end { out.append(frac[i]) }
        }
        out.append(0x5A) // 'Z'
        return String(decoding: out, as: UTF8.self)
    }
}

// MARK: - google.protobuf.Duration

/// Pure Embedded Swift implementation of `google.protobuf.Duration`.
public struct ProtoDuration: ProtoMessage, Hashable, Sendable {
    public var seconds: Int64
    public var nanos: Int32
    public var unknownFields: UnknownFieldStorage

    public init() {
        self.seconds = 0
        self.nanos = 0
        self.unknownFields = UnknownFieldStorage()
    }

    public init(seconds: Int64, nanos: Int32 = 0) throws(ProtoError) {
        guard nanos > -1_000_000_000 && nanos < 1_000_000_000 else { throw .invalidWellKnownValue }
        if (seconds > 0 && nanos < 0) || (seconds < 0 && nanos > 0) { throw .invalidWellKnownValue }
        self.seconds = seconds
        self.nanos = nanos
        self.unknownFields = UnknownFieldStorage()
    }

    public mutating func decodeField(tag: FieldTag, from reader: inout WireReader) throws(ProtoError) -> Bool {
        switch tag.fieldNumber {
        case 1:
            guard tag.wireType == .varint else { throw .unexpectedWireType(expected: .varint, actual: tag.wireType) }
            seconds = try reader.readInt64(); return true
        case 2:
            guard tag.wireType == .varint else { throw .unexpectedWireType(expected: .varint, actual: tag.wireType) }
            nanos = try reader.readInt32(); return true
        default: return false
        }
    }

    public func encodeReverse(into writer: inout ReverseWireWriter) throws(ProtoError) {
        if nanos != 0 { writer.writeInt32(nanos, fieldNumber: 2) }
        if seconds != 0 { writer.writeInt64(seconds, fieldNumber: 1) }
    }
}

// MARK: - google.protobuf.Any

/// Pure Embedded Swift implementation of `google.protobuf.Any` with typed `pack`/`unpack`.
public struct ProtoAny: ProtoMessage, Hashable, Sendable {
    public var typeURL: String
    public var value: [UInt8]
    public var unknownFields: UnknownFieldStorage

    public init() {
        self.typeURL = ""
        self.value = []
        self.unknownFields = UnknownFieldStorage()
    }

    /// Packs any ``ProtoMessage`` into a `google.protobuf.Any` envelope.
    public static func pack<M: ProtoMessage>(_ message: M, typeURL: String) throws(ProtoError) -> ProtoAny {
        var any = ProtoAny()
        any.typeURL = typeURL
        any.value = try message.serializedBytes()
        return any
    }

    /// Unpacks the contained payload into `M`, verifying `expectedTypeURL` if provided.
    public func unpack<M: ProtoMessage>(_ type: M.Type = M.self, expectedTypeURL: String? = nil) throws(ProtoError) -> M {
        if let expectedTypeURL, typeURL != expectedTypeURL { throw .invalidSchema }
        return try M(serializedBytes: value.span)
    }

    public mutating func decodeField(tag: FieldTag, from reader: inout WireReader) throws(ProtoError) -> Bool {
        switch tag.fieldNumber {
        case 1:
            guard tag.wireType == .lengthDelimited else { throw .unexpectedWireType(expected: .lengthDelimited, actual: tag.wireType) }
            typeURL = try reader.readString(); return true
        case 2:
            guard tag.wireType == .lengthDelimited else { throw .unexpectedWireType(expected: .lengthDelimited, actual: tag.wireType) }
            value = try reader.readBytes(); return true
        default: return false
        }
    }

    public func encodeReverse(into writer: inout ReverseWireWriter) throws(ProtoError) {
        if !value.isEmpty { writer.writeBytes(value.span, fieldNumber: 2) }
        if !typeURL.isEmpty { writer.writeString(typeURL, fieldNumber: 1) }
    }
}

// MARK: - google.protobuf.FieldMask & google.protobuf.Empty

/// Pure Embedded Swift implementation of `google.protobuf.FieldMask`.
public struct ProtoFieldMask: ProtoMessage, Hashable, Sendable {
    public var paths: [String]
    public var unknownFields: UnknownFieldStorage

    public init() {
        self.paths = []
        self.unknownFields = UnknownFieldStorage()
    }

    public init(paths: [String]) {
        self.paths = paths
        self.unknownFields = UnknownFieldStorage()
    }

    public mutating func decodeField(tag: FieldTag, from reader: inout WireReader) throws(ProtoError) -> Bool {
        guard tag.fieldNumber == 1 else { return false }
        guard tag.wireType == .lengthDelimited else { throw .unexpectedWireType(expected: .lengthDelimited, actual: tag.wireType) }
        paths.append(try reader.readString())
        return true
    }

    public func encodeReverse(into writer: inout ReverseWireWriter) throws(ProtoError) {
        var i = paths.count &- 1
        while i >= 0 {
            writer.writeString(paths[i], fieldNumber: 1)
            i &-= 1
        }
    }
}

/// Pure Embedded Swift implementation of `google.protobuf.Empty`.
public struct ProtoEmpty: ProtoMessage, Hashable, Sendable {
    public var unknownFields: UnknownFieldStorage
    public init() { self.unknownFields = UnknownFieldStorage() }
    public mutating func decodeField(tag: FieldTag, from reader: inout WireReader) throws(ProtoError) -> Bool { false }
    public func encodeReverse(into writer: inout ReverseWireWriter) throws(ProtoError) {}
}
