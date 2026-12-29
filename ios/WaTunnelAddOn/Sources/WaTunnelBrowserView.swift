import SwiftUI
import WebKit
import Network

// ---------------------------------------------------------------------------
// Persisted Shortcuts, History & Search Engine Models
// ---------------------------------------------------------------------------

struct WaBrowserShortcut: Identifiable, Codable, Equatable {
    var id: UUID = UUID()
    var title: String
    var url: String

    static let defaults: [WaBrowserShortcut] = [
        WaBrowserShortcut(title: "DDG Lite", url: "https://lite.duckduckgo.com/lite/"),
        WaBrowserShortcut(title: "Wikipedia", url: "https://en.m.wikipedia.org"),
        WaBrowserShortcut(title: "Google", url: "https://www.google.com"),
        WaBrowserShortcut(title: "Instagram", url: "https://www.instagram.com"),
        WaBrowserShortcut(title: "My IP", url: "https://httpbin.org/ip"),
    ]
}

struct WaBrowserHistoryItem: Identifiable, Codable, Equatable {
    var id: UUID = UUID()
    var title: String
    var url: String
    var date: Date = Date()
}

enum WaSearchEngine: String, CaseIterable, Identifiable {
    case ddgLite = "DDG Lite"
    case ddg = "DuckDuckGo"
    case google = "Google"
    case wikipedia = "Wikipedia"

    var id: String { rawValue }

    func searchURL(for query: String) -> URL? {
        let q = query.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? query
        switch self {
        case .ddgLite: return URL(string: "https://lite.duckduckgo.com/lite/?q=" + q)
        case .ddg: return URL(string: "https://duckduckgo.com/?q=" + q)
        case .google: return URL(string: "https://www.google.com/search?q=" + q)
        case .wikipedia: return URL(string: "https://en.m.wikipedia.org/w/index.php?search=" + q)
        }
    }
}

// ---------------------------------------------------------------------------
// Independent WKContentRuleLists:
//   1. Tracker-Only AdBlock (ON by default — keeps 100% of live JS/images/UI)
//   2. Lite Mode (optional — blocks heavy images/video/webfonts)
// ---------------------------------------------------------------------------

private let kWaTrackerOnlyRulesJSON = """
[
  {
    "trigger": {
      "url-filter": ".*",
      "if-domain": [
        "*doubleclick.net", "*googlesyndication.com", "*google-analytics.com",
        "*googletagmanager.com", "*googletagservices.com", "*googleadservices.com",
        "*adservice.google.com", "*pagead2.googlesyndication.com", "*tpc.googlesyndication.com",
        "*fundingchoicesmessages.google.com", "*analytics.google.com", "*app-measurement.com",
        "*connect.facebook.net", "*pixel.facebook.com", "*an.facebook.com",
        "*analytics.tiktok.com", "*ads-twitter.com", "*analytics.twitter.com",
        "*px.ads.linkedin.com", "*tr.snapchat.com", "*ct.pinterest.com",
        "*adnxs.com", "*adsrvr.org", "*amazon-adsystem.com", "*scorecardresearch.com",
        "*taboola.com", "*outbrain.com", "*criteo.com", "*criteo.net",
        "*pubmatic.com", "*rubiconproject.com", "*openx.net", "*casalemedia.com",
        "*indexww.com", "*bidswitch.net", "*smartadserver.com", "*teads.tv",
        "*hotjar.com", "*fullstory.com", "*clarity.ms", "*segment.io", "*segment.com",
        "*mixpanel.com", "*amplitude.com", "*sentry.io", "*bugsnag.com",
        "*branch.io", "*appsflyer.com", "*adjust.com", "*braze.com", "*onesignal.com",
        "*quantserve.com", "*omtrdc.net", "*demdex.net", "*optimizely.com",
        "*cookielaw.org", "*onetrust.com", "*chartbeat.com", "*parsely.com"
      ]
    },
    "action": { "type": "block" }
  }
]
"""

private let kWaLiteMediaRulesJSON = """
[
  {
    "trigger": { "url-filter": ".*", "resource-type": ["image", "media", "font"] },
    "action": { "type": "block" }
  }
]
"""

// ---------------------------------------------------------------------------
// Per-Tab State (starts on 0-byte Offline Start Page; WKWebView created lazily)
// ---------------------------------------------------------------------------

@MainActor
final class WaBrowserTab: NSObject, ObservableObject, Identifiable, WKNavigationDelegate, WKUIDelegate {
    let id = UUID()

    @Published var isOnStartPage: Bool = true
    @Published var urlText: String = ""
    @Published var pageTitle: String = "Start Page"
    @Published var canGoBack: Bool = false
    @Published var canGoForward: Bool = false
    @Published var isLoading: Bool = false
    @Published var progress: Double = 0.0
    @Published var lastError: String = ""

    fileprivate var webView: WKWebView?
    var onOpenNewTab: ((URLRequest) -> Void)?
    var onRecordHistory: ((String, String) -> Void)?

    private var progressObs: NSKeyValueObservation?
    private var titleObs: NSKeyValueObservation?
    private var backObs: NSKeyValueObservation?
    private var fwdObs: NSKeyValueObservation?
    private var loadingObs: NSKeyValueObservation?

    func ensureWebView(listenAddr: String, ruleLists: [WKContentRuleList]) -> WKWebView {
        if let existing = webView {
            return existing
        }
        let config = WKWebViewConfiguration()
        config.allowsInlineMediaPlayback = true
        for rl in ruleLists {
            config.userContentController.add(rl)
        }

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
        wv.navigationDelegate = self
        wv.uiDelegate = self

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

        self.webView = wv
        return wv
    }

    func applyRuleLists(_ ruleLists: [WKContentRuleList]) {
        guard let uc = webView?.configuration.userContentController else { return }
        uc.removeAllContentRuleLists()
        for rl in ruleLists {
            uc.add(rl)
        }
    }

    func loadRequest(_ req: URLRequest, listenAddr: String, aggressiveCache: Bool, ruleLists: [WKContentRuleList]) {
        guard let url = req.url else { return }
        lastError = ""
        let wv = ensureWebView(listenAddr: listenAddr, ruleLists: ruleLists)
        isOnStartPage = false
        urlText = url.absoluteString
        if pageTitle == "Start Page" {
            pageTitle = url.host ?? url.absoluteString
        }
        var mutableReq = req
        mutableReq.cachePolicy = aggressiveCache ? .returnCacheDataElseLoad : .useProtocolCachePolicy
        mutableReq.timeoutInterval = 45
        wv.load(mutableReq)
    }

    func navigate(rawInput: String, listenAddr: String, searchEngine: WaSearchEngine, aggressiveCache: Bool, ruleLists: [WKContentRuleList]) {
        let trimmed = rawInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        let targetURL: URL?
        if trimmed.hasPrefix("http://") || trimmed.hasPrefix("https://") {
            targetURL = URL(string: trimmed)
        } else if !trimmed.contains(" ") && trimmed.contains(".") {
            targetURL = URL(string: "https://" + trimmed)
        } else {
            targetURL = searchEngine.searchURL(for: trimmed)
        }

        guard let url = targetURL else { return }
        loadRequest(URLRequest(url: url), listenAddr: listenAddr, aggressiveCache: aggressiveCache, ruleLists: ruleLists)
    }

    func goHome() {
        webView?.stopLoading()
        isOnStartPage = true
        lastError = ""
        urlText = ""
        pageTitle = "Start Page"
    }

    func goBack() {
        if isOnStartPage { return }
        if webView?.canGoBack == true {
            webView?.goBack()
        } else {
            goHome()
        }
    }

    func goForward() {
        if isOnStartPage, webView?.url != nil {
            isOnStartPage = false
            urlText = webView?.url?.absoluteString ?? ""
            pageTitle = webView?.title ?? (webView?.url?.host ?? "Page")
            return
        }
        webView?.goForward()
    }

    func reloadOrStop() {
        guard !isOnStartPage else { return }
        if isLoading {
            webView?.stopLoading()
        } else {
            webView?.reloadFromOrigin()
        }
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        if let s = webView.url?.absoluteString { self.urlText = s }
        self.lastError = ""
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        if let s = webView.url?.absoluteString, !s.isEmpty {
            let t = (webView.title?.isEmpty == false) ? webView.title! : (webView.url?.host ?? s)
            onRecordHistory?(t, s)
        }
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

    // Support target="_blank" and "Open in New Tab" links cleanly
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if navigationAction.targetFrame == nil {
            onOpenNewTab?(navigationAction.request)
        }
        return nil
    }
}

// ---------------------------------------------------------------------------
// Shared Browser Store (persists shortcuts, history, search engine, rule toggles)
// ---------------------------------------------------------------------------

@MainActor
final class WaBrowserStore: ObservableObject {
    static let shared = WaBrowserStore()

    @Published var tabs: [WaBrowserTab] = []
    @Published var activeTabID: UUID = UUID()
    @Published var shortcuts: [WaBrowserShortcut] {
        didSet { saveShortcuts() }
    }
    @Published var history: [WaBrowserHistoryItem] {
        didSet { saveHistory() }
    }
    @Published var searchEngine: WaSearchEngine {
        didSet { UserDefaults.standard.set(searchEngine.rawValue, forKey: "WaTunnelV2.searchEngine") }
    }
    @Published var blockTrackers: Bool {
        didSet {
            UserDefaults.standard.set(blockTrackers, forKey: "WaTunnelV2.blockTrackers")
            syncRuleLists()
        }
    }
    @Published var liteMode: Bool {
        didSet {
            UserDefaults.standard.set(liteMode, forKey: "WaTunnelV2.liteMode")
            syncRuleLists()
        }
    }
    @Published var aggressiveCache: Bool {
        didSet { UserDefaults.standard.set(aggressiveCache, forKey: "WaTunnelV2.aggressiveCache") }
    }
    @Published var cacheStatusNote: String = ""

    private var compiledTrackerRuleList: WKContentRuleList?
    private var compiledLiteRuleList: WKContentRuleList?
    private var currentListenAddr: String = "127.0.0.1:8080"

    private init() {
        let ud = UserDefaults.standard
        if let data = ud.data(forKey: "WaTunnelV2.browserShortcuts"),
           let decoded = try? JSONDecoder().decode([WaBrowserShortcut].self, from: data),
           !decoded.isEmpty {
            self.shortcuts = decoded
        } else {
            self.shortcuts = WaBrowserShortcut.defaults
        }

        if let hdata = ud.data(forKey: "WaTunnelV2.browserHistory"),
           let hdec = try? JSONDecoder().decode([WaBrowserHistoryItem].self, from: hdata) {
            self.history = hdec
        } else {
            self.history = []
        }

        if let rawEngine = ud.string(forKey: "WaTunnelV2.searchEngine"),
           let eng = WaSearchEngine(rawValue: rawEngine) {
            self.searchEngine = eng
        } else {
            self.searchEngine = .ddgLite
        }

        if ud.object(forKey: "WaTunnelV2.blockTrackers") == nil {
            self.blockTrackers = true
        } else {
            self.blockTrackers = ud.bool(forKey: "WaTunnelV2.blockTrackers")
        }

        self.liteMode = ud.bool(forKey: "WaTunnelV2.liteMode")
        if ud.object(forKey: "WaTunnelV2.aggressiveCache") == nil {
            self.aggressiveCache = true
        } else {
            self.aggressiveCache = ud.bool(forKey: "WaTunnelV2.aggressiveCache")
        }

        let first = makeWiredTab()
        self.tabs = [first]
        self.activeTabID = first.id

        compileRuleLists()
    }

    func setListenAddr(_ addr: String) {
        currentListenAddr = addr
    }

    var activeTab: WaBrowserTab {
        tabs.first(where: { $0.id == activeTabID }) ?? tabs[0]
    }

    var activeRuleLists: [WKContentRuleList] {
        var lists: [WKContentRuleList] = []
        if blockTrackers, let tr = compiledTrackerRuleList { lists.append(tr) }
        if liteMode, let lm = compiledLiteRuleList { lists.append(lm) }
        return lists
    }

    private func makeWiredTab() -> WaBrowserTab {
        let t = WaBrowserTab()
        t.onOpenNewTab = { [weak self] req in
            guard let self else { return }
            let nt = self.makeWiredTab()
            self.tabs.append(nt)
            self.activeTabID = nt.id
            nt.loadRequest(req, listenAddr: self.currentListenAddr, aggressiveCache: self.aggressiveCache, ruleLists: self.activeRuleLists)
        }
        t.onRecordHistory = { [weak self] title, url in
            self?.recordHistory(title: title, url: url)
        }
        return t
    }

    func newTab() {
        let t = makeWiredTab()
        tabs.append(t)
        activeTabID = t.id
    }

    func closeTab(_ id: UUID) {
        if let idx = tabs.firstIndex(where: { $0.id == id }) {
            tabs[idx].webView?.stopLoading()
            tabs.remove(at: idx)
        }
        if tabs.isEmpty {
            let fresh = makeWiredTab()
            tabs = [fresh]
            activeTabID = fresh.id
        } else if !tabs.contains(where: { $0.id == activeTabID }) {
            activeTabID = tabs.last!.id
        }
    }

    func closeAllTabs() {
        for t in tabs { t.webView?.stopLoading() }
        let fresh = makeWiredTab()
        tabs = [fresh]
        activeTabID = fresh.id
    }

    func recordHistory(title: String, url: String) {
        if let first = history.first, first.url == url {
            if first.title != title {
                history[0].title = title
            }
            return
        }
        history.insert(WaBrowserHistoryItem(title: title, url: url), at: 0)
        if history.count > 50 {
            history = Array(history.prefix(50))
        }
    }

    func clearHistory() {
        history = []
    }

    func addShortcut(title: String, url: String) {
        let t = title.trimmingCharacters(in: .whitespacesAndNewlines)
        var u = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty, !u.isEmpty else { return }
        if !u.hasPrefix("http://") && !u.hasPrefix("https://") {
            u = "https://" + u
        }
        shortcuts.append(WaBrowserShortcut(title: t, url: u))
    }

    func updateShortcut(_ item: WaBrowserShortcut) {
        if let idx = shortcuts.firstIndex(where: { $0.id == item.id }) {
            shortcuts[idx] = item
        }
    }

    func deleteShortcut(_ id: UUID) {
        shortcuts.removeAll(where: { $0.id == id })
    }

    func resetShortcuts() {
        shortcuts = WaBrowserShortcut.defaults
    }

    func clearWebCache() {
        let types: Set<String> = [WKWebsiteDataTypeDiskCache, WKWebsiteDataTypeMemoryCache]
        WKWebsiteDataStore.default().removeData(ofTypes: types, modifiedSince: .distantPast) { [weak self] in
            Task { @MainActor in
                self?.cacheStatusNote = "Disk & memory cache cleared (logins kept)"
            }
        }
    }

    private func saveShortcuts() {
        if let data = try? JSONEncoder().encode(shortcuts) {
            UserDefaults.standard.set(data, forKey: "WaTunnelV2.browserShortcuts")
        }
    }

    private func saveHistory() {
        if let data = try? JSONEncoder().encode(history) {
            UserDefaults.standard.set(data, forKey: "WaTunnelV2.browserHistory")
        }
    }

    private func compileRuleLists() {
        WKContentRuleListStore.default().compileContentRuleList(
            forIdentifier: "WaTunnelTrackerRulesV1",
            encodedContentRuleList: kWaTrackerOnlyRulesJSON
        ) { [weak self] list, _ in
            Task { @MainActor in
                self?.compiledTrackerRuleList = list
                self?.syncRuleLists()
            }
        }
        WKContentRuleListStore.default().compileContentRuleList(
            forIdentifier: "WaTunnelLiteMediaRulesV1",
            encodedContentRuleList: kWaLiteMediaRulesJSON
        ) { [weak self] list, _ in
            Task { @MainActor in
                self?.compiledLiteRuleList = list
                self?.syncRuleLists()
            }
        }
    }

    private func syncRuleLists() {
        let lists = activeRuleLists
        for t in tabs {
            t.applyRuleLists(lists)
        }
    }
}

// ---------------------------------------------------------------------------
// Zero-Reload Tab WebView Host Container
// ---------------------------------------------------------------------------

private struct WaTabWebViewHost: UIViewRepresentable {
    let webView: WKWebView

    func makeUIView(context: Context) -> UIView {
        let container = UIView(frame: .zero)
        attach(webView, to: container)
        return container
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        if uiView.subviews.first !== webView {
            for sub in uiView.subviews { sub.removeFromSuperview() }
            attach(webView, to: uiView)
        }
    }

    private func attach(_ wv: WKWebView, to container: UIView) {
        wv.removeFromSuperview()
        wv.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(wv)
        NSLayoutConstraint.activate([
            wv.topAnchor.constraint(equalTo: container.topAnchor),
            wv.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            wv.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            wv.trailingAnchor.constraint(equalTo: container.trailingAnchor),
        ])
    }
}

// ---------------------------------------------------------------------------
// Main Full-Screen Browser View
// ---------------------------------------------------------------------------

struct WaTunnelBrowserView: View {
    @ObservedObject var controller: WaTunnelAddOnController
    @StateObject private var store = WaBrowserStore.shared
    @Environment(\.dismiss) private var dismiss

    @State private var addressInput: String = ""
    @State private var showTabsSheet: Bool = false
    @State private var showHistorySheet: Bool = false
    @State private var showAddShortcut: Bool = false
    @State private var editingShortcut: WaBrowserShortcut?
    @State private var shortcutTitleInput: String = ""
    @State private var shortcutURLInput: String = ""

    var body: some View {
        WaBrowserActiveTabView(
            controller: controller,
            store: store,
            tab: store.activeTab,
            addressInput: $addressInput,
            showTabsSheet: $showTabsSheet,
            showHistorySheet: $showHistorySheet,
            showAddShortcut: $showAddShortcut,
            editingShortcut: $editingShortcut,
            shortcutTitleInput: $shortcutTitleInput,
            shortcutURLInput: $shortcutURLInput,
            onDismiss: { dismiss() }
        )
        .onAppear {
            store.setListenAddr(controller.listenAddr)
        }
        .sheet(isPresented: $showTabsSheet) {
            tabsSheet
        }
        .sheet(isPresented: $showHistorySheet) {
            historySheet
        }
        .sheet(isPresented: $showAddShortcut) {
            shortcutEditorSheet(isNew: true)
        }
        .sheet(item: $editingShortcut) { _ in
            shortcutEditorSheet(isNew: false)
        }
    }

    private var tabsSheet: some View {
        NavigationStack {
            List {
                ForEach(store.tabs) { tab in
                    Button {
                        store.activeTabID = tab.id
                        addressInput = tab.isOnStartPage ? "" : tab.urlText
                        showTabsSheet = false
                    } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(tab.pageTitle)
                                    .font(.subheadline.weight(tab.id == store.activeTabID ? .bold : .regular))
                                    .lineLimit(1)
                                Text(tab.isOnStartPage ? "Offline Start Page (0 msgs)" : tab.urlText)
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            Spacer()
                            if tab.id == store.activeTabID {
                                Image(systemName: "checkmark")
                                    .font(.caption.weight(.semibold))
                            }
                        }
                    }
                    .swipeActions {
                        Button(role: .destructive) {
                            store.closeTab(tab.id)
                        } label: {
                            Label("Close", systemImage: "xmark")
                        }
                    }
                }
            }
            .navigationTitle("Tabs (\(store.tabs.count))")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Close All", role: .destructive) {
                        store.closeAllTabs()
                        addressInput = ""
                        showTabsSheet = false
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    HStack {
                        Button {
                            store.newTab()
                            addressInput = ""
                            showTabsSheet = false
                        } label: {
                            Image(systemName: "plus")
                        }
                        Button("Done") { showTabsSheet = false }
                    }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private var historySheet: some View {
        NavigationStack {
            Group {
                if store.history.isEmpty {
                    VStack(spacing: 8) {
                        Text("No history yet")
                            .font(.subheadline.monospaced())
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    List {
                        ForEach(store.history) { item in
                            Button {
                                store.activeTab.navigate(
                                    rawInput: item.url,
                                    listenAddr: controller.listenAddr,
                                    searchEngine: store.searchEngine,
                                    aggressiveCache: store.aggressiveCache,
                                    ruleLists: store.activeRuleLists
                                )
                                addressInput = item.url
                                showHistorySheet = false
                            } label: {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(item.title)
                                        .font(.subheadline)
                                        .lineLimit(1)
                                    Text(item.url)
                                        .font(.caption2.monospaced())
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                            }
                        }
                    }
                }
            }
            .navigationTitle("History")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    if !store.history.isEmpty {
                        Button("Clear", role: .destructive) {
                            store.clearHistory()
                        }
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { showHistorySheet = false }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private func shortcutEditorSheet(isNew: Bool) -> some View {
        NavigationStack {
            Form {
                Section("Shortcut") {
                    TextField("Name (e.g. News)", text: $shortcutTitleInput)
                    TextField("URL (e.g. https://lite.cnn.com)", text: $shortcutURLInput)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                }
            }
            .navigationTitle(isNew ? "Add Shortcut" : "Edit Shortcut")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        showAddShortcut = false
                        editingShortcut = nil
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        if isNew {
                            store.addShortcut(title: shortcutTitleInput, url: shortcutURLInput)
                            showAddShortcut = false
                        } else if var item = editingShortcut {
                            item.title = shortcutTitleInput.trimmingCharacters(in: .whitespacesAndNewlines)
                            var u = shortcutURLInput.trimmingCharacters(in: .whitespacesAndNewlines)
                            if !u.hasPrefix("http://") && !u.hasPrefix("https://") && !u.isEmpty {
                                u = "https://" + u
                            }
                            item.url = u
                            store.updateShortcut(item)
                            editingShortcut = nil
                        }
                    }
                    .disabled(shortcutTitleInput.trimmingCharacters(in: .whitespaces).isEmpty ||
                              shortcutURLInput.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
        }
        .presentationDetents([.medium])
    }
}

private struct WaBrowserActiveTabView: View {
    @ObservedObject var controller: WaTunnelAddOnController
    @ObservedObject var store: WaBrowserStore
    @ObservedObject var tab: WaBrowserTab

    @Binding var addressInput: String
    @Binding var showTabsSheet: Bool
    @Binding var showHistorySheet: Bool
    @Binding var showAddShortcut: Bool
    @Binding var editingShortcut: WaBrowserShortcut?
    @Binding var shortcutTitleInput: String
    @Binding var shortcutURLInput: String
    let onDismiss: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            // Top Chrome: URL Bar + Live Speed Badge + Done
            VStack(spacing: 6) {
                HStack(spacing: 8) {
                    HStack(spacing: 6) {
                        Image(systemName: tab.isOnStartPage ? "magnifyingglass" : (tab.urlText.hasPrefix("https://") ? "lock.fill" : "globe"))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        TextField("Search \(store.searchEngine.rawValue) or enter URL", text: $addressInput)
                            .font(.footnote.monospaced())
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .keyboardType(.URL)
                            .submitLabel(.go)
                            .onSubmit {
                                openURL(addressInput)
                            }
                        if !addressInput.isEmpty {
                            Button {
                                addressInput = ""
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .background(Color.primary.opacity(0.06))
                    .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.primary.opacity(0.18), lineWidth: 1))
                    .clipShape(RoundedRectangle(cornerRadius: 8))

                    Button("Done") { onDismiss() }
                        .font(.footnote.weight(.semibold))
                }

                // Live Telemetry Strip (always visible: kbps + msgs + active filters)
                HStack(spacing: 8) {
                    HStack(spacing: 4) {
                        Circle()
                            .fill(controller.stats.running ? Color.primary : Color.secondary.opacity(0.4))
                            .frame(width: 6, height: 6)
                        Text("↓ \(controller.stats.rxSpeedText)")
                            .font(.caption2.monospaced().weight(.semibold))
                        Text("↑ \(controller.stats.txSpeedText)")
                            .font(.caption2.monospaced())
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Text("\(controller.stats.messagesSent + controller.stats.messagesRecv) msgs")
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                    if store.blockTrackers {
                        Text("ADBLK")
                            .font(.caption2.monospaced())
                            .padding(.horizontal, 4)
                            .padding(.vertical, 1)
                            .overlay(RoundedRectangle(cornerRadius: 3).stroke(Color.primary.opacity(0.35), lineWidth: 1))
                    }
                    if store.liteMode {
                        Text("LITE")
                            .font(.caption2.monospaced().weight(.bold))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .overlay(RoundedRectangle(cornerRadius: 3).stroke(Color.primary, lineWidth: 1))
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.top, 8)
            .padding(.bottom, 6)

            if !tab.isOnStartPage && tab.isLoading && tab.progress < 1.0 {
                ProgressView(value: tab.progress)
                    .progressViewStyle(.linear)
                    .tint(.primary)
            }

            if !tab.lastError.isEmpty {
                Text(tab.lastError)
                    .font(.caption2.monospaced())
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(Color.primary.opacity(0.08))
            }

            Divider()

            // Main Content: 0-Byte Offline Start Page OR Active WKWebView
            if tab.isOnStartPage {
                offlineStartPage
            } else if let wv = tab.webView {
                WaTabWebViewHost(webView: wv)
            } else {
                offlineStartPage
            }

            Divider()

            // Safari-Style Bottom Toolbar
            HStack {
                Button {
                    tab.goBack()
                    addressInput = tab.isOnStartPage ? "" : tab.urlText
                } label: {
                    Image(systemName: "chevron.left")
                        .frame(maxWidth: .infinity, minHeight: 40)
                }
                .disabled(tab.isOnStartPage)

                Button {
                    tab.goForward()
                    addressInput = tab.isOnStartPage ? "" : tab.urlText
                } label: {
                    Image(systemName: "chevron.right")
                        .frame(maxWidth: .infinity, minHeight: 40)
                }
                .disabled(!tab.canGoForward && !(tab.isOnStartPage && tab.webView?.url != nil))

                Button {
                    tab.goHome()
                    addressInput = ""
                } label: {
                    Image(systemName: tab.isOnStartPage ? "house.fill" : "house")
                        .frame(maxWidth: .infinity, minHeight: 40)
                }

                if !tab.isOnStartPage, let shareURL = URL(string: tab.urlText) {
                    ShareLink(item: shareURL) {
                        Image(systemName: "square.and.arrow.up")
                            .frame(maxWidth: .infinity, minHeight: 40)
                    }
                } else {
                    Button {
                        showHistorySheet = true
                    } label: {
                        Image(systemName: "clock")
                            .frame(maxWidth: .infinity, minHeight: 40)
                    }
                }

                Button {
                    store.liteMode.toggle()
                } label: {
                    Image(systemName: store.liteMode ? "bolt.fill" : "bolt")
                        .frame(maxWidth: .infinity, minHeight: 40)
                }

                Button {
                    showTabsSheet = true
                } label: {
                    ZStack {
                        RoundedRectangle(cornerRadius: 4)
                            .stroke(Color.primary, lineWidth: 1.5)
                            .frame(width: 20, height: 20)
                        Text("\(store.tabs.count)")
                            .font(.caption2.monospaced().weight(.bold))
                    }
                    .frame(maxWidth: .infinity, minHeight: 40)
                }

                Button {
                    tab.reloadOrStop()
                } label: {
                    Image(systemName: tab.isLoading ? "xmark" : "arrow.clockwise")
                        .frame(maxWidth: .infinity, minHeight: 40)
                }
                .disabled(tab.isOnStartPage)
            }
            .foregroundStyle(Color.primary)
            .padding(.horizontal, 4)
            .padding(.vertical, 2)
        }
        .onChange(of: tab.urlText) { _, newVal in
            if !tab.isOnStartPage {
                addressInput = newVal
            }
        }
        .onAppear {
            addressInput = tab.isOnStartPage ? "" : tab.urlText
        }
    }

    private var offlineStartPage: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("WABROWSER · 0-RTT")
                        .font(.caption.monospaced().weight(.bold))
                    Text("Offline start page — 0 bytes sent until you open a link or search.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.primary.opacity(0.05))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.primary.opacity(0.14), lineWidth: 1))
                .clipShape(RoundedRectangle(cornerRadius: 8))

                // Shortcuts Header + Grid
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text("SHORTCUTS")
                            .font(.caption2.monospaced())
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button {
                            showHistorySheet = true
                        } label: {
                            Label("History", systemImage: "clock")
                                .font(.caption.monospaced())
                        }
                        .foregroundStyle(Color.primary)
                        .padding(.trailing, 8)
                        Button {
                            shortcutTitleInput = ""
                            shortcutURLInput = ""
                            showAddShortcut = true
                        } label: {
                            Label("Add", systemImage: "plus")
                                .font(.caption.monospaced().weight(.semibold))
                        }
                        .foregroundStyle(Color.primary)
                    }

                    LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible()), GridItem(.flexible())], spacing: 10) {
                        ForEach(store.shortcuts) { sc in
                            Button {
                                openURL(sc.url)
                            } label: {
                                VStack(spacing: 6) {
                                    Text(String(sc.title.prefix(2)).uppercased())
                                        .font(.headline.monospaced().weight(.bold))
                                        .frame(width: 38, height: 38)
                                        .background(Color.primary.opacity(0.08))
                                        .clipShape(RoundedRectangle(cornerRadius: 8))
                                    Text(sc.title)
                                        .font(.caption.monospaced())
                                        .lineLimit(1)
                                }
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 10)
                                .padding(.horizontal, 6)
                                .background(Color.primary.opacity(0.04))
                                .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.primary.opacity(0.14), lineWidth: 1))
                                .clipShape(RoundedRectangle(cornerRadius: 8))
                            }
                            .foregroundStyle(Color.primary)
                            .contextMenu {
                                Button("Edit") {
                                    shortcutTitleInput = sc.title
                                    shortcutURLInput = sc.url
                                    editingShortcut = sc
                                }
                                Button("Delete", role: .destructive) {
                                    store.deleteShortcut(sc.id)
                                }
                            }
                        }
                    }

                    Text("Long-press any shortcut to edit or delete.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }

                // Default Search Engine Picker
                VStack(alignment: .leading, spacing: 8) {
                    Text("DEFAULT SEARCH ENGINE")
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(WaSearchEngine.allCases) { eng in
                                Button(eng.rawValue) {
                                    store.searchEngine = eng
                                }
                                .font(.caption.monospaced().weight(store.searchEngine == eng ? .bold : .regular))
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(store.searchEngine == eng ? Color.primary : Color.primary.opacity(0.05))
                                .foregroundStyle(store.searchEngine == eng ? Color(uiColor: .systemBackground) : Color.primary)
                                .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.primary.opacity(0.18), lineWidth: 1))
                                .clipShape(RoundedRectangle(cornerRadius: 6))
                            }
                        }
                    }
                }

                // Data & Cache Controls
                VStack(alignment: .leading, spacing: 10) {
                    Text("DATA & CACHE CONTROLS")
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)

                    Toggle(isOn: $store.blockTrackers) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Tracker-Only AdBlock")
                                .font(.footnote.weight(.medium))
                            Text("Blocks invisible ads/trackers inside WebKit (keeps 100% live JS & images)")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .tint(.primary)

                    Toggle(isOn: $store.liteMode) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Lite Mode (Block Images/Video/Fonts)")
                                .font(.footnote.weight(.medium))
                            Text("Optional extra savings when you only need fast text")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .tint(.primary)

                    Toggle(isOn: $store.aggressiveCache) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Strong Disk Cache")
                                .font(.footnote.weight(.medium))
                            Text("Serve saved pages locally without re-checking (Reload fetches fresh)")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .tint(.primary)

                    HStack(spacing: 10) {
                        Button("Clear Cache") {
                            store.clearWebCache()
                        }
                        .font(.caption.monospaced().weight(.semibold))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .background(Color.primary.opacity(0.06))
                        .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.primary.opacity(0.2), lineWidth: 1))
                        .foregroundStyle(Color.primary)

                        Button("Reset Shortcuts") {
                            store.resetShortcuts()
                        }
                        .font(.caption.monospaced())
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .background(Color.primary.opacity(0.04))
                        .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.primary.opacity(0.16), lineWidth: 1))
                        .foregroundStyle(Color.primary)
                    }

                    if !store.cacheStatusNote.isEmpty {
                        Text(store.cacheStatusNote)
                            .font(.caption2.monospaced())
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(12)
                .background(Color.primary.opacity(0.04))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.primary.opacity(0.12), lineWidth: 1))
                .clipShape(RoundedRectangle(cornerRadius: 8))
            }
            .padding(16)
        }
    }

    private func openURL(_ raw: String) {
        tab.navigate(
            rawInput: raw,
            listenAddr: controller.listenAddr,
            searchEngine: store.searchEngine,
            aggressiveCache: store.aggressiveCache,
            ruleLists: store.activeRuleLists
        )
        addressInput = tab.urlText
    }
}
