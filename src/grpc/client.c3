<*
 gRPC over HTTP/2 client supporting blocking unary, async unary, and bidirectional streaming RPCs.
*>
module grpc;
import grpc::h2, grpc::pb, grpc::transport, std::collections::list, std::io, std::time, std::time::clock;

<* Completed response from a unary gRPC call. Owned by the allocator passed to unary()/poll_unary(). *>
struct UnaryResponse
{
	StatusCode status;
	<* Decoded grpc-message detail, if any. *>
	String message;
	<* Decoded Protobuf response payload bytes. *>
	char[] payload;
}

<*
 Release response payload and detail message.

 @param [&inout] allocator : "Allocator passed to unary() or poll_unary()"
*>
fn void UnaryResponse.free(&self, Allocator allocator)
{
	if (self.message.len > 0) self.message.free(allocator);
	if (self.payload.len > 0) alloc::free(allocator, self.payload.ptr);
	*self = {};
}

<* Per-stream receive buffer and trailer state managed by GrpcClient. *>
struct ClientStream @local
{
	StreamId id;
	ByteWriter rx_buf;
	sz rx_pos;
	bool headers_received;
	bool remote_ended;
	bool has_grpc_status;
	String http_status;
	StatusCode status;
	String message;
}

<* gRPC client multiplexing unary and bidirectional streams over one HTTP/2 connection. *>
struct GrpcClient
{
	<* Owns connection buffers, stream state, and internal copies. *>
	Allocator allocator;
	<* Underlying HTTP/2 connection state machine. *>
	H2Conn conn;
	<* Non-null only when created by connect_tcp() or connect_tls(); closed and freed on free(). *>
	TcpTransport* owned_tcp;
	<* Non-null only when created by connect_tls(); closed and freed before owned_tls_cfg on free(). *>
	TlsTransport* owned_tls @feat(GRPC_TLS);
	<* Non-null only when created by connect_tls(); freed after owned_tls on free(). *>
	TlsConfig* owned_tls_cfg @feat(GRPC_TLS);
	<* Fixed buffer holding the last connect/TLS error detail (survives failed connect_tls). *>
	char[transport::TLS_ERR_BUF_SIZE] err_buf;
	<* Target :authority header (e.g. "127.0.0.1:50051"). Owned by allocator. *>
	String authority;
	<* Target :scheme header ("http" or "https"). Owned by allocator. *>
	String scheme;
	<* Maximum allowed inbound gRPC message payload size in bytes. *>
	uint max_message_size;
	<* Active client streams awaiting responses or streaming frames. *>
	List {ClientStream} streams;
}

<*
 Initialize a gRPC client over a caller-managed Transport (such as TLS or a test pipe).

 @param [&inout] allocator : "Owns internal client state"
 @param tx : "Connected non-blocking transport; must outlive GrpcClient"
 @param [in] authority : "HTTP/2 :authority header value (e.g. \"host:port\")"
 @param [in] scheme : "HTTP/2 :scheme header (\"http\" or \"https\")"
 @require authority.len > 0 : "Authority must not be empty"
*>
fn void GrpcClient.init(&self, Allocator allocator, Transport tx, String authority, String scheme = "http")
{
	self.allocator = allocator;
	self.owned_tcp = null;
	$if $feat(GRPC_TLS):
		self.owned_tls = null;
		self.owned_tls_cfg = null;
	$endif
	self.err_buf[0] = 0;
	self.authority = authority.copy(allocator);
	self.scheme = scheme.copy(allocator);
	self.max_message_size = DEFAULT_MAX_MESSAGE_SIZE;
	self.streams.init(allocator);
	self.conn.init(allocator, tx, CLIENT);
}

<* Copy an error string into GrpcClient.err_buf. *>
fn void set_client_err(GrpcClient* c, String msg) @local
{
	sz n = msg.len < c.err_buf.len - 1 ? msg.len : c.err_buf.len - 1;
	if (n > 0) mem::copy(&c.err_buf[0], msg.ptr, n);
	c.err_buf[n] = 0;
}

<*
 Connect to a gRPC server over cleartext TCP (h2c prior knowledge). Call free() when done.

 @param [&inout] allocator : "Owns the TCP transport and all client buffers"
 @param [in] host : "Server hostname or IP address"
 @param port : "Server TCP port"
 @param timeout_ms : "TCP connect timeout in milliseconds"
 @require host.len > 0 : "Host must not be empty"
 @require port > 0 && port <= 65535 : "Port out of range"

 @return? transport::CONNECT_FAILED, transport::IO_ERROR
*>
fn void? GrpcClient.connect_tcp(&self, Allocator allocator, String host, int port, long timeout_ms = 5000)
{
	*self = {};
	TcpTransport* tcp = alloc::new(allocator, TcpTransport);
	defer catch alloc::free(allocator, tcp);
	*tcp = transport::tcp_connect(host, port, timeout_ms)!;
	defer catch tcp.close();

	String auth = string::format(allocator, "%s:%d", host, port);
	defer auth.free(allocator);

	self.init(allocator, tcp, auth, "http");
	self.owned_tcp = tcp;
}

<*
 Connect to a gRPC server over TLS (TLS 1.3 preferred, TLS 1.2 fallback, ALPN "h2").
 Call free() when done. On failure, last_error() holds the detailed TLS failure reason.

 @param [&inout] allocator : "Owns TCP/TLS transports, TLS config, and all client buffers"
 @param [in] host : "Server hostname or IP address"
 @param port : "Server TCP port"
 @param tls_opts : "TLS verification, SNI, ALPN, and root CA options"
 @param timeout_ms : "Combined TCP connect + TLS handshake timeout in milliseconds"
 @require host.len > 0 : "Host must not be empty"
 @require port > 0 && port <= 65535 : "Port out of range"
 @require timeout_ms > 0 : "Timeout must be positive"

 @return? transport::CONNECT_FAILED, transport::IO_ERROR, transport::TLS_CONFIG_FAILED, transport::TLS_VERIFY_FAILED, transport::TLS_ALPN_MISMATCH, transport::TLS_HANDSHAKE_FAILED, transport::TLS_UNSUPPORTED, transport::EOF
*>
fn void? GrpcClient.connect_tls(
	&self,
	Allocator allocator,
	String host,
	int port,
	TlsClientOptions tls_opts = {},
	long timeout_ms = 5000)
{
	*self = {};
	$if $feat(GRPC_TLS):
		Clock start = clock::now();

		TlsConfig* cfg = alloc::new(allocator, TlsConfig);
		defer catch alloc::free(allocator, cfg);
		if (catch err = cfg.init_client(tls_opts))
		{
			set_client_err(self, cfg.last_error());
			return err~;
		}
		defer catch cfg.free();

		TcpTransport* tcp = alloc::new(allocator, TcpTransport);
		defer catch alloc::free(allocator, tcp);
		*tcp = transport::tcp_connect(host, port, timeout_ms)!;
		defer catch tcp.close();

		String sni = tls_opts.server_name.len > 0 ? tls_opts.server_name : host;
		String alpn = tls_opts.alpn.len > 0 ? tls_opts.alpn : transport::DEFAULT_TLS_ALPN;

		TlsTransport* tls = alloc::new(allocator, TlsTransport);
		defer catch alloc::free(allocator, tls);
		if (catch err = tls.init(cfg, tcp, sni, alpn))
		{
			set_client_err(self, tls.last_error());
			return err~;
		}
		defer catch tls.free();

		long remain = timeout_ms - start.to_now().to_ms();
		if (remain <= 0) remain = 1;
		if (catch err = tls.handshake(remain))
		{
			set_client_err(self, tls.last_error());
			return err~;
		}

		String auth = string::format(allocator, "%s:%d", host, port);
		defer auth.free(allocator);

		self.init(allocator, tls, auth, "https");
		self.owned_tcp = tcp;
		self.owned_tls = tls;
		self.owned_tls_cfg = cfg;
	$else
		(void)allocator;
		(void)host;
		(void)port;
		(void)tls_opts;
		(void)timeout_ms;
		set_client_err(self, "TLS support is disabled; rebuild with -D GRPC_TLS");
		return transport::TLS_UNSUPPORTED~;
	$endif
}

<* Close the connection and release all client memory. *>
fn void GrpcClient.free(&self)
{
	foreach (&s : self.streams) free_client_stream(s, self.allocator);
	self.streams.free();
	self.conn.free();
	$if $feat(GRPC_TLS):
		if (self.owned_tls)
		{
			self.owned_tls.free();
			alloc::free(self.allocator, self.owned_tls);
			self.owned_tls = null;
		}
		if (self.owned_tls_cfg)
		{
			self.owned_tls_cfg.free();
			alloc::free(self.allocator, self.owned_tls_cfg);
			self.owned_tls_cfg = null;
		}
	$endif
	if (self.owned_tcp)
	{
		self.owned_tcp.close();
		alloc::free(self.allocator, self.owned_tcp);
		self.owned_tcp = null;
	}
	if (self.authority.len > 0) self.authority.free(self.allocator);
	if (self.scheme.len > 0) self.scheme.free(self.allocator);
}

<* Return the last TLS/connect error detail captured by connect_tls(). Borrowed from self. *>
fn String GrpcClient.last_error(&self)
{
	foreach (i, c : self.err_buf)
	{
		if (c == 0) return i > 0 ? (String)self.err_buf[:i] : "";
	}
	return (String)self.err_buf[..];
}

<* Return the negotiated TLS version (e.g. "TLSv1.3"), or empty for cleartext connections. *>
fn String GrpcClient.tls_version(&self)
{
	$if $feat(GRPC_TLS):
		return self.owned_tls != null ? self.owned_tls.version() : "";
	$else
		return "";
	$endif
}

<* Return the negotiated ALPN protocol (e.g. "h2"), or empty for cleartext connections. *>
fn String GrpcClient.tls_alpn(&self)
{
	$if $feat(GRPC_TLS):
		return self.owned_tls != null ? self.owned_tls.alpn() : "";
	$else
		return "";
	$endif
}

<* Return true when the underlying HTTP/2 connection is closed. *>
fn bool GrpcClient.is_closed(&self) @inline => self.conn.is_closed();

<* Release memory owned by one ClientStream entry. *>
fn void free_client_stream(ClientStream* s, Allocator allocator) @local
{
	(void)s.rx_buf.destroy();
	if (s.http_status.len > 0) s.http_status.free(allocator);
	if (s.message.len > 0) s.message.free(allocator);
}

<* Find a client stream index by StreamId. *>
fn sz? find_client_stream(GrpcClient* c, StreamId id) @local
{
	foreach (i, &s : c.streams)
	{
		if (s.id == id) return i;
	}
	return STREAM_NOT_FOUND~;
}

<* Apply gRPC status/message headers from either initial HEADERS (Trailers-Only) or TRAILERS. *>
fn void apply_status_headers(ClientStream* s, Header[] headers, Allocator allocator) @local
{
	if (try http_st = find_header(headers, ":status"))
	{
		if (s.http_status.len > 0) s.http_status.free(allocator);
		s.http_status = http_st.copy(allocator);
	}
	if (try st = find_header(headers, "grpc-status"))
	{
		s.status = parse_status_code(st);
		s.has_grpc_status = true;
	}
	if (try raw_msg = find_header(headers, "grpc-message"))
	{
		if (s.message.len > 0) s.message.free(allocator);
		s.message = percent_decode_message(raw_msg, allocator);
	}
}

<* Drain all queued H2Events into ClientStream buffers and status fields. *>
fn void drain_client_events(GrpcClient* c) @local
{
	while (try ev = c.conn.next_event())
	{
		defer ev.free(c.allocator);
		switch (ev.kind)
		{
			case HEADERS:
				if (try idx = find_client_stream(c, ev.stream_id))
				{
					ClientStream* s = c.streams.get_ref(idx);
					s.headers_received = true;
					apply_status_headers(s, ev.headers.array_view(), c.allocator);
				}
			case TRAILERS:
				if (try idx = find_client_stream(c, ev.stream_id))
				{
					ClientStream* s = c.streams.get_ref(idx);
					apply_status_headers(s, ev.headers.array_view(), c.allocator);
				}
			case DATA:
				if (try idx = find_client_stream(c, ev.stream_id))
				{
					ClientStream* s = c.streams.get_ref(idx);
					if (ev.data.len > 0) (void)s.rx_buf.write(ev.data);
				}
			case STREAM_END:
				if (try idx = find_client_stream(c, ev.stream_id))
				{
					ClientStream* s = c.streams.get_ref(idx);
					s.remote_ended = true;
					if (!s.has_grpc_status)
					{
						if (s.http_status.len > 0 && s.http_status != "200")
						{
							s.status = status_from_http(s.http_status);
						}
						else
						{
							s.status = StatusCode.UNKNOWN;
						}
					}
				}
			case STREAM_RESET:
				if (try idx = find_client_stream(c, ev.stream_id))
				{
					ClientStream* s = c.streams.get_ref(idx);
					s.remote_ended = true;
					if (!s.has_grpc_status)
					{
						s.status = ev.error_code == ErrorCode.CANCEL ? StatusCode.CANCELLED : StatusCode.INTERNAL;
					}
				}
			case GOAWAY:
				break;
		}
	}

	if (c.conn.is_closed())
	{
		foreach (&s : c.streams)
		{
			if (!s.remote_ended)
			{
				s.remote_ended = true;
				if (!s.has_grpc_status) s.status = StatusCode.UNAVAILABLE;
			}
		}
	}
}

<*
 Non-blocking I/O pump: flushes outbound gRPC frames and ingests inbound frames.

 @return? CONNECTION_CLOSED
*>
fn void? GrpcClient.pump(&self)
{
	if (catch err = self.conn.pump())
	{
		drain_client_events(self);
		return CONNECTION_CLOSED~;
	}
	drain_client_events(self);
}

<*
 Drive the connection once, waiting up to timeout_ms for socket activity.

 @param timeout_ms : "Maximum poll wait in milliseconds"

 @return? CONNECTION_CLOSED
*>
fn void? GrpcClient.step(&self, long timeout_ms)
{
	if (catch err = self.conn.step(timeout_ms))
	{
		drain_client_events(self);
		return CONNECTION_CLOSED~;
	}
	drain_client_events(self);
}

<*
 Open a new bidirectional streaming RPC (e.g. "/game.v1.WorldService/Play").

 @param [in] full_method : "Full gRPC path starting with '/'"
 @require full_method.len > 1 && full_method[0] == '/' : "Method path must start with '/'"

 @return "StreamId for subsequent send_message/recv_message calls"
 @return? CONNECTION_CLOSED
*>
fn StreamId? GrpcClient.open_bidi(&self, String full_method)
{
	Header[7] hdrs = {
		{ ":method", "POST" },
		{ ":scheme", self.scheme },
		{ ":path", full_method },
		{ ":authority", self.authority },
		{ "content-type", "application/grpc" },
		{ "te", "trailers" },
		{ "user-agent", "grpc-c3/0.1" },
	};
	StreamId id = self.conn.open_stream(hdrs[..], false) ?? CONNECTION_CLOSED~!;
	ClientStream cs = { .id = id, .status = StatusCode.OK };
	cs.rx_buf.init(self.allocator, 256);
	self.streams.push(cs);
	return id;
}

<*
 Queue one Protobuf message payload on an open client stream.

 @param id : "StreamId returned by open_bidi()"
 @param [in] payload : "Serialized Protobuf message bytes"
 @param end_stream : "Set true to half-close the client write side after this message"

 @return? STREAM_NOT_FOUND, CONNECTION_CLOSED
*>
fn void? GrpcClient.send_message(&self, StreamId id, char[] payload, bool end_stream = false)
{
	(void)find_client_stream(self, id)!;
	ByteWriter framed;
	framed.init(self.allocator, FRAME_PREFIX_SIZE + payload.len);
	defer (void)framed.destroy();
	encode_grpc_frame(payload, &framed);
	self.conn.send_data(id, framed.array_view(), end_stream) ?? CONNECTION_CLOSED~!;
}

<*
 Half-close the client send side of a stream (sends empty DATA with END_STREAM).

 @param id : "StreamId to half-close"

 @return? STREAM_NOT_FOUND, CONNECTION_CLOSED
*>
fn void? GrpcClient.half_close(&self, StreamId id)
{
	(void)find_client_stream(self, id)!;
	self.conn.send_data(id, {}, true) ?? CONNECTION_CLOSED~!;
}

<*
 Cancel an active stream by sending HTTP/2 RST_STREAM(CANCEL) and releasing its state.

 @param id : "StreamId to cancel"
*>
fn void GrpcClient.cancel(&self, StreamId id)
{
	self.conn.send_rst_stream(id, ErrorCode.CANCEL);
	self.close_stream(id);
}

<*
 Pop the next complete Protobuf message received on stream id.

 @param id : "StreamId returned by open_bidi()"
 @param [&inout] out_alloc : "Owns the returned payload byte slice"

 @return "Decoded Protobuf payload bytes; caller frees via alloc::free(out_alloc, bytes.ptr)"
 @return? STREAM_NOT_FOUND, NO_MESSAGE, STREAM_EOF, COMPRESSION_UNSUPPORTED, MESSAGE_TOO_LARGE
*>
fn char[]? GrpcClient.recv_message(&self, StreamId id, Allocator out_alloc)
{
	sz idx = find_client_stream(self, id)!;
	ClientStream* s = self.streams.get_ref(idx);
	sz avail = s.rx_buf.index - s.rx_pos;
	if (avail > 0)
	{
		char[] slice = s.rx_buf.bytes[s.rx_pos:avail];
		GrpcFrame? f = try_decode_grpc_frame(slice, self.max_message_size);
		if (catch err = f)
		{
			if (err != MESSAGE_INCOMPLETE) return err~;
		}
		else
		{
			char[] out = {};
			if (f.payload.len > 0)
			{
				out = alloc::new_array(out_alloc, char, f.payload.len);
				mem::copy(out.ptr, f.payload.ptr, f.payload.len);
			}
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
			return out;
		}
	}

	if (s.remote_ended) return STREAM_EOF~;
	return NO_MESSAGE~;
}

<*
 Inspect the final status of a stream once remote_ended (after STREAM_EOF).

 @param id : "StreamId to inspect"

 @return "Final gRPC status (message borrows internal client state until close_stream)"
 @return? STREAM_NOT_FOUND, NO_MESSAGE
*>
fn GrpcStatus? GrpcClient.stream_status(&self, StreamId id)
{
	sz idx = find_client_stream(self, id)!;
	ClientStream* s = self.streams.get_ref(idx);
	if (!s.remote_ended) return NO_MESSAGE~;
	return (GrpcStatus){ .code = s.status, .message = s.message };
}

<*
 Release client tracking state for a finished or cancelled stream.

 @param id : "StreamId to remove"
*>
fn void GrpcClient.close_stream(&self, StreamId id)
{
	if (try idx = find_client_stream(self, id))
	{
		free_client_stream(self.streams.get_ref(idx), self.allocator);
		self.streams.remove_at(idx);
	}
}

<*
 Start an asynchronous unary RPC (opens stream, sends framed request with END_STREAM).

 @param [in] full_method : "Full gRPC path starting with '/'"
 @param [in] req_payload : "Serialized Protobuf request bytes"
 @require full_method.len > 1 && full_method[0] == '/' : "Method path must start with '/'"

 @return "StreamId to pass to poll_unary()"
 @return? CONNECTION_CLOSED
*>
fn StreamId? GrpcClient.start_unary(&self, String full_method, char[] req_payload)
{
	StreamId id = self.open_bidi(full_method)!;
	self.send_message(id, req_payload, end_stream: true) ?? CONNECTION_CLOSED~!;
	return id;
}

<*
 Poll a previously started async unary RPC for completion. Removes stream state when done.

 @param id : "StreamId returned by start_unary()"
 @param [&inout] resp_alloc : "Owns returned UnaryResponse payload and message"

 @return "Completed UnaryResponse; caller calls resp.free(resp_alloc)"
 @return? STREAM_NOT_FOUND, NO_MESSAGE, COMPRESSION_UNSUPPORTED, MESSAGE_TOO_LARGE
*>
fn UnaryResponse? GrpcClient.poll_unary(&self, StreamId id, Allocator resp_alloc)
{
	sz idx = find_client_stream(self, id)!;
	ClientStream* s = self.streams.get_ref(idx);
	if (!s.remote_ended) return NO_MESSAGE~;

	UnaryResponse resp = {
		.status = s.status,
		.message = s.message.len > 0 ? s.message.copy(resp_alloc) : "",
		.payload = {},
	};
	defer catch resp.free(resp_alloc);

	char[]? msg = self.recv_message(id, resp_alloc);
	if (catch err = msg)
	{
		if (err != STREAM_EOF && err != NO_MESSAGE)
		{
			self.close_stream(id);
			return err~;
		}
	}
	else
	{
		resp.payload = msg;
	}

	self.close_stream(id);
	return resp;
}

<*
 Perform a synchronous blocking unary RPC with timeout.

 @param [in] full_method : "Full gRPC path starting with '/'"
 @param [in] req_payload : "Serialized Protobuf request bytes"
 @param [&inout] resp_alloc : "Owns returned UnaryResponse payload and message"
 @param timeout_ms : "Total RPC deadline in milliseconds"
 @require full_method.len > 1 && full_method[0] == '/' : "Method path must start with '/'"
 @require timeout_ms > 0 : "Timeout must be positive"

 @return "Completed UnaryResponse; caller calls resp.free(resp_alloc)"
 @return? CONNECTION_CLOSED, TIMEOUT, COMPRESSION_UNSUPPORTED, MESSAGE_TOO_LARGE
*>
fn UnaryResponse? GrpcClient.unary(&self, String full_method, char[] req_payload, Allocator resp_alloc, long timeout_ms = 5000)
{
	StreamId id = self.start_unary(full_method, req_payload)!;
	Clock start = clock::now();

	while (true)
	{
		long elapsed = start.to_now().to_ms();
		long remain = timeout_ms - elapsed;
		if (remain <= 0)
		{
			self.cancel(id);
			return TIMEOUT~;
		}
		long wait = remain > 50 ? 50 : remain;
		if (catch err = self.step(wait))
		{
			// Even if the peer closed right after trailers, check if response completed.
			if (try done = self.poll_unary(id, resp_alloc)) return done;
			self.close_stream(id);
			return CONNECTION_CLOSED~;
		}
		UnaryResponse? res = self.poll_unary(id, resp_alloc);
		if (catch err = res)
		{
			if (err == NO_MESSAGE) continue;
			return err~;
		}
		return res;
	}
}

<*
 Perform a typed blocking unary RPC for Protobuf-tagged request and response structs.

 @param [&inout] client : "Connected GrpcClient"
 @param [in] full_method : "Full gRPC path starting with '/'"
 @param [&in] req : "Request struct tagged with @PbField/@PbOneof"
 @param [&inout] allocator : "Owns decoded response allocations"
 @param timeout_ms : "Total RPC deadline in milliseconds"
 @require pb::is_message(Req) && pb::is_message(Resp) : "Req and Resp must be Protobuf struct types"
 @require full_method.len > 1 && full_method[0] == '/' : "Method path must start with '/'"
 @require timeout_ms > 0 : "Timeout must be positive"

 @return "Decoded response struct; caller frees via pb::free_msg(allocator, &resp)"
 @return? RPC_STATUS_ERROR, CONNECTION_CLOSED, TIMEOUT, COMPRESSION_UNSUPPORTED, MESSAGE_TOO_LARGE, pb::TRUNCATED, pb::INVALID_VARINT, pb::INVALID_TAG, pb::INVALID_WIRE_TYPE, pb::DEPTH_LIMIT_EXCEEDED
*>
fn Resp? unary_call(GrpcClient* client, String full_method, Req* req, Allocator allocator, long timeout_ms = 5000) <Req, Resp>
{
	char[] req_bytes = pb::marshal_msg{Req}(allocator, req);
	defer if (req_bytes.len > 0) alloc::free(allocator, req_bytes.ptr);
	UnaryResponse resp = client.unary(full_method, req_bytes, allocator, timeout_ms)!;
	defer resp.free(allocator);
	if (resp.status != StatusCode.OK) return RPC_STATUS_ERROR~;
	return pb::decode{Resp}(resp.payload, allocator);
}
