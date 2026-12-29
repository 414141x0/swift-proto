// ForwardWriter.swift — Zero-allocation forward Protocol Buffers writer targeting OutputSpan<UInt8> & OutputRawSpan.
// Ideal for flat messages, pre-sized frames, and stack InlineArray scratch buffers.

/// Zero-allocation forward Protocol Buffers wire encoder writing directly into caller-owned
/// `OutputSpan<UInt8>` or `OutputRawSpan` buffers.
public enum ForwardWireWriter {
    @inlinable @inline(__always)
    public static func writeTag(fieldNumber: UInt32, wireType: WireType, into out: inout OutputSpan<UInt8>) throws(ProtoError) {
        try Varint.encode(UInt64(FieldTag(fieldNumber: fieldNumber, wireType: wireType).rawValue), into: &out)
    }

    @inlinable @inline(__always)
    public static func writeVarint(_ value: UInt64, fieldNumber: UInt32, into out: inout OutputSpan<UInt8>) throws(ProtoError) {
        try writeTag(fieldNumber: fieldNumber, wireType: .varint, into: &out)
        try Varint.encode(value, into: &out)
    }

    @inlinable @inline(__always)
    public static func writeSInt32(_ value: Int32, fieldNumber: UInt32, into out: inout OutputSpan<UInt8>) throws(ProtoError) {
        try writeVarint(UInt64(ZigZag.encode(value)), fieldNumber: fieldNumber, into: &out)
    }

    @inlinable @inline(__always)
    public static func writeSInt64(_ value: Int64, fieldNumber: UInt32, into out: inout OutputSpan<UInt8>) throws(ProtoError) {
        try writeVarint(ZigZag.encode(value), fieldNumber: fieldNumber, into: &out)
    }

    @inlinable @inline(__always)
    public static func writeFixed32(_ value: UInt32, fieldNumber: UInt32, into out: inout OutputSpan<UInt8>) throws(ProtoError) {
        try writeTag(fieldNumber: fieldNumber, wireType: .fixed32, into: &out)
        guard out.count &+ 4 <= out.capacity else { throw .bufferOverflow }
        let le = value.littleEndian
        out.append(UInt8(truncatingIfNeeded: le))
        out.append(UInt8(truncatingIfNeeded: le &>> 8))
        out.append(UInt8(truncatingIfNeeded: le &>> 16))
        out.append(UInt8(truncatingIfNeeded: le &>> 24))
    }

    @inlinable @inline(__always)
    public static func writeFixed64(_ value: UInt64, fieldNumber: UInt32, into out: inout OutputSpan<UInt8>) throws(ProtoError) {
        try writeTag(fieldNumber: fieldNumber, wireType: .fixed64, into: &out)
        guard out.count &+ 8 <= out.capacity else { throw .bufferOverflow }
        let le = value.littleEndian
        for shift in 0..<8 {
            out.append(UInt8(truncatingIfNeeded: le &>> UInt64(shift &* 8)))
        }
    }

    @inlinable @inline(__always)
    public static func writeBytes(_ bytes: borrowing Span<UInt8>, fieldNumber: UInt32, into out: inout OutputSpan<UInt8>) throws(ProtoError) {
        try writeTag(fieldNumber: fieldNumber, wireType: .lengthDelimited, into: &out)
        try Varint.encode(UInt64(bytes.count), into: &out)
        guard out.count &+ bytes.count <= out.capacity else { throw .bufferOverflow }
        for i in 0..<bytes.count { out.append(bytes[i]) }
    }

    @inlinable @inline(__always)
    public static func writeString(_ text: String, fieldNumber: UInt32, into out: inout OutputSpan<UInt8>) throws(ProtoError) {
        try writeBytes(text.utf8Span.span, fieldNumber: fieldNumber, into: &out)
    }

    /// Appends a little-endian 32-bit fixed value directly into an `OutputRawSpan`.
    @inlinable @inline(__always)
    public static func writeRawFixed32(_ value: UInt32, into out: inout OutputRawSpan) {
        out.append(value.littleEndian, as: UInt32.self)
    }

    /// Appends a little-endian 64-bit fixed value directly into an `OutputRawSpan`.
    @inlinable @inline(__always)
    public static func writeRawFixed64(_ value: UInt64, into out: inout OutputRawSpan) {
        out.append(value.littleEndian, as: UInt64.self)
    }
}
