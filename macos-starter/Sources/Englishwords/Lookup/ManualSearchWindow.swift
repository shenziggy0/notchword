import AppKit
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
    private static let inputHeight: CGFloat = 80

    private let input = NSTextField()
    private let searchBox = NSBox()
    private let searchButton = NSButton()
    private let hint = NSTextField(labelWithString: "")
    private let candidateTable = NSTableView()
    private let candidateScroll = NSScrollView()
    private var previousApp: NSRunningApplication?
    private var candidates: [ChineseWordMatch] = []
    private var searchTask: Task<Void, Never>?
    private let chineseSearchEnabled: () -> Bool
    private let searchChinese: (String) async throws -> [ChineseWordMatch]
    private let submit: (String, NSScreen?) -> Void

    init(chineseSearchEnabled: @escaping () -> Bool,
         searchChinese: @escaping (String) async throws -> [ChineseWordMatch],
         submit: @escaping (String, NSScreen?) -> Void) {
        self.chineseSearchEnabled = chineseSearchEnabled
        self.searchChinese = searchChinese
        self.submit = submit
        let window = SearchPanel(
            contentRect: NSRect(x: 0, y: 0, width: 440, height: Self.inputHeight),
            styleMask: [.titled, .closable],
            backing: .buffered, defer: false
        )
        super.init(window: window)
        window.title = "搜索单词"
        window.titlebarAppearsTransparent = true
        window.backgroundColor = NSColor(Lexicon.page)
        window.isReleasedWhenClosed = false
        window.hidesOnDeactivate = false
        window.delegate = self
        window.onFocusChange = { [weak self] in self?.updateSearchFocus() }

        input.delegate = self
        input.placeholderString = "输入英文单词或中文释义"
        input.setAccessibilityLabel("英文单词或中文释义")
        input.setAccessibilityHelp("按回车查询，使用上下键选择候选词")
        input.isBordered = false
        input.drawsBackground = false
        input.focusRingType = .none
        input.font = .systemFont(ofSize: 17)
        input.translatesAutoresizingMaskIntoConstraints = false

        searchBox.boxType = .custom
        searchBox.titlePosition = .noTitle
        searchBox.borderWidth = 1
        searchBox.cornerRadius = 15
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

        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("ChineseWord"))
        column.resizingMask = .autoresizingMask
        candidateTable.addTableColumn(column)
        candidateTable.headerView = nil
        candidateTable.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        candidateTable.style = .inset
        candidateTable.backgroundColor = NSColor(Lexicon.surface)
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
        candidateScroll.layer?.cornerRadius = 14
        candidateScroll.layer?.masksToBounds = true
        candidateScroll.translatesAutoresizingMaskIntoConstraints = false
        candidateScroll.isHidden = true

        guard let content = window.contentView, let boxContent = searchBox.contentView else { return }
        content.addSubview(searchBox)
        boxContent.addSubview(searchIcon)
        boxContent.addSubview(input)
        boxContent.addSubview(searchButton)
        content.addSubview(hint)
        content.addSubview(candidateScroll)
        window.initialFirstResponder = input
        NSLayoutConstraint.activate([
            searchBox.topAnchor.constraint(equalTo: content.topAnchor, constant: 12),
            searchBox.heightAnchor.constraint(equalToConstant: 44),
            searchIcon.leadingAnchor.constraint(equalTo: boxContent.leadingAnchor, constant: 12),
            searchIcon.centerYAnchor.constraint(equalTo: boxContent.centerYAnchor),
            searchIcon.widthAnchor.constraint(equalToConstant: 18),
            input.leadingAnchor.constraint(equalTo: searchIcon.trailingAnchor, constant: 9),
            input.centerYAnchor.constraint(equalTo: boxContent.centerYAnchor),
            input.trailingAnchor.constraint(equalTo: searchButton.leadingAnchor, constant: -6),
            searchButton.centerYAnchor.constraint(equalTo: boxContent.centerYAnchor),
            searchButton.trailingAnchor.constraint(equalTo: boxContent.trailingAnchor, constant: -5),
            searchButton.widthAnchor.constraint(equalToConstant: 40),
            searchButton.heightAnchor.constraint(equalToConstant: 36),
            hint.topAnchor.constraint(equalTo: searchBox.bottomAnchor, constant: 12),
            candidateScroll.topAnchor.constraint(equalTo: searchBox.bottomAnchor, constant: 12),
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
        if !candidates.isEmpty {
            if commandSelector == #selector(NSResponder.moveUp(_:)) {
                selectCandidate(candidateTable.selectedRow - 1)
                return true
            }
            if commandSelector == #selector(NSResponder.moveDown(_:)) {
                selectCandidate(candidateTable.selectedRow + 1)
                return true
            }
        }
        guard commandSelector == #selector(NSResponder.insertNewline(_:)) else { return false }
        search(textView.string)
        return true
    }

    @objc private func submitInput() {
        guard (input.currentEditor() as? NSTextView)?.hasMarkedText() != true else { return }
        search(input.stringValue)
    }

    private func search(_ raw: String) {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        if candidates.indices.contains(candidateTable.selectedRow) {
            chooseCandidate(candidateTable.selectedRow)
            return
        }
        switch TextFilter.classifyChineseSearch(text) {
        case .other:
            submitWord(text)
        case .mixed:
            showCandidates(message: "请输入连续的中文关键词")
        case .keyword:
            if text.count > TextFilter.maxSentenceLength {
                showCandidates(message: RejectReason.tooLong.message)
            } else if checkChineseSearchEnabled(), searchTask == nil {
                findCandidates(text)
            }
        }
    }

    func controlTextDidChange(_ notification: Notification) {
        searchButton.isEnabled = !input.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        cancelSearch()
        if !candidates.isEmpty || !hint.isHidden { showCandidates() }
    }

    func windowDidBecomeKey(_ notification: Notification) {
        updateSearchFocus()
        if !candidates.isEmpty { _ = checkChineseSearchEnabled() }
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

    private func checkChineseSearchEnabled() -> Bool {
        if chineseSearchEnabled() { return true }
        showCandidates(message: "请启用内置词库以使用中文搜词")
        return false
    }

    private func findCandidates(_ text: String) {
        showCandidates(message: "搜索中…")
        searchTask = Task { [weak self, searchChinese] in
            do {
                let matches = try await searchChinese(text)
                guard let self, !Task.isCancelled else { return }
                self.searchTask = nil
                guard self.checkChineseSearchEnabled() else { return }
                self.showCandidates(matches, message: matches.isEmpty ? "未找到匹配词" : "")
            } catch {
                guard let self, !Task.isCancelled else { return }
                self.searchTask = nil
                guard self.checkChineseSearchEnabled() else { return }
                self.showCandidates(message: error.localizedDescription)
            }
        }
    }

    private func cancelSearch() {
        searchTask?.cancel()
        searchTask = nil
    }

    private func showCandidates(_ matches: [ChineseWordMatch] = [], message: String = "") {
        candidates = matches
        hint.stringValue = message
        hint.isHidden = message.isEmpty
        candidateScroll.isHidden = matches.isEmpty
        candidateTable.reloadData()

        if let window {
            let rowHeight = candidateTable.rowHeight + candidateTable.intercellSpacing.height
            let extraHeight = matches.isEmpty ? (message.isEmpty ? 0 : 36) : CGFloat(matches.count) * rowHeight + 12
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
        if !matches.isEmpty { selectCandidate(0) }
    }

    private func selectCandidate(_ row: Int) {
        let index = max(0, min(row, candidates.count - 1))
        candidateTable.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false)
        candidateTable.scrollRowToVisible(index)
    }

    func numberOfRows(in tableView: NSTableView) -> Int { candidates.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let candidate = candidates[row]
        let word = NSTextField(labelWithString: candidate.word)
        word.font = .systemFont(ofSize: 15, weight: .semibold)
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
        chooseCandidate(candidateTable.clickedRow)
    }

    private func chooseCandidate(_ index: Int) {
        guard candidates.indices.contains(index), checkChineseSearchEnabled() else { return }
        submitWord(candidates[index].word)
    }

    private func submitWord(_ word: String) {
        let screen = window?.screen
        dismiss()
        submit(word, screen)
    }

    private func dismiss() {
        cancelSearch()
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
