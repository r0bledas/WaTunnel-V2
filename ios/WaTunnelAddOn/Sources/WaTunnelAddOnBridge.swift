import Foundation
import SwiftUI
import UIKit
import Combine
import ObjectiveC.runtime

#if canImport(WaTunnelCore)
import WaTunnelCore
#endif

struct AddOnTunnelStats: Codable {
    var running: Bool = false
    var bytesIn: Int64 = 0
    var bytesOut: Int64 = 0
    var wireBytes: Int64 = 0
    var messagesSent: Int64 = 0
    var messagesRecv: Int64 = 0
    var cacheHits: Int64 = 0
    var activeStreams: Int = 0
    var listenAddr: String = "127.0.0.1:8080"
    var rxKbps: Double = 0
    var txKbps: Double = 0

    enum CodingKeys: String, CodingKey {
        case running, bytesIn, bytesOut, wireBytes, messagesSent, messagesRecv, cacheHits, activeStreams, listenAddr, rxKbps, txKbps
    }

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        running = try c.decodeIfPresent(Bool.self, forKey: .running) ?? false
        bytesIn = try c.decodeIfPresent(Int64.self, forKey: .bytesIn) ?? 0
        bytesOut = try c.decodeIfPresent(Int64.self, forKey: .bytesOut) ?? 0
        wireBytes = try c.decodeIfPresent(Int64.self, forKey: .wireBytes) ?? 0
        messagesSent = try c.decodeIfPresent(Int64.self, forKey: .messagesSent) ?? 0
        messagesRecv = try c.decodeIfPresent(Int64.self, forKey: .messagesRecv) ?? 0
        cacheHits = try c.decodeIfPresent(Int64.self, forKey: .cacheHits) ?? 0
        activeStreams = try c.decodeIfPresent(Int.self, forKey: .activeStreams) ?? 0
        listenAddr = try c.decodeIfPresent(String.self, forKey: .listenAddr) ?? "127.0.0.1:8080"
        rxKbps = try c.decodeIfPresent(Double.self, forKey: .rxKbps) ?? 0
        txKbps = try c.decodeIfPresent(Double.self, forKey: .txKbps) ?? 0
    }

    var ratioText: String {
        let totalRaw = bytesIn + bytesOut
        guard wireBytes > 0, totalRaw > 0 else { return "—" }
        return String(format: "%.1fx", Double(totalRaw) / Double(wireBytes))
    }

    var rxSpeedText: String { Self.formatKbps(rxKbps) }
    var txSpeedText: String { Self.formatKbps(txKbps) }

    static func formatKbps(_ kbps: Double) -> String {
        if kbps < 1 { return "0 kbps" }
        if kbps < 1000 { return "\(Int(kbps.rounded())) kbps" }
        return String(format: "%.1f Mbps", kbps / 1000.0)
    }
}

struct AddOnPairingState: Codable {
    var connected: Bool = false
    var loggedIn: Bool = false
    var jid: String = ""
    var pairCode: String = ""
    var lastError: String = ""
}

struct AddOnTestResult: Codable {
    var ok: Bool = false
    var status: Int = 0
    var ms: Int64 = 0
    var body: String = ""
    var error: String = ""
}

@MainActor
final class WaTunnelAddOnController: ObservableObject {
    static let shared = WaTunnelAddOnController()

    @Published var stats = AddOnTunnelStats()
    @Published var pairing = AddOnPairingState()
    @Published var listenAddr: String {
        didSet { UserDefaults.standard.set(listenAddr, forKey: "WaTunnelV2.listenAddr") }
    }
    @Published var targetJID: String {
        didSet { UserDefaults.standard.set(targetJID, forKey: "WaTunnelV2.targetJID") }
    }
    @Published var hmacSecret: String {
        didSet { UserDefaults.standard.set(hmacSecret, forKey: "WaTunnelV2.hmacSecret") }
    }
    @Published var phoneNumber: String {
        didSet { UserDefaults.standard.set(phoneNumber, forKey: "WaTunnelV2.phoneNumber") }
    }
    @Published var autoStart: Bool {
        didSet { UserDefaults.standard.set(autoStart, forKey: "WaTunnelV2.autoStart") }
    }
    @Published var statusLine = "Idle"
    @Published var isTesting = false
    @Published var testResultText = ""

    private var timer: Timer?

    private init() {
        let ud = UserDefaults.standard
        self.listenAddr = ud.string(forKey: "WaTunnelV2.listenAddr") ?? "127.0.0.1:8080"
        self.targetJID = ud.string(forKey: "WaTunnelV2.targetJID") ?? ""
        self.hmacSecret = ud.string(forKey: "WaTunnelV2.hmacSecret") ?? ""
        self.phoneNumber = ud.string(forKey: "WaTunnelV2.phoneNumber") ?? ""
        self.autoStart = ud.bool(forKey: "WaTunnelV2.autoStart")
        if self.autoStart {
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 500_000_000)
                if let self, !self.stats.running {
                    self.start()
                }
            }
        }
    }

    func start() {
        let baseDir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)
            .first?.appendingPathComponent("watunnel_v2_addon").path ?? NSTemporaryDirectory()
        try? FileManager.default.createDirectory(atPath: baseDir, withIntermediateDirectories: true)

        #if canImport(WaTunnelCore)
        let errStr = MobileStartEngineSafe(baseDir, listenAddr, targetJID, hmacSecret)
        if !errStr.isEmpty {
            statusLine = "Error: \(errStr)"
            setLiveContainerBadge(nil)
            return
        }
        statusLine = "Running on \(listenAddr)"
        setLiveContainerBadge("ON")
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
        testResultText = ""
        setLiveContainerBadge(nil)
    }

    func testTunnel() {
        guard stats.running, !isTesting else { return }
        isTesting = true
        testResultText = "Testing httpbin.org/ip via WhatsApp..."
        #if canImport(WaTunnelCore)
        Task.detached(priority: .userInitiated) {
            let raw = MobileTestTunnelJSON()
            await MainActor.run {
                self.isTesting = false
                if let data = raw.data(using: .utf8),
                   let res = try? JSONDecoder().decode(AddOnTestResult.self, from: data) {
                    if res.ok {
                        self.testResultText = "OK \(res.status) (\(res.ms) ms)\n\(res.body)"
                    } else {
                        let msg = res.error.isEmpty ? "HTTP \(res.status)" : res.error
                        self.testResultText = "FAIL (\(res.ms) ms): \(msg)"
                    }
                } else {
                    self.testResultText = "FAIL: \(raw)"
                }
                self.refresh()
            }
        }
        #else
        isTesting = false
        testResultText = "WaTunnelCore.xcframework not linked"
        #endif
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
           let decoded = try? JSONDecoder().decode(AddOnTunnelStats.self, from: data) {
            stats = decoded
        }
        if let pdata = MobileGetPairingStatusJSON().data(using: .utf8),
           let pdec = try? JSONDecoder().decode(AddOnPairingState.self, from: pdata) {
            pairing = pdec
        }
        #endif
    }

    private func setLiveContainerBadge(_ badge: String?) {
        guard let cls: AnyClass = NSClassFromString("LCUITweakHelper") else { return }
        let sel = NSSelectorFromString("setBadge:forTab:")
        guard (cls as AnyObject).responds(to: sel) else { return }
        _ = (cls as AnyObject).perform(sel, with: badge, with: "watunnel")
    }
}

@objc(WaTunnelAddOnBridge)
public final class WaTunnelAddOnBridge: NSObject {
    @MainActor
    @objc public static func makeTabViewController() -> UIViewController {
        let vc = UIHostingController(rootView: WaTunnelAddOnView(controller: .shared, embeddedInSettings: false))
        vc.title = "WaTunnel"
        return vc
    }

    @MainActor
    @objc public static func makeSettingsViewController() -> UIViewController {
        let vc = UIHostingController(rootView: WaTunnelAddOnView(controller: .shared, embeddedInSettings: true))
        vc.title = "WaTunnel V2"
        return vc
    }
}

struct WaTunnelAddOnView: View {
    @ObservedObject var controller: WaTunnelAddOnController
    let embeddedInSettings: Bool
    @State private var showBrowser = false

    var body: some View {
        Group {
            if embeddedInSettings {
                content
            } else {
                NavigationStack {
                    content
                        .navigationTitle("WaTunnel V2")
                }
            }
        }
        .fullScreenCover(isPresented: $showBrowser) {
            WaTunnelBrowserView(controller: controller)
        }
    }

    private var content: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Circle()
                            .fill(controller.stats.running ? Color.primary : Color.secondary.opacity(0.4))
                            .frame(width: 8, height: 8)
                        Text(controller.stats.running ? "TUNNEL ACTIVE" : "IDLE")
                            .font(.caption.monospaced().weight(.semibold))
                        Spacer()
                        Text("WAH2 · ADD-ON")
                            .font(.caption2.monospaced())
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .overlay(RoundedRectangle(cornerRadius: 4).stroke(Color.primary.opacity(0.25), lineWidth: 1))
                    }
                    Text(controller.statusLine)
                        .font(.subheadline.monospaced())
                        .foregroundStyle(.secondary)
                    Text("Run guest apps in LiveContainer Multitask mode with WaProxyHook.dylib enabled.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(14)
                .background(Color.primary.opacity(0.05))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.primary.opacity(0.14), lineWidth: 1))
                .clipShape(RoundedRectangle(cornerRadius: 8))

                VStack(alignment: .leading, spacing: 10) {
                    fieldRow(label: "LOCAL PROXY", text: $controller.listenAddr, placeholder: "127.0.0.1:8080")
                    fieldRow(label: "GROUP JID (24H DISAPPEARING)", text: $controller.targetJID, placeholder: "120363...@g.us (or blank for self)")
                    VStack(alignment: .leading, spacing: 4) {
                        Text("WAH2 HMAC SECRET")
                            .font(.caption2.monospaced())
                            .foregroundStyle(.secondary)
                        SecureField("Optional shared secret", text: $controller.hmacSecret)
                            .font(.footnote.monospaced())
                            .padding(10)
                            .background(Color.primary.opacity(0.04))
                            .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.primary.opacity(0.18), lineWidth: 1))
                    }
                    Toggle(isOn: $controller.autoStart) {
                        Text("Auto-Start on Open")
                            .font(.footnote.monospaced())
                    }
                    .tint(.primary)
                }

                Button {
                    controller.stats.running ? controller.stop() : controller.start()
                } label: {
                    Text(controller.stats.running ? "Stop WaTunnel" : "Start WaTunnel")
                        .font(.callout.weight(.semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                        .background(controller.stats.running ? Color.primary.opacity(0.14) : Color.primary)
                        .foregroundStyle(controller.stats.running ? Color.primary : Color(uiColor: .systemBackground))
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                }

                if controller.stats.running {
                    HStack(spacing: 8) {
                        Button {
                            controller.testTunnel()
                        } label: {
                            Text(controller.isTesting ? "Testing..." : "Test Tunnel")
                                .font(.footnote.monospaced().weight(.semibold))
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 10)
                                .background(Color.primary.opacity(0.06))
                                .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.primary.opacity(0.25), lineWidth: 1))
                                .foregroundStyle(Color.primary)
                                .clipShape(RoundedRectangle(cornerRadius: 8))
                        }
                        .disabled(controller.isTesting)

                        Button {
                            showBrowser = true
                        } label: {
                            Text("Open Browser")
                                .font(.footnote.monospaced().weight(.semibold))
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 10)
                                .background(Color.primary)
                                .foregroundStyle(Color(uiColor: .systemBackground))
                                .clipShape(RoundedRectangle(cornerRadius: 8))
                        }
                    }

                    if !controller.testResultText.isEmpty {
                        Text(controller.testResultText)
                            .font(.caption.monospaced())
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(10)
                            .background(Color.primary.opacity(0.05))
                            .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.primary.opacity(0.16), lineWidth: 1))
                            .clipShape(RoundedRectangle(cornerRadius: 6))
                    }
                }

                VStack(alignment: .leading, spacing: 10) {
                    Text("WHATSAPP LINK")
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                    Text(controller.pairing.loggedIn ? "Linked: \(controller.pairing.jid)" : "Not linked")
                        .font(.footnote.monospaced())
                    if !controller.pairing.loggedIn {
                        HStack(spacing: 8) {
                            TextField("Phone (e.g. 5218112345678)", text: $controller.phoneNumber)
                                .font(.footnote.monospaced())
                                .keyboardType(.numberPad)
                                .padding(10)
                                .background(Color.primary.opacity(0.04))
                                .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.primary.opacity(0.18), lineWidth: 1))
                            Button("Pair") { controller.requestPairCode() }
                                .font(.footnote.weight(.semibold))
                                .padding(.horizontal, 14)
                                .padding(.vertical, 10)
                                .background(Color.primary)
                                .foregroundStyle(Color(uiColor: .systemBackground))
                                .clipShape(RoundedRectangle(cornerRadius: 6))
                        }
                    }
                    if !controller.pairing.loggedIn && !controller.pairing.pairCode.isEmpty {
                        Button {
                            UIPasteboard.general.string = controller.pairing.pairCode
                        } label: {
                            VStack(spacing: 4) {
                                Text(controller.pairing.pairCode)
                                    .font(.title3.monospaced().weight(.bold))
                                Text("Tap to copy code")
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(.secondary)
                            }
                            .padding(10)
                            .frame(maxWidth: .infinity, alignment: .center)
                            .background(Color.primary.opacity(0.08))
                            .clipShape(RoundedRectangle(cornerRadius: 6))
                        }
                        .buttonStyle(.plain)
                    }
                    if !controller.pairing.lastError.isEmpty {
                        Text(controller.pairing.lastError)
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(14)
                .background(Color.primary.opacity(0.04))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.primary.opacity(0.12), lineWidth: 1))
                .clipShape(RoundedRectangle(cornerRadius: 8))

                LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 10) {
                    statCard("DOWN SPEED", controller.stats.rxSpeedText)
                    statCard("UP SPEED", controller.stats.txSpeedText)
                    statCard("STREAMS", "\(controller.stats.activeStreams)")
                    statCard("WIRE BYTES", formatBytes(controller.stats.wireBytes))
                    statCard("MSGS SENT", "\(controller.stats.messagesSent)")
                    statCard("MSGS RECV", "\(controller.stats.messagesRecv)")
                }
            }
            .padding(16)
        }
    }

    private func fieldRow(label: String, text: Binding<String>, placeholder: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label)
                .font(.caption2.monospaced())
                .foregroundStyle(.secondary)
            TextField(placeholder, text: text)
                .font(.footnote.monospaced())
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .padding(10)
                .background(Color.primary.opacity(0.04))
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.primary.opacity(0.18), lineWidth: 1))
        }
    }

    private func statCard(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.caption2.monospaced())
                .foregroundStyle(.secondary)
            Text(value)
                .font(.headline.monospaced())
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(Color.primary.opacity(0.05))
        .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.primary.opacity(0.12), lineWidth: 1))
        .clipShape(RoundedRectangle(cornerRadius: 6))
    }

    private func formatBytes(_ n: Int64) -> String {
        if n < 1024 { return "\(n) B" }
        if n < 1024 * 1024 { return String(format: "%.1f KB", Double(n) / 1024.0) }
        return String(format: "%.2f MB", Double(n) / (1024.0 * 1024.0))
    }
}
