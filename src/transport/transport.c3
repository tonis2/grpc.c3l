<*
 Byte-stream transport interface decoupling HTTP/2 from TCP, TLS, or in-memory test pipes.
*>
module grpc::transport;

<* Transport I/O failure excuses. *>
excuse
{
	EOF,
	WOULD_BLOCK,
	CLOSED,
	IO_ERROR,
	CONNECT_FAILED,
	LISTEN_FAILED,
	TLS_CONFIG_FAILED,
	TLS_HANDSHAKE_FAILED,
	TLS_VERIFY_FAILED,
	TLS_ALPN_MISMATCH,
	TLS_UNSUPPORTED,
	TLS_ERROR,
}

<* Readiness bitmask returned by Transport.poll(). *>
constset PollFlags : char
{
	NONE     = 0,
	READABLE = 1 << 0,
	WRITABLE = 1 << 1,
	HANGUP   = 1 << 2,
}

<*
 Non-blocking full-duplex byte stream implemented by TcpTransport, in-memory pipes,
 and pluggable TLS wrappers.
*>
interface Transport
{
	<* Read up to buf.len bytes; returns WOULD_BLOCK when empty, EOF on clean peer close. *>
	fn sz? read(char[] buf);
	<* Write up to buf.len bytes; returns WOULD_BLOCK when send buffer is full. *>
	fn sz? write(char[] buf);
	<* Wait up to timeout_ms for readability (and writability if want_write is true). *>
	fn PollFlags? poll(bool want_write, long timeout_ms);
	<* Close the underlying transport. Safe to call more than once. *>
	fn void close();
}
