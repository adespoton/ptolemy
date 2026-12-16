// SPDX-License-Identifier: GPL-2.0-or-later
import AppKit
import UniformTypeIdentifiers

/* The machines are always listed; the selected one has one large button whose words say what it does now (Start Tiger, Show Tiger's Window,
 * Continue Installation, Finish Setup); a new machine is made in its own sheet. The window, its look and the sheets: Launcher.swift. */
final class PtolemyApp: NSObject, NSApplicationDelegate, NSWindowDelegate, NSDraggingDestination, NSUserInterfaceValidations,
    NSMenuDelegate
{
    private var window: NSWindow!, library: ProductLibrary!, ui: MainWindow!, form: NewMachineForm?, bare: BareMachineForm?
    private var urls = [URL](), items = [Installation?](), index = 0, installer: URL?, identity: InstallerIdentity?,
        message = ""
    private var pendingPackage: URL?
    private var quitting = false
    /* Security token for ptolemy:// URLs: a web page does not know it, so it cannot drive a guest.
     * The token can be exposed to AppleScript only when exposeTokenViaAppleScript is on. */
    private var securityToken: String?, exposeTokenViaAppleScript = false
    private weak var tokenFieldRef: NSTextField?
    private let tokenFileName = "security-token"
    private let lock = NSLock()
    /* Multiple VMs: running tracks every machine whose engine process is alive.
     * processes maps each running folder to its engine Process, started records
     * when each one began. setupInProgress serializes machine startup so two
     * machines never mount their disks at once, but once started any number of
     * VMs can run side by side. */
    private var running: Set<URL> = []
    private var processes: [URL: Process] = [:]
    private var started: [URL: Date] = [:]
    private var setupInProgress = false
    private var cancelled = false
    private var resources: ProductResources { ProductResources(root: Bundle.main.resourceURL!) }
    func applicationDidFinishLaunching(_ n: Notification) {
        if let chosen = PtolemyApp.machinesFolderChosen, !directoryExists(chosen) {  // its disk is not connected
            let a = NSAlert()
            a.messageText = PT("The machines folder is not available")
            a.informativeText = PT("%@\n\nConnect the disk it is on and open Ptolemy again, or use the default folder.", chosen.path)
            a.addButton(withTitle: PT("Quit"))
            a.addButton(withTitle: PT("Use the Default Folder"))
            if a.runModal() == .alertFirstButtonReturn {
                NSApp.terminate(nil)
                return
            }
            UserDefaults.standard.removeObject(forKey: "MachinesFolder")
        }
        do { library = try ProductLibrary(root: PtolemyApp.machinesFolderChosen) } catch {
            NSAlert(error: error).runModal()
            NSApp.terminate(nil)
            return
        }
        NSApp.setActivationPolicy(.regular)
        ui = MainWindow(target: self)
        window = ui.window
        window.delegate = self
        window.center()
        window.setFrameAutosaveName("PtolemyLauncher")
        ui.sidebar.selected = { [weak self] i in self?.select(i) }
        ui.sidebar.moved = { [weak self] from, to in self?.move(from, to) }
        NSApp.mainMenu = mainMenu(target: self)
        /* A second display connected: say how a machine goes on it. */
        var displays = NSScreen.screens.count
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) {
            [weak self] _ in
            defer { displays = NSScreen.screens.count }
            guard NSScreen.screens.count > displays, let name = NSScreen.screens.last?.localizedName else { return }
            self?.state(PT("%@ connected: a machine shows on it when its Settings say so (Show On).", name))
        }
        _ = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in self?.updateCard() }
        reload()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        securityToken = loadSecurityToken()
        exposeTokenViaAppleScript = loadExposeTokenPref()
        registerAppleEventHandlers()
        if let url = pendingPackage {
            pendingPackage = nil
            revealPackage(url)
        }
    }
    // Finder may deliver open documents before applicationDidFinishLaunching.
    // Select one known machine. Starting, importing and changing libraries remain explicit actions.
    func application(_ app: NSApplication, open documents: [URL]) {
        guard let url = documents.first(where: { $0.isFileURL && $0.pathExtension == "ptolemy" }) else { return }
        guard window != nil else { pendingPackage = url; return }
        window.makeKeyAndOrderFront(nil)
        guard window.attachedSheet == nil, !quitting else { return }
        reload()
        revealPackage(url)
    }
    private func revealPackage(_ url: URL) {
        guard let i = ProductLibrary.packageIndex(url, in: urls) else {
            let key = url.deletingLastPathComponent().standardizedFileURL.path == library.root.path
                ? "This machine’s settings could not be read." : "Installation is outside this library"
            show(InstallError(Bundle.main.localizedString(forKey: key, value: key, table: nil)))
            return
        }
        index = i
        message = ""
        refresh()
    }
    private func reload() {
        do {
            let order = UserDefaults.standard.stringArray(forKey: "MachineOrder") ?? []
            urls = try library.list().sorted {  // as the user arranged them; machines not arranged yet go last
                (order.firstIndex(of: $0.lastPathComponent) ?? .max) < (order.firstIndex(of: $1.lastPathComponent) ?? .max)
            }
            items = urls.map { try? Installation.load($0) }
        } catch { show(error) }
        if !urls.indices.contains(index) { index = max(0, urls.count - 1) }
        refresh()
    }
    /* Shared operations behind the AppleEvent and URL handlers. Each returns result text ("Error: …" on failure). */
    private func coreOpen(_ folder: URL, reportErrors: Bool) -> String {
        openMachine(folder, reportErrors: reportErrors) ? "Opened \(folder.lastPathComponent)" : "Error: could not open \(folder.lastPathComponent)"
    }

    /* Open a .ptolemy machine folder and run its VM. Multiple machines can run
     * side by side; if this one is already running, bring its window forward. */
    private func openMachine(_ url: URL, reportErrors: Bool = true) -> Bool {
        lock.lock()
        let alreadyRunning = running.contains(url)
        let starting = setupInProgress
        lock.unlock()
        if alreadyRunning {
            /* Bring the running machine's window forward. */
            if let pid = processes[url]?.processIdentifier {
                _ = NSRunningApplication(processIdentifier: pid)?.activate(options: [.activateAllWindows])
            }
            return true
        }
        guard !starting else {
            if reportErrors { show(InstallError("A machine is starting.")) }
            return false
        }
        do { let _ = try Installation.load(url) } catch {
            if reportErrors { show(error) }
            return false
        }
        if let i = urls.firstIndex(of: url) { index = i }
        message = ""
        startMachine(url)
        return true
    }

    /* Start one machine's engine in its own background task. Any number of VMs
     * can run side by side; starting the same machine twice is a no-op. */
    private func startMachine(_ folder: URL) {
        lock.lock()
        guard !running.contains(folder) else {
            lock.unlock()
            return
        }
        lock.unlock()
        message = ""
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                try self.resources.validate()
                try self.run(folder)
            } catch {
                DispatchQueue.main.async {
                    self.show(error)
                }
            }
        }
    }

    /* Signal one machine's engine. specifiedFolder names the machine; unspecified means
     * any running machine (the first one in the running set). */
    private func coreSignal(_ sig: Int32, _ label: String, specifiedFolder: URL?) -> String {
        let folder: URL?
        if let specified = specifiedFolder {
            guard running.contains(specified) else {
                return "Error: \(specified.lastPathComponent) is not running."
            }
            folder = specified
        } else {
            folder = running.first
            guard folder != nil else { return "Error: No machine is running." }
        }
        return signalEngine(sig, for: folder!) ? "\(label) sent" : "Error: Cannot signal \(folder!.lastPathComponent)."
    }

    /* Find a library machine folder for a path given in an AppleScript or ptolemy:// reference. */
    private func machineFolder(for path: String) -> URL? {
        var text = path
        if text.contains("+") { text = text.replacingOccurrences(of: "+", with: " ") }
        if text.contains("%") { text = text.removingPercentEncoding ?? text }
        let candidate = URL(fileURLWithPath: text)
        if let i = urls.firstIndex(of: candidate) { return urls[i] }
        let resolved = candidate.resolvingSymlinksInPath().standardizedFileURL
        if let i = urls.firstIndex(where: { $0.resolvingSymlinksInPath().standardizedFileURL == resolved }) {
            return urls[i]
        }
        if candidate.pathExtension == "ptolemy", (try? Installation.load(candidate)) != nil {
            return candidate
        }
        return nil
    }

    /* Resolve a machine by absolute path, library folder name ("Tiger.ptolemy"), or bare name ("Tiger"). */
    private func machine(namedOrPath text: String) -> URL? {
        let decoded = text.contains("+") ? text.replacingOccurrences(of: "+", with: " ") : text
        if let folder = machineFolder(for: decoded) { return folder }
        for u in urls where u.lastPathComponent == decoded { return u }
        for u in urls where u.deletingPathExtension().lastPathComponent == decoded { return u }
        if decoded.contains("%") {
            if let percentDecoded = decoded.removingPercentEncoding, percentDecoded != decoded,
               let folder = machine(namedOrPath: percentDecoded) { return folder }
        }
        return nil
    }

    /* The security token file: <library root>/security-token (0600). */
    private var tokenURL: URL {
        library.root.appendingPathComponent(tokenFileName)
    }

    /* 128-bit token as 32 hex chars (16 random bytes; SystemRandomNumberGenerator is arc4random-backed). */
    private func randomToken() -> String {
        (0..<16).map { _ in String(format: "%02x", UInt8.random(in: 0...255)) }.joined()
    }

    /* Load the stored security token, or generate and store a new one. Existing tokens keep working. */
    private func loadSecurityToken() -> String {
        if let existing = try? String(contentsOf: tokenURL, encoding: .utf8) {
            let trimmed = existing.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
        }
        let newToken = randomToken()
        try? newToken.write(to: tokenURL, atomically: true, encoding: .utf8)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: tokenURL.path)
        return newToken
    }

    /* Whether the user has chosen to expose the token via AppleScript. */
    private func loadExposeTokenPref() -> Bool {
        UserDefaults.standard.bool(forKey: "PtolemyExposeTokenViaAppleScript")
    }

    /* Save the expose-token preference. */
    private func saveExposeTokenPref(_ value: Bool) {
        UserDefaults.standard.set(value, forKey: "PtolemyExposeTokenViaAppleScript")
    }

    /* Generate a new random token, store it, and return it. */
    private func generateNewToken() -> String {
        let newToken = randomToken()
        securityToken = newToken
        try? newToken.write(to: tokenURL, atomically: true, encoding: .utf8)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: tokenURL.path)
        return newToken
    }

    /* Validate a ptolemy:// URL's ?token= against the stored token. Fail closed: no token, no access.
     * (URLs are deferred until after launch, so the token is loaded by the time this runs.) */
    private func validateToken(_ url: URL) -> Bool {
        if securityToken == nil, library != nil { securityToken = loadSecurityToken() }
        guard let token = securityToken,
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let provided = components.queryItems?.first(where: { $0.name == "token" })?.value else {
            return false
        }
        return provided == token
    }

    /// The PID of one machine's engine process, or nil if that machine is not running.
    private func enginePID(for folder: URL) -> pid_t? {
        lock.lock()
        defer { lock.unlock() }
        return processes[folder]?.processIdentifier
    }

    /// Send a signal to one machine's engine process. Silent: callers turn false into their own message.
    @discardableResult
    private func signalEngine(_ sig: Int32, for folder: URL) -> Bool {
        guard let pid = enginePID(for: folder) else { return false }
        return kill(pid, sig) == 0
    }

    /* One machine's agent socket: ~/.ptolemy-agent/window.<enginePID>. Only valid while that machine runs. */
    private func agentSocketPath(for folder: URL) -> String? {
        guard let pid = enginePID(for: folder) else { return nil }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return home + "/.ptolemy-agent/window.\(pid)"
    }

    /* Shared operations behind the AppleEvent handlers. Each returns result text ("Error: …" on failure). */
    private func coreAgentStatus(specifiedFolder: URL?) -> String {
        let (client, err) = agentClient(specifiedFolder: specifiedFolder)
        if let err = err { return err }
        if let text = client!.status() { return text.trimmingCharacters(in: .whitespacesAndNewlines) }
        return "Error: The guest agent is not responding (is Ptolemy Agent enabled inside Mac OS X?)."
    }

    private func coreAgentCommand(_ argv: [String], timeout: Int, specifiedFolder: URL?) -> String {
        let (client, err) = agentClient(specifiedFolder: specifiedFolder)
        if let err = err { return err }
        guard let result = client!.command(argv: argv, seconds: timeout) else {
            return "Error: The guest agent did not answer (is it enabled inside Mac OS X?)."
        }
        var output = result.output.trimmingCharacters(in: .whitespacesAndNewlines)
        if result.exitStatus != 0 { output += "\n[exit \(result.exitStatus)]" }
        return output.isEmpty ? "[exit \(result.exitStatus)]" : output
    }

    private func coreClipboard(_ text: String, timeout: Int, specifiedFolder: URL?) -> String {
        let (client, err) = agentClient(specifiedFolder: specifiedFolder)
        if let err = err { return err }
        return client!.clipboard(text: text, seconds: timeout)
            ? "Guest pasteboard set"
            : "Error: Could not set the pasteboard (empty or >1 MiB text, or agent not enabled inside Mac OS X?)."
    }

    private func coreMachineInfo(specifiedFolder: URL?) -> String {
        coreAgentCommand(["/Ptolemy/machine"], timeout: 10, specifiedFolder: specifiedFolder)
    }

    /* The agent client for one running machine, or the reason there is none. A specified
     * machine must be in the running set; unspecified means any running machine. */
    private func agentClient(specifiedFolder: URL?) -> (AgentClient?, String?) {
        let folder: URL
        if let specified = specifiedFolder {
            guard running.contains(specified) else {
                return (nil, "Error: \(specified.lastPathComponent) is not running; its agent socket is not available.")
            }
            folder = specified
        } else {
            guard let first = running.first else {
                return (nil, "Error: No machine running; agent socket not available (start a machine first).")
            }
            folder = first
        }
        guard let socketPath = agentSocketPath(for: folder) else {
            return (nil, "Error: No machine running; agent socket not available (start a machine first).")
        }
        return (AgentClient(socketPath: socketPath), nil)
    }

    private func aeCode(_ s: String) -> UInt32 {
        let bytes = [UInt8](s.utf8)
        guard bytes.count == 4 else { return 0 }
        return UInt32(bytes[0]) << 24 | UInt32(bytes[1]) << 16 | UInt32(bytes[2]) << 8 | UInt32(bytes[3])
    }

    private let aeClass: UInt32 = 0x50744f6d // 'PtOm'

    private func registerAppleEventHandlers() {
        let manager = NSAppleEventManager.shared()
        let ec = aeClass
        manager.setEventHandler(self, andSelector: #selector(handlePause(_:_:)), forEventClass: ec, andEventID: aeCode("PtPa"))
        manager.setEventHandler(self, andSelector: #selector(handleResume(_:_:)), forEventClass: ec, andEventID: aeCode("PtRe"))
        manager.setEventHandler(self, andSelector: #selector(handleShutDown(_:_:)), forEventClass: ec, andEventID: aeCode("PtSh"))
        manager.setEventHandler(self, andSelector: #selector(handleAgentStatus(_:_:)), forEventClass: ec, andEventID: aeCode("PtAs"))
        manager.setEventHandler(self, andSelector: #selector(handleAgentCommand(_:_:)), forEventClass: ec, andEventID: aeCode("PtAc"))
        manager.setEventHandler(self, andSelector: #selector(handleClipboard(_:_:)), forEventClass: ec, andEventID: aeCode("PtCl"))
        manager.setEventHandler(self, andSelector: #selector(handleMachineInfo(_:_:)), forEventClass: ec, andEventID: aeCode("PtMi"))
        manager.setEventHandler(self, andSelector: #selector(handleGetToken(_:_:)), forEventClass: ec, andEventID: aeCode("PtTk"))
        /* Standard events: 'aevt'/'odoc' (open documents) and 'aevt'/'quit'. */
        let aevt = aeCode("aevt")
        manager.setEventHandler(self, andSelector: #selector(handleStdOpen(_:_:)), forEventClass: aevt, andEventID: aeCode("odoc"))
        manager.setEventHandler(self, andSelector: #selector(handleStdQuit(_:_:)), forEventClass: aevt, andEventID: aeCode("quit"))
    }

    /* One descriptor as usable text: file URLs become POSIX paths; plain text passes through. */
    private func decodeDescriptor(_ d: NSAppleEventDescriptor) -> String? {
        func fourChar(_ v: UInt32) -> String {
            String([v >> 24, v >> 16, v >> 8, v].map { UInt8($0 & 0xff) }.map { $0 >= 32 && $0 < 127 ? Character(UnicodeScalar($0)) : Character("?") })
        }
        if let s = d.stringValue {
            if s.contains(":"), !s.hasPrefix("/") { NSLog("PtolemyAE type=%@ value=%@", fourChar(d.descriptorType), s) }
            if s.hasPrefix("file://") { return URL(string: s)?.path }
            let t = d.descriptorType
            if t == aeCode("alis") || t == aeCode("fsrf") || t == aeCode("furl") {
                if let coerced = d.coerce(toDescriptorType: aeCode("furl")), let cs = coerced.stringValue, cs.hasPrefix("file://") {
                    return URL(string: cs)?.path
                }
                if s.contains(":"), !s.hasPrefix("/") {
                    let parts = s.split(separator: ":", omittingEmptySubsequences: false)
                    if parts.count > 1 { return "/" + parts.dropFirst().joined(separator: "/") }
                }
            }
            return s
        }
        if let coerced = d.coerce(toDescriptorType: aeCode("furl")), let s = coerced.stringValue {
            return URL(string: s)?.path ?? s
        }
        return nil
    }

    /* The direct object ('----') as text, or nil. */
    private func directParamString(_ coreEvent: NSAppleEventDescriptor) -> String? {
        coreEvent.paramDescriptor(forKeyword: keyDirectObject).flatMap(decodeDescriptor)
    }

    /* The direct object as a list of strings (agent command argv, or an 'odoc' file list). */
    private func directParamList(_ coreEvent: NSAppleEventDescriptor) -> [String]? {
        guard let d = coreEvent.paramDescriptor(forKeyword: keyDirectObject),
              d.descriptorType == aeCode("list"), d.numberOfItems > 0 else { return nil }
        var out = [String]()
        for i in 1...d.numberOfItems {
            if let item = d.atIndex(i), let s = decodeDescriptor(item) { out.append(s) }
        }
        return out.isEmpty ? nil : out
    }

    /* A named sdef parameter (e.g. "PtMc") as text. */
    private func paramString(_ coreEvent: NSAppleEventDescriptor, _ code: String) -> String? {
        coreEvent.paramDescriptor(forKeyword: aeCode(code)).flatMap(decodeDescriptor)
    }

    /* The machine an event refers to: the named `machine` parameter when present, else (where the
     * direct object is the machine) the direct object, else nil = running/selected. */
    private func eventMachine(_ coreEvent: NSAppleEventDescriptor, directIsMachine: Bool) -> (folder: URL?, specified: Bool) {
        let text = paramString(coreEvent, "PtMc") ?? (directIsMachine ? directParamString(coreEvent) : nil)
        guard let text = text, !text.isEmpty else { return (nil, false) }
        return (machine(namedOrPath: text), true)
    }

    private func noSuchMachine(_ coreEvent: NSAppleEventDescriptor, directIsMachine: Bool) -> String? {
        let (folder, specified) = eventMachine(coreEvent, directIsMachine: directIsMachine)
        if specified, folder == nil {
            let text = paramString(coreEvent, "PtMc") ?? directParamString(coreEvent) ?? ""
            return "Error: No such .ptolemy machine: \(text)"
        }
        return nil
    }

    /* Send a text reply back to the AppleScript caller: the result is the reply's direct object. */
    private func sendReply(_ replyEvent: NSAppleEventDescriptor, _ text: String) {
        replyEvent.setParam(NSAppleEventDescriptor(string: text), forKeyword: keyDirectObject)
    }

    /* AppleEvent handlers. Commands and transfers are AppleScript-only (Automation-gated, off by
     * default); none of them are reachable from a ptolemy:// URL. */

    @objc private func handlePause(_ coreEvent: NSAppleEventDescriptor, _ replyEvent: NSAppleEventDescriptor) {
        if let err = noSuchMachine(coreEvent, directIsMachine: true) { sendReply(replyEvent, err); return }
        sendReply(replyEvent, coreSignal(SIGUSR1, "Pause", specifiedFolder: eventMachine(coreEvent, directIsMachine: true).folder))
    }

    @objc private func handleResume(_ coreEvent: NSAppleEventDescriptor, _ replyEvent: NSAppleEventDescriptor) {
        if let err = noSuchMachine(coreEvent, directIsMachine: true) { sendReply(replyEvent, err); return }
        sendReply(replyEvent, coreSignal(SIGUSR2, "Resume", specifiedFolder: eventMachine(coreEvent, directIsMachine: true).folder))
    }

    @objc private func handleShutDown(_ coreEvent: NSAppleEventDescriptor, _ replyEvent: NSAppleEventDescriptor) {
        if let err = noSuchMachine(coreEvent, directIsMachine: true) { sendReply(replyEvent, err); return }
        sendReply(replyEvent, coreSignal(SIGHUP, "Shut down", specifiedFolder: eventMachine(coreEvent, directIsMachine: true).folder))
    }

    @objc private func handleAgentStatus(_ coreEvent: NSAppleEventDescriptor, _ replyEvent: NSAppleEventDescriptor) {
        if let err = noSuchMachine(coreEvent, directIsMachine: true) { sendReply(replyEvent, err); return }
        sendReply(replyEvent, coreAgentStatus(specifiedFolder: eventMachine(coreEvent, directIsMachine: true).folder))
    }

    /* Run a command in the guest. Direct object: command argv as a list, or space-split text. */
    @objc private func handleAgentCommand(_ coreEvent: NSAppleEventDescriptor, _ replyEvent: NSAppleEventDescriptor) {
        if let err = noSuchMachine(coreEvent, directIsMachine: false) { sendReply(replyEvent, err); return }
        let argv = directParamList(coreEvent)
            ?? directParamString(coreEvent)?.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
        guard let argv = argv, !argv.isEmpty else { sendReply(replyEvent, "Error: missing command text"); return }
        sendReply(replyEvent, coreAgentCommand(argv, timeout: 10,
                                               specifiedFolder: eventMachine(coreEvent, directIsMachine: false).folder))
    }

    /* Set the guest pasteboard text. Direct object: the text. Named: machine. */
    @objc private func handleClipboard(_ coreEvent: NSAppleEventDescriptor, _ replyEvent: NSAppleEventDescriptor) {
        if let err = noSuchMachine(coreEvent, directIsMachine: false) { sendReply(replyEvent, err); return }
        guard let text = directParamString(coreEvent) else { sendReply(replyEvent, "Error: missing text"); return }
        sendReply(replyEvent, coreClipboard(text, timeout: 10,
                                            specifiedFolder: eventMachine(coreEvent, directIsMachine: false).folder))
    }

    /* Get guest system info as JSON. */
    @objc private func handleMachineInfo(_ coreEvent: NSAppleEventDescriptor, _ replyEvent: NSAppleEventDescriptor) {
        if let err = noSuchMachine(coreEvent, directIsMachine: true) { sendReply(replyEvent, err); return }
        sendReply(replyEvent, coreMachineInfo(specifiedFolder: eventMachine(coreEvent, directIsMachine: true).folder))
    }

    /* Get the security token for ptolemy:// URI access. Only when "Expose token via AppleScript" is on. */
    @objc private func handleGetToken(_ coreEvent: NSAppleEventDescriptor, _ replyEvent: NSAppleEventDescriptor) {
        guard exposeTokenViaAppleScript else {
            sendReply(replyEvent, "Error: token exposure via AppleScript is disabled. Enable it in Settings…")
            return
        }
        guard let token = securityToken else {
            sendReply(replyEvent, "Error: no security token available.")
            return
        }
        sendReply(replyEvent, token)
    }

    /* Standard 'aevt'/'odoc': open documents (Finder double-click goes through application(_:open:) instead;
     * AppleScript `open` arrives here, direct object a file URL or a list of them). */
    @objc private func handleStdOpen(_ coreEvent: NSAppleEventDescriptor, _ replyEvent: NSAppleEventDescriptor) {
        let texts = directParamList(coreEvent) ?? directParamString(coreEvent).map { [$0] } ?? []
        guard let text = texts.first, let folder = machine(namedOrPath: text) ?? (text.hasPrefix("/") ? URL(fileURLWithPath: text) : nil),
              folder.pathExtension == "ptolemy" else {
            sendReply(replyEvent, "Error: missing .ptolemy folder parameter")
            return
        }
        sendReply(replyEvent, coreOpen(folder, reportErrors: false))
    }

    /* Standard 'aevt'/'quit': AppleScript `quit` stops all running machines. */
    @objc private func handleStdQuit(_ coreEvent: NSAppleEventDescriptor, _ replyEvent: NSAppleEventDescriptor) {
        lock.lock()
        let pids = running.compactMap { processes[$0]?.processIdentifier }
        lock.unlock()
        guard !pids.isEmpty else {
            sendReply(replyEvent, "Error: No machine is running.")
            return
        }
        for pid in pids { kill(pid, SIGTERM) }
        sendReply(replyEvent, "Quit sent")
    }

    /* Generate a new random security token immediately. Called from the settings alert's "Generate New Token" button. */
    @objc func settingsGenerateToken() {
        let newToken = self.generateNewToken()
        self.tokenFieldRef?.stringValue = newToken
        self.state(PT("New security token generated: %@", newToken))
    }

    /* A machine dragged in the list from row `from` to the gap before row `to`; the order is kept for the next start. */
    private func move(_ from: Int, _ to: Int) {
        guard urls.indices.contains(from) else { return }
        let chosen = selected
        let at = to > from ? to - 1 : to
        urls.insert(urls.remove(at: from), at: at)
        items.insert(items.remove(at: from), at: at)
        UserDefaults.standard.set(urls.map { $0.lastPathComponent }, forKey: "MachineOrder")
        index = chosen.flatMap { urls.firstIndex(of: $0) } ?? at
        refresh()
    }
    private func refresh() {
        guard ui != nil else { return }
        ui.sidebar.set(
            urls.indices.map { i -> RowModel in
                let item = items[i]
                let live = running.contains(urls[i])
                let state =
                    live
                    ? PT("Running")
                    : item?.phase == .ready
                        ? PT("Stopped") : item?.phase == .toolsPending ? PT("Setup: step 2 of 3") : PT("Installing: step 1 of 3")
                return RowModel(
                    guest: item.map { Guest($0.installerIdentity) }, name: item?.name ?? PT("Unreadable machine"),
                    system: item.map { Art.systemLabel($0.shownIdentity) } ?? "",
                    state: state, running: live)
            }, selected: index)
        updateCard()
    }
    private func updateCard() {
        guard ui != nil else { return }
        let has = urls.indices.contains(index)
        let selectedFolder = has ? urls[index] : nil
        let live = has && running.contains(selectedFolder!)
        let item: Installation? = has ? items[index] : nil
        var m = StageModel()
        m.busy = setupInProgress
        m.actionsEnabled = has && !setupInProgress
        if let item = item {
            let minutes = selectedFolder.flatMap { started[$0] }.map { Int(Date().timeIntervalSince($0) / 60) } ?? 0
            let cpu = cpus.first(where: { $0.id == item.cpu })?.name ?? item.cpu
            let card = gpuChoices(item, all: true).first(where: { $0.id == item.card })?.name ?? item.card
            let sys = item.installerIdentity.system
            m.guest = Guest(item.installerIdentity)  // the look follows the selected machine's system
            m.status =
                live
                ? (minutes < 1 ? PT("Running") : PTMinutes(minutes))
                : item.phase == .ready
                    ? PT("Ready")
                    : item.phase == .toolsPending ? PT("Setup: Ptolemy Tools are next") : PT("Installation not finished")
            m.name = item.name
            m.system = Art.systemLabel(item.shownIdentity)
            m.specs =
                PT("PowerPC %@ · %@ · %@ memory · %@ GB disk", cpu, card, item.ram >= 1024 && item.ram % 1024 == 0 ? PT("%@ GB", item.ram / 1024) : PT("%@ MB", item.ram), item.diskGiB)
            m.primary =
                live
                ? PT("Show %@’s Window", sys)
                : item.phase == .ready
                    ? PT("Start %@", sys) : item.phase == .toolsPending ? PT("Finish Setup") : PT("Continue Installation")
            m.primaryEnabled = live ? selectedFolder.flatMap { processes[$0] } != nil : !setupInProgress
            let bios = item.installerIdentity.bios
            m.note =
                live
                ? (bios ? PT("To stop, shut its system down, or choose Machine › Shut Down.") : PT("To stop, shut down from %@’s Apple menu.", sys))
                : setupInProgress || !running.isEmpty
                    ? PT("Another machine is running.")
                    : message.isEmpty && bios ? PT("Experimental: Ptolemy does not support systems started this way.") : message
            m.shared = bios ? PT("Nothing: no Ptolemy Tools") : m.shared
            m.network = item.networkMode.title
        } else if has {
            m.guest = .tiger
            m.status = PT("Unreadable")
            m.name = PT("Unreadable machine")
            m.specs = PT("This machine’s settings could not be read.")
            m.note = message
            m.primary = PT("Start")
            m.primaryEnabled = false
            m.actionsEnabled = false
        } else {
            m.status = PT("Welcome")
            m.name = PT("No machines yet")
            m.specs = PT("Drop a Mac OS 9, Jaguar, Panther, Tiger or Leopard install disc image onto this window, or choose New Machine…")
            m.note = message
            m.primary = PT("New Machine…")
            m.primaryEnabled = !setupInProgress
        }
        primaryEnabled = m.primaryEnabled
        ui.stage.show(m)
        ui.setPrimary(m.primary, showsWindow: live)
        NSApp.mainMenu?.item(withTitle: PT("Machine"))?.submenu?.item(at: 0)?.title = m.primary
    }
    private var primaryEnabled = true
    /* Menu commands and toolbar items are enabled as the stage's buttons are. */
    func validateUserInterfaceItem(_ item: NSValidatedUserInterfaceItem) -> Bool {
        switch item.action {
        case #selector(primaryAction): return primaryEnabled
        case #selector(newMachine), #selector(newBareMachine): return !setupInProgress && form == nil && bare == nil
        case #selector(settings), #selector(remove): return selected != nil && !setupInProgress
        case #selector(duplicate): return selected.map { selected in !setupInProgress && !running.contains(selected) } ?? false
        case #selector(reveal): return selected != nil
        case #selector(machinesFolder): return !setupInProgress && running.isEmpty && form == nil
        case #selector(machineCommand(_:)), #selector(insertRecent(_:)):
            lock.lock()
            let live = selected.map { running.contains($0) && processes[$0]?.isRunning == true } ?? false
            lock.unlock()
            return live
        default: return true
        }
    }
    private var selected: URL? { urls.indices.contains(index) ? urls[index] : nil }
    private func system(_ folder: URL?) -> String {
        folder.flatMap { urls.firstIndex(of: $0) }.flatMap { items[$0]?.installerIdentity.system } ?? "Tiger"
    }
    private func state(_ text: String) {
        DispatchQueue.main.async {
            self.message = text
            self.updateCard()
        }
    }
    private func show(_ error: Error) {
        message = String(describing: error)
        updateCard()
        if let w = window { NSAlert(error: error).beginSheetModal(for: w) }
    }
    /* Run one administrative task at a time (settings, duplicate, remove, …).
     * Machine startup is handled separately by startMachine() so any number of
     * VMs can run side by side. */
    private func performSerialized(_ body: @escaping () throws -> Void) {
        lock.lock()
        guard !setupInProgress else {
            lock.unlock()
            return
        }
        setupInProgress = true
        cancelled = false
        lock.unlock()
        refresh()
        DispatchQueue.global(qos: .userInitiated).async {
            let result = Result { try body() }
            DispatchQueue.main.async {
                self.lock.lock()
                self.setupInProgress = false
                self.lock.unlock()
                self.reload()
                if case .failure(let e) = result { self.show(e) }
                if self.quitting { NSApp.terminate(nil) }
            }
        }
    }
    private func select(_ i: Int) {
        index = i
        message = ""
        updateCard()
    }
    @objc func primaryAction() {
        guard let folder = selected else {
            newMachine()
            return
        }
        if running.contains(folder) {
            lock.lock()
            let pid = processes[folder]?.processIdentifier
            lock.unlock()
            if let pid { _ = NSRunningApplication(processIdentifier: pid)?.activate(options: [.activateAllWindows]) }
            return
        }
        startMachine(folder)
    }
    /* About Ptolemy, with its puzzle: guest/agent/about.h (Objective-C, shared with the engine and Ptolemy Tools). */
    /* The running machine's commands from this window's Machine menu: a distributed notification for the engine's process
     * (guest_window_macos.m, launcherCommand). Disk images and files are chosen here, on this desktop. */
    @objc func machineCommand(_ sender: NSMenuItem) {
        guard let name = sender.representedObject as? String else { return }
        guard let folder = selected else { return }
        lock.lock()
        let child = processes[folder]
        lock.unlock()
        guard let pid = child?.processIdentifier, child?.isRunning == true else { return }
        var info: [String: Any] = ["command": name]
        if name == "insert" || name == "files" {
            let panel = NSOpenPanel()
            panel.allowsMultipleSelection = name == "files"
            panel.canChooseDirectories = name == "files"
            panel.prompt = name == "insert" ? PT("Insert") : PT("Send")
            panel.message = name == "insert"
                ? PT("Choose a disk image (.dmg, .img, .iso, .toast, .cdr, .sparseimage) or a .zip archive for %@.", system(folder))
                : PT("Choose files or folders to send to %@.", system(folder))
            guard panel.runModal() == .OK, !panel.urls.isEmpty else { return }
            info["paths"] = panel.urls.map { $0.path }
        }
        DistributedNotificationCenter.default().postNotificationName(
            Notification.Name("org.ptolemy.machine"), object: String(pid), userInfo: info, deliverImmediately: true)
    }
    /* Machine > Recent Disk Images: the images the machines were given lately (the engine keeps the list, PTRecentImages). */
    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let paths = (UserDefaults.standard.stringArray(forKey: "RecentDiskImages") ?? []).filter { FileManager.default.fileExists(atPath: $0) }
        for p in paths {
            let i = NSMenuItem(title: (p as NSString).lastPathComponent, action: #selector(insertRecent(_:)), keyEquivalent: "")
            i.target = self
            i.representedObject = p
            i.toolTip = p
            menu.addItem(i)
        }
        if paths.isEmpty { menu.addItem(NSMenuItem(title: PT("No Recent Disk Images"), action: nil, keyEquivalent: "")) }
    }
    /// Machine > Recent Disk Images: asks the running machine's engine to insert this image again.
    @objc func insertRecent(_ sender: NSMenuItem) {
        guard let path = sender.representedObject as? String else { return }
        guard let folder = selected else { return }
        lock.lock()
        let child = processes[folder]
        lock.unlock()
        guard let pid = child?.processIdentifier, child?.isRunning == true else { return }
        DistributedNotificationCenter.default().postNotificationName(
            Notification.Name("org.ptolemy.machine"), object: String(pid), userInfo: ["command": "insert", "paths": [path]],
            deliverImmediately: true)
    }
    /* The Dock icon's menu while a machine runs: the commands one most wants without its window. */
    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        lock.lock()
        let live = !running.isEmpty
        lock.unlock()
        guard live else { return nil }
        let m = NSMenu()
        for (title, name) in [
            (PT("Show the Machine"), "show"), (PT("Pause or Resume"), "pause"), (PT("CPU Speed…"), "cpu-speed"),
            (PT("Take Screenshot"), "screenshot"),
            (PT("Mute or Unmute Sound"), "mute"), (PT("Full Screen On or Off"), "fullscreen"), (PT("Shut Down"), "shutdown"),
        ] {
            let i = NSMenuItem(title: title, action: #selector(machineCommand(_:)), keyEquivalent: "")
            i.target = self
            i.representedObject = name
            m.addItem(i)
        }
        return m
    }
    /* File > Duplicate: a copy of the stopped machine below it in the list (ProductLibrary.duplicate). */
    @objc func duplicate() {
        guard !setupInProgress, let folder = selected, !running.contains(folder) else { return }
        let at = index, shown = urls.map { $0.lastPathComponent }
        performSerialized {
            let copy = try self.library.duplicate(folder)
            var order = UserDefaults.standard.stringArray(forKey: "MachineOrder") ?? shown
            if !order.contains(folder.lastPathComponent) { order = shown }
            order.insert(copy.lastPathComponent, at: (order.firstIndex(of: folder.lastPathComponent) ?? order.count - 1) + 1)
            UserDefaults.standard.set(order, forKey: "MachineOrder")
            DispatchQueue.main.async { self.index = at + 1 }
            self.state(PT("Duplicated: the copy shares the disk's space until either machine changes it."))
        }
    }
    /* Report a Problem: a zip on the Desktop with the selected machine's session logs and settings and this Mac's model
     * and system, to attach to an issue on GitHub. Nothing is sent. */
    @objc func report() {
        let fm = FileManager.default
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
        let name = "Ptolemy Report \(f.string(from: Date()))"
        let stage = fm.temporaryDirectory.appendingPathComponent(name)
        let desk = fm.urls(for: .desktopDirectory, in: .userDomainMask)[0], zip = desk.appendingPathComponent(name + ".zip")
        var size = 0
        sysctlbyname("hw.model", nil, &size, nil, 0)
        var model = [CChar](repeating: 0, count: max(size, 1))
        sysctlbyname("hw.model", &model, &size, nil, 0)
        var about = "Ptolemy \(Art.version)\nmacOS \(ProcessInfo.processInfo.operatingSystemVersionString)\nMac \(String(cString: model))\n"
        do {
            try? fm.removeItem(at: stage)
            try fm.createDirectory(at: stage, withIntermediateDirectories: true)
            defer { try? fm.removeItem(at: stage) }
            if let folder = selected, let i = urls.firstIndex(of: folder) {
                about += "Machine: \(items[i]?.name ?? "?"), \(system(folder))\(running.contains(folder) ? ", running" : "")\n"
                for file in ["installation.json", "session.log", "session-previous.log"]
                where fm.fileExists(atPath: folder.appendingPathComponent(file).path) {
                    try fm.copyItem(at: folder.appendingPathComponent(file), to: stage.appendingPathComponent(file))
                }
            }
            try about.write(to: stage.appendingPathComponent("about.txt"), atomically: true, encoding: .utf8)
            _ = try command("/usr/bin/ditto", ["-c", "-k", "--keepParent", stage.path, zip.path])
        } catch {
            show(error)
            return
        }
        let a = NSAlert()
        a.messageText = PT("The report is on your Desktop")
        a.informativeText = PT("%@ holds the selected machine’s session logs and settings and this Mac’s model and macOS version. Nothing has been sent: attach it to a new issue on GitHub and describe what happened.", zip.lastPathComponent)
        a.addButton(withTitle: PT("Open GitHub"))
        a.addButton(withTitle: PT("Show in Finder"))
        a.addButton(withTitle: PT("Done"))
        a.beginSheetModal(for: window) {
            if $0 == .alertFirstButtonReturn { NSWorkspace.shared.open(URL(string: "https://github.com/dadanobel/ptolemy/issues/new")!) }
            if $0 == .alertSecondButtonReturn { NSWorkspace.shared.activateFileViewerSelecting([zip]) }
        }
    }
    @objc func chooseLanguage(_ sender: NSMenuItem) {
        guard let code = sender.representedObject as? String else { return }
        if code.isEmpty {
            UserDefaults.standard.removeObject(forKey: "AppleLanguages")
        } else {
            UserDefaults.standard.set([code], forKey: "AppleLanguages")
        }
        for i in sender.menu?.items ?? [] where i.action == sender.action {
            i.state = i === sender ? .on : .off
        }
    }
    @objc func about() {
        (NSClassFromString("PTAboutView") as AnyObject?)?.perform(NSSelectorFromString("showPtolemy:"), with: Art.version)
    }
    @objc func aboutWeb() {
        let a = NSAlert()
        a.messageText = PT("Web pages in older systems")
        a.informativeText =
            PT("The browsers of older Mac systems can no longer open most of today’s secure sites. To help them, your Mac fetches http:// pages for them over a secure HTTPS connection whenever the site offers one, and adjusts them a little (links, newer picture formats) so the old browsers can show them. All of this happens on this Mac and nothing is sent anywhere else: the sites are reached the same way as when you browse on your Mac. Browsers that handle https:// themselves, such as PowerFox, connect directly.")
        a.beginSheetModal(for: window)
    }
    @objc func reveal() { if let f = selected { NSWorkspace.shared.activateFileViewerSelecting([f]) } }
    /* File > Machines Folder… (asked on GitHub: the machines' disks on an external disk): the folder whose machines are
     * listed and where new ones are made - Application Support's, or one chosen here (MachinesFolder). Machines already
     * made stay where they are: the Finder moves them, with Ptolemy quit. */
    static var machinesFolderChosen: URL? {
        UserDefaults.standard.string(forKey: "MachinesFolder").map { URL(fileURLWithPath: $0, isDirectory: true) }
    }
    /// Machines Folder...: where the machines are listed and made; the user can choose another folder (an external disk
    /// too) or go back to the default.
    @objc func machinesFolder() {
        guard !setupInProgress, running.isEmpty, form == nil else { return }
        let a = NSAlert()
        a.messageText = PT("Machines Folder")
        a.informativeText =
            PT("Ptolemy lists the machines in this folder and makes new ones in it:\n%@\n\nIt can be on an external disk: keep that disk connected while its machines run. Machines already made stay where they are; to move one, quit Ptolemy and drag its .ptolemy folder to the new folder in the Finder.", library.root.path)
        a.addButton(withTitle: PT("Choose Another Folder…"))
        a.addButton(withTitle: PT("Cancel"))
        if PtolemyApp.machinesFolderChosen != nil { a.addButton(withTitle: PT("Use the Default Folder")) }
        a.beginSheetModal(for: window) { r in
            if r == .alertThirdButtonReturn { self.useMachinesFolder(nil) }
            guard r == .alertFirstButtonReturn else { return }
            DispatchQueue.main.async {  // after the alert's sheet has gone
                let p = NSOpenPanel()
                p.canChooseFiles = false
                p.canChooseDirectories = true
                p.canCreateDirectories = true
                p.allowsMultipleSelection = false
                p.prompt = PT("Use This Folder")
                p.message = PT("Choose the folder for Ptolemy's machines")
                p.directoryURL = self.library.root
                p.beginSheetModal(for: self.window) { if $0 == .OK, let url = p.url { self.useMachinesFolder(url) } }
            }
        }
    }
    /// Lists and makes machines in this folder from now on, and remembers it.
    private func useMachinesFolder(_ url: URL?) {  // nil: Application Support's
        do {
            let next = try ProductLibrary(root: url)
            UserDefaults.standard.set(url.map { _ in next.root.path }, forKey: "MachinesFolder")
            library = next
            index = 0
            reload()
            state(PT("Machines folder: %@", next.root.path))
        } catch { show(error) }
    }
    /* Logs: ~/Library/Logs/Ptolemy (Console lists it too) gets a link named after each machine to its session logs,
     * which stay in the machine's folder; the links are made anew each time, so renamed and removed machines follow. */
    @objc func logs() {
        let fm = FileManager.default
        let dir = fm.urls(for: .libraryDirectory, in: .userDomainMask)[0].appendingPathComponent("Logs/Ptolemy")
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        for name in (try? fm.contentsOfDirectory(atPath: dir.path)) ?? []
        where (try? fm.destinationOfSymbolicLink(atPath: dir.appendingPathComponent(name).path)) != nil {
            try? fm.removeItem(at: dir.appendingPathComponent(name))  // only links: anything else there is not ours
        }
        for (url, item) in zip(urls, items) {
            let name = (item?.name ?? PT("Machine")).replacingOccurrences(of: "/", with: ":")
            for (file, suffix) in [("session.log", ""), ("session-previous.log", " (previous run)")]
            where fm.fileExists(atPath: url.appendingPathComponent(file).path) {
                let target = url.appendingPathComponent(file)
                if (try? fm.createSymbolicLink(at: dir.appendingPathComponent(name + suffix + ".log"), withDestinationURL: target)) == nil {
                    let id = url.deletingPathExtension().lastPathComponent.prefix(8)  // two machines of one name
                    try? fm.createSymbolicLink(at: dir.appendingPathComponent("\(name) \(id)\(suffix).log"), withDestinationURL: target)
                }
            }
        }
        NSWorkspace.shared.open(dir)
    }
    /* New machine: its own sheet (install image, name, disk size). */
    @objc func newMachine() {
        guard !setupInProgress, form == nil else { return }
        installer = nil
        identity = nil
        let f = NewMachineForm()
        f.choose = { [weak self] in self?.pick() }
        f.create = { [weak self] in self?.create() }
        f.cancel = { [weak self] in self?.closeSheet() }
        form = f
        window.beginSheet(f.window)
    }
    private func closeSheet() {
        if let f = form {
            window.endSheet(f.window)
            form = nil
        }
        if let b = bare {
            window.endSheet(b.window)
            bare = nil
        }
    }
    /* A machine without a system (owner 14.12): its sheet, its CD image, then created and started as it is. */
    @objc func newBareMachine() {
        guard !setupInProgress, form == nil, bare == nil else { return }
        let b = BareMachineForm()
        b.choose = { [weak b] in
            guard let b else { return }
            let p = NSOpenPanel()
            p.title = PT("Choose a Bootable PowerPC CD Image")
            p.message = PT("A raw image: .iso, .cdr, .img or .toast.")
            p.allowedContentTypes = ["iso", "cdr", "img", "toast"].compactMap { UTType(filenameExtension: $0) }
            p.beginSheetModal(for: b.window) { if $0 == .OK, let url = p.url { b.cd = url } }
        }
        b.create = { [weak self] in self?.createBare() }
        b.cancel = { [weak self] in self?.closeSheet() }
        bare = b
        window.beginSheet(b.window)
    }
    private func createBare() {
        guard let b = bare else { return }
        let item = b.item
        do { try item.validate() } catch {
            show(error)
            return
        }
        closeSheet()
        performSerialized {
            try self.resources.validate()
            self.state(PT("Creating the disk…"))
            let folder = try self.library.create(item)
            DispatchQueue.main.async {
                self.reload()
                if let i = self.urls.firstIndex(of: folder) {
                    self.index = i
                    self.refresh()
                }
            }
            self.startMachine(folder)
        }
    }
    private func pick() {
        guard !setupInProgress else { return }
        let p = NSOpenPanel()
        p.title = PT("Choose a PowerPC Mac OS 9, Jaguar, Panther, Tiger or Leopard Install Disc Image")
        p.allowedContentTypes = [.diskImage, UTType(filenameExtension: "iso") ?? .data]
        p.allowsMultipleSelection = false
        p.beginSheetModal(for: form?.window ?? window) { if $0 == .OK, let url = p.url { self.choose(url) } }
    }
    private func choose(_ url: URL) {
        guard !setupInProgress else { return }
        form?.chosen.stringValue = PT("Checking %@…", url.lastPathComponent)
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                try regular(url)
                let identity = try installerIdentity(url)  // a Mac OS 9 CD read raw, never attached (macOS mounts no HFS Standard)
                DispatchQueue.main.async {
                    self.installer = url
                    self.identity = identity
                    guard let f = self.form else { return }
                    f.slider.maxValue = Double(maxDiskGiB(identity))  // Mac OS 9: 128
                    f.slider.doubleValue = min(f.slider.doubleValue, f.slider.maxValue)
                    f.diskLabel.stringValue = PT("%@ GB", Int(f.slider.doubleValue))
                    if ["Tiger", "Leopard", "Panther", "Jaguar", "Puma", "Cheetah", "Mac OS 9"].contains(f.name.stringValue) {
                        f.name.stringValue = identity.system
                    }
                    f.chosen.stringValue = PT("%@ (%@) for PowerPC · %@", Art.fullName(identity), identity.build, url.lastPathComponent)
                        + (identity.early  // owner 9.12: say so before the machine is made
                            ? PT("\nExperimental: not tuned, and not for everyday use - limited acceleration, no Ptolemy Tools.") : "")
                }
            } catch {
                DispatchQueue.main.async { self.form?.chosen.stringValue = String(describing: error) }
            }
        }
    }
    private func create() {
        guard let url = installer, let identity = identity, let f = form else {
            pick()
            return
        }
        var item = Installation(installer: url.path, installerIdentity: identity)
        item.networkMode = NetworkMode(rawValue: f.network.indexOfSelectedItem) ?? .off
        item.name = f.name.stringValue
        item.diskGiB = min(Int(f.slider.doubleValue), maxDiskGiB(identity))
        if identity.classic || identity.early || ["Panther", "Jaguar"].contains(identity.system) {  // as run: 7455/512 MB, 7400/1024 MB, 7400/512 MB
            item.cpu = identity.classic ? "7455" : "7400"
            item.ram = identity.classic || identity.early ? 512 : 1024
        }  // the display follows the screen (environment)
        closeSheet()
        performSerialized {
            try self.resources.validate()
            self.state(PT("Creating the %@ disk…", identity.system))
            let folder = try self.library.create(item)
            DispatchQueue.main.async {
                self.reload()
                if let i = self.urls.firstIndex(of: folder) {
                    self.index = i
                    self.refresh()
                }
            }
            self.startMachine(folder)
        }
    }
    private func run(_ folder: URL) throws {
        let lease = try ProductLock(folder)
        defer { withExtendedLifetime(lease) {} }
        var item = try Installation.load(folder)
        while true {
            lock.lock()
            let cancel = cancelled
            lock.unlock()
            if cancel { return }
            if item.phase == .toolsPending && item.installerIdentity.classic {
                state(PT("Preparing Mac OS 9…"))
                do {
                    let target = try ImageMount(
                        image: folder.appendingPathComponent("Tiger.sparsebundle"), readOnly: false)
                    try disableEnergySaver(target.volume)
                    if FileManager.default.fileExists(atPath: resources.classicTools.path) {
                        try resources.installClassic(target.volume)
                        item.toolsDigest = try resources.toolsDigest(item.installerIdentity)
                    }
                    if FileManager.default.fileExists(atPath: resources.classicDock.path) {
                        try? installClassicDock(target.volume, resources.classicDock)  // an offer: never stops the start
                    }
                    item.bootPartition = target.partition ?? item.bootPartition
                    try target.close()
                } catch {
                    throw InstallError(
                        PT("Mac OS 9's disk could not be prepared: %@. The disk is kept; Settings can resume the installer.", error)
                    )
                }
                try check(item.bootPartition != nil, PT("Mac OS 9's disk has no partition to start from"))
                item.phase = .ready
                try item.save(folder)
                continue
            }
            if item.phase == .toolsPending && (try? resources.toolsDigest(item.installerIdentity)) == nil {  // no Tools medium for it
                item.phase = .ready
                try item.save(folder)
                continue
            }
            if item.phase == .toolsPending {
                state(PT("Installing Ptolemy Tools…"))
                let medium = try ImageMount(image: resources.medium(item.installerIdentity), readOnly: true)
                do {
                    let target = try ImageMount(
                        image: folder.appendingPathComponent("Tiger.sparsebundle"), readOnly: false)
                    try ToolsPreinstaller.install(volume: target.volume, medium: medium.volume)
                    item.systemIdentity = try? validateSystemVolume(target.volume, installer: false)
                    item.toolsDigest = try? resources.toolsDigest(item.installerIdentity)
                    try target.close()
                    try medium.close()
                } catch {
                    throw InstallError(
                        PT("Ptolemy Tools could not be installed: %@. Finish Setup tries this step again; Settings can resume an unfinished installation; the disk is kept.", error)
                    )
                }
                item.phase = .ready
                try item.save(folder)
                continue
            }
            var optical: ImageMount?
            let shadow = folder.appendingPathComponent("installer.shadow")
            if item.phase == .installer && !item.installerIdentity.classic {  // Mac OS 9's CD goes to the engine as a file
                state(PT("Opening the %@ installer…", item.installerIdentity.system))
                optical = try openInstaller(item, shadow: shadow)
                _ = try validateSystemVolume(optical!.volume)
            }
            try ImageMount.requireDetached(folder.appendingPathComponent("Tiger.sparsebundle"))
            /* Silent Tools update (owner, 17.11): a machine whose disk has other Tools than this Ptolemy carries gets them
             * before it starts - the files on the disk now, the guest's own install at the next login, with no question. A
             * failure only leaves the earlier Tools: the machine starts anyway. Before ensureBundleV1: a writable attach. */
            if item.phase == .ready, let digest = try? resources.toolsDigest(item.installerIdentity), item.toolsDigest != digest {
                state(PT("Updating Ptolemy Tools…"))
                do {
                    _ = try updateTools(folder, &item, resources)
                    state("")
                } catch {
                    // A failed detach can leave macOS writing the same disk as the guest.
                    try ImageMount.requireDetached(folder.appendingPathComponent("Tiger.sparsebundle"))
                    state(PT("Ptolemy Tools were not updated (%@); %@ starts with the Tools it has.", error, item.installerIdentity.system))
                }
            }
            if item.phase == .ready, item.installerIdentity.classic, item.displayCard != item.card {  // b6-c322
                do {
                    let target = try ImageMount(image: folder.appendingPathComponent("Tiger.sparsebundle"), readOnly: false)
                    defer { try? target.close() }
                    try resetClassicDisplays(target.volume)
                    try target.close()
                    item.displayCard = item.card
                    try item.save(folder)
                } catch {
                    try ImageMount.requireDetached(folder.appendingPathComponent("Tiger.sparsebundle"))
                    state(PT("Mac OS 9's display settings were not reset (%@); it starts with the ones it has.", error))
                }
            }
            if item.phase == .ready, try ensureBundleV1(folder.appendingPathComponent("Tiger.sparsebundle")) {
                state(PT("The disk had been opened in Finder; Ptolemy converted it back."))
            }
            if !item.installerIdentity.classic, (try? nativeJournal(folder.appendingPathComponent("Tiger.sparsebundle"))) == true {
                state(PT("The disk's journal had been written by this Mac; Ptolemy put it back in the PowerPC byte order."))
            }
            let child = Process()
            if item.installerIdentity.classic {
                try regular(resources.v5Firmware)
                try regular(resources.v5Driver)
            }
            child.executableURL = resources.engine
            child.arguments = resources.arguments(
                item, folder,
                cd: item.installerIdentity.bios
                    ? (item.installer.isEmpty ? nil : item.installer)
                    : item.phase == .installer && item.installerIdentity.classic
                        ? item.installer : optical.map { $0.device.replacingOccurrences(of: "/dev/disk", with: "/dev/rdisk") })
            child.environment = resources.environment(item.phase, item, screen: hostScreen(item.screenName))
            /* RC debugging (owner 15.12, to catch a Mac OS 9 installer that hangs): when its session stops, the guest's
             * registers and the last ATA accesses go to the session log and its RAM to stop-ram.bin, removed once the
             * system is installed. */
            if item.phase == .installer && item.installerIdentity.classic {
                child.environment?["PT_STOP_DUMP"] = folder.appendingPathComponent("stop-ram.bin").path
                child.environment?["PT_ATA_LOG"] = "1"
            }
            if item.phase == .ready {  // the window as the machine was left (GitHub #17, #25); the engine writes it at a stop
                let state = folder.appendingPathComponent("window.state")
                applyWindowState(try? String(contentsOf: state, encoding: .utf8), &child.environment!, screen: hostScreen(item.screenName))
                child.environment?["PT_WINDOW_STATE"] = state.path
            }
            // Pass the app's language to AppKit, including its regional CJK font cascade.
            if let language = Bundle.main.preferredLocalizations.first {
                child.arguments?.append(contentsOf: ["-AppleLanguages", "(\(language))"])
            }
            child.environment?["PT_GUEST_SYSTEM"] = item.installerIdentity.system  // the engine's menus and messages name it
            child.environment?["PT_MACHINE_NAME"] = item.name  // the Dock and the menu bar show it (GitHub #46)
            child.environment?["PT_PRODUCT_VERSION"] = Art.version  // the engine's About Ptolemy
            let (logURL, log) = try openSessionLog(folder)
            child.standardOutput = log
            child.standardError = log
            child.standardInput = FileHandle.nullDevice
            lock.lock()
            if cancelled {
                lock.unlock()
                try? log.close()
                return
            }
            do {
                try child.run()
                lock.lock()
                processes[folder] = child
                running.insert(folder)
                started[folder] = Date()
                lock.unlock()
                DispatchQueue.main.async {
                    self.message = ""
                    self.refresh()
                }
            } catch {
                lock.lock()
                processes[folder] = nil
                lock.unlock()
                try? log.close()
                throw error
            }
            state(
                item.phase == .installer
                    ? PT("Complete the installation in %@; setup continues after Restart.", item.installerIdentity.system)
                    : "")
            child.waitUntilExit()
            try log.close()
            lock.lock()
            processes[folder] = nil
            running.remove(folder)
            started[folder] = nil
            let stop = cancelled
            lock.unlock()
            try optical?.close()
            try? FileManager.default.removeItem(at: shadow)
            DispatchQueue.main.async {
                self.refresh()
            }
            if stop { return }
            if item.phase == .installer && item.installerIdentity.classic && child.terminationReason == .exit
                && [0, 95].contains(child.terminationStatus) && os9Installed(folder)
            {  // Mac OS 9's installer may end with Shut Down as well as with Restart
                try? FileManager.default.removeItem(at: folder.appendingPathComponent("stop-ram.bin"))
                item.phase = .toolsPending
                try item.save(folder)
                continue
            }
            if child.terminationReason == .exit && child.terminationStatus == 95 && item.phase == .installer {
                item.phase = .toolsPending
                try item.save(folder)
                continue
            }
            try check(
                child.terminationReason == .exit && child.terminationStatus == 0,
                PT("%@ stopped unexpectedly. The disk is kept; see %@.", item.installerIdentity.system, logURL.lastPathComponent)
            )
            if item.phase == .ready, !item.installerIdentity.bios, let id = try? installedIdentity(folder),
                id.version != item.systemIdentity?.version || id.build != item.systemIdentity?.build
            {
                item.systemIdentity = id  // an update installed in the guest shows in the window
                try? item.save(folder)
            }
            try? FileManager.default.removeItem(at: folder.appendingPathComponent("Tiger-v2.sparsebundle"))  // U1: started and stopped normally
            state(item.phase == .ready ? "" : PT("Installation paused. Continue Installation resumes it."))
            return
        }
    }
    @objc func settings() {
        guard !setupInProgress, let folder = selected else { return }
        do {
            var item = try Installation.load(folder)
            let (alert, profile, screen, cpu, gpu, vram, ram, disk, display, upscale, scale, network, speed,
                 exposeToken, generateToken, tokenField) = settingsAlert(item)
            /* Show the current security token in the settings alert. */
            tokenField.stringValue = securityToken ?? ""
            tokenFieldRef = tokenField
            exposeToken.state = exposeTokenViaAppleScript ? .on : .off
            generateToken.target = self
            generateToken.action = #selector(settingsGenerateToken)
            alert.beginSheetModal(for: window) { response in
                // Resume Installer starts immediately and must respect the selected network policy too.
                item.networkMode = NetworkMode(rawValue: network.indexOfSelectedItem) ?? .off
                if response == .alertThirdButtonReturn {
                    do {
                        let lease = try ProductLock(folder)
                        defer { withExtendedLifetime(lease) {} }
                        item.phase = .installer
                        try item.save(folder)
                        try self.resources.validate()
                    } catch {
                        self.show(error)
                        return
                    }
                    self.startMachine(folder)
                    return
                }
                guard response == .alertFirstButtonReturn else { return }
                item.cpu = cpuChoices(item)[cpu.indexOfSelectedItem].id
                let card = gpu.selectedItem?.representedObject as? String ?? item.card
                item.gpu = card == gpuChoices(item)[0].id ? nil : card  // nil follows the default
                item.vram = nil
                if let v = vram.selectedItem?.representedObject as? Int, v != item.videoMemory { item.vram = v }  // nil: the default
                item.ram = Int(ram.titleOfSelectedItem!)!
                item.display = display.indexOfSelectedItem > 0 ? displayModes[display.indexOfSelectedItem] : nil
                item.profile = displayProfiles[profile.indexOfSelectedItem]
                let shown = screen.titleOfSelectedItem
                item.screenName = NSScreen.screens.count < 2 || shown == NSScreen.main?.localizedName ? nil : shown
                item.upscale = upscale.state == .on
                let pace = speed.percent
                item.cpuSpeed = pace >= 100 ? nil : pace  // nil: full speed
                let chosen = renderScales[scale.indexOfSelectedItem]
                item.renderScale = chosen == defaultRenderScale ? nil : chosen  // nil follows the default
                let limit = max(maxDiskGiB(item.installerIdentity), item.diskGiB)
                guard let size = Int(disk.stringValue), size >= item.diskGiB && size <= limit else {
                    self.show(InstallError(PT("Disk size must stay the same or increase, up to %@ GB", limit)))
                    return
                }
                self.performSerialized {
                    if size > item.diskGiB {
                        self.state(PT("Growing a cloned disk; keeping a recovery copy…"))
                        try self.library.resize(folder, to: size, settings: item)
                    } else {
                        let lease = try ProductLock(folder)
                        defer { withExtendedLifetime(lease) {} }
                        try item.save(folder)
                    }
                    self.state(PT("Settings saved."))
                }
                /* Save app-level remote access preferences. */
                let expose = exposeToken.state == .on
                if expose != self.exposeTokenViaAppleScript {
                    self.exposeTokenViaAppleScript = expose
                    self.saveExposeTokenPref(expose)
                }
            }
        } catch { show(error) }
    }
    @objc func remove() {
        guard !setupInProgress, let folder = selected, !running.contains(folder) else { return }
        let a = NSAlert()
        a.messageText = PT("Move this %@ machine to the Trash?", system(folder))
        a.informativeText = PT("Its disk and saved files go to the Mac’s Trash. Your install DVD image is kept.")
        a.addButton(withTitle: PT("Move to Trash"))
        a.addButton(withTitle: PT("Cancel"))
        a.beginSheetModal(for: window) {
            if $0 == .alertFirstButtonReturn {
                self.performSerialized {
                    try self.library.trash(folder)
                    self.state(PT("Moved to the Trash."))
                }
            }
        }
    }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !running.isEmpty else { return .terminateNow }
        let sys = system(running.first)
        let a = NSAlert()
        a.messageText = PT("Shut down %@ and quit Ptolemy?", sys)
        a.informativeText =
            PT("%@ shuts down as from its Apple menu; its applications may ask you to save first. Ptolemy quits when all machines have stopped.", sys, sys)
        a.addButton(withTitle: PT("Shut Down and Quit"))
        a.addButton(withTitle: PT("Cancel"))
        // SIGHUP asks Tiger to shut down (stand_window_macos.m); SIGTERM would stop it at once and lose its unwritten data.
        if a.runModal() == .alertFirstButtonReturn {
            quitting = true
            lock.lock()
            cancelled = true
            let pids = running.compactMap { processes[$0]?.processIdentifier }
            lock.unlock()
            for pid in pids { kill(pid, SIGHUP) }
            state(PT("Waiting for machines to shut down…"))
        }
        return .terminateCancel
    }
    /* An install image dropped anywhere on the window starts a new machine with it. */
    private func droppedImage(_ info: NSDraggingInfo) -> URL? {
        let urls =
            info.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true])
            as? [URL]
        return urls?.count == 1 && !setupInProgress ? urls?[0] : nil
    }
    func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard droppedImage(sender) != nil else { return [] }
        ui.stage.dropTarget = true
        return .copy
    }
    func draggingExited(_ sender: NSDraggingInfo?) { ui.stage.dropTarget = false }
    func draggingEnded(_ sender: NSDraggingInfo) { ui.stage.dropTarget = false }
    func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        ui.stage.dropTarget = false
        guard let url = droppedImage(sender) else { return false }
        newMachine()
        choose(url)
        return true
    }
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if !running.isEmpty {
            NSApp.terminate(nil)
            return false
        }
        NSApp.terminate(nil)
        return true
    }
    static func main() {
        let app = NSApplication.shared
        let delegate = PtolemyApp()
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }
}
private func directoryExists(_ url: URL) -> Bool {
    var folder: ObjCBool = false
    return FileManager.default.fileExists(atPath: url.path, isDirectory: &folder) && folder.boolValue
}
