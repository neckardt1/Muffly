#pragma once
#include <stdint.h>
#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct LightingProver LightingProver;

// RFC 9383 P256-SHA256, with the Muffly pairing v2 dimensions.
// Output buffers must hold exactly 65 bytes and 32 bytes, respectively.
LightingProver *lighting_start(const uint8_t *letters, size_t letters_len,
                               const uint8_t *salt, size_t salt_len,
                               const uint8_t *context, size_t context_len,
                               uint8_t *share, size_t share_len);
int lighting_confirm(LightingProver *prover, const uint8_t *response, size_t response_len,
                     uint8_t *proof, size_t proof_len);
void lighting_destroy(LightingProver *prover);

#ifdef __cplusplus
}
#endif
