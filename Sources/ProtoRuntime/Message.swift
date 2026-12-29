// Message.swift — Core ProtoMessage, Open/Closed Enum protocols (Protobuf Tips #3 & #6),
// stack FieldPresence bitsets (InlineArray), lossless UnknownFieldStorage (Tip #4),
// and variadic parameter-pack serialization helpers.

public import ProtoWire

// MARK: - Lossless Unknown Field Storage (Protobuf Tip #4: Evolution Hygiene)

/// Preserves raw wire bytes of unrecognized fields so proxies, gateways, and forward-compatible
/// clients never drop fields added in newer schema versions.
public struct UnknownFieldStorage: Equatable, Hashable, Sendable {
    /// Raw encoded tag+payload wire bytes in encounter order.
    public var rawBytes: [UInt8]

    public var isEmpty: Bool { rawBytes.isEmpty }

    public init(rawBytes: [UInt8] = []) {
        self.rawBytes = rawBytes
    }

    /// Appends a raw wire slice captured by ``WireReader/captureUnknownField(tag:tagStartOffset:)``.
    public mutating func append(_ slice: borrowing Span<UInt8>) {
        rawBytes.reserveCapacity(rawBytes.count &+ slice.count)
        for i in 0..<slice.count { rawBytes.append(slice[i]) }
    }
}

// MARK: - Stack Presence Bitset (Generic Int Parameter + InlineArray)

/// Fixed-capacity stack bitset tracking explicit field presence with zero heap allocation.
///
/// Each `UInt64` word stores 64 presence bits (`Words = 1` → 64 fields, `Words = 4` → 256 fields).
public struct FieldPresence<let Words: Int>: Equatable, Hashable, Sendable {
    @usableFromInline var words: InlineArray<Words, UInt64>

    /// Creates an all-cleared presence bitset.
    public init() {
        self.words = InlineArray<Words, UInt64>(repeating: 0)
    }

    /// `true` if the field at 0-based `bit` index is explicitly present.
    @inlinable @inline(__always)
    public func has(bit: Int) -> Bool {
        let w = bit &>> 6
        guard w >= 0 && w < Words else { return false }
        return (words[w] & (1 as UInt64 &<< UInt64(bit & 63))) != 0
    }

    /// Marks the field at 0-based `bit` index as present.
    @inlinable @inline(__always)
    public mutating func set(bit: Int) {
        let w = bit &>> 6
        guard w >= 0 && w < Words else { return }
        words[w] |= (1 as UInt64 &<< UInt64(bit & 63))
    }

    /// Clears the presence bit at 0-based `bit` index.
    @inlinable @inline(__always)
    public mutating func clear(bit: Int) {
        let w = bit &>> 6
        guard w >= 0 && w < Words else { return }
        words[w] &= ~(1 as UInt64 &<< UInt64(bit & 63))
    }

    /// Total number of fields currently marked present.
    public var populatedCount: Int {
        var total = 0
        for i in 0..<Words { total &+= words[i].nonzeroBitCount }
        return total
    }

    /// Clears all presence bits in O(Words).
    public mutating func clearAll() {
        for i in 0..<Words { words[i] = 0 }
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        for i in 0..<Words where lhs.words[i] != rhs.words[i] { return false }
        return true
    }

    public func hash(into hasher: inout Hasher) {
        for i in 0..<Words { hasher.combine(words[i]) }
    }
}

// MARK: - Open vs Closed Enums (Protobuf Tips #3 & #6)

/// A proto3 / Editions open enum that preserves unrecognized numeric values losslessly
/// across wire round-trips instead of silently coercing or trapping.
///
/// Design guidance (Protobuf Tips #3 & #6):
/// - Scope enums inside their enclosing Swift message type (or use explicit prefixes in `.proto`)
///   so enum value names never collide across packages.
/// - Avoid duplicate enum aliases where distinct semantic meanings map to the same wire number;
///   prefer canonical `Int32` raw values with explicit `.unknown(Int32)` handling.
public protocol ProtoOpenEnum: Equatable, Hashable, Sendable {
    var rawValue: Int32 { get }
    init(rawValue: Int32)
    /// `true` when `rawValue` matches a known enumerator in this schema version.
    var isRecognized: Bool { get }
}

/// A proto2 / Editions closed enum where unrecognized values on the wire are routed into
/// the enclosing message's ``UnknownFieldStorage`` rather than stored in the field.
public protocol ProtoClosedEnum: Equatable, Hashable, Sendable {
    var rawValue: Int32 { get }
    init?(recognizedRawValue: Int32)
}

// MARK: - ProtoMessage (Single-Pass Reverse Serialization + Zero-Copy Decoding)

/// A strongly typed Protocol Buffers message supporting zero-copy ``WireReader`` decoding
/// and single-pass back-to-front ``ReverseWireWriter`` serialization.
///
/// Conforming types only need to implement:
/// 1. ``init()``
/// 2. ``decodeField(tag:from:)``
/// 3. ``encodeReverse(into:)``
///
/// Progressive disclosure: high-level `serializedBytes()`, `init(serializedBytes:)`,
/// submessage nesting, and unknown field preservation work automatically out of the box.
public protocol ProtoMessage: Equatable, Sendable {
    /// Creates a message with all fields at their Protobuf default values.
    init()

    /// Lossless storage for unrecognized fields encountered during decoding.
    var unknownFields: UnknownFieldStorage { get set }

    /// Decodes a single field identified by `tag` from `reader`.
    ///
    /// - Returns: `true` if the field was recognized and consumed, or `false` to have the
    ///   runtime automatically capture the field's raw bytes into ``unknownFields``.
    mutating func decodeField(tag: FieldTag, from reader: inout WireReader) throws(ProtoError) -> Bool

    /// Encodes all populated fields into `writer` in reverse order (single-pass serialization).
    ///
    /// For nested submessages, call `try writer.withLengthDelimited(fieldNumber:) { sub in try child.encodeReverse(into: &sub) }`.
    func encodeReverse(into writer: inout ReverseWireWriter) throws(ProtoError)
}

extension ProtoMessage {
    /// Default empty unknown-field storage for lightweight messages that opt out of capturing unknowns.
    public var unknownFields: UnknownFieldStorage {
        get { UnknownFieldStorage() }
        set {}
    }

    /// Decodes all fields from a borrowed ``WireReader`` until EOF, preserving unknown fields.
    public mutating func decode(from reader: inout WireReader) throws(ProtoError) {
        while !reader.isAtEnd {
            let tagStart = reader.position
            guard let tag = try reader.nextTag() else { break }
            let handled = try decodeField(tag: tag, from: &reader)
            if !handled {
                let rawRange = try reader.captureUnknownField(tag: tag, tagStartOffset: tagStart)
                unknownFields.append(reader.bytes.extracting(rawRange.range))
            }
        }
    }

    /// Decodes a message directly from a `Span<UInt8>` with zero extra input copies.
    public init(serializedBytes bytes: Span<UInt8>, recursionLimit: Int = WireReader.defaultRecursionLimit) throws(ProtoError) {
        self.init()
        var reader = WireReader(bytes, recursionLimit: recursionLimit)
        try decode(from: &reader)
    }

    /// Convenience initializer decoding from a `[UInt8]` buffer.
    public init(serializedBytes bytes: [UInt8], recursionLimit: Int = WireReader.defaultRecursionLimit) throws(ProtoError) {
        try self.init(serializedBytes: bytes.span, recursionLimit: recursionLimit)
    }

    /// Encodes `self` (including preserved ``unknownFields``) in a single pass using ``ReverseWireWriter``.
    public func serializedBytes(initialCapacity: Int = 256) throws(ProtoError) -> [UInt8] {
        var writer = ReverseWireWriter(initialCapacity: initialCapacity)
        if !unknownFields.isEmpty {
            writer.prependRawBytes(unknownFields.rawBytes.span)
        }
        try encodeReverse(into: &writer)
        return writer.finish()
    }

    /// Encodes `self` as a length-delimited submessage inside an existing ``ReverseWireWriter`` in O(1) passes.
    public func encodeSubmessage(fieldNumber: UInt32, into writer: inout ReverseWireWriter) throws(ProtoError) {
        try writer.withLengthDelimited(fieldNumber: fieldNumber) { sub throws(ProtoError) in
            if !unknownFields.isEmpty {
                sub.prependRawBytes(unknownFields.rawBytes.span)
            }
            try encodeReverse(into: &sub)
        }
    }
}

// MARK: - Monomorphized Heterogeneous Delimited Stream Builder (Zero Existentials!)

/// A compile-time-composed node capable of emitting one or more length-delimited Protobuf frames.
public protocol DelimitedStreamNode {
    func emitDelimited(into out: inout [UInt8]) throws(ProtoError)
}

/// Leaf node wrapping any concrete ``ProtoMessage``.
public struct DelimitedLeaf<M: ProtoMessage>: DelimitedStreamNode {
    public let message: M
    @inlinable public init(_ message: M) { self.message = message }

    @inlinable
    public func emitDelimited(into out: inout [UInt8]) throws(ProtoError) {
        let payload = try message.serializedBytes()
        var lenBuf = InlineArray<10, UInt8>(repeating: 0)
        let lenBytes = Varint.encodeToInline(UInt64(payload.count), into: &lenBuf)
        out.reserveCapacity(out.count &+ lenBytes &+ payload.count)
        for i in 0..<lenBytes { out.append(lenBuf[i]) }
        out += payload
    }
}

/// Statically fused pair of heterogeneous ``DelimitedStreamNode`` nodes (zero existential boxing).
public struct DelimitedPair<First: DelimitedStreamNode, Second: DelimitedStreamNode>: DelimitedStreamNode {
    public let first: First
    public let second: Second
    @inlinable public init(_ first: First, _ second: Second) { self.first = first; self.second = second }

    @inlinable
    public func emitDelimited(into out: inout [UInt8]) throws(ProtoError) {
        try first.emitDelimited(into: &out)
        try second.emitDelimited(into: &out)
    }
}

/// Result builder fusing heterogeneous ``ProtoMessage`` values into one monomorphized delimited stream.
@resultBuilder
public enum DelimitedStreamBuilder {
    @inlinable public static func buildExpression<M: ProtoMessage>(_ message: M) -> DelimitedLeaf<M> {
        DelimitedLeaf(message)
    }
    @inlinable public static func buildPartialBlock<N: DelimitedStreamNode>(first: N) -> N { first }
    @inlinable public static func buildPartialBlock<A: DelimitedStreamNode, B: DelimitedStreamNode>(
        accumulated: A,
        next: B
    ) -> DelimitedPair<A, B> {
        DelimitedPair(accumulated, next)
    }
}

/// Encodes a heterogeneous sequence of ``ProtoMessage`` values into a single length-delimited
/// binary stream (`varint(len) || payload`) with zero existential boxing.
@inlinable
public func encodeDelimitedStream<Root: DelimitedStreamNode>(
    @DelimitedStreamBuilder _ build: () -> Root
) throws(ProtoError) -> [UInt8] {
    var out: [UInt8] = []
    try build().emitDelimited(into: &out)
    return out
}
