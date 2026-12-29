// Exercise the same Network.framework DNS-SD path the iOS screen uses.
// Compare with the disposable test ticket only to isolate concurrent lab runs.
import Foundation
import Network

@MainActor func discover(expected: String) async throws -> String {
    let browser = NWBrowser(for: .bonjourWithTXTRecord(type:"_muffin-pair._udp", domain:"local."), using:.udp)
    let events = AsyncStream<String> { stream in
        browser.browseResultsChangedHandler = { results, _ in
            for result in results {
                guard case .bonjour(let txt) = result.metadata else { continue }
                let fields = txt.dictionary
                guard fields["v"] == "2", let n = Int(fields["n"] ?? ""), (1...16).contains(n) else { continue }
                let value = (0..<n).compactMap {fields["t\($0)"]}.joined()
                if value == expected { stream.yield(value); stream.finish(); return }
            }
        }
        let timer = Task {
            try? await Task.sleep(for:.seconds(8))
            stream.finish()
        }
        stream.onTermination = { _ in timer.cancel() }
    }
    defer { browser.cancel() }
    browser.start(queue:.main)
    for await ticket in events { return ticket }
    throw NSError(domain:"Test Mini discovery failed",code:1)
}
