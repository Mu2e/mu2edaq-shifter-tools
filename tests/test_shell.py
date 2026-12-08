"""Tests for the shell half of the toolkit.

These check the things that otherwise only fail in the control room:
that every script parses, that every command answers --help, and that
daq-common.sh resolves configuration with the documented precedence.
"""

from __future__ import annotations

import os
import re
import shutil
import stat
import subprocess
from pathlib import Path

import pytest

REPO_ROOT = Path(__file__).resolve().parents[1]
BASH = shutil.which("bash")

#: Scripts that are executed as commands.
COMMANDS = [
    "start-daq.sh",
    "stop-daq.sh",
    "install-commands.sh",
    "install-login.sh",
    "install-ssh-config.sh",
    "bootstrap.sh",
    "scripts/create-environment.sh",
    "scripts/daq-status.sh",
    "scripts/send-run-control-command.sh",
    "scripts/daq-tunnels.sh",
    "scripts/daq-network-verify.sh",
    "scripts/start-tmux.sh",
    "scripts/manage-vnc-servers.sh",
    "scripts/start-novnc-connection.sh",
    "scripts/daq-ssh-check.sh",
]

#: Scripts that are sourced rather than executed.
SOURCED = [
    "scripts/daq-common.sh",
    "scripts/setup-online.sh",
    "scripts/get_krb_principal.sh",
    "scripts/get_krb_daq_principal.sh",
    "scripts/set_git_env.sh",
]

#: Login dotfiles, also sourced.
DOTFILES = [
    "login/aliases",
    "login/bashrc",
    "login/bash_profile",
    "login/bash_logout",
]

pytestmark = pytest.mark.skipif(BASH is None, reason="bash is not available")


@pytest.mark.parametrize("script", COMMANDS + SOURCED + DOTFILES)
def test_script_parses(script):
    """Every shell file must survive "bash -n"."""
    path = REPO_ROOT / script
    assert path.is_file(), f"{script} is missing"
    result = subprocess.run(
        [BASH, "-n", str(path)], stdout=subprocess.PIPE, stderr=subprocess.STDOUT
    )
    assert result.returncode == 0, result.stdout.decode()


@pytest.mark.parametrize("script", COMMANDS + SOURCED)
def test_script_is_executable(script):
    assert os.access(REPO_ROOT / script, os.X_OK), f"{script} is not executable"


@pytest.mark.parametrize(
    "script",
    [
        "start-daq.sh",
        "stop-daq.sh",
        "install-commands.sh",
        "install-login.sh",
        "install-ssh-config.sh",
        "bootstrap.sh",
        "scripts/create-environment.sh",
        "scripts/daq-status.sh",
        "scripts/send-run-control-command.sh",
        "scripts/daq-network-verify.sh",
        "scripts/start-tmux.sh",
        "scripts/manage-vnc-servers.sh",
        "scripts/start-novnc-connection.sh",
        "scripts/daq-ssh-check.sh",
    ],
)
def test_help_exits_zero_and_prints_usage(script):
    """--help must work without a config file, a cluster, or tmux."""
    result = subprocess.run(
        [str(REPO_ROOT / script), "--help"],
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        cwd=str(REPO_ROOT),
    )
    output = result.stdout.decode()
    assert result.returncode == 0, output
    assert "usage:" in output.lower(), output


@pytest.mark.parametrize("script", COMMANDS)
def test_unknown_option_is_rejected(script):
    """An unrecognised option must fail rather than being ignored."""
    result = subprocess.run(
        [str(REPO_ROOT / script), "--definitely-not-an-option"],
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        cwd=str(REPO_ROOT),
    )
    assert result.returncode != 0, result.stdout.decode()


# --------------------------------------------------------------------------
# daq-common.sh
# --------------------------------------------------------------------------


def run_library(snippet: str, env=None, cwd=None) -> subprocess.CompletedProcess:
    """Source daq-common.sh and run a snippet against it."""
    script = f'source "{REPO_ROOT}/scripts/daq-common.sh"\n{snippet}\n'
    environment = dict(os.environ)
    for name in list(environment):
        if name.startswith("MU2EDAQ_"):
            del environment[name]
    if env:
        environment.update(env)
    return subprocess.run(
        [BASH, "-c", script],
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        cwd=str(cwd or REPO_ROOT),
        env=environment,
    )


def test_repo_root_finds_the_checkout():
    result = run_library("daq_repo_root")
    assert result.stdout.decode().strip() == str(REPO_ROOT)


def test_repo_root_honours_the_environment(tmp_path):
    result = run_library("daq_repo_root", env={"MU2EDAQ_ROOT": str(tmp_path)})
    assert result.stdout.decode().strip() == str(tmp_path)


def test_config_file_is_found_on_the_search_path():
    result = run_library("daq_config_file daq-operations.yaml")
    assert result.stdout.decode().strip().endswith("config/daq-operations.yaml")


def test_config_file_expands_a_tilde_in_an_explicit_path(tmp_path):
    home = tmp_path / "home"
    home.mkdir()
    (home / "ops.yaml").write_text("partitions: {}\n")
    result = run_library(
        'daq_config_file daq-operations.yaml "~/ops.yaml"',
        env={"HOME": str(home)},
    )
    assert result.stdout.decode().strip() == str(home / "ops.yaml")


def test_config_file_reports_a_missing_explicit_path(tmp_path):
    result = run_library(f'daq_config_file daq-operations.yaml "{tmp_path}/nope.yaml"')
    assert result.returncode != 0
    assert "not found" in result.stderr.decode()


def test_dotenv_does_not_override_the_environment(tmp_path):
    env_file = tmp_path / ".env"
    env_file.write_text("MU2EDAQ_PARTITION=from_dotenv\n")
    result = run_library(
        'daq_load_dotenv; printf "%s" "$MU2EDAQ_PARTITION"',
        env={
            "MU2EDAQ_DOTENV": str(env_file),
            "MU2EDAQ_PARTITION": "from_env",
        },
    )
    assert result.stdout.decode().strip() == "from_env"


def test_dotenv_supplies_unset_values(tmp_path):
    env_file = tmp_path / ".env"
    env_file.write_text('export MU2EDAQ_PARTITION="from_dotenv"\n')
    result = run_library(
        'daq_load_dotenv; printf "%s" "$MU2EDAQ_PARTITION"',
        env={"MU2EDAQ_DOTENV": str(env_file)},
    )
    assert result.stdout.decode().strip() == "from_dotenv"


def test_dotenv_ignores_comments_and_junk(tmp_path):
    env_file = tmp_path / ".env"
    env_file.write_text("# comment\n\nnot-a-setting\nBAD-KEY=1\nMU2EDAQ_PARTITION=ok\n")
    result = run_library(
        'daq_load_dotenv; printf "%s" "$MU2EDAQ_PARTITION"',
        env={"MU2EDAQ_DOTENV": str(env_file)},
    )
    assert result.returncode == 0
    assert result.stdout.decode().strip() == "ok"


def test_script_opts_uses_the_modern_variable_name():
    result = run_library(
        "daq_script_opts start-daq.sh",
        env={"START_DAQ_SH_OPTS": "-z modern", "START_DAQ_OPTS": "-z legacy"},
    )
    assert result.stdout.decode().strip() == "-z modern"


def test_script_opts_falls_back_to_the_legacy_variable_name():
    result = run_library(
        "daq_script_opts start-daq.sh", env={"START_DAQ_OPTS": "-z legacy"}
    )
    assert result.stdout.decode().strip() == "-z legacy"


def test_script_opts_is_empty_when_unset():
    result = run_library("daq_script_opts start-daq.sh")
    assert result.stdout.decode().strip() == ""


def test_python_prefers_the_venv():
    result = run_library("daq_python")
    reported = result.stdout.decode().strip()
    if (REPO_ROOT / "venv" / "bin" / "python").exists():
        assert reported == str(REPO_ROOT / "venv" / "bin" / "python")
    else:
        assert reported.endswith("python3")


def test_read_config_reaches_the_python_tool():
    result = run_library("daq_read_config partitions")
    assert result.returncode == 0, result.stderr.decode()
    assert "partition_0" in result.stdout.decode()


def test_double_sourcing_is_a_no_op():
    result = run_library(
        f'source "{REPO_ROOT}/scripts/daq-common.sh"; echo "$_DAQ_COMMON_SH_LOADED"'
    )
    assert result.stdout.decode().strip() == "1"


def test_dotenv_ignores_an_empty_or_non_ascii_key(tmp_path):
    """Regression: a line "=value" reached export and printed "bad
    substitution" and "not a valid identifier" on every command start."""
    env_file = tmp_path / ".env"
    env_file.write_text("=oops\nété=1\nMU2EDAQ_PARTITION=ok\n")
    result = run_library(
        'daq_load_dotenv; printf "%s" "$MU2EDAQ_PARTITION"',
        env={
            "MU2EDAQ_DOTENV": str(env_file),
            "HOME": str(tmp_path),
            "LANG": "en_US.UTF-8",
        },
    )
    assert result.returncode == 0
    assert result.stdout.decode() == "ok"
    assert result.stderr.decode() == ""


# --------------------------------------------------------------------------
# daq_env_set / daq_env_unset / daq_env_get: keyed writes to ~/.mu2edaq/env
# --------------------------------------------------------------------------


def env_call(snippet: str, env_file: Path, **values) -> subprocess.CompletedProcess:
    """Run a daq_env_* snippet with $F naming the file. Values travel in
    the environment so that no quoting is needed in the snippet, and HOME
    is pointed away from the real ~/.mu2edaq/env."""
    env = {"F": str(env_file), "HOME": str(env_file.parent)}
    env.update(values)
    return run_library(snippet, env=env)


def test_env_set_creates_the_file_mode_600(tmp_path):
    env_file = tmp_path / "new" / "dir" / "env"
    result = env_call(
        'daq_env_set MU2EDAQ_ROOT /opt/daq "$F"; echo "rc=$? changed=$DAQ_ENV_CHANGED"',
        env_file,
    )
    assert result.stdout.decode().strip() == "rc=0 changed=1", result.stderr
    assert stat.S_IMODE(env_file.stat().st_mode) == 0o600
    lines = env_file.read_text().splitlines()
    assert lines[-1] == "MU2EDAQ_ROOT=/opt/daq"
    # Everything before the setting is the explanatory header.
    assert all(line.startswith("#") for line in lines[:-1])


def test_env_set_keeps_comments_foreign_keys_and_their_order(tmp_path):
    env_file = tmp_path / "env"
    env_file.write_text(
        "# written by hand\n"
        "FOREIGN=keep me\n"
        'export NOVNC_USER="jdoe"\n'
        "\n"
        "MU2EDAQ_ROOT=/old\n"
        "#MU2EDAQ_ROOT=/commented/out\n"
        "LAST=1\n"
    )
    result = env_call('daq_env_set MU2EDAQ_ROOT /new "$F"', env_file)
    assert result.returncode == 0, result.stderr
    assert env_file.read_text() == (
        "# written by hand\n"
        "FOREIGN=keep me\n"
        'export NOVNC_USER="jdoe"\n'
        "\n"
        "MU2EDAQ_ROOT=/new\n"
        "#MU2EDAQ_ROOT=/commented/out\n"
        "LAST=1\n"
    )


def test_env_set_appends_a_new_key_and_drops_duplicates(tmp_path):
    env_file = tmp_path / "env"
    env_file.write_text("A=1\nK=first\nB=2\nexport K=second\n")
    assert env_call('daq_env_set K v "$F"', env_file).returncode == 0
    assert env_file.read_text() == "A=1\nK=v\nB=2\n"
    assert env_call('daq_env_set NEW x "$F"', env_file).returncode == 0
    assert env_file.read_text() == "A=1\nK=v\nB=2\nNEW=x\n"


@pytest.mark.parametrize(
    "value",
    [
        "/home/mu2eshift/daq-shifter-tools",
        "jdoe@FNAL.GOV",
        "~/relative",
        "",
        "it's",
        " leading and trailing ",
        '"already quoted"',
        "'single'",
        "$HOME `cmd` \\n",
        "a=b # not a comment",
        "café",
    ],
)
def test_env_set_value_reads_back_unchanged_in_shell_and_python(tmp_path, value):
    """The written form must parse back to the value with daq_env_get,
    with daq_load_dotenv and with the Python mirror in config.py."""
    from mu2edaq_shifter_tools.config import load_dotenv

    env_file = tmp_path / "env"
    result = env_call(
        'daq_env_set TRICKY "$V" "$F" || exit 9\n'
        'printf "[%s]" "$(daq_env_get TRICKY "$F")"\n'
        'unset TRICKY; daq_load_dotenv "$F"; printf "[%s]" "${TRICKY-unset}"',
        env_file,
        V=value,
        LANG="en_US.UTF-8",
    )
    assert result.returncode == 0, result.stderr
    assert result.stdout.decode() == f"[{value}][{value}]"
    assert load_dotenv(str(env_file))["TRICKY"] == value


def test_env_set_writes_nothing_when_the_value_is_unchanged(tmp_path):
    env_file = tmp_path / "env"
    env_file.write_text('# mine\nexport MU2EDAQ_ROOT="/opt/daq"\nOTHER=1')
    before = env_file.stat()
    result = env_call(
        'daq_env_set MU2EDAQ_ROOT /opt/daq "$F"; echo "rc=$? changed=$DAQ_ENV_CHANGED"',
        env_file,
    )
    assert result.stdout.decode().strip() == "rc=0 changed=0"
    after = env_file.stat()
    assert (after.st_ino, after.st_mtime_ns) == (before.st_ino, before.st_mtime_ns)
    # Not even the missing final newline is touched.
    assert env_file.read_text() == '# mine\nexport MU2EDAQ_ROOT="/opt/daq"\nOTHER=1'


def test_env_set_renames_a_new_file_into_place(tmp_path):
    """Atomic: the old inode is replaced, nothing is left behind."""
    env_file = tmp_path / "env"
    env_file.write_text("A=1\n")
    env_file.chmod(0o644)
    inode = env_file.stat().st_ino
    assert env_call('daq_env_set A 2 "$F"', env_file).returncode == 0
    assert env_file.stat().st_ino != inode
    assert stat.S_IMODE(env_file.stat().st_mode) == 0o600
    assert sorted(p.name for p in tmp_path.iterdir()) == ["env"]


@pytest.mark.parametrize("key", ["BAD-KEY", "9X", "", "été", "A B", "A=B"])
def test_env_set_rejects_an_invalid_key(tmp_path, key):
    env_file = tmp_path / "env"
    env_file.write_text("A=1\n")
    result = env_call('daq_env_set "$K" x "$F"', env_file, K=key, LANG="en_US.UTF-8")
    assert result.returncode == 2
    assert "invalid key" in result.stderr.decode()
    assert env_file.read_text() == "A=1\n"


@pytest.mark.parametrize("value", ["two\nlines", "carriage\rreturn", "tab\there"])
def test_env_set_rejects_a_control_character(tmp_path, value):
    env_file = tmp_path / "env"
    result = env_call('daq_env_set K "$V" "$F"', env_file, V=value)
    assert result.returncode == 2
    assert not env_file.exists()


def test_env_unset_removes_every_definition_and_keeps_the_rest(tmp_path):
    env_file = tmp_path / "env"
    env_file.write_text("# c\nK=1\nA=2\nexport K='3'\n")
    result = env_call(
        'daq_env_unset K "$F"; echo "rc=$? changed=$DAQ_ENV_CHANGED"', env_file
    )
    assert result.stdout.decode().strip() == "rc=0 changed=1"
    assert env_file.read_text() == "# c\nA=2\n"
    result = env_call(
        'daq_env_unset K "$F"; echo "rc=$? changed=$DAQ_ENV_CHANGED"', env_file
    )
    assert result.stdout.decode().strip() == "rc=0 changed=0"


def test_env_unset_leaves_a_missing_file_alone(tmp_path):
    env_file = tmp_path / "absent" / "env"
    result = env_call('daq_env_unset K "$F"; echo "rc=$?"', env_file)
    assert result.stdout.decode().strip() == "rc=0"
    assert not env_file.parent.exists()


def test_env_get_follows_the_loader_and_reports_a_missing_key(tmp_path):
    env_file = tmp_path / "env"
    # As in daq_load_dotenv, an empty first definition does not mask a
    # later non-empty one, and the first non-empty one wins.
    env_file.write_text("K=\nK=second\nK=third\n")
    result = env_call('daq_env_get K "$F"', env_file)
    assert result.stdout.decode() == "second\n"
    result = env_call('daq_env_get MISSING "$F"; echo "rc=$?"', env_file)
    assert result.stdout.decode() == "rc=1\n"


# --------------------------------------------------------------------------
# Dry runs of the operator commands
# --------------------------------------------------------------------------


def test_start_daq_dry_run_lists_the_active_environments():
    result = subprocess.run(
        [str(REPO_ROOT / "start-daq.sh"), "-n", "-z", "partition_0"],
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        cwd=str(REPO_ROOT),
    )
    output = result.stdout.decode()
    if "tmux is not installed" in output:
        pytest.skip("tmux is not available")
    assert result.returncode == 0, output
    assert "tracker" in output and "trigger" in output
    assert "nothing was started" in output


def test_network_verify_dry_run_needs_no_tools(tmp_path):
    result = subprocess.run(
        [str(REPO_ROOT / "scripts/daq-network-verify.sh"), "-n", "-o", str(tmp_path)],
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        cwd=str(REPO_ROOT),
    )
    output = result.stdout.decode()
    assert result.returncode == 0, output
    assert "no networks swept" in output
    assert not list(tmp_path.iterdir())


def test_install_login_dry_run_changes_nothing(tmp_path):
    result = subprocess.run(
        [
            str(REPO_ROOT / "install-login.sh"),
            "-n",
            "-d",
            str(tmp_path / "home"),
            "-b",
            str(tmp_path / "bin"),
        ],
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        cwd=str(REPO_ROOT),
    )
    output = result.stdout.decode()
    assert result.returncode == 0, output
    assert not (tmp_path / "home").exists()
    assert not (tmp_path / "bin").exists()


def test_install_login_keeps_the_keys_install_ssh_config_wrote(tmp_path):
    """Regression: install-login.sh rewrote ~/.mu2edaq/env from scratch,
    dropping NOVNC_USER and MU2EDAQ_KRB5_PRINCIPAL. It now sets
    MU2EDAQ_ROOT by key and makes no env.bak file."""
    home = tmp_path / "home"
    env_file = home / ".mu2edaq" / "env"
    env_file.parent.mkdir(parents=True)
    env_file.write_text(
        "# from install-ssh-config.sh\n"
        "NOVNC_USER=jdoe\n"
        "MU2EDAQ_KRB5_PRINCIPAL=jdoe@FNAL.GOV\n"
    )
    env = {k: v for k, v in os.environ.items() if not k.startswith("MU2EDAQ_")}
    env["HOME"] = str(home)
    result = subprocess.run(
        [str(REPO_ROOT / "install-login.sh"), "-d", str(home), "-b", str(home / "bin")],
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        env=env,
    )
    output = result.stdout.decode()
    assert result.returncode == 0, output
    assert "deprecated" in output and "mu2edaq-bootstrap" in output
    assert env_file.read_text() == (
        "# from install-ssh-config.sh\n"
        "NOVNC_USER=jdoe\n"
        "MU2EDAQ_KRB5_PRINCIPAL=jdoe@FNAL.GOV\n"
        f"MU2EDAQ_ROOT={REPO_ROOT}\n"
    )
    assert sorted(p.name for p in env_file.parent.iterdir()) == ["env"]


# --------------------------------------------------------------------------
# setup-online.sh and the mu2edaq-bootstrap identity
#
# A login from mu2edaq-bootstrap defines the shell function mu2e-identity
# and sets the person's identity per shell; setup-online.sh must then
# leave the credential helpers alone. A missing -c config makes it return
# right after that step, so no Python or YAML is involved.
# --------------------------------------------------------------------------


def source_setup_online(script: Path, tmp_path: Path, prelude: str = ""):
    env = {k: v for k, v in os.environ.items() if not k.startswith("MU2EDAQ_")}
    env["HOME"] = str(tmp_path)
    env["MU2EDAQ_DOTENV"] = str(tmp_path / "absent.env")
    snippet = (
        f"{prelude}\n"
        f'source "{script}" -n -c "{tmp_path}/absent.yaml"\n'
        'printf "[%s]" "${SO_TEST_MARK:-}"\n'
    )
    return subprocess.run(
        [BASH, "-c", snippet],
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        cwd=str(tmp_path),
        env=env,
    )


def test_setup_online_dry_run_sources_the_helpers_without_mu2e_identity(tmp_path):
    script = REPO_ROOT / "scripts" / "setup-online.sh"
    output = source_setup_online(script, tmp_path).stdout.decode()
    assert f"+ source {REPO_ROOT}/scripts/get_krb_principal.sh" in output, output
    assert f"+ source {REPO_ROOT}/scripts/set_git_env.sh" in output, output
    assert "mu2e-identity" not in output


def test_setup_online_dry_run_skips_the_helpers_with_mu2e_identity(tmp_path):
    script = REPO_ROOT / "scripts" / "setup-online.sh"
    output = source_setup_online(
        script, tmp_path, prelude="mu2e-identity() { :; }"
    ).stdout.decode()
    assert "identity already set per shell by mu2edaq-bootstrap" in output, output
    assert "+ source" not in output, output


@pytest.mark.parametrize(
    "prelude, expected",
    [("", "[krb git ]"), ("mu2e-identity() { :; }", "[]")],
    ids=["legacy-login", "bootstrap-login"],
)
def test_setup_online_sources_the_helpers_only_without_mu2e_identity(
    tmp_path, prelude, expected
):
    """The real (not dry-run) path, against stand-in helpers that only
    leave a mark, in a copy of the commands directory."""
    bin_dir = tmp_path / "bin"
    bin_dir.mkdir()
    for name in ("setup-online.sh", "daq-common.sh"):
        shutil.copy2(REPO_ROOT / "scripts" / name, bin_dir / name)
    (bin_dir / "get_krb_principal.sh").write_text(
        'SO_TEST_MARK="${SO_TEST_MARK}krb "\n'
    )
    (bin_dir / "set_git_env.sh").write_text('SO_TEST_MARK="${SO_TEST_MARK}git "\n')
    # Without -n this time: the helpers really are sourced, or not.
    script = bin_dir / "setup-online.sh"
    env = {k: v for k, v in os.environ.items() if not k.startswith("MU2EDAQ_")}
    env["HOME"] = str(tmp_path)
    env["MU2EDAQ_DOTENV"] = str(tmp_path / "absent.env")
    result = subprocess.run(
        [
            BASH,
            "-c",
            f'{prelude}\nSO_TEST_MARK=""\nsource "{script}" -c "{tmp_path}/absent.yaml"\n'
            'printf "[%s]" "$SO_TEST_MARK"',
        ],
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        cwd=str(tmp_path),
        env=env,
    )
    assert result.stdout.decode().endswith(expected), result.stderr.decode()


# --------------------------------------------------------------------------
# Session and window naming
#
# start-daq.sh, stop-daq.sh and daq-status.sh must agree on the tmux
# session and window names, since that agreement is what replaced the
# fragile positional window indexing. A regression here is silent: the
# commands report "nothing to stop" and leave the DAQ running.
# --------------------------------------------------------------------------


def test_stop_daq_resolves_the_full_session_name():
    """Regression: shellcheck SC2318.

    stop_partition() built the session name with
    ``local target="$1" session="daq-$target"``. A variable assigned in a
    'local' is not visible to a later assignment in that same 'local', so
    session expanded to "daq-" and the command reported that there was
    nothing to stop while ots kept running.
    """
    result = subprocess.run(
        [str(REPO_ROOT / "stop-daq.sh"), "-n", "-y", "-z", "partition_0"],
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        cwd=str(REPO_ROOT),
    )
    output = result.stdout.decode()
    if "tmux is not installed" in output:
        pytest.skip("tmux is not available")
    assert result.returncode == 0, output
    assert "daq-partition_0" in output, output
    # The truncated name must not appear as a whole session name.
    assert "session daq-," not in output
    assert "session daq- " not in output
    assert "no tmux session daq-\n" not in output


def test_start_and_stop_agree_on_window_names():
    """The window names start-daq.sh creates are the ones stop-daq.sh targets."""
    start = subprocess.run(
        [str(REPO_ROOT / "start-daq.sh"), "-n", "-z", "partition_0"],
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        cwd=str(REPO_ROOT),
    )
    output = start.stdout.decode()
    if "tmux is not installed" in output:
        pytest.skip("tmux is not available")
    assert start.returncode == 0, output

    # start-daq.sh names each window daq-<partition>-<environment>.
    windows = set(re.findall(r"daq-partition_0-[a-z]+", output))
    assert windows, output

    status = subprocess.run(
        [str(REPO_ROOT / "scripts/daq-status.sh"), "-z", "partition_0"],
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        cwd=str(REPO_ROOT),
    )
    status_windows = set(re.findall(r"daq-partition_0-[a-z]+", status.stdout.decode()))
    assert (
        windows == status_windows
    ), f"start-daq.sh builds {windows}, daq-status.sh looks for {status_windows}"


# --------------------------------------------------------------------------
# Claims the documentation makes about the scripts
# --------------------------------------------------------------------------


def test_stop_daq_honours_the_kill_daq_opts_variable():
    """stop-daq.sh replaced kill_daq, which read $KILL_DAQ_OPTS.

    The man page and CONFIGURATION.md promise that variable still works.
    daq_script_opts derives the legacy name from the script's own name
    (STOP_DAQ_OPTS), so KILL_DAQ_OPTS needs explicit handling in
    stop-daq.sh; this guards against that handling being dropped.
    """
    # conftest has already neutralised MU2EDAQ_* and pointed MU2EDAQ_DOTENV
    # at a file that does not exist, so this inherits an isolated env.
    env = dict(os.environ)
    env["KILL_DAQ_OPTS"] = "-z partition_from_kill_daq_opts"
    result = subprocess.run(
        [str(REPO_ROOT / "stop-daq.sh"), "-n", "-y"],
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        cwd=str(REPO_ROOT),
        env=env,
    )
    output = result.stdout.decode()
    if "tmux is not installed" in output:
        pytest.skip("tmux is not available")
    assert result.returncode == 0, output
    assert "partition_from_kill_daq_opts" in output, output

    # The modern name must still win over the legacy one.
    env["STOP_DAQ_SH_OPTS"] = "-z partition_from_modern_opts"
    result = subprocess.run(
        [str(REPO_ROOT / "stop-daq.sh"), "-n", "-y"],
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        cwd=str(REPO_ROOT),
        env=env,
    )
    output = result.stdout.decode()
    assert "partition_from_modern_opts" in output, output
    assert "partition_from_kill_daq_opts" not in output, output


def _man_page_for(script: str) -> Path:
    return REPO_ROOT / "man" / "man1" / f"{Path(script).name}.1"


@pytest.mark.parametrize(
    "script",
    [s for s in COMMANDS + SOURCED if s != "scripts/daq-common.sh"],
)
def test_man_page_env_tier_claim_matches_the_script(script):
    """A man page says ".env" in its precedence sentence iff the script
    actually loads the .env tier.

    Regression: manage-vnc-servers.sh, start-novnc-connection.sh,
    set_git_env.sh and get_krb_daq_principal.sh were documented in the
    README, CONFIGURATION.md and .env.example as reading .env, while
    their own headers and man pages (correctly) said they did not.
    """
    page = _man_page_for(script)
    text = page.read_text()
    # The precedence sentence lives between .SH OPTIONS and the first .TP.
    options = text.split(".SH OPTIONS", 1)
    precedence = options[1].split(".TP", 1)[0] if len(options) > 1 else ""
    claims_dotenv = ".env" in precedence

    loads_dotenv = "daq_load_dotenv" in (REPO_ROOT / script).read_text()

    assert claims_dotenv == loads_dotenv, (
        f"{page.name} {'claims' if claims_dotenv else 'does not claim'} the "
        f".env tier but {script} {'does' if loads_dotenv else 'does not'} "
        "call daq_load_dotenv"
    )


# --------------------------------------------------------------------------
# The .env tier actually reaches the commands that document it
#
# These four scripts do not use the daq-common.sh option parser, so they
# load .env through an optional sourcing block of their own. Each test
# points MU2EDAQ_DOTENV at a file under tmp_path and checks, via a dry
# run, that the value arrived -- and that the real environment still wins.
# --------------------------------------------------------------------------


def _run_with_dotenv(command, dotenv: Path, extra_env=None, cwd=None):
    env = dict(os.environ)
    env["MU2EDAQ_DOTENV"] = str(dotenv)
    if extra_env:
        env.update(extra_env)
    return subprocess.run(
        command,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        cwd=str(cwd or REPO_ROOT),
        env=env,
    )


def test_manage_vnc_servers_reads_the_dotenv_tier(tmp_path):
    dotenv = tmp_path / ".env"
    dotenv.write_text("VNC_HOST=from-dotenv.example\n")
    result = _run_with_dotenv(
        [str(REPO_ROOT / "scripts/manage-vnc-servers.sh"), "restart", "-n"], dotenv
    )
    assert result.returncode == 0, result.stdout.decode()
    assert "from-dotenv.example" in result.stdout.decode()

    # Environment outranks .env.
    result = _run_with_dotenv(
        [str(REPO_ROOT / "scripts/manage-vnc-servers.sh"), "restart", "-n"],
        dotenv,
        extra_env={"VNC_HOST": "from-env.example"},
    )
    output = result.stdout.decode()
    assert "from-env.example" in output
    assert "from-dotenv.example" not in output


def test_start_novnc_connection_reads_the_dotenv_tier(tmp_path):
    dotenv = tmp_path / ".env"
    dotenv.write_text("NOVNC_HOST=novnc-from-dotenv.example\nNOVNC_LOCAL_PORT=45999\n")
    result = _run_with_dotenv(
        [str(REPO_ROOT / "scripts/start-novnc-connection.sh"), "-n"], dotenv
    )
    assert result.returncode == 0, result.stdout.decode()
    output = result.stdout.decode()
    assert "novnc-from-dotenv.example" in output
    # NOVNC_LOCAL_PORT came from .env too, so no free-port scan was needed.
    assert "45999" in output


def test_get_krb_daq_principal_reads_the_dotenv_tier(tmp_path):
    """KRB5_KEYTAB_DIR from .env decides where the keytab is looked for.

    The directory holds no keytab, so the script falls back to the
    default identity and never reaches kinit; it reports Fail and returns
    1, which is the expected outcome here.
    """
    keytabs = tmp_path / "keytabs"
    keytabs.mkdir()
    dotenv = tmp_path / ".env"
    dotenv.write_text(f"KRB5_KEYTAB_DIR={keytabs}\n")
    script = REPO_ROOT / "scripts" / "get_krb_daq_principal.sh"
    result = _run_with_dotenv(
        [
            BASH,
            "-c",
            f'source "{script}" >/dev/null 2>&1; printf "%s" "$KRB5_KEYTAB"',
        ],
        dotenv,
    )
    assert result.stdout.decode().strip() == str(keytabs / "mu2edaq.keytab")


def test_set_git_env_reads_the_dotenv_tier(tmp_path):
    """GIT_SSH_KEY from .env ends up in GIT_SSH_COMMAND.

    Run with --local inside a throwaway git repository so the identity
    it writes lands in tmp_path, never in this checkout's .git/config.
    stdin is not a terminal here, so ssh-add is skipped by design.
    """
    repo = tmp_path / "repo"
    repo.mkdir()
    init = subprocess.run(
        ["git", "init", "-q", str(repo)],
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
    )
    if init.returncode != 0:
        pytest.skip("git is not available")

    dotenv = tmp_path / ".env"
    dotenv.write_text("GIT_SSH_KEY=/from/dotenv/id_rsa\n")
    script = REPO_ROOT / "scripts" / "set_git_env.sh"
    result = _run_with_dotenv(
        [
            BASH,
            "-c",
            f'source "{script}" --local >/dev/null 2>&1; '
            'printf "%s" "$GIT_SSH_COMMAND"',
        ],
        dotenv,
        extra_env={"KRB5_PRINCIPAL": "shifter@FNAL.GOV"},
        cwd=repo,
    )
    assert result.stdout.decode().strip() == "ssh -i /from/dotenv/id_rsa"

    # And the identity really went to the throwaway repo, not ours.
    email = subprocess.run(
        ["git", "-C", str(repo), "config", "--local", "user.email"],
        stdout=subprocess.PIPE,
    )
    assert email.stdout.decode().strip() == "shifter@FNAL.GOV"
