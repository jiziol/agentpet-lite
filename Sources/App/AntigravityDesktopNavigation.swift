import AppKit
import ApplicationServices
import AgentPetCore
import os

/// Antigravity publishes the same loopback conversation route on the sidebar
/// link and its main web area. Both are scoped to the running desktop window.
enum AntigravityDesktopNavigation {
    enum Outcome: Sendable { case opened, unavailable, accessibilityRequired, unconfirmed, superseded }

    private static let logger = Logger(subsystem: AgentPetPaths.bundleIdentifier, category: "antigravity-navigation")

    struct Route: Equatable, Sendable {
        let port: Int
        let sessionID: UUID?

        init?(_ url: URL) {
            guard url.scheme == "http" || url.scheme == "https",
                  url.host == "127.0.0.1", let port = url.port,
                  (1...65535).contains(port), url.user == nil, url.password == nil,
                  url.fragment == nil else { return nil }
            self.port = port
            if url.path == "/" || url.path.isEmpty {
                sessionID = nil
            } else {
                let parts = url.path.split(separator: "/", omittingEmptySubsequences: false)
                guard parts.count == 3, parts[0].isEmpty, parts[1] == "c",
                      let id = UUID(uuidString: String(parts[2])) else { return nil }
                sessionID = id
            }
        }

        func represents(_ target: UUID, port: Int) -> Bool {
            sessionID == target && self.port == port
        }
    }

    // AX elements may be read off the main actor. Every UI action is fenced by
    // the main-actor navigation attempt before it is sent to the host.
    private struct Window: @unchecked Sendable {
        let element: AXUIElement
        let webArea: AXUIElement
        let route: Route
        let link: AXUIElement?
    }

    private enum WindowLookup: Sendable {
        case noNativeWindow, noHostPage, noTarget, matched(Window)
    }

    @MainActor
    static func open(sessionID: String, validate: @escaping @MainActor () -> Bool) async -> Outcome {
        let apps = NSRunningApplication.runningApplications(withBundleIdentifier: "com.google.antigravity")
            .filter { !$0.isTerminated }
        guard let target = UUID(uuidString: sessionID), apps.count == 1, let app = apps.first else { return .unavailable }
        guard AXIsProcessTrusted() else { return .accessibilityRequired }
        let pid = app.processIdentifier
        var lookup = WindowLookup.noNativeWindow
        for attempt in 0..<5 {
            guard validate(), !app.isTerminated else { return .superseded }
            if attempt > 0 {
                do { try await Task.sleep(for: .milliseconds(125)) } catch { return .superseded }
                guard validate(), !app.isTerminated else { return .superseded }
            }
            lookup = await Task.detached(priority: .userInitiated) { window(pid: pid, target: target) }.value
            if case .matched = lookup { break }
        }
        guard validate(), !app.isTerminated else { return .superseded }
        guard case .matched(let match) = lookup else {
            switch lookup {
            case .noNativeWindow: logger.notice("Antigravity native window was not published")
            case .noHostPage: logger.notice("Antigravity loopback page was not published in a native window")
            case .noTarget: logger.notice("Requested conversation was absent from Antigravity pages and sidebars")
            case .matched: break
            }
            return .unconfirmed
        }
        let isCurrent = match.route.sessionID == target
        guard isCurrent || match.link != nil else { return .unconfirmed }

        await requestActivation(app, validate: validate)
        guard validate(), !app.isTerminated else { return .superseded }
        _ = AXUIElementPerformAction(match.element, kAXRaiseAction as CFString)
        if !isCurrent {
            guard validate(), let link = match.link,
                  route(match.webArea) == match.route,
                  route(link)?.represents(target, port: match.route.port) == true,
                  AXUIElementPerformAction(link, kAXPressAction as CFString) == .success else {
                if validate() { logger.notice("Antigravity sidebar link could not be pressed") }
                return validate() ? .unconfirmed : .superseded
            }
        }
        var sawForeground = false
        for _ in 0..<12 {
            guard validate(), !app.isTerminated else { return .superseded }
            if NSWorkspace.shared.frontmostApplication?.processIdentifier == pid {
                sawForeground = true
                // Antigravity may replace its web area during navigation. Read
                // the route from the live focused window after switching.
                let confirmed = await Task.detached(priority: .userInitiated) {
                    let instance = application(pid)
                    guard let active = preferredWindow(instance), let page = hostPage(in: active) else { return false }
                    return page.route.represents(target, port: match.route.port)
                }.value
                guard validate(), !app.isTerminated else { return .superseded }
                if confirmed, NSWorkspace.shared.frontmostApplication?.processIdentifier == pid { return .opened }
            }
            do { try await Task.sleep(for: .milliseconds(150)) } catch { return .superseded }
        }
        logger.notice("Antigravity conversation could not be confirmed; foreground=\(sawForeground, privacy: .public)")
        return .unconfirmed
    }

    @MainActor
    private static func requestActivation(_ app: NSRunningApplication, validate: @escaping @MainActor () -> Bool) async {
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier != app.processIdentifier else { return }
        if #available(macOS 14.0, *) {
            _ = app.activate(options: [])
            for _ in 0..<4 {
                guard validate(), !app.isTerminated,
                      NSWorkspace.shared.frontmostApplication?.processIdentifier != app.processIdentifier else { return }
                do { try await Task.sleep(for: .milliseconds(50)) } catch { return }
            }
            guard validate(), !app.isTerminated else { return }
            NSApp.activate()
            for _ in 0..<10 {
                guard validate(), !app.isTerminated,
                      NSWorkspace.shared.frontmostApplication?.processIdentifier != app.processIdentifier else { return }
                if NSApp.isActive {
                    NSApp.yieldActivation(to: app)
                    _ = app.activate(from: .current, options: [])
                    return
                }
                do { try await Task.sleep(for: .milliseconds(50)) } catch { return }
            }
        } else {
            _ = app.activate(options: [.activateIgnoringOtherApps])
        }
    }

    private static func window(pid: pid_t, target: UUID) -> WindowLookup {
        let windows = discoveryWindows(app: application(pid), read: attribute)
        guard !windows.isEmpty else { return .noNativeWindow }

        var sawPage = false
        var sidebarMatch: Window?
        for window in windows {
            guard let (area, current) = hostPage(in: window) else { continue }
            sawPage = true
            if current.sessionID == target {
                return .matched(Window(element: window, webArea: area, route: current, link: nil))
            }
            if sidebarMatch == nil, let link = sidebarLink(in: area, target: target, port: current.port) {
                sidebarMatch = Window(element: window, webArea: area, route: current, link: link)
            }
        }
        if let sidebarMatch { return .matched(sidebarMatch) }
        return sawPage ? .noTarget : .noHostPage
    }

    static func discoveryWindows(app: AXUIElement, read: (AXUIElement, String) -> CFTypeRef?) -> [AXUIElement] {
        // Electron enables native accessibility when assistive software first
        // asks for the application's role. Query it before traversing windows.
        guard read(app, kAXRoleAttribute) as? String == "AXApplication" else { return [] }
        let focused = element(read(app, kAXFocusedWindowAttribute))
        let main = element(read(app, kAXMainWindowAttribute))
        let listed = read(app, kAXWindowsAttribute) as? [AXUIElement] ?? []
        var windows: [AXUIElement] = []
        for candidate in [focused, main].compactMap({ $0 }) + Array(listed.prefix(3)) {
            if windows.contains(where: { CFEqual($0, candidate) }) { continue }
            windows.append(candidate)
            if windows.count == 3 { break }
        }
        return windows
    }

    private static func sidebarLink(in area: AXUIElement, target: UUID, port: Int) -> AXUIElement? {
        // Restrict link presses to the host page's designated sidebar.
        let sidebars = matchingNodes(in: area, limit: 2) { node in
            isSidebarContainer(
                description: attribute(node, kAXDescriptionAttribute) as? String,
                title: attribute(node, kAXTitleAttribute) as? String,
                subrole: attribute(node, kAXSubroleAttribute) as? String,
                domClasses: attribute(node, "AXDOMClassList") as? [String] ?? []
            )
        }
        guard sidebars.count == 1, let sidebar = sidebars.first else { return nil }
        let links = matchingNodes(in: sidebar, limit: 2) { node in
            guard attribute(node, kAXRoleAttribute) as? String == "AXLink", let link = route(node) else { return false }
            return link.represents(target, port: port)
        }
        return links.count == 1 ? links.first : nil
    }

    static func isSidebarContainer(description: String?, title: String?, subrole: String?, domClasses: [String]) -> Bool {
        let labels: Set<String> = ["Sidebar", "边栏", "侧边栏", "邊欄"]
        if let description, labels.contains(description) { return true }
        if let title, labels.contains(title) { return true }
        return subrole == "AXLandmarkNavigation" && domClasses.contains("bg-sidebar")
    }

    private static func hostPage(in window: AXUIElement) -> (area: AXUIElement, route: Route)? {
        let areas = matchingNodes(in: window, limit: 1) {
            attribute($0, kAXRoleAttribute) as? String == "AXWebArea" && route($0) != nil
        }
        guard let area = areas.first, let current = route(area) else { return nil }
        return (area, current)
    }

    private static func preferredWindow(_ app: AXUIElement) -> AXUIElement? {
        if let focused = element(attribute(app, kAXFocusedWindowAttribute)) { return focused }
        let windows = attribute(app, kAXWindowsAttribute) as? [AXUIElement] ?? []
        if windows.count == 1 { return windows.first }
        return nil
    }

    private static func matchingNodes(in root: AXUIElement, limit: Int, where matches: (AXUIElement) -> Bool) -> [AXUIElement] {
        var queue = [root]
        var result: [AXUIElement] = []
        var index = 0
        let deadline = DispatchTime.now() + .milliseconds(400)
        while index < queue.count && index < 800 && result.count < limit && DispatchTime.now() < deadline {
            let node = queue[index]
            index += 1
            if matches(node) { result.append(node) }
            else if let children = attribute(node, kAXChildrenAttribute) as? [AXUIElement] {
                queue.append(contentsOf: children.prefix(800 - queue.count))
            }
        }
        return result
    }

    private static func route(_ node: AXUIElement) -> Route? {
        let value = attribute(node, kAXURLAttribute)
        if let url = value as? URL { return Route(url) }
        if let string = value as? String, let url = URL(string: string) { return Route(url) }
        return nil
    }

    private static func application(_ pid: pid_t) -> AXUIElement {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.15)
        return app
    }

    private static func element(_ raw: CFTypeRef?) -> AXUIElement? {
        guard let raw, CFGetTypeID(raw) == AXUIElementGetTypeID() else { return nil }
        return (raw as! AXUIElement)
    }

    private static func attribute(_ node: AXUIElement, _ name: String) -> CFTypeRef? {
        var value: CFTypeRef?
        return AXUIElementCopyAttributeValue(node, name as CFString, &value) == .success ? value : nil
    }
}
