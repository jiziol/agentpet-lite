import Foundation
import Darwin

/// Only process ancestry identifies the host of a new native invocation. Do
/// not inspect prompts, environment credentials, titles or model names.
public enum AntigravityHostOrigin {
    public static func isDSH() -> Bool {
        hasAncestor(matching: { isDSHExecutable($0) })
    }

    public static func isDesktop() -> Bool {
        hasAncestor(matching: { isDesktopExecutable($0) })
    }

    private static func hasAncestor(matching predicate: (String) -> Bool) -> Bool {
        var pid = getppid()
        var seen = Set<Int32>()
        for _ in 0..<16 {
            guard pid > 1, seen.insert(pid).inserted,
                  let identity = CodexHookOrigin.identity(pid),
                  let parent = TerminalInfo.procInfo(pid: pid)?.ppid else { return false }
            var path = [UInt8](repeating: 0, count: 4 * Int(MAXPATHLEN))
            let count = path.withUnsafeMutableBytes { proc_pidpath(pid, $0.baseAddress, UInt32($0.count)) }
            if count > 0 {
                let executable = String(decoding: path.prefix(while: { $0 != 0 }), as: UTF8.self)
                if predicate(executable), CodexHookOrigin.identity(pid) == identity { return true }
            }
            guard CodexHookOrigin.identity(pid) == identity else { return false }
            pid = parent
        }
        return false
    }

    static func isDSHExecutable(_ path: String, bundleIdentifier: (URL) -> String? = { Bundle(url: $0)?.bundleIdentifier }) -> Bool {
        guard path.hasPrefix("/"), let range = path.range(of: ".app/Contents/MacOS/", options: .backwards),
              !path[range.upperBound...].isEmpty,
              !path[range.upperBound...].contains("/") else { return false }
        let app = String(path[..<range.lowerBound]) + ".app"
        return bundleIdentifier(URL(fileURLWithPath: app)) == "com.deepseek.dsh"
    }

    static func isDesktopExecutable(_ path: String, bundleIdentifier: (URL) -> String? = { Bundle(url: $0)?.bundleIdentifier }) -> Bool {
        guard path.hasPrefix("/") else { return false }
        for marker in [".app/Contents/MacOS/", ".app/Contents/Resources/bin/"] {
            guard let range = path.range(of: marker, options: .backwards),
                  !path[range.upperBound...].isEmpty,
                  !path[range.upperBound...].contains("/") else { continue }
            let app = String(path[..<range.lowerBound]) + ".app"
            if bundleIdentifier(URL(fileURLWithPath: app)) == "com.google.antigravity" { return true }
        }
        return false
    }
}
