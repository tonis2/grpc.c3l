#ifndef GRPC_TLS_THREADING_ALT_H
#define GRPC_TLS_THREADING_ALT_H

#if defined(_WIN32)
#define WIN32_LEAN_AND_MEAN
#include <windows.h>

typedef struct mbedtls_threading_mutex_t
{
	CRITICAL_SECTION cs;
	int is_valid;
} mbedtls_threading_mutex_t;
#endif

#endif /* GRPC_TLS_THREADING_ALT_H */
