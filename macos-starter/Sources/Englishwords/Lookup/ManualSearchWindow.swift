import AppKit

@MainActor
final class ManualSearchWindow: NSWindowController, NSWindowDelegate, NSTextFieldDelegate {
    private let input = NSTextField()
    private var previousApp: NSRunningApplication?
    private let submit: (String, NSScreen?) -> Void

    init(submit: @escaping (String, NSScreen?) -> Void) {
        self.submit = submit
        let window = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 380, height: 70),
            styleMask: [.titled, .closable],
            backing: .buffered, defer: false
        )
        super.init(window: window)
        window.title = "搜索单词"
        window.isReleasedWhenClosed = false
        window.hidesOnDeactivate = false
        window.delegate = self

        input.delegate = self
        input.placeholderString = "输入英文单词，按回车查询"
        input.setAccessibilityLabel("输入英文单词")
        input.font = .systemFont(ofSize: 17)
        input.translatesAutoresizingMaskIntoConstraints = false
        guard let content = window.contentView else { return }
        content.addSubview(input)
        window.initialFirstResponder = input
        NSLayoutConstraint.activate([
            input.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 18),
            input.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -18),
            input.centerYAnchor.constraint(equalTo: content.centerYAnchor)
        ])
    }

    required init?(coder: NSCoder) { nil }

    func show() {
        guard let window else { return }
        if !window.isVisible {
            let front = NSWorkspace.shared.frontmostApplication
            previousApp = front?.processIdentifier == ProcessInfo.processInfo.processIdentifier ? nil : front
            input.stringValue = ""
            window.center()
        }
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        input.selectText(nil)
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        dismiss()
        return false
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        guard !textView.hasMarkedText() else { return false }
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            dismiss()
            return true
        }
        guard commandSelector == #selector(NSResponder.insertNewline(_:)) else { return false }
        let word = textView.string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !word.isEmpty else { return true }
        let screen = window?.screen
        dismiss()
        submit(word, screen)
        return true
    }

    private func dismiss() {
        if window?.isKeyWindow == true, let previousApp {
            NSApp.yieldActivation(to: previousApp)
            previousApp.activate(from: .current, options: [])
        }
        // 结束 field editor，下一次打开从空文本开始。
        window?.makeFirstResponder(nil)
        window?.orderOut(nil)
        previousApp = nil
    }
}
