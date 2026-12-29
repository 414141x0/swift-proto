// WireFormat.swift — Protobuf wire types, packed 32-bit FieldTag, ZigZag codecs,
// and 64-bit packed zero-copy WireRange descriptors.

/// The six wire types defined by the Protocol Buffers binary encoding specification.
@frozen
public enum WireType: UInt8, Equatable, Hashable, BitwiseCopyable, Sendable {
    /// Base-128 variable-length integer (`int32`, `int64`, `uint32`, `uint64`, `sint32`, `sint64`, `bool`, `enum`).
    case varint = 0
    /// 64-bit little-endian fixed value (`fixed64`, `sfixed64`, `double`).
    case fixed64 = 1
    /// Length-prefixed payload (`string`, `bytes`, embedded messages, packed repeated fields).
    case lengthDelimited = 2
    /// Legacy start-of-group delimiter (proto2 / editions delimited encoding).
    case startGroup = 3
    /// Legacy end-of-group delimiter (proto2 / editions delimited encoding).
    case endGroup = 4
    /// 32-bit little-endian fixed value (`fixed32`, `sfixed32`, `float`).
    case fixed32 = 5
}

/// A compact 32-bit packed Protobuf field tag combining `(fieldNumber << 3) | wireType`.
@frozen
public struct FieldTag: Equatable, Hashable, BitwiseCopyable, Sendable {
    /// Maximum legal Protobuf field number (`2^29 - 1 = 536_870_911`).
    public static let maxFieldNumber: UInt32 = 0x1FFF_FFFF

    /// Raw packed `(fieldNumber << 3) | wireType` wire representation.
    public let rawValue: UInt32

    /// Creates a tag from a validated field number and wire type.
    @inlinable @inline(__always)
    public init(fieldNumber: UInt32, wireType: WireType) {
        self.rawValue = (fieldNumber &<< 3) | UInt32(wireType.rawValue)
    }

    /// Creates a tag from a raw varint wire value, validating field number bounds and wire type.
    @inlinable @inline(__always)
    public init(rawValue: UInt32) throws(ProtoError) {
        let field = rawValue &>> 3
        let wtRaw = UInt8(truncatingIfNeeded: rawValue & 0x07)
        guard field > 0 && field <= Self.maxFieldNumber else { throw .invalidTag }
        guard let wt = WireType(rawValue: wtRaw) else { throw .unsupportedWireType(wtRaw) }
        self.rawValue = (field &<< 3) | UInt32(wt.rawValue)
    }

    /// Decoded 1-based Protobuf field number (`1...536_870_911`).
    @inlinable @inline(__always)
    public var fieldNumber: UInt32 { rawValue &>> 3 }

    /// Decoded wire type.
    @inlinable @inline(__always)
    public var wireType: WireType {
        WireType(rawValue: UInt8(truncatingIfNeeded: rawValue & 0x07)) ?? .varint
    }

    /// Number of bytes required to encode this tag as a varint (`1...5`).
    @inlinable @inline(__always)
    public var encodedSize: Int { Varint.encodedSize(rawValue) }

    /// `true` if `fieldNumber` lies in the Protobuf implementation-reserved range (`19000...19999`).
    @inlinable @inline(__always)
    public var isReservedImplementationNumber: Bool {
        let n = fieldNumber
        return n >= 19_000 && n <= 19_999
    }
}

/// Branchless ZigZag encoding for signed integers (`sint32`, `sint64`).
///
/// Maps small negative integers to small unsigned varints (`0 → 0, -1 → 1, 1 → 2, -2 → 3, ...`).
public enum ZigZag {
    @inlinable @inline(__always)
    public static func encode(_ value: Int32) -> UInt32 {
        UInt32(bitPattern: (value &<< 1) ^ (value &>> 31))
    }

    @inlinable @inline(__always)
    public static func decode(_ value: UInt32) -> Int32 {
        Int32(bitPattern: (value &>> 1) ^ (0 &- (value & 1)))
    }

    @inlinable @inline(__always)
    public static func encode(_ value: Int64) -> UInt64 {
        UInt64(bitPattern: (value &<< 1) ^ (value &>> 63))
    }

    @inlinable @inline(__always)
    public static func decode(_ value: UInt64) -> Int64 {
        Int64(bitPattern: (value &>> 1) ^ (0 &- (value & 1)))
    }
}

/// A compact 64-bit packed `(offset: UInt32, length: UInt32)` slice reference into a source wire buffer.
///
/// Compact 64-bit zero-copy slice descriptor: stores a reference to a `string`, `bytes`,
/// packed array, or raw submessage in a single machine word (`8` bytes) with zero heap allocation
/// and zero ARC overhead.
@frozen
public struct WireRange: Equatable, Hashable, BitwiseCopyable, Sendable {
    /// Packed representation: low 32 bits = byte offset, high 32 bits = byte length.
    public let packed: UInt64

    /// Empty range at offset `0`.
    public static let empty = WireRange(offset: 0, length: 0)

    /// Creates a compact range from an offset and byte length.
    @inlinable @inline(__always)
    public init(offset: UInt32, length: UInt32) {
        self.packed = UInt64(offset) | (UInt64(length) &<< 32)
    }

    /// Creates a compact range from `Int` bounds, clamping safely to `UInt32`.
    @inlinable @inline(__always)
    public init(offset: Int, length: Int) {
        self.init(offset: UInt32(truncatingIfNeeded: max(0, offset)), length: UInt32(truncatingIfNeeded: max(0, length)))
    }

    /// Byte offset from the beginning of the backing wire buffer.
    @inlinable @inline(__always)
    public var offset: Int { Int(UInt32(truncatingIfNeeded: packed)) }

    /// Byte length of the referenced slice.
    @inlinable @inline(__always)
    public var length: Int { Int(UInt32(truncatingIfNeeded: packed &>> 32)) }

    /// `true` when `length == 0`.
    @inlinable @inline(__always)
    public var isEmpty: Bool { length == 0 }

    /// Byte range within the backing buffer.
    @inlinable @inline(__always)
    public var range: Range<Int> { offset..<(offset &+ length) }

    /// Resolves this compact descriptor into a lifetime-bound zero-copy `Span<UInt8>` over `source`.
    @inlinable @inline(__always)
    @_lifetime(copy source)
    public func resolve(in source: Span<UInt8>) -> Span<UInt8> {
        let lo = min(offset, source.count)
        let hi = min(lo &+ length, source.count)
        return source.extracting(lo..<hi)
    }
}
