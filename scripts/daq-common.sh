#!/usr/bin/env bash
#
# daq-common.sh
#
# Shared shell library for the Mu2e DAQ shifter tools. This file is
# meant to be *sourced*, not executed:
#
#     source "$(dirname "$0")/daq-common.sh"
#
# It provides the pieces that every shifter script needs and that were
# previously copy-pasted into each one:
#
#   daq_repo_root            locate the installation root
#   daq_load_dotenv          import a .env file without clobbering the
#                            environment
#   daq_env_set / daq_env_unset
#                            change one key of ~/.mu2edaq/env (or another
#                            .env file) atomically, keeping every other
#                            line
#   daq_env_get              read one key back as daq_load_dotenv would
#   daq_config_file          resolve a config file by name, honouring
#                            the command line > environment > .env >
#                            config directory precedence
#   daq_python               the Python interpreter to use (venv first)
#   daq_read_config          query the DAQ operations YAML
#   daq_script_opts          expand $<SCRIPTNAME>_OPTS into "$@"
#   daq_die / daq_warn       diagnostics on stderr
#   daq_status_line          Pass/Fail reporting used by the login scripts
#
# See daq-common.sh(3) for the full API description.

# Guard against double-sourcing.
[ -n "${_DAQ_COMMON_SH_LOADED:-}" ] && return 0
_DAQ_COMMON_SH_LOADED=1

# Directory this library was loaded from. In a CMake install the daq-*
# console scripts are its siblings in <prefix>/bin, so daq_run_tool looks
# here before falling back to PATH.
_DAQ_COMMON_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" >/dev/null 2>&1 && pwd)"

# --- diagnostics ---------------------------------------------------------

daq_warn() { printf '%s: %s\n' "${DAQ_PROG:-daq}" "$*" >&2; }
daq_die()  { daq_warn "$*"; exit "${DAQ_EXIT_CODE:-1}"; }

# Print "<label>: " followed by Pass (green) or Fail (red) for the given
# exit status. Used by the login-time Kerberos/git scripts.
daq_status_line() {
    if [ "$1" -eq 0 ]; then
        printf '%s: \033[32mPass\033[0m\n' "$2"
    else
        printf '%s: \033[31mFail\033[0m\n' "$2"
    fi
}

# --- installation root ---------------------------------------------------

# Echo the root of the shifter-tools installation. Precedence:
#   MU2EDAQ_ROOT > walk up from this library looking for a marker
#   > ~/daq-shifter-tools
# The marker is config/daq-operations.example.yaml, which is present in
# a git checkout and in a CMake --prefix install.
daq_repo_root() {
    if [ -n "${MU2EDAQ_ROOT:-}" ]; then
        printf '%s\n' "$MU2EDAQ_ROOT"
        return 0
    fi

    local here dir
    here="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" >/dev/null 2>&1 && pwd)"
    dir="$here"
    while [ "$dir" != "/" ]; do
        if [ -e "$dir/config/daq-operations.example.yaml" ]; then
            printf '%s\n' "$dir"
            return 0
        fi
        dir="$(dirname "$dir")"
    done

    printf '%s\n' "$HOME/daq-shifter-tools"
}

# --- .env support --------------------------------------------------------

# Character sets for keys and for values written without quotes, spelled
# out: bash 3.2 matches bracket ranges in the locale's collation order,
# so in en_US.UTF-8 [a-z] also matches "B" and "é".
_DAQ_ENV_KEY_FIRST="ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz_"
_DAQ_ENV_KEY_CHARS="${_DAQ_ENV_KEY_FIRST}0123456789"
_DAQ_ENV_BARE_CHARS="${_DAQ_ENV_KEY_CHARS}./:@%+,=~-"

# _daq_dotenv_parse LINE
#
# The one place a .env line is interpreted. daq_load_dotenv and the
# daq_env_* functions all use it, so a writer can never disagree with
# the reader about which line holds a key or what its value is.
#
# If LINE is a setting, put its key and value in _daq_dotenv_key and
# _daq_dotenv_value (callers declare both local) and return 0; for a
# blank line, a comment or anything else, return 1. A line starting
# with "#" is a comment, an "export " prefix is tolerated, the key must
# be a shell identifier, and one layer of matching quotes around the
# value is stripped. Nothing else is interpreted: no escapes, no
# expansion, no trimming of white space.
#
# The patterns expand the character sets above, so they are globs on
# purpose.
# shellcheck disable=SC2254
_daq_dotenv_parse() {
    local line="$1"
    case "$line" in ''|\#*) return 1;; esac
    line="${line#export }"
    case "$line" in *=*) ;; *) return 1;; esac
    _daq_dotenv_key="${line%%=*}"
    _daq_dotenv_value="${line#*=}"
    # An empty or non-ASCII key used to reach the export below and print
    # "bad substitution" and "not a valid identifier" errors.
    case "$_daq_dotenv_key" in
        ''|[!$_DAQ_ENV_KEY_FIRST]*|*[!$_DAQ_ENV_KEY_CHARS]*) return 1;;
    esac
    case "$_daq_dotenv_value" in
        \"*\") _daq_dotenv_value="${_daq_dotenv_value#\"}"
               _daq_dotenv_value="${_daq_dotenv_value%\"}";;
        \'*\') _daq_dotenv_value="${_daq_dotenv_value#\'}"
               _daq_dotenv_value="${_daq_dotenv_value%\'}";;
    esac
    return 0
}

# Import KEY=VALUE lines from the .env files. Variables already present
# in the environment are left alone, so the environment outranks .env;
# and earlier files outrank later ones.
#
# Files are read in this order:
#   $1 (if given), else
#   $MU2EDAQ_DOTENV, ~/.mu2edaq/env, <root>/.env, ./.env
#
# ~/.mu2edaq/env is where install-commands.sh records MU2EDAQ_ROOT, so
# the commands installed into ~/bin can find their config and data.
#
# The file argument is optional and every caller omits it. A function
# called with no arguments does not inherit the caller's positional
# parameters in bash, so ${1:-} is correctly empty here.
# shellcheck disable=SC2120
daq_load_dotenv() {
    local files=""
    if [ -n "${1:-}" ]; then
        files="$1"
    else
        [ -n "${MU2EDAQ_DOTENV:-}" ] && files="$files $MU2EDAQ_DOTENV"
        files="$files $HOME/.mu2edaq/env"
        files="$files $(daq_repo_root)/.env"
        files="$files ./.env"
    fi

    local file
    for file in $files; do
        [ -f "$file" ] || continue
        _daq_load_dotenv_file "$file"
    done
}

# Read one .env file. Split out so daq_load_dotenv stays readable.
_daq_load_dotenv_file() {
    local file="$1" line _daq_dotenv_key _daq_dotenv_value
    while IFS= read -r line || [ -n "$line" ]; do
        _daq_dotenv_parse "$line" || continue
        # Anything already in the environment wins.
        if [ -z "$(eval "printf '%s' \"\${$_daq_dotenv_key:-}\"")" ]; then
            export "$_daq_dotenv_key=$_daq_dotenv_value"
        fi
    done < "$file"
}

# --- writing .env files --------------------------------------------------
#
# ~/.mu2edaq/env is shared. install-commands.sh records MU2EDAQ_ROOT in
# it, install-ssh-config.sh NOVNC_USER and MU2EDAQ_KRB5_PRINCIPAL, and an
# operator may add lines of their own; so it is only ever changed one
# key at a time, never rewritten from scratch.

# Set by daq_env_set and daq_env_unset: 1 if they rewrote the file, 0 if
# it already said what was asked and was left alone. Only the callers
# read it, hence the SC2034 directives on the functions that set it.
# shellcheck disable=SC2034
DAQ_ENV_CHANGED=0

# daq_env_get KEY [FILE]
#
# Print the value daq_load_dotenv would give KEY from FILE (default
# ~/.mu2edaq/env), ignoring the environment: the first non-empty
# definition, else an empty one. Returns 1, printing nothing, when FILE
# does not define KEY.
daq_env_get() {
    local key="${1:-}" file="${2:-$HOME/.mu2edaq/env}" found=0 value=""
    local line _daq_dotenv_key _daq_dotenv_value
    [ -f "$file" ] || return 1
    while IFS= read -r line || [ -n "$line" ]; do
        _daq_dotenv_parse "$line" || continue
        [ "$_daq_dotenv_key" = "$key" ] || continue
        [ -z "$value" ] && value="$_daq_dotenv_value"
        found=1
    done < "$file"
    [ "$found" -eq 1 ] || return 1
    printf '%s\n' "$value"
}

# daq_env_set KEY VALUE [FILE]
#
# Make FILE (default ~/.mu2edaq/env) define KEY exactly once, as VALUE,
# keeping every other line, comments included, verbatim and in order.
# An existing definition is replaced where it stands and any duplicates
# are dropped; otherwise the setting is appended. A new FILE, and its
# directory, are created. Returns 0, 1 if FILE cannot be written, or 2
# for an invalid KEY or VALUE. See _daq_env_update for how it writes.
# shellcheck disable=SC2034
daq_env_set() {
    if [ "$#" -lt 2 ]; then
        daq_warn "usage: daq_env_set KEY VALUE [FILE]"
        return 2
    fi
    local key="$1" value="$2" file="${3:-$HOME/.mu2edaq/env}"
    DAQ_ENV_CHANGED=0
    _daq_env_check_key "$key" || return 2
    # The file is line based, so a value must fit on one line. Other
    # control characters are refused too: Python's splitlines(), which
    # mu2edaq_shifter_tools.config reads the file with, splits on \v and
    # \f as well.
    case "$value" in
        *[[:cntrl:]]*)
            daq_warn "the value for $key contains a control character"
            return 2;;
    esac
    _daq_env_update "$file" "$key" "$value"
}

# daq_env_unset KEY [FILE]
#
# Remove every definition of KEY from FILE (default ~/.mu2edaq/env),
# keeping every other line. A missing FILE, or one without KEY, is left
# alone. Returns as daq_env_set does.
# shellcheck disable=SC2034
daq_env_unset() {
    if [ "$#" -lt 1 ]; then
        daq_warn "usage: daq_env_unset KEY [FILE]"
        return 2
    fi
    local key="$1" file="${2:-$HOME/.mu2edaq/env}"
    DAQ_ENV_CHANGED=0
    _daq_env_check_key "$key" || return 2
    _daq_env_update "$file" "$key"
}

# shellcheck disable=SC2254
_daq_env_check_key() {
    case "$1" in
        ''|[!$_DAQ_ENV_KEY_FIRST]*|*[!$_DAQ_ENV_KEY_CHARS]*)
            daq_warn "invalid key '$1': a key must match [A-Za-z_][A-Za-z0-9_]*"
            return 1;;
    esac
    return 0
}

# Print VALUE as it must be written for _daq_dotenv_parse to read it back
# unchanged: bare when it holds only _DAQ_ENV_BARE_CHARS (paths, user
# names, principals), otherwise in single quotes. The parser strips
# exactly one layer of matching quotes and processes no escapes, so the
# single quotes protect any value, even one containing ' or starting or
# ending with spaces (which Python's reader would otherwise strip).
# shellcheck disable=SC2254
_daq_env_quote() {
    case "$1" in
        *[!$_DAQ_ENV_BARE_CHARS]*) printf "'%s'" "$1";;
        *)                         printf '%s' "$1";;
    esac
}

# _daq_env_update FILE KEY [VALUE]
#
# The writer behind daq_env_set (with VALUE) and daq_env_unset (without).
# Nothing is written when FILE already says what was asked. Otherwise the
# new content goes to a temporary file in FILE's directory, mode 600,
# which is then renamed over FILE: a reader sees the old file or the new
# one, never a partial one. A symbolic link at FILE is replaced by a
# regular file. Two writers running at the same moment can still lose
# one update; the installers that call this are run by hand, one at a
# time.
# shellcheck disable=SC2034
_daq_env_update() {
    local file="$1" key="$2" setting=0 value="" entry=""
    local matches=0 same=0 found=0 ok=1 dir tmp
    local line _daq_dotenv_key _daq_dotenv_value
    if [ "$#" -ge 3 ]; then
        setting=1
        value="$3"
        entry="$key=$(_daq_env_quote "$value")"
    fi

    if [ -e "$file" ] && [ ! -f "$file" ]; then
        daq_warn "$file is not a regular file"
        return 1
    fi

    if [ -f "$file" ]; then
        while IFS= read -r line || [ -n "$line" ]; do
            _daq_dotenv_parse "$line" || continue
            [ "$_daq_dotenv_key" = "$key" ] || continue
            matches=$((matches + 1))
            [ "$_daq_dotenv_value" = "$value" ] && same=1
        done < "$file"
    fi
    if [ "$setting" -eq 1 ]; then
        [ "$matches" -eq 1 ] && [ "$same" -eq 1 ] && return 0
    else
        [ "$matches" -eq 0 ] && return 0
    fi

    dir="$(dirname -- "$file")"
    if ! mkdir -p -- "$dir" ||
       ! tmp="$(mktemp "$dir/.$(basename -- "$file").XXXXXX")"; then
        daq_warn "could not write $file"
        return 1
    fi
    {
        if [ -f "$file" ]; then
            while IFS= read -r line || [ -n "$line" ]; do
                if _daq_dotenv_parse "$line" && [ "$_daq_dotenv_key" = "$key" ]; then
                    # The first definition keeps its place; the rest go.
                    if [ "$setting" -eq 1 ] && [ "$found" -eq 0 ]; then
                        printf '%s\n' "$entry" || ok=0
                    fi
                    found=1
                    continue
                fi
                printf '%s\n' "$line" || ok=0
            done < "$file"
        else
            printf '%s\n' \
                "# Settings for the Mu2e DAQ tools, read as a .env file by" \
                "# daq-common.sh(3) and mu2edaq_shifter_tools.config. The installers" \
                "# change only their own keys here; every other line is kept." || ok=0
        fi
        if [ "$setting" -eq 1 ] && [ "$found" -eq 0 ]; then
            printf '%s\n' "$entry" || ok=0
        fi
    } > "$tmp" || ok=0

    if [ "$ok" -eq 1 ] && chmod 600 "$tmp" && mv -f -- "$tmp" "$file"; then
        DAQ_ENV_CHANGED=1
        return 0
    fi
    rm -f -- "$tmp"
    daq_warn "could not write $file"
    return 1
}

# --- configuration files -------------------------------------------------

# Echo the config search path, one directory per line.
daq_config_path() {
    local root
    root="$(daq_repo_root)"
    [ -n "${MU2EDAQ_CONFIG_DIR:-}" ] && printf '%s\n' "$MU2EDAQ_CONFIG_DIR"
    printf '%s\n' "$PWD/config"
    printf '%s\n' "$root/config"
    printf '%s\n' "$HOME/.config/mu2edaq"
    printf '%s\n' "/etc/mu2edaq"
}

# daq_config_file NAME [EXPLICIT]
#
# Resolve a configuration file. If EXPLICIT is non-empty it is used
# as-is (with ~ expanded) and must exist. Otherwise NAME is looked for
# in each directory of daq_config_path in order. Echoes the path, or
# fails with status 1 and a message on stderr.
daq_config_file() {
    local name="$1" explicit="${2:-}" dir candidate

    if [ -n "$explicit" ]; then
        # Expand a leading ~ ourselves: a quoted "~/x" is not expanded
        # by the shell, and this was a long-standing bug in the old
        # scripts, whose default config path was the literal string
        # "~/daq-shifter-tools/daq-operations.yaml".
        # The "~/" here is a literal glob pattern being matched, not an
        # expansion; and the pattern in ${var#'~/'} must stay quoted or
        # bash tilde-expands the pattern itself.
        # shellcheck disable=SC2088
        case "$explicit" in "~/"*) explicit="$HOME/${explicit#'~/'}";; esac
        if [ -f "$explicit" ]; then
            printf '%s\n' "$explicit"
            return 0
        fi
        daq_warn "config file not found: $explicit"
        return 1
    fi

    while IFS= read -r dir; do
        [ -n "$dir" ] || continue
        candidate="$dir/$name"
        if [ -f "$candidate" ]; then
            printf '%s\n' "$candidate"
            return 0
        fi
    done <<< "$(daq_config_path)"

    daq_warn "no $name found on the config search path:"
    daq_config_path | sed 's/^/  /' >&2
    return 1
}

# --- Python --------------------------------------------------------------

# Echo the Python interpreter to use: the project venv if it has been
# bootstrapped, else PYTHON from the environment, else python3.
daq_python() {
    local root
    root="$(daq_repo_root)"
    if [ -x "$root/venv/bin/python" ]; then
        printf '%s\n' "$root/venv/bin/python"
    elif [ -n "${PYTHON:-}" ]; then
        printf '%s\n' "$PYTHON"
    else
        printf '%s\n' "python3"
    fi
}

# Verify the Python utilities can run, i.e. that PyYAML and click are
# importable. Returns non-zero with advice if the venv is missing.
daq_require_python_deps() {
    local py
    py="$(daq_python)"
    if "$py" -c 'import yaml, click' >/dev/null 2>&1; then
        return 0
    fi
    if PYTHONPATH="$(daq_repo_root)/src${PYTHONPATH:+:$PYTHONPATH}" \
        "$py" -c 'import yaml, click' >/dev/null 2>&1; then
        return 0
    fi
    daq_warn "PyYAML and click are required; run $(daq_repo_root)/bootstrap.sh"
    return 1
}

# Run a module from the mu2edaq_shifter_tools package. Prefers an
# installed console script, then falls back to running the package out
# of the source tree so an un-installed checkout still works.
# Usage: daq_run_tool MODULE CONSOLE_SCRIPT [ARGS...]
daq_run_tool() {
    local module="$1" console="$2"; shift 2
    local root py
    root="$(daq_repo_root)"
    py="$(daq_python)"

    if [ -x "$root/venv/bin/$console" ]; then
        "$root/venv/bin/$console" "$@"
    elif [ -x "${_DAQ_COMMON_DIR:-}/$console" ]; then
        "$_DAQ_COMMON_DIR/$console" "$@"
    elif command -v "$console" >/dev/null 2>&1; then
        "$console" "$@"
    else
        PYTHONPATH="$root/src${PYTHONPATH:+:$PYTHONPATH}" \
            "$py" -m "mu2edaq_shifter_tools.$module" "$@"
    fi
}

# daq_read_config [ARGS...] -- query the operations YAML.
daq_read_config() {
    daq_run_tool read_config daq-read-config "$@"
}

# --- option handling -----------------------------------------------------

# Echo the contents of $<SCRIPTNAME>_OPTS for the calling script, so
# options can be supplied from the environment as well as the command
# line. start-daq.sh reads $START_DAQ_SH_OPTS, and for backwards
# compatibility with the pre-rename scripts also $START_DAQ_OPTS.
daq_script_opts() {
    local prog="${1:-${DAQ_PROG:-$(basename "$0")}}"
    local modern legacy
    modern="$(printf '%s' "$prog" | tr 'a-z.-' 'A-Z__')_OPTS"
    legacy="$(printf '%s' "${prog%.sh}" | tr 'a-z.-' 'A-Z__')_OPTS"
    local value
    value="$(eval "printf '%s' \"\${$modern:-}\"")"
    if [ -z "$value" ] && [ "$modern" != "$legacy" ]; then
        value="$(eval "printf '%s' \"\${$legacy:-}\"")"
    fi
    printf '%s\n' "$value"
}

# Confirm a disruptive action unless assume_yes is set. Usage:
#   daq_confirm "$assume_yes" "Restart the VNC servers on host?" || exit 0
daq_confirm() {
    local assume_yes="$1" prompt="$2" reply
    [ "$assume_yes" = "1" ] && return 0
    printf '%s [y/N] ' "$prompt"
    read -r reply
    case "$reply" in [yY]|[yY][eE][sS]) return 0;; *) return 1;; esac
}
