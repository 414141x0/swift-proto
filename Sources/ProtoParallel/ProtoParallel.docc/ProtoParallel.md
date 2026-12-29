# ``ProtoParallel``

Multi-core and GPU-accelerated Protocol Buffers batch processing powered by our local `Parallel`, `Executors`, and `GPU` libraries.

## Overview

`ProtoParallel` is Layer 3 of `swift-proto`, scaling delimited message batches, packed varint columns, and Proto3 JSON documents across Apple Silicon CPU cores and GPUs:

- **Multi-Core CPU Processing**: ``ProtoBatch`` indexes length-delimited streams linearly and fans out decoding, reverse serialization, zero-ARC `HyperParser.validate` broker validation, and columnar scalar projection across CPU cores via `swift-parallel`'s `Range<Int>.concurrentMap` / `concurrentReduce` and `swift-executors`'s per-worker ``Executors/WorkerCheckout`` arenas.
- **Composable GPU Parallel Engines**: Built on `swift-gpu`'s ``GPU/GPUScanPipeline`` and ``GPU/GPUCompactPipeline``, ``GPUVarintDecoder`` decodes packed varints in parallel via terminator compaction and scatter-decode, while ``GPUJSONTapeEngine`` runs a 3-state associative Quote-FSM monoid prefix scan + depth scan entirely on the GPU in 2 fused submits.

## Topics

### Multi-Core CPU Processing
- ``ProtoBatch``

### GPU Parallel Engines
- ``GPUVarintDecoder``
- ``GPUJSONTapeEngine``
- ``GPUJSONTapeEntry``
- ``GPUJSONTokenKind``
- ``GPUFloatScaler``
