#!/usr/bin/env bash
# SPDX-License-Identifier: EPL-2.0
# Stage 2 for the Ubuntu 26.10 build Tower, after tower-provision.sh (stage 1, by Sys).
# Sets up the wti-bot worker account for rootless containers, the JDKs, and local-only metrics.
# DRAFT (Dooit, WATCHER-01 01.9 / WORKER-STATUS-01 01.8). Not run on the Tower yet.
set -euo pipefail
export LC_ALL=C PATH=/usr/sbin:/usr/bin:/sbin:/bin

usage() {
    cat <<'HELP'
Usage: bash tower-stack.sh [--dry-run | --apply | --help]
  --dry-run   Default. Show what would change. Changes nothing.
  --apply     Run as root on the installed Tower, after `tower-provision.sh --apply`.

What --apply does, each step skipped when already done:
  1. wti-bot account: a normal user (uid 1000+) with a locked password, no login shell,
     and no supplementary groups. Refuses an existing wti-bot that differs.
  2. A subordinate uid/gid range of 65536 for wti-bot (needed by rootless Podman),
     placed after every existing range in /etc/subuid and /etc/subgid.
  3. loginctl enable-linger wti-bot, so its user services and /run/user/UID exist
     without a login. Then reports cgroup v2 and `podman info` as wti-bot.
  4. JDK 17 (openjdk-17-jdk-headless) from the configured Ubuntu archive, and JDK 8
     only if that archive offers it. No third-party repositories.
  5. Prometheus and the node exporter (and cAdvisor if the archive offers it), from the
     Ubuntu archive, listening on 127.0.0.1 only. Services are kept from starting
     until they are bound to localhost; if any port is missing or listens beyond
     127.0.0.1, the metrics units are stopped and disabled.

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
range_size=65536
policy_rc=/usr/sbin/policy-rc.d
units=() new_units=() made_policy=0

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
# has_range FILE -> true if wti-bot already has at least one full range in FILE.
has_range() {
    awk -F: -v u="$user" -v n="$range_size" '$1 == u && $3 >= n { ok = 1 } END { exit !ok }' "$1"
}
# candidate PACKAGE -> true if the configured APT sources offer PACKAGE.
candidate() {
    local c
    c=$(apt-cache policy "$1" 2>/dev/null | awk '$1 == "Candidate:" {print $2}')
    [[ -n $c && $c != '(none)' ]]
}
installed() { dpkg-query -W -f='${Status}' "$1" 2>/dev/null | grep -q 'install ok installed'; }

# set_default_args FILE ARGS -> make FILE's ARGS= line exactly ARGS. Refuses if FILE sets
# ARGS to something else, since that is a local setting we would overwrite.
set_default_args() {
    local file=$1 want=$2 have
    have=$(sed -n 's/^ARGS=//p' "$file" 2>/dev/null | tail -n 1)
    if [[ $have == "\"$want\"" ]]; then return 0; fi
    [[ -z $have || $have == '""' ]] || die "$file already sets ARGS=$have; review it by hand."
    if grep -q '^ARGS=' "$file" 2>/dev/null; then
        sed -i "s|^ARGS=.*|ARGS=\"$want\"|" "$file"
    else
        printf 'ARGS="%s"\n' "$want" >> "$file"
    fi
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

# --- 1. The wti-bot account -------------------------------------------------------------------
account() {
    say '== 1. wti-bot account'
    if id -u "$user" >/dev/null 2>&1; then
        local uid primary extra shell
        uid=$(id -u "$user")
        # A normal (uid >= 1000), non-root account only: a system or root account must never
        # become the worker.
        (( uid >= 1000 && uid < 60000 )) || die "$user exists with uid $uid; expected a normal user (1000-59999)."
        # No supplementary groups at all: only its own primary group.
        primary=$(id -gn "$user")
        [[ $primary == "$user" ]] || die "$user's primary group is $primary; expected its own group $user."
        extra=$(id -nG "$user" | tr ' ' '\n' | grep -vx "$primary" | paste -sd' ' -) || true
        [[ -z $extra ]] || die "$user is also in: $extra. Remove those groups by hand first."
        shell=$(getent passwd "$user" | cut -d: -f7)
        [[ $shell == /usr/sbin/nologin || $shell == /bin/false ]] ||
            die "$user has login shell $shell; expected /usr/sbin/nologin."
        say "ok: $user exists (uid $uid), only group $primary, shell $shell"
    else
        step "create $user (home /home/$user, shell /usr/sbin/nologin, own group)" -- \
            useradd --create-home --home-dir "/home/$user" --shell /usr/sbin/nologin --user-group "$user"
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

# --- 2. Subordinate uid/gid range -------------------------------------------------------------
subids() {
    say '== 2. subuid/subgid range'
    local start end args=()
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

# --- 4. JDKs ----------------------------------------------------------------------------------
jdks() {
    say '== 4. JDKs (Ubuntu archive only)'
    local want=()
    if installed openjdk-17-jdk-headless; then say 'ok: JDK 17 installed'
    elif candidate openjdk-17-jdk-headless; then want+=(openjdk-17-jdk-headless)
    else die 'openjdk-17-jdk-headless has no APT candidate; the builds need JDK 17.'
    fi
    if installed openjdk-8-jdk-headless; then say 'ok: JDK 8 installed'
    elif candidate openjdk-8-jdk-headless; then want+=(openjdk-8-jdk-headless)
    else say 'GAP: JDK 8 is not in the configured Ubuntu archive. XApi'"'"'s legacy Gradle builds need it; decide separately (no third-party repo added here).'
    fi
    (( ${#want[@]} == 0 )) || apt_install "${want[@]}"
}

# --- 5. Local-only metrics --------------------------------------------------------------------
metrics() {
    say '== 5. Prometheus, node exporter, cAdvisor (127.0.0.1 only)'
    local want=() p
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
        # the metrics units, so nothing is left serving (or set to start) on all addresses.
        new_units=("${want[@]}")   # the package names here are also the unit names
        trap 'metrics_down; drop_policy' EXIT
        if (( ${#want[@]} )); then
            # Keep new services from starting at install time, before they are bound to localhost.
            # An existing policy-rc.d belongs to someone else: stop rather than replace or remove it.
            [[ ! -e $policy_rc ]] || die "$policy_rc already exists; remove or review it first."
            printf '#!/bin/sh\nexit 101\n' > "$policy_rc"; chmod 0755 "$policy_rc"; made_policy=1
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
    for port in "${ports[@]}"; do
        grep -qx "127.0.0.1:$port" <<< "$listening" || { say "missing: 127.0.0.1:$port"; bad=1; }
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
# metrics_down (on any failure): stop the metrics units this run (re)started, and also disable the
# ones this run newly installed. Units that were enabled before this run stay enabled.
metrics_down() {
    local u n
    for u in "${units[@]}"; do
        systemctl stop "$u" >/dev/null 2>&1 || true
        for n in "${new_units[@]}"; do
            [[ $n != "$u" ]] || systemctl disable "$u" >/dev/null 2>&1 || true
        done
    done
}
write_cadvisor_dropin() {
    local bin dir=/etc/systemd/system/cadvisor.service.d
    bin=$(command -v cadvisor) || die 'cadvisor binary not found after install.'
    mkdir -p "$dir"
    printf '[Service]\nExecStart=\nExecStart=%s -listen_ip=127.0.0.1 -port=8080 -docker_only=false\n' "$bin" \
        > "$dir/10-wtibot-localhost.conf"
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
    (( $# <= 1 )) || { usage >&2; exit 2; }
    mode=${1---dry-run}
    case "$mode" in
        --help|-h) usage; exit 0 ;;
        --dry-run|--apply) ;;
        *) printf 'Unknown option: %s\n' "$mode" >&2; usage >&2; exit 2 ;;
    esac
    check_system
    if [[ $mode == --apply ]]; then
        (( EUID == 0 )) || die 'Use: sudo bash ./tower-stack.sh --apply'
        apt-get --error-on=any update
    fi
    say "Mode: $mode"
    account
    subids
    linger
    jdks
    metrics
    later_stages
    if [[ $mode == --dry-run ]]; then
        say 'Dry run complete. To apply: sudo bash ./tower-stack.sh --apply'
    else
        say 'Stage 2 applied.'
    fi
}

# Run only when executed, so the helpers can be tested by sourcing this file.
if [[ ${BASH_SOURCE[0]} == "$0" ]]; then main "$@"; fi
