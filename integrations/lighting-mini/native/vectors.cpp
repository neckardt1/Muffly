// Test-only known answers from Botan 3.14.1 src/tests/data/pake/spake2p.vec,
// RFC 9383 Appendix C. This executable is never loaded by the service.
#include <fstream>
#include <iostream>
#include <map>
#include <numeric>

#include "botan_all.h"
using namespace Botan::SPAKE2p;
using Bytes = std::vector<uint8_t>;
struct VectorInput final : Botan::RandomNumberGenerator {
  Bytes first;
  explicit VectorInput(Bytes data) : first(std::move(data)) {}
  bool is_seeded() const override { return true; }
  bool accepts_input() const override { return false; }
  std::string name() const override { return "RFC vector input"; }
  void clear() noexcept override { first.clear(); }
  void fill_bytes_with_input(std::span<uint8_t> out, std::span<const uint8_t>) override {
    if (first.empty()) return Botan::system_rng().randomize(out);
    if (first.size() != out.size()) throw std::runtime_error("unexpected size");
    std::copy(first.begin(), first.end(), out.begin());
    clear();
  }
};
static void check(bool ok) {
  if (!ok) throw std::runtime_error("known answer mismatch");
}
int main(int argc, char** argv) {
  check(argc == 2);
  std::ifstream in(argv[1]);
  std::map<std::string, Bytes> v;
  for (std::string line; std::getline(in, line);) {
    auto p = line.find(" = ");
    if (p == std::string::npos || line.starts_with("Group") || line.starts_with("Hash")) continue;
    v[line.substr(0, p)] = Botan::hex_decode(line.substr(p + 3));
    if (v.contains("Shared")) break;
  }
  auto join = [&](auto a, auto b) {
    Bytes out = v.at(a);
    out.insert(out.end(), v.at(b).begin(), v.at(b).end());
    return out;
  };
  const auto params = SystemParameters::rfc9383_p256_sha256();
  auto& rng = Botan::system_rng();
  const auto secret = ProverSecret::deserialize(params, join("W0", "W1"));
  const auto record = secret.registration_record(rng);
  check(std::ranges::equal(record.serialize(), join("W0", "L")));
  ProverContext phone(params, secret, v.at("ProverId"), v.at("VerifierId"), v.at("Context"));
  VerifierContext mini(params, record, v.at("ProverId"), v.at("VerifierId"), v.at("Context"));
  VectorInput x(v.at("X")), y(v.at("Y"));
  auto p = phone.generate_message(x);
  check(p == v.at("ShareP"));
  auto response = mini.process_message(p, y);
  check(response == join("ShareV", "ConfirmV"));
  auto confirm = phone.process_message(response, rng);
  check(confirm == v.at("ConfirmP"));
  mini.verify_confirmation(confirm);
  check(std::ranges::equal(phone.shared_secret(), v.at("Shared")) &&
        std::ranges::equal(mini.shared_secret(), v.at("Shared")));
  Bytes salt(16);
  std::iota(salt.begin(), salt.end(), 0);
  auto r = RegistrationRecord::from_password(params, "ABCDEFGHJK", Bytes{'p', 'h', 'o', 'n', 'e'},
                                             Bytes{'m', 'i', 'n', 'i'}, salt, rng);
  const auto hash = Botan::HashFunction::create_or_throw("SHA-256")->process(r.serialize());
  std::cout << "RFC 9383 Appendix C P256-SHA256 passed. Synthetic profile SHA256 "
            << Botan::hex_encode(hash, false) << "\n";
}
