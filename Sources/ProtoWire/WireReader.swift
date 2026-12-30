// WireReader.swift — Non-escapable, zero-copy Protocol Buffers wire reader over Span<UInt8>.
// Validates UTF-8 strings via SIMDKit ASCII fast-path + Swift UTF8Span, preserves unknown fields
// as zero-copy slices, and enforces strict recursion depth bounds.

import SIMDKit

/// A non-escapable, zero-copy cursor for decoding Protocol Buffers binary wire data.
///
/// `WireReader` borrows a `Span<UInt8>` for its entire lifetime without copying or retaining
/// heap memory. Nested submessages produce child `WireReader` instances borrowing subslices
/// of the same backing buffer with incremented recursion depth.
public struct WireReader: ~Escapable {
    /// Default maximum nesting depth for embedded messages and legacy groups.
    public static let defaultRecursionLimit: Int = 100

    /// The borrowed wire buffer.
    public let bytes: Span<UInt8>
    /// Current read cursor in bytes.
    public var position: Int
    /// Remaining allowed recursion depth before throwing ``ProtoError/recursionLimitExceeded``.
    public let remainingDepth: Int

    /// Creates a wire reader over `bytes`.
    @_lifetime(copy bytes)
    public init(_ bytes: Span<UInt8>, recursionLimit: Int = defaultRecursionLimit) {
        self.bytes = bytes
        self.position = 0
        self.remainingDepth = recursionLimit
    }

    /// `true` when all bytes in the current message or slice have been consumed.
    @inlinable @inline(__always)
    public var isAtEnd: Bool { position >= bytes.count }

    /// Remaining unread byte count.
    @inlinable @inline(__always)
    public var remainingCount: Int { bytes.count &- position }

    // MARK: Tags & Scalars

    /// Reads the next field tag, or returns `nil` cleanly at the end of the buffer.
    @inlinable @inline(__always)
    public mutating func nextTag() throws(ProtoError) -> FieldTag? {
        guard position < bytes.count else { return nil }
        let raw = try Varint.decode64(from: bytes, at: &position)
        guard raw <= UInt64(UInt32.max) else { throw .invalidTag }
        return try FieldTag(rawValue: UInt32(truncatingIfNeeded: raw))
    }

    @inlinable @inline(__always)
    public mutating func readVarint64() throws(ProtoError) -> UInt64 {
        try Varint.decode64(from: bytes, at: &position)
    }

    @inlinable @inline(__always)
    public mutating func readVarint32() throws(ProtoError) -> UInt32 {
        try Varint.decode32(from: bytes, at: &position)
    }

    @inlinable @inline(__always)
    public mutating func readInt32() throws(ProtoError) -> Int32 {
        Int32(bitPattern: try readVarint32())
    }

    @inlinable @inline(__always)
    public mutating func readInt64() throws(ProtoError) -> Int64 {
        Int64(bitPattern: try readVarint64())
    }

    @inlinable @inline(__always)
    public mutating func readSInt32() throws(ProtoError) -> Int32 {
        ZigZag.decode(try readVarint32())
    }

    @inlinable @inline(__always)
    public mutating func readSInt64() throws(ProtoError) -> Int64 {
        ZigZag.decode(try readVarint64())
    }

    @inlinable @inline(__always)
    public mutating func readBool() throws(ProtoError) -> Bool {
        try readVarint64() != 0
    }

    /// Reads a 32-bit little-endian `fixed32` directly from `RawSpan`.
    @inlinable @inline(__always)
    public mutating func readFixed32() throws(ProtoError) -> UInt32 {
        guard position &+ 4 <= bytes.count else { throw .truncated }
        let v = UInt32(littleEndian: bytes.bytes.load(fromByteOffset: position, as: UInt32.self))
        position &+= 4
        return v
    }

    /// Reads a 32-bit little-endian `sfixed32`.
    @inlinable @inline(__always)
    public mutating func readSFixed32() throws(ProtoError) -> Int32 {
        Int32(bitPattern: try readFixed32())
    }

    /// Reads a 64-bit little-endian `fixed64` directly from `RawSpan`.
    @inlinable @inline(__always)
    public mutating func readFixed64() throws(ProtoError) -> UInt64 {
        guard position &+ 8 <= bytes.count else { throw .truncated }
        let v = UInt64(littleEndian: bytes.bytes.load(fromByteOffset: position, as: UInt64.self))
        position &+= 8
        return v
    }

    /// Reads a 64-bit little-endian `sfixed64`.
    @inlinable @inline(__always)
    public mutating func readSFixed64() throws(ProtoError) -> Int64 {
        Int64(bitPattern: try readFixed64())
    }

    /// Reads an IEEE-754 32-bit little-endian `float`.
    @inlinable @inline(__always)
    public mutating func readFloat() throws(ProtoError) -> Float {
        Float(bitPattern: try readFixed32())
    }

    /// Reads an IEEE-754 64-bit little-endian `double`.
    @inlinable @inline(__always)
    public mutating func readDouble() throws(ProtoError) -> Double {
        Double(bitPattern: try readFixed64())
    }

    // MARK: Zero-Copy Length-Delimited Slices, UTF8Span Validation & Nested Readers

    /// Reads a length-delimited field's byte bounds as a compact 64-bit ``WireRange`` (zero copy).
    @inlinable @inline(__always)
    public mutating func readLengthDelimitedRange() throws(ProtoError) -> WireRange {
        let len64 = try readVarint64()
        guard len64 <= UInt64(bytes.count &- position) else { throw .truncated }
        // Ranges have 32 bits.
        guard position &+ Int(len64) <= Int(UInt32.max) else { throw .bufferOverflow }
        let len = Int(len64)
        let start = position
        position &+= len
        return WireRange(offset: start, length: len)
    }

    /// Reads a length-delimited field as a lifetime-bound zero-copy `Span<UInt8>`.
    @_lifetime(copy self)
    public mutating func readBytesSpan() throws(ProtoError) -> Span<UInt8> {
        let r = try readLengthDelimitedRange()
        return bytes.extracting(r.range)
    }

    /// Copies a length-delimited `bytes` field into an owned `[UInt8]` using 16-byte SIMD vector copies.
    public mutating func readBytes() throws(ProtoError) -> [UInt8] {
        let slice = try readBytesSpan()
        let n = slice.count
        guard n > 0 else { return [] }
        var out = [UInt8](repeating: 0, count: n)
        let src = slice.bytes
        var ms = out.mutableSpan
        var dst = ms.mutableBytes
        var i = 0
        while i &+ 16 <= n {
            dst.storeBytes(of: src.load(fromByteOffset: i, as: SIMD16<UInt8>.self), toByteOffset: i, as: SIMD16<UInt8>.self)
            i &+= 16
        }
        while i < n {
            dst.storeBytes(of: slice[i], toByteOffset: i, as: UInt8.self)
            i &+= 1
        }
        return out
    }

    /// Validates a length-delimited `string` field and returns a zero-copy `UTF8Span`.
    @_lifetime(copy self)
    public mutating func readUTF8Span() throws(ProtoError) -> UTF8Span {
        let slice = try readBytesSpan()
        // Fast 28 GB/s 64-byte SIMDKit ASCII pre-check before full multibyte UTF-8 state machine
        if slice.bytes.isAllASCII() {
            if let validated = try? UTF8Span(validating: slice) { return validated }
        }
        guard let validated = try? UTF8Span(validating: slice) else {
            throw .invalidUTF8
        }
        return validated
    }

    /// Reads and validates a UTF-8 `string` field into a Swift `String`.
    public mutating func readString() throws(ProtoError) -> String {
        let slice = try readBytesSpan()
        if !slice.bytes.isAllASCII() {
            guard (try? UTF8Span(validating: slice)) != nil else { throw .invalidUTF8 }
        }
        if slice.count == 0 { return "" }
        let arr = [UInt8](capacity: slice.count) { out in
            for i in 0..<slice.count { out.append(slice[i]) }
        }
        return String(decoding: arr, as: UTF8.self)
    }

    /// Creates a nested ``WireReader`` borrowing the length-delimited submessage payload,
    /// decrementing ``remainingDepth``.
    @_lifetime(copy self)
    public mutating func readSubmessageReader() throws(ProtoError) -> WireReader {
        guard remainingDepth > 0 else { throw .recursionLimitExceeded }
        let slice = try readBytesSpan()
        return WireReader(slice, recursionLimit: remainingDepth &- 1)
    }

    // MARK: Skipping & Unknown Field Capture

    /// Skips the payload of a field whose `tag` has already been read, supporting nested groups.
    public mutating func skipField(tag: FieldTag) throws(ProtoError) {
        switch tag.wireType {
        case .varint:
            _ = try readVarint64()
        case .fixed64:
            guard position &+ 8 <= bytes.count else { throw .truncated }
            position &+= 8
        case .lengthDelimited:
            _ = try readLengthDelimitedRange()
        case .fixed32:
            guard position &+ 4 <= bytes.count else { throw .truncated }
            position &+= 4
        case .startGroup:
            guard remainingDepth > 0 else { throw .recursionLimitExceeded }
            let targetField = tag.fieldNumber
            var sub = WireReader(bytes.extracting(position..<bytes.count), recursionLimit: remainingDepth &- 1)
            while let inner = try sub.nextTag() {
                if inner.wireType == .endGroup {
                    guard inner.fieldNumber == targetField else { throw .unmatchedGroupEnd }
                    position &+= sub.position
                    return
                }
                try sub.skipField(tag: inner)
            }
            throw .truncated
        case .endGroup:
            throw .unmatchedGroupEnd
        }
    }

    /// Captures the exact raw wire bytes (tag + payload) of an unknown field for lossless round-tripping.
    public mutating func captureUnknownField(tag: FieldTag, tagStartOffset: Int) throws(ProtoError) -> WireRange {
        try skipField(tag: tag)
        guard position <= Int(UInt32.max) else { throw .bufferOverflow }
        return WireRange(offset: tagStartOffset, length: position &- tagStartOffset)
    }
}
