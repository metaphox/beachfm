// Beach FM menu-bar app: plays Shonan Beach FM with AVPlayer and sends it over
// AirPlay 2 to the speaker chosen in the panel's AirPlay picker (a HomePod
// stereo pair is one speaker there). No Music app involved.
//
// Same HTTP control as the Python agent, on 127.0.0.1:<port>:
//   POST /start   POST /stop   GET /status (true/false)   GET /state (JSON)
// Settings come from ~/.beachfm/config.json (stream_url, tunein_id, port).

import AppKit
import AVFoundation
import AVKit
import Network
import ServiceManagement

struct Config: Decodable {
    var streamUrl = "https://shonanbeachfm.out.airtime.pro/shonanbeachfm_c"
    var tuneinId: String? = "s8138"
    var port: UInt16 = 8789
    var watchdogInterval: Double = 20

    enum CodingKeys: CodingKey { case streamUrl, tuneinId, port, watchdogInterval }

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = Config()
        streamUrl = try c.decodeIfPresent(String.self, forKey: .streamUrl) ?? d.streamUrl
        tuneinId = try c.decodeIfPresent(String.self, forKey: .tuneinId) ?? d.tuneinId
        port = try c.decodeIfPresent(UInt16.self, forKey: .port) ?? d.port
        watchdogInterval = try c.decodeIfPresent(Double.self, forKey: .watchdogInterval) ?? d.watchdogInterval
    }

    static func load() -> Config {
        let file = FileManager.default.homeDirectoryForCurrentUser.appending(path: ".beachfm/config.json")
        guard let data = try? Data(contentsOf: file) else { return Config() }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        do { return try decoder.decode(Config.self, from: data) } catch {
            NSLog("Beach FM: ignoring unreadable %@: %@", file.path, "\(error)")
            return Config()
        }
    }
}

struct StartError: LocalizedError {
    let errorDescription: String?
}

@MainActor
final class Radio {
    static let startTimeout: Duration = .seconds(45)
    /// Seconds of audio to buffer ahead; trades latency for fewer dropouts.
    static let bufferSeconds: TimeInterval = 10

    let player = AVPlayer()
    var onChange: () -> Void = {}
    private(set) var wantOn = false
    private(set) var url: URL?
    private(set) var lastError: String?
    private var misses = 0
    private var awake: NSObjectProtocol?
    private var statusObservation: NSKeyValueObservation?

    var isPlaying: Bool { player.timeControlStatus == .playing }

    init() {
        statusObservation = player.observe(\.timeControlStatus) { [weak self] _, _ in
            DispatchQueue.main.async { self?.onChange() }
        }
        Timer.scheduledTimer(withTimeInterval: Config.load().watchdogInterval, repeats: true) { [weak self] _ in
            DispatchQueue.main.async { self?.watchdog() }
        }
    }

    func start() async throws {
        wantOn = true
        misses = 0
        awake = awake ?? ProcessInfo.processInfo.beginActivity(
            options: .idleSystemSleepDisabled, reason: "Playing Beach FM")
        onChange()
        if isPlaying { return }
        let cfg = Config.load()
        var tried: [URL] = []
        for candidate in [URL(string: cfg.streamUrl)].compactMap({ $0 }) {
            tried.append(candidate)
            if try await attempt(candidate) { return }
        }
        for candidate in await tuneInURLs(cfg.tuneinId) where !tried.contains(candidate) {
            tried.append(candidate)
            if try await attempt(candidate) { return }
        }
        let message = "No stream started (tried \(tried.map(\.absoluteString).joined(separator: ", "))): \(lastError ?? "timeout")"
        stop()
        lastError = message
        onChange()
        throw StartError(errorDescription: message)
    }

    func stop() {
        wantOn = false
        lastError = nil
        player.pause()
        player.replaceCurrentItem(with: nil)  // the next start rejoins the live stream instead of old buffer
        if let awake { ProcessInfo.processInfo.endActivity(awake) }
        awake = nil
        onChange()
    }

    var state: [String: Any] {
        let status: String
        switch player.timeControlStatus {
        case .playing: status = "playing"
        case .waitingToPlayAtSpecifiedRate: status = "buffering"
        default: status = "paused"
        }
        return ["state": status, "on": wantOn, "url": url?.absoluteString ?? "",
                "error": lastError ?? player.currentItem?.error?.localizedDescription ?? "",
                "airplay": player.isExternalPlaybackActive]
    }

    /// Plays `candidate` and waits until audio flows. False if it fails or times out.
    private func attempt(_ candidate: URL) async throws -> Bool {
        play(candidate)
        let deadline = ContinuousClock.now + Self.startTimeout
        while ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(500))
            guard wantOn else { throw StartError(errorDescription: "Stopped while starting") }
            if isPlaying {
                NSLog("Beach FM: playing %@", candidate.absoluteString)
                lastError = nil
                return true
            }
            if let error = player.currentItem?.error {
                lastError = error.localizedDescription
                NSLog("Beach FM: %@ failed: %@", candidate.absoluteString, lastError!)
                return false
            }
        }
        lastError = "\(candidate.absoluteString) did not start within \(Self.startTimeout)"
        NSLog("Beach FM: %@", lastError!)
        return false
    }

    private func play(_ candidate: URL) {
        url = candidate
        let item = AVPlayerItem(url: candidate)
        item.preferredForwardBufferDuration = Self.bufferSeconds
        player.replaceCurrentItem(with: item)
        player.play()
    }

    /// Restarts the stream after two checks in a row find it down while switched on.
    private func watchdog() {
        guard wantOn, let url, player.currentItem != nil else { return }
        if isPlaying {
            misses = 0
            return
        }
        misses += 1
        NSLog("Beach FM: stream not playing (%@), check %d", "\(state)", misses)
        if misses >= 2 {
            misses = 0
            play(url)
        }
    }

    private func tuneInURLs(_ id: String?) async -> [URL] {
        guard let id, let lookup = URL(string: "https://opml.radiotime.com/Tune.ashx?id=\(id)&render=json&formats=mp3,aac") else { return [] }
        struct Entry: Decodable { let url: String?; let bitrate: Int? }
        struct Reply: Decodable { let body: [Entry] }
        do {
            let (data, _) = try await URLSession.shared.data(from: lookup)
            return try JSONDecoder().decode(Reply.self, from: data).body
                .sorted { ($0.bitrate ?? 0) > ($1.bitrate ?? 0) }
                .compactMap { $0.url.flatMap(URL.init(string:)) }
        } catch {
            NSLog("Beach FM: TuneIn lookup failed: %@", "\(error)")
            return []
        }
    }
}

/// Minimal HTTP/1.1 server on 127.0.0.1: one request per connection.
final class ControlServer {
    typealias Handler = @MainActor (_ method: String, _ path: String) async -> (Int, String)
    private let listener: NWListener

    init(port: UInt16, handler: @escaping Handler, onState: @escaping (NWListener.State) -> Void) throws {
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: NWEndpoint.Port(rawValue: port)!)
        listener = try NWListener(using: params)
        listener.stateUpdateHandler = onState
        listener.newConnectionHandler = { connection in
            connection.start(queue: .main)
            connection.receive(minimumIncompleteLength: 1, maximumLength: 16384) { data, _, _, _ in
                let requestLine = String(decoding: data ?? Data(), as: UTF8.self)
                    .split(separator: "\r\n", maxSplits: 1).first ?? ""
                let parts = requestLine.split(separator: " ")
                guard parts.count >= 2 else { return connection.cancel() }
                Task { @MainActor in
                    let (code, body) = await handler(String(parts[0]), String(parts[1]))
                    let text = body + "\n"
                    let response = "HTTP/1.1 \(code) \(code == 200 ? "OK" : "Error")\r\n"
                        + "Content-Type: text/plain; charset=utf-8\r\n"
                        + "Content-Length: \(text.utf8.count)\r\nConnection: close\r\n\r\n" + text
                    connection.send(content: Data(response.utf8), completion: .contentProcessed { _ in connection.cancel() })
                }
            }
        }
        listener.start(queue: .main)
    }
}

@MainActor
final class Panel: NSViewController {
    nonisolated static let width: CGFloat = 300
    nonisolated static let padding: CGFloat = 18
    nonisolated static let contentWidth = width - 2 * padding

    let radio: Radio
    private let statusDot = NSView()
    private let statusLabel = Panel.wrappingLabel("", size: NSFont.systemFontSize)
    private let serverLabel = Panel.wrappingLabel("", size: NSFont.smallSystemFontSize, color: .secondaryLabelColor)
    private lazy var playButton = NSButton(title: "Play", target: self, action: #selector(togglePlay))
    private lazy var loginBox = NSButton(checkboxWithTitle: "Open at login", target: self, action: #selector(toggleLogin))

    init(radio: Radio) {
        self.radio = radio
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    static func wrappingLabel(_ text: String, size: CGFloat, weight: NSFont.Weight = .regular,
                              color: NSColor = .labelColor, width: CGFloat = contentWidth) -> NSTextField {
        let label = NSTextField(wrappingLabelWithString: text)
        label.font = .systemFont(ofSize: size, weight: weight)
        label.textColor = color
        label.preferredMaxLayoutWidth = width
        label.isSelectable = false
        return label
    }

    override func loadView() {
        let title = Self.wrappingLabel("Shonan Beach FM", size: 15, weight: .semibold)
        let subtitle = Self.wrappingLabel("湘南ビーチFM · 78.9 MHz", size: NSFont.smallSystemFontSize,
                                          color: .secondaryLabelColor)
        let header = NSStackView(views: [title, subtitle])
        header.orientation = .vertical
        header.alignment = .leading
        header.spacing = 2

        statusDot.wantsLayer = true
        statusDot.layer?.cornerRadius = 4
        statusDot.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([statusDot.widthAnchor.constraint(equalToConstant: 8),
                                     statusDot.heightAnchor.constraint(equalToConstant: 8)])
        statusLabel.preferredMaxLayoutWidth = Self.contentWidth - 16
        let statusRow = NSStackView(views: [statusDot, statusLabel])
        statusRow.alignment = .centerY
        statusRow.spacing = 8

        playButton.controlSize = .large
        playButton.bezelStyle = .push
        playButton.keyEquivalent = "\r"

        let quit = NSButton(title: "Quit", target: NSApp, action: #selector(NSApplication.terminate(_:)))
        quit.controlSize = .small
        let footer = NSStackView(views: [loginBox, NSView(), quit])
        footer.distribution = .fill

        let separator = NSBox()
        separator.boxType = .separator

        let stack = NSStackView(views: [header, statusRow, speakerCard, playButton, separator, footer, serverLabel])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 14
        stack.setCustomSpacing(10, after: separator)
        stack.edgeInsets = NSEdgeInsets(top: Self.padding, left: Self.padding, bottom: Self.padding, right: Self.padding)
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.widthAnchor.constraint(equalToConstant: Self.width).isActive = true
        for fullWidth in [header, speakerCard, playButton, separator, footer, serverLabel] as [NSView] {
            fullWidth.widthAnchor.constraint(equalToConstant: Self.contentWidth).isActive = true
        }
        view = stack
        refresh()
    }

    private lazy var speakerCard: NSView = {
        let picker = AVRoutePickerView()
        picker.player = radio.player
        picker.isRoutePickerButtonBordered = false
        picker.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([picker.widthAnchor.constraint(equalToConstant: 32),
                                     picker.heightAnchor.constraint(equalToConstant: 32)])
        let textWidth = Self.contentWidth - 2 * 12 - 32 - 10
        let text = NSStackView(views: [
            Self.wrappingLabel("Speaker", size: NSFont.systemFontSize, weight: .medium, width: textWidth),
            Self.wrappingLabel("Click the AirPlay icon and choose the HomePod pair. The choice holds until Beach FM quits.",
                               size: NSFont.smallSystemFontSize, color: .secondaryLabelColor, width: textWidth),
        ])
        text.orientation = .vertical
        text.alignment = .leading
        text.spacing = 2
        let row = NSStackView(views: [picker, text])
        row.alignment = .centerY
        row.spacing = 10
        row.edgeInsets = NSEdgeInsets(top: 12, left: 12, bottom: 12, right: 12)
        row.wantsLayer = true
        row.layer?.cornerRadius = 10
        row.layer?.backgroundColor = NSColor.quaternaryLabelColor.withAlphaComponent(0.08).cgColor
        let card = row
        return card
    }()

    func refresh() {
        guard isViewLoaded else { return }
        let (text, color): (String, NSColor) = switch (radio.wantOn, radio.isPlaying, radio.lastError) {
        case (true, true, _): ("Playing", .systemGreen)
        case (true, false, _): ("Connecting…", .systemOrange)
        case (false, _, let error?): ("Off: \(error)", .systemRed)
        default: ("Off", .tertiaryLabelColor)
        }
        statusLabel.stringValue = text
        statusDot.layer?.backgroundColor = color.cgColor
        playButton.title = radio.wantOn ? "Stop" : "Play"
        loginBox.state = SMAppService.mainApp.status == .enabled ? .on : .off
    }

    func showServer(_ text: String) {
        serverLabel.stringValue = text
    }

    @objc private func togglePlay() {
        if radio.wantOn {
            radio.stop()
        } else {
            Task { try? await radio.start() }
        }
    }

    @objc private func toggleLogin() {
        do {
            if SMAppService.mainApp.status == .enabled {
                try SMAppService.mainApp.unregister()
            } else {
                try SMAppService.mainApp.register()
            }
        } catch {
            NSAlert(error: error).runModal()
        }
        refresh()
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let radio = Radio()
    private lazy var panel = Panel(radio: radio)
    private let popover = NSPopover()
    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    private var server: ControlServer?

    func applicationDidFinishLaunching(_ notification: Notification) {
        popover.contentViewController = panel
        popover.behavior = .transient
        statusItem.button?.target = self
        statusItem.button?.action = #selector(togglePopover)
        radio.onChange = { [weak self] in self?.refresh() }
        refresh()
        startServer()
    }

    private func refresh() {
        let symbol = radio.wantOn ? (radio.isPlaying ? "radio.fill" : "radio") : "radio"
        statusItem.button?.image = NSImage(systemSymbolName: symbol, accessibilityDescription: "Beach FM")
        statusItem.button?.appearsDisabled = !radio.wantOn
        panel.refresh()
    }

    @objc private func togglePopover() {
        if popover.isShown {
            popover.performClose(nil)
        } else if let button = statusItem.button {
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            NSApp.activate()
        }
    }

    private func startServer() {
        let port = Config.load().port
        do {
            server = try ControlServer(port: port, handler: { [radio] method, path in
                switch (method, path) {
                case ("POST", "/start"):
                    do { try await radio.start(); return (200, "on") } catch { return (500, error.localizedDescription) }
                case ("POST", "/stop"):
                    radio.stop()
                    return (200, "off")
                case ("GET", "/status"):
                    return (200, radio.wantOn && radio.isPlaying ? "true" : "false")
                case ("GET", "/state"):
                    let json = try? JSONSerialization.data(withJSONObject: radio.state, options: [.sortedKeys, .withoutEscapingSlashes])
                    return (200, String(decoding: json ?? Data(), as: UTF8.self))
                default:
                    return (404, "use POST /start, POST /stop, GET /status, GET /state")
                }
            }, onState: { [weak self] state in
                DispatchQueue.main.async {
                    switch state {
                    case .ready: self?.panel.showServer("Control: http://127.0.0.1:\(port)")
                    case .failed(let error): self?.panel.showServer(Self.serverFailure(port, error))
                    default: break
                    }
                }
            })
        } catch {
            panel.showServer(Self.serverFailure(port, error))
        }
    }

    private static func serverFailure(_ port: UInt16, _ error: Error) -> String {
        if case NWError.posix(.EADDRINUSE) = error {
            return "Siri control off: port \(port) is taken by another program (the Python agent?). Playback here still works."
        }
        return "Siri control off: \(error.localizedDescription)"
    }
}

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.setActivationPolicy(.accessory)
    app.run()
}
