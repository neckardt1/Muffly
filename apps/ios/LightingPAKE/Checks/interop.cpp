// Standalone test only. These deterministic inputs never enter the app target.
#include "Botan/botan_all.h"
#include "LightingPAKE.h"
#include <cassert>
#include <iostream>
#include <numeric>

using namespace Botan;
using namespace Botan::SPAKE2p;

// Supply the fixed first scalar required by RFC 9383 Appendix C. All other
// requests (including blinding) go to Botan's system RNG.
class VectorRNG final : public RandomNumberGenerator {
    std::vector<uint8_t> first;
public:
    explicit VectorRNG(const std::string& hex) : first(hex_decode(hex)) {}
    void clear() noexcept override { first.clear(); }
    bool is_seeded() const override { return true; }
    bool accepts_input() const override { return false; }
    std::string name() const override { return "RFC 9383 test only"; }
    void fill_bytes_with_input(std::span<uint8_t> out, std::span<const uint8_t>) override {
        if (first.empty()) { system_rng().randomize(out); return; }
        assert(first.size() == out.size());
        std::copy(first.begin(), first.end(), out.begin());
        clear();
    }
};

int main() {
    auto params = SystemParameters::rfc9383_p256_sha256();
    auto& rng = system_rng();
    auto secret = ProverSecret::deserialize(params, hex_decode("bb8e1bbcf3c48f62c08db243652ae55d3e5586053fca77102994f23ad95491b37e945f34d78785b8a3ef44d0df5a1a97d6b3b460409a345ca7830387a74b1dba"));
    auto client = hex_decode("636c69656e74");
    auto server = hex_decode("736572766572");
    auto context = hex_decode("5350414b45322b2d503235362d5348413235362d484b44462d5348413235362d484d41432d534841323536205465737420566563746f7273");
    ProverContext prover(params, secret, client, server, context);
    VectorRNG x("d1232c8e8693d02368976c174e2088851b8365d0d79a9eee709c6a05a2fad539");
    assert(prover.generate_message(x) == hex_decode("04ef3bd051bf78a2234ec0df197f7828060fe9856503579bb1733009042c15c0c1de127727f418b5966afadfdd95a6e4591d171056b333dab97a79c7193e341727"));
    auto response = hex_decode("04c0f65da0d11927bdf5d560c69e1d7d939a05b0e88291887d679fcadea75810fb5cc1ca7494db39e82ff2f50665255d76173e09986ab46742c798a9a68437b0489747bcc4f8fe9f63defee53ac9b07876d907d55047e6ff2def2e7529089d3e68");
    assert(prover.process_message(response, rng) == hex_decode("926cc713504b9b4d76c9162ded04b5493e89109f6d89462cd33adc46fda27527"));
    assert(hex_encode(prover.shared_secret(), false) == "0c5f8ccd1413423a54f6c1fb26ff01534a87f893779c6e68666d772bfd91f3e7");
    std::cout << "RFC 9383 Appendix C P256-SHA256 verified\n";

    const uint8_t phone[] = {'p','h','o','n','e'}, mini[] = {'m','i','n','i'};
    const std::string code = "ABCDEFGHJK"; // public interoperability vector
    std::vector<uint8_t> salt(16);
    std::iota(salt.begin(), salt.end(), 0);
    auto record = RegistrationRecord::from_password(params, code, phone, mini, salt, rng);
    auto fingerprint = HashFunction::create_or_throw("SHA-256")->process(record.serialize());
    assert(hex_encode(fingerprint, false) == "a6d4b87da1d88d74e54c5ebb85fb8ef6a5cad1451b5da55c771b13bf91347a39");
    std::cout << "Registration fingerprint matches Mini\n";

    std::string prefix = "muffin-lighting-pair/2";
    std::vector<uint8_t> binding(prefix.begin(), prefix.end());
    binding.push_back(0);
    for (uint8_t i=16;i<32;i++) binding.push_back(i);
    binding.insert(binding.end(), salt.begin(), salt.end());
    for (uint8_t i=32;i<96;i++) binding.push_back(i);
    assert(binding.size() == 119);
    std::vector<uint8_t> previous;
    for (int mismatch : {-1, 55, 87, 23, 0}) {
        uint8_t share[65], proof[32];
        auto *state = lighting_start(reinterpret_cast<const uint8_t*>(code.data()), code.size(),
                                     salt.data(), salt.size(), binding.data(), binding.size(), share, sizeof share);
        assert(state);
        auto peer = binding;
        if (mismatch > 0) peer.at(mismatch) ^= 1;
        VerifierContext verifier(params, record, phone, mini, peer);
        auto challenge = mismatch == 0 ? previous : verifier.process_message(share, rng);
        const int accepted = lighting_confirm(state, challenge.data(), challenge.size(), proof, sizeof proof);
        assert(accepted == (mismatch == -1));
        if (accepted) {
            verifier.verify_confirmation(proof);
            previous = challenge;
            assert(!lighting_confirm(state, challenge.data(), challenge.size(), proof, sizeof proof));
        }
        lighting_destroy(state);
    }
    std::cout << "Confirmation, phone/Mini identity mismatches, window mismatch and proof replay verified\n";
}
