import AppKit

if CommandLine.arguments.contains("--self-test") {
    var tags = Set<String>()
    let vless = "vless://11111111-2222-3333-4444-555555555555@example.com:443?security=reality&pbk=testkey&fp=unsafe&flow=xtls-rprx-vision-udp443&type=splithttp#DE-Node"
    guard let ch1 = parseAnyLink(vless, existing: &tags, skipRU: true),
          ch1.flow == "xtls-rprx-vision", ch1.fp == "chrome", ch1.net == "xhttp", ch1.mode == "auto" else {
        fputs("FAIL: parseVless normalization\n", stderr); exit(1)
    }
    let ruLink = "vless://11111111-2222-3333-4444-555555555555@example.com:443?security=tls#RU-Moscow"
    guard parseAnyLink(ruLink, existing: &tags, skipRU: true) == nil else {
        fputs("FAIL: skipRU filter\n", stderr); exit(1)
    }
    let hy2 = "hy2://secretpass@203.0.113.10:443/?sni=cloudflare.com&insecure=1#My-HY2"
    guard var ch2 = parseAnyLink(hy2, existing: &tags, skipRU: true), ch2.kind == "hysteria2" else {
        fputs("FAIL: parseHysteria2\n", stderr); exit(1)
    }
    ch2.pinned = true
    let list = [ch1, ch2]
    // Sticky-IP: пока DE-Node жив (260ms), появление более быстрого канала (100ms) НЕ меняет IP
    let kept = pickStickyChannel(selected: "auto", sticky: "DE-Node", channels: list,
                                 delays: ["DE-Node": 260, "My-HY2": 100])
    guard kept == "DE-Node" else {
        fputs("FAIL: sticky channel flipped to \(kept)\n", stderr); exit(1)
    }
    // Когда DE-Node упал (в deadTags), мгновенный переход на живой My-HY2
    let switched = pickStickyChannel(selected: "auto", sticky: "DE-Node", channels: list,
                                     delays: ["DE-Node": 260, "My-HY2": 180], deadTags: ["DE-Node"])
    guard switched == "My-HY2" else {
        fputs("FAIL: failover picked \(switched)\n", stderr); exit(1)
    }
    guard PrivilegedRun.isProcessRunning(1), PrivilegedRun.isProcessRunning(getpid()) else {
        fputs("FAIL: process liveness\n", stderr); exit(1)
    }
    guard shouldPreserveCachedChannels(fetchFailures: 1, parsedCount: 600, cachedCount: 603),
          shouldPreserveCachedChannels(fetchFailures: 0, parsedCount: 0, cachedCount: 603),
          !shouldPreserveCachedChannels(fetchFailures: 0, parsedCount: 600, cachedCount: 603),
          !shouldPreserveCachedChannels(fetchFailures: 1, parsedCount: 0, cachedCount: 0) else {
        fputs("FAIL: preserve cached channels\n", stderr); exit(1)
    }
    guard fetchSubscription("http://127.0.0.1:1/unavailable") == nil else {
        fputs("FAIL: subscription fetch error must not become an empty list\n", stderr); exit(1)
    }
    var shadowSettings = Settings()
    shadowSettings.shadowMode = true
    guard let encodedSettings = try? JSONEncoder().encode(shadowSettings),
          let decodedSettings = try? JSONDecoder().decode(Settings.self, from: encodedSettings),
          decodedSettings.shadowMode else {
        fputs("FAIL: shadow mode settings persistence\n", stderr); exit(1)
    }
    let shadowEngine = Engine(probeOnly: true)
    guard shadowEngine.snapshot().tunnelMode == "socks", !shadowEngine.snapshot().shadowMode else {
        fputs("FAIL: isolated shadow engine\n", stderr); exit(1)
    }
    print("SELF_TEST_OK")
    exit(0)
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
