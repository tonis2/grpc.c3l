<*
 RFC 9113 HTTP/2 binary frame constants, header parsing, and frame serialization.
*>
module grpc::h2;
import std::io, std::core::bitorder;

<* Failures returned while parsing HTTP/2 frame wire structures. *>
excuse
{
	FRAME_TRUNCATED,
	FRAME_SIZE_EXCEEDED,
	INVALID_PREFACE,
	PROTOCOL_ERROR,
}

<* Identifies an HTTP/2 stream (0 is the connection control stream; odd=client, even=server). *>
typedef StreamId @constinit = uint;

<* 24-byte HTTP/2 client connection preface required by RFC 9113 §3.4. *>
const String CLIENT_PREFACE = "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n";

<* Fixed size of every HTTP/2 frame header in bytes. *>
const sz FRAME_HEADER_SIZE = 9;

<* RFC 9113 default maximum frame payload length (16 KiB). *>
const uint DEFAULT_MAX_FRAME_SIZE = 16384;

<* RFC 9113 upper bound on SETTINGS_MAX_FRAME_SIZE (16 MiB - 1). *>
const uint MAX_ALLOWED_FRAME_SIZE = 16777215;

<* RFC 9113 default initial flow-control window size (65,535 bytes). *>
const int DEFAULT_WINDOW_SIZE = 65535;

<* RFC 9113 §6 HTTP/2 frame types. *>
constset FrameType : char
{
	DATA          = 0x0,
	HEADERS       = 0x1,
	PRIORITY      = 0x2,
	RST_STREAM    = 0x3,
	SETTINGS      = 0x4,
	PUSH_PROMISE  = 0x5,
	PING          = 0x6,
	GOAWAY        = 0x7,
	WINDOW_UPDATE = 0x8,
	CONTINUATION  = 0x9,
}

<* RFC 9113 §6 HTTP/2 frame flag bits. *>
constset FrameFlags : char
{
	NONE        = 0x0,
	END_STREAM  = 0x1,
	ACK         = 0x1,
	END_HEADERS = 0x4,
	PADDED      = 0x8,
	PRIORITY    = 0x20,
}

<* RFC 9113 §7 HTTP/2 error codes carried by RST_STREAM and GOAWAY. *>
constset ErrorCode : uint
{
	NO_ERROR            = 0x0,
	PROTOCOL_ERROR      = 0x1,
	INTERNAL_ERROR      = 0x2,
	FLOW_CONTROL_ERROR  = 0x3,
	SETTINGS_TIMEOUT    = 0x4,
	STREAM_CLOSED       = 0x5,
	FRAME_SIZE_ERROR    = 0x6,
	REFUSED_STREAM      = 0x7,
	CANCEL              = 0x8,
	COMPRESSION_ERROR   = 0x9,
	CONNECT_ERROR       = 0xa,
	ENHANCE_YOUR_CALM   = 0xb,
	INADEQUATE_SECURITY = 0xc,
	HTTP_1_1_REQUIRED   = 0xd,
}

<* RFC 9113 §6.5.2 HTTP/2 SETTINGS identifiers. *>
constset SettingId : ushort
{
	HEADER_TABLE_SIZE      = 0x1,
	ENABLE_PUSH            = 0x2,
	MAX_CONCURRENT_STREAMS = 0x3,
	INITIAL_WINDOW_SIZE    = 0x4,
	MAX_FRAME_SIZE         = 0x5,
	MAX_HEADER_LIST_SIZE   = 0x6,
}

<* One 6-byte SETTINGS parameter entry. *>
struct Setting
{
	SettingId id;
	uint value;
}

<* Decoded 9-byte HTTP/2 frame header. *>
struct FrameHeader
{
	<* 24-bit payload byte length. *>
	uint length;
	FrameType type;
	FrameFlags flags;
	<* 31-bit stream identifier (reserved high bit masked out). *>
	StreamId stream_id;
}

<*
 Parse a 9-byte HTTP/2 frame header.

 @param [in] raw : "At least 9 bytes of wire data"

 @return "Decoded frame header"
 @return? FRAME_TRUNCATED
*>
fn FrameHeader? parse_frame_header(char[] raw)
{
	if (raw.len < FRAME_HEADER_SIZE) return FRAME_TRUNCATED~;
	uint length = ((uint)raw[0] << 16) | ((uint)raw[1] << 8) | (uint)raw[2];
	uint sid = bitorder::read(raw[5:4], UIntBE) & 0x7FFFFFFFu;
	return (FrameHeader){
		.length = length,
		.type = (FrameType)raw[3],
		.flags = (FrameFlags)raw[4],
		.stream_id = (StreamId)sid,
	};
}

<*
 Write a 9-byte HTTP/2 frame header into out.

 @param [&inout] out : "Destination ByteWriter"
 @param hdr : "Header to serialize"
 @require hdr.length <= MAX_ALLOWED_FRAME_SIZE : "Frame length exceeds 24-bit maximum"
*>
fn void write_frame_header(ByteWriter* out, FrameHeader hdr)
{
	char[FRAME_HEADER_SIZE] raw @noinit;
	raw[0] = (char)((hdr.length >> 16) & 0xFF);
	raw[1] = (char)((hdr.length >> 8) & 0xFF);
	raw[2] = (char)(hdr.length & 0xFF);
	raw[3] = (char)hdr.type;
	raw[4] = (char)hdr.flags;
	bitorder::write((uint)hdr.stream_id & 0x7FFFFFFFu, raw[5:4], UIntBE);
	(void)out.write(&raw);
}

<*
 Write a SETTINGS frame containing the given parameters.

 @param [&inout] out : "Destination ByteWriter"
 @param [in] settings : "Setting entries to send"
*>
fn void write_settings(ByteWriter* out, Setting[] settings)
{
	write_frame_header(out, {
		.length = (uint)(settings.len * 6),
		.type = SETTINGS,
		.flags = NONE,
		.stream_id = 0,
	});
	foreach (s : settings)
	{
		char[6] entry @noinit;
		bitorder::write((ushort)s.id, entry[0:2], UShortBE);
		bitorder::write(s.value, entry[2:4], UIntBE);
		(void)out.write(&entry);
	}
}

<*
 Write an empty SETTINGS ACK frame.

 @param [&inout] out : "Destination ByteWriter"
*>
fn void write_settings_ack(ByteWriter* out)
{
	write_frame_header(out, {
		.length = 0,
		.type = SETTINGS,
		.flags = ACK,
		.stream_id = 0,
	});
}

<*
 Write a HEADERS frame (plus CONTINUATION frames if header_block exceeds max_frame_size).

 @param [&inout] out : "Destination ByteWriter"
 @param stream_id : "Non-zero target stream"
 @param [in] header_block : "HPACK-encoded header block"
 @param end_stream : "Set END_STREAM on the HEADERS frame"
 @param max_frame_size : "Peer maximum frame payload size"
 @require (uint)stream_id > 0 : "HEADERS stream_id must be non-zero"
 @require max_frame_size >= DEFAULT_MAX_FRAME_SIZE : "max_frame_size below RFC minimum"
*>
fn void write_headers_frame(ByteWriter* out, StreamId stream_id, char[] header_block, bool end_stream, uint max_frame_size = DEFAULT_MAX_FRAME_SIZE)
{
	sz offset = 0;
	bool first = true;
	while (first || offset < header_block.len)
	{
		sz remain = header_block.len - offset;
		sz chunk = remain > (sz)max_frame_size ? (sz)max_frame_size : remain;
		bool last = (offset + chunk) >= header_block.len;

		FrameFlags flags = NONE;
		if (first && end_stream) flags |= END_STREAM;
		if (last) flags |= END_HEADERS;

		write_frame_header(out, {
			.length = (uint)chunk,
			.type = first ? HEADERS : CONTINUATION,
			.flags = flags,
			.stream_id = stream_id,
		});
		if (chunk > 0) (void)out.write(header_block[offset:chunk]);
		offset += chunk;
		first = false;
	}
}

<*
 Write one or more DATA frames respecting max_frame_size.

 @param [&inout] out : "Destination ByteWriter"
 @param stream_id : "Non-zero target stream"
 @param [in] payload : "Payload bytes to send"
 @param end_stream : "Set END_STREAM on the final DATA frame"
 @param max_frame_size : "Peer maximum frame payload size"
 @require (uint)stream_id > 0 : "DATA stream_id must be non-zero"
 @require max_frame_size >= DEFAULT_MAX_FRAME_SIZE : "max_frame_size below RFC minimum"
*>
fn void write_data_frame(ByteWriter* out, StreamId stream_id, char[] payload, bool end_stream, uint max_frame_size = DEFAULT_MAX_FRAME_SIZE)
{
	if (payload.len == 0)
	{
		write_frame_header(out, {
			.length = 0,
			.type = DATA,
			.flags = end_stream ? END_STREAM : NONE,
			.stream_id = stream_id,
		});
		return;
	}
	sz offset = 0;
	while (offset < payload.len)
	{
		sz remain = payload.len - offset;
		sz chunk = remain > (sz)max_frame_size ? (sz)max_frame_size : remain;
		bool last = (offset + chunk) >= payload.len;
		write_frame_header(out, {
			.length = (uint)chunk,
			.type = DATA,
			.flags = (last && end_stream) ? END_STREAM : NONE,
			.stream_id = stream_id,
		});
		(void)out.write(payload[offset:chunk]);
		offset += chunk;
	}
}

<*
 Write an 8-byte PING or PING ACK frame.

 @param [&inout] out : "Destination ByteWriter"
 @param opaque : "8-byte opaque ping payload"
 @param ack : "True to emit PING ACK"
*>
fn void write_ping(ByteWriter* out, char[8] opaque, bool ack)
{
	write_frame_header(out, {
		.length = 8,
		.type = PING,
		.flags = ack ? ACK : NONE,
		.stream_id = 0,
	});
	(void)out.write(&opaque);
}

<*
 Write a WINDOW_UPDATE frame for the connection (stream 0) or a specific stream.

 @param [&inout] out : "Destination ByteWriter"
 @param stream_id : "0 for connection window, or a stream id"
 @param increment : "Window size increment (1..2^31-1)"
 @require increment > 0 && increment <= 0x7FFFFFFFu : "Invalid WINDOW_UPDATE increment"
*>
fn void write_window_update(ByteWriter* out, StreamId stream_id, uint increment)
{
	write_frame_header(out, {
		.length = 4,
		.type = WINDOW_UPDATE,
		.flags = NONE,
		.stream_id = stream_id,
	});
	char[4] raw @noinit;
	bitorder::write(increment & 0x7FFFFFFFu, &raw, UIntBE);
	(void)out.write(&raw);
}

<*
 Write a RST_STREAM frame terminating a stream with an error code.

 @param [&inout] out : "Destination ByteWriter"
 @param stream_id : "Non-zero target stream"
 @param code : "HTTP/2 error code"
 @require (uint)stream_id > 0 : "RST_STREAM stream_id must be non-zero"
*>
fn void write_rst_stream(ByteWriter* out, StreamId stream_id, ErrorCode code)
{
	write_frame_header(out, {
		.length = 4,
		.type = RST_STREAM,
		.flags = NONE,
		.stream_id = stream_id,
	});
	char[4] raw @noinit;
	bitorder::write((uint)code, &raw, UIntBE);
	(void)out.write(&raw);
}

<*
 Write a GOAWAY frame initiating graceful connection shutdown.

 @param [&inout] out : "Destination ByteWriter"
 @param last_stream_id : "Highest peer-initiated stream id processed"
 @param code : "HTTP/2 error code"
 @param [in] debug_msg : "Optional opaque diagnostic string"
*>
fn void write_goaway(ByteWriter* out, StreamId last_stream_id, ErrorCode code, String debug_msg = "")
{
	write_frame_header(out, {
		.length = (uint)(8 + debug_msg.len),
		.type = GOAWAY,
		.flags = NONE,
		.stream_id = 0,
	});
	char[8] raw @noinit;
	bitorder::write((uint)last_stream_id & 0x7FFFFFFFu, raw[0:4], UIntBE);
	bitorder::write((uint)code, raw[4:4], UIntBE);
	(void)out.write(&raw);
	if (debug_msg.len > 0) (void)out.write((char[])debug_msg);
}
