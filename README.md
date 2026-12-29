# swift-proto

A high-performance, pure Embedded Swift Protocol Buffers ecosystem built exclusively on our modular Swift libraries (`swift-simd`, `swift-cg/ByteCodecs`, `swift-parallel`, `swift-executors`, `swift-gpu`) with **zero Apple frameworks** and **zero `unsafe` code**.

## Layered Architecture

1. **`ProtoWire`** — Zero-copy `~Escapable` `WireReader` (`Span<UInt8>` / `RawSpan` / `UTF8Span`), single-pass back-to-front `ReverseWireWriter` (`UniqueArray<UInt8>`), `ForwardWireWriter` (`OutputSpan<UInt8>` / `OutputRawSpan`), `SIMDKit`-accelerated packed varints (`deinterleaved()`, `.widened`, `ByteMask.nibbles`), and NEON `vqtbl4q_u8` `Base64SIMD`.
2. **`ProtoRuntime`** — Typed `ProtoMessage` + `ProtoOpenEnum`/`ProtoClosedEnum` + stack `FieldPresence<let Words: Int>` (`InlineArray`), compiled hot/cold split `CompiledTable` (64-bit `FieldOp` bytecode + PGO recompilation) + `HyperParser` + `SlabArena`, canonical Proto3 `HyperJSON`, `ByteCodecs`-compressed `ProtoEnvelope` (zlib/deflate/Brotli + shared dictionary), and pure Embedded Well-Known Types.
3. **`ProtoParallel`** — Multi-core delimited batch decode/encode/validate/project via `Parallel` & `Executors`, plus reusable `GPUDevice` compute engines (`GPUVarintDecoder`, `GPUJSONTapeEngine`, `GPUFloatScaler`) built on 4×-coarsened workgroup Brent-Kung prefix scans and stream compaction.

## Build & Verify (macOS + iOS Pure Embedded Swift & Live Apple Silicon Metal GPU)

```zsh
# Audit zero Apple imports / zero unsafe, build macOS + iOS arm64 pure Embedded Swift, and run CPU SIMD/Parallel benchmarks
zsh Tools/test.sh

# Run live Apple Silicon Metal GPU verification & benchmarks (GPUScanPipeline, GPUVarintDecoder, GPUJSONTapeEngine, GPUMatrixMultiplier)
zsh Tools/gpu-bench.sh
```
