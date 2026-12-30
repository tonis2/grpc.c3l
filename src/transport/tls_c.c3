<*
 Raw C FFI declarations for native/grpc_tls_shim.c (statically linked Mbed TLS 3.6.x).
 Compiled and linked only when the `GRPC_TLS` feature flag (`-D GRPC_TLS`) is enabled.
*>
module grpc::transport::tls_c @feat(GRPC_TLS) @link(true, "grpc_tls");

<* Opaque native TLS configuration object owned by TlsConfig. *>
struct TlsConfigOpaque { char _opaque; }
alias TlsConfigHandle = TlsConfigOpaque*;

<* Opaque native TLS session object owned by TlsTransport. *>
struct TlsSessionOpaque { char _opaque; }
alias TlsSessionHandle = TlsSessionOpaque*;

<* Status and error codes returned by native grpc_tls_* functions. *>
constset TlsCode : inline CInt
{
	OK         = 0,
	WANT_READ  = -1,
	WANT_WRITE = -2,
	EOF        = -3,
	ERR_VERIFY = -4,
	ERR_ALPN   = -5,
	ERR_CONFIG = -6,
	ERR_CRYPTO = -7,
	ERR_IO     = -8,
	ERR_ALLOC  = -9,
}

<* Non-blocking byte-stream write callback supplied to the native TLS shim. *>
alias BioSendFn = fn CInt(void* ctx, char* buf, usz len);

<* Non-blocking byte-stream read callback supplied to the native TLS shim. *>
alias BioRecvFn = fn CInt(void* ctx, char* buf, usz len);

extern fn TlsConfigHandle client_config_new(
	char* ca_pem,
	usz ca_pem_len,
	CInt use_system_roots,
	CInt insecure_skip_verify,
	ZString alpn,
	char* err_buf,
	usz err_buf_len) @cname("grpc_tls_client_config_new");

extern fn TlsConfigHandle server_config_new(
	char* cert_pem,
	usz cert_pem_len,
	char* key_pem,
	usz key_pem_len,
	ZString alpn,
	char* err_buf,
	usz err_buf_len) @cname("grpc_tls_server_config_new");

extern fn void config_free(TlsConfigHandle cfg) @cname("grpc_tls_config_free");

extern fn TlsSessionHandle session_new(
	TlsConfigHandle cfg,
	ZString server_name,
	BioSendFn send_cb,
	BioRecvFn recv_cb,
	void* bio_ctx,
	char* err_buf,
	usz err_buf_len) @cname("grpc_tls_session_new");

extern fn void session_free(TlsSessionHandle s) @cname("grpc_tls_session_free");

extern fn CInt handshake(TlsSessionHandle s, char* err_buf, usz err_buf_len) @cname("grpc_tls_handshake");
extern fn CInt read(TlsSessionHandle s, char* buf, usz len, char* err_buf, usz err_buf_len) @cname("grpc_tls_read");
extern fn CInt write(TlsSessionHandle s, char* buf, usz len, char* err_buf, usz err_buf_len) @cname("grpc_tls_write");
extern fn usz bytes_avail(TlsSessionHandle s) @cname("grpc_tls_bytes_avail");
extern fn ZString get_alpn(TlsSessionHandle s) @cname("grpc_tls_get_alpn");
extern fn ZString get_version(TlsSessionHandle s) @cname("grpc_tls_get_version");
extern fn CInt peer_cert_sha256(TlsSessionHandle s, char* out) @cname("grpc_tls_peer_cert_sha256");
extern fn CInt cert_pem_sha256(char* cert_pem, usz cert_pem_len, char* out) @cname("grpc_tls_cert_pem_sha256");
extern fn void close_notify(TlsSessionHandle s) @cname("grpc_tls_close_notify");
