// ReverseWriter.swift — Single-pass back-to-front Protocol Buffers encoder ("Protobuf Is Almost Streamable").
//
// Because Protobuf requires varint length prefixes *before* submessage and packed payloads,
// forward encoders must make two full passes over the object graph (measure, then serialize).
// `ReverseWireWriter` writes from the tail of a `UniqueArray<UInt8>` toward index 0 so every
// nested length prefix is computed in O(1) as `writtenCount - endMark` in a single pass!

/// A single-owner, single-pass back-to-front Protocol Buffers binary encoder.
///
/// Write fields in reverse order (or inside ``withLengthDelimited(fieldNumber:_:)`` scopes)
/// to serialize arbitrarily nested messages in **one pass** with **zero size-precomputation traversal**.
///
/// ```swift
/// var writer = ReverseWireWriter(initialCapacity: 256)
/// writer.withLengthDelimited(fieldNumber: 2) { sub in
///     sub.writeString("hello", fieldNumber: 1)
/// }
/// writer.writeVarint(42, fieldNumber: 1)
/// let bytes = writer.finish()
/// ```
public struct ReverseWireWriter: ~Copyable, Sendable {
    private var storage: UniqueArray<UInt8>
    /// Current write cursor moving downward from `capacity` to `0`.
    private var head: Int

    /// Creates a reverse encoder with `initialCapacity` bytes pre-allocated.
    public init(initialCapacity: Int = 256) {
        let cap = max(64, initialCapacity)
        var arr = UniqueArray<UInt8>(capacity: cap)
        for _ in 0..<cap { arr.append(0) }
        self.storage = arr
        self.head = cap
    }

    /// Number of encoded wire bytes written so far.
    @inline(__always)
    public var writtenCount: Int { storage.count &- head }

    /// A lifetime-bound zero-copy view of all bytes written so far (in correct forward wire order!).
    public var span: Span<UInt8> {
        @_lifetime(borrow self)
        get { storage.span.extracting(head..<storage.count) }
    }

    /// Ensures at least `needed` bytes of headroom exist before `head`, growing and right-aligning if needed.
    @inline(never)
    private mutating func grow(for needed: Int) {
        let used = writtenCount
        let newCap = max(storage.count &* 2, used &+ needed &+ 64)
        var next = UniqueArray<UInt8>(capacity: newCap)
        let newHead = newCap &- used
        for _ in 0..<newHead { next.append(0) }
        do {
            let oldSpan = storage.span
            for i in head..<storage.count {
                next.append(oldSpan[i])
            }
        }
        storage = next
        head = newHead
    }

    @inline(__always)
    private mutating func ensureRoom(_ n: Int) {
        if head < n { grow(for: n) }
    }

    // MARK: Raw Primitives (Prepend Before Head)

    /// Prepends raw bytes directly before `head`.
    @inline(__always)
    public mutating func prependRawBytes(_ bytes: borrowing Span<UInt8>) {
        let n = bytes.count
        guard n > 0 else { return }
        ensureRoom(n)
        let dstStart = head &- n
        var ms = storage.mutableSpan
        for i in 0..<n {
            ms[dstStart &+ i] = bytes[i]
        }
        head = dstStart
    }

    /// Prepends a Base-128 varint using a stack `InlineArray<10, UInt8>`.
    @inline(__always)
    public mutating func prependVarint(_ value: UInt64) {
        var tmp = InlineArray<10, UInt8>(repeating: 0)
        let n = Varint.encodeToInline(value, into: &tmp)
        prependRawBytes(tmp.span.extracting(first: n))
    }

    /// Prepends a 32-bit unsigned varint.
    @inline(__always)
    public mutating func prependVarint(_ value: UInt32) {
        prependVarint(UInt64(value))
    }

    /// Prepends a ``FieldTag``.
    @inline(__always)
    public mutating func prependTag(fieldNumber: UInt32, wireType: WireType) {
        prependVarint(FieldTag(fieldNumber: fieldNumber, wireType: wireType).rawValue)
    }

    /// Prepends a 32-bit little-endian integer.
    @inline(__always)
    public mutating func prependFixed32(_ value: UInt32) {
        ensureRoom(4)
        head &-= 4
        var ms = storage.mutableSpan
        var raw = ms.mutableBytes
        raw.storeBytes(of: value.littleEndian, toByteOffset: head, as: UInt32.self)
    }

    /// Prepends a 64-bit little-endian integer.
    @inline(__always)
    public mutating func prependFixed64(_ value: UInt64) {
        ensureRoom(8)
        head &-= 8
        var ms = storage.mutableSpan
        var raw = ms.mutableBytes
        raw.storeBytes(of: value.littleEndian, toByteOffset: head, as: UInt64.self)
    }

    // MARK: Tagged Field Writers (Payload First, Then Tag)

    public mutating func writeVarint(_ value: UInt64, fieldNumber: UInt32) {
        prependVarint(value)
        prependTag(fieldNumber: fieldNumber, wireType: .varint)
    }

    public mutating func writeInt32(_ value: Int32, fieldNumber: UInt32) {
        prependVarint(UInt64(bitPattern: Int64(value)))
        prependTag(fieldNumber: fieldNumber, wireType: .varint)
    }

    public mutating func writeInt64(_ value: Int64, fieldNumber: UInt32) {
        prependVarint(UInt64(bitPattern: value))
        prependTag(fieldNumber: fieldNumber, wireType: .varint)
    }

    public mutating func writeSInt32(_ value: Int32, fieldNumber: UInt32) {
        prependVarint(ZigZag.encode(value))
        prependTag(fieldNumber: fieldNumber, wireType: .varint)
    }

    public mutating func writeSInt64(_ value: Int64, fieldNumber: UInt32) {
        prependVarint(ZigZag.encode(value))
        prependTag(fieldNumber: fieldNumber, wireType: .varint)
    }

    public mutating func writeBool(_ value: Bool, fieldNumber: UInt32) {
        prependVarint(value ? 1 as UInt64 : 0)
        prependTag(fieldNumber: fieldNumber, wireType: .varint)
    }

    public mutating func writeFixed32(_ value: UInt32, fieldNumber: UInt32) {
        prependFixed32(value)
        prependTag(fieldNumber: fieldNumber, wireType: .fixed32)
    }

    public mutating func writeSFixed32(_ value: Int32, fieldNumber: UInt32) {
        writeFixed32(UInt32(bitPattern: value), fieldNumber: fieldNumber)
    }

    public mutating func writeFloat(_ value: Float, fieldNumber: UInt32) {
        writeFixed32(value.bitPattern, fieldNumber: fieldNumber)
    }

    public mutating func writeFixed64(_ value: UInt64, fieldNumber: UInt32) {
        prependFixed64(value)
        prependTag(fieldNumber: fieldNumber, wireType: .fixed64)
    }

    public mutating func writeSFixed64(_ value: Int64, fieldNumber: UInt32) {
        writeFixed64(UInt64(bitPattern: value), fieldNumber: fieldNumber)
    }

    public mutating func writeDouble(_ value: Double, fieldNumber: UInt32) {
        writeFixed64(value.bitPattern, fieldNumber: fieldNumber)
    }

    /// Writes a length-delimited `bytes` field in one pass.
    public mutating func writeBytes(_ bytes: borrowing Span<UInt8>, fieldNumber: UInt32) {
        prependRawBytes(bytes)
        prependVarint(UInt64(bytes.count))
        prependTag(fieldNumber: fieldNumber, wireType: .lengthDelimited)
    }

    /// Writes a length-delimited UTF-8 `string` field directly from `UTF8Span` in one pass.
    public mutating func writeString(_ text: String, fieldNumber: UInt32) {
        writeBytes(text.utf8Span.span, fieldNumber: fieldNumber)
    }

    /// Writes a length-delimited submessage or packed field in **O(1) passes**!
    ///
    /// Records the current byte mark, executes `body(&self)`, measures `writtenCount - mark`,
    /// and prepends the exact varint length and field tag immediately with zero size-precomputation pass.
    public mutating func withLengthDelimited<E: Error>(
        fieldNumber: UInt32,
        emitIfEmpty: Bool = true,
        _ body: (inout ReverseWireWriter) throws(E) -> Void
    ) throws(E) {
        let mark = writtenCount
        try body(&self)
        let length = writtenCount &- mark
        if length == 0 && !emitIfEmpty { return }
        prependVarint(UInt64(length))
        prependTag(fieldNumber: fieldNumber, wireType: .lengthDelimited)
    }

    /// Writes a packed repeated `uint32` array in one pass (iterating back-to-front).
    public mutating func writePackedUInt32(_ values: borrowing Span<UInt32>, fieldNumber: UInt32) {
        guard values.count > 0 else { return }
        let mark = writtenCount
        var i = values.count &- 1
        while i >= 0 {
            prependVarint(values[i])
            i &-= 1
        }
        prependVarint(UInt64(writtenCount &- mark))
        prependTag(fieldNumber: fieldNumber, wireType: .lengthDelimited)
    }

    /// Writes a packed repeated `uint64` array in one pass.
    public mutating func writePackedUInt64(_ values: borrowing Span<UInt64>, fieldNumber: UInt32) {
        guard values.count > 0 else { return }
        let mark = writtenCount
        var i = values.count &- 1
        while i >= 0 {
            prependVarint(values[i])
            i &-= 1
        }
        prependVarint(UInt64(writtenCount &- mark))
        prependTag(fieldNumber: fieldNumber, wireType: .lengthDelimited)
    }

    /// Writes a packed repeated `sint32` array in one pass.
    public mutating func writePackedSInt32(_ values: borrowing Span<Int32>, fieldNumber: UInt32) {
        guard values.count > 0 else { return }
        let mark = writtenCount
        var i = values.count &- 1
        while i >= 0 {
            prependVarint(ZigZag.encode(values[i]))
            i &-= 1
        }
        prependVarint(UInt64(writtenCount &- mark))
        prependTag(fieldNumber: fieldNumber, wireType: .lengthDelimited)
    }

    /// Writes a packed repeated `fixed32` / `float` array in one pass.
    public mutating func writePackedFixed32(_ values: borrowing Span<UInt32>, fieldNumber: UInt32) {
        guard values.count > 0 else { return }
        let byteLen = values.count &* 4
        ensureRoom(byteLen)
        head &-= byteLen
        var ms = storage.mutableSpan
        var raw = ms.mutableBytes
        for i in 0..<values.count {
            raw.storeBytes(of: values[i].littleEndian, toByteOffset: head &+ i &* 4, as: UInt32.self)
        }
        prependVarint(UInt64(byteLen))
        prependTag(fieldNumber: fieldNumber, wireType: .lengthDelimited)
    }

    /// Writes a packed repeated `fixed64` / `double` array in one pass.
    public mutating func writePackedFixed64(_ values: borrowing Span<UInt64>, fieldNumber: UInt32) {
        guard values.count > 0 else { return }
        let byteLen = values.count &* 8
        ensureRoom(byteLen)
        head &-= byteLen
        var ms = storage.mutableSpan
        var raw = ms.mutableBytes
        for i in 0..<values.count {
            raw.storeBytes(of: values[i].littleEndian, toByteOffset: head &+ i &* 8, as: UInt64.self)
        }
        prependVarint(UInt64(byteLen))
        prependTag(fieldNumber: fieldNumber, wireType: .lengthDelimited)
    }

    /// Resets the write cursor to empty in O(1) while retaining allocated slab capacity for reuse.
    public mutating func reset() {
        head = storage.count
    }

    /// Copies the serialized Protobuf bytes into a contiguous `[UInt8]` while keeping the slab warm for ``reset()``.
    public borrowing func copyBytes() -> [UInt8] {
        let count = storage.count &- head
        let start = head
        let end = storage.count
        return [UInt8](capacity: count) { out in
            let s = storage.span
            for i in start..<end { out.append(s[i]) }
        }
    }

    /// Materializes the serialized Protobuf message into a contiguous `[UInt8]`.
    public consuming func finish() -> [UInt8] {
        let count = storage.count &- head
        let start = head
        let end = storage.count
        let buf = self.storage
        return [UInt8](capacity: count) { out in
            let s = buf.span
            for i in start..<end { out.append(s[i]) }
        }
    }
}
