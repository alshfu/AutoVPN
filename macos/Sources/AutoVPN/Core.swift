import Foundation

// ---------------------------------------------------------------- файлы/настройки

let supportDir: URL = {
    let d = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("AutoVPN")
    try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
    return d
}()

func log(_ s: String) {
    let line = "\(ISO8601DateFormatter().string(from: Date())) \(s)\n"
    let f = supportDir.appendingPathComponent("autovpn.log")
    if let h = try? FileHandle(forWritingTo: f) {
        h.seekToEndOfFile()
        h.write(line.data(using: .utf8)!)
        try? h.close()
    } else {
        try? line.data(using: .utf8)!.write(to: f)
    }
}

struct SubEntry: Codable, Equatable, Identifiable {
    var id: String { url }
    var name: String
    var url: String
    var enabled: Bool = true
}

struct Preset {
    let name: String
    let url: String
    let note: String
}

// топ-5 публичных списков (проверены 2026-11-19)
let topPresets: [Preset] = [
    Preset(name: "4Diana",
           url: "https://raw.githubusercontent.com/EEvanescence/4Diana/main/By-protocol/vless.txt",
           note: "~750 vless, стабильный"),
    Preset(name: "Barry Far",
           url: "https://raw.githubusercontent.com/barry-far/V2ray-Config/main/Splitted-By-Protocol/vless.txt",
           note: "~6000, классика"),
    Preset(name: "VLESS Russia",
           url: "https://raw.githubusercontent.com/kort0881/vpn-vless-configs-russia/main/output/vless.txt",
           note: "~6000, проверяются для РФ"),
    Preset(name: "По Грибы",
           url: "https://raw.githubusercontent.com/histeenn/VLESS-PO-GRIBI/main/deploy/sub.txt",
           note: "~2000, смешанный"),
    Preset(name: "Whitelist bypass",
           url: "https://raw.githubusercontent.com/zieng2/wl/main/vless_universal.txt",
           note: "~100, обход белых списков"),
]

struct Settings: Codable {
    var subscriptions: [SubEntry] = []
    var minChannels: Int = 4
    var skipRU: Bool = true
    var apiSecret: String = UUID().uuidString
    var systemProxyOn: Bool = false
    /// `tun` = полный туннель (нужен пароль админа один раз); `socks` = локальный прокси
    var tunnelMode: String = "tun"
    /// фоновые проверки в отдельном контуре, без смены активного подключения
    var shadowMode = false
    /// выбор пользователя: `"auto"` (держит стабильный IP до обрыва) или конкретный тег
    var selectedTag: String = "auto"
    /// закреплённый живой канал в режиме `"auto"`, чтобы выходной IP не прыгал каждые 3 минуты
    var stickyTag: String = ""

    enum CodingKeys: String, CodingKey {
        case subscriptions, subscription, minChannels, skipRU, apiSecret
        case systemProxyOn, tunnelMode, shadowMode, selectedTag, stickyTag
    }

    init() {
        subscriptions = Self.defaultSubs
    }

    static let defaultSubs: [SubEntry] = [
        SubEntry(name: "4Diana",
                 url: "https://raw.githubusercontent.com/EEvanescence/4Diana/main/By-protocol/vless.txt",
                 enabled: true),
    ]

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        subscriptions = (try? c.decode([SubEntry].self, forKey: .subscriptions)) ?? []
        if subscriptions.isEmpty,
           let old = try? c.decode(String.self, forKey: .subscription), !old.isEmpty {
            let name = topPresets.first { $0.url == old }?.name ?? "Моя подписка"
            subscriptions = [SubEntry(name: name, url: old)]
        }
        minChannels = max(1, (try? c.decode(Int.self, forKey: .minChannels)) ?? 4)
        skipRU = (try? c.decode(Bool.self, forKey: .skipRU)) ?? true
        apiSecret = (try? c.decode(String.self, forKey: .apiSecret)) ?? UUID().uuidString
        systemProxyOn = (try? c.decode(Bool.self, forKey: .systemProxyOn)) ?? false
        tunnelMode = (try? c.decode(String.self, forKey: .tunnelMode)) ?? "tun"
        if tunnelMode != "socks" { tunnelMode = "tun" }
        shadowMode = (try? c.decode(Bool.self, forKey: .shadowMode)) ?? false
        let sel = (try? c.decode(String.self, forKey: .selectedTag)) ?? "auto"
        selectedTag = sel.isEmpty ? "auto" : sel
        stickyTag = (try? c.decode(String.self, forKey: .stickyTag)) ?? ""
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(subscriptions, forKey: .subscriptions)
        try c.encode(minChannels, forKey: .minChannels)
        try c.encode(skipRU, forKey: .skipRU)
        try c.encode(apiSecret, forKey: .apiSecret)
        try c.encode(systemProxyOn, forKey: .systemProxyOn)
        try c.encode(tunnelMode, forKey: .tunnelMode)
        try c.encode(shadowMode, forKey: .shadowMode)
        try c.encode(selectedTag, forKey: .selectedTag)
        try c.encode(stickyTag, forKey: .stickyTag)
    }

    static func load() -> Settings {
        if let d = try? Data(contentsOf: supportDir.appendingPathComponent("settings.json")),
           var s = try? JSONDecoder().decode(Settings.self, from: d) {
            if s.subscriptions.isEmpty {
                s.subscriptions = Self.defaultSubs
                s.save()
            }
            return s
        }
        let s = Settings()
        s.save()
        return s
    }

    func save() {
        let e = JSONEncoder(); e.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let d = try? e.encode(self) {
            try? d.write(to: supportDir.appendingPathComponent("settings.json"), options: .atomic)
        }
    }
}

// ---------------------------------------------------------------- модель канала

struct Channel: Codable, Equatable {
    var tag = "", server = "", uuid = "", flow = "", security = "", sni = ""
    var pbk = "", sid = "", fp = "", net = "", path = "", hostHeader = "", service = ""
    var mode = ""
    var kind = "vless"  // vless | hysteria2
    var password = ""
    var pinned = false
    var port = 0
}

let ruTagRegex = try! NSRegularExpression(pattern: "(^|[-_ ])RU([-_ ]|$)", options: [.caseInsensitive])

func isRUTag(_ tag: String) -> Bool {
    ruTagRegex.firstMatch(in: tag, range: NSRange(tag.startIndex..., in: tag)) != nil
}

func parseVless(_ link: String, existing: inout Set<String>, skipRU: Bool) -> Channel? {
    guard link.hasPrefix("vless://"), let comp = URLComponents(string: link),
          let host = comp.host, !host.isEmpty, let port = comp.port,
          let uuid = comp.user, !uuid.isEmpty else { return nil }
    var q: [String: String] = [:]
    for item in comp.queryItems ?? [] { q[item.name] = item.value ?? "" }
    let sec = (q["security"] ?? "none").lowercased()
    guard sec == "tls" || sec == "reality" else { return nil }
    if sec == "reality" && (q["pbk"] ?? "").isEmpty { return nil }

    var c = Channel()
    c.server = host
    c.port = port
    c.uuid = uuid
    c.security = sec
    let rawFlow = q["flow"] ?? ""
    c.flow = rawFlow.hasPrefix("xtls-rprx-vision") ? "xtls-rprx-vision" : ""
    c.sni = q["sni"] ?? ""
    c.pbk = q["pbk"] ?? ""
    c.sid = q["sid"] ?? ""
    let knownFP: Set<String> = ["chrome", "firefox", "edge", "safari", "360", "qq",
                                "ios", "android", "random", "randomized"]
    let fp = (q["fp"] ?? "").lowercased()
    if knownFP.contains(fp) { c.fp = fp }
    else if fp == "unsafe" || fp == "none" { c.fp = "chrome" }
    else { c.fp = "" }
    c.net = (q["type"] ?? "tcp").lowercased()
    if c.net == "raw" || c.net == "tcp" { c.net = "tcp" }
    else if c.net == "httpupgrade" || c.net == "http_upgrade" { c.net = "httpupgrade" }
    else if c.net == "splithttp" { c.net = "xhttp" }
    else if c.net == "ws" || c.net == "grpc" || c.net == "xhttp" { /* ok */ }
    else { return nil }

    c.path = q["path"] ?? ""
    c.hostHeader = q["host"] ?? ""
    c.service = q["serviceName"] ?? ""
    c.mode = q["mode"] ?? ""
    if c.net == "xhttp" && c.mode.isEmpty { c.mode = "auto" }

    var tag = (comp.fragment ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    if tag.isEmpty { tag = "\(host):\(port)" }
    tag = tag.removingPercentEncoding ?? tag
    tag = tag.trimmingCharacters(in: .whitespacesAndNewlines)
    tag = tag.replacingOccurrences(of: "\"", with: "")
    if skipRU && isRUTag(tag) { return nil }
    var unique = tag
    var n = 2
    while existing.contains(unique) { unique = "\(tag)-\(n)"; n += 1 }
    existing.insert(unique)
    c.tag = unique
    c.kind = "vless"
    return c
}

func parseHysteria2(_ link: String, existing: inout Set<String>, skipRU: Bool) -> Channel? {
    guard link.hasPrefix("hysteria2://") || link.hasPrefix("hy2://") else { return nil }
    let normalized = link.replacingOccurrences(of: "hy2://", with: "hysteria2://")
    guard let comp = URLComponents(string: normalized),
          let host = comp.host, !host.isEmpty else { return nil }
    let port = comp.port ?? 443
    let password = comp.user ?? ""
    guard !password.isEmpty else { return nil }
    var q: [String: String] = [:]
    for item in comp.queryItems ?? [] { q[item.name] = item.value ?? "" }

    var c = Channel()
    c.kind = "hysteria2"
    c.net = "hysteria2"
    c.server = host
    c.port = port
    c.password = password
    c.uuid = password
    c.sni = q["sni"] ?? host
    c.security = "tls"
    c.mode = (q["insecure"] == "1" || q["insecure"] == "true") ? "insecure" : ""

    var tag = (comp.fragment ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    if tag.isEmpty { tag = "hy2-\(host):\(port)" }
    tag = tag.removingPercentEncoding ?? tag
    tag = tag.trimmingCharacters(in: .whitespacesAndNewlines)
    tag = tag.replacingOccurrences(of: "\"", with: "")
    if skipRU && isRUTag(tag) { return nil }
    var unique = tag
    var n = 2
    while existing.contains(unique) { unique = "\(tag)-\(n)"; n += 1 }
    existing.insert(unique)
    c.tag = unique
    return c
}

func parseAnyLink(_ link: String, existing: inout Set<String>, skipRU: Bool) -> Channel? {
    let t = link.trimmingCharacters(in: .whitespacesAndNewlines)
    if t.hasPrefix("vless://") { return parseVless(t, existing: &existing, skipRU: skipRU) }
    if t.hasPrefix("hysteria2://") || t.hasPrefix("hy2://") {
        return parseHysteria2(t, existing: &existing, skipRU: skipRU)
    }
    return nil
}

/// Выбор канала без джиттер-переключений: пока текущий `sticky` жив, выходной IP не меняется.
func pickStickyChannel(selected: String, sticky: String, channels: [Channel],
                       delays: [String: Int], autoNow: String = "",
                       deadTags: Set<String> = []) -> String {
    let validTags = Set(channels.map { $0.tag })
    if selected != "auto" && validTags.contains(selected) {
        return selected
    }
    if !sticky.isEmpty && validTags.contains(sticky) && !deadTags.contains(sticky) {
        if delays.isEmpty || (delays[sticky] ?? 0) > 0 {
            return sticky
        }
    }
    let candidates = channels.compactMap { c -> (String, Int)? in
        guard !deadTags.contains(c.tag), let ms = delays[c.tag], ms > 0 else { return nil }
        let score = c.pinned ? max(1, ms - 150) : ms
        return (c.tag, score)
    }
    if let best = candidates.min(by: { $0.1 < $1.1 }) {
        return best.0
    }
    if !autoNow.isEmpty && validTags.contains(autoNow) && !deadTags.contains(autoNow) {
        return autoNow
    }
    return "auto"
}

// ---------------------------------------------------------------- helpers

@discardableResult
func run(_ cmd: String, _ args: [String], timeout: TimeInterval = 30) -> String {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: cmd)
    p.arguments = args
    let pipe = Pipe()
    p.standardOutput = pipe
    p.standardError = pipe
    do { try p.run() } catch { return "" }
    let deadline = Date().addingTimeInterval(timeout)
    while p.isRunning && Date() < deadline { usleep(50_000) }
    if p.isRunning { p.terminate() }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    return String(data: data, encoding: .utf8) ?? ""
}

/// URLSession без системного SOCKS (для localhost API).
let directSession: URLSession = {
    let cfg = URLSessionConfiguration.ephemeral
    cfg.timeoutIntervalForRequest = 35
    cfg.timeoutIntervalForResource = 60
    cfg.connectionProxyDictionary = [:]
    return URLSession(configuration: cfg)
}()

/// Скачать URL минуя системный SOCKS.
func httpGet(_ urlString: String, timeout: TimeInterval = 20, headers: [String: String] = [:]) -> Data? {
    let tmp = supportDir.appendingPathComponent("fetch-\(UUID().uuidString).tmp")
    defer { try? FileManager.default.removeItem(at: tmp) }
    var args = [
        "-fsSL", "-m", "\(max(1, Int(timeout)))",
        "--noproxy", "*",
        "-o", tmp.path,
        "-w", "%{http_code}",
    ]
    for (k, v) in headers {
        args += ["-H", "\(k): \(v)"]
    }
    args.append(urlString)
    let code = run("/usr/bin/curl", args, timeout: timeout + 5)
        .trimmingCharacters(in: .whitespacesAndNewlines)
    guard code.hasPrefix("2"),
          let data = try? Data(contentsOf: tmp), !data.isEmpty else {
        if !code.isEmpty && code != "000" {
            log("httpGet \(urlString.prefix(60))… → HTTP \(code)")
        }
        return nil
    }
    return data
}

func shouldPreserveCachedChannels(fetchFailures: Int, parsedCount: Int, cachedCount: Int) -> Bool {
    cachedCount > 0 && (fetchFailures > 0 || parsedCount == 0)
}

func fetchSubscription(_ urlString: String) -> [String]? {
    guard let data = httpGet(urlString, timeout: 30),
          var text = String(data: data, encoding: .utf8) else { return nil }
    if !text.contains("://") {
        var b = text.filter { !$0.isWhitespace }
        while b.count % 4 != 0 { b += "=" }
        if let d = Data(base64Encoded: b), let t = String(data: d, encoding: .utf8) { text = t }
    }
    return text.split(whereSeparator: \.isNewline)
        .map { $0.trimmingCharacters(in: .whitespaces) }
        .filter { $0.hasPrefix("vless://") || $0.hasPrefix("hysteria2://") || $0.hasPrefix("hy2://") }
}
