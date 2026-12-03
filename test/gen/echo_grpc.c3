<*
 Generated gRPC service route constants and client helpers from echo.proto.
 Do not edit by hand; regenerate with tools/proto_gen.py.
*>
module echo_gen::rpc;
import grpc, grpc::h2, grpc::pb, echo_gen::pb;

<* Returned by typed unary client helpers when the server responds with a non-OK gRPC status. *>
excuse RPC_STATUS_ERROR;

<* Full gRPC method path for EchoService.Say. *>
const String ECHO_SERVICE_SAY = "/echo.v1.EchoService/Say";
<* Full gRPC method path for EchoService.Chat. *>
const String ECHO_SERVICE_CHAT = "/echo.v1.EchoService/Chat";

<*
 Call unary RPC EchoService.Say.

 @param [&inout] client : "Connected GrpcClient"
 @param [&in] req : "Request message to encode"
 @param [&inout] allocator : "Owns decoded response allocations"
 @param timeout_ms : "RPC deadline in milliseconds"

 @return "Decoded EchoReply; caller calls free(allocator)"
 @return? RPC_STATUS_ERROR, grpc::CONNECTION_CLOSED, grpc::TIMEOUT, grpc::COMPRESSION_UNSUPPORTED, grpc::MESSAGE_TOO_LARGE, pb::TRUNCATED, pb::INVALID_VARINT, pb::INVALID_TAG, pb::INVALID_WIRE_TYPE, pb::DEPTH_LIMIT_EXCEEDED
*>
fn EchoReply? echo_service_say(GrpcClient* client, EchoRequest* req, Allocator allocator, long timeout_ms = 5000)
{
	char[] req_bytes = req.marshal(allocator);
	defer if (req_bytes.len > 0) alloc::free(allocator, req_bytes.ptr);
	UnaryResponse resp = client.unary(ECHO_SERVICE_SAY, req_bytes, allocator, timeout_ms)!;
	defer resp.free(allocator);
	if (resp.status != StatusCode.OK) return RPC_STATUS_ERROR~;
	return echo_gen::pb::decode_echo_reply(resp.payload, allocator);
}

<*
 Open bidirectional stream EchoService.Chat.

 @param [&inout] client : "Connected GrpcClient"

 @return "HTTP/2 StreamId for send_message/recv_message"
 @return? grpc::CONNECTION_CLOSED
*>
fn StreamId? open_echo_service_chat(GrpcClient* client)
{
	return client.open_bidi(ECHO_SERVICE_CHAT);
}
