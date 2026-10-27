import Foundation
import Darwin
import DNSSwitcherCore

// Opt-in network integration test. It uses ephemeral loopback ports and never
// changes system DNS, launch daemons, or the user's editable provider list.
var failures = 0
for profile in try DNSList.read(URL(fileURLWithPath: "lists/dns-defaults.txt")) {
    do {
        print("\n\(profile.name)")
        let healthy = try DoHClient(profile: profile).check()
        let proxy = DNSProxy(profile: healthy, port: 0)
        try proxy.start()
        for transport in ["+notcp", "+tcp"] {
            for domain in ["example.com", "chatgpt.com", "gemini.google.com"] {
                let result = try run("/usr/bin/dig", ["@127.0.0.1", "-p", String(proxy.port), domain, "A", transport, "+time=5", "+tries=1"], timeout: 8)
                let output = String(decoding: result.output, as: UTF8.self)
                guard result.status == 0, output.contains("status: NOERROR"),
                      output.contains("ANSWER SECTION:") else {
                    throw SwitcherError("\(domain) \(transport): \(output)")
                }
                print("PASS \(domain) \(transport) through local DoH proxy")
            }
        }
        withExtendedLifetime(proxy) {}
    } catch {
        failures += 1
        print("FAIL \(profile.name): \(error.localizedDescription)")
    }
}
print("\nLive providers failed: \(failures). System DNS was not changed.")
exit(failures == 0 ? 0 : 1)
