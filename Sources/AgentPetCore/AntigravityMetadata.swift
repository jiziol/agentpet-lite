import Foundation

/// Reads only the title of the exact native conversation. No cwd fallback.
public enum AntigravityMetadata {
    /// Identifies whether an exact native transcript path belongs to the
    /// Desktop (`~/.gemini/antigravity`) or CLI (`~/.gemini/antigravity-cli`)
    /// data root. Returns `nil` when the path does not match either root.
    public static func isDesktopTranscript(sessionID: String, transcriptPath: String?,
                                           cliHome: String = NSHomeDirectory() + "/.gemini/antigravity-cli") -> Bool? {
        guard UUID(uuidString: sessionID) != nil, let transcriptPath, !transcriptPath.isEmpty else { return nil }
        let directory = URL(fileURLWithPath: transcriptPath).standardizedFileURL.deletingLastPathComponent().path
        let cliRoot = URL(fileURLWithPath: cliHome, isDirectory: true).standardizedFileURL
        let cliLogs = cliRoot.appendingPathComponent("brain/\(sessionID)/.system_generated/logs").path
        if directory == cliLogs { return false }
        guard cliRoot.lastPathComponent == "antigravity-cli" else { return nil }
        let desktopLogs = cliRoot.deletingLastPathComponent()
            .appendingPathComponent("antigravity/brain/\(sessionID)/.system_generated/logs").path
        return directory == desktopLogs ? true : nil
    }

    public static func title(sessionID: String, transcriptPath: String?, home: String = NSHomeDirectory() + "/.gemini/antigravity-cli") -> String? {
        guard UUID(uuidString: sessionID) != nil else { return nil }
        let transcript = transcriptPath.map { URL(fileURLWithPath: $0).standardizedFileURL }
        var dataRoot = URL(fileURLWithPath: home, isDirectory: true)
        if isDesktopTranscript(sessionID: sessionID, transcriptPath: transcriptPath, cliHome: home) == true {
            dataRoot = dataRoot.deletingLastPathComponent().appendingPathComponent("antigravity")
        }
        let annotation = dataRoot.appendingPathComponent("annotations/\(sessionID).pbtxt").path
        if let file = FileHandle(forReadingAtPath: annotation) {
            defer { try? file.close() }
            if let bytes = try? file.read(upToCount: 16_384), let text = String(data: bytes, encoding: .utf8) {
                for line in text.split(separator: "\n") {
                    let value = line.trimmingCharacters(in: .whitespaces)
                    guard value.hasPrefix("title:") else { continue }
                    let literal = String(value.dropFirst(6)).trimmingCharacters(in: .whitespaces)
                    if let data = ("[" + literal + "]").data(using: .utf8),
                       let array = try? JSONSerialization.jsonObject(with: data) as? [String], let title = array.first,
                       let display = compact(title) { return display }
                }
            }
        }
        guard let transcript, transcript.pathComponents.contains(sessionID),
              let file = FileHandle(forReadingAtPath: transcript.path) else { return nil }
        defer { try? file.close() }
        guard let bytes = try? file.read(upToCount: 65_536) else { return nil }
        for line in bytes.split(separator: 0x0A) {
            guard let root = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any],
                  root["type"] as? String == "USER_INPUT", root["source"] as? String == "USER_EXPLICIT",
                  let content = root["content"] as? String, let title = displayTitle(content) else { continue }
            return title
        }
        return nil
    }

    /// The desktop transcript wraps the user's text before adding its context.
    /// Previously saved fallback titles may have been clipped before the end tag.
    public static func displayTitle(_ text: String) -> String? {
        let request = text.drop(while: { $0.isWhitespace })
        let opening = "<USER_REQUEST>"
        guard request.hasPrefix(opening) else { return compact(text) }
        let body = request.dropFirst(opening.count)
        let end = body.range(of: "</USER_REQUEST>")?.lowerBound ?? body.endIndex
        return compact(String(body[..<end]))
    }

    /// PostToolUse omits tool details. Read the exact snapshot and label it as
    /// recent activity, rather than claiming that an already finished tool runs.
    public static func recentActivity(sessionID: String, transcriptPath: String?) -> String? {
        guard UUID(uuidString: sessionID) != nil, let transcriptPath,
              URL(fileURLWithPath: transcriptPath).pathComponents.contains(sessionID),
              let file = FileHandle(forReadingAtPath: transcriptPath) else { return nil }
        defer { try? file.close() }
        guard let size = try? file.seekToEnd() else { return nil }
        try? file.seek(toOffset: size > 262_144 ? size - 262_144 : 0)
        guard let bytes = try? file.read(upToCount: 262_144) else { return nil }
        for line in bytes.split(separator: 0x0A).reversed() {
            guard let root = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any],
                  root["type"] as? String == "PLANNER_RESPONSE",
                  let calls = root["tool_calls"] as? [[String: Any]], let latest = calls.last,
                  let data = try? JSONSerialization.data(withJSONObject: latest),
                  let call = try? JSONDecoder().decode(AntigravityHookPayload.ToolCall.self, from: data) else { continue }
            let activity = AntigravityHookPayload.activity(call)
            return "最近工具：" + (activity.hasPrefix("正在") ? String(activity.dropFirst(2)) : activity)
        }
        return nil
    }

    private static func compact(_ text: String) -> String? {
        let title = text.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        guard !title.isEmpty else { return nil }
        return String(title.prefix(120))
    }
}
