#include "LightingPAKE.h"
#include "Botan/botan_all.h"
#include <algorithm>

namespace {
constexpr uint8_t phone[] = {'p', 'h', 'o', 'n', 'e'};
constexpr uint8_t mini[] = {'m', 'i', 'n', 'i'};
}

struct LightingProver {
    Botan::SPAKE2p::ProverContext prover;
};

LightingProver *lighting_start(const uint8_t *letters, size_t letters_len,
                               const uint8_t *salt, size_t salt_len,
                               const uint8_t *context, size_t context_len,
                               uint8_t *share, size_t share_len) {
    if (!letters || letters_len != 10 || !salt || salt_len != 16 ||
        !context || context_len != 119 || !share || share_len != 65) return nullptr;
    for (size_t i = 0; i < letters_len; ++i) {
        if (letters[i] < 'A' || letters[i] > 'Z' || letters[i] == 'I' || letters[i] == 'O') return nullptr;
    }
    try {
        auto params = Botan::SPAKE2p::SystemParameters::rfc9383_p256_sha256();
        auto secret = Botan::SPAKE2p::ProverSecret::from_password(
            params, {reinterpret_cast<const char *>(letters), letters_len}, phone, mini, {salt, salt_len});
        auto state = std::unique_ptr<LightingProver>(new LightingProver{
            {params, secret, phone, mini, {context, context_len}}
        });
        const auto message = state->prover.generate_message(Botan::system_rng());
        if (message.size() != share_len) return nullptr;
        std::copy(message.begin(), message.end(), share);
        return state.release();
    } catch (...) {
        return nullptr;
    }
}

int lighting_confirm(LightingProver *state, const uint8_t *response, size_t response_len,
                     uint8_t *proof, size_t proof_len) {
    if (!state || !response || response_len != 97 || !proof || proof_len != 32) return 0;
    try {
        const auto message = state->prover.process_message({response, response_len}, Botan::system_rng());
        if (message.size() != proof_len) return 0;
        std::copy(message.begin(), message.end(), proof);
        return 1;
    } catch (...) {
        return 0;
    }
}

void lighting_destroy(LightingProver *state) {
    delete state;
}
