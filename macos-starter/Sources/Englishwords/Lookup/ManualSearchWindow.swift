import AppKit
import QuartzCore
import SwiftUI

private final class SearchPanel: NSPanel {
    var onFocusChange: (() -> Void)?

    override func makeFirstResponder(_ responder: NSResponder?) -> Bool {
        let accepted = super.makeFirstResponder(responder)
        onFocusChange?()
        return accepted
    }
}

/// AppKit 更新行的背景状态时，让词头和释义一起跟随活动选区。
private final class CandidateCell: NSTableCellView {
    private let labels: [NSTextField]

    init(_ stack: NSStackView) {
        labels = stack.arrangedSubviews.compactMap { $0 as? NSTextField }
        super.init(frame: .zero)
        stack.frame = bounds
        stack.autoresizingMask = [.width, .height]
        addSubview(stack)
    }

    required init?(coder: NSCoder) { nil }

    // 在当前外观的线性 sRGB 色域测量原生前景与强调色的对比度。
    private static let selectedTextColor = NSColor(name: nil) { appearance in
        var text = NSColor.alternateSelectedControlTextColor
        appearance.performAsCurrentDrawingAppearance {
            guard let cgSpace = CGColorSpace(name: CGColorSpace.linearSRGB),
                  let linear = NSColorSpace(cgColorSpace: cgSpace),
                  let fill = NSColor.selectedContentBackgroundColor.usingColorSpace(linear),
                  let foreground = text.usingColorSpace(linear) else { return }
            func luminance(_ color: NSColor) -> CGFloat {
                0.2126 * color.redComponent + 0.7152 * color.greenComponent + 0.0722 * color.blueComponent
            }
            let backgroundLight = luminance(fill)
            let textLight = luminance(foreground)
            let contrast = (max(backgroundLight, textLight) + 0.05) / (min(backgroundLight, textLight) + 0.05)
            if contrast < 4.5 {
                text = (backgroundLight + 0.05) / 0.05 >= 4.5 ? .black : .white
            }
        }
        return text
    }

    override var backgroundStyle: NSView.BackgroundStyle {
        didSet {
            for label in labels {
                label.textColor = backgroundStyle == .emphasized ? Self.selectedTextColor : .labelColor
                // 选中文字色已确定，避免 NSTextFieldCell 再次套用系统白字。
                label.cell?.backgroundStyle = .normal
            }
        }
    }
}

@MainActor
final class ManualSearchWindow: NSWindowController, NSWindowDelegate, NSTextFieldDelegate,
                                NSTableViewDataSource, NSTableViewDelegate {
    private static let inputHeight: CGFloat = 88

    private let session: ManualSearchSession
    private var candidateTop: NSLayoutConstraint?
    private var articleTask: Task<Void, Never>?

    private let input = NSTextField()
    var openArticle: ((String) -> Void)?
    private let articleButton = NSButton(title: "文章", target: nil, action: nil)
    private let searchBox = NSBox()
    private let searchButton = NSButton()
    private let hint = NSTextField(labelWithString: "")
    private let candidateTable = NSTableView()
    private let candidateScroll = NSScrollView()
    private var previousApp: NSRunningApplication?
    private var hasShownCandidates = false
    private let submit: (String, NSScreen?) -> Void

    init(preferences: Preferences? = nil,
         builtinSearchEnabled: @escaping () -> Bool,
         suggestEnglish: @escaping (String) async throws -> [DictionaryStore.EnglishSuggestion],
         searchChinese: @escaping (String) async throws -> [ChineseWordMatch],
         submit: @escaping (String, NSScreen?) -> Void) {
        session = ManualSearchSession(preferences: preferences, builtinEnabled: builtinSearchEnabled,
                                      english: suggestEnglish, chinese: searchChinese)
        self.submit = submit
        let window = SearchPanel(
            contentRect: NSRect(x: 0, y: 0, width: 440, height: Self.inputHeight),
            styleMask: [.titled, .closable],
            backing: .buffered, defer: false
        )
        super.init(window: window)
        session.onUpdate = { [weak self] in self?.showCandidates() }
        window.title = "查词与翻译"
        window.titlebarAppearsTransparent = true
        window.backgroundColor = NSColor(Lexicon.page)
        window.isReleasedWhenClosed = false
        window.hidesOnDeactivate = false
        window.delegate = self
        window.onFocusChange = { [weak self] in self?.updateSearchFocus() }

        articleButton.target = self
        articleButton.action = #selector(editArticle)
        articleButton.image = NSImage(systemSymbolName: "doc.text", accessibilityDescription: nil)
        articleButton.imagePosition = .imageLeading
        articleButton.bezelStyle = .accessoryBarAction
        articleButton.toolTip = "打开多行编辑器，按段落进行本地翻译"
        articleButton.translatesAutoresizingMaskIntoConstraints = false
        input.delegate = self
        input.placeholderString = "英文单词、短语或中文释义"
        input.setAccessibilityLabel("英文单词、短语或中文释义")
        input.setAccessibilityHelp("回车查询，按向下键选择英文建议")
        input.isBordered = false
        input.drawsBackground = false
        input.focusRingType = .none
        input.font = .systemFont(ofSize: 17)
        input.translatesAutoresizingMaskIntoConstraints = false

        input.lineBreakMode = .byClipping
        input.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        input.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        searchBox.boxType = .custom
        searchBox.titlePosition = .noTitle
        searchBox.borderWidth = 1
        searchBox.cornerRadius = 12
        searchBox.fillColor = NSColor(Lexicon.surface)
        searchBox.borderColor = NSColor(Lexicon.edge)
        searchBox.contentViewMargins = .zero
        searchBox.translatesAutoresizingMaskIntoConstraints = false
        let searchIcon = NSImageView()
        searchIcon.image = NSImage(systemSymbolName: "magnifyingglass", accessibilityDescription: nil)
        searchIcon.contentTintColor = NSColor(Lexicon.link)
        searchIcon.translatesAutoresizingMaskIntoConstraints = false
        searchButton.title = "查询"
        if let symbol = NSImage(systemSymbolName: "return", accessibilityDescription: nil) {
            searchButton.image = symbol
            searchButton.imagePosition = .imageOnly
        }
        searchButton.target = self
        searchButton.action = #selector(submitInput)
        searchButton.setAccessibilityLabel("查询")
        searchButton.bezelStyle = .accessoryBarAction
        searchButton.toolTip = "查询（回车）"
        searchButton.translatesAutoresizingMaskIntoConstraints = false

        hint.textColor = NSColor(Lexicon.secondary)
        hint.maximumNumberOfLines = 2
        hint.isHidden = true
        hint.translatesAutoresizingMaskIntoConstraints = false

        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("WordSuggestion"))
        column.resizingMask = .autoresizingMask
        candidateTable.addTableColumn(column)
        candidateTable.headerView = nil
        candidateTable.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        candidateTable.style = .inset
        candidateTable.backgroundColor = NSColor(Lexicon.surface)
        candidateTable.allowsEmptySelection = true
        candidateTable.rowHeight = 48
        candidateTable.intercellSpacing = NSSize(width: 0, height: 1)
        candidateTable.dataSource = self
        candidateTable.delegate = self
        candidateTable.target = self
        candidateTable.action = #selector(chooseClickedCandidate)
        candidateTable.setAccessibilityLabel("英文候选")
        candidateScroll.documentView = candidateTable
        candidateScroll.hasVerticalScroller = true
        candidateScroll.autohidesScrollers = true
        candidateScroll.backgroundColor = candidateTable.backgroundColor
        candidateScroll.wantsLayer = true
        candidateScroll.layer?.cornerRadius = 12
        candidateScroll.layer?.masksToBounds = true
        candidateScroll.translatesAutoresizingMaskIntoConstraints = false
        candidateScroll.isHidden = true

        guard let content = window.contentView, let boxContent = searchBox.contentView else { return }
        content.addSubview(searchBox)
        boxContent.addSubview(searchIcon)
        boxContent.addSubview(input)
        boxContent.addSubview(searchButton)
        boxContent.addSubview(articleButton)
        content.addSubview(hint)
        content.addSubview(candidateScroll)
        window.initialFirstResponder = input
        candidateTop = candidateScroll.topAnchor.constraint(equalTo: searchBox.bottomAnchor, constant: 12)
        candidateTop?.isActive = true
        NSLayoutConstraint.activate([
            searchBox.topAnchor.constraint(equalTo: content.topAnchor, constant: 16),
            searchBox.heightAnchor.constraint(equalToConstant: 48),
            searchIcon.leadingAnchor.constraint(equalTo: boxContent.leadingAnchor, constant: 12),
            searchIcon.centerYAnchor.constraint(equalTo: boxContent.centerYAnchor),
            searchIcon.widthAnchor.constraint(equalToConstant: 18),
            input.leadingAnchor.constraint(equalTo: searchIcon.trailingAnchor, constant: 9),
            input.centerYAnchor.constraint(equalTo: boxContent.centerYAnchor),
            input.heightAnchor.constraint(equalToConstant: 24),
            input.trailingAnchor.constraint(equalTo: articleButton.leadingAnchor, constant: -5),
            articleButton.trailingAnchor.constraint(equalTo: searchButton.leadingAnchor, constant: -3),
            articleButton.centerYAnchor.constraint(equalTo: searchBox.centerYAnchor),
            articleButton.widthAnchor.constraint(equalToConstant: 70),
            searchButton.centerYAnchor.constraint(equalTo: boxContent.centerYAnchor),
            searchButton.trailingAnchor.constraint(equalTo: boxContent.trailingAnchor, constant: -5),
            searchButton.widthAnchor.constraint(equalToConstant: 40),
            searchButton.heightAnchor.constraint(equalToConstant: 36),
            hint.topAnchor.constraint(equalTo: searchBox.bottomAnchor, constant: 12),
            candidateScroll.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -12)
        ])
        for view in [searchBox, hint, candidateScroll] as [NSView] {
            NSLayoutConstraint.activate([
                view.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 12),
                view.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -12)
            ])
        }
    }

    required init?(coder: NSCoder) { nil }

    func show() {
        guard let window else { return }
        if !window.isVisible {
            let front = NSWorkspace.shared.frontmostApplication
            previousApp = front?.processIdentifier == ProcessInfo.processInfo.processIdentifier ? nil : front
            session.reset()
            hasShownCandidates = false
            input.stringValue = ""
            searchButton.isEnabled = false
            showCandidates()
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
        if !session.rows.isEmpty {
            if commandSelector == #selector(NSResponder.moveUp(_:)) {
                selectCandidate(session.selectedRow - 1)
                return true
            }
            if commandSelector == #selector(NSResponder.moveDown(_:)) {
                selectCandidate(session.selectedRow + 1)
                return true
            }
        }
        guard commandSelector == #selector(NSResponder.insertNewline(_:)) else { return false }
        search(textView.string)
        return true
    }

    @objc private func editArticle() {
        let text = (input.currentEditor() as? NSTextView)?.string ?? input.stringValue
        previousApp = nil
        dismiss()
        openArticle?(text)
    }

    @objc private func submitInput() {
        guard (input.currentEditor() as? NSTextView)?.hasMarkedText() != true else { return }
        search((input.currentEditor() as? NSTextView)?.string ?? input.stringValue)
    }

    private func search(_ raw: String) {
        guard let word = session.submission(for: raw) else { return }
        submitWord(word)
    }

    func controlTextDidChange(_ notification: Notification) {
        let editor = input.currentEditor() as? NSTextView
        let text = editor?.string ?? input.stringValue
        searchButton.isEnabled = !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        articleTask?.cancel()
        articleTask = nil
        if editor?.hasMarkedText() == true {
            session.edit(text, composing: true)
            return
        }
        // 粘贴时直接交给多行编辑器。等本轮输入结束再交接焦点，避免在 AppKit 写入时关闭 field editor。
        if openArticle != nil, text.contains(where: \.isNewline) || text.count > TextFilter.maxSentenceLength {
            session.reset()
            showCandidates()
            articleTask = Task { [weak self] in
                guard let self, !Task.isCancelled, self.window?.isVisible == true else { return }
                self.editArticle()
            }
            return
        }
        session.edit(text)
    }

    func windowDidBecomeKey(_ notification: Notification) {
        updateSearchFocus()
        session.refreshIfNeeded()
    }

    func windowDidResignKey(_ notification: Notification) {
        searchBox.borderColor = NSColor(Lexicon.edge)
    }

    private func updateSearchFocus() {
        guard let window, window.isKeyWindow, let responder = window.firstResponder else {
            searchBox.borderColor = NSColor(Lexicon.edge)
            return
        }
        // 编辑期间，AppKit 将键盘焦点交给输入框的共享 field editor。
        let inputFocused = responder === input || responder === input.currentEditor()
        searchBox.borderColor = NSColor(inputFocused ? Lexicon.focus : Lexicon.edge)
    }

    private func showCandidates() {
        let matches = session.rows
        let message = session.message
        let hintSpace: CGFloat = message.isEmpty ? 0 : 36
        candidateTop?.constant = 12 + hintSpace
        candidateTable.deselectAll(nil)
        hint.stringValue = message
        hint.isHidden = message.isEmpty
        candidateScroll.isHidden = matches.isEmpty
        candidateTable.reloadData()

        if let window {
            let rowHeight = candidateTable.rowHeight + candidateTable.intercellSpacing.height
            let extraHeight = hintSpace + (matches.isEmpty ? 0 : CGFloat(matches.count) * rowHeight + 12)
            let size = NSSize(width: window.contentView?.bounds.width ?? 440, height: Self.inputHeight + extraHeight)
            var frame = window.frame
            frame.size.height = window.frameRect(forContentRect: NSRect(origin: .zero, size: size)).height
            frame.origin.y = window.frame.maxY - frame.height
            if let visible = window.screen?.visibleFrame {
                frame.size.height = min(frame.height, visible.height)
                frame.origin.y = min(max(visible.minY, frame.origin.y), visible.maxY - frame.height)
            }
            window.setFrame(frame, display: true)
        }
        if session.selectedRow >= 0 { selectCandidate(session.selectedRow) }
        if !matches.isEmpty, !hasShownCandidates, window?.isVisible == true {
            hasShownCandidates = true
            revealCandidateRows()
        }
    }

    private func revealCandidateRows() {
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        candidateScroll.layoutSubtreeIfNeeded()
        for index in session.rows.indices {
            guard let row = candidateTable.rowView(atRow: index, makeIfNecessary: false) else { continue }
            row.wantsLayer = true
            guard let layer = row.layer else { continue }

            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = 0
            fade.toValue = 1
            let slide = CABasicAnimation(keyPath: "transform.translation.y")
            slide.fromValue = row.isFlipped ? 8 : -8
            slide.toValue = 0

            let reveal = CAAnimationGroup()
            reveal.animations = [fade, slide]
            reveal.duration = 0.22
            reveal.beginTime = layer.convertTime(CACurrentMediaTime(), from: nil) + Double(index) * 0.035
            reveal.fillMode = .backwards
            reveal.timingFunction = CAMediaTimingFunction(name: .easeOut)
            layer.add(reveal, forKey: "candidateReveal")
        }
    }

    private func selectCandidate(_ row: Int) {
        session.select(row)
        let index = session.selectedRow
        guard session.rows.indices.contains(index) else { return }
        candidateTable.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false)
        candidateTable.scrollRowToVisible(index)
    }

    func numberOfRows(in tableView: NSTableView) -> Int { session.rows.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard session.rows.indices.contains(row) else { return nil }
        let candidate = session.rows[row]
        let word = NSTextField(labelWithString: candidate.word)
        word.font = .systemFont(ofSize: 15, weight: session.prefix == nil ? .semibold : .medium)
        if let prefix = session.prefix,
           let match = candidate.word.range(of: prefix, options: [.anchored, .caseInsensitive]) {
            // 预组合与分解形式的 UTF-16 长度不同，必须按实际展示的词头取范围。
            let label = NSMutableAttributedString(string: candidate.word)
            label.addAttribute(.font, value: NSFont.systemFont(ofSize: 15, weight: .bold),
                               range: NSRange(match, in: candidate.word))
            word.attributedStringValue = label
        }
        let definition = NSTextField(labelWithString: candidate.summary)
        definition.font = .systemFont(ofSize: 13)
        definition.lineBreakMode = .byTruncatingTail
        definition.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let cell = NSStackView(views: [word, definition])
        cell.orientation = .vertical
        cell.alignment = .leading
        cell.distribution = .fill
        cell.edgeInsets = NSEdgeInsets(top: 4, left: 8, bottom: 4, right: 8)
        cell.spacing = 2
        cell.toolTip = candidate.summary
        return CandidateCell(cell)
    }

    @objc private func chooseClickedCandidate() {
        let editor = input.currentEditor() as? NSTextView
        guard editor?.hasMarkedText() != true,
              let word = session.submission(for: editor?.string ?? input.stringValue,
                                            clickedRow: candidateTable.clickedRow) else { return }
        submitWord(word)
    }

    private func submitWord(_ word: String) {
        let screen = window?.screen
        dismiss()
        submit(word, screen)
    }

    private func dismiss() {
        articleTask?.cancel()
        articleTask = nil
        session.reset()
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
