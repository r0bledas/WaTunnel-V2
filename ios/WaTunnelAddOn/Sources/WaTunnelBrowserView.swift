import SwiftUI
import WebKit
import Network

@MainActor
final class WaBrowserModel: NSObject, ObservableObject, WKNavigationDelegate {
    @Published var urlText: String = "https://www.google.com"
    @Published var pageTitle: String = "WaBrowser"
    @Published var canGoBack: Bool = false
    @Published var canGoForward: Bool = false
    @Published var isLoading: Bool = false
    @Published var progress: Double = 0.0
    @Published var lastError: String = ""

    fileprivate weak var webView: WKWebView?
    private var progressObs: NSKeyValueObservation?
    private var titleObs: NSKeyValueObservation?
    private var backObs: NSKeyValueObservation?
    private var fwdObs: NSKeyValueObservation?
    private var loadingObs: NSKeyValueObservation?

    func attach(_ wv: WKWebView) {
        self.webView = wv
        wv.navigationDelegate = self
        progressObs = wv.observe(\.estimatedProgress, options: [.new]) { [weak self] w, _ in
            Task { @MainActor in self?.progress = w.estimatedProgress }
        }
        titleObs = wv.observe(\.title, options: [.new]) { [weak self] w, _ in
            Task { @MainActor in
                if let t = w.title, !t.isEmpty { self?.pageTitle = t }
            }
        }
        backObs = wv.observe(\.canGoBack, options: [.new]) { [weak self] w, _ in
            Task { @MainActor in self?.canGoBack = w.canGoBack }
        }
        fwdObs = wv.observe(\.canGoForward, options: [.new]) { [weak self] w, _ in
            Task { @MainActor in self?.canGoForward = w.canGoForward }
        }
        loadingObs = wv.observe(\.isLoading, options: [.new]) { [weak self] w, _ in
            Task { @MainActor in self?.isLoading = w.isLoading }
        }
    }

    func navigate(_ rawInput: String) {
        let trimmed = rawInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        lastError = ""

        let targetURL: URL?
        if trimmed.hasPrefix("http://") || trimmed.hasPrefix("https://") {
            targetURL = URL(string: trimmed)
        } else if !trimmed.contains(" ") && trimmed.contains(".") {
            targetURL = URL(string: "https://" + trimmed)
        } else {
            let q = trimmed.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? trimmed
            targetURL = URL(string: "https://www.google.com/search?q=" + q)
        }

        if let url = targetURL {
            urlText = url.absoluteString
            webView?.load(URLRequest(url: url))
        }
    }

    func goBack() { webView?.goBack() }
    func goForward() { webView?.goForward() }
    func reloadOrStop() {
        if isLoading { webView?.stopLoading() } else { webView?.reload() }
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        if let s = webView.url?.absoluteString { self.urlText = s }
        self.lastError = ""
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        let nsErr = error as NSError
        if nsErr.code == NSURLErrorCancelled { return }
        self.lastError = error.localizedDescription
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        let nsErr = error as NSError
        if nsErr.code == NSURLErrorCancelled { return }
        self.lastError = error.localizedDescription
    }
}

private struct WaTunneledWebView: UIViewRepresentable {
    let listenAddr: String
    @ObservedObject var model: WaBrowserModel

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.allowsInlineMediaPlayback = true

        let store = WKWebsiteDataStore.default()
        if #available(iOS 17.0, *) {
            let parts = listenAddr.split(separator: ":")
            let hostStr = parts.first.map(String.init) ?? "127.0.0.1"
            let portNum = (parts.count > 1 ? UInt16(parts[1]) : nil) ?? 8080
            if let port = NWEndpoint.Port(rawValue: portNum) {
                let endpoint = NWEndpoint.hostPort(host: NWEndpoint.Host(hostStr), port: port)
                var proxyCfg = ProxyConfiguration(httpCONNECTProxy: endpoint)
                proxyCfg.excludedDomains = ["localhost", "127.0.0.1", ".local"]
                store.proxyConfigurations = [proxyCfg]
            }
        }
        config.websiteDataStore = store

        let wv = WKWebView(frame: .zero, configuration: config)
        wv.allowsBackForwardNavigationGestures = true
        model.attach(wv)
        model.navigate(model.urlText)
        return wv
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}
}

struct WaTunnelBrowserView: View {
    let listenAddr: String
    @Environment(\.dismiss) private var dismiss
    @StateObject private var model = WaBrowserModel()

    private let quickLinks: [(String, String)] = [
        ("Google", "https://www.google.com"),
        ("DDG Lite", "https://lite.duckduckgo.com/lite/"),
        ("Instagram", "https://www.instagram.com"),
        ("Wikipedia", "https://en.m.wikipedia.org"),
        ("My IP", "http://httpbin.org/ip"),
    ]

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Button { model.goBack() } label: {
                    Image(systemName: "chevron.left")
                        .frame(width: 28, height: 32)
                }
                .disabled(!model.canGoBack)

                Button { model.goForward() } label: {
                    Image(systemName: "chevron.right")
                        .frame(width: 28, height: 32)
                }
                .disabled(!model.canGoForward)

                TextField("Search Google or enter URL", text: $model.urlText)
                    .font(.footnote.monospaced())
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                    .submitLabel(.go)
                    .onSubmit { model.navigate(model.urlText) }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .background(Color.primary.opacity(0.06))
                    .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.primary.opacity(0.18), lineWidth: 1))

                Button { model.reloadOrStop() } label: {
                    Image(systemName: model.isLoading ? "xmark" : "arrow.clockwise")
                        .frame(width: 28, height: 32)
                }

                Button("Done") { dismiss() }
                    .font(.footnote.weight(.semibold))
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(quickLinks, id: \.0) { item in
                        Button(item.0) {
                            model.navigate(item.1)
                        }
                        .font(.caption2.monospaced())
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(Color.primary.opacity(0.06))
                        .overlay(RoundedRectangle(cornerRadius: 5).stroke(Color.primary.opacity(0.16), lineWidth: 1))
                        .foregroundStyle(Color.primary)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.bottom, 6)
            }

            if model.isLoading && model.progress < 1.0 {
                ProgressView(value: model.progress)
                    .progressViewStyle(.linear)
                    .tint(.primary)
            }

            if !model.lastError.isEmpty {
                Text(model.lastError)
                    .font(.caption2.monospaced())
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(Color.primary.opacity(0.08))
            }

            Divider()

            WaTunneledWebView(listenAddr: listenAddr, model: model)
                .ignoresSafeArea(edges: .bottom)
        }
    }
}
