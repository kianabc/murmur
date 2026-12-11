import AppKit
import ApplicationServices

/// Whether there is somewhere for text to land.
///
/// Dictating with no text field focused ends in nothing: the transcript is
/// pasted into a window that ignores it. Better not to open the recorder at all.
///
/// The bias is deliberately one-sided. Accessibility is inconsistent across
/// apps — Electron, web views and custom text engines all describe themselves
/// differently, and some describe themselves not at all — so a wrong "no" is far
/// more damaging than a wrong "yes": it makes the app look broken while the user
/// is staring at a perfectly good text field. Only an explicit, unambiguous
/// non-text role counts as a refusal. Everything else, including silence from
/// the app, is treated as maybe.
public enum EditableFocus: Equatable, Sendable {
    /// A text field, text area or anything else that takes typing.
    case editable
    /// Something that unambiguously cannot: a button, an image, a bare window.
    case notEditable(role: String)
    /// Accessibility is unavailable, or the app didn't say enough to judge.
    case unknown

    /// Only an explicit refusal blocks. `unknown` always proceeds.
    public var allowsDictation: Bool { !isRefusal }
    public var isRefusal: Bool { if case .notEditable = self { return true }; return false }
}

public struct FocusReading: Sendable {
    public let focus: EditableFocus
    /// What the element said about itself, for tuning the lists against reality.
    public let description: String
    /// The focused element is itself a password field. Asked of the field, not
    /// of the system: macOS's secure-input switch is on whenever *any* app has
    /// it on, and apps leave it on by mistake.
    public let isPasswordField: Bool

    public init(focus: EditableFocus, description: String, isPasswordField: Bool = false) {
        self.focus = focus
        self.description = description
        self.isPasswordField = isPasswordField
    }
}

public enum FocusProbe {
    /// Accessibility calls are synchronous IPC into another app, and the default
    /// timeout is six seconds. On the path that opens the recorder that is not a
    /// budget, it's a hang — so cap it hard. A probe that times out reports
    /// `unknown`, which proceeds, which is the right answer anyway.
    private static let messagingTimeout: Float = 0.15
    /// Roles that take text. Chromium maps `contenteditable` onto AXTextArea, so
    /// this covers most web and Electron editors too.
    private static let editableRoles: Set<String> = [
        kAXTextFieldRole, kAXTextAreaRole, kAXComboBoxRole, "AXSearchField",
    ]

    /// Decides from what the focused element says about itself.
    ///
    /// Written against what real apps actually reported, which was not what the
    /// first version assumed:
    ///
    ///   Claude, WhatsApp  AXTextArea   settable       takes text
    ///   Ghostty           AXTextArea   NOT settable   takes text
    ///   Google Chrome     AXTextField  settable       takes text
    ///   Claude            AXGroup      NOT settable   takes nothing
    ///
    /// Two signals had to be thrown out. `selectedTextRange` was true in every
    /// single reading including the failing one, so it distinguishes nothing —
    /// containers advertise it happily. `valueSettable` cannot stand alone
    /// either, because a terminal reports false and pastes perfectly well.
    ///
    /// So the role decides, and a settable value is kept only as an escape hatch
    /// for a custom text engine calling itself something non-standard. An
    /// earlier version had this backwards: it consulted the role first and then
    /// fell back to the useless signal, which is how a focused AXGroup was
    /// treated as a text field and a dictation vanished into it in silence.
    public static func classify(role: String, valueSettable: Bool) -> EditableFocus {
        if editableRoles.contains(role) { return .editable }
        if valueSettable { return .editable }
        return .notEditable(role: role.isEmpty ? "no role" : role)
    }

    public static func current() -> EditableFocus { probe().focus }

    // MARK: - Waking Electron's accessibility tree

    /// Electron and Chromium apps don't build their accessibility tree until an
    /// assistive app asks for it. Until then the focused element of a perfectly
    /// good text box reads as an AXGroup or as nothing at all, and the paste was
    /// diverted to the clipboard with "Couldn't type that". On a Mac that already
    /// runs another accessibility tool the tree is on and none of this shows, so
    /// it only appeared on fresh machines.
    ///
    /// `AXManualAccessibility` is Electron's documented switch for exactly this.
    /// Apps that don't know it return an error; Chromium browsers are then woken
    /// their own way, below, and everything else is left alone.
    private static let manualAccessibility = "AXManualAccessibility" as CFString

    /// How long after first waking an app its refusals are not believed. The
    /// tree is built asynchronously; a reading taken before it exists describes
    /// the empty tree, not the field the user is looking at.
    public static let wakeGrace: TimeInterval = 3

    private static let wakeLock = NSLock()
    nonisolated(unsafe) private static var wokenAt: [pid_t: Date] = [:]

    /// Asks the app to build its accessibility tree. Cheap after the first call
    /// for a given process: the switch stays on for the life of the process.
    public static func wakeAccessibility(pid: pid_t, now: Date = Date()) {
        guard pid > 0, pid != ProcessInfo.processInfo.processIdentifier, AXIsProcessTrusted() else { return }
        wakeLock.lock()
        let already = wokenAt[pid] != nil
        if !already { wokenAt[pid] = now }
        wakeLock.unlock()
        if already { return }

        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, messagingTimeout)
        let status = AXUIElementSetAttributeValue(app, manualAccessibility, kCFBooleanTrue)
        let running = NSRunningApplication(processIdentifier: pid)
        let name = running?.localizedName ?? "pid \(pid)"
        if status == .success {
            Log.echo("focus: switched on accessibility for \(name)")
        } else if isChromiumBrowser(running) {
            wakeChromium(app, name: name)
        }
    }

    // MARK: - Waking Chrome and other Chromium browsers

    /// Chrome ignores Electron's switch. What wakes it is `AXEnhancedUserInterface`,
    /// the attribute VoiceOver sets; it is the same thing as ticking "Native
    /// accessibility API support" in chrome://accessibility. Measured on Chrome
    /// 158 with a fresh profile:
    ///
    /// - asleep, a focused text box reads as "nothing focused";
    /// - about two seconds after the attribute is set it reads as AXTextField;
    /// - clearing the attribute puts Chrome back to sleep, so it is left set;
    /// - Chrome remembers being awake across quit and relaunch, so in practice
    ///   this happens once per Chrome profile.
    ///
    /// The call returns an error even when it works, so its result is ignored.
    /// A Chrome that already answers with a focused element is awake and left
    /// alone, which is the usual case on a Mac that has run Murmur before.
    private static let enhancedUserInterface = "AXEnhancedUserInterface" as CFString

    private static func wakeChromium(_ app: AXUIElement, name: String) {
        var focused: CFTypeRef?
        if AXUIElementCopyAttributeValue(app, kAXFocusedUIElementAttribute as CFString, &focused) == .success {
            return
        }
        _ = AXUIElementSetAttributeValue(app, enhancedUserInterface, kCFBooleanTrue)
        Log.echo("focus: switched on accessibility for \(name) (Chromium)")
    }

    /// Browsers built on Chromium. Electron apps answer the Electron switch and
    /// never get here.
    static let chromiumBundleIDs: Set<String> = [
        "com.google.Chrome", "com.google.Chrome.beta", "com.google.Chrome.dev",
        "com.google.Chrome.canary", "org.chromium.Chromium", "com.brave.Browser",
        "com.brave.Browser.beta", "com.brave.Browser.nightly", "com.microsoft.edgemac",
        "com.microsoft.edgemac.Beta", "com.microsoft.edgemac.Dev", "com.microsoft.edgemac.Canary",
        "company.thebrowser.Browser", "company.thebrowser.dia", "com.vivaldi.Vivaldi",
        "com.operasoftware.Opera", "com.operasoftware.OperaGX", "ai.perplexity.comet",
    ]

    /// By bundle id, or else by the shape every Chromium browser shares: a
    /// "<Name> Framework.framework" holding Chromium, other than Electron's.
    public static func isChromiumBrowser(bundleID: String?, frameworks: [String]) -> Bool {
        if let id = bundleID, chromiumBundleIDs.contains(id) { return true }
        return frameworks.contains { $0.hasSuffix(" Framework.framework") && $0 != "Electron Framework.framework" }
    }

    static func isChromiumBrowser(_ app: NSRunningApplication?) -> Bool {
        guard let app else { return false }
        var frameworks: [String] = []
        if let url = app.bundleURL?.appendingPathComponent("Contents/Frameworks") {
            frameworks = (try? FileManager.default.contentsOfDirectory(atPath: url.path)) ?? []
        }
        return isChromiumBrowser(bundleID: app.bundleIdentifier, frameworks: frameworks)
    }

    /// Wakes whatever is in front.
    public static func wakeFrontmost() {
        guard let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier else { return }
        wakeAccessibility(pid: pid)
    }

    /// Whether `pid` was first woken so recently that its tree may not exist yet.
    static func isWarmingUp(pid: pid_t, now: Date = Date()) -> Bool {
        wakeLock.lock(); defer { wakeLock.unlock() }
        guard let at = wokenAt[pid] else { return false }
        return now.timeIntervalSince(at) < wakeGrace
    }

    /// A refusal from an app whose tree is still being built is not evidence:
    /// it becomes `unknown`, and unknown pastes. Pure, so it can be tested.
    public static func discountingWarmUp(_ focus: EditableFocus, warmingUp: Bool) -> EditableFocus {
        guard warmingUp, focus.isRefusal else { return focus }
        return .unknown
    }

    /// Verdict and diagnostics from a single pass. They used to be two calls,
    /// which meant paying for every accessibility round trip twice on the path
    /// that opens the recorder.
    public static func probe() -> FocusReading {
        guard AXIsProcessTrusted() else {
            return FocusReading(focus: .unknown, description: "accessibility not granted")
        }

        // Ask Electron apps to build their tree, in case nothing has yet. When
        // this is the first time, the answer below may describe the empty tree,
        // so a refusal from it is discounted.
        let frontPID = NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0
        wakeAccessibility(pid: frontPID)
        let warmingUp = isWarmingUp(pid: frontPID)

        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, messagingTimeout)

        var focusedRef: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(
            system, kAXFocusedUIElementAttribute as CFString, &focusedRef
        )
        guard status == .success, let focused = focusedRef as! AXUIElement? else {
            let app = NSWorkspace.shared.frontmostApplication?.localizedName ?? "?"
            // Two very different failures arrive here and must not be confused.
            //
            // `.noValue` is the system answering: nothing has keyboard focus.
            // That is a real "nowhere to type", and the text goes to the
            // clipboard with a message.
            //
            // Anything else — a timeout above all — is the app failing to
            // answer in time. That says nothing about where the cursor is, and
            // treating a busy app as an empty one would divert a perfectly good
            // paste to the clipboard. Silence is `unknown`, and unknown pastes.
            if status == .noValue {
                return FocusReading(
                    focus: discountingWarmUp(.notEditable(role: "nothing focused"), warmingUp: warmingUp),
                    description: "app=\(app) nothing focused\(warmingUp ? " (tree warming up)" : "")"
                )
            }
            return FocusReading(
                focus: .unknown,
                description: "app=\(app) no answer (AXError \(status.rawValue))"
            )
        }
        AXUIElementSetMessagingTimeout(focused, messagingTimeout)

        let role = string(focused, kAXRoleAttribute) ?? ""
        let subrole = string(focused, kAXSubroleAttribute) ?? "-"
        let range = hasAttribute(focused, kAXSelectedTextRangeAttribute)
        let settable = isSettable(focused, kAXValueAttribute)
        let app = NSWorkspace.shared.frontmostApplication?.localizedName ?? "?"
        let described = "app=\(app) role=\(role) subrole=\(subrole) selectedTextRange=\(range) valueSettable=\(settable)"
            + (warmingUp ? " (tree warming up)" : "")

        return FocusReading(
            focus: discountingWarmUp(classify(role: role, valueSettable: settable), warmingUp: warmingUp),
            description: described,
            isPasswordField: isPasswordField(role: role, subrole: subrole)
        )
    }

    /// Native and web password fields both report this subrole.
    public static func isPasswordField(role: String, subrole: String) -> Bool {
        subrole == "AXSecureTextField" || role == "AXSecureTextField"
    }

    // MARK: - AX plumbing

    private static func string(_ element: AXUIElement, _ attribute: String) -> String? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &ref) == .success
        else { return nil }
        return ref as? String
    }

    private static func hasAttribute(_ element: AXUIElement, _ attribute: String) -> Bool {
        var names: CFArray?
        guard AXUIElementCopyAttributeNames(element, &names) == .success,
              let list = names as? [String] else { return false }
        return list.contains(attribute)
    }

    private static func isSettable(_ element: AXUIElement, _ attribute: String) -> Bool {
        var settable = DarwinBoolean(false)
        guard AXUIElementIsAttributeSettable(element, attribute as CFString, &settable) == .success
        else { return false }
        return settable.boolValue
    }
}

/// Refusing to start when there's nowhere to type. Off by default: it throws
/// away the dictation, and keeping the words on the clipboard — which is what
/// happens now when the paste has nowhere to go — is better in every case where
/// the user has already spoken.
public enum FocusGatePreference {
    private static let key = "com.torimi.murmur.requireTextField"

    public static var isEnabled: Bool {
        get { UserDefaults.standard.object(forKey: key) as? Bool ?? false }
        set { UserDefaults.standard.set(newValue, forKey: key) }
    }
}
