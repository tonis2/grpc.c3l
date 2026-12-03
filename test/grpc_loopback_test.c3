module grpc::loopback_test_support;
import grpc, grpc::h2, grpc::pb, std::io, std::thread;

<* Echoes Handshake-style request or returns FAILED_PRECONDITION on hash mismatch. *>
struct TestHandshakeHandler (UnaryHandler)
{
	String expected_hash;
}

fn GrpcStatus TestHandshakeHandler.handle(&self, String method @unused, char[] req_payload, ByteWriter* resp_out) @dynamic
{
	PbDecoder dec = pb::decoder_init(req_payload);
	uint version = 0;
	String nav_hash = "";
	while (!dec.eof())
	{
		PbTag tag = dec.next_tag() ?? (PbTag){};
		switch (tag.field_number)
		{
			case 1: version = dec.read_uint32() ?? 0;
			case 2: nav_hash = dec.read_string() ?? "";
			default: (void)dec.skip_field(tag.wire_type);
		}
	}
	if (version != 1) return grpc::status_err(StatusCode.INVALID_ARGUMENT, "bad protocol version");

	PbEncoder enc;
	enc.init(mem);
	defer enc.free();
	bool ok = nav_hash == self.expected_hash;
	enc.write_bool(1, ok);
	if (!ok) enc.write_string(2, "nav hash mismatch");
	enc.write_uint32(3, 600);
	enc.write_string(4, self.expected_hash);
	(void)resp_out.write(enc.bytes());
	return grpc::status_ok();
}

<* Returns a non-OK gRPC status with special characters to test percent-encoding. *>
struct TestErrorHandler (UnaryHandler)
{
	int calls;
}

fn GrpcStatus TestErrorHandler.handle(&self, String method @unused, char[] req_payload @unused, ByteWriter* resp_out @unused) @dynamic
{
	self.calls++;
	return grpc::status_err(StatusCode.PERMISSION_DENIED, "banned 100%: invalid token\n");
}

<* Echoes every received bidi message with a sequence prefix until client half-closes. *>
struct TestPlayHandler (BidiHandler)
{
	int opens;
	int messages;
	int half_closes;
	int closes;
}

fn void TestPlayHandler.on_open(&self, GrpcServer* srv @unused, ConnId conn_id @unused, StreamId stream_id @unused, String method @unused) @dynamic
{
	self.opens++;
}

fn void TestPlayHandler.on_message(&self, GrpcServer* srv, ConnId conn_id, StreamId stream_id, char[] payload) @dynamic
{
	self.messages++;
	PbEncoder enc;
	enc.init(mem);
	defer enc.free();
	enc.write_uint64(1, (ulong)self.messages);
	enc.write_bytes(2, payload);
	(void)srv.send_stream_message(conn_id, stream_id, enc.bytes());
}

fn void TestPlayHandler.on_half_close(&self, GrpcServer* srv, ConnId conn_id, StreamId stream_id) @dynamic
{
	self.half_closes++;
	(void)srv.finish_stream(conn_id, stream_id, StatusCode.OK, "bye");
}

fn void TestPlayHandler.on_close(&self, GrpcServer* srv @unused, ConnId conn_id @unused, StreamId stream_id @unused) @dynamic
{
	self.closes++;
}

struct ServerThreadArgs
{
	GrpcServer* server;
	bool stop;
}

fn int run_server_loop(void* arg) => @pool_init(mem, 64 * 1024)
{
	ServerThreadArgs* a = (ServerThreadArgs*)arg;
	while (!@atomic_load(a.stop))
	{
		a.server.poll_once(5);
	}
	return 0;
}

module grpc::loopback_test @test;
import grpc, grpc::h2, grpc::pb, grpc::loopback_test_support, std::thread;

fn void framing_and_percent_encoding_unit()
{
	String raw = "bad token 100%\nline2";
	String enc = grpc::percent_encode_message(raw, mem);
	defer enc.free(mem);
	test::eq(enc, "bad token 100%25%0Aline2");

	String dec = grpc::percent_decode_message(enc, mem);
	defer dec.free(mem);
	test::eq(dec, raw);

	// Compressed flag != 0 must fail cleanly.
	char[6] compressed = { 1, 0, 0, 0, 1, 'x' };
	test::@error(grpc::try_decode_grpc_frame(compressed[..]), grpc::COMPRESSION_UNSUPPORTED);

	// Oversized payload must fail cleanly.
	char[6] huge = { 0, 0x01, 0x00, 0x00, 0x00, 'x' };
	test::@error(grpc::try_decode_grpc_frame(huge[..], max_size: 1024), grpc::MESSAGE_TOO_LARGE);
}

fn void tcp_loopback_unary_and_bidi_streaming()
{
	GrpcServer srv;
	srv.init(mem, "127.0.0.1", 0)!!;
	defer srv.free();

	TestHandshakeHandler hs_handler = { .expected_hash = "338f1337fd753386" };
	TestErrorHandler err_handler;
	TestPlayHandler play_handler;

	srv.register_unary("/game.v1.AuthService/Handshake", &hs_handler);
	srv.register_unary("/game.v1.AuthService/Forbidden", &err_handler);
	srv.register_bidi("/game.v1.WorldService/Play", &play_handler);

	ushort port = srv.local_port()!!;

	ServerThreadArgs args = { .server = &srv, .stop = false };
	Thread server_thread;
	server_thread.create(&loopback_test_support::run_server_loop, &args)!!;
	defer
	{
		@atomic_store(args.stop, true);
		(void)server_thread.join();
	}

	GrpcClient client;
	client.connect_tcp(mem, "127.0.0.1", (int)port)!!;
	defer client.free();

	// 1. Unary OK with protobuf request & response.
	PbEncoder req;
	req.init(mem);
	defer req.free();
	req.write_uint32(1, 1);
	req.write_string(2, "338f1337fd753386");

	UnaryResponse r1 = client.unary("/game.v1.AuthService/Handshake", req.bytes(), mem)!!;
	defer r1.free(mem);
	test::eq(r1.status, StatusCode.OK);

	PbDecoder rdec = pb::decoder_init(r1.payload);
	bool hs_ok = false;
	uint tick_ms = 0;
	String srv_hash = "";
	while (!rdec.eof())
	{
		PbTag t = rdec.next_tag()!!;
		switch (t.field_number)
		{
			case 1: hs_ok = rdec.read_bool()!!;
			case 3: tick_ms = rdec.read_uint32()!!;
			case 4: srv_hash = rdec.read_string()!!;
			default: rdec.skip_field(t.wire_type)!!;
		}
	}
	test::eq(hs_ok, true);
	test::eq(tick_ms, 600u);
	test::eq(srv_hash, "338f1337fd753386");

	// 2. Unary Trailers-Only error with percent-encoded grpc-message.
	UnaryResponse r2 = client.unary("/game.v1.AuthService/Forbidden", {}, mem)!!;
	defer r2.free(mem);
	test::eq(r2.status, StatusCode.PERMISSION_DENIED);
	test::eq(r2.message, "banned 100%: invalid token\n");

	// 3. Unknown route -> UNIMPLEMENTED.
	UnaryResponse r3 = client.unary("/game.v1.AuthService/DoesNotExist", {}, mem)!!;
	defer r3.free(mem);
	test::eq(r3.status, StatusCode.UNIMPLEMENTED);

	// 4. Bidirectional streaming RPC: send 5 messages, read 5 echoed messages, half-close & check trailers.
	StreamId play_id = client.open_bidi("/game.v1.WorldService/Play")!!;
	for (int i = 1; i <= 5; i++)
	{
		PbEncoder msg;
		msg.init(mem);
		defer msg.free();
		msg.write_uint32(1, (uint)i);
		client.send_message(play_id, msg.bytes())!!;
	}
	client.half_close(play_id)!!;

	int received = 0;
	bool ended = false;
	for (int iter = 0; iter < 100 && !ended; iter++)
	{
		client.step(10)!!;
		while (true)
		{
			char[]? payload = client.recv_message(play_id, mem);
			if (catch err = payload)
			{
				if (err == grpc::STREAM_EOF) ended = true;
				break;
			}
			defer if (payload.len > 0) alloc::free(mem, payload.ptr);
			received++;
			PbDecoder d = pb::decoder_init(payload);
			test::eq(d.next_tag()!!.field_number, 1u);
			test::eq(d.read_uint64()!!, (ulong)received);
		}
	}
	test::eq(received, 5);
	test::eq(ended, true);
	GrpcStatus final_st = client.stream_status(play_id)!!;
	test::eq(final_st.code, StatusCode.OK);
	test::eq(final_st.message, "bye");
	client.close_stream(play_id);
}
