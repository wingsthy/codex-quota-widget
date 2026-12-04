// NSRunningApplication's bundle identifier is fixed for an application instance.
// The caller must supply a freshly read frontmost application on every evaluation
// and compare application instances using isEqual, never PID or object address.
struct ForegroundIdentityCache<Application> {
    struct Result {
        let isTarget: Bool
        let reused: Bool
    }
    let targetBundleID: String
    private var previous: (app: Application, isTarget: Bool)?
    private(set) var bundleReads = 0
    private(set) var reuses = 0
    private(set) var unavailable = 0

    init(targetBundleID: String) { self.targetBundleID = targetBundleID }

    mutating func evaluate(_ app: Application?, sameInstance: (Application, Application) -> Bool,
                           bundleID: (Application) -> String?) -> Result {
        guard let app else {
            previous = nil
            unavailable += 1
            return Result(isTarget: false, reused: false)
        }
        if let previous, sameInstance(previous.app, app) {
            reuses += 1
            return Result(isTarget: previous.isTarget, reused: true)
        }
        bundleReads += 1
        guard let identifier = bundleID(app) else {
            // A transient unavailable read must not permanently classify an app.
            previous = nil
            unavailable += 1
            return Result(isTarget: false, reused: false)
        }
        let matches = identifier == targetBundleID
        previous = (app, matches)
        return Result(isTarget: matches, reused: false)
    }
}
