import Foundation
import Combine

#if canImport(WaTunnelCore)
import WaTunnelCore
#endif

struct TunnelStats: Codable {
    var running: Bool = false
    var bytesIn: Int64 = 0
    var bytesOut: Int64 = 0
    var wireBytes: Int64 = 0
    var messagesSent: Int64 = 0
    var messagesRecv: Int64 = 0
    var cacheHits: Int64 = 0
    var activeStreams: Int = 0
    var targetJID: String = ""
    var listenAddr: String = "127.0.0.1:8080"

    var ratioText: String {
        let totalRaw = bytesIn + bytesOut
        guard wireBytes > 0, totalRaw > 0 else { return "—" }
        let ratio = Double(totalRaw) / Double(wireBytes)
        return String(format: "%.1fx", ratio)
    }
}

struct PairingState: Codable {
    var connected: Bool = false
    var loggedIn: Bool = false
    var jid: String = ""
    var pairCode: String = ""
    var lastError: String = ""
}

@MainActor
final class EngineBridge: ObservableObject {
    @Published var stats = TunnelStats()
    @Published var pairing = PairingState()
    @Published var listenAddr = "127.0.0.1:8080"
    @Published var targetJID = ""
    @Published var hmacSecret = ""
    @Published var phoneNumber = ""
    @Published var statusLine = "Stopped"

    private var timer: Timer?

    func start() {
        let dbDir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)
            .first?.appendingPathComponent("watunnel_v2").path ?? NSTemporaryDirectory()
        try? FileManager.default.createDirectory(atPath: dbDir, withIntermediateDirectories: true)

        #if canImport(WaTunnelCore)
        let errStr = MobileStartEngineSafe(dbDir, listenAddr, targetJID, hmacSecret)
        if !errStr.isEmpty {
            statusLine = "Error: \(errStr)"
            return
        }
        statusLine = "Running on \(listenAddr)"
        #else
        statusLine = "WaTunnelCore.xcframework not linked"
        #endif
        startPolling()
    }

    func stop() {
        #if canImport(WaTunnelCore)
        MobileStopEngine()
        #endif
        timer?.invalidate()
        timer = nil
        stats.running = false
        statusLine = "Stopped"
    }

    func requestPairCode() {
        #if canImport(WaTunnelCore)
        let raw = MobileRequestPairCodeJSON(phoneNumber)
        if let data = raw.data(using: .utf8),
           let obj = try? JSONDecoder().decode([String: String].self, from: data) {
            pairing.pairCode = obj["code"] ?? ""
            pairing.lastError = obj["error"] ?? ""
        } else {
            pairing.lastError = "Unexpected pairing response"
        }
        #else
        pairing.lastError = "WaTunnelCore.xcframework not linked"
        #endif
    }

    private func startPolling() {
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.refresh()
            }
        }
    }

    func refresh() {
        #if canImport(WaTunnelCore)
        if let data = MobileGetStatsJSON().data(using: .utf8),
           let decoded = try? JSONDecoder().decode(TunnelStats.self, from: data) {
            stats = decoded
        }
        if let pdata = MobileGetPairingStatusJSON().data(using: .utf8),
           let pdec = try? JSONDecoder().decode(PairingState.self, from: pdata) {
            pairing = pdec
        }
        #endif
    }
}
