import Cocoa

private let kInternetEventClass = AEEventClass(0x4755524C)  // 'GURL'
private let kAEGetURL           = AEEventID(0x4755524C)     // 'GURL'
private let keyDirectObject     = AEKeyword(0x2D2D2D2D)     // '----'
private let keySenderPID        = AEKeyword(0x73706964)     // 'spid'

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var engine: Engine?
    /// Where links go when no config has ever loaded. A link that vanishes is
    /// worse than one in the wrong browser, and Safari is the one browser that
    /// is always installed. A config that fails on reload never gets here: the
    /// previous engine keeps running.
    private static let fallback = BrowserSpec(bundleId: "com.apple.Safari", args: [])
    private var statusItem: NSStatusItem?
    /// bundle id -> human name, so building the menu does not hit LaunchServices
    /// once per item every time it opens.
    private var browserNames: [String: String] = [:]
    /// `.app` -> its Mach-O, so the relay path does not re-read Info.plist.
    private var executables: [URL: URL?] = [:]
    /// bundle id -> `.app`, so the hot path does not ask LaunchServices twice
    /// for the same answer.
    private var appURLs: [String: URL?] = [:]
    /// fork/exec is cheap but not free, and nothing waits on the result.
    private let spawnQueue = DispatchQueue(label: "com.finch.browser.spawn", qos: .userInitiated)

    func applicationWillFinishLaunching(_ notification: Notification) {
        NSAppleEventManager.shared().setEventHandler(
            self,
            andSelector: #selector(handleURL(_:reply:)),
            forEventClass: kInternetEventClass,
            andEventID: kAEGetURL
        )
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // The CLI modes run beside the installed app, so they must not write
        // to its log or put a second icon in the menu bar.
        let args = CommandLine.arguments.dropFirst()
        if let ti = args.firstIndex(of: "--test"), args.indices.contains(ti + 1) {
            Trace.shared.toFile = false
            reloadEngine()
            testURL(String(args[ti + 1]))
            exit(0)
        }
        if let bi = args.firstIndex(of: "--bench"),
           args.indices.contains(bi + 1), args.indices.contains(bi + 2) {
            Trace.shared.toFile = false
            reloadEngine()
            bench(n: Int(args[bi + 1]) ?? 10_000, url: String(args[bi + 2]))
            exit(0)
        }

        reloadEngine()
        ProfileWindow.requestAccessIfNeeded(engine?.targets ?? [])
        setupMenuBar()
        signal(SIGHUP) { _ in
            DispatchQueue.main.async { (NSApp.delegate as? AppDelegate)?.reloadEngine() }
        }
    }

    // MARK: - Hot path

    @objc func handleURL(_ event: NSAppleEventDescriptor, reply: NSAppleEventDescriptor) {
        guard let raw = event.paramDescriptor(forKeyword: keyDirectObject)?.stringValue else { return }
        route(raw, event: event)
    }

    /// Local files (`odoc`), such as an `.html` file opened from Finder, an
    /// editor or `open foo.html`. Finch claims no document types, but picking a
    /// default browser in System Settings binds `public.html` to it anyway, and
    /// without this AppKit answers with "Finch cannot open files in the 'HTML
    /// text' format". A `file://` URL routes like any link, so it lands in the
    /// config's default browser. Links never come through here: the `GURL`
    /// handler above replaces AppKit's, so this only ever sees files.
    func application(_ application: NSApplication, open urls: [URL]) {
        // A cold launch by a file delivers it before applicationDidFinishLaunching
        // has loaded the config; load it now rather than send it to Safari.
        if engine == nil { reloadEngine() }
        let event = NSAppleEventManager.shared().currentAppleEvent
        for url in urls { route(url.absoluteString, event: event) }
    }

    private func route(_ raw: String, event: NSAppleEventDescriptor?) {
        let trace = RouteTrace()
        let result = engine?.resolve(raw) ?? Resolution(browser: Self.fallback, url: raw)
        if engine == nil { trace.note = "no config loaded" }
        trace.mark("resolve")
        // Not used for routing — it says which app a slow link came from. The
        // bundle id where there is one, else the executable name, so a non-app
        // sender reads as "osascript" rather than an unexplained blank.
        let opener = event.map(openerBundleId(from:)) ?? ""
        let from = opener.isEmpty ? (event.map(senderExecutableName(from:)) ?? "") : opener
        trace.mark("opener")
        let id = RouteHistory.shared.record(opener: from,
                               original: raw,
                               final: result.url,
                               bundleId: result.browser.bundleId)
        trace.mark("record")
        trace.from = from
        // A rewrite can return a string that is not a URL. Opening the link as
        // it arrived beats crashing, which would cost a cold start and the link.
        guard let url = URL(string: result.url) ?? URL(string: raw) else {
            trace.emit("badurl")
            return
        }
        open(url: url, spec: result.browser, trace: trace, entry: id)
    }

    /// Bundle id of the sending app. Must come from the event's sender pid, not
    /// `frontmostApplication`: handling a GURL event makes Finch frontmost, so
    /// that answers "com.finch.browser" for every link.
    private func openerBundleId(from event: NSAppleEventDescriptor) -> String {
        let mine = Bundle.main.bundleIdentifier
        if let pid = event.attributeDescriptor(forKeyword: keySenderPID)?.int32Value, pid > 0,
           let app = NSRunningApplication(processIdentifier: pid),
           let bundleId = app.bundleIdentifier, bundleId != mine {
            return bundleId
        }
        let front = NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? ""
        return front == mine ? "" : front
    }

    /// Executable name for senders that are not apps and have no bundle id.
    private func senderExecutableName(from event: NSAppleEventDescriptor) -> String {
        guard let pid = event.attributeDescriptor(forKeyword: keySenderPID)?.int32Value, pid > 0
        else { return "" }
        var buf = [CChar](repeating: 0, count: 256)
        guard proc_name(pid, &buf, UInt32(buf.count)) > 0 else { return "" }
        return String(cString: buf)
    }

    private func open(url: URL, spec: BrowserSpec, trace: RouteTrace, entry: Int) {
        guard let appURL = appURL(for: spec.bundleId) else {
            // Deliberately not NSWorkspace.open(url): Finch is the default
            // handler, so that would hand the URL straight back to Finch.
            trace.emit("notfound=\(spec.bundleId)")
            return
        }
        trace.mark("lookup")
        // The completion handler is where the real answer is: everything above
        // it is bookkeeping, and the open only returns once LaunchServices has
        // handed the URL to the browser process.
        func done(_ via: String) -> (NSRunningApplication?, Error?) -> Void {
            return { _, err in
                trace.mark("handoff")
                self.settle(entry, trace, "-> \(spec.bundleId) via=\(via)" + (err == nil ? "" : " err=\(err!)"))
            }
        }

        let cfg = NSWorkspace.OpenConfiguration()
        if spec.args.isEmpty {
            NSWorkspace.shared.open([url], withApplicationAt: appURL, configuration: cfg,
                                    completionHandler: done("open"))
            trace.mark("issue")
            return
        }

        // macOS drops launch arguments when the app is already running, so a
        // profile flag would be ignored. A browser that is not running yet has
        // no such problem: launch it normally and the arguments are honoured.
        let running = !NSRunningApplication.runningApplications(withBundleIdentifier: spec.bundleId).isEmpty
        trace.mark("running")
        if !running {
            cfg.arguments = spec.args + [url.absoluteString]
            NSWorkspace.shared.openApplication(at: appURL, configuration: cfg,
                                               completionHandler: done("launch"))
            trace.mark("issue")
            return
        }

        // Already running, so the arguments have to reach it on a fresh command
        // line — or, for a Chromium browser, straight down the socket a relay
        // process would have used. That is the whole latency of a
        // profile-routed link, so it is worth the one unsupported dependency;
        // Singleton falls back here on anything it does not understand.
        guard let exe = executable(of: appURL) else {
            cfg.arguments = spec.args + [url.absoluteString]
            cfg.createsNewApplicationInstance = true
            NSWorkspace.shared.openApplication(at: appURL, configuration: cfg,
                                               completionHandler: done("newinstance"))
            trace.mark("issue")
            return
        }
        trace.mark("exe")
        let argv = [exe.path] + spec.args + [url.absoluteString]
        let socket = Singleton.socketPath(bundleId: spec.bundleId)
        spawnQueue.async {
            // Otherwise a work link can land in a new window when the Meet
            // PWA was the profile's last window. See ProfileWindow.swift.
            let focus = ProfileWindow.focus(bundleId: spec.bundleId, args: spec.args)
            trace.mark("focus")
            if focus != "noapps" { trace.note = "focus=\(focus)" }
            if let socket {
                switch Singleton.send(argv: argv, to: socket) {
                case .ack:
                    trace.mark("socket")
                    self.activate(appURL) {
                        trace.mark("activate")
                        self.settle(entry, trace, "-> \(spec.bundleId) via=socket")
                    }
                    return
                case .declined(let why):
                    trace.mark("socketdeclined")
                    trace.note = "socket declined: \(why)"
                case .unreachable(let why):
                    trace.mark("socketmiss")
                    trace.note = "socket unreachable: \(why)"
                }
            }
            // Spawning the bundle's executable is the same thing
            // `open -n -a <app> --args …` does — single-instance browsers hand
            // the URL to the running process and exit — minus LaunchServices'
            // launch machinery, which measured ~70ms slower and spiked past
            // 250ms under load.
            let p = Process()
            p.executableURL = exe
            p.arguments = argv
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
            // The relay process exits once the running browser has the URL,
            // which is the moment the user is waiting for. Nothing blocks on
            // it; the handler only exists so the log says how long it took.
            p.terminationHandler = { _ in
                trace.mark("relay")
                self.activate(appURL) {
                    trace.mark("activate")
                    self.settle(entry, trace, "-> \(spec.bundleId) via=relay")
                }
            }
            do { try p.run() } catch {
                self.settle(entry, trace, "-> \(spec.bundleId) via=relay spawnerr=\(error)")
                return
            }
            trace.mark("spawn")
        }
        trace.mark("issue")
    }

    /// Bring the browser forward. Neither the singleton socket nor a bare
    /// fork/exec raises a window — only a LaunchServices open does, which is
    /// why the no-args path never needed this — and a tab you cannot see has
    /// not really opened.
    ///
    /// `NSRunningApplication.activate` is the obvious call and the wrong one:
    /// it is deprecated on macOS 14+, it is an AppKit call being made from a
    /// background queue, and a `.prohibited` app is never frontmost enough for
    /// macOS to honour it on another app's behalf. It measured 2.7ms and did
    /// nothing. Asking LaunchServices to open the app with no URLs is the
    /// supported path, and was checked not to add a tab (37 open, 37 after).
    private func activate(_ appURL: URL, then done: @escaping () -> Void) {
        NSWorkspace.shared.openApplication(at: appURL,
                                           configuration: NSWorkspace.OpenConfiguration()) { _, _ in
            done()
        }
    }

    /// Close out a route: write the trace line, and put the figure in the menu
    /// so "that one felt slow" can be checked without opening a log file.
    private func settle(_ entry: Int, _ trace: RouteTrace, _ summary: String) {
        let ms = trace.elapsedMs
        trace.emit(summary)
        DispatchQueue.main.async { RouteHistory.shared.finish(entry, ms: ms) }
    }

    /// `Finch.app/Contents/MacOS/Finch` for a given `.app`. Cached: it means
    /// reading the bundle's Info.plist, which is not free and never changes.
    private func executable(of appURL: URL) -> URL? {
        if let cached = executables[appURL] { return cached }
        let exe = Bundle(url: appURL)?.executableURL
        executables[appURL] = exe
        return exe
    }

    /// Cached LaunchServices lookup — ~1ms per route otherwise, for an answer
    /// that only changes when a browser is installed or moved. Reloading the
    /// config clears it, which is the one moment the user is thinking about
    /// which browsers exist.
    private func appURL(for bundleId: String) -> URL? {
        if let cached = appURLs[bundleId] { return cached }
        let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleId)
        appURLs[bundleId] = url
        return url
    }

    // MARK: - Helpers

    private func reloadEngine() {
        appURLs.removeAll(); executables.removeAll(); browserNames.removeAll()
        spawnQueue.async { ProfileWindow.clearCache() }
        let keeping = engine == nil ? "links go to Safari until it loads" : "keeping the previous config"
        guard let loaded = loadConfig() else { Trace.shared.report("config not loaded; \(keeping)"); return }
        do {
            engine = try Engine(loaded: loaded)
            if Trace.shared.toFile { Trace.shared.report("config loaded") }
        } catch {
            Trace.shared.report("config rejected: \(error); \(keeping)")
        }
    }

    private func testURL(_ raw: String) {
        guard let engine else { print("finch: no config loaded"); return }
        let result = engine.resolve(raw)
        print("URL:     \(raw)")
        print("Final:   \(result.url)")
        print("Browser: \(result.browser.bundleId)")
        if !result.browser.args.isEmpty { print("Args:    \(result.browser.args.joined(separator: " "))") }
    }

    private func bench(n: Int, url: String) {
        guard let engine else { print("finch: no config loaded"); return }
        for _ in 0 ..< min(n / 10, 1_000) {
            _ = engine.resolve(url)
        }
        let start = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)
        for _ in 0 ..< n {
            _ = engine.resolve(url)
        }
        let elapsed = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) - start
        let nsPerOp = elapsed / UInt64(n)
        let usPerOp = Double(elapsed) / Double(n) / 1_000
        print("Benchmark: \(n) iterations")
        print("Total:     \(elapsed / 1_000_000)ms")
        print("Per-op:    \(nsPerOp)ns  (\(String(format: "%.2f", usPerOp))µs)")
        let r = engine.resolve(url)
        print("URL:       \(url)")
        print("Browser:   \(r.browser.bundleId)")
    }

    private func setupMenuBar() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem?.button?.title = "🐦"
        let menu = NSMenu()
        menu.delegate = self          // items built lazily in menuNeedsUpdate
        statusItem?.menu = menu
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()

        let header = NSMenuItem(title: "Recent Links", action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)

        let recent = RouteHistory.shared.recent
        if recent.isEmpty {
            let empty = NSMenuItem(title: "  None yet", action: nil, keyEquivalent: "")
            empty.isEnabled = false
            menu.addItem(empty)
        } else {
            for entry in recent { menu.addItem(recentItem(for: entry)) }
        }

        menu.addItem(.separator())
        let reload = NSMenuItem(title: "Reload Config", action: #selector(reloadConfig), keyEquivalent: "r")
        reload.target = self
        menu.addItem(reload)
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit Finch", action: #selector(NSApp.terminate), keyEquivalent: "q")
    }

    /// One recent route: "  github.com/foo/bar \u{2192} Chrome". Click copies the URL.
    private func recentItem(for entry: RouteEntry) -> NSMenuItem {
        let target = browserName(entry.bundleId)
        let took = entry.ms.map { String(format: "  %.0fms", $0) } ?? ""
        let item = NSMenuItem(title: "  \(shorten(entry.final)) \u{2192} \(target)\(took)",
                              action: #selector(copyRecentURL(_:)), keyEquivalent: "")
        item.target = self
        item.representedObject = entry.final
        var tip = entry.final + "\n\u{2192} " + entry.bundleId
        if !entry.opener.isEmpty { tip += "\nfrom \(entry.opener)" }
        if entry.rewritten { tip += "\nrewritten from \(entry.original)" }
        tip += "\n\nClick to copy URL"
        item.toolTip = tip
        return item
    }

    /// Drop the scheme and elide the middle — menu items are read at a glance.
    private func shorten(_ url: String, max: Int = 52) -> String {
        var s = url
        for prefix in ["https://", "http://"] where s.hasPrefix(prefix) {
            s = String(s.dropFirst(prefix.count))
        }
        if s.hasPrefix("www.") { s = String(s.dropFirst(4)) }
        guard s.count > max else { return s }
        return "\(s.prefix(max - 18))\u{2026}\(s.suffix(15))"
    }

    private func browserName(_ bundleId: String) -> String {
        if let cached = browserNames[bundleId] { return cached }
        let name: String
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleId) {
            name = FileManager.default.displayName(atPath: url.path)
                .replacingOccurrences(of: ".app", with: "")
        } else {
            name = bundleId   // not installed — the raw id is the useful bit here
        }
        browserNames[bundleId] = name
        return name
    }

    @objc private func reloadConfig() { reloadEngine() }

    @objc private func copyRecentURL(_ sender: NSMenuItem) {
        guard let url = sender.representedObject as? String else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(url, forType: .string)
    }

}
