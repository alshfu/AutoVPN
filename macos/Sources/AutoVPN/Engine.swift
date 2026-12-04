import Foundation
import Network

let MAIN_PROXY_PORT = 2080
let MAIN_API_PORT = 9092
/// Лимит для связки Xray(socks на канал)+sing-box. 2000 ломает xray; V2Box держит список целиком в UI.
let MAX_CHANNELS = 600
/// локальные SOCKS Xray на канал (sing-box urltest → эти порты)
let MAIN_XRAY_PORT_BASE = 12000

struct EngineSnapshot {
    var running = false
    var busy = ""
    var lastError = ""
    var externalIP = ""
    var selected = "auto"
    var now = ""
    var failCount = 0
    var delays: [String: Int] = [:]
    var channelTags: [String] = []
    var subs: [SubEntry] = []
    var systemProxyOn = false
    var skipRU = true
    var tunnelMode = "tun"
    var shadowMode = false
    /// чужой VPN перехватывает default route (V2Box / v2RayTun / …)
    var vpnConflict = ""
}

/// Принцип: подписка -> Xray (все VLESS/xhttp как V2Box) -> sing-box urltest/TUN -> самолечение.
final class Engine {
    static let shared = Engine()
    let q = DispatchQueue(label: "autovpn.engine")
    let probeOnly: Bool
    private var shadowEnabled: Bool { !probeOnly && settings.shadowMode }
    private var apiPort: Int { probeOnly ? 9093 : MAIN_API_PORT }
    private var proxyPort: Int { probeOnly ? 2081 : MAIN_PROXY_PORT }
    private var xrayPortBase: Int { probeOnly ? 13000 : MAIN_XRAY_PORT_BASE }
    private var storageDir: URL {
        probeOnly ? supportDir.appendingPathComponent("shadow") : supportDir
    }

    var settings = Settings.load()
    var channels: [Channel] = []
    var delays: [String: Int] = [:]      // tag -> мс (живые после последней проверки)
    var selected = "auto"                 // что выбрано в селекторе
    var running = false
    var busy = ""                        // "обновляю подписку" и т.п.
    var externalIP = ""
    var lastError = ""
    var failCount = 0
    var lastSubRefresh = Date.distantPast
    var now = ""                         // канал, который реально выбран сейчас
    var onChange: ((EngineSnapshot) -> Void)?  // дернуть UI (вызывается на main)

    private var proc: Process?           // sing-box (urltest / TUN / mixed)
    private var xrayProc: Process?       // Xray (реальные VLESS-исходящие)
    private var expectStop = false
    /// Первый живой канал — через него меряем остальные (как V2Box через свой туннель).
    private var hopTag = ""
    /// После сбоя TUN не долбим пароль/демон в цикле рестартов.
    private var forceSocks = false
    private var pathMonitor: NWPathMonitor?
    private var lastPathKey = ""

    init(probeOnly: Bool = false) {
        self.probeOnly = probeOnly
        if probeOnly {
            settings.tunnelMode = "socks"
            settings.systemProxyOn = false
            settings.selectedTag = "auto"
            settings.stickyTag = ""
            settings.apiSecret = UUID().uuidString
            forceSocks = true
            try? FileManager.default.createDirectory(at: storageDir, withIntermediateDirectories: true)
        }
        selected = settings.selectedTag
        if let d = try? Data(contentsOf: storageDir.appendingPathComponent("channels.json")),
           let c = try? JSONDecoder().decode([Channel].self, from: d) {
            channels = c
        }
    }

    func startNetworkMonitor() {
        q.async {
            guard self.pathMonitor == nil else { return }
            let mon = NWPathMonitor()
            mon.pathUpdateHandler = { [weak self] path in
                guard let self else { return }
                let ifs = path.availableInterfaces.map { $0.name }.joined(separator: ",")
                let key = "\(path.status):\(ifs)"
                guard key != self.lastPathKey else { return }
                let prev = self.lastPathKey
                self.lastPathKey = key
                guard !prev.isEmpty, self.running, path.status == .satisfied else { return }
                log("сеть изменилась (\(ifs)) — проверяю туннель")
                self.q.asyncAfter(deadline: .now() + 2) { self.healthTick() }
            }
            mon.start(queue: self.q)
            self.pathMonitor = mon
        }
    }

    func handleWake() {
        q.async {
            if self.shadowEnabled {
                if !self.running { self.startLocked() }
                ShadowController.shared.tick(settings: self.settings, channels: self.channels)
                self.changed(); return
            }
            guard self.running else { return }
            log("пробуждение macOS — проверяю процессы и связь")
            self.failCount = 0
            let scfg = self.storageDir.appendingPathComponent("singbox.json").path
            let sbAlive = (self.settings.tunnelMode == "tun" && !self.forceSocks && !self.probeOnly)
                ? PrivilegedRun.isOurSingboxRunning(config: scfg)
                : (self.proc?.isRunning == true)
            let xrAlive = self.vlessChannels.isEmpty || (self.xrayProc?.isRunning == true)
            if !sbAlive || !xrAlive {
                self.startLocked()
                self.changed()
                self.q.asyncAfter(deadline: .now() + 2) { self.probeLocked() }
            } else {
                self.healthTick()
            }
        }
    }

    func snapshot() -> EngineSnapshot {
        var s = EngineSnapshot()
        s.running = running; s.busy = busy; s.lastError = lastError
        s.externalIP = externalIP; s.selected = selected; s.now = now
        s.failCount = failCount; s.delays = delays
        s.channelTags = channels.map { $0.tag }
        s.subs = settings.subscriptions
        s.systemProxyOn = settings.systemProxyOn
        s.skipRU = settings.skipRU
        s.tunnelMode = settings.tunnelMode
        s.shadowMode = settings.shadowMode && !probeOnly
        s.vpnConflict = SystemProxy.conflictingVPN() ?? ""
        return s
    }

    /// только из q
    private func changed() {
        var s = snapshot()
        if !probeOnly && settings.shadowMode {
            let shadow = ShadowController.shared.snapshot()
            s.running = shadow.running; s.busy = shadow.busy; s.lastError = shadow.lastError
            s.failCount = shadow.failCount; s.delays = shadow.delays
            s.channelTags = shadow.channelTags; s.selected = shadow.selected; s.now = shadow.now
            s.externalIP = ""; s.systemProxyOn = false; s.tunnelMode = "socks"
            s.shadowMode = true
        }
        DispatchQueue.main.async { self.onChange?(s) }
    }

    func poke() { q.async { self.changed() } }

    func reportError(_ msg: String) {
        q.async {
            self.lastError = msg
            self.changed()
        }
    }

    private func saveSettings() {
        if !probeOnly {
            settings.save()
            return
        }
        if let d = try? JSONEncoder().encode(settings) {
            try? d.write(to: storageDir.appendingPathComponent("settings.json"))
        }
    }

    private func saveChannels() {
        if let d = try? JSONEncoder().encode(channels) {
            try? d.write(to: storageDir.appendingPathComponent("channels.json"))
        }
    }

    // ------------------------------------------------------------ sing-box

    private var singboxPath: String? {
        var candidates: [String] = []
        // 1) рядом с AutoVPN внутри .app (бандл)
        if let exe = Bundle.main.executableURL {
            candidates.append(exe.deletingLastPathComponent().appendingPathComponent("sing-box").path)
        }
        // 2) системный (brew) — для разработки из исходников
        candidates += [
            "/opt/homebrew/bin/sing-box",
            "/opt/homebrew/opt/sing-box/bin/sing-box",
            "/usr/local/bin/sing-box",
        ]
        guard let path = candidates.first(where: { FileManager.default.fileExists(atPath: $0) }) else {
            return nil
        }
        // GitHub zip → Gatekeeper вешает quarantine на вложенный бинарник
        clearQuarantine(path)
        return path
    }

    private func clearQuarantine(_ path: String) {
        let url = URL(fileURLWithPath: path)
        let values = try? url.resourceValues(forKeys: [.quarantinePropertiesKey])
        if values?.quarantineProperties != nil {
            var mutable = url
            try? mutable.setResourceValues({
                var v = URLResourceValues()
                v.quarantineProperties = nil
                return v
            }())
            log("снял quarantine с \(path)")
        }
        // на всякий: xattr (resourceValues иногда не снимает со всех флагов)
        _ = run("/usr/bin/xattr", ["-d", "com.apple.quarantine", path], timeout: 3)
        let bundlePath = Bundle.main.bundleURL.path
        if bundlePath.hasSuffix(".app") {
            _ = run("/usr/bin/xattr", ["-dr", "com.apple.quarantine", bundlePath], timeout: 5)
        }
    }

    private var xrayPath: String? {
        var candidates: [String] = []
        if let exe = Bundle.main.executableURL {
            candidates.append(exe.deletingLastPathComponent().appendingPathComponent("xray").path)
        }
        candidates += ["/opt/homebrew/bin/xray", "/usr/local/bin/xray"]
        guard let path = candidates.first(where: { FileManager.default.fileExists(atPath: $0) }) else {
            return nil
        }
        clearQuarantine(path)
        return path
    }

    private func xrayPort(_ index: Int) -> Int { xrayPortBase + index }

    /// Исходящий VLESS для Xray (включая xhttp — как V2Box).
    private func xrayOutbound(_ c: Channel, interface: String) -> [String: Any] {
        var user: [String: Any] = ["id": c.uuid, "encryption": "none"]
        if c.flow.hasPrefix("xtls-rprx-vision") { user["flow"] = "xtls-rprx-vision" }
        var stream: [String: Any] = [:]
        let net = c.net.isEmpty ? "tcp" : c.net
        stream["network"] = net == "httpupgrade" ? "httpupgrade" : net
        if c.security == "reality" {
            stream["security"] = "reality"
            var rs: [String: Any] = ["publicKey": c.pbk]
            if !c.sid.isEmpty { rs["shortId"] = c.sid }
            if !c.sni.isEmpty { rs["serverName"] = c.sni }
            var fp = c.fp; if fp.isEmpty { fp = "chrome" }
            rs["fingerprint"] = fp
            stream["realitySettings"] = rs
        } else if c.security == "tls" {
            stream["security"] = "tls"
            var tls: [String: Any] = [:]
            if !c.sni.isEmpty { tls["serverName"] = c.sni }
            var fp = c.fp; if fp.isEmpty { fp = "chrome" }
            tls["fingerprint"] = fp
            stream["tlsSettings"] = tls
        }
        if net == "ws" {
            var ws: [String: Any] = [:]
            if !c.path.isEmpty { ws["path"] = c.path }
            if !c.hostHeader.isEmpty { ws["host"] = c.hostHeader }
            stream["wsSettings"] = ws
        } else if net == "grpc" {
            var g: [String: Any] = [:]
            if !c.service.isEmpty { g["serviceName"] = c.service }
            stream["grpcSettings"] = g
        } else if net == "httpupgrade" {
            var h: [String: Any] = [:]
            if !c.path.isEmpty { h["path"] = c.path }
            if !c.hostHeader.isEmpty { h["host"] = c.hostHeader }
            stream["httpupgradeSettings"] = h
        } else if net == "xhttp" {
            var x: [String: Any] = ["mode": c.mode.isEmpty ? "auto" : c.mode]
            if !c.path.isEmpty { x["path"] = c.path }
            if !c.hostHeader.isEmpty { x["host"] = c.hostHeader }
            stream["xhttpSettings"] = x
        }
        var sockopt = stream["sockopt"] as? [String: Any] ?? [:]
        if !interface.isEmpty { sockopt["interface"] = interface }
        // Цепочка: остальные каналы выходят через hop (второй замер ≈ V2Box), только если hop есть в Xray.
        if !hopTag.isEmpty && c.tag != hopTag && vlessChannels.contains(where: { $0.tag == hopTag }) {
            sockopt["dialerProxy"] = hopTag
        }
        if !sockopt.isEmpty { stream["sockopt"] = sockopt }
        return [
            "protocol": "vless", "tag": c.tag,
            "settings": ["vnext": [["address": c.server, "port": c.port, "users": [user]]]],
            "streamSettings": stream,
        ]
    }

    private var vlessChannels: [Channel] { channels.filter { $0.kind != "hysteria2" && $0.net != "hysteria2" } }

    private func writeXrayConfig() -> URL? {
        let vless = vlessChannels
        // Xray нужен только если есть VLESS; HY2 идёт напрямую в sing-box
        if vless.isEmpty {
            let url = storageDir.appendingPathComponent("xray.json")
            try? Data("{}".utf8).write(to: url)
            return url
        }
        var outboundInterface = ""
        if settings.tunnelMode == "tun" && !forceSocks && !probeOnly {
            // Xray — отдельный процесс: без привязки его исходящий трафик снова попадает в наш TUN.
            let route = run("/sbin/route", ["-n", "get", "default"], timeout: 5)
            if let line = route.split(whereSeparator: \.isNewline).first(where: { $0.contains("interface:") }),
               let dev = line.split(separator: ":").last.map({ $0.trimmingCharacters(in: .whitespaces) }),
               dev.hasPrefix("en") {
                outboundInterface = dev
            }
        }
        var inbounds: [[String: Any]] = []
        var rules: [[String: Any]] = []
        for (i, c) in vless.enumerated() {
            let port = xrayPort(i)
            let inTag = "in-\(port)"
            inbounds.append([
                "listen": "127.0.0.1", "port": port, "protocol": "socks", "tag": inTag,
                "settings": ["udp": true, "auth": "noauth"],
                "sniffing": ["enabled": true, "destOverride": ["http", "tls", "quic"]],
            ])
            rules.append(["type": "field", "inboundTag": [inTag], "outboundTag": c.tag])
        }
        let cfg: [String: Any] = [
            "log": ["loglevel": "warning", "access": "none",
                    "error": storageDir.appendingPathComponent("xray.log").path],
            "inbounds": inbounds,
            "outbounds": vless.map { xrayOutbound($0, interface: outboundInterface) } + [
                ["protocol": "freedom", "tag": "direct"],
                ["protocol": "blackhole", "tag": "block"],
            ],
            "routing": ["domainStrategy": "AsIs", "rules": rules],
        ]
        let url = storageDir.appendingPathComponent("xray.json")
        guard let d = try? JSONSerialization.data(withJSONObject: cfg, options: [.prettyPrinted, .sortedKeys])
        else { return nil }
        try? d.write(to: url)
        return url
    }

    /// sing-box SOCKS → локальный Xray для VLESS.
    private func socksOutbound(_ c: Channel, index: Int) -> [String: Any] {
        ["type": "socks", "tag": c.tag, "server": "127.0.0.1",
         "server_port": xrayPort(index), "version": "5"]
    }

    private func hysteria2Outbound(_ c: Channel) -> [String: Any] {
        var o: [String: Any] = [
            "type": "hysteria2", "tag": c.tag,
            "server": c.server, "server_port": c.port,
            "password": c.password.isEmpty ? c.uuid : c.password,
        ]
        var tls: [String: Any] = ["enabled": true]
        if !c.sni.isEmpty { tls["server_name"] = c.sni }
        if c.mode == "insecure" { tls["insecure"] = true }
        o["tls"] = tls
        return o
    }

    /// RFC1918 + текущая LAN /24 — чтобы SSH/роутер не уходили в TUN.
    private func routeExcludeAddresses() -> [String] {
        var ex: [String] = [
            "10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16",
            "127.0.0.0/8", "169.254.0.0/16", "224.0.0.0/4", "255.255.255.255/32",
        ]
        for dev in ["en0", "en1"] {
            let ip = run("/usr/sbin/ipconfig", ["getifaddr", dev], timeout: 2)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let parts = ip.split(separator: ".")
            if parts.count == 4 {
                ex.append("\(parts[0]).\(parts[1]).\(parts[2]).0/24")
            }
        }
        return Array(Set(ex)).sorted()
    }

    private func writeConfig() -> URL? {
        let tags = channels.map { $0.tag }
        guard !tags.isEmpty else { return nil }
        let useTun = settings.tunnelMode == "tun" && !forceSocks && !probeOnly
        var inbounds: [[String: Any]] = [
            ["type": "mixed", "tag": "in", "listen": "127.0.0.1", "listen_port": proxyPort],
        ]
        if useTun {
            inbounds.insert([
                "type": "tun", "tag": "tun-in",
                "address": ["198.18.0.1/30"],
                "mtu": 1420,
                "auto_route": true,
                "strict_route": false,
                "stack": "system",
                "route_exclude_address": routeExcludeAddresses(),
            ], at: 0)
        }
        var outs: [[String: Any]] = []
        var vlessIdx = 0
        for c in channels {
            if c.kind == "hysteria2" || c.net == "hysteria2" {
                outs.append(hysteria2Outbound(c))
            } else {
                outs.append(socksOutbound(c, index: vlessIdx))
                vlessIdx += 1
            }
        }
        let validTags = Set(tags)
        let defaultTag: String = {
            if settings.selectedTag != "auto" && validTags.contains(settings.selectedTag) {
                return settings.selectedTag
            }
            if !settings.stickyTag.isEmpty && validTags.contains(settings.stickyTag) {
                return settings.stickyTag
            }
            return "auto"
        }()
        let cfg: [String: Any] = [
            "log": ["level": "warn"],
            "experimental": [
                "clash_api": ["external_controller": "127.0.0.1:\(apiPort)", "secret": settings.apiSecret],
                "cache_file": ["enabled": true,
                               "path": storageDir.appendingPathComponent("cache.db").path],
            ],
            "inbounds": inbounds,
            "outbounds": [
                ["type": "selector", "tag": "proxy", "outbounds": ["auto"] + tags,
                 "default": defaultTag] as [String: Any],
                ["type": "urltest", "tag": "auto", "outbounds": tags,
                 "url": "https://www.gstatic.com/generate_204", "interval": "3m",
                 "tolerance": 100] as [String: Any],
                ["type": "direct", "tag": "direct"],
            ] + outs,
            "route": [
                "final": "proxy",
                "auto_detect_interface": true,
                // DNS не должен рекурсивно проходить связку sing-box → Xray → TUN.
                "rules": [
                    ["port": [53], "outbound": "direct"],
                    ["ip_is_private": true, "outbound": "direct"],
                ],
            ] as [String: Any],
        ]
        let url = storageDir.appendingPathComponent("singbox.json")
        guard let d = try? JSONSerialization.data(withJSONObject: cfg, options: [.prettyPrinted, .sortedKeys])
        else { return nil }
        try? d.write(to: url)
        return url
    }

    /// только из q
    private func startLocked() {
        guard let sbin = singboxPath else {
            lastError = "sing-box не найден — пересобери приложение (scripts/build-app.sh)"
            return
        }
        if !hopTag.isEmpty && !vlessChannels.contains(where: { $0.tag == hopTag }) {
            hopTag = ""
        }
        guard let scfg = writeConfig() else { lastError = "нет каналов — добавь подписку"; return }
        let needXray = !vlessChannels.isEmpty
        var xcfg: URL?
        if needXray {
            guard let xbin = xrayPath else {
                lastError = "xray не найден — пересобери (scripts/build-app.sh)"
                return
            }
            guard let xc = writeXrayConfig() else { lastError = "нет каналов"; return }
            xcfg = xc
            let xt = Process()
            xt.executableURL = URL(fileURLWithPath: xbin)
            xt.arguments = ["run", "-test", "-config", xc.path]
            let xp = Pipe(); xt.standardOutput = xp; xt.standardError = xp
            do { try xt.run() } catch {
                lastError = "xray test: \(error.localizedDescription)"; log(lastError); return
            }
            xt.waitUntilExit()
            let xout = String(data: xp.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            if xt.terminationStatus != 0 {
                lastError = "xray конфиг (код \(xt.terminationStatus)): \(xout.suffix(200))"
                log(lastError); return
            }
        }
        let scheck = run(sbin, ["check", "-c", scfg.path])
        if !scheck.isEmpty {
            lastError = "sing-box конфиг: \(scheck.prefix(200))"
            log(lastError); return
        }

        stopLocked()
        expectStop = false
        let validTags = Set(channels.map { $0.tag })
        selected = (settings.selectedTag != "auto" && validTags.contains(settings.selectedTag))
            ? settings.selectedTag : "auto"
        if needXray, let xbin = xrayPath, let xc = xcfg {
            busy = "запускаю Xray…"; changed()
            if !startXrayProcess(bin: xbin, cfg: xc) {
                busy = ""; return
            }
            usleep(400_000)
        }

        let logFile = storageDir.appendingPathComponent("singbox.log")
        FileManager.default.createFile(atPath: logFile.path, contents: nil)
        busy = ""

        if settings.tunnelMode == "tun" && !forceSocks && !probeOnly {
            if !PrivilegedRun.isDaemonInstalled() {
                busy = "установка TUN-демона (пароль один раз)…"; changed()
            } else {
                busy = "поднимаю TUN…"; changed()
            }
            let r = PrivilegedRun.startSingbox(bin: sbin, config: scfg.path, logFile: logFile.path)
            busy = ""
            if !r.ok {
                lastError = "TUN: \(r.error) — работаю в SOCKS"
                log("TUN start failed: \(r.error)")
                forceSocks = true
                settings.tunnelMode = "socks"
                saveSettings()
                guard let socksCfg = writeConfig() else { return }
                startSingboxProcess(bin: sbin, cfg: socksCfg, logFile: logFile)
                return
            }
            proc = nil
            running = true
            lastError = ""
            log("Xray+\(channels.count) каналов, sing-box TUN (daemon)")
            if settings.systemProxyOn {
                settings.systemProxyOn = false
                saveSettings()
                DispatchQueue.global().async { _ = SystemProxy.set(on: false) }
            }
            return
        }

        startSingboxProcess(bin: sbin, cfg: scfg, logFile: logFile)
    }

    private func startXrayProcess(bin: String, cfg: URL) -> Bool {
        run("/usr/bin/pkill", ["-f", "xray run -config \(cfg.path)"], timeout: 5)
        usleep(200_000)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: bin)
        p.arguments = ["run", "-config", cfg.path]
        let logFile = storageDir.appendingPathComponent("xray.log")
        FileManager.default.createFile(atPath: logFile.path, contents: nil)
        if let h = try? FileHandle(forWritingTo: logFile) { p.standardOutput = h; p.standardError = h }
        p.terminationHandler = { [weak self] dead in
            guard let self else { return }
            self.q.async {
                guard self.xrayProc === dead else { return }
                self.running = false
                if !self.expectStop {
                    self.lastError = "xray упал (код \(dead.terminationStatus)) — перезапускаю"
                    log(self.lastError)
                    self.q.asyncAfter(deadline: .now() + 2) {
                        if self.xrayProc === dead { self.startLocked(); self.changed() }
                    }
                }
                self.changed()
            }
        }
        do {
            try p.run()
            xrayProc = p
            log("xray запущен, каналов: \(channels.count)")
            return true
        } catch {
            lastError = "не удалось запустить xray: \(error.localizedDescription)"
            log(lastError)
            return false
        }
    }

    private func startSingboxProcess(bin: String, cfg: URL, logFile: URL) {
        run("/usr/bin/pkill", ["-f", "sing-box run -c \(cfg.path)"], timeout: 5)
        usleep(300_000)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: bin)
        p.arguments = ["run", "-c", cfg.path, "--disable-color"]
        if let h = try? FileHandle(forWritingTo: logFile) { p.standardOutput = h; p.standardError = h }
        p.terminationHandler = { [weak self] dead in
            guard let self else { return }
            self.q.async {
                guard self.proc === dead else { return }
                self.running = false
                if !self.expectStop {
                    self.lastError = "sing-box упал (код \(dead.terminationStatus)) — перезапускаю"
                    log(self.lastError)
                    self.q.asyncAfter(deadline: .now() + 2) {
                        if self.proc === dead { self.startLocked(); self.changed() }
                    }
                }
                self.changed()
            }
        }
        do {
            try p.run()
            proc = p
            running = true
            lastError = ""
            log("sing-box + Xray SOCKS, каналов: \(channels.count)")
        } catch {
            lastError = "не удалось запустить sing-box: \(error.localizedDescription)"
            log(lastError)
        }
    }

    private func stopLocked() {
        expectStop = true
        let scfg = storageDir.appendingPathComponent("singbox.json").path
        let xcfg = storageDir.appendingPathComponent("xray.json").path
        if !probeOnly && PrivilegedRun.isOurSingboxRunning(config: scfg) {
            PrivilegedRun.stopSingbox(config: scfg)
        }
        proc?.terminationHandler = nil
        proc?.terminate()
        proc = nil
        run("/usr/bin/pkill", ["-f", "sing-box run -c \(scfg)"], timeout: 5)
        xrayProc?.terminationHandler = nil
        xrayProc?.terminate()
        xrayProc = nil
        run("/usr/bin/pkill", ["-f", "xray run -config \(xcfg)"], timeout: 5)
        running = false
        externalIP = ""
        now = ""
    }

    func connect() {
        q.async {
            if self.shadowEnabled {
                if !self.running { self.startLocked() }
                ShadowController.shared.start(settings: self.settings, channels: self.channels, refresh: true)
            } else {
                self.startLocked()
            }
            self.changed()
            if !self.shadowEnabled { self.checkIP() }
        }
    }

    func disconnect() {
        q.async {
            self.stopLocked()
            if self.shadowEnabled { ShadowController.shared.stop() }
            if self.settings.systemProxyOn {
                self.settings.systemProxyOn = false
                self.saveSettings()
                DispatchQueue.global().async { _ = SystemProxy.set(on: false) }
            }
            self.changed()
        }
    }

    func setShadowMode(_ on: Bool) {
        q.async {
            guard !self.probeOnly, self.settings.shadowMode != on else { return }
            if on {
                self.settings.shadowMode = true
                self.saveSettings()
                if !self.running { self.startLocked() }
                ShadowController.shared.start(settings: self.settings, channels: self.channels, refresh: true)
                self.changed()
            } else {
                self.activateFromShadow()
            }
        }
    }

    private func activateFromShadow(tag: String? = nil, mode: String? = nil) {
        let shadow = ShadowController.shared
        guard !shadow.channels.isEmpty else {
            self.lastError = "теневой запас ещё проверяется"
            self.changed(); return
        }
        self.channels = shadow.channels
        self.delays = shadow.delays
        self.hopTag = ""
        if let mode { self.settings.tunnelMode = mode }
        if let tag {
            self.settings.selectedTag = tag
            self.settings.stickyTag = tag == "auto" ? shadow.stickyTag : tag
        } else if shadow.channels.contains(where: { $0.tag == shadow.now }) {
            self.settings.selectedTag = shadow.now
            self.settings.stickyTag = shadow.now
        }
        self.settings.shadowMode = false
        self.forceSocks = false
        self.saveSettings()
        shadow.stop()
        self.startLocked()
        self.checkIP()
        self.changed()
    }

    func setTunnelMode(_ mode: String) {
        q.async {
            let m = (mode == "socks") ? "socks" : "tun"
            if self.shadowEnabled {
                self.activateFromShadow(mode: m)
                return
            }
            guard self.settings.tunnelMode != m || (m == "tun" && self.forceSocks) else { return }
            let was = self.running
            if was { self.stopLocked() }
            self.settings.tunnelMode = m
            self.forceSocks = false  // пользователь явно выбрал — пробуем снова
            self.saveSettings()
            log("режим туннеля: \(m)")
            if was { self.startLocked() }
            self.changed()
        }
    }

    // ------------------------------------------------------------ clash API

    private func api(_ method: String, _ path: String, body: [String: Any]? = nil,
                     timeout: TimeInterval = 10) -> Data? {
        guard let url = URL(string: "http://127.0.0.1:\(apiPort)\(path)") else { return nil }
        var req = URLRequest(url: url, timeoutInterval: timeout)
        req.httpMethod = method
        req.setValue("Bearer \(settings.apiSecret)", forHTTPHeaderField: "Authorization")
        if let body { req.httpBody = try? JSONSerialization.data(withJSONObject: body) }
        var result: Data?
        let sem = DispatchSemaphore(value: 0)
        // localhost API — тоже через directSession, чтобы системный SOCKS не мешал
        directSession.dataTask(with: req) { data, resp, _ in
            if let r = resp as? HTTPURLResponse, (200..<300).contains(r.statusCode) { result = data ?? Data() }
            sem.signal()
        }.resume()
        _ = sem.wait(timeout: .now() + timeout + 5)
        return result
    }

    func select(_ tag: String) {
        q.async {
            if self.shadowEnabled {
                self.activateFromShadow(tag: tag)
                return
            }
            self.settings.selectedTag = tag
            if tag != "auto" { self.settings.stickyTag = tag }
            self.saveSettings()
            let target = (tag == "auto")
                ? pickStickyChannel(selected: "auto", sticky: self.settings.stickyTag,
                                    channels: self.channels, delays: self.delays, autoNow: self.now)
                : tag
            if self.api("PUT", "/proxies/proxy", body: ["name": target]) != nil {
                self.selected = tag
                if tag == "auto" && target != "auto" {
                    self.settings.stickyTag = target
                    self.saveSettings()
                }
                self.externalIP = ""
                self.refreshNowLocked()
                self.changed()
                self.checkIP()
            }
        }
    }

    private func applyStickySelectionLocked(deadTags: Set<String> = []) {
        let chosen = pickStickyChannel(
            selected: settings.selectedTag,
            sticky: settings.stickyTag,
            channels: channels,
            delays: delays,
            autoNow: now,
            deadTags: deadTags
        )
        selected = (settings.selectedTag != "auto" && channels.contains(where: { $0.tag == settings.selectedTag }))
            ? settings.selectedTag : "auto"
        if selected == "auto" {
            let newSticky = (chosen == "auto") ? "" : chosen
            if settings.stickyTag != newSticky {
                settings.stickyTag = newSticky
                saveSettings()
            }
        }
        _ = api("PUT", "/proxies/proxy", body: ["name": chosen])
    }

    // ------------------------------------------------------------ подписка и проверка

    func refreshSubscription(then probeAfter: Bool = true) {
        q.async {
            if self.shadowEnabled {
                ShadowController.shared.refresh(settings: self.settings, channels: self.channels)
                self.changed(); return
            }
            let subs = self.settings.subscriptions.filter { $0.enabled }
            guard !subs.isEmpty else {
                self.lastError = "нет включённых списков — добавь в разделе «Списки»"
                self.changed(); return
            }
            self.lastSubRefresh = Date()
            var tags = Set<String>()
            var parsed: [Channel] = []
            var totalLinks = 0
            var fetchFailures = 0
            for (i, sub) in subs.enumerated() {
                self.busy = "качаю список \(i + 1)/\(subs.count): \(sub.name)…"; self.changed()
                guard let links = fetchSubscription(sub.url) else {
                    fetchFailures += 1
                    log("список '\(sub.name)' не скачан — прежние каналы сохранены")
                    continue
                }
                totalLinks += links.count
                let before = parsed.count
                for l in links {
                    if let c = parseAnyLink(l, existing: &tags, skipRU: self.settings.skipRU) {
                        parsed.append(c)
                    }
                }
                log("список '\(sub.name)': \(links.count) ссылок -> +\(parsed.count - before)")
            }
            self.busy = ""
            if shouldPreserveCachedChannels(fetchFailures: fetchFailures, parsedCount: parsed.count, cachedCount: self.channels.count) {
                self.lastError = "Обновление отменено (ошибок \(fetchFailures)) — сохранены \(self.channels.count) каналов"
                log(self.lastError)
                if !self.running && probeAfter {
                    self.startLocked()
                    self.probeLocked()
                }
                self.changed(); return
            }
            if parsed.isEmpty {
                self.lastError = "в списках не нашлось подходящих ссылок (\(totalLinks) строк)"
                log(self.lastError); self.changed(); return
            }
            // слишком много каналов душат sing-box — равномерная выборка
            if parsed.count > MAX_CHANNELS {
                let step = Double(parsed.count) / Double(MAX_CHANNELS)
                parsed = (0..<MAX_CHANNELS).map { parsed[Int(Double($0) * step)] }
                log("каналов \(tags.count) — взял равномерно \(MAX_CHANNELS)")
            }
            // pinned сохраняем
            let pinned = self.channels.filter { $0.pinned }
            for p in pinned { tags.insert(p.tag) }
            let rest = parsed.filter { ch in !pinned.contains(where: { $0.server == ch.server && $0.port == ch.port }) }
            let nextChannels = pinned + rest
            if self.running && self.channels == nextChannels {
                self.lastError = ""
                log("подписки обновлены: \(totalLinks) ссылок, состав прежний — туннель не перезапускаю")
                if self.probeOnly && probeAfter { self.probeLocked() }
                self.changed(); return
            }
            self.channels = nextChannels
            self.hopTag = ""
            self.delays = [:]
            self.saveChannels()
            self.lastError = ""
            log("итого: \(totalLinks) ссылок -> \(self.channels.count) каналов (pinned \(pinned.count))")
            if self.running || probeAfter { self.startLocked() }
            self.changed()
            if probeAfter { self.probeLocked() }
        }
    }

    // ------------------------------------------------------------ управление списками

    func addPinnedLink(_ rawLink: String) {
        q.async {
            if self.shadowEnabled {
                ShadowController.shared.addPinnedLink(rawLink)
                self.changed(); return
            }
            var existing = Set(self.channels.map { $0.tag })
            guard var ch = parseAnyLink(rawLink, existing: &existing, skipRU: false) else {
                self.lastError = "не удалось разобрать ссылку vless/hy2"
                self.changed()
                return
            }
            ch.pinned = true
            self.channels.removeAll { $0.server == ch.server && $0.port == ch.port && $0.net == ch.net }
            self.channels.insert(ch, at: 0)
            self.hopTag = ""
            self.saveChannels()
            log("добавлен pinned-канал: \(ch.tag)")
            if self.running {
                self.startLocked()
                self.changed()
                self.probeLocked()
            } else {
                self.changed()
            }
        }
    }

    func addSub(name: String, url: String) {
        q.async {
            guard !self.settings.subscriptions.contains(where: { $0.url == url }) else { return }
            self.settings.subscriptions.append(SubEntry(name: name, url: url))
            self.saveSettings()
            self.changed()
            self.refreshSubscription()
        }
    }

    func removeSub(url: String) {
        q.async {
            self.settings.subscriptions.removeAll { $0.url == url }
            self.saveSettings()
            self.changed()
        }
    }

    func toggleSub(url: String) {
        q.async {
            if let i = self.settings.subscriptions.firstIndex(where: { $0.url == url }) {
                self.settings.subscriptions[i].enabled.toggle()
                self.saveSettings()
                self.changed()
            }
        }
    }

    func setSystemProxyFlag(_ on: Bool) {
        q.async {
            if self.shadowEnabled && on {
                self.lastError = "теневой режим не меняет системный прокси — сначала активируйте запас"
                self.changed(); return
            }
            self.settings.systemProxyOn = on
            self.saveSettings()
            self.changed()
        }
    }

    func probe() {
        q.async {
            if self.shadowEnabled {
                ShadowController.shared.start(settings: self.settings, channels: self.channels)
                self.changed()
            } else {
                self.probeLocked()
            }
        }
    }

    /// Замер: фаза1 напрямую → если есть живой, фаза2 через него (dialerProxy), как V2Box.
    private func probeLocked() {
        guard running else { return }
        // Сбросить прошлый hop перед прямым замером фазы 1
        if !hopTag.isEmpty {
            hopTag = ""
            expectStop = true
            xrayProc?.terminationHandler = nil
            xrayProc?.terminate()
            xrayProc = nil
            let xcfgPath = storageDir.appendingPathComponent("xray.json").path
            run("/usr/bin/pkill", ["-f", "xray run -config \(xcfgPath)"], timeout: 5)
            usleep(200_000)
            expectStop = false
            if !vlessChannels.isEmpty, let xbin = xrayPath, let xcfg = writeXrayConfig() {
                _ = startXrayProcess(bin: xbin, cfg: xcfg)
                usleep(400_000)
            }
        }
        // фаза 1 — без hop
        let d1 = runDelayProbe(label: "напрямую")
        delays = d1
        var alive = channels.filter { d1[$0.tag] != nil }
        log("проверка фаза1: живых \(alive.count) из \(channels.count)")

        if let best = alive.filter({ $0.kind != "hysteria2" }).min(by: { (d1[$0.tag] ?? 99999) < (d1[$1.tag] ?? 99999) }) {
            // фаза 2 — остальные через лучший живой
            hopTag = best.tag
            busy = "второй замер через \(best.tag)…"; changed()
            log("hop=\(best.tag) — пересобираю Xray с dialerProxy")
            expectStop = true
            xrayProc?.terminationHandler = nil
            xrayProc?.terminate()
            xrayProc = nil
            let xcfgPath = storageDir.appendingPathComponent("xray.json").path
            run("/usr/bin/pkill", ["-f", "xray run -config \(xcfgPath)"], timeout: 5)
            usleep(300_000)
            expectStop = false
            if let xbin = xrayPath, let xcfg = writeXrayConfig() {
                _ = startXrayProcess(bin: xbin, cfg: xcfg)
                usleep(500_000)
            }
            let d2 = runDelayProbe(label: "через hop")
            // объединяем: прямой hop + всё что открылось через него
            var merged = d1
            for (k, v) in d2 { merged[k] = v }
            delays = merged
            alive = channels.filter { merged[$0.tag] != nil }
            log("проверка фаза2: живых \(alive.count) из \(channels.count) (hop \(best.tag))")
        } else {
            hopTag = ""
        }

        busy = ""
        if alive.isEmpty {
            refreshNowLocked()
            let started = Date()
            let code = run("/usr/bin/curl",
                           ["-s", "-o", "/dev/null", "-w", "%{http_code}", "-m", "8",
                            "-x", "socks5h://127.0.0.1:\(self.proxyPort)",
                            "https://www.gstatic.com/generate_204"], timeout: 12)
            if code == "204", !now.isEmpty, let current = channels.first(where: { $0.tag == now }) {
                delays[now] = max(1, Int(Date().timeIntervalSince(started) * 1000))
                alive = [current]
                log("проверка SOCKS: текущий канал отвечает")
            }
        }
        if alive.isEmpty {
            lastError = "живых 0 из \(channels.count) — с голого ISP не открываются (нужен хотя бы 1 seed)"
            if settings.systemProxyOn {
                settings.systemProxyOn = false
                saveSettings()
                DispatchQueue.global().async { _ = SystemProxy.set(on: false) }
                log("системный прокси выключен: 0 живых")
                lastError += "; СИСТ. ПРОКСИ выкл"
            }
        } else {
            lastError = ""
            applyStickySelectionLocked()
            // чтобы браузер шёл в VPN — включить SOCKS если ещё не TUN
            if (settings.tunnelMode == "socks" || forceSocks) && !probeOnly {
                if !settings.systemProxyOn {
                    settings.systemProxyOn = true
                    saveSettings()
                    DispatchQueue.global().async { _ = SystemProxy.set(on: true) }
                    log("системный прокси включён: живых \(alive.count)")
                }
            }
        }
        refreshNowLocked()
        changed()
        checkIP()
        if !delays.isEmpty && alive.count < settings.minChannels,
           Date().timeIntervalSince(lastSubRefresh) > 600 {
            log("AUTO-HEAL живых \(alive.count) < \(settings.minChannels) — обновляю подписку")
            refreshSubscription()
        }
    }

    private func runDelayProbe(label: String) -> [String: Int] {
        busy = "проверяю (\(label))…"; changed()
        for _ in 0..<20 {
            if api("GET", "/version", timeout: 2) != nil { break }
            usleep(300_000)
        }
        let u = "https%3A%2F%2Fwww.gstatic.com%2Fgenerate_204"
        var pathChars = CharacterSet.urlPathAllowed
        pathChars.remove(charactersIn: "/")
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 7
        cfg.timeoutIntervalForResource = 10
        cfg.connectionProxyDictionary = [:]
        cfg.httpMaximumConnectionsPerHost = 64
        let session = URLSession(configuration: cfg)
        defer { session.invalidateAndCancel() }
        let group = DispatchGroup()
        let lock = NSLock()
        let secret = settings.apiSecret
        var d: [String: Int] = [:]
        for c in channels {
            guard let escaped = c.tag.addingPercentEncoding(withAllowedCharacters: pathChars),
                  let url = URL(string: "http://127.0.0.1:\(apiPort)/proxies/\(escaped)/delay?timeout=5000&url=\(u)") else { continue }
            var req = URLRequest(url: url)
            req.setValue("Bearer \(secret)", forHTTPHeaderField: "Authorization")
            group.enter()
            session.dataTask(with: req) { data, response, _ in
                defer { group.leave() }
                guard let r = response as? HTTPURLResponse, (200..<300).contains(r.statusCode),
                      let data,
                      let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
                var ms = 0
                if let n = obj["delay"] as? Int { ms = n }
                else if let n = obj["delay"] as? Double { ms = Int(n) }
                guard ms > 0 else { return }
                lock.lock()
                d[c.tag] = ms
                lock.unlock()
            }.resume()
        }
        _ = group.wait(timeout: .now() + 70)
        lock.lock()
        let result = d
        lock.unlock()
        busy = "проверяю (\(label))… \(result.count)/\(channels.count)"
        changed()
        return result
    }

    /// только из q: обновить, какой канал реально выбран
    private func refreshNowLocked() {
        if let d = api("GET", "/proxies/proxy", timeout: 5),
           let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
           let p = o["now"] as? String {
            if p != "auto" { now = p; return }
        }
        if let d = api("GET", "/proxies/auto", timeout: 5),
           let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
           let n = o["now"] as? String { now = n }
    }

    // ------------------------------------------------------------ watchdog

    func healthTick() {
        q.async {
            if self.shadowEnabled {
                ShadowController.shared.tick(settings: self.settings, channels: self.channels)
                self.changed(); return
            }
            guard self.running else { return }
            var code = run("/usr/bin/curl",
                           ["-s", "-o", "/dev/null", "-w", "%{http_code}", "-m", "8",
                            "-x", "socks5h://127.0.0.1:\(self.proxyPort)",
                            "https://www.gstatic.com/generate_204"], timeout: 12)
            if code != "204" {
                let backup = run("/usr/bin/curl",
                                 ["-s", "-o", "/dev/null", "-w", "%{http_code}", "-m", "8",
                                  "-x", "socks5h://127.0.0.1:\(self.proxyPort)",
                                  "https://api.ipify.org"], timeout: 12)
                if backup == "200" { code = "204" }
            }
            if code == "204" {
                let hadFails = self.failCount != 0
                self.failCount = 0
                self.refreshNowLocked()
                if hadFails { self.changed() }
                if self.externalIP.isEmpty { self.checkIP() }
                self.changed()
                return
            }
            self.failCount += 1
            log("watchdog: туннель не отвечает (\(self.failCount))")
            if self.failCount == 2 {
                // текущий sticky не отвечает — пометить мёртвым и переключить на живой
                var dead = Set<String>()
                if !self.now.isEmpty { dead.insert(self.now) }
                if !self.settings.stickyTag.isEmpty { dead.insert(self.settings.stickyTag) }
                self.delays = self.runDelayProbe(label: "переключение")
                self.applyStickySelectionLocked(deadTags: dead)
                self.refreshNowLocked()
            } else if self.failCount >= 4, Date().timeIntervalSince(self.lastSubRefresh) > 600 {
                self.failCount = 0
                log("AUTO-HEAL связь пропала — обновляю подписку")
                self.refreshSubscription()
            }
            self.changed()
        }
    }

    private func checkIP() {
        q.async {
            guard self.running else { return }
            let ip = run("/usr/bin/curl",
                         ["-s", "-m", "8", "-x", "socks5h://127.0.0.1:\(self.proxyPort)",
                          "https://api.ipify.org"], timeout: 12)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !ip.isEmpty && ip.count < 46 { self.externalIP = ip }
            self.refreshNowLocked()
            self.changed()
        }
    }
}
