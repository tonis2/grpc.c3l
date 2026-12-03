<*
 Protobuf v3 binary encoder writing into a growable byte buffer.
*>
module grpc::pb;
import std::io, std::core::bitorder;

<* Growable Protobuf wire encoder backed by a ByteWriter. *>
struct PbEncoder
{
	<* Underlying byte buffer owned by the configured allocator. *>
	ByteWriter buf;
}

<*
 Initialize an encoder using the given allocator. Call free() when done.

 @param [&inout] allocator : "Owns the encoded byte buffer"
 @param reserve : "Optional initial byte capacity"
*>
fn void PbEncoder.init(&self, Allocator allocator, sz reserve = 64)
{
	self.buf.init(allocator, reserve);
}

<*
 Initialize an encoder backed by temp memory (tmem).

 @param reserve : "Optional initial byte capacity"
*>
fn void PbEncoder.tinit(&self, sz reserve = 64)
{
	self.buf.tinit(reserve);
}

<* Release the backing byte buffer. *>
fn void PbEncoder.free(&self)
{
	(void)self.buf.destroy();
}

<* Reset the write cursor to zero while keeping allocated capacity. *>
fn void PbEncoder.clear(&self)
{
	self.buf.index = 0;
}

<* Return a borrowed view of the encoded bytes written so far. *>
fn char[] PbEncoder.bytes(&self) => self.buf.array_view();

<* Return the number of encoded bytes written so far. *>
fn sz PbEncoder.len(&self) => self.buf.index;

<*
 Write an unsigned 64-bit base-128 varint.

 @param v : "Unsigned value to encode"
*>
fn void PbEncoder.write_varint(&self, ulong v)
{
	char[10] tmp @noinit;
	sz n = 0;
	while (v >= 0x80)
	{
		tmp[n++] = (char)((v & 0x7F) | 0x80);
		v >>= 7;
	}
	tmp[n++] = (char)v;
	(void)self.buf.write(tmp[:n]);
}

<*
 Write a field tag (field number + wire type).

 @param field : "Protobuf field number, must be positive"
 @param wire : "Wire type of the following value"
 @require field > 0 : "Field number must be positive"
*>
fn void PbEncoder.write_tag(&self, uint field, WireType wire)
{
	self.write_varint((ulong)make_tag(field, wire));
}

<*
 Write a raw 32-bit little-endian integer.

 @param v : "Unsigned 32-bit value"
*>
fn void PbEncoder.write_raw_fixed32(&self, uint v)
{
	char[4] raw @noinit;
	bitorder::write(v, &raw, UIntLE);
	(void)self.buf.write(&raw);
}

<*
 Write a raw 64-bit little-endian integer.

 @param v : "Unsigned 64-bit value"
*>
fn void PbEncoder.write_raw_fixed64(&self, ulong v)
{
	char[8] raw @noinit;
	bitorder::write(v, &raw, ULongLE);
	(void)self.buf.write(&raw);
}

<*
 Write a length-delimited byte slice without a field tag.

 @param [in] data : "Raw payload bytes"
*>
fn void PbEncoder.write_raw_bytes(&self, char[] data)
{
	self.write_varint((ulong)data.len);
	if (data.len > 0) (void)self.buf.write(data);
}

<*
 Write a uint32 field. Skipped when zero unless emit_default is true.

 @param field : "Protobuf field number"
 @param v : "Field value"
 @param emit_default : "Write even when zero (e.g. oneof member)"
 @require field > 0 : "Field number must be positive"
*>
fn void PbEncoder.write_uint32(&self, uint field, uint v, bool emit_default = false)
{
	if (v == 0 && !emit_default) return;
	self.write_tag(field, VARINT);
	self.write_varint((ulong)v);
}

<*
 Write a uint64 field. Skipped when zero unless emit_default is true.

 @param field : "Protobuf field number"
 @param v : "Field value"
 @param emit_default : "Write even when zero (e.g. oneof member)"
 @require field > 0 : "Field number must be positive"
*>
fn void PbEncoder.write_uint64(&self, uint field, ulong v, bool emit_default = false)
{
	if (v == 0 && !emit_default) return;
	self.write_tag(field, VARINT);
	self.write_varint(v);
}

<*
 Write an int32 field (two's-complement 64-bit varint for negatives per proto3 spec).

 @param field : "Protobuf field number"
 @param v : "Signed 32-bit value"
 @param emit_default : "Write even when zero"
 @require field > 0 : "Field number must be positive"
*>
fn void PbEncoder.write_int32(&self, uint field, int v, bool emit_default = false)
{
	if (v == 0 && !emit_default) return;
	self.write_tag(field, VARINT);
	// Proto3 sign-extends negative int32 values to 64 bits on the wire (10 bytes).
	self.write_varint((ulong)(long)v);
}

<*
 Write an int64 field.

 @param field : "Protobuf field number"
 @param v : "Signed 64-bit value"
 @param emit_default : "Write even when zero"
 @require field > 0 : "Field number must be positive"
*>
fn void PbEncoder.write_int64(&self, uint field, long v, bool emit_default = false)
{
	if (v == 0 && !emit_default) return;
	self.write_tag(field, VARINT);
	self.write_varint((ulong)v);
}

<*
 Write a ZigZag-encoded sint32 field.

 @param field : "Protobuf field number"
 @param v : "Signed 32-bit value"
 @param emit_default : "Write even when zero"
 @require field > 0 : "Field number must be positive"
*>
fn void PbEncoder.write_sint32(&self, uint field, int v, bool emit_default = false)
{
	if (v == 0 && !emit_default) return;
	self.write_tag(field, VARINT);
	self.write_varint((ulong)zigzag_encode32(v));
}

<*
 Write a ZigZag-encoded sint64 field.

 @param field : "Protobuf field number"
 @param v : "Signed 64-bit value"
 @param emit_default : "Write even when zero"
 @require field > 0 : "Field number must be positive"
*>
fn void PbEncoder.write_sint64(&self, uint field, long v, bool emit_default = false)
{
	if (v == 0 && !emit_default) return;
	self.write_tag(field, VARINT);
	self.write_varint(zigzag_encode64(v));
}

<*
 Write a bool field.

 @param field : "Protobuf field number"
 @param v : "Boolean value"
 @param emit_default : "Write even when false"
 @require field > 0 : "Field number must be positive"
*>
fn void PbEncoder.write_bool(&self, uint field, bool v, bool emit_default = false)
{
	if (!v && !emit_default) return;
	self.write_tag(field, VARINT);
	self.write_varint(v ? 1 : 0);
}

<*
 Write an enum field as a signed 32-bit varint.

 @param field : "Protobuf field number"
 @param v : "Numeric enum value"
 @param emit_default : "Write even when zero"
 @require field > 0 : "Field number must be positive"
*>
fn void PbEncoder.write_enum(&self, uint field, int v, bool emit_default = false)
{
	self.write_int32(field, v, emit_default);
}

<*
 Write a fixed32 field.

 @param field : "Protobuf field number"
 @param v : "Unsigned 32-bit value"
 @param emit_default : "Write even when zero"
 @require field > 0 : "Field number must be positive"
*>
fn void PbEncoder.write_fixed32(&self, uint field, uint v, bool emit_default = false)
{
	if (v == 0 && !emit_default) return;
	self.write_tag(field, FIXED32);
	self.write_raw_fixed32(v);
}

<*
 Write an sfixed32 field.

 @param field : "Protobuf field number"
 @param v : "Signed 32-bit value"
 @param emit_default : "Write even when zero"
 @require field > 0 : "Field number must be positive"
*>
fn void PbEncoder.write_sfixed32(&self, uint field, int v, bool emit_default = false)
{
	if (v == 0 && !emit_default) return;
	self.write_tag(field, FIXED32);
	self.write_raw_fixed32((uint)v);
}

<*
 Write a fixed64 field.

 @param field : "Protobuf field number"
 @param v : "Unsigned 64-bit value"
 @param emit_default : "Write even when zero"
 @require field > 0 : "Field number must be positive"
*>
fn void PbEncoder.write_fixed64(&self, uint field, ulong v, bool emit_default = false)
{
	if (v == 0 && !emit_default) return;
	self.write_tag(field, FIXED64);
	self.write_raw_fixed64(v);
}

<*
 Write an sfixed64 field.

 @param field : "Protobuf field number"
 @param v : "Signed 64-bit value"
 @param emit_default : "Write even when zero"
 @require field > 0 : "Field number must be positive"
*>
fn void PbEncoder.write_sfixed64(&self, uint field, long v, bool emit_default = false)
{
	if (v == 0 && !emit_default) return;
	self.write_tag(field, FIXED64);
	self.write_raw_fixed64((ulong)v);
}

<*
 Write an IEEE-754 float field.

 @param field : "Protobuf field number"
 @param v : "32-bit floating-point value"
 @param emit_default : "Write even when 0.0 (positive zero)"
 @require field > 0 : "Field number must be positive"
*>
fn void PbEncoder.write_float(&self, uint field, float v, bool emit_default = false)
{
	uint bits = bitcast(v, uint);
	if (bits == 0 && !emit_default) return;
	self.write_tag(field, FIXED32);
	self.write_raw_fixed32(bits);
}

<*
 Write an IEEE-754 double field.

 @param field : "Protobuf field number"
 @param v : "64-bit floating-point value"
 @param emit_default : "Write even when 0.0 (positive zero)"
 @require field > 0 : "Field number must be positive"
*>
fn void PbEncoder.write_double(&self, uint field, double v, bool emit_default = false)
{
	ulong bits = bitcast(v, ulong);
	if (bits == 0 && !emit_default) return;
	self.write_tag(field, FIXED64);
	self.write_raw_fixed64(bits);
}

<*
 Write a UTF-8 string field.

 @param field : "Protobuf field number"
 @param [in] s : "UTF-8 string value"
 @param emit_default : "Write even when empty"
 @require field > 0 : "Field number must be positive"
*>
fn void PbEncoder.write_string(&self, uint field, String s, bool emit_default = false)
{
	if (s.len == 0 && !emit_default) return;
	self.write_tag(field, LEN);
	self.write_raw_bytes((char[])s);
}

<*
 Write a bytes field.

 @param field : "Protobuf field number"
 @param [in] data : "Byte slice value"
 @param emit_default : "Write even when empty"
 @require field > 0 : "Field number must be positive"
*>
fn void PbEncoder.write_bytes(&self, uint field, char[] data, bool emit_default = false)
{
	if (data.len == 0 && !emit_default) return;
	self.write_tag(field, LEN);
	self.write_raw_bytes(data);
}

<*
 Write an already-encoded embedded message field.

 @param field : "Protobuf field number"
 @param [in] encoded : "Wire bytes of the child message"
 @param emit_empty : "Write tag+0 even if encoded is empty (always true for present message fields)"
 @require field > 0 : "Field number must be positive"
*>
fn void PbEncoder.write_message(&self, uint field, char[] encoded, bool emit_empty = true)
{
	if (encoded.len == 0 && !emit_empty) return;
	self.write_tag(field, LEN);
	self.write_raw_bytes(encoded);
}

<*
 Write a proto3 packed repeated uint64 field.

 @param field : "Protobuf field number"
 @param [in] values : "Elements to encode"
 @require field > 0 : "Field number must be positive"
*>
fn void PbEncoder.write_packed_uint64(&self, uint field, ulong[] values)
{
	if (values.len == 0) return;
	sz total = 0;
	foreach (v : values) total += varint_size(v);
	self.write_tag(field, LEN);
	self.write_varint((ulong)total);
	foreach (v : values) self.write_varint(v);
}

<*
 Write a proto3 packed repeated uint32 field.

 @param field : "Protobuf field number"
 @param [in] values : "Elements to encode"
 @require field > 0 : "Field number must be positive"
*>
fn void PbEncoder.write_packed_uint32(&self, uint field, uint[] values)
{
	if (values.len == 0) return;
	sz total = 0;
	foreach (v : values) total += varint_size((ulong)v);
	self.write_tag(field, LEN);
	self.write_varint((ulong)total);
	foreach (v : values) self.write_varint((ulong)v);
}

<*
 Write a proto3 packed repeated int32 field.

 @param field : "Protobuf field number"
 @param [in] values : "Elements to encode"
 @require field > 0 : "Field number must be positive"
*>
fn void PbEncoder.write_packed_int32(&self, uint field, int[] values)
{
	if (values.len == 0) return;
	sz total = 0;
	foreach (v : values) total += varint_size((ulong)(long)v);
	self.write_tag(field, LEN);
	self.write_varint((ulong)total);
	foreach (v : values) self.write_varint((ulong)(long)v);
}

<*
 Write a proto3 packed repeated float field.

 @param field : "Protobuf field number"
 @param [in] values : "Elements to encode"
 @require field > 0 : "Field number must be positive"
*>
fn void PbEncoder.write_packed_float(&self, uint field, float[] values)
{
	if (values.len == 0) return;
	self.write_tag(field, LEN);
	self.write_varint((ulong)(values.len * 4));
	foreach (v : values) self.write_raw_fixed32(bitcast(v, uint));
}

<*
 Write a proto3 packed repeated double field.

 @param field : "Protobuf field number"
 @param [in] values : "Elements to encode"
 @require field > 0 : "Field number must be positive"
*>
fn void PbEncoder.write_packed_double(&self, uint field, double[] values)
{
	if (values.len == 0) return;
	self.write_tag(field, LEN);
	self.write_varint((ulong)(values.len * 8));
	foreach (v : values) self.write_raw_fixed64(bitcast(v, ulong));
}
