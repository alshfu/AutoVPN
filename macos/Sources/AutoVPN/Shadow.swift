import Foundation

final class ShadowController {
    static let shared = ShadowController()

    private let probe = Engine(probeOnly: true)
    private var lastRefresh = Date.distantPast

    var channels: [Channel] { probe.channels }
    var delays: [String: Int] { probe.delays }
    var now: String { probe.now }
    var stickyTag: String { probe.settings.stickyTag }

    private func sync(settings: Settings, channels: [Channel]) {
        probe.settings.subscriptions = settings.subscriptions
        probe.settings.skipRU = settings.skipRU
        probe.settings.minChannels = settings.minChannels
        if probe.channels.isEmpty { probe.channels = channels }
    }

    func start(settings: Settings, channels: [Channel], refresh: Bool = false) {
        sync(settings: settings, channels: channels)
        if !probe.running { probe.connect() }
        if refresh {
            lastRefresh = Date()
            probe.refreshSubscription()
        } else {
            probe.probe()
        }
    }

    func refresh(settings: Settings, channels: [Channel]) {
        sync(settings: settings, channels: channels)
        lastRefresh = Date()
        probe.refreshSubscription()
    }

    func tick(settings: Settings, channels: [Channel]) {
        sync(settings: settings, channels: channels)
        if !probe.running { probe.connect() }
        if Date().timeIntervalSince(lastRefresh) > 900 {
            lastRefresh = Date()
            probe.refreshSubscription()
        } else {
            probe.healthTick()
        }
    }

    func addPinnedLink(_ link: String) {
        probe.addPinnedLink(link)
    }

    func stop() {
        probe.disconnect()
        lastRefresh = Date.distantPast
    }

    func snapshot() -> EngineSnapshot {
        probe.snapshot()
    }
}
