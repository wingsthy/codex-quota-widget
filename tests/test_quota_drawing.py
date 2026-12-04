"""Render the production view offscreen; no Codex UI or AX calls are used."""
import pathlib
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
    var automaticPlacementEnabled: Bool { true }
    @objc func refreshNow() {}
    @objc func openAppearanceConfig() {}
    @objc func requestPlacementPermission() {}
    @objc func showSetup() {}
    @objc func quit() {}
    func recordDraw(startedAt: TimeInterval, cpuStart: UInt64) {}
}
@main struct DrawingTests {
    static func main() {
        _ = NSApplication.shared
        let view = QuotaView(frame: NSRect(x: 0, y: 0, width: 144, height: 28))
        func bitmap() -> NSBitmapImageRep {
            let width = Int(ceil(view.bounds.width)), height = Int(ceil(view.bounds.height))
            let result = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height,
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                colorSpaceName: .deviceRGB, bytesPerRow: width * 4, bitsPerPixel: 32)!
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
        for fontSize in [CGFloat(8), 13, 20] {
            var appearance = QuotaAppearance.standard
            appearance.fontSize = fontSize
            view.quotaAppearance = appearance
            view.setFrameSize(view.layout.fittingSizes[1])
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
                "swiftc", "-parse-as-library", "-framework", "AppKit",
                str(ROOT / "QuotaFormatter.swift"), str(ROOT / "QuotaAppearance.swift"),
                str(swift), "-o", str(binary),
            ], capture_output=True, text=True, timeout=60)
            self.assertEqual(build.returncode, 0, build.stdout + build.stderr)
            result = subprocess.run([str(binary)], capture_output=True, text=True, timeout=30)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)


if __name__ == "__main__":
    unittest.main()
