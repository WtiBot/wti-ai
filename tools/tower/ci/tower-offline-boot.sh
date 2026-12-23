#!/usr/bin/env bash
# First boot only. All virsh calls use the local system driver.
set +x
set -euo pipefail
export LC_ALL=C PATH=/usr/sbin:/usr/bin:/sbin:/bin
umask 077
uri=qemu:///system
parent=/var/lib/libvirt/images
keyring=/usr/share/keyrings/ubuntu-cloudimage-keyring.gpg
signer=D2EB44626FDDC30B513D5BB71A5D6C4C7DB87C81
url=https://cloud-images.ubuntu.com/releases/24.04/release
image=ubuntu-24.04-server-cloudimg-amd64.img
fail() { printf 'Stopped: %s\n' "$*" >&2; exit 1; }
usage() { echo 'tower-offline-boot.sh --preflight | --boot [VCPUS RAM_MiB] | --check UUID | --cleanup UUID | --preview | --preview-seed'; }
v() { virsh -c "$uri" "$@"; }
uuid_ok() { [[ $1 =~ ^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$ ]]; }
placement() {
    uuid_ok "$1" || fail 'Expected the trial UUID.'
    uuid=$1
    # Fixed root-controlled path. No user-provided filesystem path enters the XML.
    dir=$parent/offline-boot-$uuid
}
domain_xml() {
    cat <<XML
<domain type="kvm">
  <name>offline-boot-$uuid</name><uuid>$uuid</uuid>
  <memory unit="MiB">$ram</memory><vcpu>$cpus</vcpu>
  <os><type arch="x86_64" machine="q35">hvm</type><boot dev="hd"/></os>
  <features><acpi/><apic/></features>
  <on_poweroff>destroy</on_poweroff><on_reboot>destroy</on_reboot><on_crash>destroy</on_crash>
  <devices>
    <disk type="file" device="disk"><driver name="qemu" type="qcow2"/>
      <source file="$dir/overlay.qcow2"/><target dev="vda" bus="virtio"/></disk>
    <disk type="file" device="cdrom"><driver name="qemu" type="raw"/>
      <source file="$dir/seed.iso"/><target dev="sda" bus="sata"/><readonly/></disk>
    <serial type="pty"><target port="0"/></serial>
    <console type="pty"><target type="serial" port="0"/></console>
    <memballoon model="none"/>
  </devices>
</domain>
XML
}
user_data() {
    cat <<YAML
#cloud-config
users:
  - name: trial
    lock_passwd: false
    passwd: '$1'
    shell: /bin/bash
disable_root: true
ssh_pwauth: false
bootcmd:
  - [systemctl, mask, --now, ssh.socket, ssh.service]
package_update: false
package_upgrade: false
YAML
}
storage_check() {
    local path
    for path in /var /var/lib /var/lib/libvirt "$parent"; do
        [[ $(realpath -e "$path") == "$path" && -d $path && $(stat -c %u "$path") == 0 ]] || fail "Review storage directory $path."
        (( (8#$(stat -c %a "$path") & 0022) == 0 )) || fail "Storage ancestor $path is group/world writable; review before use."
    done
}
preflight() {
    local cmd
    for cmd in virsh qemu-system-x86_64 qemu-img cloud-localds jq xmllint openssl curl gpgv sha256sum; do
        command -v "$cmd" >/dev/null || fail "Missing $cmd"
    done
    [[ $(uname -m) == x86_64 && -c /dev/kvm && -r $keyring ]] || fail 'Check amd64, /dev/kvm and the Ubuntu cloud image keyring (ubuntu-keyring).'
    v domcapabilities --arch x86_64 --machine q35 --virttype kvm >/dev/null
    storage_check
    echo 'PASS local KVM/Q35, image tools, keyring and storage path'
}
verify_domain() {
    local xml
    xml=$(v dumpxml "$uuid")
    xp() { xmllint --nonet --xpath "$1" - <<<"$xml"; }
    [[ $(xp 'string(/domain/@type)') == kvm && $(xp 'string(/domain/uuid)') == "$uuid" &&
       $(xp 'string(/domain/name)') == "offline-boot-$uuid" &&
       $(xp 'count(/domain/devices/interface|/domain/devices/graphics|/domain/devices/filesystem|/domain/devices/hostdev|/domain/devices/channel|/domain/devices/vsock|/domain/devices/parallel|/domain/devices/redirdev|/domain/*[local-name()="commandline"])') == 0 &&
       $(xp 'count(/domain/devices/serial[@type="pty"])') == 1 && $(xp 'count(/domain/devices/console[@type="pty"])') == 1 &&
       $(xp 'count(/domain/devices/disk)') == 2 && $(xp 'string(/domain/devices/disk[@device="disk"]/source/@file)') == "$dir/overlay.qcow2" &&
       $(xp 'string(/domain/devices/disk[@device="cdrom"]/source/@file)') == "$dir/seed.iso" &&
       $(xp 'count(/domain/devices/disk[@device="cdrom"]/readonly)') == 1 ]] || fail 'Guest XML differs from the offline recipe.'
    printf 'PASS KVM guest %s: zero NICs, local PTY, overlay and read-only seed\n' "$uuid"
}
boot() {
    preflight
    [[ -t 0 && -t 1 ]] || fail 'Use a private interactive host terminal for the disposable password.'
    placement "$(< /proc/sys/kernel/random/uuid)"
    mkdir -m 0711 -- "$dir"
    cd "$dir"
    printf '%s\n' "$uuid" > trial-id
    printf 'Trial UUID %s\nDirectory %s\n' "$uuid" "$dir"
    for file in SHA256SUMS SHA256SUMS.gpg "$image"; do
        curl --disable --fail --show-error --silent --location --proto '=https' --proto-redir '=https' --retry 2 "$url/$file" -o "$file"
    done
    gpgv --keyring "$keyring" --status-fd 1 SHA256SUMS.gpg SHA256SUMS > signature.status
    awk -v fp="$signer" '$2=="VALIDSIG" && ($3==fp || $NF==fp) {ok=1} END {exit !ok}' signature.status || fail 'Unexpected signing key.'
    awk -v file="$image" '($2==file || $2=="*"file) {print $1 "  " file; n++} END {exit n!=1}' SHA256SUMS > image.sha256
    sha256sum --check --strict image.sha256
    qemu-img info --output=json -f qcow2 "$image" | jq -e '.format=="qcow2" and (has("backing-filename")|not)' >/dev/null
    chmod 0444 "$image"
    qemu-img create -q -f qcow2 -F qcow2 -b "$dir/$image" overlay.qcow2
    local password hash
    password=$(openssl rand -hex 12)
    hash=$(printf '%s\n' "$password" | openssl passwd -6 -stdin)
    user_data "$hash" > user-data
    printf 'instance-id: iid-%s\nlocal-hostname: offline-trial\n' "$uuid" > meta-data
    cloud-localds seed.iso user-data meta-data
    chmod 0444 seed.iso
    domain_xml > domain.xml
    v create --paused domain.xml
    # A mismatch exits with the domain still paused; use exact-UUID destroy and cleanup.
    verify_domain
    printf 'One-use local guest login: trial   Password: %s\n' "$password" >/dev/tty
    unset password hash
    v resume "$uuid"
    printf 'Console: sudo virsh -c %s console %s  (Enter for login; Ctrl+] detaches)\n' "$uri" "$uuid"
    printf 'Stop: sudo virsh -c %s destroy %s\nCleanup: sudo bash %q --cleanup %s\n' "$uri" "$uuid" "$self" "$uuid"
}
cleanup() {
    local domains
    storage_check
    [[ $(realpath -e -- "$dir") == "$dir" && -d $dir && $(stat -c %u "$dir") == 0 &&
       -f $dir/trial-id && ! -L $dir/trial-id && $(<"$dir/trial-id") == "$uuid" ]] || fail 'Trial directory marker mismatch.'
    domains=$(v list --all --uuid)
    [[ $'\n'$domains$'\n' != *$'\n'"$uuid"$'\n'* ]] || fail 'Domain still present; stop the exact trial UUID first.'
    cd "$dir"
    rm -f -- overlay.qcow2 seed.iso domain.xml user-data meta-data "$image" SHA256SUMS SHA256SUMS.gpg signature.status image.sha256
    [[ -z $(find . -mindepth 1 -maxdepth 1 ! -name trial-id -print -quit) ]] || fail 'Unexpected files remain; review the directory.'
    rm -- trial-id
    cd /
    rmdir -- "$dir"
    printf 'PASS trial UUID absent and trial directory removed: %s\n' "$uuid"
}
self=$(realpath -- "$0")
cpus=2 ram=2048
case ${1:-} in
    --preview-seed) [[ $# == 1 ]] || exit 2; user_data "!"; exit ;;
    --preview) [[ $# == 1 ]] || exit 2; placement 11111111-1111-4111-8111-111111111111; domain_xml; exit ;;
    --help|-h) usage; exit ;;
    --preflight|--boot|--cleanup|--check) ;;
    *) usage >&2; exit 2 ;;
esac
(( EUID == 0 )) || fail 'Run the reviewed host command with sudo.'
case $1 in
    --preflight) [[ $# == 1 ]] || exit 2; preflight ;;
    --boot)
        if [[ $# == 3 ]]; then cpus=$2; ram=$3; else [[ $# == 1 ]] || exit 2; fi
        [[ $cpus =~ ^[1-4]$ && $ram =~ ^[1-9][0-9]{3}$ ]] && (( ram >= 1024 && ram <= 8192 )) || fail 'Use 1-4 CPUs and 1024-8192 MiB.'
        boot ;;
    --check|--cleanup)
        [[ $# == 2 ]] || exit 2; placement "$2"
        if [[ $1 == --check ]]; then verify_domain; else cleanup; fi ;;
esac
