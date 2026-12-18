import Foundation
import RctlClient

/// Pure view state for the Sessions list screen.
struct RelayAdminSessionsViewState: Equatable, Sendable {
    struct Row: Equatable, Sendable {
        let id: String
        let clientLabel: String
        let detail: String
        let isRecentlySignedIn: Bool
        let isRevoking: Bool

        var canSignOut: Bool { !isRecentlySignedIn && !isRevoking }
    }

    static let recentSignInExplanation =
        "Sessions signed in during the last ten minutes can only be signed out from a browser, or after that window passes."

    let subtitle: String
    let rows: [Row]
    let showsSignOutAll: Bool
    let canSignOutAll: Bool
    let isSigningOutAll: Bool
    let revocableCount: Int
    let recentCount: Int
    let footnote: String?

    init(
        sessions: [RelayAdminBrowserSession],
        pendingMutations: Set<String>,
        now: Date,
        locale: Locale = .current,
        timeZone: TimeZone = .current
    ) {
        subtitle = "\(sessions.count) active"
        let mapped = sessions.map { session -> Row in
            let recent = Self.isRecentlySignedIn(session, now: now)
            let client = RelayAdminFormat.describeClient(
                userAgent: session.userAgent,
                hints: session.clientHints,
                touchPoints: session.touchPoints
            )
            let ip = session.ip.isEmpty ? "unknown IP" : session.ip
            let seen = RelayAdminFormat.relative(session.lastSeenAt, now: now, locale: locale, timeZone: timeZone)
            return Row(
                id: session.id,
                clientLabel: client,
                detail: "\(ip) · seen \(seen)",
                isRecentlySignedIn: recent,
                isRevoking: pendingMutations.contains("revoke:\(session.id)")
            )
        }
        rows = mapped
        recentCount = mapped.filter(\.isRecentlySignedIn).count
        revocableCount = mapped.count - recentCount
        showsSignOutAll = !mapped.isEmpty
        isSigningOutAll = pendingMutations.contains("revoke-all")
        canSignOutAll = revocableCount > 0 && !isSigningOutAll
        footnote = recentCount > 0 ? Self.recentSignInExplanation : nil
    }

    static func isRecentlySignedIn(_ session: RelayAdminBrowserSession, now: Date) -> Bool {
        now.timeIntervalSince1970 - Double(session.createdAt) < RelayAdminSessionsStore.recentSignInWindow
    }

    // The relay stops new requests from a revoked session but does not close
    // the terminal or live-control sockets it already opened, so the copy
    // never promises a disconnect.
    static let openConnectionsNote = "Pages and connections it already opened may keep working until they close."

    static func signOutConfirmation(for clientLabel: String) -> AdminConfirmation {
        AdminConfirmation(
            title: "Sign out session?",
            message: "Signs “\(clientLabel)” out of the browser admin. \(openConnectionsNote)",
            actionTitle: "Sign out session",
            glyph: .logOut,
            isDestructive: true
        )
    }

    static func signOutAllConfirmation(recentCount: Int) -> AdminConfirmation {
        var message: String
        if recentCount > 0 {
            message = "Browser sessions signed in more than ten minutes ago will be signed out. \(RelayAdminFormat.plural(recentCount, "recent sign-in")) will be kept."
        } else {
            message = "All browser sessions will be signed out. Sessions signed in during the last ten minutes are kept."
        }
        message += " Pages and connections they already opened may keep working until they close."
        return AdminConfirmation(
            title: "Sign out all browser sessions?",
            message: message,
            actionTitle: "Sign out all",
            glyph: .logOut,
            isDestructive: true
        )
    }

    static func signOutAllToast(revokedCount: Int) -> AdminToast {
        if revokedCount == 0 {
            return AdminToast(
                title: "No sessions signed out",
                message: "Recent sign-ins can only be signed out from a browser.",
                tone: .info
            )
        }
        return AdminToast(
            title: "Signed out \(RelayAdminFormat.plural(revokedCount, "browser session"))",
            tone: .success
        )
    }

    static let sessionRevokedToast = AdminToast(title: "Session revoked", tone: .success)
}

/// Pure view state for a single browser session detail screen.
struct RelayAdminSessionDetailViewState: Equatable, Sendable {
    struct Fact: Equatable, Sendable {
        let id: String
        let label: String
        let value: String
        let isMonospaced: Bool
        let isCopyable: Bool
    }

    struct ActivityRow: Equatable, Sendable {
        let id: Int64
        let title: String
        let detail: String?
        let relativeTime: String
        let glyph: RCIconGlyph
        let tone: RelayAdminTone
    }

    static let recentActivityLimit = 8
    static let recentSignInNote =
        "This session signed in during the last ten minutes. It can only be signed out from a browser, or after that window passes."

    let id: String
    let clientLabel: String
    let ipSubtitle: String
    let isRecentlySignedIn: Bool
    let isRevoking: Bool
    let canSignOut: Bool
    let recentSignInNote: String?
    let facts: [Fact]
    let userAgent: String
    let hasUserAgent: Bool
    let recentActivity: [ActivityRow]
    let isActivityLoading: Bool

    init(
        session: RelayAdminBrowserSession,
        auditEntries: [RelayAdminAuditEntry],
        activityHasLoaded: Bool,
        activityFailed: Bool,
        pendingMutations: Set<String>,
        now: Date,
        locale: Locale = .current,
        timeZone: TimeZone = .current
    ) {
        id = session.id
        clientLabel = RelayAdminFormat.describeClient(
            userAgent: session.userAgent,
            hints: session.clientHints,
            touchPoints: session.touchPoints
        )
        ipSubtitle = session.ip.isEmpty ? "unknown IP" : session.ip
        let recent = RelayAdminSessionsViewState.isRecentlySignedIn(session, now: now)
        isRecentlySignedIn = recent
        isRevoking = pendingMutations.contains("revoke:\(session.id)")
        canSignOut = !recent && !isRevoking
        recentSignInNote = recent ? Self.recentSignInNote : nil

        facts = [
            Fact(
                id: "ip",
                label: "IP address",
                value: session.ip.isEmpty ? "unknown" : session.ip,
                isMonospaced: !session.ip.isEmpty,
                isCopyable: !session.ip.isEmpty
            ),
            Fact(
                id: "signed-in",
                label: "Signed in",
                value: RelayAdminFormat.absolute(session.createdAt, locale: locale, timeZone: timeZone),
                isMonospaced: false,
                isCopyable: false
            ),
            Fact(
                id: "last-seen",
                label: "Last seen",
                value: RelayAdminFormat.relative(session.lastSeenAt, now: now, locale: locale, timeZone: timeZone),
                isMonospaced: false,
                isCopyable: false
            ),
            Fact(
                id: "auto-sign-out",
                label: "Auto sign-out",
                value: RelayAdminFormat.countdown(session.expiresAt, now: now),
                isMonospaced: false,
                isCopyable: false
            ),
        ]

        hasUserAgent = !session.userAgent.isEmpty
        userAgent = session.userAgent.isEmpty ? "unknown" : session.userAgent

        let matching = auditEntries
            .filter { RelayAdminActivityFormat.concernsSession($0, sessionID: session.id) }
            .prefix(Self.recentActivityLimit)

        recentActivity = matching.map { entry in
            let summary = RelayAdminActivityPresentation.summary(for: entry)
            return ActivityRow(
                id: entry.id,
                title: RelayAdminActivityFormat.label(for: entry.event),
                detail: summary.isEmpty ? nil : summary,
                relativeTime: RelayAdminFormat.relative(entry.timestamp, now: now, locale: locale, timeZone: timeZone),
                glyph: RelayAdminActivityPresentation.glyph(for: entry.event),
                tone: RelayAdminActivityFormat.tone(for: entry.event)
            )
        }
        isActivityLoading = !activityHasLoaded && !activityFailed
    }
}
