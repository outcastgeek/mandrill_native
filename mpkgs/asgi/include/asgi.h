#ifndef ASGI_H
#define ASGI_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* Concrete C-ABI smoke export verifying Effect-based Mojo ASGI + Rust bridge linkage. */
int32_t asgi_native_demand_smoke(uint32_t max_connections);

#ifdef __cplusplus
}
#endif
#endif
