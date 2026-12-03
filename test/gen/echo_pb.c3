<*
 Generated Protobuf v3 types and codecs from echo.proto.
 Do not edit by hand; regenerate with tools/proto_gen.py.
*>
module echo_gen::pb;
import grpc::pb, std::collections::list;

<* Protobuf enum Kind. *>
constset Kind : inline int
{
	KIND_DEFAULT = 0,
	KIND_PING = 1,
	KIND_DATA = 2,
}

<* Protobuf message Tag. *>
struct Tag
{
	String key;
	String value;
}

<* Protobuf message EchoRequest. *>
struct EchoRequest
{
	String text;
	Kind kind;
	float[] weights;
	bool has_meta;
	Tag meta;
}

<* Protobuf message EchoReply. *>
struct EchoReply
{
	bool ok;
	String text;
	ulong[] ids;
}

<* Active branch discriminant for ChatFrame.body. *>
enum ChatFrameBodyCase : char
{
	NONE,
	TEXT,
	CODE,
	TAG,
}

<* Protobuf message ChatFrame. *>
struct ChatFrame
{
	uint seq;
	ChatFrameBodyCase body_case;
	union body
	{
		String text;
		uint code;
		Tag tag;
	}
}

<*
 Release all strings, byte slices, and repeated slices owned by Tag.

 @param [&inout] allocator : "Allocator passed to decode()"
*>
fn void Tag.free(&self, Allocator allocator)
{
	if (self.key.len > 0) self.key.free(allocator);
	self.key = "";
	if (self.value.len > 0) self.value.free(allocator);
	self.value = "";
}

<*
 Encode Tag into enc in Protobuf v3 binary format.

 @param [&inout] enc : "Destination PbEncoder"
*>
fn void Tag.encode(&self, PbEncoder* enc)
{
	enc.write_string(1, self.key);
	enc.write_string(2, self.value);
}

<*
 Serialize Tag into a freshly allocated byte slice.

 @param [&inout] allocator : "Owns the returned byte slice"

 @return "Encoded Protobuf wire bytes; caller frees via alloc::free(allocator, bytes.ptr)"
*>
fn char[] Tag.marshal(&self, Allocator allocator)
{
	PbEncoder enc;
	enc.init(allocator, 64);
	defer enc.free();
	self.encode(&enc);
	char[] view = enc.bytes();
	if (view.len == 0) return {};
	char[] copy = alloc::new_array(allocator, char, view.len);
	mem::copy(copy.ptr, view.ptr, view.len);
	return copy;
}

<*
 Decode Tag from Protobuf v3 wire bytes.

 @param [in] data : "Wire bytes to parse"
 @param [&inout] allocator : "Owns decoded strings, byte slices, and repeated slices"

 @return "Decoded Tag; caller calls free(allocator)"
 @return? pb::TRUNCATED, pb::INVALID_VARINT, pb::INVALID_TAG, pb::INVALID_WIRE_TYPE, pb::DEPTH_LIMIT_EXCEEDED
*>
fn Tag? decode_tag(char[] data, Allocator allocator)
{
	Tag msg;
	defer catch msg.free(allocator);
	PbDecoder dec = pb::decoder_init(data);
	while (!dec.eof())
	{
		PbTag tag = dec.next_tag()!;
		switch (tag.field_number)
		{
			case 1:
				if (tag.wire_type != LEN) { dec.skip_field(tag.wire_type)!; continue; }
				if (msg.key.len > 0) msg.key.free(allocator);
				msg.key = dec.read_string()!.copy(allocator);
			case 2:
				if (tag.wire_type != LEN) { dec.skip_field(tag.wire_type)!; continue; }
				if (msg.value.len > 0) msg.value.free(allocator);
				msg.value = dec.read_string()!.copy(allocator);
			default:
				dec.skip_field(tag.wire_type)!;
		}
	}
	return msg;
}

<*
 Release all strings, byte slices, and repeated slices owned by EchoRequest.

 @param [&inout] allocator : "Allocator passed to decode()"
*>
fn void EchoRequest.free(&self, Allocator allocator)
{
	if (self.text.len > 0) self.text.free(allocator);
	self.text = "";
	if (self.weights.len > 0) alloc::free(allocator, self.weights.ptr);
	self.weights = {};
	if (self.has_meta) self.meta.free(allocator);
	self.has_meta = false;
}

<*
 Encode EchoRequest into enc in Protobuf v3 binary format.

 @param [&inout] enc : "Destination PbEncoder"
*>
fn void EchoRequest.encode(&self, PbEncoder* enc)
{
	enc.write_string(1, self.text);
	enc.write_enum(2, (int)self.kind);
	enc.write_packed_float(3, self.weights);
	if (self.has_meta)
	{
		PbEncoder sub;
		sub.init(enc.buf.allocator, 64);
		defer sub.free();
		self.meta.encode(&sub);
		enc.write_message(4, sub.bytes());
	}
}

<*
 Serialize EchoRequest into a freshly allocated byte slice.

 @param [&inout] allocator : "Owns the returned byte slice"

 @return "Encoded Protobuf wire bytes; caller frees via alloc::free(allocator, bytes.ptr)"
*>
fn char[] EchoRequest.marshal(&self, Allocator allocator)
{
	PbEncoder enc;
	enc.init(allocator, 64);
	defer enc.free();
	self.encode(&enc);
	char[] view = enc.bytes();
	if (view.len == 0) return {};
	char[] copy = alloc::new_array(allocator, char, view.len);
	mem::copy(copy.ptr, view.ptr, view.len);
	return copy;
}

<*
 Decode EchoRequest from Protobuf v3 wire bytes.

 @param [in] data : "Wire bytes to parse"
 @param [&inout] allocator : "Owns decoded strings, byte slices, and repeated slices"

 @return "Decoded EchoRequest; caller calls free(allocator)"
 @return? pb::TRUNCATED, pb::INVALID_VARINT, pb::INVALID_TAG, pb::INVALID_WIRE_TYPE, pb::DEPTH_LIMIT_EXCEEDED
*>
fn EchoRequest? decode_echo_request(char[] data, Allocator allocator)
{
	EchoRequest msg;
	defer catch msg.free(allocator);
	List {float} list_weights;
	list_weights.init(allocator);
	defer list_weights.free();
	PbDecoder dec = pb::decoder_init(data);
	while (!dec.eof())
	{
		PbTag tag = dec.next_tag()!;
		switch (tag.field_number)
		{
			case 1:
				if (tag.wire_type != LEN) { dec.skip_field(tag.wire_type)!; continue; }
				if (msg.text.len > 0) msg.text.free(allocator);
				msg.text = dec.read_string()!.copy(allocator);
			case 2:
				msg.kind = (Kind)dec.read_enum()!;
			case 3:
				if (tag.wire_type == LEN)
				{
					PbDecoder sub = dec.read_subdecoder()!;
					while (!sub.eof()) list_weights.push(sub.read_float()!);
				}
				else
				{
					list_weights.push(dec.read_float()!);
				}
			case 4:
				if (tag.wire_type != LEN) { dec.skip_field(tag.wire_type)!; continue; }
				char[] sub = dec.read_bytes()!;
				if (msg.has_meta) msg.meta.free(allocator);
				msg.meta = decode_tag(sub, allocator)!;
				msg.has_meta = true;
			default:
				dec.skip_field(tag.wire_type)!;
		}
	}
	if (list_weights.len() > 0) msg.weights = list_weights.to_array(allocator);
	return msg;
}

<*
 Release all strings, byte slices, and repeated slices owned by EchoReply.

 @param [&inout] allocator : "Allocator passed to decode()"
*>
fn void EchoReply.free(&self, Allocator allocator)
{
	if (self.text.len > 0) self.text.free(allocator);
	self.text = "";
	if (self.ids.len > 0) alloc::free(allocator, self.ids.ptr);
	self.ids = {};
}

<*
 Encode EchoReply into enc in Protobuf v3 binary format.

 @param [&inout] enc : "Destination PbEncoder"
*>
fn void EchoReply.encode(&self, PbEncoder* enc)
{
	enc.write_bool(1, self.ok);
	enc.write_string(2, self.text);
	enc.write_packed_uint64(3, self.ids);
}

<*
 Serialize EchoReply into a freshly allocated byte slice.

 @param [&inout] allocator : "Owns the returned byte slice"

 @return "Encoded Protobuf wire bytes; caller frees via alloc::free(allocator, bytes.ptr)"
*>
fn char[] EchoReply.marshal(&self, Allocator allocator)
{
	PbEncoder enc;
	enc.init(allocator, 64);
	defer enc.free();
	self.encode(&enc);
	char[] view = enc.bytes();
	if (view.len == 0) return {};
	char[] copy = alloc::new_array(allocator, char, view.len);
	mem::copy(copy.ptr, view.ptr, view.len);
	return copy;
}

<*
 Decode EchoReply from Protobuf v3 wire bytes.

 @param [in] data : "Wire bytes to parse"
 @param [&inout] allocator : "Owns decoded strings, byte slices, and repeated slices"

 @return "Decoded EchoReply; caller calls free(allocator)"
 @return? pb::TRUNCATED, pb::INVALID_VARINT, pb::INVALID_TAG, pb::INVALID_WIRE_TYPE, pb::DEPTH_LIMIT_EXCEEDED
*>
fn EchoReply? decode_echo_reply(char[] data, Allocator allocator)
{
	EchoReply msg;
	defer catch msg.free(allocator);
	List {ulong} list_ids;
	list_ids.init(allocator);
	defer list_ids.free();
	PbDecoder dec = pb::decoder_init(data);
	while (!dec.eof())
	{
		PbTag tag = dec.next_tag()!;
		switch (tag.field_number)
		{
			case 1:
				msg.ok = dec.read_bool()!;
			case 2:
				if (tag.wire_type != LEN) { dec.skip_field(tag.wire_type)!; continue; }
				if (msg.text.len > 0) msg.text.free(allocator);
				msg.text = dec.read_string()!.copy(allocator);
			case 3:
				if (tag.wire_type == LEN)
				{
					PbDecoder sub = dec.read_subdecoder()!;
					while (!sub.eof()) list_ids.push(sub.read_uint64()!);
				}
				else
				{
					list_ids.push(dec.read_uint64()!);
				}
			default:
				dec.skip_field(tag.wire_type)!;
		}
	}
	if (list_ids.len() > 0) msg.ids = list_ids.to_array(allocator);
	return msg;
}

<*
 Release all strings, byte slices, and repeated slices owned by ChatFrame.

 @param [&inout] allocator : "Allocator passed to decode()"
*>
fn void ChatFrame.free(&self, Allocator allocator)
{
	switch (self.body_case)
	{
		case NONE: break;
		case TEXT: if (self.body.text.len > 0) self.body.text.free(allocator);
		case CODE: break;
		case TAG: self.body.tag.free(allocator);
	}
	self.body_case = NONE;
}

<*
 Encode ChatFrame into enc in Protobuf v3 binary format.

 @param [&inout] enc : "Destination PbEncoder"
*>
fn void ChatFrame.encode(&self, PbEncoder* enc)
{
	enc.write_uint32(1, self.seq);
	switch (self.body_case)
	{
		case NONE: break;
		case TEXT:
			enc.write_string(2, self.body.text, emit_default: true);
		case CODE:
			enc.write_uint32(3, self.body.code, emit_default: true);
		case TAG:
			PbEncoder sub;
			sub.init(enc.buf.allocator, 64);
			defer sub.free();
			self.body.tag.encode(&sub);
			enc.write_message(4, sub.bytes());
	}
}

<*
 Serialize ChatFrame into a freshly allocated byte slice.

 @param [&inout] allocator : "Owns the returned byte slice"

 @return "Encoded Protobuf wire bytes; caller frees via alloc::free(allocator, bytes.ptr)"
*>
fn char[] ChatFrame.marshal(&self, Allocator allocator)
{
	PbEncoder enc;
	enc.init(allocator, 64);
	defer enc.free();
	self.encode(&enc);
	char[] view = enc.bytes();
	if (view.len == 0) return {};
	char[] copy = alloc::new_array(allocator, char, view.len);
	mem::copy(copy.ptr, view.ptr, view.len);
	return copy;
}

<*
 Decode ChatFrame from Protobuf v3 wire bytes.

 @param [in] data : "Wire bytes to parse"
 @param [&inout] allocator : "Owns decoded strings, byte slices, and repeated slices"

 @return "Decoded ChatFrame; caller calls free(allocator)"
 @return? pb::TRUNCATED, pb::INVALID_VARINT, pb::INVALID_TAG, pb::INVALID_WIRE_TYPE, pb::DEPTH_LIMIT_EXCEEDED
*>
fn ChatFrame? decode_chat_frame(char[] data, Allocator allocator)
{
	ChatFrame msg;
	defer catch msg.free(allocator);
	PbDecoder dec = pb::decoder_init(data);
	while (!dec.eof())
	{
		PbTag tag = dec.next_tag()!;
		switch (tag.field_number)
		{
			case 1:
				msg.seq = dec.read_uint32()!;
			case 2:
				switch (msg.body_case)
				{
					case NONE: break;
					case TEXT: if (msg.body.text.len > 0) msg.body.text.free(allocator);
					case CODE: break;
					case TAG: msg.body.tag.free(allocator);
				}
				msg.body_case = NONE;
				if (tag.wire_type != LEN) { dec.skip_field(tag.wire_type)!; continue; }
				msg.body.text = dec.read_string()!.copy(allocator);
				msg.body_case = TEXT;
			case 3:
				switch (msg.body_case)
				{
					case NONE: break;
					case TEXT: if (msg.body.text.len > 0) msg.body.text.free(allocator);
					case CODE: break;
					case TAG: msg.body.tag.free(allocator);
				}
				msg.body_case = NONE;
				msg.body.code = dec.read_uint32()!;
				msg.body_case = CODE;
			case 4:
				switch (msg.body_case)
				{
					case NONE: break;
					case TEXT: if (msg.body.text.len > 0) msg.body.text.free(allocator);
					case CODE: break;
					case TAG: msg.body.tag.free(allocator);
				}
				msg.body_case = NONE;
				if (tag.wire_type != LEN) { dec.skip_field(tag.wire_type)!; continue; }
				char[] sub = dec.read_bytes()!;
				msg.body.tag = decode_tag(sub, allocator)!;
				msg.body_case = TAG;
			default:
				dec.skip_field(tag.wire_type)!;
		}
	}
	return msg;
}
