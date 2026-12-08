# mu2edaq-shifter-tools

Operator utilities for running the Mu2e DAQ: partition and environment
lifecycle management, SSH tunnel and VNC access to the control room,
cluster file distribution, and, until mu2edaq-bootstrap takes it over,
the Kerberos/git login environment for the shifter accounts.

This is production infrastructure for a particle physics experiment.
Correctness and reliability matter more than convenience: anything that
touches a live host has a `--dry-run`, and anything that can interrupt
data taking asks before it does.

> **The login dotfiles are moving to
> [mu2edaq-bootstrap](https://github.com/Mu2e/mu2edaq-bootstrap).**
> `install-login.sh` is deprecated as of v1.2.0 and is removed in
> v2.0.0, together with `login/` and the login helpers
> `get_krb_principal.sh`, `get_krb_daq_principal.sh` and
> `set_git_env.sh`. The commands are installed by `install-commands.sh`,
> which touches no dotfile; mu2edaq-bootstrap runs it for the accounts
> it manages.

## Client side and remote side

The toolkit runs in two places, and each has its own installer:

- **Client side: your own laptop or workstation.** You install the ssh
  configuration once with `install-ssh-config.sh`, which asks for your
  Fermilab username and the shared accounts you use. From there you
  reach the DAQ: ssh paths, tunnels, and the noVNC desktops.
- **Remote side: a shared account on a DAQ host** (`mu2eshift@mu2e-mgr-01`,
  ...). `install-commands.sh` installs the commands into `~/bin`; the
  login dotfiles come from mu2edaq-bootstrap, or, on an account it does
  not manage yet, from the deprecated `install-login.sh`. The partition
  lifecycle runs here.

## Quick start

### Client side: run on your laptop or workstation

```sh
git clone https://github.com/Mu2e/mu2edaq-shifter-tools.git
cd mu2edaq-shifter-tools
./install-ssh-config.sh            # asks for your username and accounts
kinit <you>@FNAL.GOV
scripts/daq-ssh-check.sh -P        # every line should say PASS
scripts/start-novnc-connection.sh  # VNC desktops on mu2e-mgr-01, in the browser
```

### Remote side: run on the DAQ host, as the shared account

```sh
ssh mu2eshift@mu2e-mgr-01.fnal.gov     # from your laptop, after the client setup
git clone https://github.com/Mu2e/mu2edaq-shifter-tools.git ~/daq-shifter-tools
cd ~/daq-shifter-tools
./bootstrap.sh                    # create venv/ and install dependencies
./install-commands.sh --dry-run   # see what would change in ~/bin
./install-commands.sh             # install the commands into ~/bin
./install-commands.sh --status    # installed? anything changed since?
```

On an account that mu2edaq-bootstrap manages, its packages step does
this for you. An account it does not manage yet still gets its login
from `./install-login.sh` (deprecated), which installs the dotfiles as
well as the commands.

Then, after a new login on that host:

```sh
daq-status.sh                  # what is running
./start-daq.sh -z partition_0  # bring a partition up
./stop-daq.sh  -z partition_0  # take it down
```

Full instructions, including which command runs where, the CMake
install and the platform notes, are in [docs/INSTALL.md](docs/INSTALL.md).

## Commands

Every command supports `--help` and has a man page. Settings resolve as
`command line > environment > .env > config file > default`; the two
setup scripts skip the `.env` tier because they run before one exists,
and each man page states the precedence its command actually follows.

### Partition lifecycle (remote side)

Run on the DAQ cluster. These manage `otsdaq` (`ots`) instances inside
tmux and, apart from `start-tmux.sh`, read `config/daq-operations.yaml`.

| Command | What it does |
|---|---|
| `start-daq.sh` | create a `daq-<partition>` tmux session with one window per active environment, each running `ots` |
| `stop-daq.sh` | send `ots -k` to those windows, wait for a clean exit, kill the session |
| `scripts/daq-status.sh` | report which partitions and environments are running; `--json`, and `--quiet` as a health check |
| `scripts/setup-online.sh` | **source this** to set up one environment in the current shell |
| `scripts/create-environment.sh` | create or update an environment's spack test release |
| `scripts/send-run-control-command.sh` | send a run-control state transition — **not implemented**, see below |
| `scripts/start-tmux.sh` | build the four-quadrant shifter tmux workspace |

### Workstation access (client side)

Run on your own laptop or workstation. These need only `bash` and `ssh`,
with no Python, so they work from a bare laptop. They depend on the ssh
configuration that `install-ssh-config.sh` installs.

| Command | What it does |
|---|---|
| `install-ssh-config.sh` | install the Mu2e ssh configuration; asks for your username and the shared accounts you use |
| `scripts/daq-ssh-check.sh` | check the Kerberos ticket, the resolved ssh settings, live logins and the noVNC portal |
| `scripts/daq-tunnels.sh` | open, close and report the control-room GUI port forwards |
| `scripts/start-novnc-connection.sh` | tunnel to the noVNC manager and open a session dashboard; each card shows account, host, description and its tunnel, with browser (noVNC) and native `vnc://` links, ordered by `config/novnc-sessions.yaml` |
| `scripts/manage-vnc-servers.sh` | start, stop or restart the `vncserver@` units on the manager host |

### Cluster network (remote side)

| Command | What it does |
|---|---|
| `scripts/daq-network-verify.sh` | sweep the DAQ private networks (192.168.6/7/157) and report which hosts answered |

### Login environment (remote side, deprecated)

Sourced from the `~/.bash_profile` that `install-login.sh` installs, in
this order. They belong to that login: `install-commands.sh` does not
install them, a login from mu2edaq-bootstrap does this itself (its
`mu2e-identity` sets the person's identity per shell), and they are
removed in v2.0.0.

| Command | What it does |
|---|---|
| `scripts/get_krb_principal.sh` | export `KRB5_PRINCIPAL` from the login ticket cache |
| `scripts/set_git_env.sh` | set the git identity and `GIT_SSH_COMMAND` from that principal |
| `scripts/get_krb_daq_principal.sh` | `kinit` the DAQ group account from its keytab |

The ordering is load-bearing — it is what attributes commits to the
individual shifter rather than to the shared group account. See
[docs/ARCHITECTURE.md](docs/ARCHITECTURE.md#kerberos-and-git-bootstrap)
before changing it.

### Python commands

Installed by `bootstrap.sh --editable`, or by the CMake install.

| Command | What it does |
|---|---|
| `daq-read-config` | query the operations YAML; the only YAML parser in the toolkit |
| `daq-open-tunnels` | open, list and kill the tunnels defined in `config/tunnels.yaml` |
| `daq-cluster-cp` | copy files to the same path on many cluster nodes in parallel |
| `daq-ls2json` | dump directory listings to JSON, for diffing two nodes |
| `daq-install-tools` | validate a release description and prepare its install tree |

### Setup

| Command | What it does |
|---|---|
| `bootstrap.sh` | create `venv/` and install dependencies |
| `install-commands.sh` | **remote side**: install the commands into a DAQ-host account's `~/bin`, with a manifest, backups, `--status` and `--uninstall`; no dotfiles |
| `install-login.sh` | **remote side, deprecated**: install the dotfiles and commands into a DAQ-host account; the dotfiles move to [mu2edaq-bootstrap](https://github.com/Mu2e/mu2edaq-bootstrap) |
| `install-ssh-config.sh` | **client side**: install the ssh configuration on your own computer |

## How configuration works

One rule, everywhere:

```
command line  >  environment  >  .env  >  config file  >  default
```

No shell script parses YAML. They call `daq-read-config` once per value
they need, selecting it with a *command verb*:

```sh
daq-read-config -z partition_0 active-envs        # tracker trigger
daq-read-config -z partition_0 -e tracker setup   # the setup command
daq-read-config --list-verbs                      # everything available
```

So **adding a configuration field means adding a verb to
`read_config.py`**, not adding a parser to a script. That is the one
thing to know before editing this codebase.

Config files are found on a search path (`$MU2EDAQ_CONFIG_DIR`,
`./config`, `$MU2EDAQ_ROOT/config`, `~/.config/mu2edaq`,
`/etc/mu2edaq`), so a checkout, a packaged install and a per-user
override coexist. Ask what is in effect with:

```sh
daq-read-config config-file
daq-read-config config-path
```

Everything else is in [docs/CONFIGURATION.md](docs/CONFIGURATION.md),
and `.env.example` documents every environment variable.

### `~/.mu2edaq/env`: one file, several writers

Each installer records only its own keys in `~/.mu2edaq/env`, one key
at a time through `daq_env_set` (`daq-common.sh(3)`), so none of them
drops another's settings or your own lines:

| Key | Written by | Side |
|---|---|---|
| `MU2EDAQ_ROOT` | `install-commands.sh` (and the deprecated `install-login.sh`) | remote |
| `NOVNC_USER`, `MU2EDAQ_KRB5_PRINCIPAL` | `install-ssh-config.sh` | client |
| anything else | you | either |

mu2edaq-bootstrap never writes this file. Before v1.2.0,
`install-login.sh` rewrote it from scratch, dropping whatever else was
in it, such as the client keys on a home used as both client and remote.

## Repository layout

```
CMakeLists.txt         packaging and CTest (there is no compiled code)
pyproject.toml         the Python package and its entry points
bootstrap.sh           create venv/
install-commands.sh    install the commands into a shifter account's ~/bin
install-login.sh       deploy into a shifter account (deprecated)
start-daq.sh           \  the start/stop pair, kept at the top level
stop-daq.sh            /
config/                operations, tunnel and release YAML
data/                  static inventories (nodes, Kerberos principals)
docs/                  INSTALL, BUILD, CONFIGURATION, ARCHITECTURE
login/                 dotfiles installed as ~/.<name>
man/man1, man/man3     man pages for every command and API
scripts/               the commands installed into ~/bin
src/mu2edaq_shifter_tools/
                       the Python package
tests/                 pytest suite
web/                   web assets
core/                  core dumps
```

`scripts/` is the directory whose contents land on the `PATH`, so a
helper that shifters should invoke by name belongs there.

## Documentation

| Document | Covers |
|---|---|
| [docs/INSTALL.md](docs/INSTALL.md) | the three install methods, prerequisites, platform notes |
| [docs/BUILD.md](docs/BUILD.md) | venv, tests, CMake targets, CI, how to extend the toolkit |
| [docs/CONFIGURATION.md](docs/CONFIGURATION.md) | every setting, every file, every variable |
| [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) | how the pieces fit, and why they fit that way |

Man pages can be read from a checkout without installing them:

```sh
man -M "$PWD/man" start-daq.sh
man -M "$PWD/man" daq-read-config
man -M "$PWD/man" daq-common.sh   # the shared shell library, section 3
man -M "$PWD/man" mu2edaq_shifter_tools_config
```

The `-M` path must be absolute: macOS `man` changes directory before
decompressing, so a relative path silently renders an empty page. A
single page can also be opened directly:

```sh
man ./man/man1/start-daq.sh.1
```

## Testing

```sh
./bootstrap.sh --dev
python -m pytest
```

Every test runs offline; nothing contacts a DAQ node or a gateway. The
suite covers the configuration precedence on both the shell and Python
sides, every `daq-read-config` verb and its exact output shape, the
`--dry-run` paths, the installers against a home under a temporary
directory (manifest, backups, idempotence, uninstall, and the shared
`~/.mu2edaq/env`), and documentation drift — a command without a man
page, or an environment variable missing from `.env.example`, fails the
build.

## Known gaps

- **`send-run-control-command.sh` is not implemented.** Its option
  handling and port resolution are complete and tested, but the otsdaq
  gateway UDP payload format has not been transcribed, so it exits 3.
  Drive state transitions from the otsdaq web GUI instead.
- **ResourceManager does not exist.** Nothing currently prevents two
  partitions from claiming the same DTC. The design sketch is recorded
  in
  [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md#resourcemanager-design-sketch).
- **The shipped `tunnels.example.yaml` has a port collision**
  (`gateway01` and `gateway02` both use offset 3203), reproduced from
  the original `tunnels.json`. `daq-open-tunnels` warns about it; fix
  the offsets for a real deployment.

## Contributing

CI runs the Mu2e reusable `git-whitespace` and
`mu2e-format-single-pkg` workflows on every push and pull request to
`main`. **Trailing whitespace fails the build** — check with
`git diff --check` before pushing.

New commands go in `scripts/`, source `daq-common.sh`, get a man page,
and get an entry in `tests/test_docs.py` and `CMakeLists.txt`. See
[docs/BUILD.md](docs/BUILD.md#adding-to-the-toolkit).

## License

See [LICENSE](LICENSE).
