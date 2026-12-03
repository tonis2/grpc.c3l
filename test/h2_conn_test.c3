module grpc::h2_conn_test_support;
import grpc::transport, std::io;

<* One directional byte pipe shared by a MemTransport pair. *>
struct MemPipe
{
	ByteWriter buf;
	sz pos;
	bool closed;
}

fn void MemPipe.init(&self, Allocator alloc)
{
	self.buf.init(alloc, 1024);
	self.pos = 0;
	self.closed = false;
}

fn void MemPipe.free(&self)
{
	(void)self.buf.destroy();
}

<* In-memory Transport test double for deterministic HTTP/2 connection tests. *>
struct MemTransport (Transport)
{
	MemPipe* rx;
	MemPipe* tx;
}

fn sz? MemTransport.read(&self, char[] out) @dynamic
{
	sz avail = self.rx.buf.index - self.rx.pos;
	if (avail == 0)
	{
		if (self.rx.closed) return transport::EOF~;
		return transport::WOULD_BLOCK~;
	}
	sz n = avail < out.len ? avail : out.len;
	mem::copy(out.ptr, &self.rx.buf.bytes[self.rx.pos], n);
	self.rx.pos += n;
	if (self.rx.pos == self.rx.buf.index)
	{
		self.rx.buf.index = 0;
		self.rx.pos = 0;
	}
	return n;
}

fn sz? MemTransport.write(&self, char[] src) @dynamic
{
	if (self.tx.closed) return transport::IO_ERROR~;
	(void)self.tx.buf.write(src);
	return src.len;
}

fn PollFlags? MemTransport.poll(&self, bool want_write, long timeout_ms @unused) @dynamic
{
	PollFlags f = NONE;
	if (self.rx.buf.index > self.rx.pos) f |= READABLE;
	if (want_write && !self.tx.closed) f |= WRITABLE;
	if (self.rx.closed) f |= HANGUP;
	return f;
}

fn void MemTransport.close(&self) @dynamic
{
	self.tx.closed = true;
}

module grpc::h2_conn_test @test;
import grpc::h2, grpc::transport, grpc::h2_conn_test_support, std::io;

fn void h2_client_server_stream_and_flow_control()
{
	MemPipe c_to_s;
	MemPipe s_to_c;
	c_to_s.init(mem);
	s_to_c.init(mem);
	defer { c_to_s.free(); s_to_c.free(); }

	MemTransport client_tx = { .rx = &s_to_c, .tx = &c_to_s };
	MemTransport server_tx = { .rx = &c_to_s, .tx = &s_to_c };

	H2Conn client;
	H2Conn server;
	client.init(mem, &client_tx, CLIENT);
	server.init(mem, &server_tx, SERVER);
	defer { client.free(); server.free(); }

	// Exchange preface + initial SETTINGS.
	client.pump()!!;
	server.pump()!!;
	client.pump()!!;
	server.pump()!!;

	// Client opens stream 1 and sends 120 KiB (> initial 64 KiB window + multiple 16 KiB frames).
	Header[4] req_hdrs = {
		{ ":method", "POST" },
		{ ":scheme", "http" },
		{ ":path", "/game.v1.WorldService/Play" },
		{ "content-type", "application/grpc" },
	};
	StreamId sid = client.open_stream(req_hdrs[..], false)!!;
	test::eq((uint)sid, 1u);

	sz big_len = 120 * 1024;
	char[] big = mem::new_array(char, big_len);
	defer free(big);
	foreach (i, &b : big) *b = (char)(i * 31 + 7);

	client.send_data(sid, big, true)!!;

	// Pump back and forth until server receives STREAM_END.
	ByteWriter server_rx;
	server_rx.init(mem, big_len);
	defer (void)server_rx.destroy();

	bool got_headers = false;
	bool got_end = false;
	for (int iter = 0; iter < 16 && !got_end; iter++)
	{
		client.pump()!!;
		server.pump()!!;
		while (try ev = server.next_event())
		{
			defer ev.free(mem);
			switch (ev.kind)
			{
				case HEADERS:
					got_headers = true;
					test::eq((uint)ev.stream_id, 1u);
					test::eq(ev.headers[2].value, "/game.v1.WorldService/Play");
				case DATA:
					(void)server_rx.write(ev.data);
				case STREAM_END:
					got_end = true;
				default:
					assert(false, "unexpected server event");
			}
		}
	}
	test::eq(got_headers, true);
	test::eq(got_end, true);
	test::eq(server_rx.index, big_len);
	test::eq(server_rx.array_view(), big);

	// Server replies with HEADERS + DATA + TRAILERS.
	Header[2] resp_hdrs = {
		{ ":status", "200" },
		{ "content-type", "application/grpc" },
	};
	server.send_headers(sid, resp_hdrs[..], false)!!;
	char[5] body = { 'h', 'e', 'l', 'l', 'o' };
	server.send_data(sid, body[..], false)!!;
	Header[1] trailers = { { "grpc-status", "0" } };
	server.send_headers(sid, trailers[..], true)!!;

	server.pump()!!;
	client.pump()!!;

	bool c_hdrs = false;
	bool c_data = false;
	bool c_trailers = false;
	bool c_end = false;
	while (try ev = client.next_event())
	{
		defer ev.free(mem);
		switch (ev.kind)
		{
			case HEADERS:
				c_hdrs = true;
				test::eq(ev.headers[0].value, "200");
			case DATA:
				c_data = true;
				test::eq((String)ev.data, "hello");
			case TRAILERS:
				c_trailers = true;
				test::eq(ev.headers[0].name, "grpc-status");
				test::eq(ev.headers[0].value, "0");
			case STREAM_END:
				c_end = true;
			default:
				assert(false, "unexpected client event");
		}
	}
	test::eq(c_hdrs, true);
	test::eq(c_data, true);
	test::eq(c_trailers, true);
	test::eq(c_end, true);
}

fn void tcp_loopback_h2_ping_and_reset()
{
	TcpListener listener = transport::tcp_listen("127.0.0.1", 0)!!;
	defer listener.close();
	ushort port = listener.local_port()!!;

	TcpTransport client_tx = transport::tcp_connect("127.0.0.1", (int)port)!!;
	defer client_tx.close();

	// Wait briefly for kernel accept queue.
	TcpTransport server_tx;
	for (int i = 0; i < 50; i++)
	{
		if (try accepted = listener.accept())
		{
			server_tx = accepted;
			break;
		}
	}
	test::eq(server_tx.open, true);
	defer server_tx.close();

	H2Conn client;
	H2Conn server;
	client.init(mem, &client_tx, CLIENT);
	server.init(mem, &server_tx, SERVER);
	defer { client.free(); server.free(); }

	Header[2] hdrs = { { ":method", "POST" }, { ":path", "/test/Cancel" } };
	StreamId sid = client.open_stream(hdrs[..], false)!!;
	client.send_rst_stream(sid, ErrorCode.CANCEL);

	bool saw_reset = false;
	for (int i = 0; i < 20 && !saw_reset; i++)
	{
		client.step(5)!!;
		server.step(5)!!;
		while (try ev = server.next_event())
		{
			defer ev.free(mem);
			if (ev.kind == STREAM_RESET)
			{
				test::eq((uint)ev.stream_id, (uint)sid);
				test::eq(ev.error_code, ErrorCode.CANCEL);
				saw_reset = true;
			}
		}
	}
	test::eq(saw_reset, true);
}
