<*
 Protobuf v3 wire primitives: wire types, tags, varint sizing and ZigZag coding.
*>
module grpc::pb;

<* Failures returned while decoding Protobuf wire data. *>
excuse
{
	TRUNCATED,
	INVALID_VARINT,
	INVALID_TAG,
	INVALID_WIRE_TYPE,
	DEPTH_LIMIT_EXCEEDED,
}

<* Protobuf binary wire types encoded in the low 3 bits of every field tag. *>
constset WireType : char
{
	VARINT      = 0,
	FIXED64     = 1,
	LEN         = 2,
	START_GROUP = 3,
	END_GROUP   = 4,
	FIXED32     = 5,
}

<* Decoded field number and wire type from a Protobuf tag varint. *>
struct PbTag
{
	<* Protobuf field number (1..536870911). *>
	uint field_number;
	<* Wire encoding of the following value. *>
	WireType wire_type;
}

<* Maximum nested message depth allowed while skipping unknown fields. *>
const int MAX_SKIP_DEPTH = 64;

<*
 Pack a field number and wire type into a Protobuf tag varint value.

 @param field_number : "Protobuf field number, must be positive"
 @param wire_type : "Wire encoding of the field value"
 @require field_number > 0 : "Field number must be positive"

 @return "Packed 32-bit tag value"
*>
fn uint make_tag(uint field_number, WireType wire_type) @inline
{
	return (field_number << 3) | (uint)(char)wire_type;
}

<*
 Unpack a raw tag varint into its field number and wire type.

 @param raw : "Raw varint value read from the wire"

 @return "Decoded field number and wire type"
 @return? INVALID_TAG, INVALID_WIRE_TYPE
*>
fn PbTag? parse_tag(ulong raw)
{
	if (raw == 0 || raw > uint::max) return INVALID_TAG~;
	uint field = (uint)(raw >> 3);
	if (field == 0) return INVALID_TAG~;
	char wt = (char)(raw & 0x07);
	if (wt > 5) return INVALID_WIRE_TYPE~;
	return (PbTag){ .field_number = field, .wire_type = (WireType)wt };
}

<*
 ZigZag-encode a signed 32-bit integer (sint32) to unsigned.

 @param v : "Signed 32-bit integer"

 @return "Unsigned ZigZag-encoded value"
*>
fn uint zigzag_encode32(int v) @inline
{
	return ((uint)v << 1) ^ (uint)(v >> 31);
}

<*
 ZigZag-decode an unsigned 32-bit value back to signed (sint32).

 @param v : "Unsigned ZigZag-encoded value"

 @return "Decoded signed 32-bit integer"
*>
fn int zigzag_decode32(uint v) @inline
{
	return (int)((v >> 1) ^ -(int)(v & 1));
}

<*
 ZigZag-encode a signed 64-bit integer (sint64) to unsigned.

 @param v : "Signed 64-bit integer"

 @return "Unsigned ZigZag-encoded value"
*>
fn ulong zigzag_encode64(long v) @inline
{
	return ((ulong)v << 1) ^ (ulong)(v >> 63);
}

<*
 ZigZag-decode an unsigned 64-bit value back to signed (sint64).

 @param v : "Unsigned ZigZag-encoded value"

 @return "Decoded signed 64-bit integer"
*>
fn long zigzag_decode64(ulong v) @inline
{
	return (long)((v >> 1) ^ -(long)(v & 1));
}

<*
 Compute the encoded byte length of an unsigned 64-bit varint.

 @param v : "Unsigned 64-bit value"

 @return "Encoded size in bytes (1..10)"
*>
fn sz varint_size(ulong v) @inline
{
	sz n = 1;
	while (v >= 0x80)
	{
		v >>= 7;
		n++;
	}
	return n;
}
