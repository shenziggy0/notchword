import os
from pathlib import Path
import tempfile

import acceptance as test


def main():
    test.check_test_repository()
    test.SCRIPTS = test.SCRIPTS / "relaxed"
    version = f"92.{os.environ['GITHUB_RUN_ID']}.{os.environ['GITHUB_RUN_ATTEMPT']}"
    tag = f"v{version}"
    commit = test.git("rev-parse", "HEAD")
    assert f"## [{version}]" not in (test.ROOT / "CHANGELOG.md").read_text(encoding="utf-8")
    assert not test.observed_ref(tag) and test.release_state(tag) is None
    test.set_tag(tag, commit)
    env = os.environ | {"TAG": tag, "VERSION": version, "BUILD_COMMIT": commit}
    with tempfile.TemporaryDirectory() as directory:
        work = Path(directory)
        outputs = work / "version.txt"
        resolver_env = env | {"REF_TYPE": "tag", "REF_NAME": tag, "GITHUB_OUTPUT": str(outputs)}
        test.command("bash", str(test.SCRIPTS / "resolve-version.sh"), env=resolver_env)
        assert outputs.read_text().splitlines() == [f"tag={tag}", f"version={version}", f"commit={commit}"]
        initial = test.stage(work, env, "initial")
        assert not (work / "artifacts/release-notes").exists()
        stdout, _ = test.attach(work, env)
        assert f"创建 Release {tag} 草稿" in stdout
        created = test.expect_assets(tag, initial, "")
        print(f"{tag} 缺少版本日志和说明 artifact，创建了空白草稿及 6 个附件。", flush=True)
        manual = "人工填写的发布说明。"
        test.gh("release", "edit", tag, "--notes", manual)
        replacements = test.stage(work, env, "replacement")
        stdout, _ = test.attach(work, env)
        assert f"更新 Release {tag} 草稿" in stdout
        updated = test.expect_assets(tag, replacements, manual)
        assert created["id"] == updated["id"]
        assert all(created["assets"][name][0] != updated["assets"][name][0] for name in replacements)
        print(f"{tag} 替换了 6 个附件，保留人工正文，Release 仍为草稿。", flush=True)


if __name__ == "__main__":
    main()
