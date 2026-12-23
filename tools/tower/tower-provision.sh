#!/usr/bin/env bash
# Provision the installed Ubuntu 26.10 build host from its configured APT sources.
set -euo pipefail
# Root runs this: use the system PATH only, never the caller's.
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
Usage: bash tower-provision.sh [--dry-run | --apply | --help]
  --dry-run   Default. Simulate the install using the existing local APT indexes.
  --apply     Run as root on the installed system. Refresh indexes, simulate,
              then install the build tools. Uses the package manager's defaults
              for package configuration and service maintainer scripts.
  --help      Print this help.

Includes Git, curl, CA certificates, jq, rsync, native build tools, SMART/NVMe
utilities and rootless Podman prerequisites. Includes default-jdk-headless if
the configured Ubuntu repositories offer a candidate. Run Podman as your normal
login user; rootless operation also requires allocations in /etc/subuid and
/etc/subgid. This script does not assign or change those ranges.

Optional, separate setup:
  Private Tailscale client: https://pkgs.tailscale.com/stable/ (Ubuntu stonking)
  Local Codex CLI: https://developers.openai.com/codex/cli/
  Installing a local CLI alone does not grant remote access to Tower.
HELP
}

die() {
    printf 'Stopped: %s\n' "$*" >&2
    exit 1
}

if (( $# > 1 )); then
    usage >&2
    exit 2
fi
mode=${1---dry-run}
case "$mode" in
    --help|-h) usage; exit 0 ;;
    --dry-run|--apply) ;;
    *) printf 'Unknown option: %s\n' "$mode" >&2; usage >&2; exit 2 ;;
esac

[[ -r /etc/os-release ]] || die 'Cannot identify the operating system.'
# shellcheck source=/dev/null
source /etc/os-release
[[ ${ID:-} == ubuntu && ${VERSION_ID:-} == 26.10 ]] ||
    die 'Requires installed Ubuntu 26.10.'

# Read mount metadata only. A live USB overlay, installer, or RAM root is unsafe.
IFS= read -r cmdline < /proc/cmdline || die 'Cannot read the boot command line.'
if [[ " $cmdline " =~ [[:space:]]boot=(casper|live)([[:space:]]|$) ||
      -d /run/casper || -d /rofs ]]; then
    die 'Live installer detected. Boot the installed system.'
fi
root_mount=$(findmnt --kernel --noheadings --output FSTYPE,SOURCE --mountpoint /) ||
    die 'Cannot identify the root mount.'
read -r root_type root_source <<< "$root_mount"
case "$root_type" in
    ext4|xfs|btrfs) ;;
    *) die "Cannot verify an installed disk root (filesystem: $root_type)." ;;
esac
case "$root_source" in
    /dev/loop*|/dev/ram*|/dev/zram*) die "Live or memory-backed root: $root_source." ;;
    /dev/*) ;;
    *) die "Cannot verify an installed block-device root: $root_source." ;;
esac

packages=(
    ca-certificates curl git jq rsync build-essential pkg-config
    smartmontools nvme-cli podman uidmap passt slirp4netns fuse-overlayfs
)
if [[ $mode == --apply ]]; then
    (( EUID == 0 )) || die 'Use sudo bash ./tower-provision.sh --apply.'
    apt-get --error-on=any update
fi

# Do not add third-party repos or switch Ubuntu suites to obtain Java.
policy=$(apt-cache policy default-jdk-headless)
candidate=$(awk '$1 == "Candidate:" {print $2}' <<< "$policy")
if [[ -n $candidate && $candidate != '(none)' ]]; then
    packages+=(default-jdk-headless)
else
    printf '%s\n' 'Optional Java JDK has no local APT candidate; skipping it.'
fi

options=(--no-install-recommends --no-upgrade --no-remove)
printf 'Mode: %s. Requested packages:\n  %s\n' "$mode" "${packages[*]}"
plan=$(apt-get --simulate "${options[@]}" install "${packages[@]}") ||
    die 'APT simulation failed. Check sources, package indexes and dependencies.'
printf '%s\n' "$plan"
if grep -Eq '^Remv |^Inst [^ ]+ \[' <<< "$plan"; then
    die 'The package plan requires an upgrade or removal. Review it separately.'
fi

if [[ $mode == --dry-run ]]; then
    printf '%s\n' 'Dry run complete. To install: sudo bash ./tower-provision.sh --apply'
    exit 0
fi

apt-get --yes "${options[@]}" install "${packages[@]}"
printf '%s\n' 'Base tools installed. Use Podman from your normal login.'
