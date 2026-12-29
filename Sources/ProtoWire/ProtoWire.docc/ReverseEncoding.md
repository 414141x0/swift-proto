# Single-Pass Reverse Encoding

Why Protocol Buffers is "almost streamable," and how ``ReverseWireWriter`` serializes arbitrarily nested messages in a single pass.

## The Length-Prefix Trap

Protobuf's binary wire format prefixes every nested submessage and packed repeated array with a Base-128 varint byte length *before* its payload. A naive forward encoder must therefore either:

1. Traverse the entire message graph twice (first computing every nested size, then writing bytes forward), or
2. Allocate temporary buffers for every nested message and copy them upward.

## Back-to-Front Serialization

``ReverseWireWriter`` resolves this by maintaining a single `UniqueArray<UInt8>` slab and writing downward from the tail toward index `0`:

```swift
var writer = ReverseWireWriter(initialCapacity: 256)
try writer.withLengthDelimited(fieldNumber: 2) { sub in
    sub.writeString("swift-proto", fieldNumber: 1)
}
writer.writeVarint(42, fieldNumber: 1)
let wireBytes = writer.finish()
```

Inside ``ReverseWireWriter/withLengthDelimited(fieldNumber:emitIfEmpty:_:)``, the writer captures `mark = writtenCount`, runs the closure, computes `length = writtenCount - mark` in O(1), and prepends the exact varint length and field tag directly ahead of the child bytes—with **zero size-precomputation pass** and **zero per-submessage heap allocation**.
