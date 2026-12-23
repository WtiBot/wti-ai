#!/usr/bin/env bash
# Embedded in the fresh proof guest's NoCloud seed by tower-offline-boot.sh.
set -euo pipefail
export LC_ALL=C PATH=/usr/sbin:/usr/bin:/sbin:/bin
umask 077
media=/mnt/tower-stage
worker=towerproof
fail() { echo "Proof failed: $*" >&2; exit 1; }
only_lo() { local interfaces=(/sys/class/net/*); [[ ${interfaces[*]} == /sys/class/net/lo ]]; }

worker_build() {
    [[ $(id -un) == "$worker" && $(id -u) != 0 && $(id -Gn) == "$worker" && $HOME == "/home/$worker" ]] ||
        fail 'Unexpected worker identity'
    only_lo || fail 'Unexpected guest network interface'
    local media=$1 ref id got info out remaining
    ref=$(jq -er '.image' "$media/artifacts.json")
    id=$(jq -er '.config_id' "$media/artifacts.json")
    [[ $ref =~ ^docker\.io/library/gradle(:[a-zA-Z0-9_.-]+)?@sha256:[a-f0-9]{64}$ && $id =~ ^[a-f0-9]{64}$ ]] ||
        fail 'Invalid media image identity'
    info=$(podman --remote=false info --format '{{.Host.Security.Rootless}} {{.Host.CgroupsVersion}} {{.Host.CgroupManager}}')
    [[ $info == 'true v2 systemd' ]] || fail "Unexpected engine: $info"
    podman --remote=false unshare skopeo --override-os linux --override-arch amd64 copy --preserve-digests \
        "dir:$media/image" "containers-storage:$ref"
    got=$(podman --remote=false image inspect --format '{{.ID}}' "$ref")
    [[ ${got#sha256:} == "$id" ]] || fail 'Loaded config ID differs from hosted proof'
    out=$(mktemp)
    bash "$media/fixture/verify.sh" --image "$ref" 2>&1 | tee "$out"
    grep -Fxq 'PASS fixture-tree=f2013296c2b3673781281284b3f8f789872fc3d2 checkout=7256ba9b47733ca7297977b388374ced146189bf build=gradle-offline result=synthetic-ok' "$out"
    grep -Fxq "PASS image=$ref local-id=$id network=none" "$out"
    grep -Eq '^Removed container [0-9a-f]{64}$' "$out"
    remaining=$(podman --remote=false ps -aq) || fail "Cannot verify container removal"
    [[ -z $remaining ]] || fail 'Container still present'
}
install_packages() {
    local media=$1 plan=$2 package version arch
    shopt -s nullglob
    local debs=("$media"/debs/*.deb)
    (( ${#debs[@]} > 0 )) || fail 'No staged packages'
    [[ $(wc -l < "$media/packages.tsv") == "${#debs[@]}" ]] || fail 'Package inventory mismatch'
    export DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=l
    local apt_dir
    apt_dir=$(mktemp -d -- "${TMPDIR:-/var/tmp}/tower-proof-apt.XXXXXXXX")
    mkdir -p -- "$apt_dir"/{sources.list.d,lists/partial,cache/archives/partial}
    : > "$apt_dir/sources.list"
    # Noble APT with --no-download hands dpkg an absolute path on an archive
    # cache hit. Stage only the SHA256SUMS-verified, APT-named files from the ISO.
    cp --reflink=auto -- "${debs[@]}" "$apt_dir/cache/archives/"
    local apt=(apt-get
         -o "Dir::Etc::sourcelist=$apt_dir/sources.list" -o "Dir::Etc::sourceparts=$apt_dir/sources.list.d"
         -o "Dir::State::lists=$apt_dir/lists" -o "Dir::Cache=$apt_dir/cache"
         -o "Dir::Cache::pkgcache=$apt_dir/cache/pkgcache.bin" -o "Dir::Cache::srcpkgcache=$apt_dir/cache/srcpkgcache.bin"
         -o "Dir::Cache::archives=$apt_dir/cache/archives" -o DPkg::Lock::Timeout=120
         -o Dpkg::Options::=--force-confold --no-download --no-remove --no-install-recommends)
    "${apt[@]}" -s install "${debs[@]}" > "$plan"
    if grep -Eq '^Remv |will be DOWNGRADED' "$plan"; then fail 'Unsafe offline package plan'; fi
    "${apt[@]}" -y install "${debs[@]}"
    while IFS=$'\t' read -r package version arch; do
        [[ $(dpkg-query -W -f='${db:Status-Abbrev} ${Version} ${Architecture}' "$package") == "ii  $version $arch" ]] ||
            fail "Unexpected installed package: $package"
    done < "$media/packages.tsv"
}
finish_proof() {
    local rc=$1 serial=$2 log=$3 verdict=fail marker
    if [[ -n ${mirror_pid:-} ]]; then
        # Release the pipe and drain both outputs before the host sees the final line.
        exec >/dev/null 2>&1
        wait "$mirror_pid" || printf 'Proof output mirror reported an I/O error.\n' >> "$log" || :
    fi
    if (( rc == 0 )); then
        if [[ $phase == complete ]]; then verdict=pass; else rc=1; fi
    fi
    printf -v marker 'TOWER_PROOF_V1 %s %s %s %s %s' "$uuid" "$sha" "$verdict" "$phase" "$rc"
    # Keep the guest copy durable before a successful host receipt stops this VM.
    if ! printf '\n%s\n' "$marker" >> "$log" || ! sync -f "$log"; then
        rc=1
        marker="TOWER_PROOF_V1 $uuid $sha fail logging 1"
    fi
    # A tty hangup invalidates existing descriptors. Open the serial device anew.
    if [[ ! -c $serial ]] || ! printf '\n%s\n' "$marker" > "$serial"; then
        printf 'Final serial delivery failed.\n' >> "$log" && sync -f "$log"
        return 1
    fi
    return "$rc"
}
[[ ${BASH_SOURCE[0]} == "$0" ]] || return 0
if [[ ${1:-} == --worker ]]; then worker_build /opt/tower-proof-inputs; exit; fi

[[ $# == 2 && $1 =~ ^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$ && $2 =~ ^[a-f0-9]{64}$ ]] || exit 2
uuid=$1 sha=$2
[[ $EUID == 0 && $(systemd-detect-virt --vm) =~ ^(kvm|qemu)$ ]] || fail 'Expected a disposable QEMU guest'
phase=identity
guest_log=/var/log/tower-offline-proof.log
mirror_pid=
trap 'rc=$?; trap - EXIT; finish_proof "$rc" /dev/ttyS0 "$guest_log"; exit $?' EXIT
: > "$guest_log"
[[ -c /dev/ttyS0 ]] || fail 'Missing proof serial device'
exec > >(tee --output-error=warn -a "$guest_log" /dev/ttyS0 >/dev/null 2>>"$guest_log") 2>&1
mirror_pid=$!
[[ $(< /var/lib/cloud/data/instance-id) == "iid-$uuid" ]] || fail 'Wrong NoCloud instance'
. /etc/os-release
[[ $ID == ubuntu && $VERSION_CODENAME == noble && $(dpkg --print-architecture) == amd64 ]]
only_lo || fail 'Guest has a NIC'
phase=serial
getty='serial-getty@ttyS0.service'
[[ $(systemctl show -p LoadState --value "$getty") == masked &&
   $(systemctl show -p ActiveState --value "$getty") == inactive ]] || fail 'Proof serial getty is not masked and inactive'
phase=media
dev=$(blkid -L TOWER_STAGE)
[[ -b $dev && $(blockdev --getro "$dev") == 1 ]]
printf '%s  %s\n' "$sha" "$dev" | sha256sum --check --strict -
mkdir -p "$media"
mount -t iso9660 -o ro,nosuid,nodev,noexec "$dev" "$media"
(cd "$media" && sha256sum --quiet --strict -c SHA256SUMS)
phase=packages
install_packages "$media" /run/tower-proof-apt.plan
phase=worker
install -d -m 0755 /opt/tower-proof-inputs
cp -R -- "$media/image" "$media/fixture" "$media/artifacts.json" /opt/tower-proof-inputs/
chmod -R a+rX,go-w /opt/tower-proof-inputs
if id -u "$worker" >/dev/null 2>&1; then fail 'Worker already exists'; fi
useradd --create-home --user-group --shell /usr/sbin/nologin --password '!' "$worker"
uid=$(id -u "$worker")
gid=$(id -g "$worker")
for table in /etc/subuid /etc/subgid; do
    awk -F: -v u="$worker" '$1==u && $3>=65536 {ok=1} END{exit !ok}' "$table" || fail "Missing subids in $table"
done
install -d -m 0755 "/etc/systemd/system/user@$uid.service.d"
printf '[Service]\nDelegate=cpu cpuset io memory pids\n' > "/etc/systemd/system/user@$uid.service.d/proof.conf"
systemctl daemon-reload
loginctl enable-linger "$worker"
systemctl start "user@$uid.service"
cd /
phase=build
setpriv --reuid="$uid" --regid="$gid" --init-groups env -i PATH="$PATH" LC_ALL=C HOME="/home/$worker" USER="$worker" LOGNAME="$worker" \
    XDG_RUNTIME_DIR="/run/user/$uid" DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/$uid/bus" \
    systemd-run --user --wait --pipe --collect --quiet --property=Delegate=yes \
    --setenv="HOME=/home/$worker" --setenv="XDG_RUNTIME_DIR=/run/user/$uid" --setenv="DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/$uid/bus" \
    /bin/bash "$0" --worker
only_lo || fail 'Guest NIC changed'
phase=complete
