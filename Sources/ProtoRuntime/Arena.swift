// Arena.swift — Single-owner, zero-ARC-churn contiguous slab arena (`~Copyable`)
// for high-throughput table-driven Protobuf parsing.

/// A single-owner bump-allocated byte and word arena backed by `UniqueArray<UInt8>`.
///
/// `SlabArena` lets `HyperParser` allocate parsed scalar slots, repeated element arrays,
/// and submessage headers contiguously in L1/L2-friendly memory, then recycle everything
/// in O(1) via ``reset()`` with zero per-field heap allocations or ARC traffic.
public struct SlabArena: ~Copyable, Sendable {
    private var primary: UniqueArray<UInt8>
    /// Current bump cursor inside `primary`.
    public private(set) var usedBytes: Int
    /// Total cumulative allocations performed across the arena's lifetime (diagnostic counter).
    public private(set) var allocationCount: Int

    /// Creates a new arena pre-allocating `capacity` bytes (minimum 1024 bytes).
    public init(capacity: Int = 16 * 1024) {
        let cap = max(1024, capacity)
        var arr = UniqueArray<UInt8>(capacity: cap)
        for _ in 0..<cap { arr.append(0) }
        self.primary = arr
        self.usedBytes = 0
        self.allocationCount = 0
    }

    /// Current byte capacity of the arena backing slab.
    public var capacity: Int { primary.count }

    /// Lifetime-bound read-only view of allocated arena memory.
    public var bytes: RawSpan {
        @_lifetime(borrow self)
        get { primary.span.bytes.extracting(first: usedBytes) }
    }

    @inline(never)
    private mutating func grow(to minCapacity: Int) {
        let newCap = max(primary.count &* 2, minCapacity)
        var next = UniqueArray<UInt8>(capacity: newCap)
        do {
            let oldSpan = primary.span
            for i in 0..<usedBytes { next.append(oldSpan[i]) }
        }
        for _ in usedBytes..<newCap { next.append(0) }
        primary = next
    }

    /// Bump-allocates `byteCount` zero-initialized bytes aligned to `alignment` (power of two),
    /// returning the byte offset within the arena.
    public mutating func allocateBytes(_ byteCount: Int, alignment: Int = 8) -> Int {
        let alignMask = max(1, alignment) &- 1
        let aligned = (usedBytes &+ alignMask) & ~alignMask
        let end = aligned &+ max(0, byteCount)
        if end > primary.count {
            grow(to: end &+ 4096)
        }
        // Zero-initialize freshly allocated range so recycled arena regions are always clean
        var ms = primary.mutableSpan
        for i in aligned..<end { ms[i] = 0 }
        usedBytes = end
        allocationCount &+= 1
        return aligned
    }

    /// Allocates `count` zero-initialized `UInt64` slots and returns the starting byte offset.
    public mutating func allocateUInt64Slots(count: Int) -> Int {
        allocateBytes(count &* 8, alignment: 8)
    }

    /// Stores a `UInt64` value at `byteOffset` in the arena.
    @inline(__always)
    public mutating func storeUInt64(_ value: UInt64, at byteOffset: Int) {
        var ms = primary.mutableSpan
        var raw = ms.mutableBytes
        raw.storeBytes(of: value, toByteOffset: byteOffset, as: UInt64.self)
    }

    /// Loads a `UInt64` value from `byteOffset` in the arena.
    @inline(__always)
    public func loadUInt64(at byteOffset: Int) -> UInt64 {
        primary.span.bytes.load(fromByteOffset: byteOffset, as: UInt64.self)
    }

    /// Appends a single `UInt64` element to a compact arena-allocated linked/chunked vector head,
    /// returning the new `(headOffset, count)` descriptor.
    public mutating func appendWord(_ value: UInt64, into list: inout ArenaWordList) {
        if list.count == list.capacity {
            let nextCap = list.capacity == 0 ? 8 : (list.capacity &* 2)
            let newOff = allocateUInt64Slots(count: nextCap)
            if list.count > 0 {
                // Copy existing words into the new contiguous arena region
                for i in 0..<list.count {
                    let w = loadUInt64(at: list.byteOffset &+ i &* 8)
                    storeUInt64(w, at: newOff &+ i &* 8)
                }
            }
            list.byteOffset = newOff
            list.capacity = nextCap
        }
        storeUInt64(value, at: list.byteOffset &+ list.count &* 8)
        list.count &+= 1
    }

    /// Resets the bump cursor to `0` in O(1), keeping allocated memory hot for the next message batch!
    public mutating func reset() {
        usedBytes = 0
        allocationCount = 0
    }
}

/// Compact header for a repeated scalar or `WireRange` sequence stored inside a ``SlabArena``.
@frozen
public struct ArenaWordList: Equatable, BitwiseCopyable, Sendable {
    public var byteOffset: Int
    public var count: Int
    public var capacity: Int

    public static let empty = ArenaWordList(byteOffset: 0, count: 0, capacity: 0)

    @inlinable public init(byteOffset: Int, count: Int, capacity: Int) {
        self.byteOffset = byteOffset
        self.count = count
        self.capacity = capacity
    }
}
