module grpc::codegen_test_support;
import grpc, grpc::h2, echo_gen::pb, echo_gen::rpc, std::io, std::thread;

struct EchoSayHandler (UnaryHandler)
{
	int calls;
}

fn GrpcStatus EchoSayHandler.handle(&self, String method @unused, char[] req_payload, ByteWriter* resp_out) @dynamic
{
	self.calls++;
	EchoRequest? req = pb::decode_echo_request(req_payload, mem);
	if (catch err = req) return grpc::status_err(StatusCode.INVALID_ARGUMENT, "bad protobuf");
	defer req.free(mem);

	ulong[2] ids = { 10, 20 };
	EchoReply resp = {
		.ok = req.kind == Kind.KIND_PING,
		.text = req.text,
		.ids = ids[..],
	};
	char[] out = resp.marshal(mem);
	defer if (out.len > 0) alloc::free(mem, out.ptr);
	(void)resp_out.write(out);
	return grpc::status_ok();
}

struct CodegenSrvArgs
{
	GrpcServer* server;
	bool stop;
}

fn int codegen_server_loop(void* arg) => @pool_init(mem, 64 * 1024)
{
	CodegenSrvArgs* a = (CodegenSrvArgs*)arg;
	while (!@atomic_load(a.stop)) a.server.poll_once(5);
	return 0;
}

module grpc::codegen_test @test;
import grpc, grpc::h2, echo_gen::pb, echo_gen::rpc, grpc::codegen_test_support, std::thread;

fn void generated_proto_roundtrip_with_oneof_and_packed()
{
	float[3] weights = { 0.25f, 0.5f, 0.75f };
	EchoRequest req = {
		.text = "hello",
		.kind = Kind.KIND_DATA,
		.weights = weights[..],
		.has_meta = true,
		.meta = { .key = "env", .value = "quest3" },
	};
	char[] wire = req.marshal(mem);
	defer if (wire.len > 0) alloc::free(mem, wire.ptr);

	EchoRequest dec = pb::decode_echo_request(wire, mem)!!;
	defer dec.free(mem);
	test::eq(dec.text, "hello");
	test::eq(dec.kind, Kind.KIND_DATA);
	test::eq(dec.weights.len, 3);
	test::eq_approx(dec.weights[2], 0.75f, places: 5);
	test::eq(dec.has_meta, true);
	test::eq(dec.meta.key, "env");
	test::eq(dec.meta.value, "quest3");

	// Oneof with zero-valued scalar must preserve active branch on wire.
	ChatFrame f0 = {
		.seq = 4,
		.body_case = CODE,
		.body = { .code = 0 },
	};
	char[] f0_wire = f0.marshal(mem);
	defer if (f0_wire.len > 0) alloc::free(mem, f0_wire.ptr);
	ChatFrame f0_dec = pb::decode_chat_frame(f0_wire, mem)!!;
	defer f0_dec.free(mem);
	test::eq(f0_dec.seq, 4u);
	test::eq(f0_dec.body_case, ChatFrameBodyCase.CODE);
	test::eq(f0_dec.body.code, 0u);

	// Oneof with nested message branch.
	ChatFrame f1 = {
		.seq = 5,
		.body_case = TAG,
		.body = { .tag = { .key = "k", .value = "v" } },
	};
	char[] f1_wire = f1.marshal(mem);
	defer if (f1_wire.len > 0) alloc::free(mem, f1_wire.ptr);
	ChatFrame f1_dec = pb::decode_chat_frame(f1_wire, mem)!!;
	defer f1_dec.free(mem);
	test::eq(f1_dec.body_case, ChatFrameBodyCase.TAG);
	test::eq(f1_dec.body.tag.key, "k");
	test::eq(f1_dec.body.tag.value, "v");
}

fn void generated_grpc_typed_rpc()
{
	GrpcServer srv;
	srv.init(mem, "127.0.0.1", 0)!!;
	defer srv.free();

	EchoSayHandler handler;
	srv.register_unary(rpc::ECHO_SERVICE_SAY, &handler);

	ushort port = srv.local_port()!!;
	CodegenSrvArgs args = { .server = &srv, .stop = false };
	Thread th;
	th.create(&codegen_test_support::codegen_server_loop, &args)!!;
	defer { @atomic_store(args.stop, true); (void)th.join(); }

	GrpcClient client;
	client.connect_tcp(mem, "127.0.0.1", (int)port)!!;
	defer client.free();

	EchoRequest req = { .text = "ping", .kind = Kind.KIND_PING };
	EchoReply resp = rpc::echo_service_say(&client, &req, mem)!!;
	defer resp.free(mem);
	test::eq(resp.ok, true);
	test::eq(resp.text, "ping");
	test::eq(resp.ids.len, 2);
	test::eq(resp.ids[1], 20uL);
}
