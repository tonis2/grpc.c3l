<*
 Non-blocking RFC 9113 HTTP/2 connection state machine for both client and server roles.

 Manages connection preface, SETTINGS negotiation, HPACK decoding, CONTINUATION reassembly,
 PING ACKs, connection & stream flow-control windows, and ordered event delivery.
*>
module grpc::h2;
import grpc::transport, std::collections::list, std::io, std::core::bitorder;

<* Connection-level HTTP/2 excuses. *>
excuse
{
	NO_EVENT,
	STREAM_NOT_FOUND,
	STREAM_CLOSED_ERR,
	CONN_CLOSED,
}

<* Side of an HTTP/2 connection. *>
enum H2Role : char
{
	CLIENT,
	SERVER,
}

<* Lifecycle state of an H2Conn. *>
enum H2ConnState : char
{
	WAIT_PREFACE,
	OPEN,
	CLOSING,
	CLOSED,
}

<* Lifecycle state of one HTTP/2 stream. *>
enum StreamState : char
{
	OPEN,
	HALF_CLOSED_LOCAL,
	HALF_CLOSED_REMOTE,
	CLOSED,
}

<* Kind of decoded event emitted by H2Conn.next_event(). *>
enum H2EventKind : char
{
	HEADERS,
	DATA,
	TRAILERS,
	STREAM_END,
	STREAM_RESET,
	GOAWAY,
}

<* Decoded HTTP/2 event owned by the caller once popped from H2Conn.next_event(). *>
struct H2Event
{
	H2EventKind kind;
	StreamId stream_id;
	<* Populated for HEADERS and TRAILERS. Owned by H2Conn's allocator. *>
	List {Header} headers;
	<* Populated for DATA. Owned by H2Conn's allocator. *>
	char[] data;
	<* Populated for STREAM_RESET and GOAWAY. *>
	ErrorCode error_code;
	<* Populated for GOAWAY. *>
	StreamId last_stream_id;
}

<*
 Release memory owned by an H2Event.

 @param [&inout] allocator : "Allocator passed to H2Conn.init()"
*>
fn void H2Event.free(&self, Allocator allocator)
{
	free_headers(&self.headers, allocator);
	self.headers.free();
	if (self.data.len > 0) alloc::free(allocator, self.data.ptr);
	self.data = {};
}

<* Internal per-stream state tracked by H2Conn. *>
struct H2Stream
{
	StreamId id;
	StreamState state;
	bool headers_received;
	<* Remaining send window granted by the remote peer for this stream. *>
	int peer_window;
	<* Bytes received on this stream since our last WINDOW_UPDATE. *>
	int consumed_unacked;
	<* Outbound DATA waiting for flow-control window space. *>
	ByteWriter pending_tx;
	sz pending_tx_pos;
	bool pending_end_stream;
	<* Encoded trailing HEADERS waiting for pending_tx to drain before transmission. *>
	ByteWriter pending_trailers;
	bool has_pending_trailers;
}

<* Local flow-control window size advertised by H2Conn (1 MiB). *>
const int LOCAL_WINDOW_SIZE = 1024 * 1024;

<* Threshold at which rx/tx buffers compact consumed leading bytes. *>
const sz COMPACT_THRESHOLD = 4096;

<* Non-blocking HTTP/2 connection state machine. *>
struct H2Conn
{
	<* Owns all internal buffers, streams, HPACK table, and queued events. *>
	Allocator allocator;
	<* Underlying byte transport. Borrowed; caller manages its lifetime. *>
	Transport transport;
	H2Role role;
	H2ConnState state;
	HpackDecoder hpack;
	StreamId next_stream_id;
	StreamId last_peer_stream_id;
	uint peer_max_frame_size;
	int peer_initial_window_size;
	int peer_conn_window;
	int local_conn_consumed;

	ByteWriter rx_buf;
	sz rx_pos;
	ByteWriter tx_buf;
	sz tx_pos;

	<* Header block fragment accumulator when END_HEADERS is not yet set. *>
	bool awaiting_continuation;
	StreamId cont_stream_id;
	bool cont_end_stream;
	ByteWriter cont_buf;

	List {H2Stream} streams;
	List {H2Event} events;
}

<*
 Initialize an HTTP/2 connection over transport and queue initial preface/SETTINGS.

 @param [&inout] allocator : "Owns internal connection state and emitted event payloads"
 @param transport : "Connected non-blocking transport; must outlive H2Conn"
 @param role : "CLIENT sends preface and allocates odd streams; SERVER validates preface"
*>
fn void H2Conn.init(&self, Allocator allocator, Transport transport, H2Role role)
{
	self.allocator = allocator;
	self.transport = transport;
	self.role = role;
	self.hpack.init(allocator, DEFAULT_HEADER_TABLE_SIZE);
	self.next_stream_id = role == CLIENT ? 1 : 2;
	self.last_peer_stream_id = 0;
	self.peer_max_frame_size = DEFAULT_MAX_FRAME_SIZE;
	self.peer_initial_window_size = DEFAULT_WINDOW_SIZE;
	self.peer_conn_window = DEFAULT_WINDOW_SIZE;
	self.local_conn_consumed = 0;

	self.rx_buf.init(allocator, 4096);
	self.rx_pos = 0;
	self.tx_buf.init(allocator, 4096);
	self.tx_pos = 0;
	self.awaiting_continuation = false;
	self.cont_stream_id = 0;
	self.cont_end_stream = false;
	self.cont_buf.init(allocator, 256);

	self.streams.init(allocator);
	self.events.init(allocator);

	if (role == CLIENT)
	{
		self.state = OPEN;
		(void)self.tx_buf.write((char[])CLIENT_PREFACE);
		Setting[3] s = {
			{ .id = HEADER_TABLE_SIZE, .value = 0 },
			{ .id = ENABLE_PUSH, .value = 0 },
			{ .id = INITIAL_WINDOW_SIZE, .value = (uint)LOCAL_WINDOW_SIZE },
		};
		write_settings(&self.tx_buf, s[..]);
	}
	else
	{
		self.state = WAIT_PREFACE;
		Setting[3] s = {
			{ .id = HEADER_TABLE_SIZE, .value = 0 },
			{ .id = MAX_CONCURRENT_STREAMS, .value = 128 },
			{ .id = INITIAL_WINDOW_SIZE, .value = (uint)LOCAL_WINDOW_SIZE },
		};
		write_settings(&self.tx_buf, s[..]);
	}
	write_window_update(&self.tx_buf, 0, (uint)(LOCAL_WINDOW_SIZE - DEFAULT_WINDOW_SIZE));
}

<* Release all connection buffers, streams, and unread events. *>
fn void H2Conn.free(&self)
{
	foreach (&s : self.streams)
	{
		(void)s.pending_tx.destroy();
		(void)s.pending_trailers.destroy();
	}
	self.streams.free();
	foreach (&ev : self.events) ev.free(self.allocator);
	self.events.free();
	self.hpack.free();
	(void)self.rx_buf.destroy();
	(void)self.tx_buf.destroy();
	(void)self.cont_buf.destroy();
	self.state = CLOSED;
}

<* Return true when outbound wire bytes are queued for transmission. *>
fn bool H2Conn.has_pending_write(&self) @inline => self.tx_pos < self.tx_buf.index;

<* Return true when decoded events are ready to be popped by next_event(). *>
fn bool H2Conn.has_events(&self) @inline => self.events.len() > 0;

<* Return true when the connection is no longer usable. *>
fn bool H2Conn.is_closed(&self) @inline => self.state == CLOSED;

<* Find stream index by id. *>
fn sz? find_stream_idx(H2Conn* c, StreamId id) @local
{
	foreach (i, &s : c.streams)
	{
		if (s.id == id) return i;
	}
	return STREAM_NOT_FOUND~;
}

<* Create and register a new H2Stream entry. *>
fn H2Stream* create_stream(H2Conn* c, StreamId id) @local
{
	H2Stream s = {
		.id = id,
		.state = OPEN,
		.headers_received = false,
		.peer_window = c.peer_initial_window_size,
		.consumed_unacked = 0,
		.pending_tx_pos = 0,
		.pending_end_stream = false,
	};
	s.pending_tx.init(c.allocator, 0);
	s.pending_trailers.init(c.allocator, 0);
	c.streams.push(s);
	return c.streams.get_ref(c.streams.len() - 1);
}

<* Remove a fully closed stream that has no pending outbound data. *>
fn void prune_closed_streams(H2Conn* c) @local
{
	sz i = 0;
	while (i < c.streams.len())
	{
		H2Stream* s = c.streams.get_ref(i);
		if (s.state == CLOSED && s.pending_tx_pos >= s.pending_tx.index && !s.has_pending_trailers)
		{
			(void)s.pending_tx.destroy();
			(void)s.pending_trailers.destroy();
			c.streams.remove_at(i);
			continue;
		}
		i++;
	}
}

<* Transition a stream after sending END_STREAM locally. *>
fn void mark_local_closed(H2Stream* s) @local
{
	switch (s.state)
	{
		case OPEN: s.state = HALF_CLOSED_LOCAL;
		case HALF_CLOSED_REMOTE: s.state = CLOSED;
		case HALF_CLOSED_LOCAL: s.state = HALF_CLOSED_LOCAL;
		case CLOSED: s.state = CLOSED;
	}
}

<* Transition a stream after receiving END_STREAM from peer. *>
fn void mark_remote_closed(H2Stream* s) @local
{
	switch (s.state)
	{
		case OPEN: s.state = HALF_CLOSED_REMOTE;
		case HALF_CLOSED_LOCAL: s.state = CLOSED;
		case HALF_CLOSED_REMOTE: s.state = HALF_CLOSED_REMOTE;
		case CLOSED: s.state = CLOSED;
	}
}

<* Compact a ByteWriter cursor once leading consumed bytes exceed threshold or reach empty. *>
fn void compact_buf(ByteWriter* buf, sz* pos) @local
{
	if (*pos == 0) return;
	if (*pos >= buf.index)
	{
		buf.index = 0;
		*pos = 0;
		return;
	}
	if (*pos >= COMPACT_THRESHOLD)
	{
		sz rem = buf.index - *pos;
		mem::move(buf.bytes.ptr, &buf.bytes[*pos], rem);
		buf.index = rem;
		*pos = 0;
	}
}

<*
 Open a new client-initiated stream and queue its HEADERS frame.

 @param [in] headers : "Request headers (pseudo-headers first)"
 @param end_stream : "Set true if the request carries no DATA body"
 @require self.role == CLIENT : "Only client connections open request streams"

 @return "Allocated odd StreamId"
 @return? CONN_CLOSED
*>
fn StreamId? H2Conn.open_stream(&self, Header[] headers, bool end_stream = false)
{
	if (self.state == CLOSED || self.state == CLOSING) return CONN_CLOSED~;
	StreamId id = self.next_stream_id;
	self.next_stream_id = (StreamId)((uint)self.next_stream_id + 2);

	H2Stream* s = create_stream(self, id);
	if (end_stream) mark_local_closed(s);

	ByteWriter hdr_block;
	hdr_block.init(self.allocator, 128);
	defer (void)hdr_block.destroy();
	hpack_encode(headers, &hdr_block);
	write_headers_frame(&self.tx_buf, id, hdr_block.array_view(), end_stream, self.peer_max_frame_size);
	return id;
}

<*
 Queue response HEADERS or trailing HEADERS on an existing stream.

 @param id : "Target stream identifier"
 @param [in] headers : "Headers or trailers to encode"
 @param end_stream : "Set true to close our half of the stream (always true for trailers)"

 @return? CONN_CLOSED, STREAM_NOT_FOUND, STREAM_CLOSED_ERR
*>
fn void? H2Conn.send_headers(&self, StreamId id, Header[] headers, bool end_stream)
{
	if (self.state == CLOSED) return CONN_CLOSED~;
	sz idx = find_stream_idx(self, id)!;
	H2Stream* s = self.streams.get_ref(idx);
	if (s.state == HALF_CLOSED_LOCAL || s.state == CLOSED) return STREAM_CLOSED_ERR~;

	ByteWriter hdr_block;
	hdr_block.init(self.allocator, 128);
	defer (void)hdr_block.destroy();
	hpack_encode(headers, &hdr_block);

	if (end_stream && s.pending_tx_pos < s.pending_tx.index)
	{
		flush_stream_tx(self, s);
		if (s.pending_tx_pos < s.pending_tx.index)
		{
			s.pending_trailers.index = 0;
			(void)s.pending_trailers.write(hdr_block.array_view());
			s.has_pending_trailers = true;
			mark_local_closed(s);
			return;
		}
	}

	write_headers_frame(&self.tx_buf, id, hdr_block.array_view(), end_stream, self.peer_max_frame_size);
	if (end_stream) mark_local_closed(s);
}

<* Drain queued stream DATA into tx_buf while flow-control windows allow. *>
fn void flush_stream_tx(H2Conn* c, H2Stream* s) @local
{
	while (s.pending_tx_pos < s.pending_tx.index)
	{
		int avail = c.peer_conn_window < s.peer_window ? c.peer_conn_window : s.peer_window;
		if (avail <= 0) return;

		sz remain = s.pending_tx.index - s.pending_tx_pos;
		sz chunk = remain;
		if (chunk > (sz)avail) chunk = (sz)avail;
		if (chunk > (sz)c.peer_max_frame_size) chunk = (sz)c.peer_max_frame_size;

		bool last = (s.pending_tx_pos + chunk) >= s.pending_tx.index;
		bool emit_end = last && s.pending_end_stream;

		write_data_frame(&c.tx_buf, s.id, s.pending_tx.bytes[s.pending_tx_pos:chunk], emit_end, c.peer_max_frame_size);
		s.pending_tx_pos += chunk;
		c.peer_conn_window -= (int)chunk;
		s.peer_window -= (int)chunk;
		if (emit_end)
		{
			s.pending_end_stream = false;
			mark_local_closed(s);
		}
	}
	compact_buf(&s.pending_tx, &s.pending_tx_pos);

	if (s.pending_end_stream)
	{
		write_data_frame(&c.tx_buf, s.id, {}, true, c.peer_max_frame_size);
		s.pending_end_stream = false;
		mark_local_closed(s);
	}
	else if (s.has_pending_trailers)
	{
		write_headers_frame(&c.tx_buf, s.id, s.pending_trailers.array_view(), true, c.peer_max_frame_size);
		s.pending_trailers.index = 0;
		s.has_pending_trailers = false;
	}
}

<*
 Queue DATA payload on a stream, obeying connection and stream flow-control windows.

 @param id : "Target stream identifier"
 @param [in] data : "Payload bytes to send (may be empty when end_stream is true)"
 @param end_stream : "Set true to half-close our side after data is sent"

 @return? CONN_CLOSED, STREAM_NOT_FOUND, STREAM_CLOSED_ERR
*>
fn void? H2Conn.send_data(&self, StreamId id, char[] data, bool end_stream = false)
{
	if (self.state == CLOSED) return CONN_CLOSED~;
	sz idx = find_stream_idx(self, id)!;
	H2Stream* s = self.streams.get_ref(idx);
	if (s.state == HALF_CLOSED_LOCAL || s.state == CLOSED) return STREAM_CLOSED_ERR~;

	if (data.len > 0) (void)s.pending_tx.write(data);
	if (end_stream) s.pending_end_stream = true;
	flush_stream_tx(self, s);
}

<*
 Terminate one stream immediately by sending RST_STREAM.

 @param id : "Stream to reset"
 @param code : "HTTP/2 error code"
 @require (uint)id > 0 : "Stream id must be non-zero"
*>
fn void H2Conn.send_rst_stream(&self, StreamId id, ErrorCode code)
{
	if (self.state == CLOSED) return;
	write_rst_stream(&self.tx_buf, id, code);
	if (try idx = find_stream_idx(self, id))
	{
		H2Stream* s = self.streams.get_ref(idx);
		s.state = CLOSED;
		s.pending_tx.index = 0;
		s.pending_tx_pos = 0;
		s.pending_end_stream = false;
		s.has_pending_trailers = false;
	}
}

<*
 Send a GOAWAY frame to gracefully shut down the connection.

 @param code : "HTTP/2 error code"
 @param [in] debug_msg : "Optional diagnostic text"
*>
fn void H2Conn.send_goaway(&self, ErrorCode code, String debug_msg = "")
{
	if (self.state == CLOSED) return;
	write_goaway(&self.tx_buf, self.last_peer_stream_id, code, debug_msg);
	self.state = CLOSING;
}

<*
 Pop the next decoded HTTP/2 event, if any. Caller must call ev.free(allocator).

 @return "Oldest queued H2Event"
 @return? NO_EVENT
*>
fn H2Event? H2Conn.next_event(&self)
{
	if (self.events.len() == 0) return NO_EVENT~;
	H2Event ev = self.events[0];
	self.events.remove_at(0);
	return ev;
}

<* Flush outbound tx_buf to transport without blocking. *>
fn void? flush_tx(H2Conn* c) @local
{
	foreach (&s : c.streams)
	{
		if (s.pending_tx_pos < s.pending_tx.index || s.pending_end_stream || s.has_pending_trailers)
		{
			flush_stream_tx(c, s);
		}
	}
	while (c.tx_pos < c.tx_buf.index)
	{
		char[] slice = c.tx_buf.bytes[c.tx_pos..c.tx_buf.index - 1];
		sz? written = c.transport.write(slice);
		if (catch err = written)
		{
			if (err == transport::WOULD_BLOCK) break;
			c.state = CLOSED;
			return CONN_CLOSED~;
		}
		if (written == 0) break;
		c.tx_pos += written;
	}
	compact_buf(&c.tx_buf, &c.tx_pos);
}

<* Emit a completed HPACK header block as HEADERS or TRAILERS (+ optional STREAM_END). *>
fn void? finish_header_block(H2Conn* c, StreamId sid, char[] block, bool end_stream) @local
{
	List {Header} headers;
	headers.init(c.allocator);
	defer catch { free_headers(&headers, c.allocator); headers.free(); }

	c.hpack.decode(block, &headers, c.allocator) ?? PROTOCOL_ERROR~!;

	H2Stream* s;
	if (try idx = find_stream_idx(c, sid))
	{
		s = c.streams.get_ref(idx);
	}
	else if (c.role == SERVER)
	{
		if ((uint)sid > (uint)c.last_peer_stream_id) c.last_peer_stream_id = sid;
		s = create_stream(c, sid);
	}
	else
	{
		// Late header frame on an unknown/already-pruned client stream; drop safely.
		free_headers(&headers, c.allocator);
		headers.free();
		return;
	}

	H2EventKind kind = s.headers_received ? H2EventKind.TRAILERS : H2EventKind.HEADERS;
	s.headers_received = true;
	c.events.push({ .kind = kind, .stream_id = sid, .headers = headers });

	if (end_stream)
	{
		mark_remote_closed(s);
		c.events.push({ .kind = STREAM_END, .stream_id = sid });
	}
}

<* Process one fully received HTTP/2 frame payload. *>
fn void? handle_frame(H2Conn* c, FrameHeader hdr, char[] payload) @local
{
	// While expecting CONTINUATION, only CONTINUATION for the same stream is legal (RFC 9113 §6.10).
	if (c.awaiting_continuation)
	{
		if (hdr.type != CONTINUATION || hdr.stream_id != c.cont_stream_id)
		{
			c.send_goaway(ErrorCode.PROTOCOL_ERROR, "expected CONTINUATION");
			return PROTOCOL_ERROR~;
		}
		if (payload.len > 0) (void)c.cont_buf.write(payload);
		if (hdr.flags & END_HEADERS)
		{
			c.awaiting_continuation = false;
			finish_header_block(c, c.cont_stream_id, c.cont_buf.array_view(), c.cont_end_stream)!;
			c.cont_buf.index = 0;
		}
		return;
	}

	switch (hdr.type)
	{
		case SETTINGS:
			if ((uint)hdr.stream_id != 0) return PROTOCOL_ERROR~;
			if (hdr.flags & ACK)
			{
				if (payload.len != 0) return PROTOCOL_ERROR~;
				return;
			}
			if (payload.len % 6 != 0) return PROTOCOL_ERROR~;
			for (sz i = 0; i < payload.len; i += 6)
			{
				SettingId id = (SettingId)bitorder::read(payload[i:2], UShortBE);
				uint val = bitorder::read(payload[i + 2:4], UIntBE);
				switch (id)
				{
					case MAX_FRAME_SIZE:
						if (val < DEFAULT_MAX_FRAME_SIZE || val > MAX_ALLOWED_FRAME_SIZE) return PROTOCOL_ERROR~;
						c.peer_max_frame_size = val;
					case INITIAL_WINDOW_SIZE:
						if (val > 0x7FFFFFFFu) return PROTOCOL_ERROR~;
						int delta = (int)val - c.peer_initial_window_size;
						c.peer_initial_window_size = (int)val;
						foreach (&s : c.streams) s.peer_window += delta;
					default:
						break;
				}
			}
			write_settings_ack(&c.tx_buf);

		case PING:
			if ((uint)hdr.stream_id != 0 || payload.len != 8) return PROTOCOL_ERROR~;
			if (!(hdr.flags & ACK))
			{
				char[8] opaque;
				mem::copy(&opaque, payload.ptr, 8);
				write_ping(&c.tx_buf, opaque, true);
			}

		case WINDOW_UPDATE:
			if (payload.len != 4) return PROTOCOL_ERROR~;
			uint inc = bitorder::read(payload[0:4], UIntBE) & 0x7FFFFFFFu;
			if (inc == 0) return PROTOCOL_ERROR~;
			if ((uint)hdr.stream_id == 0)
			{
				c.peer_conn_window += (int)inc;
			}
			else if (try idx = find_stream_idx(c, hdr.stream_id))
			{
				c.streams.get_ref(idx).peer_window += (int)inc;
			}

		case HEADERS:
			if ((uint)hdr.stream_id == 0) return PROTOCOL_ERROR~;
			sz start = 0;
			sz end = payload.len;
			if (hdr.flags & PADDED)
			{
				if (payload.len < 1) return PROTOCOL_ERROR~;
				sz pad = (sz)payload[0];
				start = 1;
				if (pad + 1 > payload.len) return PROTOCOL_ERROR~;
				end = payload.len - pad;
			}
			if (hdr.flags & PRIORITY)
			{
				if (end - start < 5) return PROTOCOL_ERROR~;
				start += 5;
			}
			char[] frag = start < end ? payload[start..end - 1] : {};
			bool end_stream = !!(hdr.flags & END_STREAM);
			if (hdr.flags & END_HEADERS)
			{
				finish_header_block(c, hdr.stream_id, frag, end_stream)!;
			}
			else
			{
				c.awaiting_continuation = true;
				c.cont_stream_id = hdr.stream_id;
				c.cont_end_stream = end_stream;
				c.cont_buf.index = 0;
				if (frag.len > 0) (void)c.cont_buf.write(frag);
			}

		case DATA:
			if ((uint)hdr.stream_id == 0) return PROTOCOL_ERROR~;
			// Flow control counts full DATA frame payload including padding (RFC 9113 §6.9.1).
			if (payload.len > 0)
			{
				c.local_conn_consumed += (int)payload.len;
				if (c.local_conn_consumed >= LOCAL_WINDOW_SIZE / 2)
				{
					write_window_update(&c.tx_buf, 0, (uint)c.local_conn_consumed);
					c.local_conn_consumed = 0;
				}
			}

			sz start = 0;
			sz end = payload.len;
			if (hdr.flags & PADDED)
			{
				if (payload.len < 1) return PROTOCOL_ERROR~;
				sz pad = (sz)payload[0];
				start = 1;
				if (pad + 1 > payload.len) return PROTOCOL_ERROR~;
				end = payload.len - pad;
			}
			bool end_stream = !!(hdr.flags & END_STREAM);

			if (try idx = find_stream_idx(c, hdr.stream_id))
			{
				H2Stream* s = c.streams.get_ref(idx);
				if (payload.len > 0 && !end_stream)
				{
					s.consumed_unacked += (int)payload.len;
					if (s.consumed_unacked >= LOCAL_WINDOW_SIZE / 2)
					{
						write_window_update(&c.tx_buf, hdr.stream_id, (uint)s.consumed_unacked);
						s.consumed_unacked = 0;
					}
				}
				sz data_len = end - start;
				if (data_len > 0)
				{
					char[] copy = alloc::new_array(c.allocator, char, data_len);
					mem::copy(copy.ptr, &payload[start], data_len);
					c.events.push({ .kind = DATA, .stream_id = hdr.stream_id, .data = copy });
				}
				if (end_stream)
				{
					mark_remote_closed(s);
					c.events.push({ .kind = STREAM_END, .stream_id = hdr.stream_id });
				}
			}

		case RST_STREAM:
			if ((uint)hdr.stream_id == 0 || payload.len != 4) return PROTOCOL_ERROR~;
			ErrorCode code = (ErrorCode)bitorder::read(payload[0:4], UIntBE);
			if (try idx = find_stream_idx(c, hdr.stream_id))
			{
				H2Stream* s = c.streams.get_ref(idx);
				s.state = CLOSED;
				s.pending_tx.index = 0;
				s.pending_tx_pos = 0;
				s.pending_end_stream = false;
			}
			c.events.push({ .kind = STREAM_RESET, .stream_id = hdr.stream_id, .error_code = code });

		case GOAWAY:
			if ((uint)hdr.stream_id != 0 || payload.len < 8) return PROTOCOL_ERROR~;
			StreamId last_id = (StreamId)(bitorder::read(payload[0:4], UIntBE) & 0x7FFFFFFFu);
			ErrorCode code = (ErrorCode)bitorder::read(payload[4:4], UIntBE);
			c.state = CLOSING;
			c.events.push({ .kind = GOAWAY, .last_stream_id = last_id, .error_code = code });

		case PRIORITY:
			// Priority hints are advisory and deprecated in RFC 9113; validate length only.
			if ((uint)hdr.stream_id == 0 || payload.len != 5) return PROTOCOL_ERROR~;

		case CONTINUATION:
			return PROTOCOL_ERROR~;

		default:
			break;
	}
}

<* Parse all complete frames currently buffered in rx_buf. *>
fn void? parse_rx(H2Conn* c) @local
{
	if (c.state == WAIT_PREFACE)
	{
		sz avail = c.rx_buf.index - c.rx_pos;
		if (avail < CLIENT_PREFACE.len) return;
		char[] head = c.rx_buf.bytes[c.rx_pos:CLIENT_PREFACE.len];
		if ((String)head != CLIENT_PREFACE)
		{
			c.state = CLOSED;
			return INVALID_PREFACE~;
		}
		c.rx_pos += CLIENT_PREFACE.len;
		c.state = OPEN;
	}

	while (c.rx_buf.index - c.rx_pos >= FRAME_HEADER_SIZE)
	{
		FrameHeader hdr = parse_frame_header(c.rx_buf.bytes[c.rx_pos:FRAME_HEADER_SIZE])!;
		if (hdr.length > DEFAULT_MAX_FRAME_SIZE)
		{
			c.send_goaway(ErrorCode.FRAME_SIZE_ERROR, "frame exceeds max size");
			return FRAME_SIZE_EXCEEDED~;
		}
		sz need = FRAME_HEADER_SIZE + (sz)hdr.length;
		if (c.rx_buf.index - c.rx_pos < need) break;

		char[] payload = hdr.length > 0 ? c.rx_buf.bytes[c.rx_pos + FRAME_HEADER_SIZE:hdr.length] : {};
		c.rx_pos += need;
		handle_frame(c, hdr, payload)!;
	}
	compact_buf(&c.rx_buf, &c.rx_pos);
	prune_closed_streams(c);
}

<*
 Non-blocking I/O pump: flushes outbound bytes, reads available socket bytes,
 parses incoming HTTP/2 frames, and flushes protocol replies (ACKs, WINDOW_UPDATE).

 @return? CONN_CLOSED, INVALID_PREFACE, PROTOCOL_ERROR, FRAME_SIZE_EXCEEDED
*>
fn void? H2Conn.pump(&self)
{
	if (self.state == CLOSED) return CONN_CLOSED~;
	flush_tx(self)!;

	char[16384] tmp @noinit;
	while (true)
	{
		sz? n = self.transport.read(&tmp);
		if (catch err = n)
		{
			if (err == transport::WOULD_BLOCK) break;
			if (err == transport::EOF)
			{
				// Parse anything already buffered before closing.
				parse_rx(self)!;
				self.state = CLOSED;
				return;
			}
			self.state = CLOSED;
			return CONN_CLOSED~;
		}
		if (n == 0) break;
		(void)self.rx_buf.write(tmp[:n]);
	}

	parse_rx(self)!;
	flush_tx(self)!;
}

<*
 Drive the connection once, waiting up to timeout_ms for transport readiness if no
 events are already queued.

 @param timeout_ms : "Maximum poll wait in milliseconds"

 @return? CONN_CLOSED, INVALID_PREFACE, PROTOCOL_ERROR, FRAME_SIZE_EXCEEDED
*>
fn void? H2Conn.step(&self, long timeout_ms)
{
	self.pump()!;
	if (self.has_events() || self.state == CLOSED) return;
	(void)self.transport.poll(self.has_pending_write(), timeout_ms);
	self.pump()!;
}
