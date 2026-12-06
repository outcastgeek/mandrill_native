#ifndef EFFECT_H
#define EFFECT_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/*
 * Legacy status predicate: returns 1 when value is 0, otherwise returns 0.
 * The native implementation executes an Effect graph internally.
 *
 * Both static and shared artifacts require the supported Mojo toolchain's
 * runtime dependencies. Link with that toolchain's supported runtime setup;
 * this declaration does not make the artifact freestanding.
 *
 * This is the concrete C ABI export, not a C API for Effect's generic types.
 */
int32_t effect_outcome_succeeded(int32_t value);

#ifdef __cplusplus
}
#endif

#endif
