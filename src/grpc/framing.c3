<*
 gRPC over HTTP/2 status codes, percent-encoded messages, and 5-byte length-prefixed framing.
*>
module grpc;
import grpc::h2, std::io, std::core::bitorder;

<* Failures returned by gRPC framing, client, and server operations. *>
excuse
{
	MESSAGE_INCOMPLETE,
	MESSAGE_TOO_LARGE,
	COMPRESSION_UNSUPPORTED,
	NO_MESSAGE,
	STREAM_EOF,
	STREAM_NOT_FOUND,
	CONN_NOT_FOUND,
	CONNECTION_CLOSED,
	TIMEOUT,
	HEADER_NOT_FOUND,
	RPC_STATUS_ERROR,
}

<* Standard gRPC status codes (0..16). *>
constset StatusCode : uint
{
	OK                  = 0,
	CANCELLED           = 1,
	UNKNOWN             = 2,
	INVALID_ARGUMENT    = 3,
	DEADLINE_EXCEEDED   = 4,
	NOT_FOUND           = 5,
	ALREADY_EXISTS      = 6,
	PERMISSION_DENIED   = 7,
	RESOURCE_EXHAUSTED  = 8,
	FAILED_PRECONDITION = 9,
	ABORTED             = 10,
	OUT_OF_RANGE        = 11,
	UNIMPLEMENTED       = 12,
	INTERNAL            = 13,
	UNAVAILABLE         = 14,
	DATA_LOSS           = 15,
	UNAUTHENTICATED     = 16,
}

<* Status code plus optional human-readable detail string. *>
struct GrpcStatus
{
	StatusCode code;
	<* Optional error detail. Owned by whoever allocated it, or empty/static. *>
	String message;
}

<* Fixed size of the gRPC Length-Prefixed-Message header: [compressed:u8][len:u32be]. *>
const sz FRAME_PREFIX_SIZE = 5;

<* Default upper bound for a single gRPC message payload (4 MiB). *>
const uint DEFAULT_MAX_MESSAGE_SIZE = 4 * 1024 * 1024;

<* One decoded gRPC length-prefixed message borrowing the input buffer. *>
struct GrpcFrame
{
	<* Borrowed message payload slice inside the source buffer. *>
	char[] payload;
	<* Total wire bytes consumed (5 + payload.len). *>
	sz consumed;
}

<*
 Construct a GrpcStatus with code OK and no message.

 @return "Status with code OK"
*>
fn GrpcStatus status_ok() @inline => (GrpcStatus){ .code = OK, .message = "" };

<*
 Construct a GrpcStatus with the given code and message.

 @param code : "gRPC status code"
 @param [in] message : "Status detail (not copied)"

 @return "GrpcStatus value"
*>
fn GrpcStatus status_err(StatusCode code, String message = "") @inline
{
	return (GrpcStatus){ .code = code, .message = message };
}

<*
 Return the canonical uppercase name of a gRPC status code.

 @param code : "Status code value"

 @return "Static status name string"
*>
fn String status_name(StatusCode code)
{
	switch (code)
	{
		case OK: return "OK";
		case CANCELLED: return "CANCELLED";
		case UNKNOWN: return "UNKNOWN";
		case INVALID_ARGUMENT: return "INVALID_ARGUMENT";
		case DEADLINE_EXCEEDED: return "DEADLINE_EXCEEDED";
		case NOT_FOUND: return "NOT_FOUND";
		case ALREADY_EXISTS: return "ALREADY_EXISTS";
		case PERMISSION_DENIED: return "PERMISSION_DENIED";
		case RESOURCE_EXHAUSTED: return "RESOURCE_EXHAUSTED";
		case FAILED_PRECONDITION: return "FAILED_PRECONDITION";
		case ABORTED: return "ABORTED";
		case OUT_OF_RANGE: return "OUT_OF_RANGE";
		case UNIMPLEMENTED: return "UNIMPLEMENTED";
		case INTERNAL: return "INTERNAL";
		case UNAVAILABLE: return "UNAVAILABLE";
		case DATA_LOSS: return "DATA_LOSS";
		case UNAUTHENTICATED: return "UNAUTHENTICATED";
		default: return "UNKNOWN";
	}
}

<*
 Parse an ASCII decimal grpc-status trailer value into a StatusCode.

 @param [in] raw : "Decimal status text from grpc-status header"

 @return "Parsed StatusCode, or UNKNOWN if invalid"
*>
fn StatusCode parse_status_code(String raw)
{
	uint? v = raw.to_uint();
	if (catch err = v) return StatusCode.UNKNOWN;
	if (v > (uint)StatusCode.UNAUTHENTICATED) return StatusCode.UNKNOWN;
	return (StatusCode)v;
}

<*
 Map a non-200 HTTP :status code to its gRPC status per the gRPC over HTTP/2 spec.

 @param [in] http_status : "ASCII HTTP status code (e.g. \"404\")"

 @return "Equivalent gRPC StatusCode"
*>
fn StatusCode status_from_http(String http_status)
{
	if (http_status == "400") return StatusCode.INTERNAL;
	if (http_status == "401") return StatusCode.UNAUTHENTICATED;
	if (http_status == "403") return StatusCode.PERMISSION_DENIED;
	if (http_status == "404") return StatusCode.UNIMPLEMENTED;
	if (http_status == "429" || http_status == "502" || http_status == "503" || http_status == "504")
	{
		return StatusCode.UNAVAILABLE;
	}
	return StatusCode.UNKNOWN;
}

<*
 Encode one uncompressed gRPC Length-Prefixed-Message into out.

 @param [in] payload : "Serialized Protobuf message bytes"
 @param [&inout] out : "Destination ByteWriter"
*>
fn void encode_grpc_frame(char[] payload, ByteWriter* out)
{
	char[FRAME_PREFIX_SIZE] prefix @noinit;
	prefix[0] = 0; // Compressed-Flag = 0 (identity)
	bitorder::write((uint)payload.len, prefix[1:4], UIntBE);
	(void)out.write(&prefix);
	if (payload.len > 0) (void)out.write(payload);
}

<*
 Try to decode one gRPC Length-Prefixed-Message from the front of buf.

 @param [in] buf : "Accumulated HTTP/2 DATA bytes"
 @param max_size : "Maximum allowed message payload length in bytes"

 @return "Decoded frame borrowing buf, plus total bytes consumed"
 @return? MESSAGE_INCOMPLETE, COMPRESSION_UNSUPPORTED, MESSAGE_TOO_LARGE
*>
fn GrpcFrame? try_decode_grpc_frame(char[] buf, uint max_size = DEFAULT_MAX_MESSAGE_SIZE)
{
	if (buf.len < FRAME_PREFIX_SIZE) return MESSAGE_INCOMPLETE~;
	if (buf[0] != 0) return COMPRESSION_UNSUPPORTED~;
	uint len = bitorder::read(buf[1:4], UIntBE);
	if (len > max_size) return MESSAGE_TOO_LARGE~;
	sz total = FRAME_PREFIX_SIZE + (sz)len;
	if (buf.len < total) return MESSAGE_INCOMPLETE~;
	char[] payload = len > 0 ? buf[FRAME_PREFIX_SIZE:len] : {};
	return (GrpcFrame){ .payload = payload, .consumed = total };
}

<* Hex digit table for percent-encoding grpc-message headers. *>
char[16] hex_digits @local = "0123456789ABCDEF";

<* Decode one ASCII hex nibble, or -1 if invalid. *>
fn int hex_nibble(char c) @local
{
	if (c >= '0' && c <= '9') return (int)(c - '0');
	if (c >= 'A' && c <= 'F') return (int)(c - 'A') + 10;
	if (c >= 'a' && c <= 'f') return (int)(c - 'a') + 10;
	return -1;
}

<*
 Percent-encode a grpc-message header value per the gRPC over HTTP/2 specification.

 @param [in] msg : "Raw UTF-8 status detail string"
 @param [&inout] allocator : "Owns the returned encoded String"

 @return "Percent-encoded ASCII string; caller frees"
*>
fn String percent_encode_message(String msg, Allocator allocator)
{
	DString ds;
	ds.init(allocator, msg.len + 8);
	defer ds.free();
	foreach (c : msg)
	{
		if (c < 0x20 || c > 0x7E || c == '%')
		{
			ds.append_char('%');
			ds.append_char(hex_digits[(c >> 4) & 0x0F]);
			ds.append_char(hex_digits[c & 0x0F]);
		}
		else
		{
			ds.append_char(c);
		}
	}
	return ds.copy_str(allocator);
}

<*
 Percent-decode a grpc-message header value.

 @param [in] encoded : "Percent-encoded ASCII grpc-message value"
 @param [&inout] allocator : "Owns the returned decoded String"

 @return "Decoded UTF-8 string; caller frees"
*>
fn String percent_decode_message(String encoded, Allocator allocator)
{
	DString ds;
	ds.init(allocator, encoded.len);
	defer ds.free();
	sz i = 0;
	while (i < encoded.len)
	{
		if (encoded[i] == '%' && i + 2 < encoded.len)
		{
			int hi = hex_nibble(encoded[i + 1]);
			int lo = hex_nibble(encoded[i + 2]);
			if (hi >= 0 && lo >= 0)
			{
				ds.append_char((char)((hi << 4) | lo));
				i += 3;
				continue;
			}
		}
		ds.append_char(encoded[i++]);
	}
	return ds.copy_str(allocator);
}

<*
 Find the first header matching name inside headers.

 @param [in] headers : "Decoded HTTP/2 header slice"
 @param [in] name : "Lowercase header name to search for"

 @return "Borrowed header value"
 @return? HEADER_NOT_FOUND
*>
fn String? find_header(Header[] headers, String name)
{
	foreach (h : headers)
	{
		if (h.name == name) return h.value;
	}
	return HEADER_NOT_FOUND~;
}
