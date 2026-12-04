import Foundation

/// TUN без повторных паролей: один раз ставим LaunchDaemon, дальше — флаги-файлы.
enum PrivilegedRun {
    static let daemonLabel = "com.alsh.autovpn.tun"
    static let daemonVersion = "autovpn-tun-v2"
    static var plistURL: URL { URL(fileURLWithPath: "/Library/LaunchDaemons/\(daemonLabel).plist") }
    static var daemonScript: URL {
        URL(fileURLWithPath: "/Library/Application Support/AutoVPN/tun-daemon.sh")
    }

    static var pidFile: URL { supportDir.appendingPathComponent("singbox.pid") }
    static var wantedFile: URL { supportDir.appendingPathComponent("tun.wanted") }
    static var reloadFile: URL { supportDir.appendingPathComponent("tun.reload") }

    private static func shQuote(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private static func adminBashScript(_ scriptURL: URL) -> (ok: Bool, output: String) {
        let qPath = shQuote(scriptURL.path)
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        let asa = "do shell script \"/bin/bash \(qPath)\" with administrator privileges"
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        p.arguments = ["-e", asa]
        let out = Pipe()
        let err = Pipe()
        p.standardOutput = out
        p.standardError = err
        do { try p.run() } catch {
            return (false, error.localizedDescription)
        }
        p.waitUntilExit()
        let stdout = String(data: out.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let stderr = String(data: err.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if p.terminationStatus == 0 { return (true, stdout) }
        let msg = stderr.isEmpty ? stdout : stderr
        if msg.lowercased().contains("user canceled") || msg.contains("-128") {
            return (false, "нужен пароль админа один раз для установки TUN-демона")
        }
        return (false, msg.isEmpty ? "admin failed (\(p.terminationStatus))" : msg)
    }

    static func isDaemonInstalled() -> Bool {
        guard FileManager.default.fileExists(atPath: plistURL.path),
              let script = try? String(contentsOf: daemonScript, encoding: .utf8) else {
            return false
        }
        // v1 использовал /usr/bin/nohup, который падает под LaunchDaemon без tty
        return script.contains(daemonVersion)
    }

    private static func writeDaemonAssets() {
        let daemon = """
        #!/bin/bash
        # \(daemonVersion)
        trap '' HUP
        BIN="/Library/Application Support/AutoVPN/sing-box"
        while true; do
          USER=$(/usr/bin/stat -f %Su /dev/console 2>/dev/null || true)
          if [ -z "$USER" ] || [ "$USER" = "root" ]; then
            /bin/sleep 2
            continue
          fi
          SUPPORT="/Users/$USER/Library/Application Support/AutoVPN"
          CFG="$SUPPORT/singbox.json"
          LOG="$SUPPORT/singbox.log"
          PIDF="$SUPPORT/singbox.pid"
          WANTED="$SUPPORT/tun.wanted"
          RELOAD="$SUPPORT/tun.reload"

          running_pid=""
          if [ -f "$PIDF" ]; then
            running_pid=$(/bin/cat "$PIDF" 2>/dev/null || true)
            if ! /bin/kill -0 "$running_pid" 2>/dev/null; then
              running_pid=""
            fi
          fi

          if [ -f "$WANTED" ] && [ -f "$CFG" ]; then
            need_start=0
            if [ -z "$running_pid" ]; then
              need_start=1
            elif [ -f "$RELOAD" ]; then
              /bin/kill "$running_pid" 2>/dev/null || true
              /bin/sleep 0.3
              need_start=1
              /bin/rm -f "$RELOAD"
            fi
            if [ "$need_start" = 1 ]; then
              /usr/bin/pkill -f "sing-box run -c ${CFG}" 2>/dev/null || true
              /bin/sleep 0.2
              /bin/mkdir -p "$SUPPORT"
              /usr/bin/touch "$LOG"
              "$BIN" run -c "$CFG" --disable-color </dev/null >>"$LOG" 2>&1 &
              echo $! > "$PIDF"
              /usr/sbin/chown "$USER" "$PIDF" "$LOG" 2>/dev/null || true
            fi
          else
            if [ -n "$running_pid" ]; then
              /bin/kill "$running_pid" 2>/dev/null || true
            fi
            /bin/rm -f "$PIDF"
          fi
          /bin/sleep 1
        done
        """
        let plist = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0"><dict>
          <key>Label</key><string>com.alsh.autovpn.tun</string>
          <key>ProgramArguments</key>
          <array>
            <string>/bin/bash</string>
            <string>/Library/Application Support/AutoVPN/tun-daemon.sh</string>
          </array>
          <key>RunAtLoad</key><true/>
          <key>KeepAlive</key><true/>
          <key>StandardOutPath</key><string>/var/log/autovpn-tun.log</string>
          <key>StandardErrorPath</key><string>/var/log/autovpn-tun.log</string>
        </dict></plist>
        """
        let dURL = supportDir.appendingPathComponent("tun-daemon.sh")
        let pURL = supportDir.appendingPathComponent("com.alsh.autovpn.tun.plist")
        try? daemon.write(to: dURL, atomically: true, encoding: .utf8)
        try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dURL.path)
        try? plist.write(to: pURL, atomically: true, encoding: .utf8)
    }

    /// Один диалог пароля на установку/обновление демона.
    static func installDaemon(singboxBin: String) -> (ok: Bool, error: String) {
        writeDaemonAssets()
        let installSh = supportDir.appendingPathComponent("install-tun-daemon.sh")
        let install = """
        #!/bin/bash
        set -e
        LIB="/Library/Application Support/AutoVPN"
        /bin/mkdir -p "$LIB"
        /bin/cp -f \(shQuote(singboxBin)) "$LIB/sing-box"
        /bin/chmod 755 "$LIB/sing-box"
        /usr/bin/xattr -d com.apple.quarantine "$LIB/sing-box" 2>/dev/null || true
        /bin/cp -f \(shQuote(supportDir.appendingPathComponent("tun-daemon.sh").path)) "$LIB/tun-daemon.sh"
        /bin/chmod 755 "$LIB/tun-daemon.sh"
        /bin/cp -f \(shQuote(supportDir.appendingPathComponent("com.alsh.autovpn.tun.plist").path)) /Library/LaunchDaemons/com.alsh.autovpn.tun.plist
        /usr/sbin/chown root:wheel /Library/LaunchDaemons/com.alsh.autovpn.tun.plist
        /bin/chmod 644 /Library/LaunchDaemons/com.alsh.autovpn.tun.plist
        /bin/launchctl bootout system/com.alsh.autovpn.tun 2>/dev/null || true
        /bin/launchctl bootstrap system /Library/LaunchDaemons/com.alsh.autovpn.tun.plist 2>/dev/null \\
          || /bin/launchctl load /Library/LaunchDaemons/com.alsh.autovpn.tun.plist
        /bin/launchctl enable system/com.alsh.autovpn.tun 2>/dev/null || true
        /bin/launchctl kickstart -k system/com.alsh.autovpn.tun 2>/dev/null \\
          || /bin/launchctl start com.alsh.autovpn.tun
        echo OK
        """
        do {
            try install.write(to: installSh, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: installSh.path)
        } catch {
            return (false, error.localizedDescription)
        }
        let r = adminBashScript(installSh)
        if r.ok { log("TUN daemon installed (\(daemonVersion))") }
        return r.ok ? (true, "") : (false, r.output)
    }

    static func startSingbox(bin: String, config: String, logFile: String) -> (ok: Bool, error: String) {
        _ = config; _ = logFile
        if !isDaemonInstalled() {
            let inst = installDaemon(singboxBin: bin)
            if !inst.ok {
                try? FileManager.default.removeItem(at: wantedFile)
                try? FileManager.default.removeItem(at: reloadFile)
                return inst
            }
        }
        try? "1".write(to: wantedFile, atomically: true, encoding: .utf8)
        try? "1".write(to: reloadFile, atomically: true, encoding: .utf8)
        for _ in 0..<20 {
            usleep(500_000)
            if isOurSingboxRunning(config: supportDir.appendingPathComponent("singbox.json").path) {
                return (true, "")
            }
        }
        // КРИТИЧНО: убрать tun.wanted при сбое, чтобы демон не убивал user-level SOCKS sing-box
        try? FileManager.default.removeItem(at: wantedFile)
        try? FileManager.default.removeItem(at: reloadFile)
        return (false, "TUN-демон не поднял sing-box — см. singbox.log")
    }

    static func reloadSingbox() {
        guard FileManager.default.fileExists(atPath: wantedFile.path) else { return }
        try? "1".write(to: reloadFile, atomically: true, encoding: .utf8)
        for _ in 0..<15 {
            usleep(400_000)
            if isOurSingboxRunning(config: supportDir.appendingPathComponent("singbox.json").path),
               !FileManager.default.fileExists(atPath: reloadFile.path) {
                return
            }
        }
    }

    static func stopSingbox(config: String) {
        _ = config
        try? FileManager.default.removeItem(at: wantedFile)
        try? FileManager.default.removeItem(at: reloadFile)
        for _ in 0..<15 {
            usleep(300_000)
            if !isOurSingboxRunning(config: supportDir.appendingPathComponent("singbox.json").path) {
                try? FileManager.default.removeItem(at: pidFile)
                return
            }
        }
    }

    static func isOurSingboxRunning(config: String) -> Bool {
        _ = config
        guard let s = try? String(contentsOf: pidFile),
              let pid = Int32(s.trimmingCharacters(in: .whitespacesAndNewlines)), pid > 0 else {
            return false
        }
        return isProcessRunning(pid)
    }

    static func isProcessRunning(_ pid: Int32) -> Bool {
        let state = run("/bin/ps", ["-p", "\(pid)", "-o", "stat="], timeout: 2)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return !state.isEmpty && !state.hasPrefix("Z")
    }
}
