import AppKit
import SwiftUI
import Darwin

final class QuotaDiagnosticsWindow: NSWindowController {
    private enum Range: String, CaseIterable {
        case quarterHour = "15m", hour = "1h", sixHours = "6h", day = "24h"
    }

    private final class Model: ObservableObject {
        @Published var range = Range.hour {
            didSet { if range != oldValue { preview = nil; error = nil } }
        }
        @Published var preview: String?
        @Published var generating = false
        @Published var error: String?
        @Published var language: QuotaLanguage

        init(language: QuotaLanguage) { self.language = language }
    }

    private struct Content: View {
        @ObservedObject var model: Model
        @ObservedObject var capture: PlacementRecoveryCapture
        let generate: () -> Void
        let save: () -> Void
        let feedback: () -> Void
        private var language: QuotaLanguage { model.language }

        var body: some View {
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .firstTextBaseline) {
                    if capture.session != nil {
                        Label(language.text("正在采集定位诊断", "Collecting placement diagnostics"),
                              systemImage: "waveform.path")
                        Spacer()
                        Button(language.text("停止采集", "Stop capture"), action: capture.stop)
                    } else {
                        Button(language.text("采集定位诊断（15 分钟）", "Capture placement diagnostics for 15 min"),
                               action: capture.start)
                        Spacer()
                    }
                }
                Text(language.text("遇到圆环消失或偏移时，可开启采集并重现问题。采集自动结束，记录可在下方预览。",
                                   "Start a capture and reproduce a missing or misplaced ring. Capture ends automatically. Preview the results below."))
                    .foregroundStyle(.secondary)
                Divider()
                HStack {
                    Picker(language.text("最近", "Time range"), selection: $model.range) {
                        ForEach(Range.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }.disabled(model.generating)
                    Button(language.text("生成预览", "Generate preview"), action: generate)
                        .disabled(model.generating)
                    if model.generating { ProgressView().controlSize(.small) }
                    Spacer()
                }
                Text(language.text("预览仅保留版本、诊断状态和相对时间。分享前可以先查看内容。",
                                   "The preview includes the version, diagnostic states and relative timings. Review it before sharing."))
                    .foregroundStyle(.secondary)
                ScrollView {
                    Text(model.preview ?? language.text("在这里查看脱敏诊断。", "Sanitized diagnostics appear here."))
                        .font(.system(.caption, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(12)
                }.background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
                if let error = model.error { Text(error).foregroundStyle(.secondary) }
                HStack {
                    Button(language.text("准备反馈…", "Prepare feedback…"), action: feedback)
                    Spacer()
                    Button(language.text("保存 TXT…", "Save TXT…"), action: save)
                        .disabled(model.preview == nil || model.generating)
                }
            }.padding(20)
        }
    }

    private let model: Model
    private var language: QuotaLanguage { model.language }

    init(language: QuotaLanguage, capture: PlacementRecoveryCapture) {
        model = Model(language: language)
        let contentSize = NSSize(width: 620, height: 465)
        let panel = NSPanel(contentRect: NSRect(origin: .zero, size: contentSize),
                            styleMask: [.titled, .closable, .resizable, .utilityWindow, .nonactivatingPanel],
                            backing: .buffered, defer: false)
        panel.title = language.text("导出脱敏诊断", "Export sanitized diagnostics")
        panel.minSize = NSSize(width: 430, height: 370)
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        super.init(window: panel)
        let host = NSHostingController(rootView: Content(model: model, capture: capture,
            generate: { [weak self] in self?.generate() }, save: { [weak self] in self?.save() },
            feedback: { [weak self] in self?.feedback() }))
        host.sizingOptions = []
        panel.contentViewController = host
        panel.setContentSize(contentSize)
    }

    required init?(coder: NSCoder) { nil }

    func updateLanguage(_ value: QuotaLanguage) {
        guard value != language else { return }
        model.language = value
        model.preview = nil
        model.error = nil
        window?.title = value.text("导出脱敏诊断", "Export sanitized diagnostics")
    }

    private func generate() {
        guard !model.generating else { return }
        let range = model.range.rawValue
        let requestedLanguage = language
        let languageCode = requestedLanguage.isChinese ? "zh-CN" : "en"
        model.generating = true
        model.preview = nil
        model.error = nil
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let result = Result { try Self.collect(range: range, languageCode: languageCode) }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.model.generating = false
                guard self.language == requestedLanguage else { return }
                switch result {
                case .success(let preview): self.model.preview = preview
                case .failure:
                    self.model.error = self.language.text("无法生成诊断预览，请稍后重试。", "Could not generate a preview. Try again later.")
                }
            }
        }
    }

    private static func collect(range: String, languageCode: String) throws -> String {
        let previewByteLimit = 1_048_576
        guard let resources = Bundle.main.resourceURL else { throw CocoaError(.fileNoSuchFile) }
        let runtime = try PythonRuntime.resolve(resources: resources,
            bundled: Bundle.main.object(forInfoDictionaryKey: "QuotaBundledPython") as? Bool == true,
            environment: ProcessInfo.processInfo.environment)
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appendingPathComponent("codex-quota-export-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: folder) }
        let output = folder.appendingPathComponent("diagnostics.txt")
        let process = Process()
        process.executableURL = runtime.executable
        process.environment = runtime.environment
        process.arguments = runtime.arguments + [resources.appendingPathComponent("export_diagnostics.py").path,
            "--last", range, "--format", "text", "--language", languageCode,
            "--max-text-bytes", String(previewByteLimit), "--output", output.path]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        let finished = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in finished.signal() }
        try process.run()
        if finished.wait(timeout: .now() + 30) == .timedOut {
            if process.isRunning { process.terminate() }
            if finished.wait(timeout: .now() + 1) == .timedOut, process.isRunning {
                kill(process.processIdentifier, SIGKILL)
                process.waitUntilExit()
            }
            throw CocoaError(.fileReadUnknown)
        }
        guard process.terminationStatus == 0,
              let length = try output.resourceValues(forKeys: [.fileSizeKey]).fileSize,
              (1...previewByteLimit).contains(length) else { throw CocoaError(.fileReadUnknown) }
        let preview = try String(contentsOf: output, encoding: .utf8)
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "—"
        return "Codex Quota Overlay \(version)\n\n\(preview)"
    }

    private func save() {
        guard let preview = model.preview, let window else { return }
        let save = NSSavePanel()
        save.nameFieldStringValue = "codex-quota-diagnostics.txt"
        save.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let url = save.url else { return }
            do { try Self.writePrivately(preview, to: url) }
            catch {
                guard let self else { return }
                self.model.error = self.language.text("无法保存诊断文件。", "Could not save diagnostics.")
            }
        }
    }

    private static func writePrivately(_ contents: String, to target: URL) throws {
        let template = target.deletingLastPathComponent().appendingPathComponent(".quota-export-XXXXXX")
        var path = Array(template.path.utf8CString)
        let descriptor = mkstemp(&path)
        guard descriptor >= 0 else { throw CocoaError(.fileWriteUnknown) }
        let staging = String(cString: path)
        let output = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { unlink(staging) }
        try output.write(contentsOf: Data(contents.utf8))
        try output.close()
        guard rename(staging, target.path) == 0 else { throw CocoaError(.fileWriteUnknown) }
    }

    private func feedback() {
        guard let window else { return }
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "—"
        let os = ProcessInfo.processInfo.operatingSystemVersion
        let details = "Codex Quota Overlay \(version)\nmacOS \(os.majorVersion).\(os.minorVersion).\(os.patchVersion)"
        let confirmation = NSAlert()
        confirmation.messageText = language.text("准备 GitHub 反馈", "Prepare GitHub feedback")
        confirmation.informativeText = details + "\n\n" + language.text("打开后可编辑问题描述，再自行提交。诊断文件需要你手动选择。",
            "Edit your description before submitting. You can attach a diagnostic file yourself.")
        confirmation.addButton(withTitle: language.text("打开 GitHub…", "Open GitHub…"))
        confirmation.addButton(withTitle: language.text("取消", "Cancel"))
        confirmation.beginSheetModal(for: window) { response in
            guard response == .alertFirstButtonReturn else { return }
            var components = URLComponents(string: "https://github.com/wingsthy/codex-quota-widget/issues/new")
            components?.queryItems = [URLQueryItem(name: "body", value: details + "\n\n")]
            if let url = components?.url { NSWorkspace.shared.open(url) }
        }
    }
}
