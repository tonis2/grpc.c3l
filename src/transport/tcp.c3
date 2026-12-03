<*
 Non-blocking TCP client transport and listener over std::net::tcp (h2c cleartext).
*>
module grpc::transport;
import std::net, std::net::tcp, std::net::os, std::io, std::time, std::core::env, libc;

<* Standard IPPROTO_TCP level and TCP_NODELAY option value (portable across POSIX and Win32). *>
const CInt IPPROTO_TCP_OPT @local = 6;
const CInt TCP_NODELAY_OPT @local = 1;

<* Non-blocking TCP socket implementing Transport. Call close() when done. *>
struct TcpTransport (Transport)
{
	<* Underlying platform TCP socket. *>
	TcpSocket sock;
	<* True while sock is valid and not yet closed. *>
	bool open;
}

<* Non-blocking TCP listening socket for accepting client connections. *>
struct TcpListener
{
	<* Underlying listening socket. *>
	TcpServerSocket sock;
	<* True while sock is valid and not yet closed. *>
	bool open;
}

<* Configure low-latency non-blocking socket options on an active TCP socket. *>
fn void? configure_tcp_socket(NativeSocket fd) @local
{
	CInt one = 1;
	(void)os::setsockopt(fd, IPPROTO_TCP_OPT, TCP_NODELAY_OPT, &one, CInt::size);
	$if env::DARWIN || env::FREEBSD || env::NETBSD:
		(void)os::setsockopt(fd, os::SOL_SOCKET, os::SO_NOSIGPIPE, &one, CInt::size);
	$endif
	fd.set_non_blocking(true) ?? IO_ERROR~!;
}

<*
 Open a TCP connection to host:port and configure it for non-blocking HTTP/2 I/O.

 @param [in] host : "Hostname or IP literal"
 @param port : "TCP port number (1..65535)"
 @param timeout_ms : "Connect timeout in milliseconds (0 uses OS default)"
 @require host.len > 0 : "Host must not be empty"
 @require port > 0 && port <= 65535 : "Port out of range"

 @return "Connected non-blocking TcpTransport; caller closes"
 @return? CONNECT_FAILED, IO_ERROR
*>
fn TcpTransport? tcp_connect(String host, int port, long timeout_ms = 5000)
{
	Duration timeout = timeout_ms > 0 ? time::ms(timeout_ms) : time::DURATION_ZERO;
	TcpSocket sock = tcp::connect(host, port, timeout) ?? CONNECT_FAILED~!;
	defer catch (void)sock.close();
	configure_tcp_socket(sock.sock)!;
	return (TcpTransport){ .sock = sock, .open = true };
}

<*
 Wrap an already-connected TcpSocket as a non-blocking TcpTransport.

 @param sock : "Connected socket whose ownership transfers to TcpTransport"

 @return "Configured TcpTransport"
 @return? IO_ERROR
*>
fn TcpTransport? tcp_from_socket(TcpSocket sock)
{
	defer catch (void)sock.close();
	configure_tcp_socket(sock.sock)!;
	return (TcpTransport){ .sock = sock, .open = true };
}

<*
 Read available bytes without blocking.

 @param [out] buf : "Destination buffer"

 @return "Number of bytes read (> 0)"
 @return? CLOSED, WOULD_BLOCK, EOF, IO_ERROR
*>
fn sz? TcpTransport.read(&self, char[] buf) @dynamic
{
	if (!self.open) return CLOSED~;
	if (buf.len == 0) return 0;

	sz? n = self.sock.read(buf);
	if (catch err = n)
	{
		if (err == io::WOULD_BLOCK || err == io::INTERRUPTED) return WOULD_BLOCK~;
		return IO_ERROR~;
	}
	if (n == 0) return EOF~;
	return n;
}

<*
 Write bytes without blocking, avoiding SIGPIPE on disconnected peers.

 @param [in] buf : "Source bytes to transmit"

 @return "Number of bytes written"
 @return? CLOSED, WOULD_BLOCK, IO_ERROR
*>
fn sz? TcpTransport.write(&self, char[] buf) @dynamic
{
	if (!self.open) return CLOSED~;
	if (buf.len == 0) return 0;

	$if env::LINUX || env::ANDROID:
		// MSG_NOSIGNAL (0x4000) prevents SIGPIPE when the peer resets the connection.
		sz sent = libc::send(self.sock.sock, buf.ptr, (usz)buf.len, 0x4000);
		if (sent < 0)
		{
			fault err = os::socket_error();
			if (err == io::WOULD_BLOCK || err == io::INTERRUPTED) return WOULD_BLOCK~;
			return IO_ERROR~;
		}
		return sent;
	$else
		sz? sent = self.sock.write(buf);
		if (catch err = sent)
		{
			if (err == io::WOULD_BLOCK || err == io::INTERRUPTED) return WOULD_BLOCK~;
			return IO_ERROR~;
		}
		return sent;
	$endif
}

<*
 Poll the socket for read/write readiness up to timeout_ms.

 @param want_write : "Also wake when socket becomes writable"
 @param timeout_ms : "Wait duration in milliseconds (0 polls immediately)"

 @return "Bitmask of ready events"
 @return? CLOSED, IO_ERROR
*>
fn PollFlags? TcpTransport.poll(&self, bool want_write, long timeout_ms) @dynamic
{
	if (!self.open) return CLOSED~;

	PollSubscribe ev = PollSubscribe.ANY_READ;
	if (want_write) ev |= PollSubscribe.ANY_WRITE;

	Poll[1] p = { { .socket = self.sock.sock, .events = ev } };
	ulong? ready = net::poll_ms(&p, timeout_ms);
	if (catch err = ready)
	{
		if (err == io::INTERRUPTED) return NONE;
		return IO_ERROR~;
	}
	if (ready == 0) return NONE;

	PollFlags out = NONE;
	if (p[0].revents & PollEvent.READ) out |= READABLE;
	if (p[0].revents & PollEvent.WRITE) out |= WRITABLE;
	if ((p[0].revents & PollEvent.DISCONNECT) || (p[0].revents & PollEvent.ERROR) || (p[0].revents & PollEvent.INVALID))
	{
		out |= HANGUP;
	}
	return out;
}

<* Close the TCP socket if still open. *>
fn void TcpTransport.close(&self) @dynamic
{
	if (!self.open) return;
	(void)self.sock.close();
	self.open = false;
}

<* Return the underlying platform socket handle for multi-socket polling. *>
fn NativeSocket TcpTransport.native_fd(&self) @inline => self.sock.sock;

<*
 Bind and listen for incoming TCP connections on host:port (port 0 picks an ephemeral port).

 @param [in] host : "Bind address (e.g. \"127.0.0.1\" or \"0.0.0.0\")"
 @param port : "TCP port (0..65535)"
 @param backlog : "OS accept queue length"
 @require host.len > 0 : "Host must not be empty"
 @require port >= 0 && port <= 65535 : "Port out of range"
 @require backlog > 0 : "Backlog must be positive"

 @return "Non-blocking TcpListener; caller closes"
 @return? LISTEN_FAILED, IO_ERROR
*>
fn TcpListener? tcp_listen(String host, int port, int backlog = 64)
{
	TcpServerSocket sock = tcp::listen(host, port, backlog, SocketOption.REUSEADDR) ?? LISTEN_FAILED~!;
	defer catch (void)sock.close();
	sock.sock.set_non_blocking(true) ?? IO_ERROR~!;
	return (TcpListener){ .sock = sock, .open = true };
}

<*
 Accept one pending client connection without blocking.

 @return "Connected non-blocking TcpTransport"
 @return? CLOSED, WOULD_BLOCK, IO_ERROR
*>
fn TcpTransport? TcpListener.accept(&self)
{
	if (!self.open) return CLOSED~;
	TcpSocket? client = tcp::accept(&self.sock);
	if (catch err = client)
	{
		fault sys = os::socket_error();
		if (sys == io::WOULD_BLOCK || sys == io::INTERRUPTED) return WOULD_BLOCK~;
		return IO_ERROR~;
	}
	return tcp_from_socket(client);
}

<*
 Query the actual bound port (useful when binding to port 0).

 @return "Bound local TCP port"
 @return? CLOSED, IO_ERROR
*>
fn ushort? TcpListener.local_port(&self)
{
	if (!self.open) return CLOSED~;
	return self.sock.local_port() ?? IO_ERROR~!;
}

<* Return the underlying platform listening socket handle for multi-socket polling. *>
fn NativeSocket TcpListener.native_fd(&self) @inline => self.sock.sock;

<* Close the listening socket if still open. *>
fn void TcpListener.close(&self)
{
	if (!self.open) return;
	(void)self.sock.close();
	self.open = false;
}
