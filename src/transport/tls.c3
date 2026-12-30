<*
 TLS 1.3 / 1.2 transport backed by statically linked Mbed TLS 3.6.x.

 Wraps any non-blocking `Transport` (typically `TcpTransport` or an in-memory pipe)
 via custom BIO callbacks and supports ALPN "h2" negotiation, SNI / hostname checks,
 system or custom PEM root CAs, and non-blocking client and server handshakes.
*>
module grpc::transport;

<* Enables static Mbed TLS 3.6.x transport (`-D GRPC_TLS`). *>
$featdef GRPC_TLS;

<* True when built with `-D GRPC_TLS` (statically linked Mbed TLS 3.6.x enabled). *>
const bool TLS_ENABLED = $feat(GRPC_TLS);

<* Default ALPN protocol required by gRPC over HTTP/2. *>
const String DEFAULT_TLS_ALPN = "h2";

<* Maximum length of an expected ALPN token stored inline on TlsTransport. *>
const sz MAX_ALPN_LEN = 32;

<* Size of fixed inline error detail buffer on TlsConfig and TlsTransport. *>
const sz TLS_ERR_BUF_SIZE = 256;

<* Client TLS options. Zero-initialized value verifies server certificates with OS root CAs and ALPN "h2". *>
struct TlsClientOptions
{
	<* Optional PEM root/CA certificates; overrides system roots when non-empty. *>
	String ca_pem;
	<* Optional SNI and certificate hostname override; defaults to the TCP host when empty. *>
	String server_name;
	<* Optional ALPN protocol to offer; defaults to "h2" when empty. *>
	String alpn;
	<* Opt-in insecure mode for local development only; skips peer certificate verification. *>
	bool insecure_skip_verify;
	<* When true, do not fall back to OS root CA stores if ca_pem is empty. *>
	bool no_system_roots;
}

<* Server TLS options specifying the server certificate chain and private key in PEM format. *>
struct TlsServerOptions
{
	<* PEM-encoded server certificate (or full chain). *>
	String cert_pem;
	<* PEM-encoded private key matching cert_pem. *>
	String key_pem;
	<* Optional ALPN protocol to negotiate; defaults to "h2" when empty. *>
	String alpn;
}

module grpc::transport @feat(GRPC_TLS);

import grpc::transport::tls_c;
import std::time;
import std::time::clock;

<* Reusable native Mbed TLS configuration (CA chain / server cert / RNG). Must outlive bound TlsTransports. *>
struct TlsConfig
{
	tls_c::TlsConfigHandle handle;
	char[TLS_ERR_BUF_SIZE] err_buf;
}

<* Compute NUL-terminated string length bounded by buf.len. *>
fn sz cstr_len_bounded(char[] buf) @local
{
	foreach (i, c : buf)
	{
		if (c == 0) return i;
	}
	return buf.len;
}

<* Copy an error string into a fixed NUL-terminated buffer. *>
fn void copy_err_msg(char[] dst, String msg) @local
{
	if (dst.len == 0) return;
	sz n = msg.len < dst.len - 1 ? msg.len : dst.len - 1;
	if (n > 0) mem::copy(dst.ptr, msg.ptr, n);
	dst[n] = 0;
}

<*
 Initialize a client TLS configuration. Call free() after all sessions using it are freed.

 @param opts : "Client TLS verification, SNI/ALPN, and root CA options"

 @return? TLS_CONFIG_FAILED
*>
fn void? TlsConfig.init_client(&self, TlsClientOptions opts = {})
{
	*self = {};
	String alpn = opts.alpn.len > 0 ? opts.alpn : DEFAULT_TLS_ALPN;
	@pool()
	{
		ZString alpn_z = alpn.zstr_tcopy();
		tls_c::TlsConfigHandle h = tls_c::client_config_new(
			opts.ca_pem.len > 0 ? opts.ca_pem.ptr : null,
			(usz)opts.ca_pem.len,
			opts.no_system_roots ? 0 : 1,
			opts.insecure_skip_verify ? 1 : 0,
			alpn_z,
			&self.err_buf[0],
			(usz)self.err_buf.len);
		if (h == null) return TLS_CONFIG_FAILED~;
		self.handle = h;
	};
}

<*
 Initialize a server TLS configuration from PEM certificate and private key bytes.

 @param opts : "Server certificate, private key, and ALPN options"
 @require opts.cert_pem.len > 0 : "Server certificate PEM must not be empty"
 @require opts.key_pem.len > 0 : "Server private key PEM must not be empty"

 @return? TLS_CONFIG_FAILED
*>
fn void? TlsConfig.init_server(&self, TlsServerOptions opts)
{
	*self = {};
	String alpn = opts.alpn.len > 0 ? opts.alpn : DEFAULT_TLS_ALPN;
	@pool()
	{
		ZString alpn_z = alpn.zstr_tcopy();
		tls_c::TlsConfigHandle h = tls_c::server_config_new(
			opts.cert_pem.ptr,
			(usz)opts.cert_pem.len,
			opts.key_pem.ptr,
			(usz)opts.key_pem.len,
			alpn_z,
			&self.err_buf[0],
			(usz)self.err_buf.len);
		if (h == null) return TLS_CONFIG_FAILED~;
		self.handle = h;
	};
}

<* Release native Mbed TLS configuration resources. Safe to call more than once. *>
fn void TlsConfig.free(&self)
{
	if (self.handle != null)
	{
		tls_c::config_free(self.handle);
		self.handle = null;
	}
}

<* Return the last human-readable configuration error message. Borrowed from self. *>
fn String TlsConfig.last_error(&self)
{
	sz n = cstr_len_bounded(&self.err_buf);
	return n > 0 ? (String)self.err_buf[:n] : "";
}

<*
 Non-blocking TLS byte stream wrapping an underlying `Transport`.

 Because Mbed TLS stores `&self.inner` as its BIO context pointer, a `TlsTransport`
 must remain at a fixed memory address from `init()` until `free()`.
*>
struct TlsTransport (Transport)
{
	<* Underlying byte stream (e.g. TcpTransport); must outlive this TlsTransport. *>
	Transport inner;
	tls_c::TlsSessionHandle sess;
	char[MAX_ALPN_LEN] expected_alpn_buf;
	sz expected_alpn_len;
	bool handshake_done;
	bool want_write;
	bool closed;
	char[TLS_ERR_BUF_SIZE] err_buf;
}

<* Native BIO write bridge forwarding encrypted TLS bytes into TlsTransport.inner. *>
fn CInt tls_bio_send(void* ctx, char* buf, usz len) @local
{
	Transport* inner = (Transport*)ctx;
	if (len == 0) return 0;
	sz chunk = len > (usz)int::max ? (sz)int::max : (sz)len;
	sz? n = inner.write(buf[:chunk]);
	if (catch err = n)
	{
		if (err == WOULD_BLOCK) return tls_c::TlsCode.WANT_WRITE;
		if (err == EOF || err == CLOSED) return tls_c::TlsCode.EOF;
		return tls_c::TlsCode.ERR_IO;
	}
	return (CInt)n;
}

<* Native BIO read bridge pulling encrypted TLS bytes from TlsTransport.inner. *>
fn CInt tls_bio_recv(void* ctx, char* buf, usz len) @local
{
	Transport* inner = (Transport*)ctx;
	if (len == 0) return 0;
	sz chunk = len > (usz)int::max ? (sz)int::max : (sz)len;
	sz? n = inner.read(buf[:chunk]);
	if (catch err = n)
	{
		if (err == WOULD_BLOCK) return tls_c::TlsCode.WANT_READ;
		if (err == EOF || err == CLOSED) return tls_c::TlsCode.EOF;
		return tls_c::TlsCode.ERR_IO;
	}
	return (CInt)n;
}

<*
 Initialize a TLS transport over an already-connected underlying Transport.
 `self` and `cfg` must remain at fixed addresses until `free()` is called.

 @param [&in] cfg : "Initialized client or server TlsConfig; must outlive this TlsTransport"
 @param inner : "Connected underlying non-blocking Transport; must outlive this TlsTransport"
 @param [in] server_name : "SNI / certificate hostname for clients; empty for servers"
 @param [in] expected_alpn : "If non-empty, reject peers that negotiate a conflicting ALPN protocol"
 @require cfg.handle != null : "TlsConfig must be initialized"
 @require expected_alpn.len <= MAX_ALPN_LEN : "ALPN protocol too long"

 @return? TLS_CONFIG_FAILED
*>
fn void? TlsTransport.init(&self, TlsConfig* cfg, Transport inner, String server_name = "", String expected_alpn = "")
{
	*self = {};
	self.inner = inner;
	if (expected_alpn.len > 0)
	{
		mem::copy(&self.expected_alpn_buf[0], expected_alpn.ptr, expected_alpn.len);
		self.expected_alpn_len = expected_alpn.len;
	}

	@pool()
	{
		ZString sni_z = server_name.len > 0 ? server_name.zstr_tcopy() : (ZString)null;
		tls_c::TlsSessionHandle s = tls_c::session_new(
			cfg.handle,
			sni_z,
			&tls_bio_send,
			&tls_bio_recv,
			&self.inner,
			&self.err_buf[0],
			(usz)self.err_buf.len);
		if (s == null) return TLS_CONFIG_FAILED~;
		self.sess = s;
	};
}

<* Return the last human-readable TLS error message. Borrowed from self. *>
fn String TlsTransport.last_error(&self)
{
	sz n = cstr_len_bounded(&self.err_buf);
	return n > 0 ? (String)self.err_buf[:n] : "";
}

<* Return true when decrypted application bytes are already buffered inside Mbed TLS. *>
fn bool TlsTransport.has_pending_read(&self) @inline
{
	return !self.closed && self.sess != null && tls_c::bytes_avail(self.sess) > 0;
}

<* Return true when TLS handshake or record flushing requires socket writability. *>
fn bool TlsTransport.wants_write(&self) @inline => !self.closed && self.want_write;

<* Return the negotiated ALPN protocol string (empty if none). Borrowed until free(). *>
fn String TlsTransport.alpn(&self)
{
	if (self.sess == null) return "";
	ZString p = tls_c::get_alpn(self.sess);
	return p != null ? p.str_view() : "";
}

<* Return the negotiated TLS protocol version (e.g. "TLSv1.3"). Borrowed until free(). *>
fn String TlsTransport.version(&self)
{
	if (self.sess == null) return "";
	ZString p = tls_c::get_version(self.sess);
	return p != null ? p.str_view() : "";
}

<*
 Return the SHA-256 digest of the peer's leaf DER certificate.

 @return "32-byte SHA-256 certificate fingerprint"
 @return? TLS_ERROR
*>
fn char[32]? TlsTransport.peer_cert_sha256(&self)
{
	if (!self.handshake_done || self.sess == null) return TLS_ERROR~;
	char[32] out;
	if (tls_c::peer_cert_sha256(self.sess, &out[0]) != tls_c::TlsCode.OK)
	{
		return TLS_ERROR~;
	}
	return out;
}

<*
 Compute the SHA-256 digest of the leaf certificate in a PEM buffer.

 @param [in] cert_pem : "PEM-encoded certificate (or chain; first certificate is hashed)"
 @require cert_pem.len > 0 : "Certificate PEM must not be empty"

 @return "32-byte SHA-256 certificate fingerprint"
 @return? TLS_CONFIG_FAILED
*>
fn char[32]? cert_pem_sha256(String cert_pem)
{
	char[32] out;
	if (tls_c::cert_pem_sha256(cert_pem.ptr, (usz)cert_pem.len, &out[0]) != tls_c::TlsCode.OK)
	{
		return TLS_CONFIG_FAILED~;
	}
	return out;
}

<*
 Advance the non-blocking TLS handshake one step.

 @return? WOULD_BLOCK, EOF, TLS_VERIFY_FAILED, TLS_ALPN_MISMATCH, TLS_HANDSHAKE_FAILED, CLOSED
*>
fn void? TlsTransport.step_handshake(&self)
{
	if (self.closed || self.sess == null) return CLOSED~;
	if (self.handshake_done) return;

	CInt r = tls_c::handshake(self.sess, &self.err_buf[0], (usz)self.err_buf.len);
	switch (r)
	{
		case tls_c::TlsCode.OK:
			self.want_write = false;
			self.handshake_done = true;
			if (self.expected_alpn_len > 0)
			{
				String expected = (String)self.expected_alpn_buf[:self.expected_alpn_len];
				String got = self.alpn();
				if (got.len > 0 && got != expected)
				{
					@pool()
					{
						copy_err_msg(&self.err_buf, string::tformat("ALPN mismatch: expected \"%s\", got \"%s\"", expected, got));
					};
					return TLS_ALPN_MISMATCH~;
				}
			}
			return;
		case tls_c::TlsCode.WANT_READ:
			self.want_write = false;
			return WOULD_BLOCK~;
		case tls_c::TlsCode.WANT_WRITE:
			self.want_write = true;
			return WOULD_BLOCK~;
		case tls_c::TlsCode.EOF:
			self.want_write = false;
			return EOF~;
		case tls_c::TlsCode.ERR_VERIFY:
			self.want_write = false;
			return TLS_VERIFY_FAILED~;
		default:
			self.want_write = false;
			return TLS_HANDSHAKE_FAILED~;
	}
}

<*
 Drive the TLS handshake to completion within timeout_ms by polling the underlying transport.

 @param timeout_ms : "Maximum total handshake duration in milliseconds"
 @require timeout_ms > 0 : "Timeout must be positive"

 @return? EOF, TLS_VERIFY_FAILED, TLS_ALPN_MISMATCH, TLS_HANDSHAKE_FAILED, CLOSED
*>
fn void? TlsTransport.handshake(&self, long timeout_ms = 5000)
{
	Clock start = clock::now();
	while (!self.handshake_done)
	{
		if (catch err = self.step_handshake())
		{
			if (err != WOULD_BLOCK) return err~;
		}
		else
		{
			return;
		}

		long elapsed = start.to_now().to_ms();
		long remain = timeout_ms - elapsed;
		if (remain <= 0)
		{
			copy_err_msg(&self.err_buf, "TLS handshake timed out");
			return TLS_HANDSHAKE_FAILED~;
		}
		long wait = remain > 50 ? 50 : remain;
		PollFlags flags = self.inner.poll(self.want_write, wait) ?? PollFlags.NONE;
		if (flags & PollFlags.HANGUP)
		{
			// Attempt one more step so Mbed TLS reports any TLS alert sent right before FIN.
			if (catch err = self.step_handshake())
			{
				if (err == WOULD_BLOCK)
				{
					copy_err_msg(&self.err_buf, "peer closed connection during TLS handshake");
					return EOF~;
				}
				return err~;
			}
			return;
		}
	}
}

<* Read decrypted bytes from the TLS stream, advancing handshake first if still in progress. *>
fn sz? TlsTransport.read(&self, char[] buf) @dynamic
{
	if (self.closed || self.sess == null) return CLOSED~;
	if (!self.handshake_done)
	{
		self.step_handshake()!;
	}
	if (buf.len == 0) return 0;

	sz chunk = buf.len > (sz)int::max ? (sz)int::max : buf.len;
	CInt r = tls_c::read(self.sess, buf.ptr, (usz)chunk, &self.err_buf[0], (usz)self.err_buf.len);
	if (r > 0)
	{
		self.want_write = false;
		return (sz)r;
	}
	switch (r)
	{
		case tls_c::TlsCode.WANT_READ:
			self.want_write = false;
			return WOULD_BLOCK~;
		case tls_c::TlsCode.WANT_WRITE:
			self.want_write = true;
			return WOULD_BLOCK~;
		case tls_c::TlsCode.EOF:
			return EOF~;
		default:
			return TLS_ERROR~;
	}
}

<* Encrypt and write bytes to the TLS stream, advancing handshake first if still in progress. *>
fn sz? TlsTransport.write(&self, char[] buf) @dynamic
{
	if (self.closed || self.sess == null) return CLOSED~;
	if (!self.handshake_done)
	{
		self.step_handshake()!;
	}
	if (buf.len == 0) return 0;

	sz chunk = buf.len > (sz)int::max ? (sz)int::max : buf.len;
	CInt r = tls_c::write(self.sess, buf.ptr, (usz)chunk, &self.err_buf[0], (usz)self.err_buf.len);
	if (r > 0)
	{
		self.want_write = false;
		return (sz)r;
	}
	switch (r)
	{
		case tls_c::TlsCode.WANT_WRITE:
			self.want_write = true;
			return WOULD_BLOCK~;
		case tls_c::TlsCode.WANT_READ:
			self.want_write = false;
			return WOULD_BLOCK~;
		case tls_c::TlsCode.EOF:
			return EOF~;
		default:
			return TLS_ERROR~;
	}
}

<* Wait for transport readiness, returning immediately when Mbed TLS already holds buffered plaintext. *>
fn PollFlags? TlsTransport.poll(&self, bool want_write, long timeout_ms) @dynamic
{
	if (self.closed || self.sess == null) return CLOSED~;
	if (self.has_pending_read()) return PollFlags.READABLE;
	return self.inner.poll(want_write || self.want_write, timeout_ms);
}

<* Send a best-effort TLS close_notify alert and close the underlying transport. *>
fn void TlsTransport.close(&self) @dynamic
{
	if (self.closed) return;
	self.closed = true;
	if (self.sess != null && self.handshake_done)
	{
		tls_c::close_notify(self.sess);
	}
	if (self.inner != null)
	{
		self.inner.close();
	}
}

<* Close the TLS stream and release native Mbed TLS session resources. Safe to call more than once. *>
fn void TlsTransport.free(&self)
{
	self.close();
	if (self.sess != null)
	{
		tls_c::session_free(self.sess);
		self.sess = null;
	}
}
