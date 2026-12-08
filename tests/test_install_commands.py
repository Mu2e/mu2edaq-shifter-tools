"""Tests for install-commands.sh, the command installer that replaces the
command half of install-login.sh.

Every test installs into a home directory under tmp_path, with HOME
pointed there and every MU2EDAQ_* variable removed, and stdin is not a
terminal, so an unconfirmed replacement is refused rather than asked.
Nothing here contacts a host.
"""

from __future__ import annotations

import hashlib
import json
import os
import re
import shutil
import stat
import subprocess
from pathlib import Path

import pytest

REPO_ROOT = Path(__file__).resolve().parents[1]
INSTALLER = REPO_ROOT / "install-commands.sh"
SSH_INSTALLER = REPO_ROOT / "install-ssh-config.sh"
MANIFEST = Path(".mu2edaq") / "manifests" / "mu2edaq-shifter-tools.manifest"
LOGIN_HELPERS = {"get_krb_principal.sh", "get_krb_daq_principal.sh", "set_git_env.sh"}
UTC_STAMP = re.compile(r"^\d{8}T\d{6}Z$")

pytestmark = pytest.mark.skipif(
    shutil.which("bash") is None, reason="bash is not available"
)


def shipped(checkout: Path = REPO_ROOT) -> set:
    """The command names a checkout installs."""
    names = {p.name for p in (checkout / "scripts").iterdir() if p.is_file()}
    return (names - LOGIN_HELPERS) | {"start-daq.sh", "stop-daq.sh"}


def sha256(path: Path) -> str:
    return hashlib.sha256(path.read_bytes()).hexdigest()


def clean_env(home: Path) -> dict:
    env = {k: v for k, v in os.environ.items() if not k.startswith("MU2EDAQ_")}
    env["HOME"] = str(home)
    # Keep klist (run by install-ssh-config.sh) away from a real ticket.
    env["KRB5CCNAME"] = f"FILE:{home}/no-such-ccache"
    return env


def run(home: Path, *args: str, installer: Path = INSTALLER):
    return subprocess.run(
        [str(installer), "--home", str(home)] + list(args),
        stdin=subprocess.DEVNULL,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        env=clean_env(home),
    )


def snapshot(root: Path) -> dict:
    """Everything that a write would change, for every path under root."""
    if not root.exists():
        return {}
    state = {}
    for path in sorted(root.rglob("*")):
        st = path.lstat()
        content = (
            path.read_bytes() if path.is_file() and not path.is_symlink() else None
        )
        state[str(path.relative_to(root))] = (
            st.st_mode,
            st.st_ino,
            st.st_mtime_ns,
            content,
        )
    return state


def read_manifest(home: Path):
    """(header dict, {path: sha256}) of the manifest under home."""
    header, entries = {}, {}
    for line in (home / MANIFEST).read_text().splitlines():
        if line.startswith("# ") and "=" in line:
            key, _, value = line[2:].partition("=")
            header[key] = value
        elif line and not line.startswith("#"):
            digest, sep, rel = line.partition("  ")
            assert sep and re.fullmatch(r"[0-9a-f]{64}", digest), line
            entries[rel] = digest
    return header, entries


@pytest.fixture
def home(tmp_path) -> Path:
    """A home with things already in it: an old start-daq.sh that this
    installer did not put there, an install-login.sh copy of a login
    helper, and a ~/.mu2edaq/env with lines of its own."""
    home = tmp_path / "home"
    (home / "bin").mkdir(parents=True)
    (home / ".mu2edaq").mkdir()
    old = home / "bin" / "start-daq.sh"
    old.write_text("#!/bin/sh\necho an older start-daq.sh\n")
    old.chmod(0o755)
    (home / "bin" / "get_krb_principal.sh").write_text("# install-login.sh copy\n")
    (home / ".mu2edaq" / "env").write_text(
        "# written by hand\nFOREIGN_KEY=keep me\nNOVNC_USER=jdoe\n"
    )
    return home


@pytest.fixture
def checkout(tmp_path) -> Path:
    """A copy of the parts of a checkout the installer reads, to change."""
    root = tmp_path / "checkout"
    (root / "config").mkdir(parents=True)
    shutil.copy2(REPO_ROOT / "config" / "daq-operations.example.yaml", root / "config")
    shutil.copytree(REPO_ROOT / "scripts", root / "scripts")
    for name in ("install-commands.sh", "start-daq.sh", "stop-daq.sh"):
        shutil.copy2(REPO_ROOT / name, root / name)
    return root


# --------------------------------------------------------------------------
# Dry run
# --------------------------------------------------------------------------


@pytest.mark.parametrize("extra", [[], ["--yes"]], ids=["plain", "with-yes"])
def test_dry_run_changes_nothing(home, extra):
    before = snapshot(home)
    result = run(home, "--dry-run", *extra)
    output = result.stdout.decode()
    assert result.returncode == 0, output
    assert "Dry run: nothing was changed." in output
    assert "+ replace  bin/start-daq.sh" in output
    assert snapshot(home) == before


def test_dry_run_creates_no_home(tmp_path):
    home = tmp_path / "absent"
    result = run(home, "--dry-run")
    assert result.returncode == 0, result.stdout.decode()
    assert not home.exists()


# --------------------------------------------------------------------------
# Installing
# --------------------------------------------------------------------------


def test_install_creates_the_manifest_the_backups_and_the_env_key(home):
    old_start = (home / "bin" / "start-daq.sh").read_bytes()
    result = run(home, "--yes")
    output = result.stdout.decode()
    assert result.returncode == 0, output

    # The manifest lists every shipped command with its hash, relative
    # to the home, sorted bytewise.
    header, entries = read_manifest(home)
    assert set(entries) == {f"bin/{name}" for name in shipped()}
    assert list(entries) == sorted(entries)
    for rel, digest in entries.items():
        installed = home / rel
        source = REPO_ROOT / "scripts" / installed.name
        if not source.exists():
            source = REPO_ROOT / installed.name
        assert digest == sha256(installed) == sha256(source), rel
        assert os.access(installed, os.X_OK), rel
    assert header["schema"] == "mu2edaq-shifter-tools/manifest/1"
    assert header["bin"] == "bin"
    assert header["root"] == str(REPO_ROOT)
    assert header["env_key"] == "MU2EDAQ_ROOT"
    assert re.fullmatch(r"\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ", header["installed_at"])

    # The file it did not own was backed up under backups/<UTC>/, with its
    # relative path, and nothing was left beside the original.
    runs = list((home / ".mu2edaq" / "backups").iterdir())
    assert len(runs) == 1 and UTC_STAMP.match(runs[0].name), runs
    assert stat.S_IMODE(runs[0].stat().st_mode) == 0o700
    assert (runs[0] / "bin" / "start-daq.sh").read_bytes() == old_start
    assert [p.name for p in runs[0].rglob("*") if p.is_file()] == ["start-daq.sh"]
    assert not [p for p in home.rglob("*") if ".bak" in p.name]

    # MU2EDAQ_ROOT was added by key; the hand-written lines stayed.
    env_file = home / ".mu2edaq" / "env"
    assert env_file.read_text() == (
        "# written by hand\n"
        "FOREIGN_KEY=keep me\n"
        "NOVNC_USER=jdoe\n"
        f"MU2EDAQ_ROOT={REPO_ROOT}\n"
    )
    assert stat.S_IMODE(env_file.stat().st_mode) == 0o600


def test_a_second_run_does_nothing(home):
    assert run(home, "--yes").returncode == 0
    before = snapshot(home)
    # No --yes this time: with nothing to replace, nothing needs asking.
    result = run(home)
    output = result.stdout.decode()
    assert result.returncode == 0, output
    assert f"= {len(shipped())} already up to date" in output
    assert "manifest" in output and "is up to date" in output
    assert snapshot(home) == before


def test_the_login_helpers_are_not_installed(home):
    helper = home / "bin" / "get_krb_principal.sh"
    helper_before = (helper.read_bytes(), helper.stat().st_mtime_ns)
    result = run(home, "--yes")
    assert result.returncode == 0, result.stdout.decode()
    _, entries = read_manifest(home)
    for name in LOGIN_HELPERS:
        assert f"bin/{name}" not in entries
    assert not (home / "bin" / "get_krb_daq_principal.sh").exists()
    assert not (home / "bin" / "set_git_env.sh").exists()
    # The copy install-login.sh left for the old login is not touched.
    assert (helper.read_bytes(), helper.stat().st_mtime_ns) == helper_before


def test_replacing_a_file_it_did_not_install_needs_yes(home):
    before = snapshot(home)
    result = run(home)
    output = result.stdout.decode()
    assert result.returncode == 1, output
    assert "standard input is not a terminal" in output
    assert "Nothing was changed" in output
    assert snapshot(home) == before


def test_an_update_of_its_own_files_needs_no_yes_and_prunes(tmp_path, checkout):
    home = tmp_path / "fresh"
    installer = checkout / "install-commands.sh"
    assert run(home, installer=installer).returncode == 0
    old_status = (home / "bin" / "daq-status.sh").read_bytes()

    # The checkout moves on: one command changes, one goes, one arrives.
    with open(checkout / "scripts" / "daq-status.sh", "a") as handle:
        handle.write("# a newer version\n")
    (checkout / "scripts" / "start-tmux.sh").unlink()
    new_tool = checkout / "scripts" / "new-tool.sh"
    new_tool.write_text("#!/bin/sh\n")

    result = run(home, installer=installer)
    output = result.stdout.decode()
    assert result.returncode == 0, output
    assert "+ update   bin/daq-status.sh" in output
    assert "- remove   bin/start-tmux.sh" in output
    assert "+ install  bin/new-tool.sh" in output
    assert (home / "bin" / "daq-status.sh").read_bytes() == (
        checkout / "scripts" / "daq-status.sh"
    ).read_bytes()
    assert not (home / "bin" / "start-tmux.sh").exists()
    assert (home / "bin" / "new-tool.sh").exists()
    _, entries = read_manifest(home)
    assert "bin/start-tmux.sh" not in entries and "bin/new-tool.sh" in entries
    (backup,) = (home / ".mu2edaq" / "backups").iterdir()
    assert (backup / "bin" / "daq-status.sh").read_bytes() == old_status


def test_bin_must_be_inside_home(tmp_path):
    result = run(tmp_path / "home", "--bin", str(tmp_path / "elsewhere"))
    assert result.returncode == 2
    assert "not inside" in result.stdout.decode()
    assert not (tmp_path / "home").exists()


def test_bin_inside_home_through_a_symbolic_link(tmp_path):
    """HOME may be reached through a link (/home -> /nfs/home) while --bin
    names the physical path of a directory that does not exist yet."""
    real = tmp_path / "nfs" / "home"
    real.mkdir(parents=True)
    link = tmp_path / "home-link"
    link.symlink_to(real)
    result = run(link, "--bin", str(real / "bin"), "--yes")
    assert result.returncode == 0, result.stdout.decode()
    header, entries = read_manifest(real)
    assert header["bin"] == "bin"
    assert "bin/start-daq.sh" in entries


def test_no_env_leaves_the_env_file_alone(home):
    env_file = home / ".mu2edaq" / "env"
    before = (env_file.read_bytes(), env_file.stat().st_mtime_ns)
    assert run(home, "--yes", "--no-env").returncode == 0
    assert (env_file.read_bytes(), env_file.stat().st_mtime_ns) == before
    header, _ = read_manifest(home)
    assert header["env_key"] == ""


# --------------------------------------------------------------------------
# ~/.mu2edaq/env is shared with install-ssh-config.sh
# --------------------------------------------------------------------------


def test_a_foreign_key_survives_both_installers(home):
    env_file = home / ".mu2edaq" / "env"
    assert run(home, "--yes").returncode == 0

    ssh = subprocess.run(
        [
            str(SSH_INSTALLER),
            "-y",
            "-I",
            "-U",
            "jdoe2",
            "-o",
            str(home / ".ssh" / "config_mu2e"),
            "-e",
            str(env_file),
        ],
        stdin=subprocess.DEVNULL,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        env=clean_env(home),
    )
    assert ssh.returncode == 0, ssh.stdout.decode()
    expected = (
        "# written by hand\n"
        "FOREIGN_KEY=keep me\n"
        "NOVNC_USER=jdoe2\n"
        f"MU2EDAQ_ROOT={REPO_ROOT}\n"
        "MU2EDAQ_KRB5_PRINCIPAL=jdoe2@FNAL.GOV\n"
    )
    assert env_file.read_text() == expected

    # And back again: install-commands.sh has nothing to change.
    before = env_file.stat()
    assert run(home, "--yes").returncode == 0
    assert env_file.read_text() == expected
    assert env_file.stat().st_ino == before.st_ino


# --------------------------------------------------------------------------
# Uninstalling
# --------------------------------------------------------------------------


def test_uninstall_removes_only_the_unmodified_entries(home):
    assert run(home, "--yes").returncode == 0
    bin_dir = home / "bin"
    with open(bin_dir / "daq-status.sh", "a") as handle:
        handle.write("# changed by hand\n")
    changed = (bin_dir / "daq-status.sh").read_bytes()
    (bin_dir / "start-tmux.sh").unlink()
    (bin_dir / "my-own-tool.sh").write_text("#!/bin/sh\n")

    # Unconfirmed and unattended: nothing happens.
    before = snapshot(home)
    result = run(home, "--uninstall")
    assert result.returncode == 1, result.stdout.decode()
    assert snapshot(home) == before

    result = run(home, "--uninstall", "--yes")
    output = result.stdout.decode()
    # 1: a changed file was left in place, and said so.
    assert result.returncode == 1, output
    assert "! keep     bin/daq-status.sh" in output
    assert sorted(p.name for p in bin_dir.iterdir()) == [
        "daq-status.sh",
        "get_krb_principal.sh",
        "my-own-tool.sh",
    ]
    assert (bin_dir / "daq-status.sh").read_bytes() == changed
    assert not (home / MANIFEST).exists()
    assert (home / ".mu2edaq" / "env").read_text() == (
        "# written by hand\nFOREIGN_KEY=keep me\nNOVNC_USER=jdoe\n"
    )
    # The backups of the install are kept.
    assert list((home / ".mu2edaq" / "backups").iterdir())


def test_uninstall_keeps_a_root_it_did_not_record(home):
    assert run(home, "--yes").returncode == 0
    env_file = home / ".mu2edaq" / "env"
    env_file.write_text(
        env_file.read_text().replace(f"MU2EDAQ_ROOT={REPO_ROOT}", "MU2EDAQ_ROOT=/else")
    )
    result = run(home, "--uninstall", "--yes")
    assert result.returncode == 0, result.stdout.decode()
    assert "MU2EDAQ_ROOT=/else" in env_file.read_text()
    assert not (home / "bin" / "daq-status.sh").exists()


def test_uninstall_without_a_manifest_is_a_no_op(tmp_path):
    home = tmp_path / "home"
    result = run(home, "--uninstall", "--yes")
    assert result.returncode == 0
    assert "Nothing to uninstall" in result.stdout.decode()
    assert not home.exists()


# --------------------------------------------------------------------------
# --status
# --------------------------------------------------------------------------

STATUS_TYPES = {
    "schema": str,
    "package": str,
    "tool_version": str,
    "home": str,
    "manifest": str,
    "installed": bool,
    "version": (str, type(None)),
    "installed_at": (str, type(None)),
    "bin": (str, type(None)),
    "root": (str, type(None)),
    "files": int,
    "drifted": bool,
    "missing": list,
    "modified": list,
    "checkout": (str, type(None)),
    "outdated": (list, type(None)),
    "env_file": str,
    "env_root": (str, type(None)),
    "exit_code": int,
}


def status_json(home: Path):
    result = run(home, "--status", "--json")
    report = json.loads(result.stdout.decode())
    assert set(report) == set(STATUS_TYPES), sorted(report)
    for key, kind in STATUS_TYPES.items():
        assert isinstance(report[key], kind), (key, report[key])
    assert report["schema"] == "mu2edaq-shifter-tools/install-commands-status/1"
    assert report["exit_code"] == result.returncode
    return report


def test_status_json_schema_through_install_and_drift(home):
    report = status_json(home)
    assert report["installed"] is False and report["exit_code"] == 3
    assert report["version"] is None and report["files"] == 0
    assert report["drifted"] is False and report["missing"] == []

    assert run(home, "--yes").returncode == 0
    report = status_json(home)
    assert report["installed"] is True and report["exit_code"] == 0
    assert report["drifted"] is False
    assert report["files"] == len(shipped())
    assert report["version"] == report["tool_version"]
    assert report["bin"] == str(home / "bin")
    assert report["root"] == report["env_root"] == str(REPO_ROOT)
    assert report["checkout"] == str(REPO_ROOT) and report["outdated"] == []
    assert report["env_file"] == str(home / ".mu2edaq" / "env")

    with open(home / "bin" / "daq-status.sh", "a") as handle:
        handle.write("# drift\n")
    (home / "bin" / "start-tmux.sh").unlink()
    report = status_json(home)
    assert report["drifted"] is True and report["exit_code"] == 1
    assert report["modified"] == ["bin/daq-status.sh"]
    assert report["missing"] == ["bin/start-tmux.sh"]


def test_status_reports_what_a_reinstall_would_change(tmp_path, checkout):
    home = tmp_path / "fresh"
    installer = checkout / "install-commands.sh"
    assert run(home, installer=installer).returncode == 0
    with open(checkout / "scripts" / "daq-status.sh", "a") as handle:
        handle.write("# newer\n")
    result = run(home, "--status", installer=installer)
    output = result.stdout.decode()
    # Not drift: the installed file is still what was installed.
    assert result.returncode == 0, output
    assert "1 file(s) differ" in output and "bin/daq-status.sh" in output


# --------------------------------------------------------------------------
# Options
# --------------------------------------------------------------------------


@pytest.mark.parametrize(
    "args", [["--json"], ["--status", "--uninstall"], ["--home"]], ids=str
)
def test_option_misuse_is_a_usage_error(tmp_path, args):
    result = subprocess.run(
        [str(INSTALLER)] + args,
        stdin=subprocess.DEVNULL,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        env=clean_env(tmp_path),
    )
    assert result.returncode == 2, result.stdout.decode()


# --------------------------------------------------------------------------
# The version, kept in four places
# --------------------------------------------------------------------------


def project_version() -> str:
    text = (REPO_ROOT / "pyproject.toml").read_text()
    return re.search(r'^version = "([^"]+)"$', text, re.M).group(1)


def test_the_version_is_the_same_everywhere():
    version = project_version()
    init = (REPO_ROOT / "src" / "mu2edaq_shifter_tools" / "__init__.py").read_text()
    cmake = (REPO_ROOT / "CMakeLists.txt").read_text()
    assert f'__version__ = "{version}"' in init
    assert re.search(
        rf"project\(mu2edaq-shifter-tools\s+VERSION {re.escape(version)}\s", cmake
    )
    assert f'VERSION="{version}"' in INSTALLER.read_text()


def test_version_option():
    result = subprocess.run(
        [str(INSTALLER), "--version"], stdout=subprocess.PIPE, stderr=subprocess.STDOUT
    )
    assert result.returncode == 0
    assert result.stdout.decode() == (
        f"install-commands.sh (mu2edaq-shifter-tools) {project_version()}\n"
    )
