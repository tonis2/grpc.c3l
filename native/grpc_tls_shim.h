#ifndef GRPC_TLS_SHIM_H
#define GRPC_TLS_SHIM_H

#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

/* Opaque handles — keeps C3 free of platform-dependent Mbed TLS struct layouts. */
typedef struct GrpcTlsConfig GrpcTlsConfig;
typedef struct GrpcTlsSession GrpcTlsSession;

/* Status / error codes shared across C3 FFI. Positive return values carry byte counts. */
#define GRPC_TLS_OK          0
#define GRPC_TLS_WANT_READ  -1
#define GRPC_TLS_WANT_WRITE -2
#define GRPC_TLS_EOF        -3
#define GRPC_TLS_ERR_VERIFY -4
#define GRPC_TLS_ERR_ALPN   -5
#define GRPC_TLS_ERR_CONFIG -6
#define GRPC_TLS_ERR_CRYPTO -7
#define GRPC_TLS_ERR_IO     -8
#define GRPC_TLS_ERR_ALLOC  -9

/* Non-blocking byte-stream BIO callbacks supplied by C3 Transport. */
typedef int (*grpc_tls_send_fn)(void *ctx, const unsigned char *buf, size_t len);
typedef int (*grpc_tls_recv_fn)(void *ctx, unsigned char *buf, size_t len);

/* Create a reusable client TLS configuration (TLS 1.3 preferred, TLS 1.2 fallback). */
GrpcTlsConfig *grpc_tls_client_config_new(
	const unsigned char *ca_pem,
	size_t ca_pem_len,
	int use_system_roots,
	int insecure_skip_verify,
	const char *alpn,
	char *err_buf,
	size_t err_buf_len);

/* Create a reusable server TLS configuration from PEM certificate chain and private key. */
GrpcTlsConfig *grpc_tls_server_config_new(
	const unsigned char *cert_pem,
	size_t cert_pem_len,
	const unsigned char *key_pem,
	size_t key_pem_len,
	const char *alpn,
	char *err_buf,
	size_t err_buf_len);

void grpc_tls_config_free(GrpcTlsConfig *cfg);

/* Create a TLS session bound to cfg (cfg must outlive the session). */
GrpcTlsSession *grpc_tls_session_new(
	GrpcTlsConfig *cfg,
	const char *server_name,
	grpc_tls_send_fn send_cb,
	grpc_tls_recv_fn recv_cb,
	void *bio_ctx,
	char *err_buf,
	size_t err_buf_len);

void grpc_tls_session_free(GrpcTlsSession *s);

/* Advance the non-blocking TLS handshake. Returns OK, WANT_READ, WANT_WRITE, EOF, or ERR_*. */
int grpc_tls_handshake(GrpcTlsSession *s, char *err_buf, size_t err_buf_len);

/* Read decrypted application bytes. Handles TLS 1.3 NewSessionTicket messages transparently. */
int grpc_tls_read(GrpcTlsSession *s, unsigned char *buf, size_t len, char *err_buf, size_t err_buf_len);

/* Encrypt and write application bytes. */
int grpc_tls_write(GrpcTlsSession *s, const unsigned char *buf, size_t len, char *err_buf, size_t err_buf_len);

/* Plaintext bytes already decrypted and buffered inside Mbed TLS (poll() must not sleep if > 0). */
size_t grpc_tls_bytes_avail(GrpcTlsSession *s);

/* Negotiated ALPN protocol string (NULL if none). Valid while session is alive. */
const char *grpc_tls_get_alpn(GrpcTlsSession *s);

/* Negotiated TLS protocol version string (e.g. "TLSv1.3"). Valid while session is alive. */
const char *grpc_tls_get_version(GrpcTlsSession *s);

/* Compute the SHA-256 digest of the peer's leaf DER certificate. */
int grpc_tls_peer_cert_sha256(GrpcTlsSession *s, unsigned char out[32]);

/* Compute the SHA-256 digest of the first leaf certificate in a PEM buffer. */
int grpc_tls_cert_pem_sha256(const unsigned char *cert_pem, size_t cert_pem_len, unsigned char out[32]);

/* Best-effort TLS close_notify alert. */
void grpc_tls_close_notify(GrpcTlsSession *s);

#ifdef __cplusplus
}
#endif

#endif /* GRPC_TLS_SHIM_H */
