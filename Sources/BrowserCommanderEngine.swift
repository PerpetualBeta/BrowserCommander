import AppKit
import ApplicationServices

// MARK: - Module-level state for C-compatible CGEvent tap callback

private var _commanderTap: CFMachPort?
var _isEnabled: Bool = true
private var _onAction: ((CommanderAction) -> Void)?
/// Whether a binding is set at all.
///
/// Shortcuts can be cleared from Settings, and a cleared one is stored as key
/// code 0 with no modifiers. **Key code 0 is the letter A**, so without this
/// every cleared shortcut would silently rebind itself to a bare A. Note that
/// "no modifiers" alone cannot mean unset here: Go Back ships as Backspace with
/// no modifiers.
private func isBound(_ keyCode: UInt16, _ modifiers: NSEvent.ModifierFlags) -> Bool {
    keyCode != 0 || !modifiers.intersection([.command, .control, .option, .shift]).isEmpty
}

private var _linkHUDKeyCode: UInt16 = 37  // L
private var _linkHUDModifiers: NSEvent.ModifierFlags = [.command, .control, .option, .shift]
private var _goBackKeyCode: UInt16 = 51       // Backspace
private var _goBackModifiers: NSEvent.ModifierFlags = []
private var _goForwardKeyCode: UInt16 = 51    // Backspace
private var _goForwardModifiers: NSEvent.ModifierFlags = [.shift]

/// Set to true when the Link HUD is visible — suppresses backspace interception
var _linkHUDIsVisible: Bool = false

/// Actions the engine can trigger
enum CommanderAction {
    case goBack
    case goForward
    case showLinkHUD
}

/// Bundle IDs of known web browsers
let browserBundleIDs: Set<String> = [
    "com.apple.Safari",
    "com.apple.SafariTechnologyPreview",
    "com.google.Chrome",
    "com.google.Chrome.canary",
    "org.mozilla.firefox",
    "org.mozilla.firefoxdeveloperedition",
    "org.mozilla.nightly",
    "company.thebrowser.Browser",       // Arc
    "com.microsoft.edgemac",
    "com.brave.Browser",
    "com.operasoftware.Opera",
    "com.vivaldi.Vivaldi",
    "com.kagi.kagimacOS",               // Orion
    "org.chromium.Chromium",
    "com.nickvision.nicegram",
    "app.zen-browser.zen",              // Zen Browser
    "com.sigmaos.sigmaos.macos",        // SigmaOS
    "org.mozilla.waterfox",             // Waterfox
    "org.waterfoxproject.waterfox",     // Waterfox (older builds)
    "io.gitlab.librewolf-community.librewolf",  // LibreWolf
    "net.mullvad.mullvadbrowser",       // Mullvad Browser
    "org.torproject.torbrowser",        // Tor Browser
    "org.mozilla.tor browser",          // Tor Browser (older builds)
]

/// AX roles that indicate the focused element is a text input
private let textInputRoles: Set<String> = [
    "AXTextField",
    "AXTextArea",
    "AXSearchField",
    "AXComboBox",
]

// MARK: - CGEvent tap callback

private func commanderCallback(
    proxy: CGEventTapProxy,
    type: CGEventType,
    event: CGEvent,
    refcon: UnsafeMutableRawPointer?
) -> Unmanaged<CGEvent>? {
    if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
        if let tap = _commanderTap {
            CGEvent.tapEnable(tap: tap, enable: true)
        }
        return Unmanaged.passUnretained(event)
    }

    guard _isEnabled, type == .keyDown else {
        return Unmanaged.passUnretained(event)
    }

    let keyCode = UInt16(event.getIntegerValueField(.keyboardEventKeycode))
    let modifiers = NSEvent.ModifierFlags(rawValue: UInt(event.flags.rawValue))
        .intersection([.command, .control, .option, .shift])

    guard let frontApp = NSWorkspace.shared.frontmostApplication,
          let bundleID = frontApp.bundleIdentifier,
          browserBundleIDs.contains(bundleID)
    else {
        return Unmanaged.passUnretained(event)
    }

    // Link HUD hotkey
    //
    // `isBound` first, always. keyCode 0 is the letter A, so a cleared binding
    // of (0, no modifiers) matches a bare A keypress. This one is worse than
    // the two below: it uses `contains`, and `modifiers.contains([])` is true
    // for every keystroke, so an unset binding would fire the HUD on every A
    // typed in a browser.
    //
    // Exact equality, like Go Back and Go Forward, not `contains`. A function
    // key may now be recorded with no modifier, and `contains([])` would let
    // a bare F5 binding also swallow command-F5, which is the VoiceOver
    // toggle. For the four-modifier default the two tests agree.
    let linkMods = _linkHUDModifiers.intersection([.command, .control, .option, .shift])
    if isBound(_linkHUDKeyCode, _linkHUDModifiers)
        && keyCode == _linkHUDKeyCode && modifiers == linkMods {
        DispatchQueue.main.async { _onAction?(.showLinkHUD) }
        return nil
    }

    // Go Back / Go Forward
    let goBackMods = _goBackModifiers.intersection([.command, .control, .option, .shift])
    let goForwardMods = _goForwardModifiers.intersection([.command, .control, .option, .shift])
    let isGoBack = isBound(_goBackKeyCode, _goBackModifiers)
        && keyCode == _goBackKeyCode && modifiers == goBackMods
    let isGoForward = isBound(_goForwardKeyCode, _goForwardModifiers)
        && keyCode == _goForwardKeyCode && modifiers == goForwardMods

    if isGoBack || isGoForward {
        if _linkHUDIsVisible {
            return Unmanaged.passUnretained(event)
        }
        if isTextFieldFocused(pid: frontApp.processIdentifier) {
            return Unmanaged.passUnretained(event)
        }
        if isOtherAppFocused(browserPID: frontApp.processIdentifier) {
            return Unmanaged.passUnretained(event)
        }
        if isGoBack {
            DispatchQueue.main.async { _onAction?(.goBack) }
            return nil
        } else {
            DispatchQueue.main.async { _onAction?(.goForward) }
            return nil
        }
    }

    return Unmanaged.passUnretained(event)
}

/// Checks if the system-wide focused element belongs to a different process than the browser
/// (e.g. a Browser Notes panel is key while the browser is frontmost)
func isOtherAppFocused(browserPID: pid_t) -> Bool {
    let systemWide = AXUIElementCreateSystemWide()
    var focusedValue: CFTypeRef?
    guard AXUIElementCopyAttributeValue(systemWide, kAXFocusedUIElementAttribute as CFString, &focusedValue) == .success else {
        return false
    }
    var pid: pid_t = 0
    AXUIElementGetPid(focusedValue as! AXUIElement, &pid)
    return pid != 0 && pid != browserPID
}

/// Uses the Accessibility API to check if the currently focused UI element is a text input
func isTextFieldFocused(pid: pid_t) -> Bool {
    let axApp = AXUIElementCreateApplication(pid)

    var focusedValue: CFTypeRef?
    let result = AXUIElementCopyAttributeValue(axApp, kAXFocusedUIElementAttribute as CFString, &focusedValue)
    guard result == .success else { return true }

    let element = focusedValue as! AXUIElement
    var roleValue: CFTypeRef?
    AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &roleValue)

    if let role = roleValue as? String {
        if textInputRoles.contains(role) { return true }

        if role == "AXWebArea" || role == "AXGroup" {
            var focusedChild: CFTypeRef?
            let childResult = AXUIElementCopyAttributeValue(element, kAXFocusedUIElementAttribute as CFString, &focusedChild)
            if childResult == .success {
                let child = focusedChild as! AXUIElement
                var childRole: CFTypeRef?
                AXUIElementCopyAttributeValue(child, kAXRoleAttribute as CFString, &childRole)
                if let cr = childRole as? String, textInputRoles.contains(cr) { return true }
            }
        }
    }

    var subroleValue: CFTypeRef?
    AXUIElementCopyAttributeValue(element, kAXSubroleAttribute as CFString, &subroleValue)
    if let subrole = subroleValue as? String {
        if subrole.contains("Text") || subrole.contains("Search") { return true }
    }

    return false
}

// MARK: - BrowserCommanderEngine

@MainActor
@Observable
final class BrowserCommanderEngine {
    var isActive: Bool = false
    var permissionGranted: Bool = false
    var isEnabled: Bool = true {
        didSet {
            _isEnabled = isEnabled
            UserDefaults.standard.set(isEnabled, forKey: "browserCommanderEnabled")
        }
    }

    private var eventTap: CFMachPort?
    private var permissionTimer: Timer?
    private var scrapeInFlight = false
    private let linkHUD = LinkHUDPanel()

    func updateLinkHUDHotkey(keyCode: UInt16, modifiers: NSEvent.ModifierFlags) {
        _linkHUDKeyCode = keyCode
        _linkHUDModifiers = modifiers
        republishHotkeys()
    }

    func updateGoBackHotkey(keyCode: UInt16, modifiers: NSEvent.ModifierFlags) {
        _goBackKeyCode = keyCode
        _goBackModifiers = modifiers
        republishHotkeys()
    }

    func updateGoForwardHotkey(keyCode: UInt16, modifiers: NSEvent.ModifierFlags) {
        _goForwardKeyCode = keyCode
        _goForwardModifiers = modifiers
        republishHotkeys()
    }

    /// Publish the current set of bindings to the JorvikKit registry so other
    /// apps (ShortcutHUD) can list them. All three bindings are browser-only.
    private func republishHotkeys() {
        // Cleared bindings are left out rather than published as key code 0,
        // which ShortcutHUD would otherwise list as the letter A.
        var all: [JorvikHotkey] = []
        if isBound(_linkHUDKeyCode, _linkHUDModifiers) {
            all.append(JorvikHotkey(actionTitle: "Show Link HUD",
                                    keyCode: _linkHUDKeyCode,
                                    modifiers: _linkHUDModifiers,
                                    activeContext: .browser))
        }
        if isBound(_goBackKeyCode, _goBackModifiers) {
            all.append(JorvikHotkey(actionTitle: "Go Back",
                                    keyCode: _goBackKeyCode,
                                    modifiers: _goBackModifiers,
                                    activeContext: .browser))
        }
        if isBound(_goForwardKeyCode, _goForwardModifiers) {
            all.append(JorvikHotkey(actionTitle: "Go Forward",
                                    keyCode: _goForwardKeyCode,
                                    modifiers: _goForwardModifiers,
                                    activeContext: .browser))
        }
        JorvikHotkeyRegistry.publish(all)
    }

    func start() {
        guard !isActive else { return }

        isEnabled = UserDefaults.standard.object(forKey: "browserCommanderEnabled") != nil
            ? UserDefaults.standard.bool(forKey: "browserCommanderEnabled")
            : true
        _isEnabled = isEnabled

        if UserDefaults.standard.object(forKey: "linkHUDKeyCode") != nil {
            _linkHUDKeyCode = UInt16(UserDefaults.standard.integer(forKey: "linkHUDKeyCode"))
            _linkHUDModifiers = NSEvent.ModifierFlags(rawValue: UInt(UserDefaults.standard.integer(forKey: "linkHUDModifiers")))
        }
        if UserDefaults.standard.object(forKey: "goBackKeyCode") != nil {
            _goBackKeyCode = UInt16(UserDefaults.standard.integer(forKey: "goBackKeyCode"))
            _goBackModifiers = NSEvent.ModifierFlags(rawValue: UInt(UserDefaults.standard.integer(forKey: "goBackModifiers")))
        }
        if UserDefaults.standard.object(forKey: "goForwardKeyCode") != nil {
            _goForwardKeyCode = UInt16(UserDefaults.standard.integer(forKey: "goForwardKeyCode"))
            _goForwardModifiers = NSEvent.ModifierFlags(rawValue: UInt(UserDefaults.standard.integer(forKey: "goForwardModifiers")))
        }

        republishHotkeys()

        _onAction = { [weak self] action in
            Task { @MainActor in
                self?.handleAction(action)
            }
        }

        // Version-gated: system prompt below macOS 27.3; on 27.3+ a silent
        // registration that puts the app under Recently Requested in the pane.
        let trusted = JorvikPermissionWatcher.promptForAccessibility()
        permissionGranted = trusted

        if trusted {
            if tryCreateEventTap() { isActive = true }
        } else {
            permissionTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] timer in
                if AXIsProcessTrusted() {
                    Task { @MainActor in
                        guard let self else { return }
                        self.permissionGranted = true
                        if self.tryCreateEventTap() { self.isActive = true }
                    }
                    timer.invalidate()
                }
            }
        }
    }

    func stop() {
        isActive = false
        permissionTimer?.invalidate()
        permissionTimer = nil
        if let tap = eventTap { CGEvent.tapEnable(tap: tap, enable: false) }
        eventTap = nil
        _commanderTap = nil
    }

    private func handleAction(_ action: CommanderAction) {
        switch action {
        case .goBack:
            sendKeyCombo(keyCode: 33, flags: .maskCommand)
        case .goForward:
            sendKeyCombo(keyCode: 30, flags: .maskCommand)
        case .showLinkHUD:
            showLinkNavigator()
        }
    }

    private func sendKeyCombo(keyCode: UInt16, flags: CGEventFlags) {
        let source = CGEventSource(stateID: .hidSystemState)
        guard let keyDown = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: true),
              let keyUp = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: false)
        else { return }
        keyDown.flags = flags
        keyUp.flags = flags
        // Post after the session taps, not at the HID tap. The trigger is often
        // a Hyper shortcut, so Caps Lock is still held when this fires, and
        // HyperCaps' session tap would add all four modifiers to command-[.
        keyDown.post(tap: .cgAnnotatedSessionEventTap)
        keyUp.post(tap: .cgAnnotatedSessionEventTap)
    }

    private func showLinkNavigator() {
        // One scrape at a time — mashing the hotkey while a slow page is
        // being crawled must not stack up concurrent scrapes
        guard !scrapeInFlight else { return }
        guard let frontApp = NSWorkspace.shared.frontmostApplication else { return }
        scrapeInFlight = true
        let pid = frontApp.processIdentifier
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let links = LinkScraper.scrapeLinks(pid: pid)
            DispatchQueue.main.async {
                guard let self else { return }
                self.scrapeInFlight = false
                guard !links.isEmpty else { return }
                self.linkHUD.show(links: links, browserPID: pid)
            }
        }
    }

    private func tryCreateEventTap() -> Bool {
        if eventTap != nil { return true }
        let mask: CGEventMask = (1 << CGEventType.keyDown.rawValue)
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .tailAppendEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: commanderCallback,
            userInfo: nil
        ) else { return false }

        eventTap = tap
        _commanderTap = tap
        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        return true
    }
}
