#include "grpc_tls_shim.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#if defined(_WIN32)
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#else
#include <pthread.h>
#include <sys/stat.h>
#endif

#include "mbedtls/ctr_drbg.h"
#include "mbedtls/entropy.h"
#include "mbedtls/error.h"
#include "mbedtls/pk.h"
#include "mbedtls/sha256.h"
#include "mbedtls/ssl.h"
#include "mbedtls/threading.h"
#include "mbedtls/x509_crt.h"
#include "psa/crypto.h"

#if defined(_WIN32)
/* Windows MBEDTLS_THREADING_ALT implementation backed by CRITICAL_SECTION. */
static void win_mutex_init(mbedtls_threading_mutex_t *m)
{
	if (!m) return;
	InitializeCriticalSection(&m->cs);
	m->is_valid = 1;
}

static void win_mutex_free(mbedtls_threading_mutex_t *m)
{
	if (!m || !m->is_valid) return;
	DeleteCriticalSection(&m->cs);
	m->is_valid = 0;
}

static int win_mutex_lock(mbedtls_threading_mutex_t *m)
{
	if (!m || !m->is_valid) return MBEDTLS_ERR_THREADING_BAD_INPUT_DATA;
	EnterCriticalSection(&m->cs);
	return 0;
}

static int win_mutex_unlock(mbedtls_threading_mutex_t *m)
{
	if (!m || !m->is_valid) return MBEDTLS_ERR_THREADING_BAD_INPUT_DATA;
	LeaveCriticalSection(&m->cs);
	return 0;
}
#endif

/* One-time PSA Crypto initialization (required by Mbed TLS 3.6 TLS 1.3). */
static int g_psa_status = 0;

static void init_global_once(void)
{
#if defined(_WIN32)
	mbedtls_threading_set_alt(win_mutex_init, win_mutex_free, win_mutex_lock, win_mutex_unlock);
#endif
	psa_status_t st = psa_crypto_init();
	g_psa_status = (st == PSA_SUCCESS) ? 0 : -1;
}

#if defined(_WIN32)
static INIT_ONCE g_init_once = INIT_ONCE_STATIC_INIT;
static BOOL CALLBACK win_init_cb(PINIT_ONCE once, PVOID param, PVOID *ctx)
{
	(void)once;
	(void)param;
	(void)ctx;
	init_global_once();
	return TRUE;
}
static int ensure_global_init(void)
{
	InitOnceExecuteOnce(&g_init_once, win_init_cb, NULL, NULL);
	return g_psa_status;
}
#else
static pthread_once_t g_init_once = PTHREAD_ONCE_INIT;
static int ensure_global_init(void)
{
	pthread_once(&g_init_once, init_global_once);
	return g_psa_status;
}
#endif

static void set_err(char *buf, size_t len, const char *msg)
{
	if (!buf || len == 0) return;
	if (!msg)
	{
		buf[0] = '\0';
		return;
	}
	snprintf(buf, len, "%s", msg);
}

static void set_mbedtls_err(char *buf, size_t len, const char *prefix, int ret)
{
	if (!buf || len == 0) return;
	char detail[192];
	mbedtls_strerror(ret, detail, sizeof(detail));
	snprintf(buf, len, "%s: %s (-0x%04x)", prefix, detail, (unsigned int)(-ret));
}

struct GrpcTlsConfig
{
	mbedtls_ssl_config conf;
	mbedtls_entropy_context entropy;
	mbedtls_ctr_drbg_context drbg;
	mbedtls_x509_crt ca_chain;
	mbedtls_x509_crt own_cert;
	mbedtls_pk_context own_key;
	char *alpn_storage;
	const char *alpn_list[2];
};

struct GrpcTlsSession
{
	mbedtls_ssl_context ssl;
	grpc_tls_send_fn send_cb;
	grpc_tls_recv_fn recv_cb;
	void *bio_ctx;
};

/* Mbed TLS requires NUL-terminated buffers when parsing PEM data. */
static unsigned char *copy_nul_terminated(const unsigned char *data, size_t len, size_t *out_len)
{
	unsigned char *buf = (unsigned char *)malloc(len + 1);
	if (!buf) return NULL;
	if (len > 0) memcpy(buf, data, len);
	buf[len] = '\0';
	*out_len = len + 1;
	return buf;
}

static int load_system_roots(mbedtls_x509_crt *chain)
{
#if defined(_WIN32)
	(void)chain;
	return -1;
#else
	static const char *const k_root_files[] = {
		"/etc/ssl/certs/ca-certificates.crt", /* Debian/Ubuntu/Alpine/Fedora symlink */
		"/etc/pki/tls/certs/ca-bundle.crt",   /* RHEL/Fedora/CentOS */
		"/etc/ssl/cert.pem",                  /* macOS / BSD */
		"/etc/ssl/ca-bundle.pem",             /* openSUSE */
		NULL,
	};
	for (int i = 0; k_root_files[i] != NULL; i++)
	{
		struct stat st;
		if (stat(k_root_files[i], &st) != 0 || !S_ISREG(st.st_mode)) continue;
		/* mbedtls_x509_crt_parse_file returns >= 0 when at least one cert loaded (positive = skipped count). */
		int r = mbedtls_x509_crt_parse_file(chain, k_root_files[i]);
		if (r >= 0 && chain->raw.len > 0) return 0;
	}

	/* Android / Quest 3 CA directories (API 34+ APEX first, then legacy system path). */
	static const char *const k_root_dirs[] = {
		"/apex/com.android.conscrypt/cacerts",
		"/system/etc/security/cacerts",
		NULL,
	};
	for (int i = 0; k_root_dirs[i] != NULL; i++)
	{
		struct stat st;
		if (stat(k_root_dirs[i], &st) != 0 || !S_ISDIR(st.st_mode)) continue;
		int r = mbedtls_x509_crt_parse_path(chain, k_root_dirs[i]);
		if (r >= 0 && chain->raw.len > 0) return 0;
	}
	return -1;
#endif
}

static int init_common_config(GrpcTlsConfig *cfg, int endpoint, const char *alpn, char *err_buf, size_t err_buf_len)
{
	mbedtls_ssl_config_init(&cfg->conf);
	mbedtls_entropy_init(&cfg->entropy);
	mbedtls_ctr_drbg_init(&cfg->drbg);
	mbedtls_x509_crt_init(&cfg->ca_chain);
	mbedtls_x509_crt_init(&cfg->own_cert);
	mbedtls_pk_init(&cfg->own_key);

	static const unsigned char pers[] = "grpc.c3l-tls";
	int ret = mbedtls_ctr_drbg_seed(&cfg->drbg, mbedtls_entropy_func, &cfg->entropy, pers, sizeof(pers) - 1);
	if (ret != 0)
	{
		set_mbedtls_err(err_buf, err_buf_len, "ctr_drbg_seed failed", ret);
		return -1;
	}

	ret = mbedtls_ssl_config_defaults(&cfg->conf, endpoint, MBEDTLS_SSL_TRANSPORT_STREAM, MBEDTLS_SSL_PRESET_DEFAULT);
	if (ret != 0)
	{
		set_mbedtls_err(err_buf, err_buf_len, "ssl_config_defaults failed", ret);
		return -1;
	}

	/* HTTP/2 requires TLS 1.2+ (RFC 9113 §9.2); prefer TLS 1.3 with TLS 1.2 fallback. */
	mbedtls_ssl_conf_min_tls_version(&cfg->conf, MBEDTLS_SSL_VERSION_TLS1_2);
	mbedtls_ssl_conf_max_tls_version(&cfg->conf, MBEDTLS_SSL_VERSION_TLS1_3);
	mbedtls_ssl_conf_rng(&cfg->conf, mbedtls_ctr_drbg_random, &cfg->drbg);

	if (alpn && alpn[0] != '\0')
	{
		size_t n = strlen(alpn);
		cfg->alpn_storage = (char *)malloc(n + 1);
		if (!cfg->alpn_storage)
		{
			set_err(err_buf, err_buf_len, "out of memory allocating ALPN");
			return -1;
		}
		memcpy(cfg->alpn_storage, alpn, n + 1);
		cfg->alpn_list[0] = cfg->alpn_storage;
		cfg->alpn_list[1] = NULL;
		ret = mbedtls_ssl_conf_alpn_protocols(&cfg->conf, cfg->alpn_list);
		if (ret != 0)
		{
			set_mbedtls_err(err_buf, err_buf_len, "ssl_conf_alpn_protocols failed", ret);
			return -1;
		}
	}

	return 0;
}

GrpcTlsConfig *grpc_tls_client_config_new(
	const unsigned char *ca_pem,
	size_t ca_pem_len,
	int use_system_roots,
	int insecure_skip_verify,
	const char *alpn,
	char *err_buf,
	size_t err_buf_len)
{
	set_err(err_buf, err_buf_len, "");
	if (ensure_global_init() != 0)
	{
		set_err(err_buf, err_buf_len, "psa_crypto_init failed");
		return NULL;
	}

	GrpcTlsConfig *cfg = (GrpcTlsConfig *)calloc(1, sizeof(GrpcTlsConfig));
	if (!cfg)
	{
		set_err(err_buf, err_buf_len, "out of memory");
		return NULL;
	}

	if (init_common_config(cfg, MBEDTLS_SSL_IS_CLIENT, alpn, err_buf, err_buf_len) != 0)
	{
		grpc_tls_config_free(cfg);
		return NULL;
	}

	if (insecure_skip_verify)
	{
		mbedtls_ssl_conf_authmode(&cfg->conf, MBEDTLS_SSL_VERIFY_NONE);
		return cfg;
	}

	if (ca_pem && ca_pem_len > 0)
	{
		size_t nul_len = 0;
		unsigned char *copy = copy_nul_terminated(ca_pem, ca_pem_len, &nul_len);
		if (!copy)
		{
			set_err(err_buf, err_buf_len, "out of memory copying CA PEM");
			grpc_tls_config_free(cfg);
			return NULL;
		}
		int ret = mbedtls_x509_crt_parse(&cfg->ca_chain, copy, nul_len);
		free(copy);
		if (ret < 0 || cfg->ca_chain.raw.len == 0)
		{
			if (ret < 0)
			{
				set_mbedtls_err(err_buf, err_buf_len, "failed to parse CA PEM", ret);
			}
			else
			{
				set_err(err_buf, err_buf_len, "CA PEM contained no valid certificates");
			}
			grpc_tls_config_free(cfg);
			return NULL;
		}
	}
	else if (use_system_roots)
	{
		if (load_system_roots(&cfg->ca_chain) != 0)
		{
			set_err(err_buf, err_buf_len, "no system root CA certificates found; supply ca_pem");
			grpc_tls_config_free(cfg);
			return NULL;
		}
	}
	else
	{
		set_err(err_buf, err_buf_len, "no CA certificates configured (set ca_pem or use_system_roots)");
		grpc_tls_config_free(cfg);
		return NULL;
	}

	mbedtls_ssl_conf_ca_chain(&cfg->conf, &cfg->ca_chain, NULL);
	mbedtls_ssl_conf_authmode(&cfg->conf, MBEDTLS_SSL_VERIFY_REQUIRED);
	return cfg;
}

GrpcTlsConfig *grpc_tls_server_config_new(
	const unsigned char *cert_pem,
	size_t cert_pem_len,
	const unsigned char *key_pem,
	size_t key_pem_len,
	const char *alpn,
	char *err_buf,
	size_t err_buf_len)
{
	set_err(err_buf, err_buf_len, "");
	if (ensure_global_init() != 0)
	{
		set_err(err_buf, err_buf_len, "psa_crypto_init failed");
		return NULL;
	}
	if (!cert_pem || cert_pem_len == 0 || !key_pem || key_pem_len == 0)
	{
		set_err(err_buf, err_buf_len, "server cert_pem and key_pem must not be empty");
		return NULL;
	}

	GrpcTlsConfig *cfg = (GrpcTlsConfig *)calloc(1, sizeof(GrpcTlsConfig));
	if (!cfg)
	{
		set_err(err_buf, err_buf_len, "out of memory");
		return NULL;
	}

	if (init_common_config(cfg, MBEDTLS_SSL_IS_SERVER, alpn, err_buf, err_buf_len) != 0)
	{
		grpc_tls_config_free(cfg);
		return NULL;
	}

	size_t cert_nul_len = 0;
	unsigned char *cert_copy = copy_nul_terminated(cert_pem, cert_pem_len, &cert_nul_len);
	if (!cert_copy)
	{
		set_err(err_buf, err_buf_len, "out of memory copying server cert");
		grpc_tls_config_free(cfg);
		return NULL;
	}
	int ret = mbedtls_x509_crt_parse(&cfg->own_cert, cert_copy, cert_nul_len);
	free(cert_copy);
	if (ret != 0)
	{
		set_mbedtls_err(err_buf, err_buf_len, "failed to parse server certificate", ret);
		grpc_tls_config_free(cfg);
		return NULL;
	}

	size_t key_nul_len = 0;
	unsigned char *key_copy = copy_nul_terminated(key_pem, key_pem_len, &key_nul_len);
	if (!key_copy)
	{
		set_err(err_buf, err_buf_len, "out of memory copying server key");
		grpc_tls_config_free(cfg);
		return NULL;
	}
	ret = mbedtls_pk_parse_key(&cfg->own_key, key_copy, key_nul_len, NULL, 0, mbedtls_ctr_drbg_random, &cfg->drbg);
	memset(key_copy, 0, key_nul_len);
	free(key_copy);
	if (ret != 0)
	{
		set_mbedtls_err(err_buf, err_buf_len, "failed to parse server private key", ret);
		grpc_tls_config_free(cfg);
		return NULL;
	}

	ret = mbedtls_ssl_conf_own_cert(&cfg->conf, &cfg->own_cert, &cfg->own_key);
	if (ret != 0)
	{
		set_mbedtls_err(err_buf, err_buf_len, "ssl_conf_own_cert failed", ret);
		grpc_tls_config_free(cfg);
		return NULL;
	}

	return cfg;
}

void grpc_tls_config_free(GrpcTlsConfig *cfg)
{
	if (!cfg) return;
	mbedtls_ssl_config_free(&cfg->conf);
	mbedtls_x509_crt_free(&cfg->ca_chain);
	mbedtls_x509_crt_free(&cfg->own_cert);
	mbedtls_pk_free(&cfg->own_key);
	mbedtls_ctr_drbg_free(&cfg->drbg);
	mbedtls_entropy_free(&cfg->entropy);
	free(cfg->alpn_storage);
	free(cfg);
}

static int shim_bio_send(void *ctx, const unsigned char *buf, size_t len)
{
	GrpcTlsSession *s = (GrpcTlsSession *)ctx;
	int r = s->send_cb(s->bio_ctx, buf, len);
	if (r > 0) return r;
	if (r == GRPC_TLS_WANT_WRITE || r == GRPC_TLS_WANT_READ) return MBEDTLS_ERR_SSL_WANT_WRITE;
	if (r == GRPC_TLS_EOF) return MBEDTLS_ERR_SSL_CONN_EOF;
	return MBEDTLS_ERR_SSL_INTERNAL_ERROR;
}

static int shim_bio_recv(void *ctx, unsigned char *buf, size_t len)
{
	GrpcTlsSession *s = (GrpcTlsSession *)ctx;
	int r = s->recv_cb(s->bio_ctx, buf, len);
	if (r > 0) return r;
	if (r == GRPC_TLS_WANT_READ || r == GRPC_TLS_WANT_WRITE) return MBEDTLS_ERR_SSL_WANT_READ;
	if (r == GRPC_TLS_EOF) return 0; /* Mbed TLS interprets 0 from f_recv as EOF. */
	return MBEDTLS_ERR_SSL_INTERNAL_ERROR;
}

GrpcTlsSession *grpc_tls_session_new(
	GrpcTlsConfig *cfg,
	const char *server_name,
	grpc_tls_send_fn send_cb,
	grpc_tls_recv_fn recv_cb,
	void *bio_ctx,
	char *err_buf,
	size_t err_buf_len)
{
	set_err(err_buf, err_buf_len, "");
	if (!cfg || !send_cb || !recv_cb)
	{
		set_err(err_buf, err_buf_len, "invalid session arguments");
		return NULL;
	}

	GrpcTlsSession *s = (GrpcTlsSession *)calloc(1, sizeof(GrpcTlsSession));
	if (!s)
	{
		set_err(err_buf, err_buf_len, "out of memory");
		return NULL;
	}
	mbedtls_ssl_init(&s->ssl);
	s->send_cb = send_cb;
	s->recv_cb = recv_cb;
	s->bio_ctx = bio_ctx;

	int ret = mbedtls_ssl_setup(&s->ssl, &cfg->conf);
	if (ret != 0)
	{
		set_mbedtls_err(err_buf, err_buf_len, "ssl_setup failed", ret);
		grpc_tls_session_free(s);
		return NULL;
	}

	if (server_name && server_name[0] != '\0')
	{
		ret = mbedtls_ssl_set_hostname(&s->ssl, server_name);
		if (ret != 0)
		{
			set_mbedtls_err(err_buf, err_buf_len, "ssl_set_hostname failed", ret);
			grpc_tls_session_free(s);
			return NULL;
		}
	}

	mbedtls_ssl_set_bio(&s->ssl, s, shim_bio_send, shim_bio_recv, NULL);
	return s;
}

void grpc_tls_session_free(GrpcTlsSession *s)
{
	if (!s) return;
	mbedtls_ssl_free(&s->ssl);
	free(s);
}

int grpc_tls_handshake(GrpcTlsSession *s, char *err_buf, size_t err_buf_len)
{
	if (!s) return GRPC_TLS_ERR_CONFIG;
	int ret = mbedtls_ssl_handshake(&s->ssl);
	if (ret == 0) return GRPC_TLS_OK;
	if (ret == MBEDTLS_ERR_SSL_WANT_READ) return GRPC_TLS_WANT_READ;
	if (ret == MBEDTLS_ERR_SSL_WANT_WRITE) return GRPC_TLS_WANT_WRITE;
	if (ret == MBEDTLS_ERR_SSL_CONN_EOF || ret == MBEDTLS_ERR_SSL_PEER_CLOSE_NOTIFY)
	{
		set_err(err_buf, err_buf_len, "peer closed connection during TLS handshake");
		return GRPC_TLS_EOF;
	}
	if (ret == MBEDTLS_ERR_X509_CERT_VERIFY_FAILED)
	{
		uint32_t flags = mbedtls_ssl_get_verify_result(&s->ssl);
		char vbuf[256];
		if (flags != 0 && flags != (uint32_t)-1)
		{
			mbedtls_x509_crt_verify_info(vbuf, sizeof(vbuf), "", flags);
			size_t n = strlen(vbuf);
			while (n > 0 && (vbuf[n - 1] == '\n' || vbuf[n - 1] == '\r')) vbuf[--n] = '\0';
			snprintf(err_buf, err_buf_len, "certificate verify failed: %s", vbuf);
		}
		else
		{
			set_mbedtls_err(err_buf, err_buf_len, "certificate verify failed", ret);
		}
		return GRPC_TLS_ERR_VERIFY;
	}
	set_mbedtls_err(err_buf, err_buf_len, "TLS handshake failed", ret);
	return GRPC_TLS_ERR_CRYPTO;
}

int grpc_tls_read(GrpcTlsSession *s, unsigned char *buf, size_t len, char *err_buf, size_t err_buf_len)
{
	if (!s || !buf) return GRPC_TLS_ERR_CONFIG;
	if (len == 0) return 0;

	for (;;)
	{
		int ret = mbedtls_ssl_read(&s->ssl, buf, len);
		if (ret > 0) return ret;
		if (ret == 0 || ret == MBEDTLS_ERR_SSL_PEER_CLOSE_NOTIFY || ret == MBEDTLS_ERR_SSL_CONN_EOF)
		{
			return GRPC_TLS_EOF;
		}
#if defined(MBEDTLS_ERR_SSL_RECEIVED_NEW_SESSION_TICKET)
		/* TLS 1.3 servers send post-handshake NewSessionTicket messages; consume and continue reading. */
		if (ret == MBEDTLS_ERR_SSL_RECEIVED_NEW_SESSION_TICKET) continue;
#endif
		if (ret == MBEDTLS_ERR_SSL_WANT_READ) return GRPC_TLS_WANT_READ;
		if (ret == MBEDTLS_ERR_SSL_WANT_WRITE) return GRPC_TLS_WANT_WRITE;
		set_mbedtls_err(err_buf, err_buf_len, "TLS read failed", ret);
		return GRPC_TLS_ERR_CRYPTO;
	}
}

int grpc_tls_write(GrpcTlsSession *s, const unsigned char *buf, size_t len, char *err_buf, size_t err_buf_len)
{
	if (!s || !buf) return GRPC_TLS_ERR_CONFIG;
	if (len == 0) return 0;

	int ret = mbedtls_ssl_write(&s->ssl, buf, len);
	if (ret > 0) return ret;
	if (ret == 0 || ret == MBEDTLS_ERR_SSL_PEER_CLOSE_NOTIFY || ret == MBEDTLS_ERR_SSL_CONN_EOF)
	{
		return GRPC_TLS_EOF;
	}
	if (ret == MBEDTLS_ERR_SSL_WANT_WRITE) return GRPC_TLS_WANT_WRITE;
	if (ret == MBEDTLS_ERR_SSL_WANT_READ) return GRPC_TLS_WANT_READ;
	set_mbedtls_err(err_buf, err_buf_len, "TLS write failed", ret);
	return GRPC_TLS_ERR_CRYPTO;
}

size_t grpc_tls_bytes_avail(GrpcTlsSession *s)
{
	if (!s) return 0;
	return mbedtls_ssl_get_bytes_avail(&s->ssl);
}

const char *grpc_tls_get_alpn(GrpcTlsSession *s)
{
	if (!s) return NULL;
	return mbedtls_ssl_get_alpn_protocol(&s->ssl);
}

const char *grpc_tls_get_version(GrpcTlsSession *s)
{
	if (!s) return NULL;
	return mbedtls_ssl_get_version(&s->ssl);
}

int grpc_tls_peer_cert_sha256(GrpcTlsSession *s, unsigned char out[32])
{
	if (!s || !out) return GRPC_TLS_ERR_CONFIG;
	const mbedtls_x509_crt *crt = mbedtls_ssl_get_peer_cert(&s->ssl);
	if (!crt || !crt->raw.p || crt->raw.len == 0) return GRPC_TLS_ERR_CRYPTO;
	int ret = mbedtls_sha256(crt->raw.p, crt->raw.len, out, 0);
	return ret == 0 ? GRPC_TLS_OK : GRPC_TLS_ERR_CRYPTO;
}

int grpc_tls_cert_pem_sha256(const unsigned char *cert_pem, size_t cert_pem_len, unsigned char out[32])
{
	if (!cert_pem || cert_pem_len == 0 || !out) return GRPC_TLS_ERR_CONFIG;
	size_t nul_len = 0;
	unsigned char *copy = copy_nul_terminated(cert_pem, cert_pem_len, &nul_len);
	if (!copy) return GRPC_TLS_ERR_ALLOC;

	mbedtls_x509_crt crt;
	mbedtls_x509_crt_init(&crt);
	int ret = mbedtls_x509_crt_parse(&crt, copy, nul_len);
	free(copy);
	if (ret != 0 || !crt.raw.p || crt.raw.len == 0)
	{
		mbedtls_x509_crt_free(&crt);
		return GRPC_TLS_ERR_CONFIG;
	}
	ret = mbedtls_sha256(crt.raw.p, crt.raw.len, out, 0);
	mbedtls_x509_crt_free(&crt);
	return ret == 0 ? GRPC_TLS_OK : GRPC_TLS_ERR_CRYPTO;
}

void grpc_tls_close_notify(GrpcTlsSession *s)
{
	if (!s) return;
	(void)mbedtls_ssl_close_notify(&s->ssl);
}
