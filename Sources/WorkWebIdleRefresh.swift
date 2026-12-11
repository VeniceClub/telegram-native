import Foundation

enum WorkWebIdleRefresh {
    static let interval = Duration.seconds(60)
    static let blockedRetry = Duration.seconds(5)

    static func canReload(_ url: URL) -> Bool {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let host = components.host?.lowercased() else { return false }
        let hostLabel = host.split(separator: ".").first.map(String.init)
        if ["accounts", "account", "login", "auth", "sso", "meet"].contains(hostLabel) { return false }
        let protectedSegments: Set<String> = ["signin", "sign-in", "login", "log-in", "logon", "oauth", "oauth2",
                                              "authorize", "sso", "saml", "meet", "meeting", "meetup-join", "join", "start"]
        let route = components.path + "/" + (components.fragment ?? "")
        let segments = route.lowercased().split { "/?#".contains($0) }.map(String.init)
        if segments.contains(where: protectedSegments.contains) { return false }
        let protectedQueries: Set<String> = ["code", "samlresponse", "relaystate", "id_token", "access_token",
                                              "meetingid", "meeting_id", "webinarid"]
        return !(components.queryItems ?? []).contains { protectedQueries.contains($0.name.lowercased()) }
    }

    static let recordInteraction = #"""
    globalThis.lastWorkWebInteraction = performance.now();
    const noteInteraction = event => {
        if (event.isTrusted) globalThis.lastWorkWebInteraction = performance.now();
    };
    for (const name of ['pointerdown', 'keydown', 'wheel', 'scroll', 'touchstart', 'input']) {
        addEventListener(name, noteInteraction, {capture: true, passive: true});
    }
    """#

    static let canReloadDocument = #"""
    if (document.readyState !== 'complete'
        || typeof globalThis.lastWorkWebInteraction !== 'number'
        || performance.now() - globalThis.lastWorkWebInteraction < 60_000) return false;
    if (document.activeElement?.tagName === 'IFRAME') return false;
    const editors = 'textarea, input:not([type]), input:is([type="text"],[type="password"],[type="email"],[type="tel"]), [contenteditable="true"], [contenteditable="plaintext-only"]';
    for (const editor of document.querySelectorAll(editors)) {
        if (editor.getClientRects().length && (editor.value ?? editor.textContent ?? '').trim()) return false;
    }
    return !Array.from(document.querySelectorAll('video,audio')).some(media => media.srcObject !== null || !media.paused);
    """#
}
