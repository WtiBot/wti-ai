#!/usr/bin/env bash
# SPDX-License-Identifier: EPL-2.0
# Stage 2 for the Ubuntu 26.10 build Tower, after tower-provision.sh (stage 1, by Sys).
# Sets up the wti-bot worker account for rootless containers, the JDKs, and local-only metrics.
# DRAFT (Dooit, WATCHER-01 01.9 / WORKER-STATUS-01 01.8). Not run on the Tower yet.
set -euo pipefail
export LC_ALL=C PATH=/usr/sbin:/usr/bin:/sbin:/bin
# Bash reads BASH_ENV (and ENV in sh mode) before the first line runs, so run this only with a clean
# environment: sudo already drops both (env_reset). If either is still set, stop rather than go on.
if [[ -n ${BASH_ENV:-} || -n ${ENV:-} ]]; then
    printf 'Stopped: BASH_ENV or ENV is set; run with a clean environment (plain sudo does this).\n' >&2
    exit 1
fi
umask 022

usage() {
    cat <<'HELP'
Usage: bash tower-stack.sh [--dry-run | --apply] [--accounts-only | --worker-runtime | --check-worker-runtime] [--with-jdk21]
                          [--adoptium-suite NAME]
                          [--ci-ssh-public-key FILE --ci-ssh-allow-from SOURCE]
       bash tower-stack.sh --help
  --dry-run   Default. Show what would change. Changes nothing.
  --apply     Run as root on the installed Tower, after `tower-provision.sh --apply`.

What --apply does, each step skipped when already done:
  1. wti-bot account: a normal user (uid 1000+) with a locked password, no login shell,
     and no supplementary groups. Refuses an existing wti-bot that differs.
  1b. Only with --ci-ssh-public-key FILE --ci-ssh-allow-from SOURCE (both, checked before
     anything changes): a wti-ci login (uid 1000+, own group only, password locked, bash)
     and that one public key, allowed only from SOURCE (one IP or CIDR) with no PTY and
     no forwarding. Existing keys are kept; the same key already present with other
     options stops the script. Private keys and multi-key files are refused.
  2. A subordinate uid/gid range of 65536 for wti-bot (needed by rootless Podman),
     placed after every existing range in /etc/subuid and /etc/subgid.
  3. loginctl enable-linger wti-bot, so its user services and /run/user/UID exist
     without a login. Then reports cgroup v2 and `podman info` as wti-bot.
  4. Full Eclipse Temurin JDKs 8, 17 and 25 (21 with --with-jdk21) from the Adoptium APT
     repository, the one third-party repository (approved by James). Its signing key is
     pinned by fingerprint; a mismatch adds nothing and stops. --adoptium-suite NAME uses
     another Ubuntu codename if Adoptium doesn't publish this release yet.
  5. Prometheus and the node exporter (and cAdvisor if the archive offers it), from the
     Ubuntu archive, listening on 127.0.0.1 only. Services are kept from starting
     until they are bound to localhost; if any port is missing or listens beyond
     127.0.0.1, the metrics units are stopped and disabled.

--accounts-only does steps 1, 1b and 2 only: no apt update, packages or services.

--worker-runtime limits the run to accounts, worker subids, linger and runtime checks.
  Use --apply to enable the worker user manager and verify local rootless Podman.
  With no CI key/source, the CI login is outside scope.
--check-worker-runtime audits existing state as root; incompatible with --apply.
  It never runs local Podman (which can initialize storage). An already-active
  worker Podman API allows a read-only info query; otherwise exit 3 = unverified.

Not done here (later stages, printed at the end): Tailscale, the Watcher, the
wtibot-launch install (not yet approved by James), the Android SDK.
HELP
}

die() { printf 'Stopped: %s\n' "$*" >&2; exit 1; }
say() { printf '%s\n' "$*"; }
# step DESCRIPTION -- COMMAND...: print the change; run it only with --apply.
step() {
    local what=$1; shift; [[ $1 == -- ]] && shift
    if [[ $mode == --apply ]]; then say "+ $what"; "$@"; else say "would: $what"; fi
}

user=wti-bot
ci_user=wti-ci
ci_key_file= ci_source= accounts_only=0 runtime_mode= ci_line= ci_blob=
range_size=65536
policy_rc=/usr/sbin/policy-rc.d
units=() made_policy=0

# next_range FILE... -> the first start, at or above 100000 and on a 65536 boundary, past
# every range listed in the given subuid/subgid files.
next_range() {
    local end=100000 f
    for f in "$@"; do
        [[ -r $f ]] || continue
        end=$(awk -F: -v e="$end" 'NF == 3 && $2 ~ /^[0-9]+$/ && $3 ~ /^[0-9]+$/ {
                  if ($2 + $3 > e) e = $2 + $3 } END { print e }' "$f")
    done
    printf '%s\n' $(( (end + range_size - 1) / range_size * range_size ))
}
# has_range FILE -> true if wti-bot already has a full range in FILE. A wti-bot range that starts
# below 100000 (system ids) or overlaps another account's range stops the script instead.
has_range() {
    local verdict
    verdict=$(awk -F: -v u="$user" -v n="$range_size" '
        NF == 3 && $2 ~ /^[0-9]+$/ && $3 ~ /^[0-9]+$/ { name[NR] = $1; lo[NR] = $2; hi[NR] = $2 + $3 - 1 }
        END {
            for (i in name) {
                if (name[i] != u) continue
                if (lo[i] < 100000) { print "bad " lo[i] " starts below 100000"; exit }
                for (j in name) if (name[j] != u && lo[i] <= hi[j] && lo[j] <= hi[i]) {
                    print "bad " lo[i] " overlaps " name[j]; exit }
                if (hi[i] - lo[i] + 1 >= n) ok = 1
            }
            print (ok ? "ok" : "none")
        }' "$1")
    case $verdict in
        ok) return 0 ;;
        none) return 1 ;;
        *) die "$user's range in $1 is unsafe (${verdict#bad }); fix it by hand first." ;;
    esac
}
# candidate PACKAGE -> true if the configured APT sources offer PACKAGE.
candidate() {
    local c
    c=$(apt-cache policy "$1" 2>/dev/null | awk '$1 == "Candidate:" {print $2}')
    [[ -n $c && $c != '(none)' ]]
}
installed() { dpkg-query -W -f='${Status}' "$1" 2>/dev/null | grep -q 'install ok installed'; }

# put_file PATH MODE: write stdin to PATH via a temp file in the same folder and a rename, so root
# never writes through a symlink. PATH or its folder being a symlink, or PATH being anything but a
# regular file, stops instead.
put_file() {
    local path=$1 mode=$2 dir tmp
    dir=$(dirname -- "$path")
    [[ -d $dir && ! -L $dir ]] || die "$dir is missing or a symlink; review it by hand."
    root_only "$dir"
    no_link "$path"
    tmp=$(mktemp -- "$dir/.wtibot.XXXXXX")
    if ! { cat > "$tmp" && chmod "$mode" "$tmp" && mv -fT -- "$tmp" "$path"; }; then
        rm -f -- "$tmp"; die "Could not write $path."
    fi
}
# no_link PATH: stop if PATH is a symlink (dangling or not) or exists as anything but a regular file.
# An existing file must also be root-owned and writable by nobody else, so no other account can
# change it between this script's check and its use (apt reading the keyring, systemd the drop-in).
no_link() {
    [[ ! -L $1 ]] || die "$1 is a symlink; review it by hand."
    [[ ! -e $1 || -f $1 ]] || die "$1 is not a regular file; review it by hand."
    [[ ! -e $1 ]] || root_only "$1"
}
# root_only PATH: PATH is owned by root and not group/world writable.
# Mode bits alone don't cover POSIX ACLs (a named user could be granted write), so any extended ACL
# (ls marks it with a trailing +) also stops.
root_only() {
    [[ $(stat -c %u -- "$1") == 0 ]] || die "$1 is not owned by root; review it by hand."
    (( ( 8#$(stat -c %a -- "$1") & 8#022 ) == 0 )) || die "$1 is writable by others; review it by hand."
    [[ $(ls -ld -- "$1" | cut -c11) != + ]] || die "$1 has an ACL; review it by hand."
}

# set_default_args FILE ARGS -> make FILE's ARGS= line exactly ARGS. Refuses if FILE sets
# ARGS to something else, since that is a local setting we would overwrite.
set_default_args() {
    local file=$1 want=$2 have
    no_link "$file"
    have=$(sed -n 's/^ARGS=//p' "$file" 2>/dev/null | tail -n 1)
    if [[ $have == "\"$want\"" ]]; then return 0; fi
    [[ -z $have || $have == '""' ]] || die "$file already sets ARGS=$have; review it by hand."
    # Rewritten through put_file (temp file and rename), never edited in place or appended to.
    { if [[ -f $file ]]; then grep -v '^ARGS=' -- "$file" || true; fi
      printf 'ARGS="%s"\n' "$want"; } | put_file "$file" 0644 || exit 1
}

check_system() {
    [[ -r /etc/os-release ]] || die 'Cannot identify the operating system.'
    # shellcheck source=/dev/null
    source /etc/os-release
    [[ ${ID:-} == ubuntu && ${VERSION_ID:-} == 26.10 ]] || die 'Requires installed Ubuntu 26.10.'
    local cmdline root_type root_source
    IFS= read -r cmdline < /proc/cmdline || die 'Cannot read the boot command line.'
    if [[ " $cmdline " =~ [[:space:]]boot=(casper|live)([[:space:]]|$) || -d /run/casper || -d /rofs ]]; then
        die 'Live installer detected. Boot the installed system.'
    fi
    read -r root_type root_source < <(findmnt --kernel --noheadings --output FSTYPE,SOURCE --mountpoint /) ||
        die 'Cannot identify the root mount.'
    case "$root_type" in ext4|xfs|btrfs) ;; *) die "Cannot verify an installed disk root ($root_type)." ;; esac
    case "$root_source" in
        /dev/loop*|/dev/ram*|/dev/zram*) die "Live or memory-backed root: $root_source." ;;
        /dev/*) ;;
        *) die "Cannot verify an installed block-device root: $root_source." ;;
    esac
    [[ $(stat -fc %T /sys/fs/cgroup) == cgroup2fs ]] ||
        die 'cgroup v2 is not mounted at /sys/fs/cgroup; rootless pause needs it.'
    local p
    for p in podman uidmap; do
        installed "$p" || die "$p is not installed. Run: sudo bash ./tower-provision.sh --apply"
    done
}

# check_account USER SHELL...: USER must be a normal account (uid and primary gid 1000-59999),
# its own group only, with one of the given shells. Used on existing accounts and again right
# after useradd, since a local UID_MIN/GID_MIN could put a new account somewhere else.
check_account() {
    local u=$1 uid gid primary extra shell ok=0 s; shift
    uid=$(id -u "$u")
    # A system or root account must never become a worker or CI login.
    (( uid >= 1000 && uid < 60000 )) || die "$u has uid $uid; expected a normal user (1000-59999)."
    gid=$(id -g "$u")
    (( gid >= 1000 && gid < 60000 )) || die "$u's primary gid is $gid; expected a private group (1000-59999)."
    primary=$(id -gn "$u")
    [[ $primary == "$u" ]] || die "$u's primary group is $primary; expected its own group $u."
    local groups sudo_report sudo_rc=0
    groups=$(id -nG "$u") || die "Cannot determine groups for $u."
    extra=$(printf '%s\n' "$groups" | tr ' ' '\n' | grep -vx "$primary" | paste -sd' ' -) || true
    [[ -z $extra ]] || die "$u is also in: $extra. Review this account separately; no groups were changed."
    shell=$(getent passwd "$u" | cut -d: -f7)
    for s in "$@"; do [[ $shell == "$s" ]] && ok=1; done
    (( ok )) || die "$u has shell $shell; expected one of: $*. Not changed; fix it by hand."
    # No admin rights by any route: a sudoers rule can name the user directly, without a group.
    if (( EUID == 0 )) && command -v sudo >/dev/null; then
        sudo_report=$(sudo -n -l -U "$u" 2>&1) || sudo_rc=$?
        if (( sudo_rc > 1 )) || [[ $sudo_report == *$'\n'* ||
              $sudo_report != "User $u is not allowed to run sudo on "* ]]; then
            die "Cannot verify sudo denial for $u; review sudo -l -U $u."
        fi
    elif command -v sudo >/dev/null; then
        say "note: run as root to check that $u has no sudo rights"
    fi
    say "ok: $u exists (uid $uid), only group $primary, shell $shell"
}

# --- 1. The wti-bot account -------------------------------------------------------------------
account() {
    say '== 1. wti-bot account'
    if id -u "$user" >/dev/null 2>&1; then
        check_account "$user" /usr/sbin/nologin /bin/false
    else
        step "create $user (home /home/$user, shell /usr/sbin/nologin, own group)" -- \
            useradd --create-home --home-dir "/home/$user" --shell /usr/sbin/nologin --user-group "$user"
        # useradd follows local UID_MIN/GID_MIN settings: check what it actually made.
        [[ $mode == --dry-run ]] || check_account "$user" /usr/sbin/nologin /bin/false
    fi
    if id -u "$user" >/dev/null 2>&1; then
        # No SSH for wti-bot (James): an existing authorization file stops the run rather than being
        # deleted, so whoever put it there can review it. Checked without following symlinks.
        local bothome f
        bothome=$(getent passwd "$user" | cut -d: -f6)
        for f in "$bothome/.ssh/authorized_keys" "$bothome/.ssh/authorized_keys2"; do
            [[ ! -e $f && ! -L $f ]] || die "$f exists, but $user must have no SSH access. Remove or review it by hand first."
        done
        say "ok: $user has no SSH authorized_keys file"
    fi
    if [[ $mode == --apply ]] || id -u "$user" >/dev/null 2>&1; then
        if [[ $(passwd -S "$user" 2>/dev/null | awk '{print $2}') == L ]]; then
            say "ok: $user password is locked"
        else
            step "lock $user's password" -- passwd -l "$user"
        fi
    else
        say "would: lock $user's password"
    fi
}

# --- 1b. wti-ci login and its one CI key (only with --ci-ssh-public-key) ------------------------
# validate_ci_inputs: checks the key file and source before anything changes, in both modes.
# Builds ci_line, the exact authorized_keys line: from="SOURCE",restrict TYPE BLOB wti-ci
# (restrict = no port/agent/X11 forwarding, no PTY, no ~/.ssh/rc). The caller's comment is dropped.
validate_ci_inputs() {
    [[ -n $ci_key_file || -n $ci_source ]] || return 0
    [[ -n $ci_key_file && -n $ci_source ]] || die '--ci-ssh-public-key and --ci-ssh-allow-from go together.'
    command -v ssh-keygen >/dev/null || die 'ssh-keygen is missing (package openssh-client); install it first.'
    [[ -f $ci_key_file && ! -L $ci_key_file && -r $ci_key_file ]] || die "Not a readable regular file: $ci_key_file"
    (( $(stat -c %s -- "$ci_key_file") <= 16384 )) || die 'The public key file is too large.'
    grep -q 'PRIVATE KEY' -- "$ci_key_file" && die 'That file holds a private key. Pass the .pub file only.'
    local lines type blob bits
    lines=$(grep -c . -- "$ci_key_file") || true
    (( lines == 1 )) || die "Expected exactly one public key line, found $lines."
    read -r type blob _ < <(grep . -- "$ci_key_file")
    case $type in
        ssh-ed25519|ecdsa-sha2-nistp256|ecdsa-sha2-nistp384|ecdsa-sha2-nistp521|ssh-rsa) ;;
        *) die "Unsupported key type or an options prefix ('$type'); give one bare public key." ;;
    esac
    [[ $blob =~ ^[A-Za-z0-9+/]+={0,3}$ ]] || die 'The key data is not base64.'
    bits=$(printf '%s %s\n' "$type" "$blob" | ssh-keygen -l -f - 2>/dev/null | awk '{print $1}') ||
        die 'ssh-keygen does not accept that public key.'
    [[ $bits =~ ^[0-9]+$ ]] || die 'ssh-keygen does not accept that public key.'
    [[ $type != ssh-rsa ]] || (( bits >= 3072 )) || die "RSA key is $bits bits; at least 3072 needed."
    # One IPv4 or IPv6 address, optionally with a prefix length. No names or wildcards. Parsed by
    # Python's ipaddress module (strict: no host bits set past the prefix) and written back in its
    # normal form, so sshd sees exactly one well-formed address or network.
    command -v python3 >/dev/null || die 'python3 is needed to check --ci-ssh-allow-from; install it first.'
    local norm
    norm=$(python3 -I -c '
import ipaddress, sys
s = sys.argv[1]
try:
    if "/" in s:
        n = ipaddress.ip_network(s, strict=True)
        lo = 8 if n.version == 4 else 16
        if not (lo <= n.prefixlen <= n.max_prefixlen): sys.exit(1)
        print(n.with_prefixlen)
    else:
        print(ipaddress.ip_address(s))
except ValueError:
    sys.exit(1)
' "$ci_source") || die "--ci-ssh-allow-from must be one IP address or network (IPv4 /8-/32, IPv6 /16-/128, no host bits past the prefix)."
    [[ $norm =~ ^[0-9a-fA-F.:/]+$ ]] || die "--ci-ssh-allow-from did not parse cleanly."
    ci_source=$norm
    ci_line="from=\"$ci_source\",restrict $type $blob $ci_user"
    ci_blob=$blob
}
ci_account() {
    say "== 1b. $ci_user login (CI over SSH)"
    if [[ -z $ci_key_file ]]; then say "skip: no --ci-ssh-public-key given; $ci_user not created or changed"; return; fi
    say "key: $(printf '%s\n' "${ci_line#* }" | ssh-keygen -l -f - | awk '{print $1, $2, $4}'), allowed from $ci_source only"
    command -v sshd >/dev/null || [[ -x /usr/sbin/sshd ]] || say 'note: openssh-server is not installed, so the CI key has no effect until it is.'
    if id -u "$ci_user" >/dev/null 2>&1; then
        check_account "$ci_user" /bin/bash /usr/bin/bash /bin/sh
    else
        step "create $ci_user (home /home/$ci_user, shell /bin/bash, own group)" -- \
            useradd --create-home --home-dir "/home/$ci_user" --shell /bin/bash --user-group "$ci_user"
        # Check what useradd actually made before any key is added for it.
        [[ $mode == --dry-run ]] || check_account "$ci_user" /bin/bash /usr/bin/bash /bin/sh
    fi
    if [[ $mode == --apply ]]; then
        [[ $(passwd -S "$ci_user" 2>/dev/null | awk '{print $2}') == L ]] || step "lock $ci_user's password" -- passwd -l "$ci_user"
    else
        say "would: make sure $ci_user's password is locked"
    fi
    ci_key
}
# ci_key: add ci_line to wti-ci's authorized_keys unless already there. If the same key is already
# authorized with other options (or none), stop: adding a second, restricted line wouldn't restrict it.
ci_key() {
    local home ssh_dir ak cuid p
    home=/home/$ci_user ssh_dir=/home/$ci_user/.ssh ak=/home/$ci_user/.ssh/authorized_keys
    # /home itself must be a real, root-only folder, so nobody can swap the checked home out.
    [[ -d /home && ! -L /home ]] || die '/home is missing or a symlink; review it by hand.'
    root_only /home
    # The key goes only into wti-ci's own home: /home/wti-ci, a real folder owned by wti-ci and
    # writable by nobody else, likewise .ssh and authorized_keys. Anything else (a home of /root
    # or another user's folder, a symlink, a foreign owner) stops before root writes a key there.
    if id -u "$ci_user" >/dev/null 2>&1; then
        cuid=$(id -u "$ci_user")
        p=$(getent passwd "$ci_user" | cut -d: -f6)
        [[ $p == "$home" ]] || die "$ci_user's home is $p; expected $home. Not changed; review it by hand."
        for p in "$home" "$ssh_dir" "$ak"; do
            [[ -e $p || -L $p ]] || continue
            [[ ! -L $p ]] || die "$p is a symlink; review it by hand."
            [[ $(stat -c %u -- "$p") == "$cuid" ]] || die "$p is not owned by $ci_user; review it by hand."
            (( ( 8#$(stat -c %a -- "$p") & 8#022 ) == 0 )) || die "$p is writable by others; review it by hand."
            [[ $(ls -ld -- "$p" | cut -c11) != + ]] || die "$p has an ACL; review it by hand."
        done
        [[ -d $home ]] || die "$home is missing or not a folder; review it by hand."
        [[ ! -e $ssh_dir || -d $ssh_dir ]] || die "$ssh_dir is not a folder; review it by hand."
    fi
    # wti-ci owns its home, so it could swap a checked path for a symlink before root uses it.
    # Every read and write below runs as wti-ci itself (as_ci): a swapped link then reaches only
    # what wti-ci could already read or write, never a root-owned file.
    if [[ -e $ak ]]; then
        [[ -f $ak ]] || die "$ak is not a regular file; review it by hand."
        # Look at every line holding this key first: any line other than the exact restricted one
        # (unrestricted, other source, other options) stops, even if the exact line is there too.
        # Keep read errors separate from the key classification.
        local found
        found=$(as_ci awk -v b="$ci_blob" -v want="$ci_line" '
            { for (i = 1; i <= NF; i++) if ($i == b) { if ($0 == want) e = 1; else o = 1 } }
            END { print (o ? "conflict" : (e ? "exact" : "absent")) }' "$ak") ||
            die "Cannot read $ak as $ci_user."
        [[ $found == exact || $found == absent ]] || die "Conflicting authorization in $ak; review it by hand."
        if [[ $found == exact ]]; then say "ok: the CI key is already authorized, restricted to $ci_source"; return; fi
    fi
    [[ ${1:-} != require-existing ]] || die "Existing $ci_user has no matching restricted key; review it without changing it."
    if [[ $mode == --dry-run ]]; then say "would: add the CI key to $ak, restricted to $ci_source, no PTY or forwarding"; return; fi
    [[ ! -L $ssh_dir ]] || die "$ssh_dir is a symlink; review it by hand."
    say "+ add the CI key to $ak (restricted to $ci_source)"
    as_ci sh -c 'umask 077; mkdir -p -- "$1" && printf "%s\n" "$2" >> "$1/authorized_keys"' sh "$ssh_dir" "$ci_line" ||
        die "Could not add the CI key to $ak."
}
# as_ci CMD...: run CMD as wti-ci (when this script runs as root; a dry run as another user can
# only read what that user can read anyway).
as_ci() {
    if (( EUID == 0 )) && id -u "$ci_user" >/dev/null 2>&1; then runuser -u "$ci_user" -- "$@"; else "$@"; fi
}

# --- 2. Subordinate uid/gid range -------------------------------------------------------------
subids() {
    say '== 2. subuid/subgid range'
    local start end args=()
    # Read and changed as root, so /etc and both files must be real, root-only and ACL-free first.
    [[ -d /etc && ! -L /etc ]] || die '/etc is missing or a symlink; review it by hand.'
    root_only /etc
    no_link /etc/subuid; no_link /etc/subgid
    start=$(next_range /etc/subuid /etc/subgid)
    end=$((start + range_size - 1))
    if [[ -f /etc/subuid ]] && has_range /etc/subuid; then say "ok: $user has a subuid range"
    else args+=(--add-subuids "$start-$end"); fi
    if [[ -f /etc/subgid ]] && has_range /etc/subgid; then say "ok: $user has a subgid range"
    else args+=(--add-subgids "$start-$end"); fi
    (( ${#args[@]} == 0 )) || step "add ${args[*]} for $user" -- usermod "${args[@]}" "$user"
}

# --- 3. Linger and a rootless report ----------------------------------------------------------
linger() {
    say '== 3. linger and rootless podman report'
    if [[ -e /var/lib/systemd/linger/$user ]]; then
        say "ok: linger is enabled for $user"
    else
        step "enable linger for $user" -- loginctl enable-linger "$user"
    fi
    [[ $mode == --apply ]] || { say "would: report podman info as $user"; return; }
    local uid tries=0
    uid=$(id -u "$user")
    while [[ ! -d /run/user/$uid ]] && (( tries++ < 20 )); do sleep 0.5; done
    [[ -d /run/user/$uid ]] || { say "note: /run/user/$uid did not appear; check: loginctl user-status $user"; return; }
    say "delegated controllers for $user: $(cat "/sys/fs/cgroup/user.slice/user-$uid.slice/user@$uid.service/cgroup.controllers" 2>/dev/null || echo unknown)"
    if ! (cd / && runuser -u "$user" -- env XDG_RUNTIME_DIR="/run/user/$uid" \
            podman info --format 'podman {{.Version.Version}}, cgroups {{.Host.CgroupsVersion}}, rootless {{.Host.Security.Rootless}}'); then
        say "note: podman info failed as $user; see: sudo -u $user XDG_RUNTIME_DIR=/run/user/$uid podman info"
    fi
}

# Runtime-only paths preflight existing identities before any account or unit write.
runtime_identity() {
    local u=$1 record home uid
    shift
    if ! id -u "$u" >/dev/null 2>&1; then
        [[ ! -e /home/$u && ! -L /home/$u ]] && ! getent group "$u" >/dev/null ||
            die "Home or group already exists for missing login $u; review it."
        [[ $runtime_mode != check ]] || die "Missing account $u."
        return
    fi
    record=$(getent -s files passwd "$u") || die "Expected a local account for $u."
    home=$(cut -d: -f6 <<< "$record")
    uid=$(id -u "$u")
    [[ $(cut -d: -f3 <<< "$record") == "$uid" ]] || die "Local identity mismatch for $u."
    [[ $home == "/home/$u" && -d $home && ! -L $home && $(stat -c %u "$home") == "$uid" ]] ||
        die "Unexpected home or owner for $u; review it."
    [[ $(passwd -S "$u" | awk '{print $2}') == L ]] || die "Expected locked account $u; review it."
    check_account "$u" "$@"
}

# Runtime diagnostics are also available directly to operators.
worker_diagnostic() {
    local dir
    dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
    bash "$dir/worker-runtime.sh" "$1" "$user"
}

enable_worker_runtime() {
    local uid unit
    uid=$(id -u "$user")
    unit="user@$uid.service"
    [[ -f /var/lib/systemd/linger/$user ]] || loginctl enable-linger "$user"
    systemctl is-active --quiet "$unit" || systemctl start "$unit"
    worker_diagnostic --verify-local
}

# Install PACKAGES the way stage 1 does: simulate first and refuse upgrades or removals.
apt_install() {
    local options=(--no-install-recommends --no-upgrade --no-remove) plan
    plan=$(apt-get --simulate "${options[@]}" install "$@") ||
        die 'APT simulation failed. Check sources, package indexes and dependencies.'
    if grep -Eq '^Remv |^Inst [^ ]+ \[' <<< "$plan"; then
        printf '%s\n' "$plan"
        die 'The package plan requires an upgrade or removal. Review it separately.'
    fi
    if [[ $mode == --apply ]]; then
        apt-get --yes "${options[@]}" install "$@"
    else
        grep -E '^Inst ' <<< "$plan" | sed 's/^/would: /' || true
    fi
}

# --- 4. JDKs: Eclipse Temurin (Adoptium) ------------------------------------------------------
# James, Dec 23: full Temurin JDKs (graphical integration tests need a full JDK, not headless),
# 8, 17 and 25; Temurin 17 is the default java (update-alternatives, manual mode).
# This is the one third-party APT repository, approved by James. Its signing key is pinned by
# fingerprint: if the downloaded key doesn't match, nothing is added and the script stops.
# Check the pin against https://adoptium.net/installation/linux/ before the first --apply.
adoptium_fpr=3B04D753C9050D9A5D343F39843C48A565F8F04B
adoptium_key_url=https://packages.adoptium.net/artifactory/api/gpg/key/public
adoptium_repo=https://packages.adoptium.net/artifactory/deb
adoptium_keyring=/etc/apt/keyrings/adoptium.gpg
adoptium_list=/etc/apt/sources.list.d/adoptium.sources

# key_fpr FILE -> the fingerprint of the single primary key in FILE, or nothing.
key_fpr() {
    local fprs
    fprs=$(gpg --batch --show-keys --with-colons "$1" 2>/dev/null |
        awk -F: '$1 == "pub" { want = 1; next } $1 == "fpr" && want { print $10; want = 0 }')
    [[ $(wc -l <<< "$fprs") == 1 ]] && printf '%s\n' "$fprs"
}
adoptium_sources() {
    printf 'Types: deb\nURIs: %s\nSuites: %s\nComponents: main\nSigned-By: %s\n' \
        "$adoptium_repo" "$adoptium_suite" "$adoptium_keyring"
}
adoptium_repo_setup() {
    local tmp out fpr d
    # The folders apt reads these from must be root-only too, or another account could swap the
    # checked files out between this check and apt-get update.
    for d in /etc /etc/apt /etc/apt/sources.list.d; do
        [[ -d $d && ! -L $d ]] || die "$d is missing or a symlink; review it by hand."
        root_only "$d"
    done
    if [[ -e /etc/apt/keyrings || -L /etc/apt/keyrings ]]; then
        [[ -d /etc/apt/keyrings && ! -L /etc/apt/keyrings ]] || die '/etc/apt/keyrings is not a real folder; review it by hand.'
        root_only /etc/apt/keyrings
    fi
    no_link "$adoptium_keyring"; no_link "$adoptium_list"
    if [[ -e $adoptium_keyring ]]; then
        [[ $(key_fpr "$adoptium_keyring") == "$adoptium_fpr" ]] ||
            die "$adoptium_keyring exists but is not the pinned Adoptium key; review it by hand."
    else
        tmp=$(mktemp)
        curl --fail --silent --show-error --proto '=https' --tlsv1.2 --max-time 60 \
            -o "$tmp" "$adoptium_key_url" || { rm -f "$tmp"; die 'Could not download the Adoptium key.'; }
        fpr=$(key_fpr "$tmp") || true
        if [[ $fpr != "$adoptium_fpr" ]]; then
            rm -f "$tmp"
            die "Adoptium key fingerprint is ${fpr:-unreadable}, expected $adoptium_fpr. Nothing was added."
        fi
        [[ ! -L /etc/apt/keyrings ]] || die '/etc/apt/keyrings is a symlink; review it by hand.'
        install -d -m 0755 /etc/apt/keyrings
        root_only /etc/apt/keyrings
        out=$(mktemp)
        gpg --batch --yes --dearmor -o "$out" "$tmp" || { rm -f "$tmp" "$out"; die 'Could not convert the Adoptium key.'; }
        put_file "$adoptium_keyring" 0644 < "$out" || exit 1
        rm -f "$tmp" "$out"
    fi
    if [[ -e $adoptium_list ]]; then
        [[ $(cat "$adoptium_list") == "$(adoptium_sources)" ]] ||
            die "$adoptium_list exists with other content; review it by hand."
    else
        adoptium_sources | put_file "$adoptium_list" 0644 || exit 1
    fi
    apt-get --error-on=any update ||
        die "apt update failed with the Adoptium repo (does it publish suite '$adoptium_suite'? see --adoptium-suite)."
}
jdks() {
    say '== 4. JDKs: Eclipse Temurin (Adoptium repo, key pinned by fingerprint)'
    local want=() v
    jdk_versions=(8 17 25)
    (( with_jdk21 )) && jdk_versions+=(21)
    for v in "${jdk_versions[@]}"; do
        installed "temurin-$v-jdk" && say "ok: temurin-$v-jdk installed" || want+=("temurin-$v-jdk")
    done
    if (( ${#want[@]} == 0 )); then
        if [[ $mode == --apply ]]; then java_alternatives; else say 'would: register every Temurin tool with update-alternatives and make Temurin 17 the default java'; fi
        return 0
    fi
    if [[ $mode == --dry-run ]]; then
        say 'would: register every Temurin tool with update-alternatives and make Temurin 17 the default java (other JDKs, like Ubuntu'"'"'s OpenJDK 25, stay installed)'
        say "would: add the Adoptium repo ($adoptium_repo, suite $adoptium_suite) with key $adoptium_fpr"
        say "would: install ${want[*]}"
        say 'unverified: the Temurin install plan can only be simulated once the repo is added; --apply simulates it (and refuses upgrades or removals) before installing.'
        say 'note: Temurin does not bundle JavaFX; old JavaFX builds need it separately.'
        return 0
    fi
    command -v gpg >/dev/null || apt_install gnupg
    adoptium_repo_setup
    apt_install "${want[@]}"
    java_alternatives
}

# temurin_home V: the JDK folder that the temurin-V-jdk package installed, from its own file list.
temurin_home() {
    local java
    java=$(dpkg -L "temurin-$1-jdk" 2>/dev/null | grep -m1 -E '^/usr/lib/jvm/[^/]+/bin/java$') || return 1
    printf '%s\n' "${java%/bin/java}"
}
# java_alternatives: every tool in each Temurin JDK's bin/ is registered with update-alternatives
# (the packages normally do this; anything missing is added, using the group's existing link), and
# every tool Temurin 17 provides is set to Temurin 17 in manual mode, so it stays the default even
# when another JDK (such as Ubuntu's OpenJDK 25) has a higher priority. Nothing is removed.
java_alternatives() {
    local v home path name link
    for v in "${jdk_versions[@]}"; do
        home=$(temurin_home "$v") || die "temurin-$v-jdk is installed but its bin/java was not found."
        for path in "$home"/bin/*; do
            [[ -f $path && -x $path ]] || continue
            name=${path##*/}
            update-alternatives --list "$name" 2>/dev/null | grep -qxF -- "$path" && continue
            link=$(update-alternatives --query "$name" 2>/dev/null | awk '$1 == "Link:" { print $2; exit }')
            [[ -n $link ]] || link=/usr/bin/$name
            say "+ register $path as an alternative for $name"
            update-alternatives --install "$link" "$name" "$path" $(( 100 + v )) >/dev/null
        done
    done
    home=$(temurin_home 17) || die 'Temurin 17 is not installed, so it cannot be the default.'
    for path in "$home"/bin/*; do
        name=${path##*/}
        update-alternatives --list "$name" 2>/dev/null | grep -qxF -- "$path" || continue
        update-alternatives --set "$name" "$path" >/dev/null
    done
    [[ $(readlink -f /usr/bin/java) == "$(readlink -f "$home/bin/java")" ]] ||
        die "update-alternatives did not make Temurin 17 the default java; see: update-alternatives --display java"
    say "ok: default java is Temurin 17: $(java -version 2>&1 | head -n 1)"
}

# --- 5. Local-only metrics --------------------------------------------------------------------
metrics() {
    say '== 5. Prometheus, node exporter, cAdvisor (127.0.0.1 only)'
    local want=() p
    # The failure cleanup is armed before any check can stop the run, so a failed preflight (say, no
    # APT candidate for one package) still stops and disables metrics units that already exist.
    if [[ $mode == --apply ]]; then
        units=(prometheus prometheus-node-exporter cadvisor)
        trap 'metrics_down; drop_policy' EXIT
    fi
    for p in prometheus prometheus-node-exporter; do
        installed "$p" || { candidate "$p" || die "$p has no APT candidate."; want+=("$p"); }
    done
    local cadvisor=0
    if installed cadvisor; then cadvisor=1
    elif candidate cadvisor; then cadvisor=1; want+=(cadvisor)
    else say 'GAP: cadvisor is not in the configured Ubuntu archive; container metrics come later (podman stats).'
    fi
    units=(prometheus prometheus-node-exporter)
    (( cadvisor )) && units+=(cadvisor)
    if [[ $mode == --apply ]]; then
        # Until every unit is confirmed listening on 127.0.0.1 only, any failure stops and disables
        # the metrics units (trap armed above), so nothing is left serving on all addresses.
        if (( ${#want[@]} )); then
            # Keep new services from starting at install time, before they are bound to localhost.
            # An existing policy-rc.d belongs to someone else: stop rather than replace or remove it.
            # Any existing entry, a dangling symlink included, stops the run. The file is created
            # exclusively (noclobber: O_EXCL), so it is ours once that succeeds.
            # Its folders must be real, root-owned and not writable or ACL'd for anyone else.
            local d
            for d in /usr /usr/sbin; do
                [[ -d $d && ! -L $d ]] || die "$d is missing or a symlink; review it by hand."
                root_only "$d"
            done
            [[ ! -e $policy_rc && ! -L $policy_rc ]] || die "$policy_rc already exists; remove or review it first."
            # Created 0600 (umask 077), filled, and only then made executable, so it is never
            # writable by anyone else, whatever umask the caller had.
            ( umask 077; set -C; : > "$policy_rc" ) 2>/dev/null || die "$policy_rc could not be created exclusively; review it first."
            made_policy=1   # ours from here, so a partly written file is still removed on failure
            printf '#!/bin/sh\nexit 101\n' > "$policy_rc"; chmod 0755 "$policy_rc"
        fi
    fi
    (( ${#want[@]} == 0 )) || apt_install "${want[@]}"
    step 'bind Prometheus to 127.0.0.1:9090' -- \
        set_default_args /etc/default/prometheus '--web.listen-address=127.0.0.1:9090'
    step 'bind the node exporter to 127.0.0.1:9100' -- \
        set_default_args /etc/default/prometheus-node-exporter '--web.listen-address=127.0.0.1:9100'
    if (( cadvisor )); then
        step 'bind cAdvisor to 127.0.0.1:8080 (systemd drop-in)' -- write_cadvisor_dropin
    fi
    [[ $mode == --apply ]] || return 0
    drop_policy
    systemctl daemon-reload
    systemctl enable "${units[@]}"
    systemctl restart "${units[@]}"
    sleep 3
    local listening port bad=0
    listening=$(ss -ltnH '( sport = :9090 or sport = :9100 or sport = :8080 )' | awk '{print $4}')
    say 'listening (expect 127.0.0.1 only):'; printf '  %s\n' $listening
    # Every expected port must have a 127.0.0.1 listener, and nothing may listen elsewhere.
    local ports=(9090 9100); (( cadvisor )) && ports+=(8080)
    # And the listener must belong to the unit just restarted (active, and its process in that unit's
    # cgroup), not to some other process that happened to hold the port.
    local unit pid
    for port in "${ports[@]}"; do
        grep -qx "127.0.0.1:$port" <<< "$listening" || { say "missing: 127.0.0.1:$port"; bad=1; continue; }
        case $port in 9090) unit=prometheus ;; 9100) unit=prometheus-node-exporter ;; 8080) unit=cadvisor ;; esac
        systemctl is-active --quiet "$unit" || { say "not active: $unit"; bad=1; continue; }
        pid=$(ss -ltnpH "( sport = :$port )" | grep -o 'pid=[0-9]*' | head -n 1 | cut -d= -f2)
        if [[ -z $pid ]] || ! grep -q "/$unit\.service\$" "/proc/$pid/cgroup" 2>/dev/null; then
            say "127.0.0.1:$port is not served by $unit"; bad=1
        fi
    done
    if grep -v '^127\.0\.0\.1:' <<< "$listening" | grep -q .; then say 'a metrics port listens beyond 127.0.0.1'; bad=1; fi
    if (( bad )); then
        systemctl --no-pager --lines=5 status "${units[@]}" || true
        die 'Metrics did not come up on 127.0.0.1 only; the units were stopped and disabled.'
    fi
    trap - EXIT
}
# drop_policy: remove policy-rc.d only if this run created it.
drop_policy() {
    if (( made_policy )); then rm -f "$policy_rc"; made_policy=0; fi
}
# metrics_down (on any failure): stop AND disable every managed metrics unit, including ones that
# were enabled before this run, so nothing comes back on the next boot with an unverified binding.
# The units it disabled are printed so the operator can re-enable them once the binding is fixed.
metrics_down() {
    local u
    for u in "${units[@]}"; do
        systemctl stop "$u" >/dev/null 2>&1 || true
        systemctl disable "$u" >/dev/null 2>&1 || true
    done
    (( ${#units[@]} == 0 )) || say "stopped and disabled: ${units[*]} (re-enable after fixing the binding)"
}
write_cadvisor_dropin() {
    local bin dir=/etc/systemd/system/cadvisor.service.d
    bin=$(command -v cadvisor) || die 'cadvisor binary not found after install.'
    # Every folder on the way must be a real, root-only folder, so mkdir can't be redirected.
    local d
    for d in /etc /etc/systemd /etc/systemd/system; do
        [[ -d $d && ! -L $d ]] || die "$d is missing or a symlink; review it by hand."
        root_only "$d"
    done
    [[ ! -L $dir ]] || die "$dir is a symlink; review it by hand."
    mkdir -p "$dir"
    printf '[Service]\nExecStart=\nExecStart=%s -listen_ip=127.0.0.1 -port=8080 -docker_only=false\n' "$bin" |
        put_file "$dir/10-wtibot-localhost.conf" 0644 || exit 1
}

later_stages() {
    cat <<'LATER'
== Later stages (not done here)
  - Tailscale: optional, separate; https://pkgs.tailscale.com/stable/ (Ubuntu stonking).
  - Watcher: history #69 (WATCHER-01), owned by Sys; read-only observations first.
  - wtibot-launch install: WtiBot/wti-ai #1, not yet approved by James. Before production,
    run its live podman stop check (README "Before production").
  - Android SDK, only if Droid builds move to the Tower.
LATER
}

main() {
    mode=--dry-run with_jdk21=0
    local suite_override=0
    # shellcheck source=/dev/null
    adoptium_suite=$( . /etc/os-release 2>/dev/null; printf '%s' "${VERSION_CODENAME:-}")
    while (( $# )); do
        case "$1" in
            --help|-h) usage; exit 0 ;;
            --dry-run|--apply) mode=$1 ;;
            --with-jdk21) with_jdk21=1 ;;
            --accounts-only) accounts_only=1 ;;
            --worker-runtime|--check-worker-runtime)
                [[ -z $runtime_mode ]] || die 'Choose only one worker-runtime mode.'
                accounts_only=1
                if [[ $1 == --worker-runtime ]]; then runtime_mode=setup; else runtime_mode=check; fi ;;
            --ci-ssh-public-key) [[ -n ${2:-} ]] || { usage >&2; exit 2; }; ci_key_file=$2; shift ;;
            --ci-ssh-allow-from) [[ -n ${2:-} ]] || { usage >&2; exit 2; }; ci_source=$2; shift ;;
            --adoptium-suite)
                [[ ${2:-} =~ ^[a-z]{3,20}$ ]] || { printf 'Bad --adoptium-suite\n' >&2; exit 2; }
                adoptium_suite=$2; suite_override=1; shift ;;
            *) printf 'Unknown option: %s\n' "$1" >&2; usage >&2; exit 2 ;;
        esac
        shift
    done
    if [[ -n $runtime_mode ]]; then
        (( ! with_jdk21 && ! suite_override )) || die 'Worker-runtime modes exclude package options.'
        [[ $runtime_mode != check || $mode != --apply ]] || die 'The runtime check cannot use --apply.'
        (( EUID == 0 )) || die 'Run worker-runtime modes with sudo to verify account ownership and locked passwords.'
    fi
    if [[ -n $runtime_mode ]]; then
        local diag_dir
        diag_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
        [[ -r $diag_dir/worker-runtime.sh ]] || die 'Install worker-runtime.sh alongside tower-stack.sh from the same reviewed revision.'
    fi
    [[ $adoptium_suite =~ ^[a-z]{3,20}$ ]] || die 'Cannot tell the Ubuntu codename for the Adoptium repo; pass --adoptium-suite.'
    validate_ci_inputs   # before any change, in both modes
    check_system
    if [[ $mode == --apply ]]; then
        (( EUID == 0 )) || die 'Use: sudo bash ./tower-stack.sh --apply'
        (( accounts_only )) || apt-get --error-on=any update
    fi
    if [[ -n $runtime_mode ]]; then
        root_only /home
        [[ -d /home && ! -L /home ]] || die '/home must be a real directory.'
        runtime_identity "$user" /usr/sbin/nologin /bin/false
        if [[ -n $ci_key_file ]]; then
            runtime_identity "$ci_user" /bin/bash /usr/bin/bash /bin/sh
            if id -u "$ci_user" >/dev/null 2>&1; then ci_key require-existing; fi
        fi
        if [[ $runtime_mode == check ]]; then
            account  # dry-run only; also checks for unexpected worker SSH authorization
            has_range /etc/subuid && has_range /etc/subgid || die 'Missing or unsafe worker subordinate ID ranges.'
            worker_diagnostic --check
            return
        fi
        account
        ci_account
        subids
        if [[ $mode == --dry-run ]]; then
            say 'would: enable worker linger, start its user manager if needed, verify D-Bus and local rootless Podman'
        else
            enable_worker_runtime
        fi
        return
    fi
    say "Mode: $mode$( (( accounts_only )) && printf ' (accounts only: no packages or services)')"
    account
    ci_account
    subids
    if (( ! accounts_only )); then
        linger
        jdks
        metrics
    fi
    later_stages
    if [[ $mode == --dry-run ]]; then
        say 'Dry run complete. To apply: sudo bash ./tower-stack.sh --apply'
    else
        say 'Stage 2 applied.'
    fi
}

# Run only when executed, so the helpers can be tested by sourcing this file.
if [[ ${BASH_SOURCE[0]} == "$0" ]]; then main "$@"; fi
