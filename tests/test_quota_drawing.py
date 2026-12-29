"""Render the production view offscreen; no Codex UI or AX calls are used."""
import pathlib
import platform
import shutil
import subprocess
import sys
import tempfile
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[1]

# QuotaView's controller actions are irrelevant to rasterization. Compile its
# actual source with this inert controller so tests never launch the overlay.
HARNESS = r'''
final class QuotaController: NSObject {
    var isAutomaticallyAligned: Bool { true }
    var automaticPlacementEnabled = true
    func toggleQuotaOverview(relativeTo anchor: NSView) {}
    @objc func refreshNow() {}
    @objc func openAppearanceEditor() {}
    @objc func openPreferences() {}
    @objc func openAccessibilitySettings() {}
    @objc func showSetup() {}
    @objc func quit() {}
    func recordDraw(startedAt: TimeInterval, cpuStart: UInt64) {}
}
@main struct DrawingTests {
    static func main() {
        _ = NSApplication.shared
        let view = QuotaView(frame: NSRect(x: 0, y: 0, width: 144, height: 28))
        let controls = QuotaController()
        let openSettings = #selector(QuotaController.openAccessibilitySettings)
        for (language, titles): (QuotaLanguage, [String]) in [
            (.chinese, ["立即刷新", "显示状态", "编辑样式", "设置"]),
            (.english, ["Refresh Now", "Show Status", "Edit Style", "Setting"])
        ] {
            view.language = language
            let items = view.shortcutMenu(for: controls).items
            precondition(items.prefix(4).map(\.title) == titles)
            precondition(items.prefix(4).map(\.action) == [#selector(QuotaController.refreshNow),
                #selector(QuotaController.showSetup), #selector(QuotaController.openAppearanceEditor),
                #selector(QuotaController.openPreferences)])
            precondition(items[4].isSeparatorItem && items.last?.action == #selector(QuotaController.quit))
        }
        view.language = .chinese
        precondition(view.shortcutMenu(for: controls).items.allSatisfy { $0.action != openSettings })
        controls.automaticPlacementEnabled = false
        precondition(view.shortcutMenu(for: controls).items.contains { $0.action == openSettings && $0.target === controls })
        precondition(!view.shortcutMenu(for: controls, showsComposer: false).items.contains { $0.action == openSettings })
        func bitmap(scale: Int = 1) -> NSBitmapImageRep {
            let width = Int(ceil(view.bounds.width)) * scale, height = Int(ceil(view.bounds.height)) * scale
            let result = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height,
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                colorSpaceName: .deviceRGB, bytesPerRow: width * 4, bitsPerPixel: 32)!
            result.size = view.bounds.size
            result.bitmapData!.initialize(repeating: 0, count: result.bytesPerRow * result.pixelsHigh)
            return result
        }
        func bytes(_ bitmap: NSBitmapImageRep) -> Data {
            Data(bytes: bitmap.bitmapData!, count: bitmap.bytesPerRow * bitmap.pixelsHigh)
        }
        let reused = bitmap(), fresh = bitmap()
        view.fallbackText = "88% previous text"
        view.cacheDisplay(in: view.bounds, to: reused)
        view.fallbackText = "11%"
        view.cacheDisplay(in: view.bounds, to: reused)
        view.cacheDisplay(in: view.bounds, to: fresh)
        let difference = zip(bytes(reused), bytes(fresh)).filter { $0 != $1 }.count
        guard difference == 0 else {
            print("FAIL: previous text/background survived repaint; differing bytes=\(difference)")
            exit(1)
        }
        // Repeated redraws must not progressively increase the pill's alpha.
        for _ in 0..<5 { view.cacheDisplay(in: view.bounds, to: reused) }
        guard bytes(reused) == bytes(fresh) else {
            print("FAIL: repeated drawing accumulated pixels"); exit(1)
        }
        // Keep transparent corners and the existing translucent background.
        guard let corner = reused.colorAt(x: 0, y: 0), corner.alphaComponent == 0,
              let pill = reused.colorAt(x: 135, y: 14),
              pill.alphaComponent > 0.9 && pill.alphaComponent < 0.98 else {
            print("FAIL: repaint changed background transparency"); exit(1)
        }
        // Read the ring pixels in clockwise order from the upper right.
        let quadrants = [(16, 9), (16, 18), (7, 18), (7, 9)]
        for (percent, colored) in [(75, [true, true, true, false]), (25, [true, false, false, false])] {
            view.entries = [QuotaDisplay(percentText: "\(percent)%", resetText: "", detailText: "",
                                         titleText: "\(percent)%", remainingPercent: percent)]
            let ring = bitmap()
            view.cacheDisplay(in: view.bounds, to: ring)
            let actual = quadrants.map { x, y in ring.colorAt(x: x, y: y) != fresh.colorAt(x: x, y: y) }
            guard actual == colored else {
                print("FAIL: at \(percent)% remaining, used quota must open a counterclockwise gap from twelve o'clock")
                exit(1)
            }
        }
        // Exercise the real 12 pt composer ring at both standard and Retina scales.
        // A gap must expose the track just LEFT of noon, even with rounded caps.
        for scale in [1, 2] {
            func ring(_ percent: Int) -> NSBitmapImageRep {
                view.entries = [QuotaDisplay(percentText: "\(percent)%", resetText: "", detailText: "",
                                             titleText: "", remainingPercent: percent)]
                let image = bitmap(scale: scale)
                view.cacheDisplay(in: view.bounds, to: image)
                return image
            }
            // Green is positive, the neutral track is near zero and critical red is negative.
            func ink(_ image: NSBitmapImageRep, _ x: Int, _ y: Int) -> CGFloat {
                let c = image.colorAt(x: x, y: y)!.usingColorSpace(.sRGB)!
                return c.greenComponent - c.redComponent
            }
            let full = ring(100), first = ring(99), second = ring(98), used = ring(94)
            let x = 12 * scale, y = 8 * scale
            let solid = ink(full, x - 1, y)
            // At 99% the first pixel must show mostly track, not just a faint seam.
            // At 98% more of the same two-point section should be uncovered.
            func leftOfNoon(_ image: NSBitmapImageRep) -> CGFloat {
                ((x - 2 * scale)..<x).reduce(0) { $0 + ink(image, $1, y) }
            }
            guard solid > 0.45, ink(full, x, y) > 0.45,
                  ink(first, x - 1, y) < solid * 0.35, ink(first, x, y) > solid * 0.65,
                  leftOfNoon(second) < leftOfNoon(first),
                  ink(used, 10 * scale, y) < solid * 0.25, ink(used, x, y) > solid * 0.65 else {
                print("FAIL: \(scale)x gap at noon, full=\(solid), 99% left=\(ink(first, x-1, y)), right=\(ink(first, x, y)), 94% left=\(ink(used, 10*scale, y))")
                exit(1)
            }
            // An endpoint must taper at the outer edge instead of becoming a square cut.
            if scale == 2 && ink(used, x, y - 2) >= ink(used, x + 2, y - 2) * 0.6 {
                print("FAIL: the leading end of the arc must remain round"); exit(1)
            }
            // For very short arcs the two caps must not cross and wrap around to a full ring.
            for percent in [1, 5, 6] {
                let small = ring(percent)
                let top = (x..<(x + 3 * scale)).map { ink(small, $0, y) }
                guard top.min()! < -0.3, abs(ink(small, x, 20 * scale)) < 0.15 else {
                    print("FAIL: \(scale)x \(percent)% should leave a short red mark near noon"); exit(1)
                }
            }
            guard ink(ring(0), x, 20 * scale) < -0.3 else {
                print("FAIL: 0% must keep the existing red track"); exit(1)
            }
        }
        for fontSize in [CGFloat(8), 13, 20] {
            var appearance = QuotaAppearance.standard
            appearance.fontSize = fontSize
            view.quotaAppearance = appearance
            view.setFrameSize(view.layout.fittingSizes(for: 82)[1])
            func renderReset(_ text: String) -> Data {
                view.entries = [QuotaDisplay(percentText: "82%", resetText: text, detailText: "",
                                             titleText: "", remainingPercent: 82)]
                let image = bitmap()
                view.cacheDisplay(in: view.bounds, to: image)
                return bytes(image)
            }
            let actual = renderReset("11/20 17:01")
            guard actual == renderReset("11/20"), actual != renderReset("17:01"),
                  actual != renderReset("") else {
                print("FAIL: compact quota must show the reset date at font size \(fontSize)")
                exit(1)
            }
        }
        for language in [QuotaLanguage.chinese, .english] {
            view.language = language
            view.showsPeriods = true
            view.compactDates = true
            let primary = QuotaDisplay(percentText: "82%", resetText: "11/20 17:01", detailText: "",
                                       titleText: "", remainingPercent: 82, dateText: "11/20", periodText: "5h")
            let weekly = QuotaDisplay(percentText: "18%", resetText: "11/22 19:00", detailText: "",
                                      titleText: "", remainingPercent: 18, dateText: "11/22",
                                      periodText: language.text("周", "Week"))
            view.entries = [primary]
            let singleWithDate = view.fittingSizes[0]
            view.setFrameSize(singleWithDate)
            let single = bitmap()
            view.cacheDisplay(in: view.bounds, to: single)
            var undated = primary
            undated.dateText = nil
            view.entries = [undated]
            let withoutDate = bitmap()
            view.cacheDisplay(in: view.bounds, to: withoutDate)
            guard bytes(single) != bytes(withoutDate) else {
                print("FAIL: the labeled single-with-date width must draw the date")
                exit(1)
            }

            view.entries = [primary, weekly]
            guard view.fittingSizes.contains(singleWithDate), view.fittingSizes[0].width > singleWithDate.width else {
                print("FAIL: dual quota must retain a labeled single-with-date width before dropping the date")
                exit(1)
            }
            let narrowed = bitmap()
            view.cacheDisplay(in: view.bounds, to: narrowed)
            guard bytes(narrowed) == bytes(single) else {
                print("FAIL: at the labeled single-with-date width, dual mode must draw the primary percentage and date only")
                exit(1)
            }
            view.setFrameSize(view.fittingSizes[0])
            let wide = bitmap()
            view.cacheDisplay(in: view.bounds, to: wide)
            view.entries = [primary]
            let wideSingle = bitmap()
            view.cacheDisplay(in: view.bounds, to: wideSingle)
            guard bytes(wide) != bytes(wideSingle) else {
                print("FAIL: the larger width must still draw both quota periods")
                exit(1)
            }
        }

        // At a reset boundary the old colored progress must disappear from
        // the actual AppKit drawing, with the valid weekly label retained.
        let reset = 1_700_000_000.0
        let oldFiveHour = QuotaWindow(bucket: "codex", label: nil, window_minutes: 300, remaining_percent: 18, resets_at: reset)
        let currentWeek = QuotaWindow(bucket: "codex", label: nil, window_minutes: 10_080, remaining_percent: 64, resets_at: reset + 86400)
        let oldReading = QuotaSnapshot(status: "ok", fetched_at: reset - 10, windows: [oldFiveHour, currentWeek])
        func renderCycle(_ snapshot: QuotaSnapshot, at time: TimeInterval) -> (Data, Data) {
            view.entries = QuotaFormatter.entries(snapshot, now: Date(timeIntervalSince1970: time), language: .english)
            view.setFrameSize(view.fittingSizes[0])
            let image = bitmap()
            view.cacheDisplay(in: view.bounds, to: image)
            var ringPixels = Data()
            for y in 0..<image.pixelsHigh {
                ringPixels.append(image.bitmapData! + y * image.bytesPerRow + 5 * 4, count: 14 * 4)
            }
            return (bytes(image), ringPixels)
        }
        let beforeReset = renderCycle(oldReading, at: reset - 1)
        let atReset = renderCycle(oldReading, at: reset)
        let afterReset = renderCycle(oldReading, at: reset + 1)
        let expired = view.entries
        let changedOld = oldReading.replacingWindows([
            QuotaWindow(bucket: "codex", label: nil, window_minutes: 300, remaining_percent: 75, resets_at: reset), currentWeek])
        let changedWeek = oldReading.replacingWindows([oldFiveHour,
            QuotaWindow(bucket: "codex", label: nil, window_minutes: 10_080, remaining_percent: 41, resets_at: reset + 86400)])
        let newCycle = oldReading.replacingWindows([
            QuotaWindow(bucket: "codex", label: nil, window_minutes: 300, remaining_percent: 0, resets_at: reset + 10_800), currentWeek])
        guard beforeReset.1 != atReset.1, atReset.0 == afterReset.0,
              expired.first?.remainingPercent == nil, expired.last?.remainingPercent == 64,
              expired.first?.titleText.contains("Awaiting update") == true,
              atReset.0 == renderCycle(changedOld, at: reset).0,
              atReset.0 != renderCycle(changedWeek, at: reset).0,
              atReset.1 != renderCycle(newCycle, at: reset + 1).1 else {
            print("FAIL: dual quota drawing must remove expired color and text, retain weekly quota, and distinguish real zero")
            exit(1)
        }
        // A waiting primary has no date. At the width of both labels the
        // still-current weekly reading must remain visible.
        let compactDual = NSSize(width: view.layout.dualWidth, height: view.layout.panelSize.height)
        view.setFrameSize(compactDual)
        func renderNarrowCycle(_ snapshot: QuotaSnapshot) -> Data {
            view.entries = QuotaFormatter.entries(snapshot, now: Date(timeIntervalSince1970: reset), language: .english)
            let image = bitmap()
            view.cacheDisplay(in: view.bounds, to: image)
            return bytes(image)
        }
        let waitingWithWeek = renderNarrowCycle(oldReading)
        guard waitingWithWeek != renderNarrowCycle(changedWeek), view.fittingSizes.contains(compactDual) else {
            print("FAIL: a reset primary with no date must keep the weekly label where both labels fit")
            exit(1)
        }
        let noResetDate = QuotaWindow(bucket: "codex", label: nil, window_minutes: 300, remaining_percent: 18, resets_at: nil)
        let undatedWithWeek = renderNarrowCycle(oldReading.replacingWindows([noResetDate, currentWeek]))
        guard undatedWithWeek != renderNarrowCycle(oldReading.replacingWindows([noResetDate])),
              undatedWithWeek != waitingWithWeek else {
            print("FAIL: a missing reset timestamp must keep both values and remain distinct from a reset")
            exit(1)
        }
        view.showsPeriods = false
        view.compactDates = false
        view.entries = [QuotaDisplay(percentText: "4%", resetText: "12/11 11:02", detailText: "",
                                     titleText: "4%", remainingPercent: 4)]
        for size in view.fittingSizes {
            view.setFrameSize(size)
            view.refreshFeedback = nil
            let before = bitmap()
            view.cacheDisplay(in: view.bounds, to: before)
            for feedback in [QuotaRefreshFeedback.refreshing, .updated, .cooldown, .attention("读取超时")] {
                view.refreshFeedback = feedback
                let during = bitmap()
                view.cacheDisplay(in: view.bounds, to: during)
                guard bytes(before) != bytes(during) else {
                    print("FAIL: refresh feedback must be visible")
                    exit(1)
                }
                for y in 0..<before.pixelsHigh {
                    let start = y * before.bytesPerRow + 21 * 4
                    let end = (y + 1) * before.bytesPerRow
                    if memcmp(before.bitmapData! + start, during.bitmapData! + start, end - start) != 0 {
                        print("FAIL: refresh feedback changed quota or reset text at panel width \(size.width)")
                        exit(1)
                    }
                }
            }
        }
        print("Quota drawing tests passed")
    }
}
'''


@unittest.skipUnless(sys.platform == "darwin" and shutil.which("swiftc"), "requires macOS AppKit and Swift")
class QuotaDrawingTests(unittest.TestCase):
    def test_repainting_removes_old_pixels_without_changing_transparency(self):
        source = (ROOT / "QuotaOverlay.swift").read_text()
        view_source, separator, _ = source.partition("final class QuotaController:")
        self.assertTrue(separator, "QuotaView source boundary changed; update the test build utility")
        with tempfile.TemporaryDirectory(prefix="quota-drawing-tests-") as directory:
            directory = pathlib.Path(directory)
            swift = directory / "DrawingTests.swift"
            binary = directory / "drawing-tests"
            swift.write_text(view_source + HARNESS)
            build = subprocess.run([
                "swiftc", "-target", platform.machine() + "-apple-macosx13.0", "-parse-as-library", "-framework", "AppKit",
                str(ROOT / "QuotaLanguage.swift"), str(ROOT / "QuotaFormatter.swift"), str(ROOT / "QuotaAppearance.swift"),
                str(ROOT / "QuotaUsage.swift"), str(ROOT / "QuotaHistory.swift"), str(ROOT / "QuotaTrendView.swift"),
                str(ROOT / "InstallLifecycle.swift"), str(ROOT / "QuotaCycleView.swift"),
                str(ROOT / "QuotaStatusView.swift"), str(ROOT / "QuotaSetup.swift"),
                str(swift), "-o", str(binary),
            ], capture_output=True, text=True, timeout=60)
            self.assertEqual(build.returncode, 0, build.stdout + build.stderr)
            result = subprocess.run([str(binary)], capture_output=True, text=True, timeout=30)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)


if __name__ == "__main__":
    unittest.main()
