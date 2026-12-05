# grpc.c3l

Standalone, zero-dependency standard gRPC (Protobuf v3 + HTTP/2) library for C3 0.8.x.

## Layers

- **`grpc::pb`** (`src/protobuf/`): Protobuf v3 wire primitives, growable `PbEncoder`, zero-copy slice `PbDecoder`, and compile-time reflection codec macros (`@PbField`, `@PbSint`, `@PbFixed`, `@PbOneof`, `pb::encode`, `pb::marshal`, `pb::decode`, `pb::free_msg`).
- **`grpc::h2`** (`src/h2/`): RFC 7541 HPACK (static table, dynamic table, full Appendix B Huffman codec), RFC 9113 frame codec, and non-blocking `H2Conn` state machine with flow control and `CONTINUATION` reassembly.
- **`grpc::transport`** (`src/transport/`): `Transport` interface plus non-blocking `TcpTransport` / `TcpListener` (`TCP_NODELAY`, `MSG_NOSIGNAL`/`SO_NOSIGPIPE`, h2c prior knowledge; pluggable seam for TLS + ALPN `"h2"`).
- **`grpc`** (`src/grpc/`): 5-byte gRPC Length-Prefixed-Message framing, status codes, percent-encoded `grpc-message`, `GrpcClient` (blocking unary, async unary, typed `grpc::unary_call`, bidirectional streaming), and multi-client `GrpcServer`.
- **`tools/proto_gen.c3`**: Pure-C3 zero-dependency proto3 code generator producing tagged C3 0.8.x (`<name>_pb.c3`, `<name>_grpc.c3`) and ES module JS (`proto_gen.js`, compatible with both Node.js and `fastjs` without `BigInt` or `TextEncoder`).

## Usage

Add `"grpc"` to `"dependencies"` in `project.json` (with `grpc.c3l` in a `dependency-search-paths` directory):

```c3
import grpc, grpc::h2, grpc::pb;
```

### Zero-codegen Protobuf & typed unary RPCs with C3 macros

Tag any C3 struct with `@PbField(n)` (`@PbSint(n)`, `@PbFixed(n)`, `@PbOneof`) — no `.proto` file required for C3-only schemas:

```c3
struct HelloReq
{
	String name @PbField(1);
	int delta @PbSint(2);
}

HelloReq req = { .name = "world", .delta = -3 };
char[] wire = pb::marshal(mem, &req);
defer if (wire.len > 0) alloc::free(mem, wire.ptr);

HelloReq dec = pb::decode{HelloReq}(wire, mem)!;
defer pb::free_msg(mem, &dec);

// Typed unary RPC directly over GrpcClient:
HelloResp resp = grpc::unary_call{HelloReq, HelloResp}(&client, "/pkg.Svc/Hello", &req, mem)!;
defer pb::free_msg(mem, &resp);
```

### Generate C3 & JS codecs from `.proto`

Using the pure-C3 generator target:

```bash
c3c run proto-gen -- path/to/schema.proto \
  --c3-out path/to/gen \
  --c3-module myschema \
  --js-out path/to/proto_gen.js
```

Or standalone without building the project:

```bash
c3c compile-run tools/proto_gen.c3 -- path/to/schema.proto \
  --c3-out path/to/gen \
  --c3-module myschema \
  --js-out path/to/proto_gen.js
```

Or inline at compile time with C3 `$exec` (requires `--trust=full`):

```c3
$exec("tools/proto_gen.c3", { "path/to/schema.proto", "--c3-stdout=pb", "--no-header" });
```

### Run tests

```bash
c3c test --test-noleak
```
