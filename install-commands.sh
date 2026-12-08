#!/usr/bin/env bash
#
# install-commands.sh
#
# REMOTE SIDE: install the Mu2e DAQ shifter commands into the ~/bin of a
# shared account on a DAQ host. It never touches a dotfile: the login
# files of those accounts come from mu2edaq-bootstrap
# (https://github.com/Mu2e/mu2edaq-bootstrap), whose packages step runs
# "install-commands.sh --yes" from its own checkout of this repository.
#
#   * scripts/*      -> <bin>/<name>      mode 755, except the login
#                                         helpers named below
#   * start-daq.sh   -> <bin>/start-daq.sh
#   * stop-daq.sh    -> <bin>/stop-daq.sh
#   * MU2EDAQ_ROOT   -> ~/.mu2edaq/env    set by key with daq_env_set;
#                                         every other line is kept
#   * the manifest   -> ~/.mu2edaq/manifests/mu2edaq-shifter-tools.manifest
#                                         "<sha256>  <path>" for each
#                                         installed file, the path relative
#                                         to the home
#
# get_krb_principal.sh, get_krb_daq_principal.sh and set_git_env.sh are
# not installed: they belong to the login, which mu2edaq-bootstrap now
# provides. Copies that install-login.sh put in ~/bin are left alone.
#
# A file in <bin> that is about to be overwritten is first copied to
# ~/.mu2edaq/backups/<UTC>/<path>; no .bak file is left beside it.
# Replacing a file this script did not install, or one changed since it
# did, needs --yes or a "y" at the prompt; updating its own unchanged
# files does not. A command the checkout no longer ships is removed when
# unchanged. A run that would change nothing writes nothing.
#
# Configuration precedence: command line > environment > default. The
# .env tier is not read: ~/.mu2edaq/env is the file this script writes.
#
#   -d, --home DIR   the account's home           (env MU2EDAQ_INSTALL_HOME,
#                                                  default $HOME)
#   -b, --bin  DIR   install the commands here    (env MU2EDAQ_INSTALL_BIN,
#                                                  default <home>/bin)
#   -r, --root DIR   record DIR as MU2EDAQ_ROOT   (default: this checkout)
#   -N, --no-env     leave ~/.mu2edaq/env alone
#   -n, --dry-run    show what would be done, change nothing
#   -y, --yes        replace or remove files without asking
#       --uninstall  remove the commands this script installed
#       --status     report the installation and any drift
#       --json       with --status: one JSON object on stdout
#   -h, --help       show this help and exit
#       --version    show the version and exit
#
# See install-commands.sh(1).

set -u

DAQ_PROG="install-commands.sh"
VERSION="1.2.0"
PACKAGE="mu2edaq-shifter-tools"
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" >/dev/null 2>&1 && pwd)"
SCRIPTS_SRC="$SCRIPT_DIR/scripts"

# Top-level commands that also belong on the PATH.
TOPLEVEL_COMMANDS="start-daq.sh stop-daq.sh"
# Sourced by the login; mu2edaq-bootstrap provides them from v1.2.0 on.
LOGIN_HELPERS="get_krb_principal.sh get_krb_daq_principal.sh set_git_env.sh"
ENV_KEY="MU2EDAQ_ROOT"
MANIFEST_SCHEMA="$PACKAGE/manifest/1"
STATUS_SCHEMA="$PACKAGE/install-commands-status/1"

home="${MU2EDAQ_INSTALL_HOME:-$HOME}"
bin_dir="${MU2EDAQ_INSTALL_BIN:-}"
record_root="$SCRIPT_DIR"
write_env=1
dry_run=0
assume_yes=0
mode=install
json=0

USAGE="\
usage: $(basename "$0") [-d home] [-b bin] [-r root] [-N] [-n] [-y]
       $(basename "$0") --uninstall [-d home] [-N] [-n] [-y]
       $(basename "$0") --status [--json] [-d home]

REMOTE SIDE: install the shifter commands into the ~/bin of a DAQ-host
account, record MU2EDAQ_ROOT in ~/.mu2edaq/env by key, and keep a
manifest of what was installed. No dotfile is touched.

  -d, --home DIR   the account's home          (default: \$HOME)
  -b, --bin  DIR   install the commands here   (default: <home>/bin)
  -r, --root DIR   record DIR as MU2EDAQ_ROOT  (default: this checkout)
  -N, --no-env     leave <home>/.mu2edaq/env alone
  -n, --dry-run    show what would be done, change nothing
  -y, --yes        replace or remove files without asking
      --uninstall  remove the commands this script installed
      --status     report the installation and any drift
      --json       with --status: one JSON object on stdout
  -h, --help       show this help and exit
      --version    show the version and exit

Overwritten files are backed up to <home>/.mu2edaq/backups/<UTC>/.
"

usage_error() {
    echo "$DAQ_PROG: $*" >&2
    printf '%s' "$USAGE" >&2
    exit 2
}

set_mode() {
    [ "$mode" = install ] || [ "$mode" = "$1" ] \
        || usage_error "--uninstall and --status cannot be combined"
    mode="$1"
}

while [ -n "${1:-}" ]; do
    case "$1" in
        -d|--home)    shift; home="${1:-}"
                      [ -n "$home" ] || usage_error "--home needs a directory";;
        -b|--bin)     shift; bin_dir="${1:-}"
                      [ -n "$bin_dir" ] || usage_error "--bin needs a directory";;
        -r|--root)    shift; record_root="${1:-}"
                      [ -n "$record_root" ] || usage_error "--root needs a directory";;
        -N|--no-env)  write_env=0;;
        -n|--dry-run) dry_run=1;;
        -y|--yes)     assume_yes=1;;
        --uninstall)  set_mode uninstall;;
        --status)     set_mode status;;
        --json)       json=1;;
        -h|--help)    printf '%s' "$USAGE"; exit 0;;
        --version)    echo "install-commands.sh ($PACKAGE) $VERSION"; exit 0;;
        *)            usage_error "unknown option: $1";;
    esac
    shift
done
[ "$json" -eq 0 ] || [ "$mode" = status ] || usage_error "--json goes with --status"

# --- The shared library -----------------------------------------------------
# daq_env_set and friends write ~/.mu2edaq/env. Use the library of this
# checkout (or, in a CMake install, the one beside this script), never the
# copy in ~/bin that this script is about to replace.
common_lib=""
for candidate in "$SCRIPTS_SRC/daq-common.sh" "$SCRIPT_DIR/daq-common.sh"; do
    if [ -f "$candidate" ]; then
        common_lib="$candidate"
        break
    fi
done
# shellcheck source=scripts/daq-common.sh
if [ -z "$common_lib" ] || ! . "$common_lib" || ! command -v daq_env_set >/dev/null 2>&1; then
    echo "$DAQ_PROG: cannot load daq_env_set from daq-common.sh; run this from a checkout" >&2
    exit 1
fi

# --- Paths -------------------------------------------------------------------

# Make a path absolute without requiring it to exist; an existing
# directory is normalised the way cd sees it.
absolute() {
    local p="$1" q
    case "$p" in /*) ;; *) p="$PWD/$p";; esac
    if [ -d "$p" ] && q="$(cd -- "$p" >/dev/null 2>&1 && pwd)"; then
        p="$q"
    fi
    while [ "${#p}" -gt 1 ] && [ "${p%/}" != "$p" ]; do p="${p%/}"; done
    printf '%s\n' "$p"
}

# Print the absolute DIR with symbolic links resolved in its deepest
# existing ancestor, so that a directory still to be created resolves too.
physical() {
    local p="$1" rest=""
    while [ "$p" != / ] && [ ! -d "$p" ]; do
        rest="/${p##*/}$rest"
        p="${p%/*}"
        [ -n "$p" ] || p=/
    done
    p="$(cd -P -- "$p" >/dev/null 2>&1 && pwd)" || return 1
    printf '%s\n' "${p%/}$rest"
}

# Print DIR relative to the home (empty for the home itself), or fail
# when DIR is outside it. Paths reached through a symbolic link, such as
# /home -> /nfs/home, are compared physically as well.
relative_to_home() {
    local p="$1" hp pp
    case "$p" in
        "$home")   printf '\n'; return 0;;
        "$home"/*) printf '%s\n' "${p#"$home"/}"; return 0;;
    esac
    hp="$(physical "$home")" || return 1
    pp="$(physical "$p")" || return 1
    case "$pp" in
        "$hp")   printf '\n'; return 0;;
        "$hp"/*) printf '%s\n' "${pp#"$hp"/}"; return 0;;
    esac
    return 1
}

home="$(absolute "$home")"
[ -n "$bin_dir" ] || bin_dir="$home/bin"
bin_dir="$(absolute "$bin_dir")"
record_root="$(absolute "$record_root")"

mu2edaq_dir="$home/.mu2edaq"
env_file="$mu2edaq_dir/env"
manifest_dir="$mu2edaq_dir/manifests"
manifest="$manifest_dir/$PACKAGE.manifest"
backup_dir="$mu2edaq_dir/backups/$(date -u +%Y%m%dT%H%M%SZ)"

# --- Hashing -----------------------------------------------------------------

sha256_tool=""
for candidate in sha256sum shasum; do
    if command -v "$candidate" >/dev/null 2>&1; then
        sha256_tool="$candidate"
        break
    fi
done
[ -n "$sha256_tool" ] || daq_die "need sha256sum or shasum"

# Print the sha256 of FILE (through a symbolic link); fail if unreadable.
sha256_of() {
    local out
    [ -f "$1" ] && [ -r "$1" ] || return 1
    if [ "$sha256_tool" = shasum ]; then
        out="$(shasum -a 256 < "$1")" || return 1
    else
        out="$(sha256sum < "$1")" || return 1
    fi
    printf '%s\n' "${out%% *}"
}

is_sha256() {
    [ "${#1}" -eq 64 ] || return 1
    case "$1" in *[!0123456789abcdef]*) return 1;; esac
    return 0
}

# --- The manifest --------------------------------------------------------------
# Comment lines carry "# key=value" metadata; every other line is
# "<sha256>  <path relative to the home>", sorted with LC_ALL=C, the
# format of mu2edaq-bootstrap's own MANIFEST.

m_count=0
m_hash=()
m_path=()
m_version=""
m_installed_at=""
m_bin=""
m_root=""
m_env_key=""
m_found=""

read_manifest() {
    local line hash path
    m_count=0
    [ -f "$manifest" ] || return 1
    while IFS= read -r line || [ -n "$line" ]; do
        case "$line" in
            '# version='*)      m_version="${line#'# version='}";;
            '# installed_at='*) m_installed_at="${line#'# installed_at='}";;
            '# bin='*)          m_bin="${line#'# bin='}";;
            '# root='*)         m_root="${line#'# root='}";;
            '# env_key='*)      m_env_key="${line#'# env_key='}";;
            '#'*|'')            ;;
            *)
                hash="${line%%  *}"
                path="${line#*  }"
                # Refuse anything that could point outside the home.
                case "/$path/" in */../*|*/./*|//*) path="";; esac
                if is_sha256 "$hash" && [ -n "$path" ] && [ "$path" != "$line" ]; then
                    m_hash[m_count]="$hash"
                    m_path[m_count]="$path"
                    m_count=$((m_count + 1))
                else
                    daq_warn "ignoring a malformed line in $manifest: $line"
                fi;;
        esac
    done < "$manifest"
    return 0
}

# Set m_found to the recorded hash of REL; fail when REL is not listed.
manifest_lookup() {
    local i=0
    m_found=""
    while [ "$i" -lt "$m_count" ]; do
        if [ "${m_path[i]}" = "$1" ]; then
            m_found="${m_hash[i]}"
            return 0
        fi
        i=$((i + 1))
    done
    return 1
}

# --- What this checkout ships --------------------------------------------------

s_count=0
s_src=()
s_name=()

is_login_helper() {
    case " $LOGIN_HELPERS " in *" $1 "*) return 0;; esac
    return 1
}

collect_sources() {
    local src name
    s_count=0
    for src in "$SCRIPTS_SRC"/*; do
        [ -f "$src" ] || continue
        name="${src##*/}"
        is_login_helper "$name" && continue
        s_src[s_count]="$src"
        s_name[s_count]="$name"
        s_count=$((s_count + 1))
    done
    for name in $TOPLEVEL_COMMANDS; do
        src="$SCRIPT_DIR/$name"
        if [ -f "$src" ]; then
            s_src[s_count]="$src"
            s_name[s_count]="$name"
            s_count=$((s_count + 1))
        else
            daq_warn "$src is missing, skipping it"
        fi
    done
}

# --- Planning ------------------------------------------------------------------
# Each planned file gets one action:
#   install  absent from <bin>
#   same     identical already; nothing to write
#   mode     identical but not executable; chmod 755
#   update   differs, and is the unchanged file this script installed
#   replace  differs, and this script did not install it or it changed
#            since; needs --yes or a "y"
#   blocked  a directory is in the way

p_count=0
p_src=()
p_rel=()
p_hash=()
p_action=()
p_note=()

plan_install() {
    local i=0 src name rel dest hash dest_hash action note
    p_count=0
    while [ "$i" -lt "$s_count" ]; do
        src="${s_src[i]}"
        name="${s_name[i]}"
        rel="${bin_rel:+$bin_rel/}$name"
        dest="$bin_dir/$name"
        hash="$(sha256_of "$src")" || daq_die "cannot read $src"
        action=install
        note=""
        if [ -d "$dest" ] && [ ! -L "$dest" ]; then
            action=blocked
            note="a directory is in the way"
        elif [ -e "$dest" ] || [ -L "$dest" ]; then
            dest_hash="$(sha256_of "$dest")" || dest_hash=""
            if [ "$dest_hash" = "$hash" ]; then
                if [ -x "$dest" ]; then action=same; else action=mode; fi
            elif manifest_lookup "$rel" && [ "$m_found" = "$dest_hash" ]; then
                action=update
            elif manifest_lookup "$rel"; then
                action=replace
                note="changed since install-commands.sh installed it"
            else
                action=replace
                note="not installed by install-commands.sh"
            fi
        fi
        p_src[p_count]="$src"
        p_rel[p_count]="$rel"
        p_hash[p_count]="$hash"
        p_action[p_count]="$action"
        p_note[p_count]="$note"
        p_count=$((p_count + 1))
        i=$((i + 1))
    done
}

in_plan() {
    local i=0
    while [ "$i" -lt "$p_count" ]; do
        [ "${p_rel[i]}" = "$1" ] && return 0
        i=$((i + 1))
    done
    return 1
}

# Manifest entries to take away: every one for --uninstall (ALL=all),
# otherwise those this checkout no longer ships. Actions:
#   remove   unchanged since installed; deleted
#   keep     changed since; left in place and no longer tracked
#   missing  already gone
r_count=0
r_rel=()
r_hash=()
r_action=()

plan_removals() {
    local i=0 rel dest dest_hash action
    r_count=0
    while [ "$i" -lt "$m_count" ]; do
        rel="${m_path[i]}"
        if [ "$1" = all ] || ! in_plan "$rel"; then
            dest="$home/$rel"
            if [ ! -e "$dest" ] && [ ! -L "$dest" ]; then
                action=missing
            elif dest_hash="$(sha256_of "$dest")" && [ "$dest_hash" = "${m_hash[i]}" ]; then
                action=remove
            else
                action=keep
            fi
            r_rel[r_count]="$rel"
            r_hash[r_count]="${m_hash[i]}"
            r_action[r_count]="$action"
            r_count=$((r_count + 1))
        fi
        i=$((i + 1))
    done
}

count_actions() {   # count_actions p|r ACTION
    local i=0 n=0 action
    if [ "$1" = p ]; then
        while [ "$i" -lt "$p_count" ]; do
            [ "${p_action[i]}" = "$2" ] && n=$((n + 1))
            i=$((i + 1))
        done
    else
        while [ "$i" -lt "$r_count" ]; do
            [ "${r_action[i]}" = "$2" ] && n=$((n + 1))
            i=$((i + 1))
        done
    fi
    echo "$n"
}

# --- Doing -------------------------------------------------------------------

# Ask PROMPT on the terminal. Without one there is nobody to answer, and
# an unattended run (mu2edaq-bootstrap passes --yes) must not hang or
# guess, so that counts as "no".
confirm() {
    if [ ! -t 0 ]; then
        echo "Not asking \"$1\": standard input is not a terminal."
        return 1
    fi
    daq_confirm 0 "$1"
}

# Copy <home>/REL into this run's backup directory, keeping REL as its
# path there. A copy already made in the same second is kept.
backup_file() {
    local rel="$1" saved="$backup_dir/$1"
    if [ ! -d "$backup_dir" ]; then
        mkdir -p -- "${backup_dir%/*}" || return 1
        mkdir -m 700 -- "$backup_dir" 2>/dev/null || [ -d "$backup_dir" ] || return 1
    fi
    if [ -e "$saved" ] || [ -L "$saved" ]; then
        return 0
    fi
    mkdir -p -- "$(dirname -- "$saved")" && cp -pP -- "$home/$rel" "$saved"
}

# Install SRC as DEST, mode 755, by renaming a copy over it: a shell
# running the old file keeps reading the old inode, and a symbolic link
# at DEST is replaced rather than followed.
install_file() {
    local src="$1" dest="$2" tmp
    tmp="$(mktemp "${dest%/*}/.${dest##*/}.XXXXXX")" || return 1
    if cp -- "$src" "$tmp" && chmod 755 "$tmp" && mv -f -- "$tmp" "$dest"; then
        return 0
    fi
    rm -f -- "$tmp"
    return 1
}

# The manifest of the planned state: every installed file, plus entries
# whose removal failed, so they are not forgotten.
render_manifest() {
    local i=0
    printf '%s\n' \
        "# $PACKAGE manifest, written by install-commands.sh. Do not edit." \
        "# One \"<sha256>  <path relative to the home>\" line per installed file." \
        "# schema=$MANIFEST_SCHEMA" \
        "# version=$VERSION" \
        "# installed_at=$1" \
        "# bin=$bin_rel" \
        "# root=$record_root" \
        "# env_key=$env_key"
    {
        while [ "$i" -lt "$p_count" ]; do
            case "${p_action[i]}" in
                blocked|failed) ;;
                *) printf '%s  %s\n' "${p_hash[i]}" "${p_rel[i]}";;
            esac
            i=$((i + 1))
        done
        i=0
        while [ "$i" -lt "$r_count" ]; do
            [ "${r_action[i]}" = failed ] && printf '%s  %s\n' "${r_hash[i]}" "${r_rel[i]}"
            i=$((i + 1))
        done
    } | LC_ALL=C sort -t ' ' -k 3
}

# Does the manifest on disk already say this, apart from its timestamp?
manifest_is_current() {
    [ -f "$manifest" ] || return 1
    [ "$(render_manifest - | grep -v '^# installed_at=')" = \
      "$(grep -v '^# installed_at=' "$manifest")" ]
}

write_manifest() {
    local tmp
    mkdir -p -- "$manifest_dir" || return 1
    tmp="$(mktemp "$manifest_dir/.$PACKAGE.manifest.XXXXXX")" || return 1
    if render_manifest "$(date -u +%Y-%m-%dT%H:%M:%SZ)" > "$tmp" &&
       chmod 644 "$tmp" && mv -f -- "$tmp" "$manifest"; then
        return 0
    fi
    rm -f -- "$tmp"
    return 1
}

# --- install -----------------------------------------------------------------

do_install() {
    local i n_replace n_same n_change env_now env_action failures=0 rel dest

    bin_rel="$(relative_to_home "$bin_dir")" \
        || usage_error "--bin $bin_dir is not inside --home $home; the manifest records paths relative to the home"
    [ -d "$SCRIPTS_SRC" ] || daq_die "missing source directory: $SCRIPTS_SRC; run this from a checkout"

    read_manifest || true
    collect_sources
    plan_install
    plan_removals shipped

    env_key=""
    env_action="skip"
    if [ "$write_env" -eq 1 ]; then
        env_key="$ENV_KEY"
        [ -f "$record_root/config/daq-operations.example.yaml" ] \
            || daq_warn "warning: $record_root has no config/daq-operations.example.yaml; is it a shifter-tools root?"
        env_now="$(daq_env_get "$ENV_KEY" "$env_file")" || env_now=""
        if [ "$env_now" = "$record_root" ]; then
            env_action="same"
        else
            env_action="change"
        fi
    fi

    # --- the plan
    echo "Installing $PACKAGE $VERSION commands"
    echo "  from $SCRIPT_DIR"
    echo "  into $bin_dir"
    n_same=0
    i=0
    while [ "$i" -lt "$p_count" ]; do
        case "${p_action[i]}" in
            same)    n_same=$((n_same + 1));;
            install) printf '  + install  %s\n' "${p_rel[i]}";;
            update)  printf '  + update   %s\n' "${p_rel[i]}";;
            mode)    printf '  + chmod    %s  (not executable)\n' "${p_rel[i]}";;
            replace) printf '  + replace  %s  (%s)\n' "${p_rel[i]}" "${p_note[i]}";;
            blocked) printf '  ! skip     %s  (%s)\n' "${p_rel[i]}" "${p_note[i]}";;
        esac
        i=$((i + 1))
    done
    i=0
    while [ "$i" -lt "$r_count" ]; do
        case "${r_action[i]}" in
            remove) printf '  - remove   %s  (no longer shipped)\n' "${r_rel[i]}";;
            keep)   printf '  ! keep     %s  (no longer shipped, but changed since it was installed)\n' "${r_rel[i]}";;
        esac
        i=$((i + 1))
    done
    [ "$n_same" -gt 0 ] && echo "  = $n_same already up to date"
    echo "  not installed: $LOGIN_HELPERS"
    echo "    (login helpers; the login comes from mu2edaq-bootstrap)"

    case "$env_action" in
        same)   echo "  = $ENV_KEY=$record_root already in $env_file";;
        change) echo "  + set $ENV_KEY=$record_root in $env_file (other keys kept)";;
        skip)   echo "  = $env_file left alone (--no-env)";;
    esac
    if manifest_is_current; then
        echo "  = manifest $manifest is up to date"
    else
        echo "  + write manifest $manifest"
    fi

    n_replace="$(count_actions p replace)"
    n_change=$(( $(count_actions p update) + n_replace ))
    [ "$n_change" -gt 0 ] && echo "  overwritten files are backed up to $backup_dir/"

    # --- confirmation, for files this script does not own
    if [ "$n_replace" -gt 0 ] && [ "$assume_yes" -eq 0 ]; then
        echo ""
        echo "$n_replace file(s) in $bin_dir were not installed by install-commands.sh,"
        echo "or were changed after it installed them. Each is backed up before it is replaced."
        if [ "$dry_run" -eq 1 ]; then
            echo "A real run asks before replacing them; --yes skips the question."
        elif ! confirm "Replace them?"; then
            echo "Nothing was changed. Rerun with --yes to replace them."
            exit 1
        fi
    fi

    echo ""
    if [ "$dry_run" -eq 1 ]; then
        echo "Dry run: nothing was changed."
        return 0
    fi

    # --- the commands
    i=0
    while [ "$i" -lt "$p_count" ]; do
        rel="${p_rel[i]}"
        dest="$home/$rel"
        case "${p_action[i]}" in
            install)
                if ! mkdir -p -- "$bin_dir" || ! install_file "${p_src[i]}" "$dest"; then
                    p_action[i]=failed
                fi;;
            update|replace)
                if ! backup_file "$rel"; then
                    daq_warn "could not back up $dest; leaving it as it is"
                    p_action[i]=failed
                elif ! install_file "${p_src[i]}" "$dest"; then
                    p_action[i]=failed
                fi;;
            mode)
                chmod 755 "$dest" || p_action[i]=failed;;
            blocked)
                daq_warn "not installed: $dest is a directory"
                failures=$((failures + 1));;
        esac
        if [ "${p_action[i]}" = failed ]; then
            daq_warn "could not install $dest"
            failures=$((failures + 1))
        fi
        i=$((i + 1))
    done

    # --- what the checkout no longer ships
    i=0
    while [ "$i" -lt "$r_count" ]; do
        rel="${r_rel[i]}"
        case "${r_action[i]}" in
            remove)
                if ! rm -f -- "$home/$rel"; then
                    daq_warn "could not remove $home/$rel"
                    r_action[i]=failed
                    failures=$((failures + 1))
                fi;;
            keep)
                daq_warn "left in place: $home/$rel (no longer shipped, but changed since it was installed)";;
        esac
        i=$((i + 1))
    done

    # --- MU2EDAQ_ROOT
    if [ "$write_env" -eq 1 ] && ! daq_env_set "$ENV_KEY" "$record_root" "$env_file"; then
        daq_warn "could not record $ENV_KEY in $env_file"
        failures=$((failures + 1))
    fi

    # --- the manifest
    if ! manifest_is_current && ! write_manifest; then
        daq_warn "could not write $manifest"
        failures=$((failures + 1))
    fi

    if [ "$failures" -gt 0 ]; then
        echo "Done, with $failures problem(s); see above."
        exit 1
    fi
    echo "Done."
    return 0
}

# --- uninstall ---------------------------------------------------------------

do_uninstall() {
    local i rel n_remove n_keep env_now unset_env=0 failures=0

    if ! read_manifest; then
        echo "Nothing to uninstall: there is no manifest at $manifest"
        return 0
    fi
    p_count=0
    plan_removals all

    echo "Uninstalling the $PACKAGE commands listed in $manifest"
    i=0
    while [ "$i" -lt "$r_count" ]; do
        case "${r_action[i]}" in
            remove)  printf '  - remove   %s\n' "${r_rel[i]}";;
            keep)    printf '  ! keep     %s  (changed since it was installed)\n' "${r_rel[i]}";;
            missing) printf '  = gone     %s  (already missing)\n' "${r_rel[i]}";;
        esac
        i=$((i + 1))
    done

    # MU2EDAQ_ROOT goes only if this script recorded it and it still
    # points where it was recorded.
    if [ "$write_env" -eq 0 ]; then
        echo "  = $env_file left alone (--no-env)"
    elif [ "$m_env_key" = "$ENV_KEY" ] && env_now="$(daq_env_get "$ENV_KEY" "$env_file")" \
         && [ "$env_now" = "$m_root" ]; then
        unset_env=1
        echo "  - unset $ENV_KEY in $env_file (other keys kept)"
    else
        echo "  = $ENV_KEY in $env_file left alone (not the value this script recorded)"
    fi
    echo "  - remove the manifest; backups in $mu2edaq_dir/backups are kept"

    n_remove="$(count_actions r remove)"
    n_keep="$(count_actions r keep)"
    if [ "$n_remove" -gt 0 ] && [ "$assume_yes" -eq 0 ] && [ "$dry_run" -eq 0 ] && \
       ! confirm "Remove $n_remove command(s) from $home?"; then
        echo "Nothing was changed. Rerun with --yes to uninstall without asking."
        exit 1
    fi

    echo ""
    if [ "$dry_run" -eq 1 ]; then
        echo "Dry run: nothing was changed."
        return 0
    fi

    i=0
    while [ "$i" -lt "$r_count" ]; do
        rel="${r_rel[i]}"
        if [ "${r_action[i]}" = remove ] && ! rm -f -- "$home/$rel"; then
            daq_warn "could not remove $home/$rel"
            failures=$((failures + 1))
        fi
        i=$((i + 1))
    done
    if [ "$unset_env" -eq 1 ] && ! daq_env_unset "$ENV_KEY" "$env_file"; then
        daq_warn "could not remove $ENV_KEY from $env_file"
        failures=$((failures + 1))
    fi
    # Keep the manifest while anything it lists could not be removed, so
    # that a second --uninstall can finish the job.
    if [ "$failures" -eq 0 ] && ! rm -f -- "$manifest"; then
        daq_warn "could not remove $manifest"
        failures=$((failures + 1))
    fi

    if [ "$failures" -gt 0 ]; then
        echo "Done, with $failures problem(s); see above."
        exit 1
    fi
    if [ "$n_keep" -gt 0 ]; then
        echo "Done. $n_keep changed file(s) were left in place; see above."
        exit 1
    fi
    echo "Done."
    return 0
}

# --- status ------------------------------------------------------------------

# A JSON string, escaping what JSON requires. Done a character at a time
# because bash 5.2 changed how backslashes in ${var//pat/rep} are treated.
json_str() {
    local s="$1" out="" c i=0
    while [ "$i" -lt "${#s}" ]; do
        c="${s:i:1}"
        case "$c" in
            \\)          out="$out\\\\";;
            \")          out="$out\\\"";;
            [[:cntrl:]]) out="$out$(printf '\\u%04x' "'$c")";;
            *)           out="$out$c";;
        esac
        i=$((i + 1))
    done
    printf '"%s"' "$out"
}

json_or_null() {
    if [ -n "$1" ]; then json_str "$1"; else printf 'null'; fi
}

json_list() {
    local item sep=""
    printf '['
    for item in "$@"; do
        printf '%s%s' "$sep" "$(json_str "$item")"
        sep=","
    done
    printf ']'
}

do_status() {
    local i rel dest dest_hash installed=0 drifted=false status=0
    local name hash env_root="" checkout="" n_missing=0 n_modified=0 n_outdated=0
    local missing=() modified=() outdated=()

    read_manifest && installed=1

    if [ "$installed" -eq 1 ]; then
        i=0
        while [ "$i" -lt "$m_count" ]; do
            rel="${m_path[i]}"
            dest="$home/$rel"
            if [ ! -e "$dest" ] && [ ! -L "$dest" ]; then
                missing[n_missing]="$rel"
                n_missing=$((n_missing + 1))
            elif ! dest_hash="$(sha256_of "$dest")" || [ "$dest_hash" != "${m_hash[i]}" ]; then
                modified[n_modified]="$rel"
                n_modified=$((n_modified + 1))
            fi
            i=$((i + 1))
        done
        if [ $((n_missing + n_modified)) -gt 0 ]; then
            drifted=true
            status=1
        fi

        # Compared with this checkout: what a reinstall would change.
        if [ -d "$SCRIPTS_SRC" ]; then
            checkout="$SCRIPT_DIR"
            collect_sources 2>/dev/null
            i=0
            while [ "$i" -lt "$s_count" ]; do
                name="${s_name[i]}"
                rel="${m_bin:+$m_bin/}$name"
                hash="$(sha256_of "${s_src[i]}")" || hash=""
                if ! manifest_lookup "$rel" || [ "$m_found" != "$hash" ]; then
                    outdated[n_outdated]="$rel"
                    n_outdated=$((n_outdated + 1))
                fi
                i=$((i + 1))
            done
            i=0
            while [ "$i" -lt "$m_count" ]; do
                name="${m_path[i]##*/}"
                if ! is_source "$name"; then
                    outdated[n_outdated]="${m_path[i]}"
                    n_outdated=$((n_outdated + 1))
                fi
                i=$((i + 1))
            done
        fi
    else
        status=3
    fi
    env_root="$(daq_env_get "$ENV_KEY" "$env_file")" || env_root=""

    if [ "$json" -eq 1 ]; then
        printf '{'
        printf '"schema":%s,' "$(json_str "$STATUS_SCHEMA")"
        printf '"package":%s,' "$(json_str "$PACKAGE")"
        printf '"tool_version":%s,' "$(json_str "$VERSION")"
        printf '"home":%s,' "$(json_str "$home")"
        printf '"manifest":%s,' "$(json_str "$manifest")"
        if [ "$installed" -eq 1 ]; then
            printf '"installed":true,'
            printf '"version":%s,' "$(json_or_null "$m_version")"
            printf '"installed_at":%s,' "$(json_or_null "$m_installed_at")"
            printf '"bin":%s,' "$(json_str "$home${m_bin:+/$m_bin}")"
            printf '"root":%s,' "$(json_or_null "$m_root")"
        else
            printf '"installed":false,"version":null,"installed_at":null,"bin":null,"root":null,'
        fi
        printf '"files":%d,' "$m_count"
        printf '"drifted":%s,' "$drifted"
        printf '"missing":%s,' "$(json_list ${missing[@]+"${missing[@]}"})"
        printf '"modified":%s,' "$(json_list ${modified[@]+"${modified[@]}"})"
        printf '"checkout":%s,' "$(json_or_null "$checkout")"
        if [ -n "$checkout" ]; then
            printf '"outdated":%s,' "$(json_list ${outdated[@]+"${outdated[@]}"})"
        else
            printf '"outdated":null,'
        fi
        printf '"env_file":%s,' "$(json_str "$env_file")"
        printf '"env_root":%s,' "$(json_or_null "$env_root")"
        printf '"exit_code":%d' "$status"
        printf '}\n'
        exit "$status"
    fi

    if [ "$installed" -eq 0 ]; then
        echo "$PACKAGE commands: not installed (no manifest at $manifest)"
        exit "$status"
    fi
    if [ "$drifted" = true ]; then
        echo "$PACKAGE commands: installed, with drift"
    else
        echo "$PACKAGE commands: installed, no drift"
    fi
    echo "  version   ${m_version:-unknown}, installed ${m_installed_at:-at an unknown time}"
    echo "  manifest  $manifest ($m_count files)"
    echo "  bin       $home${m_bin:+/$m_bin}"
    echo "  root      ${m_root:-unknown}"
    if [ -n "$env_root" ]; then
        echo "  env       $ENV_KEY=$env_root in $env_file"
    else
        echo "  env       no $ENV_KEY in $env_file"
    fi
    i=0
    while [ "$i" -lt "$n_missing" ]; do
        echo "  missing   ${missing[i]}"
        i=$((i + 1))
    done
    i=0
    while [ "$i" -lt "$n_modified" ]; do
        echo "  modified  ${modified[i]}"
        i=$((i + 1))
    done
    if [ -n "$checkout" ]; then
        if [ "$n_outdated" -eq 0 ]; then
            echo "  checkout  $checkout: the installed commands match it"
        else
            echo "  checkout  $checkout: $n_outdated file(s) differ; run install-commands.sh to update:"
            i=0
            while [ "$i" -lt "$n_outdated" ]; do
                echo "              ${outdated[i]}"
                i=$((i + 1))
            done
        fi
    fi
    exit "$status"
}

is_source() {
    local i=0
    while [ "$i" -lt "$s_count" ]; do
        [ "${s_name[i]}" = "$1" ] && return 0
        i=$((i + 1))
    done
    return 1
}

case "$mode" in
    install)   do_install;;
    uninstall) do_uninstall;;
    status)    do_status;;
esac
exit 0
