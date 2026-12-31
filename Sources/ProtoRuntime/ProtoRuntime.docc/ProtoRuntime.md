# ``ProtoRuntime``

Typed and table-driven dynamic Protocol Buffers runtime featuring a hot/cold-split parser VM, `SlabArena`, Proto3 canonical JSON, compressed envelopes, and Well-Known Types.

## Overview

`ProtoRuntime` builds Layer 2 on top of ``ProtoWire``, `JSON`, and `ByteCodecs`:

- **Typed Messages with Progressive Disclosure**: Conform to ``ProtoMessage`` with just three requirements (`init()`, `decodeField(tag:from:)`, `encodeReverse(into:)`) to get single-pass reverse serialization, zero-copy `Span<UInt8>` decoding, lossless ``UnknownFieldStorage``, and monomorphized ``encodeDelimitedStream(_:)``.
- **Table-Driven Parser VM (`HyperTable` + `HyperParser`)**: Compile a declarative ``MessageSchema`` once into a hot/cold-split ``CompiledTable`` of 64-bit ``FieldOp`` bytecode instructions, parse zero-copy ``DynamicMessage`` views into a reusable ``SlabArena``, and optionally recompile with ``AccessProfile`` PGO telemetry.
- **Compressed & Delimited Framing**: ``ProtoEnvelope`` integrates our local `ByteCodecs` (`Deflate`/`Inflate` zlib & raw, plus `Brotli` with shared-dictionary compression).
- **Canonical Proto3 JSON & Well-Known Types**: ``HyperJSON`` refuses everything that isn't JSON to the letter, and reads and writes numbers exactly; ``ProtoTimestamp``, ``ProtoDuration``, ``ProtoAny``, ``ProtoFieldMask``, and ``ProtoEmpty`` run cleanly with zero `Foundation`.

## Topics

### Guides
- <doc:ProtobufBestPractices>

### Typed Messages & Schema Hygiene
- ``ProtoMessage``
- ``UnknownFieldStorage``
- ``FieldPresence``
- ``ProtoOpenEnum``
- ``ProtoClosedEnum``
- ``encodeDelimitedStream(_:)``
- ``DelimitedStreamBuilder``

### Table-Driven Parser VM & Arena
- ``MessageSchema``
- ``SchemaBuilder``
- ``FieldDescriptor``
- ``FieldKind``
- ``FieldOp``
- ``CompiledTable``
- ``AccessProfile``
- ``SlabArena``
- ``ArenaWordList``
- ``DynamicMessage``
- ``HyperParser``

### Framing, Compression & JSON
- ``ProtoEnvelope``
- ``ProtoCompression``
- ``HyperJSON``

### Well-Known Types
- ``ProtoTimestamp``
- ``ProtoDuration``
- ``ProtoAny``
- ``ProtoFieldMask``
- ``ProtoEmpty``
