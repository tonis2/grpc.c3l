<*
 Non-blocking multi-client gRPC over HTTP/2 server supporting unary and bidirectional streaming RPCs.

 Drives TCP accept and all active client connections from a single poll_once() call so callers
 can embed the server cleanly into either a single-threaded game tick loop or a dedicated I/O thread.
*>
module grpc;
import grpc::h2, grpc::transport, std::collections::list, std::collections::map, std::io, std::net;

<* Unique monotonically increasing identifier for each accepted client connection. *>
typedef ConnId @constinit = ulong;

<* Implemented by application code to handle one unary RPC route. *>
interface UnaryHandler
{
	<* Process req_payload and write serialized response bytes into resp_out. *>
	fn GrpcStatus handle(String method, char[] req_payload, ByteWriter* resp_out);
}

<* Implemented by application code to handle one bidirectional streaming RPC route. *>
interface BidiHandler
{
	<* Called once after response headers are queued for a newly opened bidi stream. *>
	fn void on_open(GrpcServer* server, ConnId conn_id, StreamId stream_id, String method);
	<* Called for each decoded Protobuf message payload sent by the client. *>
	fn void on_message(GrpcServer* server, ConnId conn_id, StreamId stream_id, char[] payload);
	<* Called when the client half-closes its write side (END_STREAM). *>
	fn void on_half_close(GrpcServer* server, ConnId conn_id, StreamId stream_id);
	<* Called when the stream is reset or the client connection drops. *>
	fn void on_close(GrpcServer* server, ConnId conn_id, StreamId stream_id);
}

<* Kind of active server-side RPC stream. *>
enum ServerStreamKind : char @local
{
	UNARY,
	BIDI,
}

<* Per-stream server state inside one client connection. *>
struct ServerStream @local
{
	StreamId id;
	ServerStreamKind kind;
	String method;
	UnaryHandler unary_handler;
	BidiHandler bidi_handler;
	ByteWriter rx_buf;
	sz rx_pos;
	bool closed;
}

<* One accepted TCP client connection. Heap-allocated so &conn.tcp and &conn.tls stay address-stable. *>
struct ServerConn @local
{
	ConnId id;
	TcpTransport tcp;
	bool use_tls @feat(GRPC_TLS);
	TlsTransport tls @feat(GRPC_TLS);
	H2Conn h2;
	List {ServerStream} streams;
}

<* Multi-client gRPC over HTTP/2 server (cleartext h2c, or TLS 1.3/1.2 with `-D GRPC_TLS`). *>
struct GrpcServer
{
	<* Owns listener routes, connection objects, and buffers. *>
	Allocator allocator;
	TcpListener listener;
	<* Non-null when initialized with init_tls(); shared across accepted connections. *>
	TlsConfig* tls_cfg @feat(GRPC_TLS);
	ConnId next_conn_id;
	uint max_message_size;
	HashMap {String, UnaryHandler} unary_routes;
	HashMap {String, BidiHandler} bidi_routes;
	<* Heap-allocated active connections so &c.tcp and &c.tls never move when the list grows. *>
	List {ServerConn*} conns;
}

<*
 Start listening for gRPC over HTTP/2 (h2c) connections on host:port. Call free() when done.

 @param [&inout] allocator : "Owns server state and accepted connections"
 @param [in] host : "Bind address (e.g. \"127.0.0.1\" or \"0.0.0.0\")"
 @param port : "TCP port (0 selects an ephemeral port)"
 @param backlog : "OS TCP listen backlog"
 @require host.len > 0 : "Host must not be empty"
 @require port >= 0 && port <= 65535 : "Port out of range"

 @return? transport::LISTEN_FAILED, transport::IO_ERROR
*>
fn void? GrpcServer.init(&self, Allocator allocator, String host, int port, int backlog = 64)
{
	*self = {};
	self.allocator = allocator;
	self.listener = transport::tcp_listen(host, port, backlog)!;
	self.next_conn_id = 1;
	self.max_message_size = DEFAULT_MAX_MESSAGE_SIZE;
	self.unary_routes.init(allocator);
	self.bidi_routes.init(allocator);
	self.conns.init(allocator);
}

<*
 Start listening for TLS-encrypted gRPC over HTTP/2 connections on host:port. Call free() when done.

 @param [&inout] allocator : "Owns server state, TLS configuration, and accepted connections"
 @param [in] host : "Bind address (e.g. \"127.0.0.1\" or \"0.0.0.0\")"
 @param port : "TCP port (0 selects an ephemeral port)"
 @param tls_opts : "Server PEM certificate chain, private key, and ALPN options"
 @param backlog : "OS TCP listen backlog"
 @require host.len > 0 : "Host must not be empty"
 @require port >= 0 && port <= 65535 : "Port out of range"
 @require tls_opts.cert_pem.len > 0 : "Server certificate PEM must not be empty"
 @require tls_opts.key_pem.len > 0 : "Server private key PEM must not be empty"

 @return? transport::TLS_CONFIG_FAILED, transport::TLS_UNSUPPORTED, transport::LISTEN_FAILED, transport::IO_ERROR
*>
fn void? GrpcServer.init_tls(&self, Allocator allocator, String host, int port, TlsServerOptions tls_opts, int backlog = 64)
{
	$if $feat(GRPC_TLS):
		TlsConfig* cfg = alloc::new(allocator, TlsConfig);
		defer catch alloc::free(allocator, cfg);
		cfg.init_server(tls_opts)!;
		defer catch cfg.free();

		self.init(allocator, host, port, backlog)!;
		self.tls_cfg = cfg;
	$else
		(void)allocator;
		(void)host;
		(void)port;
		(void)tls_opts;
		(void)backlog;
		return transport::TLS_UNSUPPORTED~;
	$endif
}

<* Close the listener, disconnect all clients, and free server memory. *>
fn void GrpcServer.free(&self)
{
	foreach (c : self.conns)
	{
		destroy_server_conn(self, c, notify: false);
	}
	self.conns.free();
	self.unary_routes.free();
	self.bidi_routes.free();
	self.listener.close();
	$if $feat(GRPC_TLS):
		if (self.tls_cfg != null)
		{
			self.tls_cfg.free();
			alloc::free(self.allocator, self.tls_cfg);
			self.tls_cfg = null;
		}
	$endif
}

<*
 Query the bound TCP port (especially useful when initialized with port 0).

 @return "Bound local TCP port"
 @return? transport::CLOSED, transport::IO_ERROR
*>
fn ushort? GrpcServer.local_port(&self) => self.listener.local_port();

<* Return the number of currently connected client sockets. *>
fn sz GrpcServer.connection_count(&self) @inline => self.conns.len();

<*
 Register a unary RPC handler for full_method (e.g. "/game.v1.AuthService/Handshake").

 @param [in] full_method : "Full gRPC path starting with '/'"
 @param handler : "Handler interface; caller keeps underlying object alive while registered"
 @require full_method.len > 1 && full_method[0] == '/' : "Method path must start with '/'"
*>
fn void GrpcServer.register_unary(&self, String full_method, UnaryHandler handler)
{
	self.unary_routes.set(full_method, handler);
}

<*
 Register a bidirectional streaming RPC handler for full_method.

 @param [in] full_method : "Full gRPC path starting with '/'"
 @param handler : "Handler interface; caller keeps underlying object alive while registered"
 @require full_method.len > 1 && full_method[0] == '/' : "Method path must start with '/'"
*>
fn void GrpcServer.register_bidi(&self, String full_method, BidiHandler handler)
{
	self.bidi_routes.set(full_method, handler);
}

<* Look up a connection pointer by ConnId. *>
fn ServerConn*? find_conn(GrpcServer* srv, ConnId id) @local
{
	foreach (c : srv.conns)
	{
		if (c.id == id) return c;
	}
	return CONN_NOT_FOUND~;
}

<* Look up a stream index within a ServerConn. *>
fn sz? find_server_stream(ServerConn* c, StreamId id) @local
{
	foreach (i, &s : c.streams)
	{
		if (s.id == id) return i;
	}
	return STREAM_NOT_FOUND~;
}

<* Free one ServerStream's owned buffers. *>
fn void free_server_stream(ServerStream* s, Allocator allocator) @local
{
	if (s.method.len > 0) s.method.free(allocator);
	(void)s.rx_buf.destroy();
}

<* Notify open bidi handlers (when notify is true) and free a ServerConn. *>
fn void destroy_server_conn(GrpcServer* srv, ServerConn* c, bool notify) @local
{
	foreach (&s : c.streams)
	{
		if (notify && s.kind == BIDI && !s.closed)
		{
			s.closed = true;
			s.bidi_handler.on_close(srv, c.id, s.id);
		}
		free_server_stream(s, srv.allocator);
	}
	c.streams.free();
	c.h2.free();
	$if $feat(GRPC_TLS):
		if (c.use_tls)
		{
			c.tls.free();
		}
	$endif
	c.tcp.close();
	alloc::free(srv.allocator, c);
}

<* Send a gRPC Trailers-Only error response on stream id. *>
fn void send_trailers_only(ServerConn* c, StreamId id, StatusCode code, String msg, Allocator alloc) @local
{
	String code_str = string::format(alloc, "%d", (uint)code);
	defer code_str.free(alloc);

	if (msg.len > 0)
	{
		String enc_msg = percent_encode_message(msg, alloc);
		defer enc_msg.free(alloc);
		Header[4] hdrs = {
			{ ":status", "200" },
			{ "content-type", "application/grpc" },
			{ "grpc-status", code_str },
			{ "grpc-message", enc_msg },
		};
		(void)c.h2.send_headers(id, hdrs[..], true);
	}
	else
	{
		Header[3] hdrs = {
			{ ":status", "200" },
			{ "content-type", "application/grpc" },
			{ "grpc-status", code_str },
		};
		(void)c.h2.send_headers(id, hdrs[..], true);
	}
}

<* Send trailing gRPC HEADERS (END_STREAM) after initial headers were already sent. *>
fn void send_trailers(ServerConn* c, StreamId id, StatusCode code, String msg, Allocator alloc) @local
{
	String code_str = string::format(alloc, "%d", (uint)code);
	defer code_str.free(alloc);

	if (msg.len > 0)
	{
		String enc_msg = percent_encode_message(msg, alloc);
		defer enc_msg.free(alloc);
		Header[2] hdrs = {
			{ "grpc-status", code_str },
			{ "grpc-message", enc_msg },
		};
		(void)c.h2.send_headers(id, hdrs[..], true);
	}
	else
	{
		Header[1] hdrs = {
			{ "grpc-status", code_str },
		};
		(void)c.h2.send_headers(id, hdrs[..], true);
	}
}

<*
 Send one Protobuf message on an open server-side bidirectional stream.

 @param conn_id : "Client connection identifier from BidiHandler"
 @param stream_id : "Stream identifier from BidiHandler"
 @param [in] payload : "Serialized Protobuf message bytes"

 @return? CONN_NOT_FOUND, STREAM_NOT_FOUND, CONNECTION_CLOSED
*>
fn void? GrpcServer.send_stream_message(&self, ConnId conn_id, StreamId stream_id, char[] payload)
{
	ServerConn* c = find_conn(self, conn_id)!;
	(void)find_server_stream(c, stream_id)!;

	ByteWriter framed;
	framed.init(self.allocator, FRAME_PREFIX_SIZE + payload.len);
	defer (void)framed.destroy();
	encode_grpc_frame(payload, &framed);
	c.h2.send_data(stream_id, framed.array_view(), false) ?? CONNECTION_CLOSED~!;
}

<*
 Finish a server-side bidirectional stream by sending gRPC trailers (END_STREAM).

 @param conn_id : "Client connection identifier"
 @param stream_id : "Stream identifier"
 @param status : "Final gRPC status code"
 @param [in] message : "Optional status detail message"

 @return? CONN_NOT_FOUND, STREAM_NOT_FOUND
*>
fn void? GrpcServer.finish_stream(&self, ConnId conn_id, StreamId stream_id, StatusCode status = OK, String message = "")
{
	ServerConn* c = find_conn(self, conn_id)!;
	sz idx = find_server_stream(c, stream_id)!;
	ServerStream* s = c.streams.get_ref(idx);
	if (!s.closed)
	{
		s.closed = true;
		send_trailers(c, stream_id, status, message, self.allocator);
	}
}

<* Handle a newly opened stream's request HEADERS on connection c. *>
fn void handle_server_headers(GrpcServer* srv, ServerConn* c, StreamId sid, Header[] headers) @local
{
	String path = find_header(headers, ":path") ?? "";
	if (path.len == 0)
	{
		send_trailers_only(c, sid, StatusCode.INVALID_ARGUMENT, "missing :path", srv.allocator);
		return;
	}

	if (try uh = srv.unary_routes.get(path))
	{
		ServerStream s = {
			.id = sid,
			.kind = UNARY,
			.method = path.copy(srv.allocator),
			.unary_handler = uh,
		};
		s.rx_buf.init(srv.allocator, 128);
		c.streams.push(s);
		return;
	}

	if (try bh = srv.bidi_routes.get(path))
	{
		Header[2] init_hdrs = {
			{ ":status", "200" },
			{ "content-type", "application/grpc" },
		};
		(void)c.h2.send_headers(sid, init_hdrs[..], false);

		ServerStream s = {
			.id = sid,
			.kind = BIDI,
			.method = path.copy(srv.allocator),
			.bidi_handler = bh,
		};
		s.rx_buf.init(srv.allocator, 256);
		c.streams.push(s);
		bh.on_open(srv, c.id, sid, path);
		return;
	}

	send_trailers_only(c, sid, StatusCode.UNIMPLEMENTED, "unknown method", srv.allocator);
}

<* Drain complete gRPC frames from a bidi stream and invoke on_message(). *>
fn void dispatch_bidi_messages(GrpcServer* srv, ServerConn* c, StreamId sid) @local
{
	while (true)
	{
		sz? idx = find_server_stream(c, sid);
		if (catch err = idx) return;
		ServerStream* s = c.streams.get_ref(idx);
		if (s.closed) return;

		sz avail = s.rx_buf.index - s.rx_pos;
		if (avail == 0) return;

		GrpcFrame? f = try_decode_grpc_frame(s.rx_buf.bytes[s.rx_pos:avail], srv.max_message_size);
		if (catch err = f)
		{
			if (err == MESSAGE_INCOMPLETE) return;
			StatusCode code = err == COMPRESSION_UNSUPPORTED ? StatusCode.UNIMPLEMENTED : StatusCode.RESOURCE_EXHAUSTED;
			s.closed = true;
			send_trailers(c, sid, code, "invalid gRPC frame", srv.allocator);
			s.bidi_handler.on_close(srv, c.id, sid);
			return;
		}

		// Copy payload before invoking callback (callback may grow c.streams or finish_stream).
		char[] copy = {};
		if (f.payload.len > 0)
		{
			copy = alloc::new_array(srv.allocator, char, f.payload.len);
			mem::copy(copy.ptr, f.payload.ptr, f.payload.len);
		}
		defer if (copy.len > 0) alloc::free(srv.allocator, copy.ptr);

		BidiHandler bh = s.bidi_handler;
		s.rx_pos += f.consumed;
		if (s.rx_pos >= s.rx_buf.index)
		{
			s.rx_buf.index = 0;
			s.rx_pos = 0;
		}
		else if (s.rx_pos >= 4096)
		{
			sz rem = s.rx_buf.index - s.rx_pos;
			mem::move(s.rx_buf.bytes.ptr, &s.rx_buf.bytes[s.rx_pos], rem);
			s.rx_buf.index = rem;
			s.rx_pos = 0;
		}

		bh.on_message(srv, c.id, sid, copy);
	}
}

<* Complete one unary RPC stream once END_STREAM has been received. *>
fn void finish_unary_stream(GrpcServer* srv, ServerConn* c, sz idx) @local
{
	ServerStream* s = c.streams.get_ref(idx);
	StreamId sid = s.id;
	sz avail = s.rx_buf.index - s.rx_pos;
	GrpcFrame? f = try_decode_grpc_frame(avail > 0 ? s.rx_buf.bytes[s.rx_pos:avail] : {}, srv.max_message_size);
	if (catch err = f)
	{
		StatusCode code = err == COMPRESSION_UNSUPPORTED ? StatusCode.UNIMPLEMENTED : StatusCode.INVALID_ARGUMENT;
		send_trailers_only(c, sid, code, "malformed unary request", srv.allocator);
		s.closed = true;
		return;
	}

	ByteWriter resp_out;
	resp_out.init(srv.allocator, 128);
	defer (void)resp_out.destroy();

	GrpcStatus st = s.unary_handler.handle(s.method, f.payload, &resp_out);
	s.closed = true;

	if (st.code != StatusCode.OK)
	{
		send_trailers_only(c, sid, st.code, st.message, srv.allocator);
		return;
	}

	Header[2] init_hdrs = {
		{ ":status", "200" },
		{ "content-type", "application/grpc" },
	};
	(void)c.h2.send_headers(sid, init_hdrs[..], false);

	ByteWriter framed;
	framed.init(srv.allocator, FRAME_PREFIX_SIZE + resp_out.index);
	defer (void)framed.destroy();
	encode_grpc_frame(resp_out.array_view(), &framed);
	(void)c.h2.send_data(sid, framed.array_view(), false);
	send_trailers(c, sid, StatusCode.OK, "", srv.allocator);
}

<* Process all decoded H2Events on one client connection. *>
fn void pump_server_conn(GrpcServer* srv, ServerConn* c) @local
{
	if (catch err = c.h2.pump()) return;

	while (try ev = c.h2.next_event())
	{
		defer ev.free(srv.allocator);
		switch (ev.kind)
		{
			case HEADERS:
				handle_server_headers(srv, c, ev.stream_id, ev.headers.array_view());
			case DATA:
				if (try idx = find_server_stream(c, ev.stream_id))
				{
					ServerStream* s = c.streams.get_ref(idx);
					if (!s.closed && ev.data.len > 0) (void)s.rx_buf.write(ev.data);
					if (s.kind == BIDI && !s.closed) dispatch_bidi_messages(srv, c, ev.stream_id);
				}
			case STREAM_END:
				if (try idx = find_server_stream(c, ev.stream_id))
				{
					ServerStream* s = c.streams.get_ref(idx);
					if (!s.closed)
					{
						if (s.kind == UNARY)
						{
							finish_unary_stream(srv, c, idx);
						}
						else
						{
							BidiHandler bh = s.bidi_handler;
							bh.on_half_close(srv, c.id, ev.stream_id);
						}
					}
				}
			case STREAM_RESET:
				if (try idx = find_server_stream(c, ev.stream_id))
				{
					ServerStream* s = c.streams.get_ref(idx);
					if (!s.closed)
					{
						s.closed = true;
						if (s.kind == BIDI) s.bidi_handler.on_close(srv, c.id, ev.stream_id);
					}
				}
			case TRAILERS:
			case GOAWAY:
				break;
		}
	}

	// Prune finished server streams.
	sz i = 0;
	while (i < c.streams.len())
	{
		if (c.streams[i].closed)
		{
			free_server_stream(c.streams.get_ref(i), srv.allocator);
			c.streams.remove_at(i);
			continue;
		}
		i++;
	}

	(void)c.h2.pump();
}

<* Accept all pending TCP connections on the listening socket. *>
fn void accept_pending(GrpcServer* srv) @local
{
	while (true)
	{
		TcpTransport? tx = srv.listener.accept();
		if (catch err = tx) break;

		ServerConn* c = alloc::new(srv.allocator, ServerConn);
		c.id = srv.next_conn_id;
		srv.next_conn_id = (ConnId)((ulong)srv.next_conn_id + 1);
		c.tcp = tx;
		c.streams.init(srv.allocator);
		$if $feat(GRPC_TLS):
			if (srv.tls_cfg != null)
			{
				if (catch c.tls.init(srv.tls_cfg, &c.tcp))
				{
					c.streams.free();
					c.tcp.close();
					alloc::free(srv.allocator, c);
					continue;
				}
				c.use_tls = true;
				c.h2.init(srv.allocator, &c.tls, SERVER);
			}
			else
			{
				c.h2.init(srv.allocator, &c.tcp, SERVER);
			}
		$else
			c.h2.init(srv.allocator, &c.tcp, SERVER);
		$endif
		srv.conns.push(c);
		// Flush initial server SETTINGS (or advance TLS handshake) immediately.
		(void)c.h2.pump();
	}
}

<*
 Run one non-blocking server I/O cycle, waiting up to timeout_ms across the listener
 and all active client sockets.

 @param timeout_ms : "Maximum poll wait in milliseconds (0 returns immediately)"
*>
fn void GrpcServer.poll_once(&self, long timeout_ms = 10)
{
	// First flush any writes queued since the previous poll (e.g. from game tick broadcasts).
	foreach (c : self.conns) (void)c.h2.pump();

	sz n_fds = 1 + self.conns.len();
	Poll[] polls = alloc::new_array(self.allocator, Poll, n_fds);
	defer alloc::free(self.allocator, polls.ptr);

	long poll_timeout = timeout_ms;
	polls[0] = { .socket = self.listener.native_fd(), .events = PollSubscribe.ANY_READ };
	foreach (i, c : self.conns)
	{
		PollSubscribe ev = PollSubscribe.ANY_READ;
		if (c.h2.has_pending_write()) ev |= PollSubscribe.ANY_WRITE;
		$if $feat(GRPC_TLS):
			if (c.use_tls && c.tls.wants_write()) ev |= PollSubscribe.ANY_WRITE;
			if (c.use_tls && c.tls.has_pending_read()) poll_timeout = 0;
		$endif
		polls[i + 1] = { .socket = c.tcp.native_fd(), .events = ev };
	}

	(void)net::poll_ms(polls, poll_timeout);

	accept_pending(self);

	sz i = 0;
	while (i < self.conns.len())
	{
		ServerConn* c = self.conns[i];
		pump_server_conn(self, c);
		if (c.h2.is_closed())
		{
			destroy_server_conn(self, c, notify: true);
			self.conns.remove_at(i);
			continue;
		}
		i++;
	}
}
