set -euo pipefail
mkdir -p release-assets
names=(
  "Englishwords-${VERSION}-universal.dmg"
  "Englishwords-${VERSION}-universal.dmg.sha256"
  "Englishwords-${VERSION}-universal.pkg"
  "Englishwords-${VERSION}-universal.pkg.sha256"
  "Englishwords-${VERSION}-win-x64.zip"
  "Englishwords-${VERSION}-win-x64.zip.sha256"
)
for name in "${names[@]}"; do
  found="$(find artifacts -type f -name "$name")"
  count="$(printf '%s\n' "$found" | sed '/^$/d' | wc -l | tr -d ' ')"
  if [ "$count" -ne 1 ]; then
    echo "::error::期望恰好 1 个 ${name}，实际 ${count} 个。"
    find artifacts -type f -print
    exit 1
  fi
  cp "$found" "release-assets/${name}"
  test -s "release-assets/${name}"
done
(
  cd release-assets
  sha256sum -c "Englishwords-${VERSION}-universal.dmg.sha256"
  sha256sum -c "Englishwords-${VERSION}-universal.pkg.sha256"
  sha256sum -c "Englishwords-${VERSION}-win-x64.zip.sha256"
)
ls -lh release-assets
