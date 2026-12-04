import Foundation

@main
struct QuotaSetupTests {
    static func status(trusted: Bool = true, active: Bool = true, aligned: Bool = true, visible: Bool = true,
                       blocked: Bool = false, hasQuota: Bool = true, unavailable: Bool = false) -> QuotaSetupStatus {
        QuotaSetupStatus(trusted: trusted, codexActive: active, aligned: aligned, visible: visible,
                         obstructed: blocked, hasQuota: hasQuota, quotaUnavailable: unavailable)
    }

    static func main() {
        precondition(status(trusted: false) == .permission)
        precondition(status(active: false) == .openCodex)
        precondition(status(aligned: false, visible: true) == .findingComposer,
                     "A visible manual placement does not confirm setup")
        precondition(status(visible: false) == .findingComposer)
        precondition(status(aligned: false, visible: false, blocked: true) == .blocked)
        precondition(status(hasQuota: false) == .reading)
        precondition(status(hasQuota: false, unavailable: true) == .unavailable)
        precondition(status() == .ready)

        let suite = "codex.quota.setup.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let invitation = "--first-run-setup=\(UUID().uuidString)"
        precondition(!QuotaSetupInvitation.consume(arguments: [], defaults: defaults))
        precondition(!QuotaSetupInvitation.consume(arguments: ["--first-run-setup=invalid"], defaults: defaults))
        precondition(QuotaSetupInvitation.consume(arguments: ["overlay", invitation], defaults: defaults))
        precondition(!QuotaSetupInvitation.consume(arguments: ["overlay", invitation], defaults: defaults))
        precondition(QuotaSetupInvitation.consume(arguments: ["overlay", "--first-run-setup=\(UUID().uuidString)"], defaults: defaults),
                     "A clean reinstall can offer setup again")
        print("Quota setup state and one-time launch tests passed")
    }
}
