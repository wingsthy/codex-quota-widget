import Foundation

@main
struct BackgroundVisibilityTests {
    static func main() {
        typealias W = BackgroundVisibilityPolicy.Window
        let window = CGRect(x: 100, y: 100, width: 1000, height: 700)
        let region = CGRect(x: 600, y: 730, width: 160, height: 28)
        let screen = CGRect(x: 0, y: 0, width: 1600, height: 1000)
        let target = W(number: 10, pid: 100, bounds: window, layer: 0, alpha: 1)
        let overlay = W(number: 20, pid: 200, bounds: region, layer: 0, alpha: 1)
        let displaced = window.offsetBy(dx: 347, dy: -42)
        let sibling = W(number: 12, pid: 100, bounds: window.offsetBy(dx: -800, dy: -600), layer: 0, alpha: 1)
        let hiddenHost = W(number: 13, pid: 100, bounds: displaced, layer: 0, alpha: 0)
        let popup = W(number: 14, pid: 100, bounds: displaced, layer: 3, alpha: 1)
        let resized = W(number: 15, pid: 100, bounds: window.insetBy(dx: 8, dy: 0), layer: 0, alpha: 1)
        let smaller = W(number: 10, pid: 100, bounds: CGRect(x: 100, y: 100, width: 1000, height: 620), layer: 0, alpha: 1)
        func outside(_ windows: [W]?) -> Bool {
            BackgroundVisibilityPolicy.outsideLiveWindow(pid: 100, number: 10, region: region, windows: windows)
        }
        precondition(outside([smaller]) && !outside([target]))
        precondition(!outside([sibling]) && !outside(nil))
        precondition(!outside([W(number: 10, pid: 101, bounds: smaller.bounds, layer: 0, alpha: 1)]))
        precondition(!outside([W(number: 10, pid: 100, bounds: .zero, layer: 0, alpha: 1)]))
        func resolve(_ list: [W]?, _ ax: CGRect = displaced) -> CGRect? {
            BackgroundVisibilityPolicy.foregroundWindow(pid: 100, ax: ax, windows: list)
        }
        precondition(resolve([overlay, hiddenHost, popup, target]) == window)
        precondition(resolve([target, sibling], window) == window)
        precondition(resolve([sibling]) == sibling.bounds)
        precondition(resolve([target, sibling]) == nil)
        precondition(resolve([resized, target]) == nil)
        precondition(resolve([resized]) == nil)
        precondition(resolve([overlay, hiddenHost, popup]) == nil && resolve(nil) == nil)
        func check(_ windows: [W]?, number: Int? = 10,
                   bounds: CGRect = window, screens: [CGRect] = [screen]) -> BackgroundVisibilityPolicy.Decision {
            BackgroundVisibilityPolicy.evaluate(windows: windows, pid: 100, number: number,
                window: bounds, region: region, overlayNumber: 20, screens: screens)
        }
        precondition(check([overlay, target]) == .visible(number: 10, needsOrdering: false))
        precondition(check([target, overlay]) == .visible(number: 10, needsOrdering: true))
        precondition(check([target], number: nil) == .visible(number: 10, needsOrdering: true))
        let other = W(number: 30, pid: 300, bounds: CGRect(x: 200, y: 200, width: 150, height: 150),
                      layer: 0, alpha: 1)
        precondition(check([other, overlay, target]) == .visible(number: 10, needsOrdering: false),
                     "An active app elsewhere must not hide the exposed quota area")
        let invisibleToolbar = W(number: 31, pid: 100, bounds: window, layer: 0, alpha: 0)
        precondition(check([overlay, invisibleToolbar, target]) == .visible(number: 10, needsOrdering: false),
                     "An invisible host toolbar between panel and host is not an ordering failure")
        precondition(check([overlay, other, invisibleToolbar, target]) == .visible(number: 10, needsOrdering: false),
                     "Unrelated windows between panel and host must not trigger repeated ordering")
        precondition(check([target, invisibleToolbar, overlay]) == .visible(number: 10, needsOrdering: true),
                     "A panel below its host must still be reordered")
        let orderDetail = BackgroundVisibilityPolicy.orderDiagnostic(
            windows: [overlay, other, invisibleToolbar, target], target: 10, overlay: 20, region: region)
        precondition(orderDetail.contains("between_count=2") && orderDetail.contains("between_zero_alpha=1") &&
                     orderDetail.contains("between_intersects=0"))
        let cover = W(number: 30, pid: 300, bounds: region.offsetBy(dx: 130, dy: 0), layer: 0, alpha: 1)
        precondition(check([cover, overlay, target]) == .hidden(.covered),
                     "Any partial overlap of the quota and native ring must hide the overlay")
        precondition(check([overlay, cover, invisibleToolbar, target]) == .hidden(.covered),
                     "Nonadjacent ordering must never exempt a real covering window")
        precondition(check([overlay, target, cover]) == .visible(number: 10, needsOrdering: false))
        precondition(check([overlay]) == .hidden(.windowMissing),
                     "Minimized, hidden, closed and off-Space target windows cannot keep a detached overlay")
        precondition(check(nil) == .hidden(.unavailable))
        precondition(check([target], bounds: window.offsetBy(dx: 10, dy: 0)) == .hidden(.geometryChanged))
        precondition(check([target], screens: []) == .hidden(.offscreen))
        let duplicate = W(number: 11, pid: 100, bounds: window, layer: 0, alpha: 1)
        precondition(check([duplicate, target], number: nil) == .hidden(.ambiguous))
        precondition(check([duplicate], number: 10) == .hidden(.windowMissing),
                     "Another Codex window must never inherit the old lease")
        let invisible = W(number: 30, pid: 300, bounds: region, layer: 0, alpha: 0)
        precondition(check([invisible, overlay, target]) == .visible(number: 10, needsOrdering: false))
        let transparent = W(number: 30, pid: 300, bounds: region, layer: 0, alpha: 0.5)
        precondition(check([transparent, overlay, target]) == .hidden(.covered))
        let watermark = W(number: 40, pid: 400, bounds: screen, layer: 25, alpha: 1)
        precondition(check([watermark, overlay, target]) ==
            .screenOverlays(number: 10, needsOrdering: false),
            "A full-screen positive-layer cover needs an actual exposure check")
        precondition(check([watermark, overlay, other, invisibleToolbar, target]) ==
            .screenOverlays(number: 10, needsOrdering: false),
            "An exposed screen-overlay case must not require adjacency either")
        precondition(check([watermark, cover, overlay, target]) == .hidden(.covered),
            "Screen overlays must never exempt an ordinary covering window")
        let smallFloat = W(number: 40, pid: 400, bounds: region, layer: 25, alpha: 1)
        precondition(check([smallFloat, overlay, target]) == .hidden(.covered))
        let fullScreenApp = W(number: 40, pid: 400, bounds: screen, layer: 0, alpha: 1)
        precondition(check([fullScreenApp, overlay, target]) == .hidden(.covered))
        var probeCalls = 0
        precondition(BackgroundExposureProbe.confirms(target: 10, overlay: 20, region: region,
            primaryTop: 1000, hit: { _, below in
                probeCalls += 1
                return below == 0 ? 20 : 10
            }))
        precondition(probeCalls == 18)
        precondition(!BackgroundExposureProbe.confirms(target: 10, overlay: 20, region: region,
            primaryTop: 1000, hit: { _, _ in 30 }))
        precondition(!BackgroundExposureProbe.confirms(target: 10, overlay: 20, region: region,
            primaryTop: 1000, hit: { _, _ in 0 }))
        var corner = 0
        precondition(!BackgroundExposureProbe.confirms(target: 10, overlay: 20, region: region,
            primaryTop: 1000, hit: { _, _ in
                corner += 1
                return corner == 9 ? 30 : 10
            }), "One mismatching sample must hide the panel")
        var budget = BackgroundVisibilityBudget()
        precondition(budget.accept(milliseconds: 2))
        precondition(!budget.accept(milliseconds: 15))
        precondition(!budget.accept(milliseconds: 1),
                     "A slow window query must disable this background episode instead of repeating")
        print("Background visibility tests passed")
    }
}
