//go:build darwin

package main

import (
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
)

const singboxBinName = "sing-box"
const singboxInstallHint = "brew install sing-box / пересобери с fetch-singbox.sh"

var singboxCandidates = []string{
	"/opt/homebrew/bin/sing-box", "/opt/homebrew/opt/sing-box/bin/sing-box",
	"/usr/local/bin/sing-box",
}

func hideWindow(cmd *exec.Cmd) {}

func activeService() string {
	if svc := serviceForDefaultRoute(); svc != "" && !isVirtualService(svc) {
		return svc
	}
	if svc := firstLivePhysicalService(); svc != "" {
		return svc
	}
	return serviceForDefaultRoute()
}

func serviceForDefaultRoute() string {
	out, _ := exec.Command("/sbin/route", "-n", "get", "default").Output()
	dev := ""
	for _, l := range strings.Split(string(out), "\n") {
		l = strings.TrimSpace(l)
		if strings.HasPrefix(l, "interface:") {
			dev = strings.TrimSpace(strings.TrimPrefix(l, "interface:"))
		}
	}
	if dev == "" {
		return ""
	}
	out, _ = exec.Command("/usr/sbin/networksetup", "-listallhardwareports").Output()
	lines := strings.Split(string(out), "\n")
	for i, l := range lines {
		if strings.HasPrefix(l, "Device: ") && strings.TrimPrefix(l, "Device: ") == dev && i > 0 {
			return strings.TrimPrefix(lines[i-1], "Hardware Port: ")
		}
	}
	return ""
}

func firstLivePhysicalService() string {
	type pair struct{ name, device string }
	out, _ := exec.Command("/usr/sbin/networksetup", "-listallhardwareports").Output()
	var pairs []pair
	last := ""
	for _, l := range strings.Split(string(out), "\n") {
		l = strings.TrimSpace(l)
		if strings.HasPrefix(l, "Hardware Port:") {
			last = strings.TrimSpace(strings.TrimPrefix(l, "Hardware Port:"))
		} else if strings.HasPrefix(l, "Device:") && last != "" {
			pairs = append(pairs, pair{last, strings.TrimSpace(strings.TrimPrefix(l, "Device:"))})
			last = ""
		}
	}
	prefer := []string{"Wi-Fi", "Ethernet", "USB 10/100/1000 LAN", "USB 10/100 LAN"}
	for _, want := range prefer {
		for _, p := range pairs {
			if p.name == want && interfaceHasIP(p.device) {
				return p.name
			}
		}
	}
	for _, p := range pairs {
		if strings.HasPrefix(p.device, "en") && interfaceHasIP(p.device) && !isVirtualService(p.name) {
			return p.name
		}
	}
	for _, p := range pairs {
		if p.name == "Wi-Fi" {
			return p.name
		}
	}
	return ""
}

func interfaceHasIP(device string) bool {
	out, err := exec.Command("/usr/sbin/ipconfig", "getifaddr", device).Output()
	return err == nil && strings.TrimSpace(string(out)) != ""
}

func isVirtualService(name string) bool {
	n := strings.ToLower(name)
	for _, k := range []string{"v2ray", "v2box", "tailscale", "utun", "vpn", "wireguard", "tunnel", "cisco", "l2tp"} {
		if strings.Contains(n, k) {
			return true
		}
	}
	return false
}

func setSystemProxy(on bool, proxyPort int) error {
	svc := activeService()
	if svc == "" {
		return fmt.Errorf("не нашёл активный сетевой сервис")
	}
	if on {
		if err := exec.Command("/usr/sbin/networksetup", "-setsocksfirewallproxy", svc,
			"127.0.0.1", strconv.Itoa(proxyPort)).Run(); err != nil {
			return err
		}
		return exec.Command("/usr/sbin/networksetup", "-setsocksfirewallproxystate", svc, "on").Run()
	}
	return exec.Command("/usr/sbin/networksetup", "-setsocksfirewallproxystate", svc, "off").Run()
}

func setAutostart(on bool) error {
	return fmt.Errorf("на macOS используй нативное приложение AutoVPN.app")
}

func isAutostartOn() bool { return false }

func openBrowser(u string) {
	exec.Command("/usr/bin/open", u).Start()
}

func shellQuote(s string) string {
	return "'" + strings.ReplaceAll(s, "'", `'\''`) + "'"
}

// startPrivilegedSingbox поднимает TUN от root через osascript (диалог пароля).
func startPrivilegedSingbox(bin, cfg, logFile, pidFile string) error {
	script := fmt.Sprintf(`#!/bin/bash
set -e
/usr/bin/pkill -f %s 2>/dev/null || true
/bin/sleep 0.3
/usr/bin/nohup %s run -c %s --disable-color >>%s 2>&1 &
echo $! > %s
echo $!
`, shellQuote("sing-box run -c "+cfg), shellQuote(bin), shellQuote(cfg), shellQuote(logFile), shellQuote(pidFile))
	startSh := filepath.Join(supportDir, "singbox-start.sh")
	if err := os.WriteFile(startSh, []byte(script), 0o755); err != nil {
		return err
	}
	asa := fmt.Sprintf(`do shell script "/bin/bash %s" with administrator privileges`, shellQuote(startSh))
	out, err := exec.Command("/usr/bin/osascript", "-e", asa).CombinedOutput()
	if err != nil {
		msg := strings.TrimSpace(string(out))
		if msg == "" {
			msg = err.Error()
		}
		return fmt.Errorf("%s", msg)
	}
	return nil
}

func stopPrivilegedSingbox(cfg, pidFile string) {
	// пароль админа нужен только если sing-box действительно запущен от root (TUN)
	d, err := os.ReadFile(pidFile)
	if err != nil {
		return
	}
	pid := strings.TrimSpace(string(d))
	if _, err := strconv.Atoi(pid); err != nil {
		return
	}
	owner, _ := exec.Command("/bin/ps", "-o", "user=", "-p", pid).Output()
	if strings.TrimSpace(string(owner)) != "root" {
		return
	}
	cmd := fmt.Sprintf(`pid=$(cat %s 2>/dev/null); /bin/kill $pid 2>/dev/null; /usr/bin/pkill -f %s 2>/dev/null; /bin/rm -f %s`,
		shellQuote(pidFile), shellQuote("sing-box run -c "+cfg), shellQuote(pidFile))
	asa := fmt.Sprintf(`do shell script %s with administrator privileges`, shellQuote(cmd))
	_ = exec.Command("/usr/bin/osascript", "-e", asa).Run()
}
