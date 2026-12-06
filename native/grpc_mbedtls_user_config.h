#ifndef GRPC_MBEDTLS_USER_CONFIG_H
#define GRPC_MBEDTLS_USER_CONFIG_H

/*
 * Thread safety is required by Mbed TLS 3.6 when PSA Crypto / TLS 1.3 is used
 * from multiple background channels (e.g. three.grpc worker threads).
 */
#if defined(_WIN32)
#define MBEDTLS_THREADING_C
#define MBEDTLS_THREADING_ALT
#else
#define MBEDTLS_THREADING_C
#define MBEDTLS_THREADING_PTHREAD
#endif

/* Strip unused subsystems to keep static libgrpc_tls.a lean on Quest & desktop. */
#undef MBEDTLS_SSL_PROTO_DTLS
#undef MBEDTLS_SSL_DTLS_ANTI_REPLAY
#undef MBEDTLS_SSL_DTLS_HELLO_VERIFY
#undef MBEDTLS_SSL_DTLS_CLIENT_PORT_REUSE
#undef MBEDTLS_SSL_DTLS_CONNECTION_ID
#undef MBEDTLS_SSL_DTLS_SRTP
#undef MBEDTLS_SSL_COOKIE_C
#undef MBEDTLS_NET_C
#undef MBEDTLS_SELF_TEST
#undef MBEDTLS_DEBUG_C
#undef MBEDTLS_X509_CREATE_C
#undef MBEDTLS_X509_CRT_WRITE_C
#undef MBEDTLS_X509_CSR_PARSE_C
#undef MBEDTLS_X509_CSR_WRITE_C
#undef MBEDTLS_PK_WRITE_C
#undef MBEDTLS_PSA_ITS_FILE_C
#undef MBEDTLS_PSA_CRYPTO_STORAGE_C
#undef MBEDTLS_SSL_CACHE_C
#undef MBEDTLS_TIMING_C

/* Legacy / obscure primitives not needed for modern TLS 1.2 / TLS 1.3 gRPC. */
#undef MBEDTLS_ARIA_C
#undef MBEDTLS_CAMELLIA_C
#undef MBEDTLS_DES_C
#undef MBEDTLS_RIPEMD160_C
#undef MBEDTLS_MD5_C
#undef MBEDTLS_NIST_KW_C
#undef MBEDTLS_ECJPAKE_C
#undef MBEDTLS_LMS_C
#undef MBEDTLS_LMOTS_C
#undef MBEDTLS_PKCS7_C
#undef MBEDTLS_PKCS12_C

#endif /* GRPC_MBEDTLS_USER_CONFIG_H */
