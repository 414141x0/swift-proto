// HyperTable.swift — Table-Driven Protobuf Schema Compiler.
//
// Compiles a declarative MessageSchema into:
//   1. A dense O(1) Hot Table indexed directly by field number (`1...hotLimit`)
//   2. A compact sorted Cold Table binary-searched only for sparse/high field numbers
//   3. Packed 64-bit `FieldOp` bytecode instructions for cache-friendly VM dispatch
//   4. Optional PGO (`AccessProfile`) recompilation that packs hot field slots into the first cache line!

public import ProtoWire

// MARK: - Field Kind & Packed 64-Bit VM Bytecode Instruction

/// Wire + semantic type of a field inside a compiled ``CompiledTable``.
@frozen
public enum FieldKind: UInt8, Equatable, Hashable, BitwiseCopyable, Sendable {
    case int32 = 1
    case int64 = 2
    case uint32 = 3
    case uint64 = 4
    case sint32 = 5
    case sint64 = 6
    case bool = 7
    case enumOpen = 8
    case fixed32 = 9
    case sfixed32 = 10
    case float = 11
    case fixed64 = 12
    case sfixed64 = 13
    case double = 14
    case string = 15
    case bytes = 16
    case message = 17

    /// Expected wire type for a singular (non-packed) occurrence of this field.
    @inlinable
    public var wireType: WireType {
        switch self {
        case .int32, .int64, .uint32, .uint64, .sint32, .sint64, .bool, .enumOpen: .varint
        case .fixed32, .sfixed32, .float: .fixed32
        case .fixed64, .sfixed64, .double: .fixed64
        case .string, .bytes, .message: .lengthDelimited
        }
    }

    /// `true` if repeated occurrences may be wire-encoded in packed length-delimited form.
    @inlinable
    public var isPackable: Bool {
        switch self {
        case .string, .bytes, .message: false
        default: true
        }
    }
}

/// A single 64-bit packed parser-VM bytecode instruction (`8` bytes).
///
/// Layout:
/// - Bits `0..31`: `fieldNumber` (`UInt32`)
/// - Bits `32..39`: `kind` (`FieldKind`)
/// - Bit `40`: `isRepeated`
/// - Bit `41`: `isHot`
/// - Bits `48..63`: `slotIndex` (`UInt16`, index into the message's scalar/range/list slot array)
@frozen
public struct FieldOp: Equatable, Hashable, BitwiseCopyable, Sendable {
    public let word: UInt64

    /// Sentinel invalid instruction (`fieldNumber == 0`).
    public static let empty = FieldOp(word: 0)

    @inlinable public init(word: UInt64) { self.word = word }

    @inlinable
    public init(fieldNumber: UInt32, kind: FieldKind, isRepeated: Bool, isHot: Bool, slotIndex: UInt16) {
        var flags: UInt64 = 0
        if isRepeated { flags |= 1 }
        if isHot { flags |= 2 }
        self.word = UInt64(fieldNumber)
            | (UInt64(kind.rawValue) &<< 32)
            | (flags &<< 40)
            | (UInt64(slotIndex) &<< 48)
    }

    @inlinable @inline(__always) public var isEmpty: Bool { word == 0 }
    @inlinable @inline(__always) public var fieldNumber: UInt32 { UInt32(truncatingIfNeeded: word) }
    @inlinable @inline(__always) public var kind: FieldKind { FieldKind(rawValue: UInt8(truncatingIfNeeded: word &>> 32)) ?? .uint64 }
    @inlinable @inline(__always) public var isRepeated: Bool { ((word &>> 40) & 1) != 0 }
    @inlinable @inline(__always) public var isHot: Bool { ((word &>> 41) & 1) != 0 }
    @inlinable @inline(__always) public var slotIndex: Int { Int(UInt16(truncatingIfNeeded: word &>> 48)) }
}

// MARK: - Declarative Field & Message Schema (Protobuf Tips #1 & #7)

/// Declarative descriptor for one field in a dynamic Protocol Buffers message schema.
public struct FieldDescriptor: Equatable, Hashable, Sendable {
    public let number: UInt32
    /// Canonical `.proto` snake_case name (Tip #1: Field Names Are Forever).
    public let name: String
    /// Proto3 canonical JSON camelCase name (automatically derived from `name` unless overridden).
    public let jsonName: String
    public let kind: FieldKind
    public let isRepeated: Bool
    /// What is in a message, for ``HyperJSON``. Without it the field can only be read as bytes.
    public let fields: [FieldDescriptor]

    public init(
        number: UInt32,
        name: String,
        jsonName: String? = nil,
        kind: FieldKind,
        isRepeated: Bool = false,
        fields: [FieldDescriptor] = []
    ) {
        self.number = number
        self.name = name
        self.jsonName = jsonName ?? Self.toLowerCamelCase(name)
        self.kind = kind
        self.isRepeated = isRepeated
        self.fields = fields
    }

    /// Converts Protobuf `snake_case` field names into canonical Proto3 `lowerCamelCase` JSON names.
    public static func toLowerCamelCase(_ snake: String) -> String {
        let s = snake.utf8Span.span
        var capNext = false
        let out = [UInt8](capacity: s.count) { buf in
            for i in 0..<s.count {
                let b = s[i]
                if b == 0x5F { // '_'
                    capNext = buf.count > 0
                } else if capNext && b >= 0x61 && b <= 0x7A {
                    buf.append(b &- 32)
                    capNext = false
                } else {
                    buf.append(b)
                    capNext = false
                }
            }
        }
        return String(decoding: out, as: UTF8.self)
    }
}

/// Result builder for concise, declarative ``MessageSchema`` definitions.
@resultBuilder
public enum SchemaBuilder {
    public static func buildBlock(_ components: FieldDescriptor...) -> [FieldDescriptor] { components }
}

/// Declarative message schema ready to be compiled into a ``CompiledTable``.
public struct MessageSchema: Equatable, Sendable {
    public let fullName: String
    public let fields: [FieldDescriptor]

    public init(_ fullName: String, @SchemaBuilder _ build: () -> [FieldDescriptor]) {
        self.fullName = fullName
        self.fields = build()
    }

    public init(_ fullName: String, fields: [FieldDescriptor]) {
        self.fullName = fullName
        self.fields = fields
    }
}

// MARK: - Profile-Guided Optimization Telemetry

/// Records per-field access frequencies during live traffic so a ``CompiledTable`` can be
/// recompiled to pack the hottest fields into the first 64-byte L1 cache line.
public struct AccessProfile: Sendable {
    public var hitCounts: [UInt32: UInt64] = [:]
    public var messagesSampled: UInt64 = 0

    public init() {}

    @inline(__always)
    public mutating func recordHit(fieldNumber: UInt32) {
        hitCounts[fieldNumber, default: 0] &+= 1
    }
}

// MARK: - CompiledTable (Hot/Cold Split Parser VM Table)

/// A compiled, immutable, cache-optimized table-driven parser schema.
///
/// Splits fields into:
/// - **Hot dispatch table**: direct O(1) array indexing for dense field numbers `1...hotMaxFieldNumber`
/// - **Cold dispatch table**: sorted sparse array binary-searched only for high field numbers
/// - **Slot layout**: assigns lower slot indices (`0, 1, 2, ...`) to the hottest fields so active
///   message instances touch as few 64-byte cache lines as possible!
public struct CompiledTable: Sendable {
    public let fullName: String
    /// Maximum field number stored directly in the O(1) dense hot dispatch table.
    public let hotMaxFieldNumber: UInt32
    /// Total number of storage slots (scalars/ranges + repeated lists) allocated per parsed message.
    public let slotCount: Int
    /// Dense direct-indexed hot dispatch table (`hotOps[fieldNumber]`, index 0 unused).
    public let hotOps: [FieldOp]
    /// Sorted sparse table for field numbers `> hotMaxFieldNumber`.
    public let coldOps: [FieldOp]
    /// Original field descriptors indexed by `slotIndex` (for JSON / reflection / diagnostics).
    public let slotDescriptors: [FieldDescriptor]
    /// Mapping from `fieldNumber` → `slotIndex` for fast typed getters.
    /// The tables of the messages in it, by slot.
    let nested: [Int: CompiledTable]

    /// Compiles `schema` into a hot/cold split parser table.
    ///
    /// - Parameters:
    ///   - schema: The message schema to compile.
    ///   - hotLimit: Maximum field number included in the O(1) dense hot table (default: `32`).
    ///   - profile: Optional runtime ``AccessProfile`` used to place the hottest fields into the earliest cache lines.
    public static func compile(
        _ schema: MessageSchema,
        hotLimit: UInt32 = 32,
        profile: AccessProfile? = nil
    ) throws(ProtoError) -> CompiledTable {
        guard !schema.fields.isEmpty, schema.fields.count <= 256 else { throw .invalidSchema }

        // Validate uniqueness and legal field numbers
        var seen: Set<UInt32> = []
        var maxHot: UInt32 = 0
        for f in schema.fields {
            guard f.number > 0, f.number <= FieldTag.maxFieldNumber, seen.insert(f.number).inserted else {
                throw .invalidSchema
            }
            if f.number <= hotLimit && f.number > maxHot { maxHot = f.number }
        }

        // Order slots: hottest fields first (PGO if profile provided, else ascending field number)
        var ordered = schema.fields
        if let profile {
            ordered.sort { a, b in
                let ha = profile.hitCounts[a.number] ?? 0
                let hb = profile.hitCounts[b.number] ?? 0
                if ha != hb { return ha > hb }
                return a.number < b.number
            }
        } else {
            ordered.sort { $0.number < $1.number }
        }

        var hot = [FieldOp](repeating: .empty, count: Int(maxHot) &+ 1)
        var cold: [FieldOp] = []
        var nested: [Int: CompiledTable] = [:]

        for (slotIdx, desc) in ordered.enumerated() {
            let isHot = desc.number <= maxHot
            let op = FieldOp(
                fieldNumber: desc.number,
                kind: desc.kind,
                isRepeated: desc.isRepeated,
                isHot: isHot,
                slotIndex: UInt16(slotIdx)
            )
            if isHot {
                hot[Int(desc.number)] = op
            } else {
                cold.append(op)
            }
            if !desc.fields.isEmpty {
                guard desc.kind == .message else { throw .invalidSchema }
                nested[slotIdx] = try compile(MessageSchema(desc.name, fields: desc.fields), hotLimit: hotLimit)
            }
        }
        cold.sort { $0.fieldNumber < $1.fieldNumber }

        return CompiledTable(
            fullName: schema.fullName,
            hotMaxFieldNumber: maxHot,
            slotCount: ordered.count,
            hotOps: hot,
            coldOps: cold,
            slotDescriptors: ordered,
            nested: nested
        )
    }

    /// Recompiles this table using collected ``AccessProfile`` telemetry to optimize L1 cache slot order.
    public func recompile(with profile: AccessProfile, hotLimit: UInt32 = 32) throws(ProtoError) -> CompiledTable {
        try Self.compile(MessageSchema(fullName, fields: slotDescriptors), hotLimit: hotLimit, profile: profile)
    }

    /// O(1) hot-table lookup with binary-search fallback on the cold table.
    @inlinable @inline(__always)
    public func lookup(fieldNumber: UInt32) -> FieldOp {
        if fieldNumber <= hotMaxFieldNumber {
            return hotOps[Int(fieldNumber)]
        }
        // Binary search cold table
        var lo = 0
        var hi = coldOps.count &- 1
        while lo <= hi {
            let mid = (lo &+ hi) &>> 1
            let op = coldOps[mid]
            if op.fieldNumber == fieldNumber { return op }
            if op.fieldNumber < fieldNumber { lo = mid &+ 1 } else { hi = mid &- 1 }
        }
        return .empty
    }
}
