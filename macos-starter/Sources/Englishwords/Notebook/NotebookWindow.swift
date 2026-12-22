import AppKit
import SwiftUI
import UniformTypeIdentifiers

private typealias NotebookViewState<Value> = State<Value>

@MainActor
final class NotebookModel: ObservableObject {
    @Published private(set) var favorites: [String] = []
    @Published private(set) var history: [NotebookLookup] = []
    @Published private(set) var stats: NotebookStats?
    @Published private(set) var updating: Set<String> = []
    @Published private(set) var error: String?
    @Published private(set) var didLoad = false
    @Published private(set) var examples: [String: [FavoriteExample]] = [:]
    @Published private(set) var review: [ReviewCard] = []
    @Published private(set) var reviewStarted = false
    var dictionary: DictionaryStore?
    var launchVideo: ((VideoBookmark) -> Void)?
    var onRestored: (() -> Void)?
    @Published var search = ""
    @Published var historySearch = ""
    @Published private(set) var moreHistory = false
    @Published private(set) var loadingHistory = false
    private var historyRequest = 0
    private let pageSize = 200
    @Published fileprivate var page = NotebookPage.favorites

    let store: NotebookStore

    init(store: NotebookStore) {
        self.store = store
    }

    func loadFavorites() async {
        do {
            favorites = try await store.favorites()
        } catch {
            self.error = error.localizedDescription
        }
    }

    func favoriteWordbook() async throws -> FavoriteWordbook {
        try await FavoriteWordbook(favorites: store.favorites())
    }

    func refresh() async {
        do {
            favorites = try await store.favorites()
            stats = try await store.stats()
            error = nil
            didLoad = true
            await loadHistory()
        } catch {
            self.error = error.localizedDescription
        }
    }

    func loadHistory(append: Bool = false) async {
        if append && (loadingHistory || !moreHistory) { return }
        historyRequest += 1
        let request = historyRequest
        let query = historySearch
        let cursor = append ? history.last : nil
        loadingHistory = true
        defer { if request == historyRequest { loadingHistory = false } }
        do {
            let rows = try await store.history(limit: pageSize + 1, search: query, before: cursor)
            guard request == historyRequest, historySearch == query else { return }
            moreHistory = rows.count > pageSize
            if append { history.append(contentsOf: rows.prefix(pageSize)) }
            else { history = Array(rows.prefix(pageSize)) }
        } catch {
            if request == historyRequest { self.error = error.localizedDescription }
        }
    }

    func loadExamples(_ word: String) async {
        do {
            let saved = try await store.examples(word: word)
            examples[word] = saved
        } catch { self.error = error.localizedDescription }
    }

    func saveExample(word: String, context: LookupContext, meaning: String) async -> Bool {
        guard updating.insert(word).inserted else { return false }
        defer { updating.remove(word) }
        do {
            try await store.saveExample(word: word, context: context, meaning: meaning)
            favorites = try await store.favorites()
            examples[word] = try await store.examples(word: word)
            error = nil
            return true
        } catch {
            self.error = error.localizedDescription
            return false
        }
    }

    func restore(_ backup: NotebookBackup) async throws -> URL? {
        let rollback = try await store.restoreBackup(backup)
        onRestored?()
        examples.removeAll()
        review.removeAll()
        reviewStarted = false
        search = ""
        historySearch = ""
        await refresh()
        return rollback
    }

    func rate(_ word: String, _ action: ReviewAction) async -> String? {
        guard updating.insert(word).inserted else { return nil }
        defer { updating.remove(word) }
        do {
            let due = try await store.review(word: word, action: action)
            error = nil
            return due.map { "下次复习 " + $0.formatted(date: .abbreviated, time: .shortened) } ?? "已掌握，暂停复习"
        } catch {
            self.error = error.localizedDescription
            return nil
        }
    }

    func entry(for word: String, retry: Bool) async throws -> Entry? {
        if let saved = try await store.definition(for: word) { return saved }
        return try await dictionary?.notebookEntry(word, retry: retry).get()
    }

    func startReview() async {
        reviewStarted = false
        do {
            var cards: [ReviewCard] = []
            for word in try await store.reviewWords(limit: Int.max) {
                if cards.count == 3 { break }
                if let example = try await store.examples(word: word).first {
                    cards.append(ReviewCard(word: word, prompt: example.prompt, meaning: example.meaning,
                                            selected: example.context.selected))
                } else if let entry = try await entry(for: word, retry: true) {
                    let meaning = entry.translation.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !meaning.isEmpty && meaning.caseInsensitiveCompare(word) != .orderedSame {
                        cards.append(ReviewCard(word: word, prompt: meaning, meaning: "", source: entry.dictionary))
                    }
                }
            }
            review = cards
            reviewStarted = true
            error = nil
        } catch { self.error = error.localizedDescription }
    }

    func setFavorite(_ word: String, on: Bool, entry: Entry? = nil) async {
        guard updating.insert(word).inserted else { return }
        defer { updating.remove(word) }
        do {
            try await store.setFavorite(word: word, on: on, entry: entry)
            if !on {
                examples[word] = nil
            }
            favorites = try await store.favorites()
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }
}

struct ReviewCard: Identifiable {
    var id: String { word }
    let word: String
    let prompt: String
    let meaning: String
    var selected: String? = nil
    var source: String = ""
    var answer: String {
        if word.contains(" "), let selected, selected.caseInsensitiveCompare(word) != .orderedSame {
            return "\(selected) · \(word)"
        }
        return word
    }
}

private extension DictionaryStore {
    func notebookEntry(_ word: String, retry: Bool) async -> Result<Entry?, DictionaryError> {
        let result = await lookupAsync(word, retryOpening: retry)
        guard word.contains(" "), let phrase = lookupPhrase(word) else { return result }
        return .success(Entry(word: phrase.canonical, translation: phrase.gloss))
    }
}

@MainActor
final class NotebookWindow: NSObject, NSWindowDelegate {
    private let model: NotebookModel
    private let lookup: (String) -> Void
    private var window: NSWindow?

    init(model: NotebookModel, lookup: @escaping (String) -> Void) {
        self.model = model
        self.lookup = lookup
    }

    var isVisible: Bool { window?.isVisible == true }

    func show() {
        if window == nil {
            let view = NotebookView(model: model, lookup: lookup)
            let window = NSWindow(contentViewController: NSHostingController(rootView: view))
            window.title = "笔记本"
            window.styleMask = [.titled, .closable, .resizable, .miniaturizable]
            window.tabbingMode = .disallowed
            window.setContentSize(NSSize(width: 840, height: 560))
            window.contentMinSize = NSSize(width: 460, height: 345)
            window.isReleasedWhenClosed = false
            window.delegate = self
            window.center()
            self.window = window
        }
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
        refreshIfVisible()
    }

    func refreshIfVisible() {
        guard isVisible else { return }
        Task { await model.refresh() }
    }

    func windowWillClose(_ notification: Notification) {
        let closing = notification.object as? NSWindow
        if !NSApp.windows.contains(where: {
            $0 !== closing && ($0.isVisible || $0.isMiniaturized) && $0.styleMask.contains(.titled)
        }) {
            NSApp.setActivationPolicy(.accessory)
        }
    }
}

fileprivate enum NotebookPage: String, CaseIterable {
    case favorites = "收藏", history = "历史", statistics = "统计"
    var glyph: LexiconIcon.Glyph {
        switch self {
        case .favorites: .bookmark
        case .history: .history
        case .statistics: .chart
        }
    }
    var title: String {
        switch self {
        case .favorites: "收藏单词"
        case .history: "查词历史"
        case .statistics: "学习统计"
        }
    }
}

struct NotebookView: View {
    @ObservedObject var model: NotebookModel
    let lookup: (String) -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @FocusState private var searching: Bool
    @Namespace private var tabSelection
    @NotebookViewState private var reviewing = false
    @NotebookViewState private var revealed: Set<String> = []
    @NotebookViewState private var rated: [String: String] = [:]
    @NotebookViewState private var pendingRemoval: String?
    @NotebookViewState private var confirmsRemoval = false
    @NotebookViewState private var loadingReview = false
    @NotebookViewState private var exporting = false
    @NotebookViewState private var exportMessage: String?
    @NotebookViewState private var selection: Selection?

    private struct Selection: Equatable {
        let word: String
        var historyID: Int64? = nil
    }

    private var page: NotebookPage { model.page }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                heading
                Spacer(minLength: 0)
                if !reviewing {
                    Menu("数据") {
                        Button("导出收藏词书（TXT）…") { Task { await exportFavorites() } }
                            .disabled(model.favorites.isEmpty)
                        Divider()
                        Button("备份笔记本…") { Task { await transferBackup(restore: false) } }
                        Button("从备份恢复…") { Task { await transferBackup(restore: true) } }
                    }
                    .fixedSize()
                    .controlSize(.large)
                    .disabled(exporting || loadingReview || !model.updating.isEmpty)
                }
                reviewActions
            }
            HStack(spacing: 12) {
                navigation
                Spacer(minLength: 0)
                if page != .statistics && !reviewing {
                    searchField.frame(maxWidth: 260)
                }
            }
            if let error = model.error {
                HStack(spacing: 10) {
                    Image(systemName: "exclamationmark.circle").accessibilityHidden(true)
                    Text(error).frame(maxWidth: .infinity, alignment: .leading)
                    Button("重试") { Task { await model.refresh() } }
                }
                .padding(12)
                .lexiconGroup()
            }
            Group {
                if reviewing { reviewList }
                else {
                    switch page {
                    case .favorites, .history: wordWorkspace
                    case .statistics: statistics
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.22), value: reviewing)
        }
        .padding(20)
        .lexiconPage()
        .alert("笔记本数据", isPresented: Binding(get: { exportMessage != nil }, set: { if !$0 { exportMessage = nil } })) {
            Button("好") { exportMessage = nil }
        } message: {
            Text(exportMessage ?? "")
        }
        .confirmationDialog("移除收藏及该词的例句？", isPresented: $confirmsRemoval) {
            Button("移除收藏", role: .destructive) {
                if let word = pendingRemoval { Task { await model.setFavorite(word, on: false) } }
            }
        }
        .onChange(of: model.search) { _, _ in
            if page == .favorites { selection = nil }
        }
        .onChange(of: model.historySearch) { _, _ in
            if page == .history {
                selection = nil
                Task { await model.loadHistory() }
            }
        }
        .onChange(of: model.favorites) { _, favorites in
            if page == .favorites, let selection, !favorites.contains(selection.word) {
                self.selection = nil
            }
        }
    }

    private func transferBackup(restore: Bool) async {
        guard !exporting else { return }
        exporting = true
        defer { exporting = false }
        do {
            if restore {
                let panel = NSOpenPanel()
                panel.title = "从备份恢复"
                panel.allowedContentTypes = [.json]
                guard panel.runModal() == .OK, let url = panel.url else { return }
                let backup = try await NotebookBackup.read(from: url)
                let alert = NSAlert()
                alert.alertStyle = .warning
                alert.messageText = "替换当前笔记本？"
                alert.informativeText = "\(url.lastPathComponent)\n\(backup.summary)。\n将先自动备份当前数据，再用以上内容替换全部笔记本记录。"
                alert.addButton(withTitle: "取消")
                alert.addButton(withTitle: "替换并恢复")
                guard alert.runModal() == .alertSecondButtonReturn else { return }
                let rollback = try await model.restore(backup)
                selection = nil
                revealed = []
                rated = [:]
                exportMessage = "已恢复\(backup.summary)。" + (rollback.map { "\n原数据备份在 \($0.path)" } ?? "")
            } else {
                let panel = NSSavePanel()
                panel.allowedContentTypes = [.json]
                panel.nameFieldStringValue = "Englishwords-\(Int(Date.now.timeIntervalSince1970)).json"
                panel.message = "明文保存收藏、原句、历史和复习进度，不含服务密钥。请选择新文件名。"
                guard panel.runModal() == .OK, let url = panel.url else { return }
                try await model.store.exportBackup(to: url)
                exportMessage = "笔记本已备份至 \(url.path)"
            }
        } catch {
            exportMessage = "操作失败。\(error.localizedDescription)"
        }
    }

    private func exportFavorites() async {
        guard !exporting else { return }
        exporting = true
        defer { exporting = false }
        do {
            let book = try await model.favoriteWordbook()
            guard !book.words.isEmpty else {
                exportMessage = "收藏中没有可导出的英文单词。"
                return
            }
            let panel = NSSavePanel()
            panel.nameFieldStringValue = "Englishwords-收藏.txt"
            panel.allowedContentTypes = [.plainText]
            panel.message = "导出 \(book.words.count) 个单词，每行一个，可用于不背单词的「自制词书」。"
            guard panel.runModal() == .OK, let url = panel.url else { return }
            try await book.write(to: url)
            exportMessage = "已导出 \(book.words.count) 个单词。可在不背单词官网的「自制词书」中上传 \(url.lastPathComponent)。"
        } catch {
            exportMessage = "导出失败。\(error.localizedDescription)"
        }
    }

    private var reviewActions: some View {
        Button {
            if reviewing {
                reviewing = false
            } else {
                loadingReview = true
                Task {
                    defer { loadingReview = false }
                    await model.startReview()
                    revealed = []
                    rated = [:]
                    reviewing = model.reviewStarted
                }
            }
        } label: {
            Label(reviewing ? "返回笔记本" : "复习 3 个词", systemImage: reviewing ? "chevron.backward" : "rectangle.stack")
                .font(.system(size: 14, weight: .semibold))
                .frame(minHeight: 30)
        }
        .buttonStyle(.borderedProminent)
        .buttonBorderShape(.capsule)
        .controlSize(.large)
        .disabled(loadingReview || exporting || !model.updating.isEmpty)
    }

    private var reviewList: some View {
        Group {
            if model.review.isEmpty {
                empty(title: "暂时没有需要复习的词", message: "优先复习已到期的重点词和其他到期词，再补充近七天跨日主动查询、有释义或例句的词。", icon: "book")
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(model.review) { card in
                            if card.word != model.review.first?.word { Divider() }
                            VStack(alignment: .leading, spacing: 10) {
                                if !card.source.isEmpty {
                                    Text(verbatim: card.source).font(.caption).foregroundStyle(Lexicon.secondary)
                                }
                                Text(verbatim: card.prompt).font(.system(size: 16))
                                    .fixedSize(horizontal: false, vertical: true)
                                if revealed.contains(card.word) {
                                    Text(verbatim: card.answer).font(.headline).foregroundStyle(Lexicon.link)
                                    if !card.meaning.isEmpty { Text(card.meaning).foregroundStyle(Lexicon.secondary) }
                                    if let message = rated[card.word] {
                                        Text(message).foregroundStyle(Lexicon.secondary)
                                    } else {
                                        FlowLayout(spacing: 8) {
                                            feedback("认识", .known, card)
                                            feedback("模糊", .fuzzy, card)
                                            feedback("忘记", .forgotten, card)
                                            feedback("已掌握", .mastered, card)
                                        }
                                        .disabled(model.updating.contains(card.word))
                                    }
                                } else {
                                    Button("显示答案") { _ = revealed.insert(card.word) }
                                        .buttonStyle(.bordered)
                                        .controlSize(.large)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.vertical, 14)
                        }
                    }
                    .padding(.horizontal, 18)
                }
                .scrollBounceBehavior(.basedOnSize)
                .lexiconGroup()
            }
        }
    }

    private func feedback(_ title: String, _ action: ReviewAction, _ card: ReviewCard) -> some View {
        Button(title) {
            Task { rated[card.word] = await model.rate(card.word, action) }
        }.buttonStyle(.bordered)
    }

    private func highlightedSentence(_ example: FavoriteExample) -> Text {
        let context = example.context
        guard let range = Range(context.range, in: context.sentence) else { return Text(context.sentence) }
        return Text(String(context.sentence[..<range.lowerBound])) +
            Text(String(context.sentence[range])).bold().foregroundColor(Lexicon.link) +
            Text(String(context.sentence[range.upperBound...]))
    }

    private func exampleRows(_ examples: [FavoriteExample]) -> some View {
        ForEach(Array(examples.enumerated()), id: \.offset) { _, example in
            VStack(alignment: .leading, spacing: 5) {
                Text(example.meaning)
                highlightedSentence(example)
                    .foregroundStyle(Lexicon.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if let video = example.context.video, let launchVideo = model.launchVideo {
                    Button("返回视频时间点") { launchVideo(video) }
                        .buttonStyle(.link)
                }
            }
            .font(.system(size: 14))
        }
    }

    private var heading: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(reviewing ? "单词复习" : page.title)
                .font(.system(size: 30, weight: .bold))
                .foregroundStyle(Lexicon.ink)
                .accessibilityAddTraits(.isHeader)
            if model.didLoad {
                Group {
                    if reviewing {
                        if !model.review.isEmpty {
                            Text("已复习 \(rated.count) / \(model.review.count) 项")
                        }
                    } else {
                        switch page {
                        case .favorites: Text("已收藏 \(model.favorites.count) 项")
                        case .history: Text("已显示 \(model.history.count) 条记录")
                        case .statistics: Text("累计查词 \(model.stats?.total ?? 0) 次")
                        }
                    }
                }
                .font(.system(size: 13).monospacedDigit())
                .foregroundStyle(Lexicon.secondary)
            }
        }
        .fixedSize(horizontal: true, vertical: true)
    }

    private var navigation: some View {
        HStack(spacing: 2) {
            ForEach(NotebookPage.allCases, id: \.self) { item in
                let selected = page == item && !reviewing
                Button {
                    guard !selected || reviewing else { return }
                    withAnimation(reduceMotion ? nil : .easeOut(duration: 0.22)) {
                        reviewing = false
                        if page != item { selection = nil }
                        model.page = item
                    }
                } label: {
                    HStack(spacing: 5) {
                        LexiconIcon(item.glyph, size: 14)
                        Text(item.rawValue)
                    }
                    .font(.system(.callout, weight: .semibold))
                    .foregroundStyle(selected ? Lexicon.link : Lexicon.secondary)
                    .padding(.horizontal, 10)
                    .frame(minHeight: 40)
                    .background {
                        if selected {
                            Capsule().fill(Lexicon.selected)
                                .matchedGeometryEffect(id: "selected", in: tabSelection)
                        }
                    }
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .fixedSize()
        .padding(3)
        .lexiconGlass(in: Capsule())
        .accessibilityElement(children: .contain)
        .accessibilityLabel("笔记本分类")
    }

    private var searchField: some View {
        let query = page == .history ? $model.historySearch : $model.search
        let title = page == .history ? "搜索历史单词或来源" : "搜索收藏单词"
        return HStack(spacing: 8) {
            LexiconIcon(.search, size: 16).foregroundStyle(Lexicon.secondary)
            TextField(title, text: query)
                .textFieldStyle(.plain)
                .accessibilityLabel(title)
                .focused($searching)
                .focusEffectDisabled()
            if !query.wrappedValue.isEmpty {
                Button {
                    query.wrappedValue = ""
                    searching = true
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(Lexicon.secondary)
                        .frame(width: 36, height: 40)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("清除搜索")
            }
        }
        .font(.system(size: 14))
        .padding(.leading, 12)
        .padding(.trailing, query.wrappedValue.isEmpty ? 12 : 2)
        .frame(height: 40)
        .background(Lexicon.surface, in: Capsule())
        .overlay(Capsule().strokeBorder(searching ? Lexicon.focus : Lexicon.edge,
                                         lineWidth: searching ? 2 : 1).allowsHitTesting(false))
    }

    private var wordWorkspace: some View {
        GeometryReader { geometry in
            let narrow = geometry.size.width < 620
            let showingDetail = narrow && selection != nil
            HStack(spacing: 0) {
                ZStack {
                    Group {
                        if page == .favorites { favoriteList }
                        else { historyList }
                    }
                    .opacity(showingDetail ? 0 : 1)
                    .allowsHitTesting(!showingDetail)
                    .accessibilityHidden(showingDetail)
                    .disabled(showingDetail)

                    // 窄窗保留词表实例，返回详情前的滚动位置。
                    if showingDetail, let selection {
                        wordDetail(selection, showsBack: true)
                            .transition(.opacity)
                    }
                }
                .frame(width: narrow ? nil : min(geometry.size.width * 0.4, 310))
                if !narrow {
                    Rectangle().fill(Lexicon.hairline).frame(width: 1)
                        .accessibilityHidden(true)
                    if let selection {
                        wordDetail(selection, showsBack: false)
                    } else {
                        Text("选择单词查看详情")
                            .font(.system(size: 15))
                            .foregroundStyle(Lexicon.secondary)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .clipShape(RoundedRectangle(cornerRadius: 16))
            .lexiconGroup()
            .animation(reduceMotion ? nil : .easeOut(duration: 0.22), value: showingDetail)
        }
    }

    @ViewBuilder private var favoriteList: some View {
        let query = model.search.trimmingCharacters(in: .whitespacesAndNewlines)
        let words = model.favorites.filter { query.isEmpty || $0.localizedCaseInsensitiveContains(query) }
        if words.isEmpty {
            emptyState(title: query.isEmpty ? "还没有收藏单词" : "找不到匹配的收藏",
                       message: query.isEmpty ? "在查词面板点一下书签，单词就会出现在这里。" : "试试更短的拼写，或清除搜索。",
                       icon: query.isEmpty ? "bookmark" : "magnifyingglass")
        } else {
            List(words, id: \.self) { word in
                wordRow(Selection(word: word))
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
        }
    }

    @ViewBuilder private var historyList: some View {
        if model.history.isEmpty {
            if model.loadingHistory { ProgressView("正在读取历史") }
            else if !model.historySearch.isEmpty {
                emptyState(title: "找不到匹配的历史记录", message: "试试更短的拼写，或清除搜索。", icon: "magnifyingglass")
            } else {
                emptyState(title: "还没有查词记录", message: "查过的单词会按时间出现在这里。", icon: "clock")
            }
        } else {
            List {
                ForEach(model.history) { row in
                    wordRow(Selection(word: row.word, historyID: row.id),
                            summary: "\(row.source) · \(row.date.formatted(date: .abbreviated, time: .shortened))")
                }
                if model.moreHistory {
                    Button("加载更多") { Task { await model.loadHistory(append: true) } }
                        .disabled(model.loadingHistory)
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
        }
    }

    private func wordRow(_ item: Selection, summary: String? = nil) -> some View {
        let selected = selection == item
        return Button {
            selection = item
        } label: {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: item.word)
                        .font(.system(size: 17, weight: .semibold))
                        .lineLimit(1)
                    if let summary {
                        Text(summary)
                            .font(.system(size: 13))
                            .foregroundStyle(Lexicon.secondary)
                    }
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.right")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Lexicon.link)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 14)
            .frame(minHeight: 48)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .help("查看 \(item.word)")
        .listRowInsets(EdgeInsets(top: 0, leading: 0, bottom: 0, trailing: 0))
        .listRowBackground(selected ? Lexicon.selected : Lexicon.surface)
    }

    private func wordDetail(_ item: Selection, showsBack: Bool) -> some View {
        NotebookWordDetail(model: model, word: item.word, favorite: page == .favorites,
                           back: showsBack ? { selection = nil } : nil,
                           lookup: { lookup(item.word) },
                           remove: { removeFavorite(item.word) }) { examples in
            exampleRows(examples)
        }
        .id(item.word)
    }

    private func removeFavorite(_ word: String) {
        Task {
            await model.loadExamples(word)
            guard let examples = model.examples[word] else { return }
            if examples.isEmpty {
                await model.setFavorite(word, on: false)
            } else {
                pendingRemoval = word
                confirmsRemoval = true
            }
        }
    }

    private func wordButton(_ word: String) -> some View {
        Button { lookup(word) } label: {
            Text(verbatim: word)
                .font(.system(size: 18, weight: .semibold))
                .frame(maxWidth: .infinity, minHeight: 40, alignment: .leading)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("查询 \(word)")
    }

    @ViewBuilder
    private var statistics: some View {
        if let stats = model.stats {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    VStack(alignment: .leading, spacing: 12) {
                        HStack(alignment: .firstTextBaseline) {
                            Text("最近七天").font(.system(size: 17, weight: .semibold))
                            Spacer()
                            Text("合计 \(stats.daily.reduce(0) { $0 + $1.count }) 次").font(.callout.monospacedDigit())
                                .foregroundStyle(Lexicon.secondary)
                        }
                        HStack(alignment: .bottom, spacing: 8) {
                            let highest = max(1, stats.daily.map(\.count).max() ?? 0)
                            ForEach(stats.daily, id: \.date) { day in
                                let today = Calendar.current.isDateInToday(day.date)
                                VStack(spacing: 7) {
                                    Text(day.count.formatted()).font(.callout.monospacedDigit())
                                    ZStack(alignment: .bottom) {
                                        Capsule().fill(Lexicon.subtle)
                                        if day.count > 0 {
                                            Capsule().fill(Lexicon.accent.opacity(today ? 1 : 0.7))
                                                .frame(height: max(2, 66 * CGFloat(day.count) / CGFloat(highest)))
                                        }
                                    }
                                    .frame(width: 18, height: 66)
                                    Text(today ? "今天" : day.date.formatted(.dateTime.day()))
                                        .font(.callout.weight(today ? .semibold : .regular).monospacedDigit())
                                        .foregroundStyle(today ? Lexicon.link : Lexicon.secondary)
                                }
                                .frame(maxWidth: .infinity)
                                .accessibilityElement(children: .ignore)
                                .accessibilityLabel(day.date.formatted(date: .abbreviated, time: .omitted))
                                .accessibilityValue("\(day.count) 次")
                            }
                        }
                    }
                    .padding(18)
                    .lexiconGroup()
                    VStack(alignment: .leading, spacing: 0) {
                        Text("常查单词").font(.system(size: 17, weight: .semibold)).padding(.bottom, 8)
                        if stats.frequent.isEmpty {
                            Text("查询后会在这里显示常查单词。").foregroundStyle(Lexicon.secondary)
                        }
                        ForEach(stats.frequent, id: \.word) { item in
                            Divider()
                            HStack(spacing: 12) {
                                wordButton(item.word)
                                Text("\(item.count) 次").font(.callout.monospacedDigit())
                                    .foregroundStyle(Lexicon.secondary)
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(18)
                    .lexiconGroup()
                }
                .padding(2)
            }
        } else {
            empty(title: "暂时无法读取统计", message: "可以重新加载笔记本。", icon: "chart.bar")
        }
    }

    private func empty(title: String, message: String, icon: String) -> some View {
        emptyState(title: title, message: message, icon: icon).lexiconGroup()
    }

    private func emptyState(title: String, message: String, icon: String) -> some View {
        Group {
            if !model.didLoad && model.error == nil {
                ProgressView("正在读取笔记本")
            } else {
                VStack(spacing: 8) {
                    Image(systemName: model.error == nil ? icon : "exclamationmark.circle")
                        .font(.system(size: 23, weight: .medium))
                        .foregroundStyle(Lexicon.link)
                        .frame(width: 48, height: 48)
                        .background(Lexicon.selected, in: Circle())
                        .accessibilityHidden(true)
                    Text(model.error == nil ? title : "笔记本数据读取失败")
                        .font(.system(size: 17, weight: .semibold))
                    if model.error == nil {
                        Text(message).font(.system(size: 13)).foregroundStyle(Lexicon.secondary)
                    }
                }
                .multilineTextAlignment(.center)
                .padding(.horizontal, 16)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// 详情只读取当前选中的词条和原句，切换列表行时取消旧视图的加载任务。
private struct NotebookWordDetail<Examples: View>: View {
    @ObservedObject var model: NotebookModel
    let word: String
    let favorite: Bool
    let back: (() -> Void)?
    let lookup: () -> Void
    let remove: () -> Void
    @ViewBuilder let examples: ([FavoriteExample]) -> Examples
    @NotebookViewState private var entry: Entry?
    @NotebookViewState private var loading = true
    @NotebookViewState private var lookupFailed = false
    @NotebookViewState private var attempt = 0
    @FocusState private var backFocused: Bool

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                if let back {
                    Button(action: back) {
                        Label("返回词表", systemImage: "chevron.backward")
                    }
                    .focused($backFocused)
                    .keyboardShortcut(.cancelAction)
                }
                HStack(alignment: .top, spacing: 8) {
                    VStack(alignment: .leading, spacing: 5) {
                        Text(verbatim: word)
                            .font(.system(size: 34, weight: .semibold))
                            .accessibilityAddTraits(.isHeader)
                        if let entry, !entry.phonetic.isEmpty {
                            Text(ResultView.displayPhonetic(entry.phonetic))
                                .font(.system(size: 15)).foregroundStyle(Lexicon.secondary)
                        }
                    }
                    Spacer(minLength: 0)
                    if favorite {
                        Button(role: .destructive, action: remove) {
                            LexiconIcon(.trash, size: 16).foregroundStyle(Lexicon.secondary)
                        }
                        .buttonStyle(LexiconIconButtonStyle())
                        .help("移除收藏")
                        .accessibilityLabel("移除 \(word) 的收藏")
                        .disabled(model.updating.contains(word))
                    }
                }
                Divider()
                if let entry, !entry.translation.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    if !entry.dictionary.isEmpty {
                        Text(verbatim: entry.dictionary).font(.callout).foregroundStyle(Lexicon.secondary)
                    }
                    Text(verbatim: entry.translation).font(.system(size: 15))
                        .lineSpacing(4)
                        .textSelection(.enabled)
                } else if loading {
                    ProgressView("正在读取释义")
                } else {
                    Text(lookupFailed ? "暂时无法读取词库" : "内置词库暂无这个词的释义")
                        .foregroundStyle(Lexicon.secondary)
                    Button("重试") { attempt += 1 }
                }
                if favorite, let saved = model.examples[word], !saved.isEmpty {
                    Divider()
                    Text("收藏的原句").font(.system(size: 17, weight: .semibold))
                        .accessibilityAddTraits(.isHeader)
                    examples(saved)
                }
                Button("在查词面板打开", action: lookup)
                    .buttonStyle(.bordered)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .foregroundStyle(Lexicon.ink)
            .padding(22)
        }
        .scrollBounceBehavior(.basedOnSize)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Lexicon.surface)
        .onAppear { backFocused = back != nil }
        .task(id: attempt) {
            loading = true
            do {
                let value = try await model.entry(for: word, retry: attempt > 0)
                guard !Task.isCancelled else { return }
                entry = value
                lookupFailed = false
            } catch {
                guard !Task.isCancelled else { return }
                entry = nil
                lookupFailed = true
            }
            loading = false
            if favorite, !Task.isCancelled { await model.loadExamples(word) }
        }
    }
}

struct NotebookStar: View {
    @ObservedObject var model: NotebookModel
    let word: String
    var entry: Entry? = nil

    var body: some View {
        let isFavorite = model.favorites.contains(word)
        let item = word.contains(" ") ? "短语" : "单词"
        let label = isFavorite ? "取消收藏\(item)" : "收藏\(item)"
        Button {
            Task {
                if isFavorite {
                    await model.loadExamples(word)
                    guard let saved = model.examples[word] else { return }
                    if !saved.isEmpty {
                        let alert = NSAlert()
                        alert.messageText = "移除收藏及该词的例句？"
                        alert.addButton(withTitle: "移除")
                        alert.addButton(withTitle: "取消")
                        guard alert.runModal() == .alertFirstButtonReturn else { return }
                    }
                }
                await model.setFavorite(word, on: !isFavorite, entry: entry)
            }
        } label: {
            LexiconIcon(isFavorite ? .bookmarked : .bookmark, size: 16)
        }
        .buttonStyle(LexiconIconButtonStyle(active: isFavorite))
        .accessibilityLabel(label)
        .help(model.error ?? label)
        .disabled(model.updating.contains(word))
    }
}
