import AppKit
import SwiftUI

@MainActor
final class ArticleWindow: NSObject, NSWindowDelegate {
    let document = ArticleDocument()
    private(set) var window: NSWindow?

    func show(_ text: String, target: String, translate: Bool) {
        if window == nil {
            let view = ArticleView(document: document)
            let window = NSWindow(contentViewController: NSHostingController(rootView: view))
            window.title = "文章翻译"
            window.styleMask = [.titled, .closable, .resizable, .miniaturizable]
            window.tabbingMode = .disallowed
            window.setContentSize(NSSize(width: 760, height: 600))
            window.contentMinSize = NSSize(width: 460, height: 320)
            window.isReleasedWhenClosed = false
            window.delegate = self
            window.center()
            self.window = window
        }
        guard let window else { return }
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        guard window.attachedSheet == nil,
              document.load(text, target: target, translate: translate) == .needsConfirmation else { return }

        let alert = NSAlert()
        alert.messageText = "替换当前文章？"
        alert.informativeText = "替换会清除当前原文和译文，未保存的修改将丢失。"
        alert.addButton(withTitle: "保留当前文章").keyEquivalent = "\r"
        alert.addButton(withTitle: "替换文章").hasDestructiveAction = true
        alert.beginSheetModal(for: window) { [weak self, weak window] response in
            guard response == .alertSecondButtonReturn, let self, let window, self.window === window else { return }
            self.document.load(text, target: target, translate: translate, replacingCurrent: true)
        }
    }

    func windowWillClose(_ notification: Notification) {
        document.close()
        window = nil
    }
}

/// 让滚动条占据独立的栏，窄窗口下也不覆盖行尾。原生纯文本编辑器保留换行与撤销。
private struct ArticleEditor: NSViewRepresentable {
    @Binding var text: String

    final class Coordinator: NSObject, NSTextViewDelegate {
        let text: Binding<String>
        init(_ text: Binding<String>) { self.text = text }

        func textDidChange(_ notification: Notification) {
            if let editor = notification.object as? NSTextView { text.wrappedValue = editor.string }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator($text) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        scroll.drawsBackground = false
        scroll.scrollerStyle = .legacy
        scroll.autohidesScrollers = true
        let editor = scroll.documentView as! NSTextView
        editor.isRichText = false
        editor.allowsUndo = true
        editor.drawsBackground = false
        editor.textContainerInset = NSSize(width: 14, height: 9)
        editor.font = .systemFont(ofSize: 17)
        editor.textColor = NSColor(Lexicon.ink)
        let style = NSMutableParagraphStyle()
        style.lineSpacing = 6
        editor.defaultParagraphStyle = style
        editor.typingAttributes[.paragraphStyle] = style
        editor.setAccessibilityLabel("英文原文")
        editor.delegate = context.coordinator
        DispatchQueue.main.async { [weak editor] in
            guard let editor else { return }
            editor.window?.makeFirstResponder(editor)
        }
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let editor = scroll.documentView as? NSTextView, editor.string != text, !editor.hasMarkedText() else { return }
        editor.string = text
        editor.setSelectedRange(NSRange(location: 0, length: 0))
        editor.scrollRangeToVisible(editor.selectedRange())
    }
}

private struct ArticleView: View {
    @ObservedObject var document: ArticleDocument

    private var status: String {
        switch document.phase {
        case .editing: return "\(document.text.count) 字符"
        case .translating: return "正在翻译 · \(document.translations.count) / \(document.paragraphs.count) 段"
        case .complete: return "已翻译 \(document.paragraphs.count) 段"
        case .cancelled: return "已取消 · 已完成 \(document.translations.count) 段"
        case .failed: return "第 \(document.translations.count + 1) 段翻译失败"
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Label("Apple 本地翻译", systemImage: "text.book.closed")
                    .font(.headline)
                Spacer()
                if document.phase == .translating { ProgressView().controlSize(.small) }
                Text(status).foregroundStyle(Lexicon.secondary).monospacedDigit()
            }
            .padding(.horizontal, 22).padding(.vertical, 16)
            Divider()
            if document.phase == .editing {
                ArticleEditor(text: $document.text)
                    .overlay(alignment: .topLeading) {
                        if document.text.isEmpty {
                            Text("输入或粘贴英文文章，保留换行和段落…")
                                .font(.system(size: 17)).foregroundStyle(Lexicon.secondary)
                                .padding(.leading, 19).padding(.top, 9).allowsHitTesting(false)
                        }
                    }
                    .padding(10).lexiconGroup().padding(18)
            } else {
                if case .failed(let message) = document.phase {
                    Label(message, systemImage: "exclamationmark.triangle")
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(14).background(Lexicon.selected)
                }
                ScrollView {
                    LazyVStack(spacing: 14) {
                        ForEach(document.paragraphs.indices, id: \.self) { i in
                            HStack(alignment: .top, spacing: 14) {
                                Text(String(format: "%02d", i + 1))
                                    .font(.system(.callout, design: .monospaced)).foregroundStyle(Lexicon.link)
                                    .padding(.top, 3)
                                VStack(alignment: .leading, spacing: 12) {
                                    Text(verbatim: document.paragraphs[i]).font(.system(size: 17))
                                    if i < document.translations.count {
                                        Divider()
                                        Text(verbatim: document.translations[i])
                                            .font(.system(size: 16)).foregroundStyle(Lexicon.secondary)
                                    }
                                }
                                .lineSpacing(5).textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .padding(20).lexiconGroup()
                        }
                    }.padding(18)
                }
            }
            Divider()
            HStack {
                if document.phase == .editing {
                    Text("按段翻译，仅在本机处理").foregroundStyle(Lexicon.secondary)
                    Spacer()
                    Button("翻译全文") { document.start() }
                        .keyboardShortcut(.return, modifiers: .command)
                        .buttonStyle(.borderedProminent)
                        .disabled(document.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                } else {
                    Button("编辑原文") { document.edit() }
                    Spacer()
                    switch document.phase {
                    case .translating: Button("取消翻译") { document.cancel() }.keyboardShortcut(.cancelAction)
                    case .cancelled:
                        Button("继续翻译") { document.start() }.buttonStyle(.borderedProminent)
                    case .failed:
                        Button("重试本段") { document.start() }.buttonStyle(.borderedProminent)
                    default: EmptyView()
                    }
                }
            }
            .controlSize(.large).padding(.horizontal, 20).padding(.vertical, 12)
        }
        .foregroundStyle(Lexicon.ink)
        .lexiconPage()
    }
}
