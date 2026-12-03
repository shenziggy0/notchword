import AppKit

@MainActor
final class ReleaseUpdateMenu: NSObject {
    let item = NSMenuItem(title: "检查更新…", action: nil, keyEquivalent: "")
    private var schedule: Task<Void, Never>?
    private var check: Task<Void, Never>?
    private var showResult = false
    private var available: ReleaseVersion?

    override init() {
        super.init()
        item.target = self
        item.action = #selector(checkNow)
        schedule = Task { [weak self] in
            while !Task.isCancelled {
                self?.startCheck()
                do { try await Task.sleep(for: .seconds(86400)) } catch { return }
            }
        }
    }

    func stop() {
        schedule?.cancel()
        check?.cancel()
    }

    @objc private func checkNow() {
        showResult = true
        startCheck()
    }

    private func startCheck() {
        guard check == nil else { return }
        item.title = "正在检查更新…"
        check = Task {
            defer {
                check = nil
                showResult = false
                item.title = available.map { "发现新版本 \($0.text)…" } ?? "检查更新…"
            }
            guard let text = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
                  let installed = ReleaseVersion(text) else {
                if showResult { present("无法检查更新", "当前构建缺少有效版本号。") }
                return
            }
            do {
                let latest = try await MacRelease.latestVersion()
                guard !Task.isCancelled else { return }
                available = installed < latest ? latest : nil
                if showResult {
                    if let available {
                        present("发现新版本 \(available.text)", "当前版本为 \(text)。可前往发布页下载安装包。", release: available)
                    } else {
                        present("已是最新版本", "当前 Mac 版本为 \(text)。")
                    }
                }
            } catch {
                if showResult && !Task.isCancelled {
                    present("暂时无法检查更新", "未能获取 Mac 发布信息，请稍后重试。")
                }
            }
        }
    }

    private func present(_ title: String, _ detail: String, release: ReleaseVersion? = nil) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = detail
        if release != nil { alert.addButton(withTitle: "打开发布页") }
        alert.addButton(withTitle: release == nil ? "好" : "稍后")
        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertFirstButtonReturn, let release {
            NSWorkspace.shared.open(URL(string: "https://github.com/shenziggy0/notchword/releases/tag/v\(release.text)")!)
        }
    }
}
