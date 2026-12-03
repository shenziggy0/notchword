import AppKit
import SwiftUI

@MainActor
final class OnboardingWindow: NSObject, NSWindowDelegate, ObservableObject {
    @Published private(set) var step = 0
    @Published private(set) var exampleFeedback = ""
    private let preferences: Preferences
    private var window: NSWindow?
    var lookupExample: (() -> Void)?

    init(preferences: Preferences) {
        self.preferences = preferences
    }

    func show() {
        if window == nil {
            let view = OnboardingView(controller: self, preferences: preferences)
            let window = NSWindow(contentViewController: NSHostingController(rootView: view.lexiconPage()))
            window.title = "开始使用 Englishwords"
            window.styleMask = [.titled, .closable]
            window.tabbingMode = .disallowed
            window.setContentSize(NSSize(width: 500, height: 432))
            window.isReleasedWhenClosed = false
            window.delegate = self
            window.center()
            self.window = window
        }
        step = 0
        exampleFeedback = ""
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

    func showExampleResult(_ state: LookupState) {
        switch state {
        case .loading:
            exampleFeedback = "正在查词…"
        case .result(_, let result):
            exampleFeedback = result.body.components(separatedBy: "\n").first ?? result.body
        case .miss:
            exampleFeedback = "随包词库缺少示例词。"
        case .failure(_, let detail):
            exampleFeedback = detail
        }
    }

    func next() {
        if step < 2 { step += 1 }
        else { finish() }
    }

    func previous() {
        if step > 0 { step -= 1 }
    }

    func finish() {
        preferences.sawOnboarding = true
        window?.close()
    }

    func windowWillClose(_ notification: Notification) {
        preferences.sawOnboarding = true
        let closing = notification.object as? NSWindow
        // 断开 controller ↔ window ↔ hosting view 的引用环
        if closing === window { window = nil }
        if !NSApp.windows.contains(where: {
            $0 !== closing && ($0.isVisible || $0.isMiniaturized) && $0.styleMask.contains(.titled)
        }) {
            NSApp.setActivationPolicy(.accessory)
        }
    }
}

private struct OnboardingView: View {
    @ObservedObject var controller: OnboardingWindow
    @ObservedObject var preferences: Preferences
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                HStack(spacing: 5) {
                    ForEach(0..<3) { index in
                        Capsule()
                            .fill(index <= controller.step ? Lexicon.accent : Lexicon.edge)
                            .frame(width: 22, height: 4)
                    }
                    Text("\(controller.step + 1) / 3")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(Lexicon.secondary)
                        .padding(.leading, 3)
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("使用引导")
                .accessibilityValue("第 \(controller.step + 1) 步，共 3 步")
                Spacer()
                Button("稍后") { controller.finish() }
                    .buttonStyle(.borderless).keyboardShortcut(.cancelAction)
            }
            HStack(spacing: 12) {
                Image(systemName: ["text.cursor", "hand.raised", "viewfinder"][controller.step])
                    .font(.system(size: 21, weight: .semibold))
                    .foregroundStyle(Lexicon.link)
                    .frame(width: 44, height: 44)
                    .background(Lexicon.selected, in: RoundedRectangle(cornerRadius: 13, style: .continuous))
                    .accessibilityHidden(true)
                Text(["查第一个单词", "允许辅助功能", "识别图片与字幕"][controller.step])
                    .font(.system(size: 28, weight: .bold))
                    .foregroundStyle(Lexicon.ink)
                    .accessibilityAddTraits(.isHeader)
            }
            ScrollView {
                stepContent
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(18)
                    .lexiconGroup()
                    .padding(2)
            }
            .scrollBounceBehavior(.basedOnSize)
            .id(controller.step)
            .transition(.opacity)
            HStack {
                if controller.step > 0 {
                    Button { advance(controller.previous) } label: {
                        Label("上一步", systemImage: "chevron.backward")
                    }
                    .buttonStyle(.borderless)
                }
                Spacer()
                Button(controller.step == 2 ? "完成" : "继续") { advance(controller.next) }
                    .buttonStyle(.borderedProminent).buttonBorderShape(.capsule)
                    .controlSize(.large)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(24)
    }

    private var stepContent: some View {
        VStack(alignment: .leading, spacing: 12) {
            switch controller.step {
            case 0:
                (Text("The villagers foiled an attempt to ") +
                 Text("abduct").foregroundColor(Lexicon.accent).bold() +
                 Text(" the young prince."))
                    .font(.system(size: 19, design: .serif))
                    .foregroundStyle(Lexicon.ink)
                    .fixedSize(horizontal: false, vertical: true)
                Button("查 abduct") { controller.lookupExample?() }
                    .buttonStyle(.bordered).buttonBorderShape(.capsule)
                if !controller.exampleFeedback.isEmpty {
                    Text(controller.exampleFeedback).font(.callout)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityLabel("查词结果，\(controller.exampleFeedback)")
                }
                Divider()
                Text("在其他应用里选中英文，再按快捷键。")
                    .foregroundStyle(Lexicon.secondary)
                HStack(spacing: 10) {
                    shortcut("查词", keys: preferences.lookupHotKey.display)
                    shortcut("翻译", keys: preferences.translateHotKey.display)
                }
            case 1:
                Text("授权后，鼠标停在单词上或划选英文即可取词。也可以稍后从设置授予。")
                    .foregroundStyle(Lexicon.secondary)
                Button("打开辅助功能设置") {
                    _ = Permissions.ensureAccessibility(prompt: true)
                    Permissions.openAccessibilitySettings()
                }
                .buttonStyle(.bordered).buttonBorderShape(.capsule).controlSize(.large)
            default:
                Text("按 \(preferences.regionHotKey.display) 框选屏幕取词。查看浏览器字幕前，请在设置中启用字幕并允许浏览器自动化。")
                    .foregroundStyle(Lexicon.secondary)
                Text("首次使用时，系统会申请屏幕录制或自动化权限。")
                    .font(.callout).foregroundStyle(Lexicon.secondary)
            }
        }
    }

    private func advance(_ action: () -> Void) {
        withAnimation(.easeOut(duration: reduceMotion ? 0.12 : 0.18)) { action() }
    }

    private func shortcut(_ label: String, keys: String) -> some View {
        HStack {
            Text(label).foregroundStyle(Lexicon.secondary)
            Spacer()
            Text(keys).font(.system(.body, design: .monospaced, weight: .semibold))
                .foregroundStyle(Lexicon.ink)
        }
        .padding(.horizontal, 13).frame(minHeight: 38)
        .background(Lexicon.subtle, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .accessibilityElement(children: .combine)
    }
}
