import Foundation

@main
struct ForegroundIdentityTests {
    struct App {
        let instance: Int
        let pid: Int
        let bundle: String?
    }
    static func main() {
        var cache = ForegroundIdentityCache<App>(targetBundleID: "codex")
        var reads = 0
        func evaluate(_ app: App?) -> ForegroundIdentityCache<App>.Result {
            cache.evaluate(app, sameInstance: { $0.instance == $1.instance }, bundleID: {
                reads += 1
                return $0.bundle
            })
        }
        let codex = App(instance: 1, pid: 100, bundle: "codex")
        precondition(evaluate(codex).isTarget && reads == 1)
        let again = evaluate(codex)
        precondition(again.isTarget && again.reused && reads == 1)
        // Same PID does not imply the same process instance after termination.
        let reusedPID = App(instance: 2, pid: 100, bundle: "another-app")
        precondition(!evaluate(reusedPID).isTarget && reads == 2)
        precondition(evaluate(reusedPID).reused && reads == 2)
        // Returning to Codex revalidates, rather than caching the foreground PID.
        precondition(evaluate(codex).isTarget && reads == 3)
        precondition(!evaluate(nil).isTarget)
        precondition(evaluate(codex).isTarget && reads == 4)
        let unavailable = App(instance: 3, pid: 101, bundle: nil)
        precondition(!evaluate(unavailable).isTarget && reads == 5)
        let resolved = App(instance: 3, pid: 101, bundle: "codex")
        precondition(evaluate(resolved).isTarget && reads == 6,
                     "A missing bundle ID is not a negative identity cache entry")
        // PID changes are allowed by NSRunningApplication; PID itself is never cached.
        let resumed = App(instance: 3, pid: 102, bundle: "codex")
        precondition(evaluate(resumed).isTarget && reads == 6)
        precondition(cache.bundleReads == 6 && cache.reuses == 3 && cache.unavailable == 2)
        print("Foreground identity tests passed")
    }
}
