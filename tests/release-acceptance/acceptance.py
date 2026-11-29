from hashlib import sha256
import json
import os
from pathlib import Path
import subprocess
import tempfile
import time
from zipfile import ZipFile

ROOT = Path(__file__).resolve().parent
SCRIPTS = ROOT / ".github/scripts"
REPO = os.environ["GH_REPO"]
ROWS = []


def command(*args, cwd=ROOT, env=None, expected=0):
    result = subprocess.run(args, cwd=cwd, env=env, capture_output=True, text=True,
                            encoding="utf-8", errors="replace", timeout=75)
    assert result.returncode == expected, (args[:3], result.returncode, result.stdout, result.stderr)
    return result.stdout, result.stderr


def git(*args):
    return command("git", *args)[0].strip()


def gh(*args):
    return command("gh", *args)[0]


def github_json(path):
    return json.loads(gh("api", f"repos/{REPO}{path}"))


def check_test_repository():
    repo = github_json("")
    if os.environ.get("GITHUB_ACTIONS") != "true" or os.environ.get("GITHUB_REPOSITORY") != REPO:
        raise SystemExit("请在私有验收仓库的 GitHub Actions 中运行。")
    if not REPO.startswith("shenziggy0/englishwords-rfc0012-e2e-") or not repo["private"]:
        raise SystemExit("仅允许写入指定前缀的私有验收仓库。")
    assert repo["private"] and repo["full_name"].lower() == REPO.lower(), repo["full_name"]
    assert git("remote", "get-url", "origin") in {
        f"https://github.com/{REPO}", f"https://github.com/{REPO}.git",
    }



def observed_ref(tag):
    return git("ls-remote", "--refs", "origin", f"refs/tags/{tag}").split()


def set_tag(tag, commit, annotated=False):
    if annotated:
        git("-c", "user.name=RFC 0012 验收", "-c", "user.email=rfc0012-test@users.noreply.github.com",
            "-c", "tag.gpgSign=false", "tag", "-a", "-f", tag, commit, "-m", "附注标签验收")
    else:
        git("tag", "-f", tag, commit)
    ref = f"refs/tags/{tag}"
    git("push", "--force", "origin", f"{ref}:{ref}")
    remote = observed_ref(tag)
    assert remote == [git("rev-parse", ref), ref], remote
    data = github_json(f"/git/ref/tags/{tag}")
    assert data["object"]["type"] == ("tag" if annotated else "commit"), data
    if annotated:
        data = github_json(f"/git/tags/{data['object']['sha']}")
    assert data["object"]["sha"] == commit, data


def delete_tag(tag):
    git("push", "origin", "--delete", f"refs/tags/{tag}")
    assert observed_ref(tag) == []
    _, error = command("gh", "api", f"repos/{REPO}/git/ref/tags/{tag}", expected=1)
    assert "HTTP 404" in error, error


def make_assets(case_dir, version, generation):
    fixture = f"RFC 0012 fixture {version} {generation}\n".encode()
    expected = {}
    files = {
        "macos": [f"Englishwords-{version}-universal.dmg", f"Englishwords-{version}-universal.pkg"],
        "windows": [f"Englishwords-{version}-win-x64.zip"],
    }
    for platform, names in files.items():
        artifact_dir = case_dir / "artifacts" / platform
        artifact_dir.mkdir(parents=True, exist_ok=True)
        for name in names:
            payload = artifact_dir / name
            if name.endswith(".zip"):
                with ZipFile(payload, "w") as archive:
                    archive.writestr("acceptance-fixture.txt", fixture)
            else:
                payload.write_bytes(fixture + name.encode())
            digest = sha256(payload.read_bytes()).hexdigest()
            checksum = artifact_dir / f"{name}.sha256"
            checksum.write_text(f"{digest}  {name}\n")
            for item in (payload, checksum):
                expected[item.name] = "sha256:" + sha256(item.read_bytes()).hexdigest()
    return expected


def release_state(tag):
    matches = [release for release in github_json("/releases?per_page=100") if release["tag_name"] == tag]
    assert len(matches) <= 1, f"{tag} 出现重复 Release"
    if not matches:
        return None
    release, = matches
    assets = github_json(f"/releases/{release['id']}/assets?per_page=100")
    return {
        "id": release["id"],
        "draft": release["draft"],
        "body": release["body"],
        "assets": {asset["name"]: (asset["id"], asset.get("digest")) for asset in assets},
    }


def expect_assets(tag, expected, body):
    for _ in range(8):
        state = release_state(tag)
        if state and {name: value[1] for name, value in state["assets"].items()} == expected:
            assert state["draft"] and (state["body"] or "").rstrip("\n") == body.rstrip("\n"), state
            return state
        time.sleep(2)
    raise AssertionError((tag, "附件名称或摘要不符", state, expected))


def stage(case_dir, env, generation):
    expected = make_assets(case_dir, env["VERSION"], generation)
    command("bash", str(SCRIPTS / "stage-assets.sh"), cwd=case_dir, env=env)
    return expected


def attach(case_dir, env, expected=0):
    return command("bash", str(SCRIPTS / "attach-assets.sh"), cwd=case_dir, env=env, expected=expected)


def case(version, annotated=False, operation=None, existing=False):
    tag = f"v{version}"
    build_commit = git("rev-parse", "HEAD^")
    moved_commit = git("rev-parse", "HEAD")
    env = os.environ | {"TAG": tag, "VERSION": version, "BUILD_COMMIT": build_commit}
    assert not observed_ref(tag) and release_state(tag) is None, f"{tag} 已被使用"
    set_tag(tag, build_commit, annotated)
    with tempfile.TemporaryDirectory(prefix="rfc0012-case-") as folder:
        case_dir = Path(folder)
        notes_path = case_dir / "artifacts/release-notes/release-notes.md"
        notes_path.parent.mkdir(parents=True)
        notes = command("bash", str(SCRIPTS / "release-notes.sh"), version, build_commit)[0]
        assert notes.strip() == f"- 验收发布说明 {version}。", notes
        notes_path.write_text(notes, encoding="utf-8")
        initial_assets = stage(case_dir, env, "initial")
        assert release_state(tag) is None
        before = None
        if operation is None or existing:
            stdout, _ = attach(case_dir, env)
            assert f"创建 Release {tag} 草稿" in stdout, stdout
            before = expect_assets(tag, initial_assets, notes.strip())
            assert len(before["assets"]) == 6
            original_body = f"维护者手动编辑的正文 {version}。"
            gh("release", "edit", tag, "--notes", original_body)
            before = expect_assets(tag, initial_assets, original_body)

        if operation is None:
            changed_assets = stage(case_dir, env, "replacement")
            assert all(changed_assets[name] != initial_assets[name] for name in initial_assets)
            stdout, _ = attach(case_dir, env)
            assert f"更新 Release {tag} 草稿" in stdout, stdout
            after = expect_assets(tag, changed_assets, original_body)
            assert before["id"] == after["id"]
            assert all(before["assets"][name][0] != after["assets"][name][0] for name in initial_assets)
            return f"{tag} {'附注标签' if annotated else '轻量标签'}：新建草稿和替换 6 个附件均成功，保留人工正文。"

        if existing:
            stage(case_dir, env, "must-not-upload")
        if operation == "move":
            set_tag(tag, moved_commit, annotated)
        else:
            delete_tag(tag)

        stdout, stderr = attach(case_dir, env, expected=1)
        expected_path = f"更新 Release {tag} 草稿" if existing else f"创建 Release {tag} 草稿"
        assert expected_path in stdout, (stdout, stderr)
        if operation == "move":
            assert "不一致" in stdout and moved_commit in stdout and build_commit in stdout, stdout
        else:
            assert "无法读取远端" in stdout and build_commit in stdout and "HTTP 404" in stderr, (stdout, stderr)
        assert release_state(tag) == before, f"{tag} 的 Release 或附件发生变化"
        motion = "移动" if operation == "move" else "删除"
        result = "草稿 ID、正文、6 个附件 ID 和摘要保持原值" if existing else "未创建草稿"
        return f"{tag} 标签{motion}后拦截{'更新' if existing else '新建'}，{result}。"


if __name__ == "__main__":
    check_test_repository()
    cases = [
        ("91.0.1", False, None, False),
        ("91.0.2", True, None, False),
        ("91.0.3", False, "move", False),
        ("91.0.4", True, "move", True),
        ("91.0.5", False, "delete", False),
        ("91.0.6", True, "delete", True),
    ]
    # 每次运行使用独立版本号，重跑也能保留之前的草稿与标签。
    prefix = f"91.{int(os.environ['GITHUB_RUN_ID'])}.{int(os.environ['GITHUB_RUN_ATTEMPT'])}0"
    changelog = ROOT / "CHANGELOG.md"
    changelog.write_text(changelog.read_text(encoding="utf-8").replace("91.0.", prefix), encoding="utf-8")
    git("add", "CHANGELOG.md")
    identity = ("-c", "user.name=发布验收", "-c", "user.email=acceptance@users.noreply.github.com")
    git(*identity, "commit", "-m", "生成本次验收的版本日志")
    git(*identity, "commit", "--allow-empty", "-m", "添加移动标签的目标提交")
    for version, annotated, operation, existing in cases:
        outcome = case(version.replace("91.0.", prefix), annotated, operation, existing)
        ROWS.append(outcome)
        print(outcome, flush=True)
        if "GITHUB_STEP_SUMMARY" in os.environ:
            with Path(os.environ["GITHUB_STEP_SUMMARY"]).open("a", encoding="utf-8") as report:
                report.write(f"- {outcome}\n")
    print(f"全部通过：{len(ROWS)}/{len(cases)}")
