# swift-proto

Protocol Buffers for Swift, written in Swift. It is strictly memory-safe and works in Embedded Swift.

A message says how each of its fields is read and written:

```swift
import ProtoRuntime
import ProtoWire

struct Place: ProtoMessage {
    var name = "", visits: Int64 = 0
    var unknownFields = UnknownFieldStorage()

    mutating func decodeField(tag: FieldTag, from reader: inout WireReader) throws(ProtoError) -> Bool {
        switch tag.fieldNumber {
        case 1: name = try reader.readString()
        case 2: visits = try reader.readInt64()
        default: return false
        }
        return true
    }
    // From the last to the first: so the length of a message is known when it is written.
    func encodeReverse(into writer: inout ReverseWireWriter) throws(ProtoError) {
        if visits != 0 { writer.writeInt64(visits, fieldNumber: 2) }
        if !name.isEmpty { writer.writeString(name, fieldNumber: 1) }
    }
}

let bytes = try Place(name: "Lisbon", visits: 3).serializedBytes()
let place = try Place(serializedBytes: bytes)
```

Fields that a message doesn't know are kept in `unknownFields` and written again. Without that property they are dropped.

When the kind of message is only known at run time, a schema does the same, and gives the JSON of Protocol Buffers:

```swift
let table = try CompiledTable.compile(MessageSchema("Place") {
    FieldDescriptor(number: 1, name: "name", kind: .string)
    FieldDescriptor(number: 2, name: "visits", kind: .int64)
})
var arena = SlabArena()
let message = try HyperParser.parse(bytes: bytes.span, table: table, arena: &arena)
let json = try HyperJSON.encode(message, in: arena)               // {"name":"Lisbon","visits":"3"}
let same = try HyperJSON.decodeToWire(json.span, table: table)
```

| Module | What it has |
| --- | --- |
| `ProtoWire` | Reading and writing single values, lists of numbers with SIMD |
| `ProtoRuntime` | Messages, schemas, JSON, times and durations, and `ProtoEnvelope`, which packs messages with zlib or Brotli |
| `ProtoParallel` | `ProtoBatch`, which reads, writes and checks streams of messages on all cores |

What comes from outside can't crash it, and an envelope never unpacks to more than you allow. Enums are numbers in the JSON, names of enums aren't known, a map is the list of its entries, and the well-known types have no JSON of their own. There is no generator for `.proto` files. A message or a stream can have 4 GB.

## Add it

```swift
.package(url: "https://github.com/414141x0/swift-proto.git", .upToNextMinor(from: "0.2.1"))
```

Needs Swift 6.4 and macOS, iOS, tvOS or visionOS 27. `swift test` runs the tests, `Tools/audit.sh` builds everything as Embedded Swift.
