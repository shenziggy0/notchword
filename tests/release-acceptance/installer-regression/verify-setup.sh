#!/bin/bash
set -euo pipefail

[[ "${GITHUB_ACTIONS:-}" == true && "${RUNNER_ENVIRONMENT:-}" == github-hosted ]]
[[ "${RUNNER_OS:-}" == macOS && "$GITHUB_REPOSITORY" == shenziggy0/englishwords-rfc0012-e2e-* ]]
app=/Applications/Englishwords.app
domain=io.github.shenziggy0.notchword
marker="/private/var/db/$domain.install-id"
version=0.5.5
name="Englishwords-$version-universal"
work="$(mktemp -d)"
original="$work/original"
new="$work/new"
mkdir -p "$original" "$new" build
cleanup() {
  pkill -x Englishwords || true
  hdiutil detach "$original" >/dev/null 2>&1 || true
  hdiutil detach "$new" >/dev/null 2>&1 || true
}
trap cleanup EXIT

test ! -e "$app"
test ! -e "$marker"
cd "$work"
base="https://github.com/shenziggy0/notchword/releases/download/v$version"
curl -fsSLo "$name.dmg" --retry 3 "$base/$name.dmg"
curl -fsSLo "$name.dmg.sha256" --retry 3 "$base/$name.dmg.sha256"
shasum -a 256 -c "$name.dmg.sha256"
cd "$GITHUB_WORKSPACE/installer-regression"

hdiutil attach -readonly -nobrowse -noautoopen -mountpoint "$original" "$work/$name.dmg" >/dev/null
ditto "$original/Englishwords.app" build/Englishwords.app
hdiutil detach "$original" >/dev/null
VERSION="$version" bash ./package.sh

hdiutil attach -readonly -nobrowse -noautoopen -mountpoint "$new" "build/dist/$name.dmg" >/dev/null
test ! -e "$new/Englishwords.app"
test ! -e "$new/Applications"
cmp "$new/$name.pkg" "build/dist/$name.pkg"

await_reset() {
  local expected=$1
  local saved
  open "$app"
  for (( attempt=1; attempt<=25; attempt++ )); do
    saved="$(defaults read "$domain" permissions.lastResetInstallID 2>/dev/null || true)"
    if [[ "$saved" == "$expected" ]]; then return 0; fi
    sleep 1
  done
  printf '未记录本次重置。期望标记 %s，实际 %s\n' "$expected" "$saved" >&2
  if [[ -f "$HOME/Library/Logs/Englishwords/app.log" ]]; then
    rg -n '权限|授权|重置' "$HOME/Library/Logs/Englishwords/app.log" | tail -20 || true
  fi
  return 1
}

sudo installer -pkg "$new/$name.pkg" -target /
pkgutil --pkg-info "$domain.installer"
first="$(tr '[:lower:]' '[:upper:]' < "$marker")"
await_reset "$first"
printf '由 DMG 内的 PKG 安装，首次启动执行系统权限重置并记录安装标记。\n'

pkill -x Englishwords
for (( attempt=1; attempt<=20; attempt++ )); do
  if ! pgrep -x Englishwords >/dev/null; then break; fi
  sleep 1
done
! pgrep -x Englishwords >/dev/null
sudo installer -pkg "build/dist/$name.pkg" -target /
second="$(tr '[:lower:]' '[:upper:]' < "$marker")"
[[ "$first" != "$second" ]]
await_reset "$second"
printf '直接用同一份 PKG 覆盖重装，首次启动再次成功重置。\n'
