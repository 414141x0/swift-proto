# Schema Evolution & Architecture Best Practices

Design principles embedded directly into `ProtoRuntime`'s API surface.

## HyperTable Hot/Cold Splitting & PGO

Most real-world Protobuf messages populate a small hot subset of their declared fields. ``CompiledTable`` separates low, frequently used field numbers into a dense O(1) direct-indexed array (`hotOps`) and sparse/high field numbers into a compact sorted cold array (`coldOps`) searched only on cold hits.

Passing a live ``AccessProfile`` into ``CompiledTable/recompile(with:hotLimit:)`` packs the highest-frequency field slots into the earliest 64-byte L1 cache lines of each message's ``SlabArena`` record.

## Protobuf Hygiene Baked Into Types

- **Field Names Are Forever**: ``FieldDescriptor`` separates immutable wire `number`, canonical `.proto` `name`, and Proto3 JSON `jsonName` (accepting both on decode).
- **Compress Your Protos**: Use ``ProtoEnvelope`` with `.zlib` or `.brotli` (optionally sharing a dictionary across similar records via `ByteCodecs`) for wire-efficient storage and transport.
- **Open vs. Closed Enums & Scoping**: Prefer scoped Swift types conforming to ``ProtoOpenEnum`` so unrecognized wire values round-trip safely without enum-alias ambiguity or crashes.
- **Unknown Field Preservation**: Keep ``UnknownFieldStorage`` enabled on proxy/gateway messages so fields from newer schema versions survive round-trips intact.
- **Strict Modularity**: Every target uses `InternalImportsByDefault` with zero transitive `import public` leaks across layers.
