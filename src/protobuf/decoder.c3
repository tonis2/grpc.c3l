<*
 Zero-copy Protobuf v3 binary decoder over a borrowed byte slice.
*>
module grpc::pb;
import std::core::bitorder;

<* Slice-backed Protobuf decoder. Strings and bytes returned borrow data directly. *>
struct PbDecoder
{
	<* Borrowed input buffer. *>
	char[] data;
	<* Current read offset in bytes. *>
	sz pos;
}

<*
 Create a decoder over a borrowed byte slice.

 @param [in] data : "Wire bytes to decode; must outlive the decoder and borrowed slices"

 @return "Initialized decoder positioned at offset 0"
*>
fn PbDecoder decoder_init(char[] data) @inline
{
	return (PbDecoder){ .data = data, .pos = 0 };
}

<* Return true when all bytes have been consumed. *>
fn bool PbDecoder.eof(&self) @inline => self.pos >= self.data.len;

<* Return the number of unread bytes remaining. *>
fn sz PbDecoder.remaining(&self) @inline => self.data.len - self.pos;

<*
 Read a base-128 unsigned varint (up to 10 bytes).

 @return "Decoded 64-bit unsigned value"
 @return? TRUNCATED, INVALID_VARINT
*>
fn ulong? PbDecoder.read_varint(&self)
{
	ulong result = 0;
	uint shift = 0;
	for (int i = 0; i < 10; i++)
	{
		if (self.pos >= self.data.len) return TRUNCATED~;
		char b = self.data[self.pos++];
		if (i == 9 && b > 0x01) return INVALID_VARINT~;
		result |= (ulong)(b & 0x7F) << shift;
		if ((b & 0x80) == 0) return result;
		shift += 7;
	}
	return INVALID_VARINT~;
}

<*
 Read and validate the next field tag.

 @return "Field number and wire type"
 @return? TRUNCATED, INVALID_VARINT, INVALID_TAG, INVALID_WIRE_TYPE
*>
fn PbTag? PbDecoder.next_tag(&self)
{
	ulong raw = self.read_varint()!;
	return parse_tag(raw);
}

<* Read a uint32 varint value. @return? TRUNCATED, INVALID_VARINT *>
fn uint? PbDecoder.read_uint32(&self) => (uint)self.read_varint()!;

<* Read a uint64 varint value. @return? TRUNCATED, INVALID_VARINT *>
fn ulong? PbDecoder.read_uint64(&self) => self.read_varint();

<* Read an int32 varint value. @return? TRUNCATED, INVALID_VARINT *>
fn int? PbDecoder.read_int32(&self) => (int)self.read_varint()!;

<* Read an int64 varint value. @return? TRUNCATED, INVALID_VARINT *>
fn long? PbDecoder.read_int64(&self) => (long)self.read_varint()!;

<* Read a ZigZag-encoded sint32 value. @return? TRUNCATED, INVALID_VARINT *>
fn int? PbDecoder.read_sint32(&self) => zigzag_decode32((uint)self.read_varint()!);

<* Read a ZigZag-encoded sint64 value. @return? TRUNCATED, INVALID_VARINT *>
fn long? PbDecoder.read_sint64(&self) => zigzag_decode64(self.read_varint()!);

<* Read a bool varint value. @return? TRUNCATED, INVALID_VARINT *>
fn bool? PbDecoder.read_bool(&self) => self.read_varint()! != 0;

<* Read an enum varint value. @return? TRUNCATED, INVALID_VARINT *>
fn int? PbDecoder.read_enum(&self) => (int)self.read_varint()!;

<* Read a 32-bit little-endian fixed unsigned integer. @return? TRUNCATED *>
fn uint? PbDecoder.read_fixed32(&self)
{
	if (self.remaining() < 4) return TRUNCATED~;
	uint v = bitorder::read(self.data[self.pos:4], UIntLE);
	self.pos += 4;
	return v;
}

<* Read a 32-bit little-endian fixed signed integer. @return? TRUNCATED *>
fn int? PbDecoder.read_sfixed32(&self) => (int)self.read_fixed32()!;

<* Read a 64-bit little-endian fixed unsigned integer. @return? TRUNCATED *>
fn ulong? PbDecoder.read_fixed64(&self)
{
	if (self.remaining() < 8) return TRUNCATED~;
	ulong v = bitorder::read(self.data[self.pos:8], ULongLE);
	self.pos += 8;
	return v;
}

<* Read a 64-bit little-endian fixed signed integer. @return? TRUNCATED *>
fn long? PbDecoder.read_sfixed64(&self) => (long)self.read_fixed64()!;

<* Read an IEEE-754 32-bit float. @return? TRUNCATED *>
fn float? PbDecoder.read_float(&self) => bitcast(self.read_fixed32()!, float);

<* Read an IEEE-754 64-bit double. @return? TRUNCATED *>
fn double? PbDecoder.read_double(&self) => bitcast(self.read_fixed64()!, double);

<*
 Read a length-delimited byte slice borrowing the underlying input buffer.

 @return "Borrowed slice of payload bytes"
 @return? TRUNCATED, INVALID_VARINT
*>
fn char[]? PbDecoder.read_bytes(&self)
{
	ulong len_u = self.read_varint()!;
	if (len_u > (ulong)self.remaining()) return TRUNCATED~;
	sz len = (sz)len_u;
	char[] slice = self.data[self.pos:len];
	self.pos += len;
	return slice;
}

<*
 Read a length-delimited UTF-8 string borrowing the underlying input buffer.

 @return "Borrowed String slice"
 @return? TRUNCATED, INVALID_VARINT
*>
fn String? PbDecoder.read_string(&self) => (String)self.read_bytes()!;

<*
 Read a length-delimited embedded message or packed field as a nested decoder.

 @return "Sub-decoder bounded to the length-delimited payload"
 @return? TRUNCATED, INVALID_VARINT
*>
fn PbDecoder? PbDecoder.read_subdecoder(&self)
{
	char[] sub = self.read_bytes()!;
	return decoder_init(sub);
}

<*
 Skip one field payload of the given wire type, preserving forward compatibility.

 @param wire : "Wire type from the field tag"
 @param depth : "Internal recursion guard for legacy group wire types"

 @return? TRUNCATED, INVALID_VARINT, INVALID_TAG, INVALID_WIRE_TYPE, DEPTH_LIMIT_EXCEEDED
*>
fn void? PbDecoder.skip_field(&self, WireType wire, int depth = 0)
{
	if (depth > MAX_SKIP_DEPTH) return DEPTH_LIMIT_EXCEEDED~;
	switch (wire)
	{
		case VARINT:
			(void)self.read_varint()!;
		case FIXED64:
			(void)self.read_fixed64()!;
		case LEN:
			(void)self.read_bytes()!;
		case FIXED32:
			(void)self.read_fixed32()!;
		case START_GROUP:
			while (true)
			{
				PbTag sub = self.next_tag()!;
				if (sub.wire_type == END_GROUP) break;
				self.skip_field(sub.wire_type, depth + 1)!;
			}
		default:
			return INVALID_WIRE_TYPE~;
	}
}
