# 发布与安装器验收

本目录保留三套可独立运行的 GitHub Actions 验收。目录内的 `.github` 是测试仓库的配置，导出后放在测试仓库根目录。发版脚本使用当时的快照，以便复现两个版本的发布规则。修改正式发版流程后，要验证新行为，可将相应步骤同步到测试副本再运行。

| 工作流 | 验证内容 |
| --- | --- |
| `acceptance.yml` | 按 v0.5.4 规则从真实提交提取发布说明。用轻量和附注标签创建、更新草稿，并在标签移动或删除后检查附件是否保持原值。 |
| `draft-without-notes.yml` | 按 v0.5.5 规则创建空正文草稿，人工填写说明后替换六个附件并核对摘要。 |
| `installer-permissions.yml` | 在 GitHub 托管的 macOS 虚拟机下载 v0.5.5 的 DMG 并核对 SHA-256。用其中的应用重建安装包，分别从 DMG 安装和用 PKG 覆盖重装，检查两次首次启动是否记录了各自的权限重置标记。 |

## 复跑

从 Englishwords 主仓库根目录运行以下命令。需要已登录的 GitHub CLI，以及在 `shenziggy0` 下创建私有仓库并推送 Actions 工作流的权限。验收会在该私有仓库创建真实标签、草稿和附件。各次运行使用不同版本号，可在同一测试仓库重复触发。

```bash
repo="shenziggy0/englishwords-rfc0012-e2e-$(date +%s)"
work="$(mktemp -d)"
git archive HEAD:tests/release-acceptance | tar -x -C "$work"
git -C "$work" init -b main
git -C "$work" add .
git -C "$work" commit -m "导入 Englishwords 发布验收"
gh repo create "$repo" --private --source "$work" --remote origin --push

gh workflow run acceptance.yml -R "$repo" --ref main
gh workflow run draft-without-notes.yml -R "$repo" --ref main
gh workflow run installer-permissions.yml -R "$repo" --ref main
gh run list -R "$repo" --branch main
```

用 `gh run view 运行编号 -R "$repo" --log` 查看结果。首次发布的标签验收在 runner 内创建两个本地提交，用来验证标签移动。空白草稿验收独立使用另一组版本号。[2026-11-25 的原始验收结果](../../docs/acceptance/rfc0012.md)
