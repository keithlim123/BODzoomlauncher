import AppKit
import ApplicationServices

typealias AX = AXUIElement

func attribute<T>(_ element: AX, _ name: String, as: T.Type = T.self) -> T? {
    var result: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, name as CFString, &result) == .success else { return nil }
    return result as? T
}

func normalized(_ text: String) -> String {
    text.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "….:"))).lowercased()
}

func labels(_ element: AX) -> Set<String> {
    Set(["AXTitle", "AXDescription", "AXHelp", "AXIdentifier", "AXValue"].compactMap {
        attribute(element, $0, as: String.self).map(normalized)
    })
}

func descendants(_ root: AX, extended: Bool = false) -> [AX] {
    var queue = [root]
    var seen = Set<AX>()
    var index = 0
    while index < queue.count && queue.count < 4500 {
        let item = queue[index]
        index += 1
        if seen.insert(item).inserted {
            let relations = extended ? ["AXChildren", "AXContents", "AXTabs", "AXRows", "AXVisibleChildren", "AXChildrenInNavigationOrder"] : ["AXChildren"]
            var related = Set<AX>()
            for relation in relations {
                related.formUnion(attribute(item, relation, as: [AX].self) ?? [])
            }
            queue.append(contentsOf: related.subtracting(seen))
        }
    }
    return queue.count < 4500 ? Array(seen) : []
}

let arguments = CommandLine.arguments.dropFirst().filter { !$0.hasPrefix("-psn_") }
let mode = arguments.first
let resultPath = arguments.dropFirst().first

func report(_ message: String, failure: Bool = false) {
    if let path = resultPath {
        do {
            try ((failure ? "error\n" : "ok\n") + message).write(
                toFile: path, atomically: true, encoding: .utf8)
        } catch {
            exit(2)
        }
    } else {
        print(message)
    }
}

func fail(_ reason: String) -> Never {
    report(reason, failure: true)
    exit(1)
}

func press(_ element: AX) -> Bool {
    AXUIElementPerformAction(element, kAXPressAction as CFString) == .success
}

func windowList(_ app: AX) -> [AX]? { attribute(app, "AXWindows") }

let settingsNames: Set<String> = ["settings", "zoom settings", "preferences"]
let homeNames: Set<String> = ["zoom workplace", "zoom", "zoom workplace home", "zoom.us"]
let joinNames: Set<String> = ["join", "join a meeting", "join meeting"]
let homeActions: Set<String> = ["new meeting", "schedule", "schedule a meeting", "share screen"]
let meetingSignals: Set<String> = [
    "leave meeting", "end meeting", "waiting room", "join audio", "stop video",
    "meeting passcode", "leave computer audio", "switch to computer audio"
]

func isHomeTitle(_ names: Set<String>) -> Bool {
    names.contains { homeNames.contains($0) || $0.hasPrefix("zoom workplace - ") }
}

func settingsWindow(_ app: AX) -> AX? {
    let matches = windowList(app)?.filter { !labels($0).isDisjoint(with: settingsNames) } ?? []
    return matches.count == 1 ? matches.first : nil
}

func nodeMatches(_ node: AX, _ vocabulary: Set<String>) -> Bool {
    labels(node).contains { label in
        vocabulary.contains { word in label == word || label.hasPrefix(word + " (") || label.hasPrefix(word + ",") }
    }
}

func homeState(_ app: AX) -> (idle: Bool, detail: String) {
    guard let windows = windowList(app), !windows.isEmpty else {
        return (false, "Zoom exposes no Accessibility windows.")
    }
    var homes = 0
    var detail: [String] = []
    var uncertain = false
    for window in windows {
        let title = attribute(window, "AXTitle", as: String.self).map(normalized) ?? ""
        let subrole = attribute(window, "AXSubrole", as: String.self) ?? "unknown"
        let nodes = descendants(window)
        let hasJoin = nodes.contains { nodeMatches($0, joinNames) }
        let hasHomeAction = nodes.contains { nodeMatches($0, homeActions) }
        let isHome = isHomeTitle(labels(window)) && hasJoin && hasHomeAction
        let isModal = (attribute(window, "AXModal", as: NSNumber.self)?.boolValue ?? false) ||
            !(attribute(window, "AXSheets", as: [AX].self) ?? []).isEmpty ||
            subrole == "AXDialog" || subrole == "AXSystemDialog"
        let blocked = isModal || nodes.contains { node in
            let role = attribute(node, "AXRole", as: String.self)
            return role == "AXSheet" || role == "AXDialog" || nodeMatches(node, meetingSignals)
        }
        let subordinatePanel = title.isEmpty && ["AXFloatingWindow", "AXUnknown"].contains(subrole) &&
            nodes.count == 1 && !isModal
        if isHome { homes += 1 }
        if blocked || (!isHome && !subordinatePanel) { uncertain = true }
        let titleKind = title.isEmpty ? "untitled" : isHomeTitle([title]) ? "Zoom Home title" :
            settingsNames.contains(title) ? "Settings title" : "other title"
        detail.append("\(subrole) \(titleKind), \(nodes.count) elements, Join=\(hasJoin), Home action=\(hasHomeAction), meeting/dialog indicators=\(blocked)")
    }
    return (homes == 1 && !uncertain, detail.joined(separator: " | "))
}

func idle(_ app: AX) -> Bool { homeState(app).idle }

func awaitValue<T>(_ duration: TimeInterval, _ sample: () -> T?) -> T? {
    let deadline = ProcessInfo.processInfo.systemUptime + duration
    repeat {
        if let answer = sample() { return answer }
        Thread.sleep(forTimeInterval: 0.25)
    } while ProcessInfo.processInfo.systemUptime < deadline
    return nil
}

struct Setting {
    let name: String
    let aliases: Set<String>
    let enabled: Bool
}

let required = [
    Setting(name: "camera off", aliases: ["keep my camera off", "stop my video when joining", "turn off my video", "turn off my video when joining meetings"], enabled: true),
    Setting(name: "microphone muted", aliases: ["keep my microphone muted", "mute my microphone", "mute my microphone when joining a meeting"], enabled: true),
    Setting(name: "video preview off", aliases: ["show video preview first", "show video preview", "always show video preview dialog when joining a video meeting", "always show video preview dialog when joining"], enabled: false),
    Setting(name: "automatic computer audio", aliases: ["automatically connect to computer audio", "automatically join audio by computer when joining a meeting", "auto connect audio", "automatically connect audio", "automatically join computer audio", "automatically connect to audio using computer audio"], enabled: true)
]

let toggleRoles: Set<String> = ["AXCheckBox", "AXSwitch", "AXToggle", "AXButton"]
let categoryRoles: Set<String> = ["AXButton", "AXRadioButton", "AXTab", "AXRow", "AXCell", "AXLink"]

func role(_ element: AX) -> String {
    attribute(element, "AXRole", as: String.self) ?? ""
}

func controlLabels(_ element: AX) -> Set<String> {
    var names = labels(element)
    if let linked = attribute(element, "AXTitleUIElement", as: AX.self) {
        names.formUnion(labels(linked))
    }
    if let parent = attribute(element, "AXParent", as: AX.self),
       let siblings = attribute(parent, "AXChildren", as: [AX].self),
       siblings.filter({ toggleRoles.contains(role($0)) }).count == 1 {
        names.formUnion(siblings.filter { role($0) == "AXStaticText" }.flatMap(labels))
    }
    return names
}

func settingLabel(_ name: String, matches setting: Setting) -> Bool {
    setting.aliases.contains { alias in
        name == alias || [" (checked)", " (unchecked)", ", on", ", off", ", checked", ", unchecked"].contains {
            name == alias + $0
        }
    }
}

func settingValue(_ node: AX) -> Bool? {
    if let number = attribute(node, "AXValue", as: NSNumber.self), [0, 1].contains(number.doubleValue) {
        return number.boolValue
    }
    if let value = attribute(node, "AXValue", as: String.self) {
        switch normalized(value) {
        case "1", "on", "checked": return true
        case "0", "off", "unchecked": return false
        default: break
        }
    }
    return nil
}

func categoryControl(_ window: AX, named names: Set<String>) -> AX? {
    let matches = descendants(window, extended: true).filter { item in
        guard categoryRoles.contains(role(item)) else { return false }
        let children = attribute(item, "AXChildren", as: [AX].self) ?? []
        let terms = labels(item).union(children.flatMap(labels))
        return terms.contains { term in
            names.contains { term == $0 || term == $0 + " tab" || term == $0 + " settings" || term == $0 + ", tab" }
        }
    }
    // A tab and its containing accessibility row can both expose the same label.
    let innermost = matches.filter { item in
        let children = attribute(item, "AXChildren", as: [AX].self) ?? []
        return !children.contains { matches.contains($0) }
    }
    return innermost.count == 1 ? innermost.first : nil
}

func selectCategory(_ control: AX) -> Bool {
    if attribute(control, "AXSelected", as: NSNumber.self)?.boolValue == true { return true }
    if press(control) { return true }

    let row: AX
    if role(control) == "AXRow" {
        row = control
    } else if role(control) == "AXCell",
              let parent = attribute(control, "AXParent", as: AX.self), role(parent) == "AXRow" {
        row = parent
    } else {
        return false
    }

    if attribute(row, "AXSelected", as: NSNumber.self)?.boolValue == true { return true }
    if AXUIElementSetAttributeValue(row, "AXSelected" as CFString, kCFBooleanTrue) == .success {
        return true
    }
    guard let table = attribute(row, "AXParent", as: AX.self), role(table) == "AXTable" else {
        return false
    }
    return AXUIElementSetAttributeValue(table, "AXSelectedRows" as CFString, [row] as CFArray) == .success
}

func openSettings(_ app: AX) -> AX? {
    guard let menuBar = attribute(app, "AXMenuBar", as: AX.self),
          let menus = attribute(menuBar, "AXChildren", as: [AX].self),
          let zoomMenu = menus.first(where: { !labels($0).isDisjoint(with: homeNames) }) else { return nil }
    let items = descendants(zoomMenu).filter {
        attribute($0, "AXRole", as: String.self) == "AXMenuItem" && !labels($0).isDisjoint(with: settingsNames)
    }
    guard items.count == 1, let item = items.first, press(item) else { return nil }
    return awaitValue(6) { settingsWindow(app) }
}

func verify(_ app: AX) {
    let state = homeState(app)
    guard state.idle else { fail("Zoom Home could not be confirmed. " + state.detail) }
    guard let window = openSettings(app) else { fail("Could not open Zoom Settings through its Accessibility menu.") }
    let categories: [(String, Set<String>)] = [
        ("Meetings & webinars", ["meetings & webinars", "meetings and webinars", "meetings"]),
        ("Audio", ["audio"]),
        ("Video", ["video", "video & effects", "video & image", "video & images", "video and effects"])
    ]
    var verified: [String: Set<Bool>] = [:]
    var exposed: [String: Set<String>] = [:]
    var visited: [String] = []
    func readSettings() {
        for node in descendants(window, extended: true) where toggleRoles.contains(role(node)) {
            let names = controlLabels(node)
            for setting in required where names.contains(where: { settingLabel($0, matches: setting) }) {
                let value = settingValue(node)
                exposed[setting.name, default: []].insert(role(node) + "=" + (value.map { $0 ? "on" : "off" } ?? "unreadable"))
                if let value = value {
                    verified[setting.name, default: []].insert(value)
                }
            }
        }
    }
    _ = awaitValue(4) {
        categories.contains { categoryControl(window, named: $0.1) != nil } ? true : nil
    }
    readSettings()
    for (name, aliases) in categories {
        if let control = categoryControl(window, named: aliases), selectCategory(control) {
            visited.append(name)
            Thread.sleep(forTimeInterval: 0.8)
            readSettings()
        }
    }
    let closeButton = attribute(window, "AXCloseButton", as: AX.self)
    _ = closeButton.map(press)
    let unverified = required.filter { verified[$0.name] != Set([$0.enabled]) }
    guard unverified.isEmpty else {
        let details = unverified.map { setting in
            let controls = exposed[setting.name]?.sorted().joined(separator: ", ") ?? "control not exposed"
            return setting.name + " (" + controls + ")"
        }
        fail("Could not verify " + details.joined(separator: "; ") +
             ". Settings sections reached: " + (visited.isEmpty ? "none" : visited.joined(separator: ", ")) + ".")
    }
    guard awaitValue(4, { idle(app) ? true : nil }) != nil else {
        fail("Zoom did not return to an identifiable idle Home window.")
    }
    report("Verified camera off, microphone muted, no video preview, and automatic computer audio.")
}

func inspectSettings(_ app: AX) {
    let wasOpen = settingsWindow(app) != nil
    guard let window = settingsWindow(app) ?? (idle(app) ? openSettings(app) : nil) else {
        fail("Open Zoom Settings from an idle Home window before running diagnostics.")
    }
    Thread.sleep(forTimeInterval: 1.5)
    defer {
        if !wasOpen, let close = attribute(window, "AXCloseButton", as: AX.self) { _ = press(close) }
    }
    let terms = ["audio", "video", "camera", "mute", "meeting", "webinar", "preview", "settings",
                 "sidebar", "accessibility", "general", "keyboard", "tab"]
    let primary = descendants(window)
    let extended = descendants(window, extended: true)
    let groups = Dictionary(grouping: extended, by: role)
    let counts = groups.keys.sorted().map { "\($0): \(groups[$0, default: []].count)" }
    var details = Set<String>()
    for node in extended {
        let title = ["AXTitle", "AXDescription", "AXHelp", "AXIdentifier"].compactMap {
            attribute(node, $0, as: String.self).map(normalized)
        }.filter { label in
            label.count <= 120 && !label.contains("@") &&
                terms.contains(where: { label.contains($0) })
        }
        if !title.isEmpty {
            let value = settingValue(node).map { $0 ? "on" : "off" } ?? "no Boolean value"
            var actions: CFArray?
            _ = AXUIElementCopyActionNames(node, &actions)
            details.insert("\(role(node)) [\(Set(title).sorted().joined(separator: " | "))], \(value), actions: \((actions as? [String] ?? []).joined(separator: ", "))")
        }
    }
    report((["Zoom Settings: \(primary.count) AXChildren nodes, \(extended.count) with alternate AX relations.", counts.joined(separator: "; ")] +
            Array(details.sorted().prefix(70))).joined(separator: "\n"))
}

func observe(_ app: AX) {
    guard let windows = windowList(app), !windows.isEmpty else { report("unknown"); return }
    for window in windows {
        let text = Set(descendants(window).flatMap(labels))
        let has: (String) -> Bool = { fragment in text.contains { $0.contains(fragment) } }
        if has("waiting room") || has("host will let you in") || has("host will admit") {
            report("waiting-room"); return
        }
        if has("waiting for the host") || has("wait for the host to start") || has("meeting has not started") {
            report("host-not-started"); return
        }
        if has("meeting passcode") || has("enter passcode") { report("passcode-required"); return }
        if has("sign in to join") || has("only authorized attendees") || has("authentication required") {
            report("authentication-required"); return
        }
        if has("unable to connect") || has("check your network connection") { report("connection-error"); return }
        if has("join audio") && has("computer audio") { report("audio-confirmation"); return }

        // Require all controls in the same window and inspect the action each offers.
        let controls = Set(descendants(window).filter {
            attribute($0, "AXRole", as: String.self) == "AXButton"
        }.flatMap(labels))
        func button(_ name: String) -> Bool {
            controls.contains { $0 == name || $0.hasPrefix(name + " (") || $0.hasPrefix(name + ",") }
        }
        let leave = button("leave") || button("leave meeting") || button("end") || button("end meeting")
        let audio = button("unmute") || button("mute")
        let video = button("start video") || button("stop video")
        if leave && audio && video {
            report(button("unmute") && !button("mute") && button("start video") && !button("stop video")
                ? "in-meeting-private" : "in-meeting-privacy-unverified")
            return
        }
    }
    report("unknown")
}

if mode == nil || mode == "request-permissions" {
    let prompt = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true]
    if AXIsProcessTrustedWithOptions(prompt as CFDictionary) {
        report("Auto Zoom Privacy Verifier has Accessibility access.")
    } else {
        report("Enable Auto Zoom Privacy Verifier in the macOS Accessibility settings, then rerun the check.")
    }
    exit(0)
}

guard AXIsProcessTrusted() else { fail("Accessibility access has not been granted to the Auto Zoom verifier.") }
if mode == "permissions" {
    report("Auto Zoom Privacy Verifier has Accessibility access.")
    exit(0)
}
guard let running = NSRunningApplication.runningApplications(withBundleIdentifier: "us.zoom.xos").first
else { fail("Zoom Workplace is not running in this graphical session.") }
let app = AXUIElementCreateApplication(running.processIdentifier)
AXUIElementSetMessagingTimeout(app, 1.5)
switch mode {
case "preflight": verify(app)
case "idle":
    guard idle(app) else { fail("Zoom is busy or its idle Home window could not be verified.") }
    report("Zoom is idle.")
case "observe": observe(app)
case "inspect-home": report(homeState(app).detail)
case "inspect-settings": inspectSettings(app)
default: fail("Expected preflight, idle, or observe.")
}
