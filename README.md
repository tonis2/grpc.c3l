# grpc.c3l

Standalone, zero-dependency standard gRPC (Protobuf v3 + HTTP/2) library for C3 0.8.x.

## Layers

- **`grpc::pb`** (`src/protobuf/`): Protobuf v3 wire primitives, growable `PbEncoder`, and zero-copy slice `PbDecoder`.
- **`grpc::h2`** (`src/h2/`): RFC 7541 HPACK (static table, dynamic table, full Appendix B Huffman codec), RFC 9113 frame codec, and non-blocking `H2Conn` state machine with flow control and `CONTINUATION` reassembly.
- **`grpc::transport`** (`src/transport/`): `Transport` interface plus non-blocking `TcpTransport` / `TcpListener` (`TCP_NODELAY`, `MSG_NOSIGNAL`/`SO_NOSIGPIPE`, h2c prior knowledge; pluggable seam for TLS + ALPN `"h2"`).
- **`grpc`** (`src/grpc/`): 5-byte gRPC Length-Prefixed-Message framing, status codes, percent-encoded `grpc-message`, `GrpcClient` (blocking unary, async unary, bidirectional streaming), and multi-client `GrpcServer`.
- **`tools/proto_gen.py`**: Zero-dependency Python 3 proto3 code generator producing idiomatic C3 0.8.x (`<name>_pb.c3`, `<name>_grpc.c3`) and ES module JS (`proto_gen.js`, compatible with both Node.js and `fastjs` without `BigInt` or `TextEncoder`).

## Usage

Add `"grpc"` to `"dependencies"` in `project.json` (with `grpc.c3l` in a `dependency-search-paths` directory):

```c3
import grpc, grpc::h2, grpc::pb;
```

### Generate C3 & JS codecs from `.proto`

```bash
python3 tools/proto_gen.py path/to/schema.proto \
  --c3-out path/to/gen/ \
  --c3-module myschema \
  --js-out path/to/proto_gen.js
```

### Run tests

```bash
c3c test --test-noleak
```
