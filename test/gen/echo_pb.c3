<*
 Generated Protobuf v3 types and codecs from echo.proto.
 Do not edit by hand; regenerate with tools/proto_gen.c3.
*>
module echo_gen::pb;
import grpc::pb;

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
	String key @PbField(1);
	String value @PbField(2);
}

<* Protobuf message EchoRequest. *>
struct EchoRequest
{
	String text @PbField(1);
	Kind kind @PbField(2);
	float[] weights @PbField(3);
	bool has_meta;
	Tag meta @PbField(4);
}

<* Protobuf message EchoReply. *>
struct EchoReply
{
	bool ok @PbField(1);
	String text @PbField(2);
	ulong[] ids @PbField(3);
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
	uint seq @PbField(1);
	ChatFrameBodyCase body_case;
	union body @PbOneof
	{
		String text @PbField(2);
		uint code @PbField(3);
		Tag tag @PbField(4);
	}
}

<*
 Release all strings, byte slices, and repeated slices owned by Tag.

 @param [&inout] allocator : "Allocator passed to decode()"
*>
fn void Tag.free(&self, Allocator allocator) => pb::free_msg(allocator, self);

<*
 Encode Tag into enc in Protobuf v3 binary format.

 @param [&inout] enc : "Destination PbEncoder"
*>
fn void Tag.encode(&self, PbEncoder* enc) => pb::encode(enc, self);

<*
 Serialize Tag into a freshly allocated byte slice.

 @param [&inout] allocator : "Owns the returned byte slice"

 @return "Encoded Protobuf wire bytes; caller frees via alloc::free(allocator, bytes.ptr)"
*>
fn char[] Tag.marshal(&self, Allocator allocator) => pb::marshal(allocator, self);

<*
 Decode Tag from Protobuf v3 wire bytes.

 @param [in] data : "Wire bytes to parse"
 @param [&inout] allocator : "Owns decoded strings, byte slices, and repeated slices"

 @return "Decoded Tag; caller calls free(allocator)"
 @return? pb::TRUNCATED, pb::INVALID_VARINT, pb::INVALID_TAG, pb::INVALID_WIRE_TYPE, pb::DEPTH_LIMIT_EXCEEDED
*>
fn Tag? decode_tag(char[] data, Allocator allocator) => pb::decode{Tag}(data, allocator);

<*
 Release all strings, byte slices, and repeated slices owned by EchoRequest.

 @param [&inout] allocator : "Allocator passed to decode()"
*>
fn void EchoRequest.free(&self, Allocator allocator) => pb::free_msg(allocator, self);

<*
 Encode EchoRequest into enc in Protobuf v3 binary format.

 @param [&inout] enc : "Destination PbEncoder"
*>
fn void EchoRequest.encode(&self, PbEncoder* enc) => pb::encode(enc, self);

<*
 Serialize EchoRequest into a freshly allocated byte slice.

 @param [&inout] allocator : "Owns the returned byte slice"

 @return "Encoded Protobuf wire bytes; caller frees via alloc::free(allocator, bytes.ptr)"
*>
fn char[] EchoRequest.marshal(&self, Allocator allocator) => pb::marshal(allocator, self);

<*
 Decode EchoRequest from Protobuf v3 wire bytes.

 @param [in] data : "Wire bytes to parse"
 @param [&inout] allocator : "Owns decoded strings, byte slices, and repeated slices"

 @return "Decoded EchoRequest; caller calls free(allocator)"
 @return? pb::TRUNCATED, pb::INVALID_VARINT, pb::INVALID_TAG, pb::INVALID_WIRE_TYPE, pb::DEPTH_LIMIT_EXCEEDED
*>
fn EchoRequest? decode_echo_request(char[] data, Allocator allocator) => pb::decode{EchoRequest}(data, allocator);

<*
 Release all strings, byte slices, and repeated slices owned by EchoReply.

 @param [&inout] allocator : "Allocator passed to decode()"
*>
fn void EchoReply.free(&self, Allocator allocator) => pb::free_msg(allocator, self);

<*
 Encode EchoReply into enc in Protobuf v3 binary format.

 @param [&inout] enc : "Destination PbEncoder"
*>
fn void EchoReply.encode(&self, PbEncoder* enc) => pb::encode(enc, self);

<*
 Serialize EchoReply into a freshly allocated byte slice.

 @param [&inout] allocator : "Owns the returned byte slice"

 @return "Encoded Protobuf wire bytes; caller frees via alloc::free(allocator, bytes.ptr)"
*>
fn char[] EchoReply.marshal(&self, Allocator allocator) => pb::marshal(allocator, self);

<*
 Decode EchoReply from Protobuf v3 wire bytes.

 @param [in] data : "Wire bytes to parse"
 @param [&inout] allocator : "Owns decoded strings, byte slices, and repeated slices"

 @return "Decoded EchoReply; caller calls free(allocator)"
 @return? pb::TRUNCATED, pb::INVALID_VARINT, pb::INVALID_TAG, pb::INVALID_WIRE_TYPE, pb::DEPTH_LIMIT_EXCEEDED
*>
fn EchoReply? decode_echo_reply(char[] data, Allocator allocator) => pb::decode{EchoReply}(data, allocator);

<*
 Release all strings, byte slices, and repeated slices owned by ChatFrame.

 @param [&inout] allocator : "Allocator passed to decode()"
*>
fn void ChatFrame.free(&self, Allocator allocator) => pb::free_msg(allocator, self);

<*
 Encode ChatFrame into enc in Protobuf v3 binary format.

 @param [&inout] enc : "Destination PbEncoder"
*>
fn void ChatFrame.encode(&self, PbEncoder* enc) => pb::encode(enc, self);

<*
 Serialize ChatFrame into a freshly allocated byte slice.

 @param [&inout] allocator : "Owns the returned byte slice"

 @return "Encoded Protobuf wire bytes; caller frees via alloc::free(allocator, bytes.ptr)"
*>
fn char[] ChatFrame.marshal(&self, Allocator allocator) => pb::marshal(allocator, self);

<*
 Decode ChatFrame from Protobuf v3 wire bytes.

 @param [in] data : "Wire bytes to parse"
 @param [&inout] allocator : "Owns decoded strings, byte slices, and repeated slices"

 @return "Decoded ChatFrame; caller calls free(allocator)"
 @return? pb::TRUNCATED, pb::INVALID_VARINT, pb::INVALID_TAG, pb::INVALID_WIRE_TYPE, pb::DEPTH_LIMIT_EXCEEDED
*>
fn ChatFrame? decode_chat_frame(char[] data, Allocator allocator) => pb::decode{ChatFrame}(data, allocator);
