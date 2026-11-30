import AppKit

@MainActor
final class ManualSearchWindow: NSWindowController, NSWindowDelegate, NSTextFieldDelegate,
                                NSTableViewDataSource, NSTableViewDelegate {
    private static let inputHeight: CGFloat = 70

    private let input = NSTextField()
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
        let window = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 440, height: Self.inputHeight),
            styleMask: [.titled, .closable],
            backing: .buffered, defer: false
        )
        super.init(window: window)
        window.title = "搜索单词"
        window.isReleasedWhenClosed = false
        window.hidesOnDeactivate = false
        window.delegate = self

        input.delegate = self
        input.placeholderString = "输入英文单词或中文释义，按回车查询"
        input.setAccessibilityLabel("英文单词或中文释义")
        input.font = .systemFont(ofSize: 17)
        input.translatesAutoresizingMaskIntoConstraints = false

        hint.textColor = .secondaryLabelColor
        hint.maximumNumberOfLines = 2
        hint.isHidden = true
        hint.translatesAutoresizingMaskIntoConstraints = false

        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("ChineseWord"))
        column.resizingMask = .autoresizingMask
        candidateTable.addTableColumn(column)
        candidateTable.headerView = nil
        candidateTable.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        candidateTable.rowHeight = 42
        candidateTable.intercellSpacing = NSSize(width: 0, height: 1)
        candidateTable.dataSource = self
        candidateTable.delegate = self
        candidateTable.target = self
        candidateTable.action = #selector(chooseClickedCandidate)
        candidateTable.setAccessibilityLabel("英文候选")
        candidateScroll.documentView = candidateTable
        candidateScroll.hasVerticalScroller = true
        candidateScroll.translatesAutoresizingMaskIntoConstraints = false
        candidateScroll.isHidden = true

        guard let content = window.contentView else { return }
        content.addSubview(input)
        content.addSubview(hint)
        content.addSubview(candidateScroll)
        window.initialFirstResponder = input
        NSLayoutConstraint.activate([
            input.topAnchor.constraint(equalTo: content.topAnchor, constant: 18),
            hint.topAnchor.constraint(equalTo: input.bottomAnchor, constant: 10),
            candidateScroll.topAnchor.constraint(equalTo: input.bottomAnchor, constant: 10),
            candidateScroll.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -12)
        ])
        for view in [input, hint, candidateScroll] as [NSView] {
            NSLayoutConstraint.activate([
                view.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 18),
                view.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -18)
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
        let text = textView.string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return true }
        if candidates.indices.contains(candidateTable.selectedRow) {
            chooseCandidate(candidateTable.selectedRow)
            return true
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
        return true
    }

    func controlTextDidChange(_ notification: Notification) {
        cancelSearch()
        if !candidates.isEmpty || !hint.isHidden { showCandidates() }
    }

    func windowDidBecomeKey(_ notification: Notification) {
        if !candidates.isEmpty { _ = checkChineseSearchEnabled() }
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
            let extraHeight = matches.isEmpty ? (message.isEmpty ? 0 : 30) : CGFloat(matches.count) * rowHeight
            let size = NSSize(width: window.contentView?.bounds.width ?? 440, height: Self.inputHeight + extraHeight)
            var frame = window.frame
            frame.size.height = window.frameRect(forContentRect: NSRect(origin: .zero, size: size)).height
            frame.origin.y = window.frame.maxY - frame.height
            if let screen = window.screen { frame.origin.y = max(screen.visibleFrame.minY, frame.origin.y) }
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
        word.font = .systemFont(ofSize: 14, weight: .semibold)
        let definition = NSTextField(labelWithString: candidate.summary)
        definition.font = .systemFont(ofSize: 12)
        definition.lineBreakMode = .byTruncatingTail
        definition.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let cell = NSStackView(views: [word, definition])
        cell.orientation = .vertical
        cell.alignment = .leading
        cell.distribution = .fill
        cell.edgeInsets = NSEdgeInsets(top: 4, left: 8, bottom: 4, right: 8)
        cell.spacing = 2
        cell.toolTip = candidate.summary
        return cell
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
