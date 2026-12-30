// HyperParser.swift — Table-Driven Protobuf VM Interpreter parsing zero-copy into SlabArena.
// Zero string/bytes copies (`WireRange`), inline presence bitset,
// O(1) hot-table dispatch, and arena-backed repeated vectors.

public import ProtoWire
import SIMDKit

/// A zero-copy, lifetime-bound dynamic Protobuf message parsed by ``HyperParser``.
///
/// `DynamicMessage` borrows the original input wire `Span<UInt8>` (`~Escapable`), so reading
/// `string`, `bytes`, or nested `message` fields never copies or heap-allocates payload bytes!
/// Scalar values and repeated-field headers live inside the caller's ``SlabArena``.
public struct DynamicMessage: ~Escapable {
    /// Borrowed original wire payload (for zero-copy `WireRange` resolution).
    public let source: Span<UInt8>
    /// Compiled schema table describing field slots and types.
    public let table: CompiledTable
    /// Byte offset in the caller's ``SlabArena`` where this message's `slotCount` `UInt64` slots begin.
    public let slotsOffset: Int
    /// Inline 256-bit presence bitset (`InlineArray<4, UInt64>` — zero heap allocation).
    public var presence: FieldPresence<4>
    /// Arena-backed list of repeated field headers (`slotIndex -> ArenaWordList`), allocated lazily.
    public var repeatedLists: [Int: ArenaWordList]
    /// Zero-copy raw wire ranges of unrecognized fields encountered during parsing.
    public var unknownFieldRanges: [WireRange]

    @_lifetime(copy source)
    public init(source: Span<UInt8>, table: CompiledTable, slotsOffset: Int) {
        self.source = source
        self.table = table
        self.slotsOffset = slotsOffset
        self.presence = FieldPresence<4>()
        self.repeatedLists = [:]
        self.unknownFieldRanges = []
    }

    // MARK: Zero-Copy Typed Field Accessors

    /// `true` if `fieldNumber` appeared on the wire.
    @inline(__always)
    public func has(field fieldNumber: UInt32) -> Bool {
        let op = table.lookup(fieldNumber: fieldNumber)
        return !op.isEmpty && presence.has(bit: op.slotIndex)
    }

    /// Reads a raw 64-bit scalar slot (`uint64`, `int64`, `fixed64`, `sfixed64`, `enumOpen`, `bool`).
    @inline(__always)
    public func rawSlot(field fieldNumber: UInt32, in arena: borrowing SlabArena) -> UInt64 {
        let op = table.lookup(fieldNumber: fieldNumber)
        guard !op.isEmpty, presence.has(bit: op.slotIndex) else { return 0 }
        return arena.loadUInt64(at: slotsOffset &+ op.slotIndex &* 8)
    }

    public func uint64(field: UInt32, in arena: borrowing SlabArena) -> UInt64 { rawSlot(field: field, in: arena) }
    public func int64(field: UInt32, in arena: borrowing SlabArena) -> Int64 { Int64(bitPattern: rawSlot(field: field, in: arena)) }
    public func uint32(field: UInt32, in arena: borrowing SlabArena) -> UInt32 { UInt32(truncatingIfNeeded: rawSlot(field: field, in: arena)) }
    public func int32(field: UInt32, in arena: borrowing SlabArena) -> Int32 { Int32(bitPattern: uint32(field: field, in: arena)) }
    public func bool(field: UInt32, in arena: borrowing SlabArena) -> Bool { rawSlot(field: field, in: arena) != 0 }
    public func float(field: UInt32, in arena: borrowing SlabArena) -> Float { Float(bitPattern: uint32(field: field, in: arena)) }
    public func double(field: UInt32, in arena: borrowing SlabArena) -> Double { Double(bitPattern: rawSlot(field: field, in: arena)) }

    /// Returns the compact zero-copy ``WireRange`` for a `string`, `bytes`, or nested `message` field.
    public func wireRange(field: UInt32, in arena: borrowing SlabArena) -> WireRange {
        WireRange(offset: UInt32(truncatingIfNeeded: rawSlot(field: field, in: arena)),
                  length: UInt32(truncatingIfNeeded: rawSlot(field: field, in: arena) &>> 32))
    }

    /// Returns a lifetime-bound zero-copy `Span<UInt8>` for a `bytes`, `string`, or `message` field!
    @_lifetime(copy self)
    public func bytesSpan(field: UInt32, in arena: borrowing SlabArena) -> Span<UInt8> {
        let packed = rawSlot(field: field, in: arena)
        let r = WireRange(offset: UInt32(truncatingIfNeeded: packed), length: UInt32(truncatingIfNeeded: packed &>> 32))
        return r.resolve(in: source)
    }

    /// Returns a validated zero-copy `UTF8Span` for a `string` field.
    @_lifetime(copy self)
    public func utf8Span(field: UInt32, in arena: borrowing SlabArena) -> UTF8Span? {
        try? UTF8Span(validating: bytesSpan(field: field, in: arena))
    }

    /// Materializes a Swift `String` copy of a `string` field.
    public func string(field: UInt32, in arena: borrowing SlabArena) -> String {
        let s = bytesSpan(field: field, in: arena)
        if s.count == 0 { return "" }
        let arr = [UInt8](capacity: s.count) { out in
            for i in 0..<s.count { out.append(s[i]) }
        }
        return String(decoding: arr, as: UTF8.self)
    }

    /// Number of elements decoded into a repeated field.
    public func repeatedCount(field: UInt32) -> Int {
        let op = table.lookup(fieldNumber: field)
        guard !op.isEmpty, let list = repeatedLists[op.slotIndex] else { return 0 }
        return list.count
    }

    /// Reads the `index`-th raw 64-bit word (scalar or packed `WireRange`) of a repeated field from `arena`.
    public func repeatedWord(field: UInt32, at index: Int, in arena: borrowing SlabArena) -> UInt64 {
        let op = table.lookup(fieldNumber: field)
        guard !op.isEmpty, let list = repeatedLists[op.slotIndex], index >= 0, index < list.count else { return 0 }
        return arena.loadUInt64(at: list.byteOffset &+ index &* 8)
    }
}

// MARK: - HyperParser (Table-Driven VM Execution Engine)

/// High-throughput table-driven Protocol Buffers parser VM executing compiled ``CompiledTable`` bytecode.
public enum HyperParser {
    /// Zero-allocation, zero-ARC broker validation directly over a borrowed ``CompiledTable`` and `Span<UInt8>`.
    ///
    /// Designed for multi-core high-throughput gateways/brokers: touches zero heap allocations
    /// and zero ARC refcounts on `table`, returning the count of populated known fields.
    @inline(__always)
    public static func validate(
        bytes: Span<UInt8>,
        table: borrowing CompiledTable,
        recursionLimit: Int = WireReader.defaultRecursionLimit
    ) throws(ProtoError) -> Int {
        var reader = WireReader(bytes, recursionLimit: recursionLimit)
        var presence = FieldPresence<4>()
        let hotMax = table.hotMaxFieldNumber
        let hotSpan = table.hotOps.span

        while !reader.isAtEnd {
            guard let tag = try reader.nextTag() else { break }
            let fn = tag.fieldNumber
            let op: FieldOp = fn <= hotMax ? hotSpan[Int(fn)] : table.lookup(fieldNumber: fn)
            if op.isEmpty {
                try reader.skipField(tag: tag)
                continue
            }
            let kind = op.kind
            if op.isRepeated && kind.isPackable && tag.wireType == .lengthDelimited {
                try validatePacked(try reader.readBytesSpan(), kind)
                presence.set(bit: op.slotIndex)
                continue
            }
            guard tag.wireType == kind.wireType else {
                throw .unexpectedWireType(expected: kind.wireType, actual: tag.wireType)
            }
            switch kind {
            case .uint64, .int64, .uint32, .int32, .sint32, .sint64, .bool, .enumOpen:
                _ = try reader.readVarint64()
            case .fixed32, .sfixed32, .float:
                _ = try reader.readFixed32()
            case .fixed64, .sfixed64, .double:
                _ = try reader.readFixed64()
            case .string:
                _ = try decodeValidatedStringRange(&reader, in: bytes)
            case .bytes, .message:
                _ = try reader.readLengthDelimitedRange()
            }
            presence.set(bit: op.slotIndex)
        }
        return presence.populatedCount
    }

    private static func validatePacked(_ values: Span<UInt8>, _ kind: FieldKind) throws(ProtoError) {
        switch kind.wireType {
        case .fixed32: guard values.count & 3 == 0 else { throw .truncated }
        case .fixed64: guard values.count & 7 == 0 else { throw .truncated }
        default:
            var at = 0
            while at < values.count { _ = try Varint.decode64(from: values, at: &at) }
        }
    }

    /// Zero-allocation, zero-ARC single-field scalar projection directly from wire bytes.
    ///
    /// Skips non-target fields at wire speed without allocating an arena or copying strings.
    @inline(__always)
    public static func projectScalar(
        bytes: Span<UInt8>,
        targetField: UInt32,
        targetKind: FieldKind
    ) throws(ProtoError) -> UInt64 {
        var reader = WireReader(bytes)
        var result: UInt64 = 0
        while !reader.isAtEnd {
            guard let tag = try reader.nextTag() else { break }
            if tag.fieldNumber != targetField {
                try reader.skipField(tag: tag)
                continue
            }
            guard tag.wireType == targetKind.wireType else {
                throw .unexpectedWireType(expected: targetKind.wireType, actual: tag.wireType)
            }
            switch targetKind {
            case .uint64, .int64: result = try reader.readVarint64()
            case .uint32, .int32, .enumOpen: result = UInt64(try reader.readVarint32())
            case .sint32: result = UInt64(bitPattern: Int64(try reader.readSInt32()))
            case .sint64: result = UInt64(bitPattern: try reader.readSInt64())
            case .bool: result = try reader.readBool() ? 1 : 0
            case .fixed32, .sfixed32, .float: result = UInt64(try reader.readFixed32())
            case .fixed64, .sfixed64, .double: result = try reader.readFixed64()
            case .string, .bytes, .message: result = try reader.readLengthDelimitedRange().packed
            }
        }
        return result
    }

    /// Parses `bytes` according to `table` directly into `arena` with zero string/bytes allocations.
    @_lifetime(copy bytes)
    public static func parse(
        bytes: Span<UInt8>,
        table: CompiledTable,
        arena: inout SlabArena,
        recursionLimit: Int = WireReader.defaultRecursionLimit
    ) throws(ProtoError) -> DynamicMessage {
        var profile: AccessProfile? = nil
        return try parse(bytes: bytes, table: table, arena: &arena, profile: &profile, recursionLimit: recursionLimit)
    }

    /// Parses `bytes` according to `table`, optionally recording field hit counts into `profile` for PGO recompilation.
    @_lifetime(copy bytes)
    public static func parse(
        bytes: Span<UInt8>,
        table: CompiledTable,
        arena: inout SlabArena,
        profile: inout AccessProfile?,
        recursionLimit: Int = WireReader.defaultRecursionLimit
    ) throws(ProtoError) -> DynamicMessage {
        let slotsOffset = arena.allocateUInt64Slots(count: table.slotCount)
        var msg = DynamicMessage(source: bytes, table: table, slotsOffset: slotsOffset)
        var reader = WireReader(bytes, recursionLimit: recursionLimit)

        profile?.messagesSampled &+= 1

        while !reader.isAtEnd {
            let tagStart = reader.position
            guard let tag = try reader.nextTag() else { break }

            // O(1) Hot Table / Binary-Search Cold Table dispatch
            let op = table.lookup(fieldNumber: tag.fieldNumber)
            if op.isEmpty {
                let unknown = try reader.captureUnknownField(tag: tag, tagStartOffset: tagStart)
                msg.unknownFieldRanges.append(unknown)
                continue
            }

            profile?.recordHit(fieldNumber: tag.fieldNumber)
            let slotIdx = op.slotIndex
            let kind = op.kind

            // Packed repeated fast path!
            if op.isRepeated && kind.isPackable && tag.wireType == .lengthDelimited {
                let packedRange = try reader.readLengthDelimitedRange()
                let packedSpan = bytes.extracting(packedRange.range)
                var list = msg.repeatedLists[slotIdx] ?? .empty
                try decodePackedIntoArena(packedSpan, kind: kind, arena: &arena, list: &list)
                msg.repeatedLists[slotIdx] = list
                msg.presence.set(bit: slotIdx)
                continue
            }

            guard tag.wireType == kind.wireType else {
                throw .unexpectedWireType(expected: kind.wireType, actual: tag.wireType)
            }

            let word: UInt64 = switch kind {
            case .uint64, .int64:
                try reader.readVarint64()
            case .uint32, .int32, .enumOpen:
                UInt64(try reader.readVarint32())
            case .sint32:
                UInt64(bitPattern: Int64(try reader.readSInt32()))
            case .sint64:
                UInt64(bitPattern: try reader.readSInt64())
            case .bool:
                try reader.readBool() ? 1 : 0
            case .fixed32, .sfixed32, .float:
                UInt64(try reader.readFixed32())
            case .fixed64, .sfixed64, .double:
                try reader.readFixed64()
            case .string:
                try decodeValidatedStringRange(&reader, in: bytes).packed
            case .bytes, .message:
                try reader.readLengthDelimitedRange().packed
            }

            if op.isRepeated {
                var list = msg.repeatedLists[slotIdx] ?? .empty
                arena.appendWord(word, into: &list)
                msg.repeatedLists[slotIdx] = list
            } else {
                arena.storeUInt64(word, at: slotsOffset &+ slotIdx &* 8)
            }
            msg.presence.set(bit: slotIdx)
        }

        return msg
    }

    /// Validates a string field with `SIMDKit`'s 16-byte `isAllASCII()` fast path + `UTF8Span` without copying!
    @inline(__always)
    private static func decodeValidatedStringRange(
        _ reader: inout WireReader,
        in source: borrowing Span<UInt8>
    ) throws(ProtoError) -> WireRange {
        let r = try reader.readLengthDelimitedRange()
        let slice = source.extracting(r.range)
        if !slice.bytes.isAllASCII() {
            guard (try? UTF8Span(validating: slice)) != nil else { throw .invalidUTF8 }
        }
        return r
    }

    private static func decodePackedIntoArena(
        _ packed: borrowing Span<UInt8>,
        kind: FieldKind,
        arena: inout SlabArena,
        list: inout ArenaWordList
    ) throws(ProtoError) {
        switch kind {
        case .fixed32, .sfixed32, .float:
            guard (packed.count & 3) == 0 else { throw .truncated }
            var pos = 0
            while pos < packed.count {
                let v = UInt32(littleEndian: packed.bytes.load(fromByteOffset: pos, as: UInt32.self))
                arena.appendWord(UInt64(v), into: &list)
                pos &+= 4
            }
        case .fixed64, .sfixed64, .double:
            guard (packed.count & 7) == 0 else { throw .truncated }
            var pos = 0
            while pos < packed.count {
                let v = UInt64(littleEndian: packed.bytes.load(fromByteOffset: pos, as: UInt64.self))
                arena.appendWord(v, into: &list)
                pos &+= 8
            }
        default:
            var pos = 0
            while pos < packed.count {
                let raw = try Varint.decode64(from: packed, at: &pos)
                let word: UInt64 = switch kind {
                case .sint32: UInt64(bitPattern: Int64(ZigZag.decode(UInt32(truncatingIfNeeded: raw))))
                case .sint64: UInt64(bitPattern: ZigZag.decode(raw))
                case .bool: raw != 0 ? 1 : 0
                case .int32, .uint32, .enumOpen: UInt64(UInt32(truncatingIfNeeded: raw))
                default: raw
                }
                arena.appendWord(word, into: &list)
            }
        }
    }
}
