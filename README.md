# grpc.c3l

Standalone standard gRPC (Protobuf v3 + HTTP/2 + TLS 1.3) library for C3 0.8.x.

## Layers

- **`grpc::pb`** (`src/protobuf/`): Protobuf v3 wire primitives, growable `PbEncoder`, zero-copy slice `PbDecoder`, and compile-time reflection codec macros (`@PbField`, `@PbSint`, `@PbFixed`, `@PbOneof`, `pb::encode`, `pb::marshal`, `pb::decode`, `pb::free_msg`).
- **`grpc::h2`** (`src/h2/`): RFC 7541 HPACK (static table, dynamic table, full Appendix B Huffman codec), RFC 9113 frame codec, and non-blocking `H2Conn` state machine with flow control and `CONTINUATION` reassembly.
- **`grpc::transport`** (`src/transport/`): `Transport` interface, non-blocking `TcpTransport` / `TcpListener` (`TCP_NODELAY`, `MSG_NOSIGNAL`/`SO_NOSIGPIPE`, h2c prior knowledge), and `TlsConfig` / `TlsTransport` (TLS 1.3 + TLS 1.2 + ALPN `"h2"` + SNI/X.509 verification backed by statically linked Mbed TLS 3.6.x via `lib/<target>/libgrpc_tls.a`).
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

### TLS 1.3 / ALPN `"h2"` (opt-in `-D GRPC_TLS`)

By default `grpc.c3l` is 100% pure C3 with zero native library dependencies (`h2c`). Pass `-D GRPC_TLS` (or add `"GRPC_TLS"` to `"features"` in `project.json`) to enable statically linked Mbed TLS 3.6.x (`lib/<target>/libgrpc_tls.a`) — `@link` pulls in `grpc_tls` automatically only when `GRPC_TLS` is enabled.

`GrpcClient.connect_tls` verifies server certificates against OS root CAs (or a caller-supplied PEM bundle) and negotiates ALPN `"h2"` over TLS 1.3 (with TLS 1.2 fallback). `GrpcServer.init_tls` accepts non-blocking TLS connections using a server PEM certificate chain and private key.

```c3
GrpcClient client;
client.connect_tls(mem, "game.example.org", 443, {
	.ca_pem = optional_ca_pem, // omit to use system root CAs
})!;
defer client.free();
```

Rebuild the prebuilt static Mbed TLS archive for a target with:

```bash
native/build-mbedtls.sh [linux-x64|linux-aarch64|android-aarch64|macos-aarch64|macos-x64|windows-x64]
```

### Run tests

```bash
c3c test --test-noleak              # pure C3 (no TLS native lib needed)
c3c test --test-noleak -D GRPC_TLS  # full suite including TLS 1.3 + ALPN h2
```
