import AppKit
import Foundation

/// Small menu-bar item so the app is controllable without a terminal:
/// shows links (click to open in the default browser, or copy), connection
/// status, log access, and Quit.
final class MenuBarController: NSObject {
    struct Link {
        let label: String
        let url: String
    }

    private let statusItem: NSStatusItem
    private let links: [Link]
    private let accessCode: String?
    private var lowImpact: Bool
    private let onLowImpactChanged: ((Bool) -> Void)?
    private let onQuit: () -> Void
    private var clientStatusItem: NSMenuItem!
    private var summaryItem: NSMenuItem?
    private var lowImpactItem: NSMenuItem?

    init(displayName: String, summary: String, accessCode: String?, links: [Link],
         lowImpact: Bool = false, onLowImpactChanged: ((Bool) -> Void)? = nil,
         onQuit: @escaping () -> Void) {
        self.links = links
        self.accessCode = accessCode
        self.lowImpact = lowImpact
        self.onLowImpactChanged = onLowImpactChanged
        self.onQuit = onQuit
        self.statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        super.init()

        if let button = statusItem.button {
            let symbol = NSImage(systemSymbolName: "display.2", accessibilityDescription: "SecondScreen")
                ?? NSImage(systemSymbolName: "rectangle.on.rectangle", accessibilityDescription: "SecondScreen")
            if let symbol {
                symbol.isTemplate = true
                button.image = symbol
            } else {
                button.title = "2nd"
            }
            button.toolTip = "SecondScreen"
        }
        buildMenu(displayName: displayName, summary: summary)
    }

    private func buildMenu(displayName: String, summary: String) {
        let menu = NSMenu()
        menu.autoenablesItems = false

        let title = NSMenuItem(title: displayName, action: nil, keyEquivalent: "")
        title.isEnabled = false
        menu.addItem(title)

        let info = NSMenuItem(title: summary, action: nil, keyEquivalent: "")
        info.isEnabled = false
        menu.addItem(info)
        summaryItem = info

        let codeItem = NSMenuItem(title: accessCode.map { "Access code: \($0)" } ?? "Access code: disabled",
                                  action: nil, keyEquivalent: "")
        codeItem.isEnabled = false
        menu.addItem(codeItem)
        if accessCode != nil {
            let copyCode = NSMenuItem(title: "Copy access code", action: #selector(copyAccessCode(_:)), keyEquivalent: "")
            copyCode.target = self
            menu.addItem(copyCode)
        }
        let impact = NSMenuItem(title: "Low-impact mode (30 fps max)",
                                action: #selector(toggleLowImpact(_:)), keyEquivalent: "")
        impact.target = self
        impact.state = lowImpact ? .on : .off
        lowImpactItem = impact
        menu.addItem(impact)
        menu.addItem(.separator())

        if links.isEmpty {
            let none = NSMenuItem(title: "No reachable network address", action: nil, keyEquivalent: "")
            none.isEnabled = false
            menu.addItem(none)
        } else {
            for link in links {
                // Show the full URL in the menu so it can be typed into the tablet
                // when the app is running without a terminal. Clicking opens it on the Mac.
                let open = NSMenuItem(title: "\(link.label): \(link.url)", action: #selector(openLink(_:)), keyEquivalent: "")
                open.target = self
                open.representedObject = link.url
                menu.addItem(open)

                let copy = NSMenuItem(title: "Copy \(link.label) link", action: #selector(copyLink(_:)), keyEquivalent: "")
                copy.target = self
                copy.representedObject = link.url
                menu.addItem(copy)
            }
        }
        menu.addItem(.separator())

        clientStatusItem = NSMenuItem(title: "Waiting for tablet…", action: nil, keyEquivalent: "")
        clientStatusItem.isEnabled = false
        menu.addItem(clientStatusItem)
        menu.addItem(.separator())

        let logItem = NSMenuItem(title: "Open Log", action: #selector(openLog), keyEquivalent: "")
        logItem.target = self
        menu.addItem(logItem)

        let quitItem = NSMenuItem(title: "Quit SecondScreen", action: #selector(quit), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)

        statusItem.menu = menu
    }

    /// Refreshes the summary line and low-impact checkmark after an in-process
    /// configuration change (effective fps / mode toggle).
    func updateSummary(_ summary: String, lowImpact: Bool? = nil) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.summaryItem?.title = summary
            if let lowImpact {
                self.lowImpact = lowImpact
                self.lowImpactItem?.state = lowImpact ? .on : .off
            }
        }
    }

    func setClientCount(_ count: Int) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let text: String
            switch count {
            case 0: text = "Waiting for tablet…"
            case 1: text = "1 device connected"
            default: text = "\(count) devices connected"
            }
            self.clientStatusItem.title = text
            self.statusItem.button?.toolTip = "SecondScreen — \(text)"
        }
    }

    @objc private func openLink(_ sender: NSMenuItem) {
        guard let text = sender.representedObject as? String, let url = URL(string: text) else { return }
        NSWorkspace.shared.open(url)
    }

    @objc private func copyLink(_ sender: NSMenuItem) {
        guard let text = sender.representedObject as? String else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    @objc private func copyAccessCode(_ sender: NSMenuItem) {
        guard let accessCode else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(accessCode, forType: .string)
    }

    @objc private func toggleLowImpact(_ sender: NSMenuItem) {
        let enabled = sender.state != .on
        sender.state = enabled ? .on : .off
        onLowImpactChanged?(enabled)
    }

    @objc private func openLog() {
        let url = URL(fileURLWithPath: Log.path)
        if !NSWorkspace.shared.open(url) {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        }
    }

    @objc private func quit() {
        onQuit()
    }
}

/// Thread-safe bridge so the server queue can update the menu bar created later on
/// the main thread during startup.
final class UIRelay {
    private let lock = NSLock()
    private var menuBar: MenuBarController?

    func attach(_ menuBar: MenuBarController) {
        lock.lock()
        self.menuBar = menuBar
        lock.unlock()
    }

    func clientCount(_ count: Int) {
        lock.lock()
        let menuBar = self.menuBar
        lock.unlock()
        menuBar?.setClientCount(count)
    }
}
