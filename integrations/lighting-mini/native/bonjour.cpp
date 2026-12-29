// Register only on the chosen interface. Dropping the parent's private pipe
// or reaching the hard deadline withdraws the advertisement even on parent crash.
#include <arpa/inet.h>
#include <dns_sd.h>
#include <net/if.h>
#include <poll.h>
#include <unistd.h>

#include <array>
#include <csignal>
#include <cstdlib>
#include <string>

static void registered(DNSServiceRef, DNSServiceFlags, DNSServiceErrorType error, const char*,
                       const char*, const char*, void*) {
  if (error != kDNSServiceErr_NoError || write(STDOUT_FILENO, "1", 1) != 1) _exit(1);
}

int main(int argc, char** argv) {
  if (argc != 4) return 1;
  alarm(180);
  const auto iface = if_nametoindex(argv[1]);
  const auto port = std::atoi(argv[2]);
  if (iface == 0 || port <= 0 || port > 65535) return 1;
  std::string ticket;
  for (;;) {
    char c;
    if (read(STDIN_FILENO, &c, 1) != 1 || ticket.size() > 3200) return 1;
    if (c == '\n') break;
    ticket += c;
  }
  const size_t n = (ticket.size() + 199) / 200;
  if (n < 1 || n > 16) return 1;
  TXTRecordRef txt;
  TXTRecordCreate(&txt, 0, nullptr);
  auto field = [&](const std::string& key, const std::string& value) {
    if (TXTRecordSetValue(&txt, key.c_str(), static_cast<uint8_t>(value.size()), value.data()) !=
        kDNSServiceErr_NoError)
      _exit(1);
  };
  field("v", "2");
  field("n", std::to_string(n));
  for (size_t i = 0; i < n; i++) field("t" + std::to_string(i), ticket.substr(i * 200, 200));
  DNSServiceRef ref = nullptr;
  auto result = DNSServiceRegister(&ref, 0, iface, argv[3], "_muffin-pair._udp", "local.", nullptr,
                                   htons(port), TXTRecordGetLength(&txt),
                                   TXTRecordGetBytesPtr(&txt), registered, nullptr);
  TXTRecordDeallocate(&txt);
  if (result != kDNSServiceErr_NoError) return 1;
  pollfd fds[] = {{STDIN_FILENO, POLLIN, 0}, {DNSServiceRefSockFD(ref), POLLIN, 0}};
  while (poll(fds, 2, -1) > 0 && !fds[0].revents && (fds[1].revents & POLLIN)) {
    if (DNSServiceProcessResult(ref) != kDNSServiceErr_NoError) break;
  }
  DNSServiceRefDeallocate(ref);
}
