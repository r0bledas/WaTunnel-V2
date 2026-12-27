import SwiftUI

struct ContentView: View {
    @ObservedObject var bridge: EngineBridge

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    // Status header
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Circle()
                                .fill(bridge.stats.running ? Color.white : Color.gray.opacity(0.45))
                                .frame(width: 8, height: 8)
                            Text(bridge.stats.running ? "TUNNEL ACTIVE" : "IDLE")
                                .font(.caption.monospaced().weight(.semibold))
                                .foregroundStyle(.white.opacity(0.85))
                            Spacer()
                            Text("WAH2")
                                .font(.caption2.monospaced())
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .overlay(RoundedRectangle(cornerRadius: 4).stroke(Color.white.opacity(0.25), lineWidth: 1))
                        }
                        Text(bridge.statusLine)
                            .font(.subheadline.monospaced())
                            .foregroundStyle(.white.opacity(0.65))
                    }
                    .padding(14)
                    .background(Color.white.opacity(0.05))
                    .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.white.opacity(0.14), lineWidth: 1))
                    .clipShape(RoundedRectangle(cornerRadius: 8))

                    // Config fields
                    VStack(alignment: .leading, spacing: 10) {
                        fieldRow(label: "LISTEN", text: $bridge.listenAddr, placeholder: "127.0.0.1:8080")
                        fieldRow(label: "GROUP JID", text: $bridge.targetJID, placeholder: "120363...@g.us (24h disappearing)")
                        SecureField("HMAC secret (optional)", text: $bridge.hmacSecret)
                            .font(.footnote.monospaced())
                            .padding(10)
                            .background(Color.black)
                            .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.white.opacity(0.18), lineWidth: 1))
                    }

                    // Primary toggle
                    Button {
                        bridge.stats.running ? bridge.stop() : bridge.start()
                    } label: {
                        Text(bridge.stats.running ? "Stop Tunnel" : "Start Tunnel")
                            .font(.callout.weight(.semibold))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 12)
                            .background(bridge.stats.running ? Color.white.opacity(0.12) : Color.white)
                            .foregroundStyle(bridge.stats.running ? Color.white : Color.black)
                            .clipShape(RoundedRectangle(cornerRadius: 8))
                    }

                    // Pairing section
                    VStack(alignment: .leading, spacing: 10) {
                        Text("WHATSAPP LINK")
                            .font(.caption.monospaced())
                            .foregroundStyle(.white.opacity(0.6))
                        Text(bridge.pairing.loggedIn ? "Linked: \(bridge.pairing.jid)" : "Not linked")
                            .font(.footnote.monospaced())
                        if !bridge.pairing.loggedIn {
                            HStack(spacing: 8) {
                                TextField("Phone (e.g. 5218112345678)", text: $bridge.phoneNumber)
                                    .font(.footnote.monospaced())
                                    .keyboardType(.numberPad)
                                    .padding(10)
                                    .background(Color.black)
                                    .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.white.opacity(0.18), lineWidth: 1))
                                Button("Pair") { bridge.requestPairCode() }
                                    .font(.footnote.weight(.semibold))
                                    .padding(.horizontal, 14)
                                    .padding(.vertical, 10)
                                    .background(Color.white)
                                    .foregroundStyle(.black)
                                    .clipShape(RoundedRectangle(cornerRadius: 6))
                            }
                        }
                        if !bridge.pairing.pairCode.isEmpty {
                            Text("Link code: \(bridge.pairing.pairCode)")
                                .font(.title3.monospaced().weight(.bold))
                                .padding(10)
                                .frame(maxWidth: .infinity, alignment: .center)
                                .background(Color.white.opacity(0.08))
                                .clipShape(RoundedRectangle(cornerRadius: 6))
                        }
                        if !bridge.pairing.lastError.isEmpty {
                            Text(bridge.pairing.lastError)
                                .font(.caption.monospaced())
                                .foregroundStyle(.white.opacity(0.75))
                        }
                    }
                    .padding(14)
                    .background(Color.white.opacity(0.04))
                    .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.white.opacity(0.12), lineWidth: 1))
                    .clipShape(RoundedRectangle(cornerRadius: 8))

                    // Telemetry grid
                    LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 10) {
                        statCard("SAVINGS", bridge.stats.ratioText)
                        statCard("STREAMS", "\(bridge.stats.activeStreams)")
                        statCard("MSGS SENT", "\(bridge.stats.messagesSent)")
                        statCard("MSGS RECV", "\(bridge.stats.messagesRecv)")
                        statCard("WIRE BYTES", formatBytes(bridge.stats.wireBytes))
                        statCard("CACHE HITS", "\(bridge.stats.cacheHits)")
                    }
                }
                .padding(16)
            }
            .background(Color.black.ignoresSafeArea())
            .navigationTitle("WaTunnel V2")
        }
    }

    private func fieldRow(label: String, text: Binding<String>, placeholder: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label)
                .font(.caption2.monospaced())
                .foregroundStyle(.white.opacity(0.55))
            TextField(placeholder, text: text)
                .font(.footnote.monospaced())
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .padding(10)
                .background(Color.black)
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.white.opacity(0.18), lineWidth: 1))
        }
    }

    private func statCard(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.caption2.monospaced())
                .foregroundStyle(.white.opacity(0.55))
            Text(value)
                .font(.headline.monospaced())
                .foregroundStyle(.white)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(Color.white.opacity(0.05))
        .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.white.opacity(0.12), lineWidth: 1))
        .clipShape(RoundedRectangle(cornerRadius: 6))
    }

    private func formatBytes(_ n: Int64) -> String {
        if n < 1024 { return "\(n) B" }
        if n < 1024 * 1024 { return String(format: "%.1f KB", Double(n) / 1024.0) }
        return String(format: "%.2f MB", Double(n) / (1024.0 * 1024.0))
    }
}
