import AppKit

/// Brings the app that owns a session to the front, deep-linking to the
/// specific session when the app supports it. Shared by the desktop widget and
/// the menu-bar popover so a click behaves the same in both.
@MainActor
enum SessionOpener {
    static func open(_ task: AgentTask) {
        switch task.source {
        case .codex:
            // Codex exposes codex://threads/<id>, jumping straight to the thread.
            if let id = task.sessionId, !id.isEmpty,
               let url = URL(string: "codex://threads/\(id)") {
                NSWorkspace.shared.open(url)
            } else {
                foreground("com.openai.codex")
            }
        case .claudeCode:
            // The Claude desktop app has no public per-session deep link; bring
            // it to the front.
            foreground("com.anthropic.claudefordesktop")
        case .grok:
            // Grok Build (the coding app, not the Grok Bot chat app): no
            // per-session deep link, just bring it forward. Not installed → no-op.
            foreground("com.todesktop.230313mzl4w4u92")
        case .antigravity:
            foreground("com.google.antigravity")
        default:
            break
        }
    }

    private static func foreground(_ bundleId: String) {
        let ws = NSWorkspace.shared
        guard let url = ws.urlForApplication(withBundleIdentifier: bundleId) else { return }
        ws.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
    }
}
