set -euo pipefail

if [ "$REF_TYPE" = "tag" ]; then
  RAW_TAG="$REF_NAME"
else
  echo "::error::本次工作流必须从 tag 运行（当前 Use workflow from 选中的是 ${REF_TYPE} '${REF_NAME}'）。请推送形如 v1.2.3 的 tag，并在 Run workflow 时选择该 tag。不会回退到最近的 v* tag，也不会猜测版本号。"
  exit 1
fi

if [[ ! "$RAW_TAG" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  echo "::error::请使用 v主.次.修订 格式的版本 tag，当前为 '${RAW_TAG}'。"
  exit 1
fi
VERSION="${RAW_TAG#v}"

HEAD_COMMIT=$(git rev-parse HEAD)
if ! TAG_COMMIT=$(git rev-parse -q --verify "refs/tags/${RAW_TAG}^{commit}"); then
  echo "::error::无法解析 tag '${RAW_TAG}'，不能确认它指向哪个提交。"
  exit 1
fi

if [ "$TAG_COMMIT" != "$HEAD_COMMIT" ]; then
  echo "::error::本次运行的提交 $HEAD_COMMIT 与 tag $RAW_TAG 的当前提交 $TAG_COMMIT 不一致，请从该 tag 重新启动 Package。"
  exit 1
fi
echo "Version: ${VERSION} (tag: ${RAW_TAG}, commit: ${TAG_COMMIT})"
{
  echo "tag=${RAW_TAG}"
  echo "version=${VERSION}"
  echo "commit=${TAG_COMMIT}"
} >> "$GITHUB_OUTPUT"
