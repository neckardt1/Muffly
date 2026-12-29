// One child per window, IPC only on anonymous pipes. Botan owns all PAKE
// operations. No API to export the record, password or resulting secret.
#include <sys/resource.h>
#include <unistd.h>

#include <array>
#include <cerrno>
#include <cstring>
#include <optional>

#include "botan_all.h"
using namespace Botan::SPAKE2p;
using Bytes = std::span<const uint8_t>;
static Bytes bytes(std::string_view s) {
  return {reinterpret_cast<const uint8_t*>(s.data()), s.size()};
}
static void input(std::span<uint8_t> dst) {
  while (!dst.empty()) {
    const auto n = read(STDIN_FILENO, dst.data(), dst.size());
    if (n < 0 && errno == EINTR) continue;
    if (n <= 0) throw std::runtime_error("input");
    dst = dst.subspan(n);
  }
}
static void reply(Bytes data) {
  while (!data.empty()) {
    const auto n = write(STDOUT_FILENO, data.data(), data.size());
    if (n < 0 && errno == EINTR) continue;
    if (n <= 0) throw std::runtime_error("output");
    data = data.subspan(n);
  }
}
static void flag(bool ok) {
  const uint8_t b = ok;
  reply({&b, 1});
}

int main(int argc, char** argv) try {
  const rlimit noCore{0, 0};
  if (argc != 2 || setrlimit(RLIMIT_CORE, &noCore) != 0) return 1;
  auto& rng = Botan::system_rng();
  const auto params = SystemParameters::rfc9383_p256_sha256();
  const auto phone = bytes("phone"), mini = bytes("mini");
  std::array<uint8_t, 16> salt;
  Botan::secure_vector<uint8_t> code(10);
  input(salt);
  input(code);
  const std::string_view password(reinterpret_cast<const char*>(code.data()), code.size());
  if (password.find_first_not_of("ABCDEFGHJKLMNPQRSTUVWXYZ") != std::string_view::npos) return 1;
  std::array<uint8_t, 119> context;
  if (std::strcmp(argv[1], "prover-test") == 0) {
    input(context);
    const auto secret = ProverSecret::from_password(params, password, phone, mini, salt);
    Botan::zap(code);
    ProverContext peer(params, secret, phone, mini, context);
    reply(peer.generate_message(rng));
    std::array<uint8_t, 97> response;
    input(response);
    reply(peer.process_message(response, rng));
    return 0;
  }
  if (std::strcmp(argv[1], "verifier") != 0) return 1;
  const auto record = RegistrationRecord::from_password(params, password, phone, mini, salt, rng);
  Botan::zap(code);
  flag(true);
  std::optional<VerifierContext> pending;
  for (;;) {
    uint8_t command;
    input({&command, 1});
    if (command == 'P') {
      pending.reset();
      input(context);
      std::array<uint8_t, 65> share;
      input(share);
      try {
        pending.emplace(params, record, phone, mini, context);
        auto challenge = pending->process_message(share, rng);
        flag(true);
        reply(challenge);
      } catch (const Botan::Exception&) {
        pending.reset();
        flag(false);
      }
    } else if (command == 'C' && pending) {
      std::array<uint8_t, 32> confirmation;
      input(confirmation);
      try {
        pending->verify_confirmation(confirmation);
        flag(true);
        return 0;
      } catch (const Botan::Exception&) {
        pending.reset();
        flag(false);
      }
    } else
      return 1;
  }
} catch (...) {
  return 1;
}
