#!/usr/bin/env bash
# First boot only. All virsh calls use the local system driver.
set +x
set -euo pipefail
export LC_ALL=C PATH=/usr/sbin:/usr/bin:/sbin:/bin
umask 077
uri=qemu:///system
proof_marker=TOWER_PROOF_V1
proof_schema=tower-offline-proof-v1
# Public linux-x64 release asset verified by the stage builder.
runner_version=2.338.2
runner_digest=baebf204307bac6193480852732f0aba2ae97b6c5597c244f4d5558390147c40
runner_lane() { proof_marker=TOWER_RUNNER_V1; proof_schema=tower-offline-runner-v1; }
parent=/var/lib/libvirt/images
keyring=/usr/share/keyrings/ubuntu-cloudimage-keyring.gpg
signer=D2EB44626FDDC30B513D5BB71A5D6C4C7DB87C81
url=https://cloud-images.ubuntu.com/releases/24.04/release
image=ubuntu-24.04-server-cloudimg-amd64.img
fail() { printf 'Stopped: %s\n' "$*" >&2; exit 1; }
usage() { echo 'tower-offline-boot.sh --preflight | --boot [VCPUS RAM_MiB] | --check UUID | --cleanup UUID | --prove ISO SHA256 [TIMEOUT_SECONDS] | --prove-runner ISO SHA256 [TIMEOUT_SECONDS] | --proof-cleanup UUID | --preview | --preview-seed'; }
v() { virsh -c "$uri" "$@"; }
uuid_ok() { [[ $1 =~ ^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$ ]]; }
placement() {
    uuid_ok "$1" || fail 'Expected the trial UUID.'
    uuid=$1
    # Fixed root-controlled path. No user-provided filesystem path enters the XML.
    dir=$parent/offline-$kind-$uuid
}
domain_xml() {
    cat <<XML
<domain type="kvm">
  <name>offline-$kind-$uuid</name><uuid>$uuid</uuid>
  <memory unit="MiB">$ram</memory><vcpu>$cpus</vcpu>
  <os><type arch="x86_64" machine="q35">hvm</type><boot dev="hd"/></os>
  <features><acpi/><apic/></features>
  <on_poweroff>destroy</on_poweroff><on_reboot>destroy</on_reboot><on_crash>destroy</on_crash>
  <devices>
    <disk type="file" device="disk"><driver name="qemu" type="qcow2"/>
      <source file="$dir/overlay.qcow2"/><target dev="vda" bus="virtio"/></disk>
    <disk type="file" device="cdrom"><driver name="qemu" type="raw"/>
      <source file="$dir/seed.iso"/><target dev="sda" bus="sata"/><readonly/></disk>
$(if [[ $kind == proof ]]; then
    cat <<PROOF_XML
    <disk type="file" device="cdrom"><driver name="qemu" type="raw"/>
      <source file="$dir/stage.iso"/><target dev="sdb" bus="sata"/><readonly/></disk>
    <serial type="file"><source path="$dir/proof.serial" append="on"/><target port="0"/></serial>
PROOF_XML
else
    printf '%s\n' '    <serial type="pty"><target port="0"/></serial>' '    <console type="pty"><target type="serial" port="0"/></console>'
fi)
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
    xml=$(timeout 20 virsh -c "$uri" dumpxml "$uuid")
    xp() { xmllint --nonet --xpath "$1" - <<<"$xml"; }
    [[ $(xp 'string(/domain/@type)') == kvm && $(xp 'string(/domain/uuid)') == "$uuid" &&
       $(xp 'string(/domain/name)') == "offline-$kind-$uuid" &&
       $(xp 'count(/domain/devices/interface|/domain/devices/graphics|/domain/devices/filesystem|/domain/devices/hostdev|/domain/devices/channel|/domain/devices/vsock|/domain/devices/parallel|/domain/devices/redirdev|/domain/*[local-name()="commandline"])') == 0 &&
       $(xp 'count(/domain/devices/disk[@device="disk"])') == 1 &&
       $(xp 'string(/domain/devices/disk[@device="disk"]/source/@file)') == "$dir/overlay.qcow2" &&
       $(xp 'string(/domain/devices/disk[target/@dev="sda"]/source/@file)') == "$dir/seed.iso" &&
       $(xp 'count(/domain/devices/disk[target/@dev="sda"]/readonly)') == 1 ]] || fail 'Unexpected guest device or disk.'
    if [[ $kind == proof ]]; then
        [[ $(xp 'count(/domain/devices/disk)') == 3 && $(xp 'count(/domain/devices/serial)') == 1 &&
           $(xp 'string(/domain/devices/serial[@type="file"]/source/@path)') == "$dir/proof.serial" &&
           $(xp 'string(/domain/devices/disk[@device="cdrom" and target/@dev="sdb"]/source/@file)') == "$dir/stage.iso" &&
           $(xp 'count(/domain/devices/disk[target/@dev="sdb"]/readonly)') == 1 ]] || fail 'Unexpected proof serial or stage disk.'
    else
        [[ $(xp 'count(/domain/devices/disk)') == 2 && $(xp 'count(/domain/devices/serial[@type="pty"])') == 1 &&
           $(xp 'count(/domain/devices/console[@type="pty"])') == 1 ]] || fail 'Unexpected interactive boot devices.'
    fi
    printf 'PASS KVM guest %s: zero NICs and expected %s devices\n' "$uuid" "$kind"
}
new_trial() {
    placement "$(< /proc/sys/kernel/random/uuid)"
    mkdir -m 0711 -- "$dir"
    cd "$dir"
    printf '%s\n' "$uuid" > trial-id
    printf 'Trial UUID %s\nDirectory %s\n' "$uuid" "$dir"
}
prepare_overlay() {
    local file
    for file in SHA256SUMS SHA256SUMS.gpg "$image"; do
        curl --disable --fail --show-error --silent --location --connect-timeout 15 --max-time 300 --retry-max-time 300 --proto '=https' --proto-redir '=https' --retry 2 "$url/$file" -o "$file"
    done
    gpgv --keyring "$keyring" --status-fd 1 SHA256SUMS.gpg SHA256SUMS > signature.status
    awk -v fp="$signer" '$2=="VALIDSIG" && ($3==fp || $NF==fp) {ok=1} END {exit !ok}' signature.status || fail 'Unexpected signing key.'
    awk -v file="$image" '($2==file || $2=="*"file) {print $1 "  " file; n++} END {exit n!=1}' SHA256SUMS > image.sha256
    sha256sum --check --strict image.sha256
    qemu-img info --output=json -f qcow2 "$image" | jq -e '.format=="qcow2" and (has("backing-filename")|not)' >/dev/null
    chmod 0444 "$image"
    qemu-img create -q -f qcow2 -F qcow2 -b "$dir/$image" overlay.qcow2
}
boot() {
    preflight
    [[ -t 0 && -t 1 ]] || fail 'Use a private interactive host terminal for the disposable password.'
    new_trial
    prepare_overlay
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
    if [[ $kind == proof ]]; then rm -f -- stage.iso proof.serial receipt.json; fi
    rm -f -- overlay.qcow2 seed.iso domain.xml user-data meta-data "$image" SHA256SUMS SHA256SUMS.gpg signature.status image.sha256
    [[ -z $(find . -mindepth 1 -maxdepth 1 ! -name trial-id -print -quit) ]] || fail 'Unexpected files remain; review the directory.'
    rm -- trial-id
    cd /
    rmdir -- "$dir"
    printf 'PASS trial UUID absent and trial directory removed: %s\n' "$uuid"
}
proof_seed() {
    local guest_script=$1 script_sha pins=""
    if [[ $proof_marker == TOWER_RUNNER_V1 ]]; then pins=" $runner_version $runner_digest"; fi
    script_sha=$(sha256sum "$guest_script" | cut -d' ' -f1)
    cat <<YAML
#cloud-config
users: []
disable_root: true
ssh_pwauth: false
package_update: false
package_upgrade: false
growpart: {mode: auto, devices: ['/']}
resize_rootfs: true
bootcmd:
  - [systemctl, mask, --now, serial-getty@ttyS0.service]
  - [systemctl, mask, --now, ssh.service, ssh.socket]
write_files:
  - path: /usr/local/libexec/tower-proof
    owner: root:root
    permissions: '0755'
    encoding: b64
    content: $(base64 -w0 "$guest_script")
runcmd:
  - [bash, -ec, 'echo "$script_sha  /usr/local/libexec/tower-proof" | sha256sum --strict -c - || { echo "$proof_marker $uuid $expected_sha fail seed 1$pins" > /dev/ttyS0; exit 1; }; exec bash /usr/local/libexec/tower-proof $uuid $expected_sha$pins']
YAML
}
proof_serial() {
    # Validation is exact per invocation. Ignore partial lines and unrelated console output.
    awk -v u="$uuid" -v h="$expected_sha" -v marker="$proof_marker" -v ver="$runner_version" -v digest="$runner_digest" '
        { sub(/\r$/, "") }
        ((marker=="TOWER_PROOF_V1" && NF==6) || (marker=="TOWER_RUNNER_V1" && NF==8 && $7==ver && ("d"$8)==("d"digest))) && $1==marker && ("u"$2)==("u"u) && ("h"$3)==("h"h) &&
        (($4=="pass" && $5=="complete" && $6=="0") ||
         ($4=="fail" && $5~/^[a-z]+$/ && $6~/^[1-9][0-9]?[0-9]?$/ && $6<=255)) { print $4, $5, $6; exit }
    ' "$dir/proof.serial"
}
wait_for_proof() {
    local until=$((SECONDS + wait_seconds)) result verdict phase rc
    local fields='{}'
    if [[ $proof_marker == TOWER_RUNNER_V1 ]]; then
        fields=$(jq -nc --arg v "$runner_version" --arg d "$runner_digest" '{expected_runner_version:$v,expected_runner_sha256:$d}')
    fi
    while (( SECONDS < until )); do
        result=$(proof_serial)
        if [[ -n $result ]]; then
            read -r verdict phase rc <<< "$result"
            jq -nc --arg schema "$proof_schema" --argjson pins "$fields" --arg uuid "$uuid" --arg sha "$expected_sha" --arg result "$verdict" --arg phase "$phase" --argjson rc "$rc" \
                '{schema:$schema,uuid:$uuid,iso_sha256:$sha,result:$result,phase:$phase,guest_exit:$rc} + $pins' | tee "$dir/receipt.json"
            [[ $verdict == pass ]] || return 1
            return
        fi
        sleep 1
    done
    jq -nc --arg schema "$proof_schema" --argjson pins "$fields" --arg uuid "$uuid" --arg sha "$expected_sha" --argjson seconds "$wait_seconds" \
        '{schema:$schema,uuid:$uuid,iso_sha256:$sha,result:"timeout",wait_seconds:$seconds} + $pins' | tee "$dir/receipt.json"
    return 124
}
stop_proof() {
    local rc=$? domains name
    trap - EXIT
    trap '' HUP INT TERM
    domains=$(timeout 20 virsh -c "$uri" list --all --uuid) || { echo 'Cannot confirm VM retirement; inspect the printed UUID.' >&2; exit 1; }
    if [[ $'\n'$domains$'\n' == *$'\n'"$uuid"$'\n'* ]]; then
        name=$(timeout 20 virsh -c "$uri" domname "$uuid") || exit 1
        [[ $name == "offline-proof-$uuid" ]] || { echo 'Unexpected VM identity; refusing to stop it.' >&2; exit 1; }
        timeout 30 virsh -c "$uri" destroy "$uuid" || exit 1
        domains=$(timeout 20 virsh -c "$uri" list --all --uuid) || exit 1
        [[ $'\n'$domains$'\n' != *$'\n'"$uuid"$'\n'* ]] || { echo 'Proof VM still listed.' >&2; exit 1; }
    fi
    printf 'Proof VM absent. Inspect %s/proof.serial and receipt.json before cleanup.\n' "$dir"
    exit "$rc"
}
prove() {
    local input=$1 guest_script size file domains
    expected_sha=$2
    wait_seconds=${3:-1200}
    [[ -f $input && $expected_sha =~ ^[a-f0-9]{64}$ ]] || fail 'Supply a regular stage ISO and its independently verified SHA-256.'
    [[ $wait_seconds =~ ^[1-9][0-9]{0,3}$ ]] || fail 'Supply an integer receipt timeout.'
    (( wait_seconds <= 3600 )) || fail 'Supply at most 3600 seconds.'
    input=$(realpath -e -- "$input")
    guest_script=$(dirname -- "$self")/offline-proof-guest.sh
    [[ -r $guest_script ]] || fail 'Keep offline-proof-guest.sh beside the reviewed boot helper.'
    command -v isoinfo >/dev/null || fail 'Seed readback requires isoinfo (genisoimage).'
    preflight
    new_trial
    printf 'Inspect: sudo tail -n 50 %q\nCleanup: sudo bash %q --proof-cleanup %s\n' "$dir/proof.serial" "$self" "$uuid"
    cp --reflink=auto -- "$input" stage.iso
    printf '%s  stage.iso\n' "$expected_sha" | sha256sum --strict -c -
    chmod 0444 stage.iso
    prepare_overlay
    size=$(qemu-img info --output=json -f qcow2 overlay.qcow2 | jq -er '."virtual-size"')
    if (( size < 20*1024*1024*1024 )); then qemu-img resize -q -f qcow2 overlay.qcow2 20G; fi
    proof_seed "$guest_script" > user-data
    printf 'instance-id: iid-%s\nlocal-hostname: offline-proof\n' "$uuid" > meta-data
    cloud-localds seed.iso user-data meta-data
    for file in user-data meta-data; do
        isoinfo -R -i seed.iso -x "/$file" | cmp -- "$file" -
    done
    chmod 0444 seed.iso
    sha256sum seed.iso
    domain_xml > domain.xml
    : > proof.serial
    domains=$(timeout 20 virsh -c "$uri" list --all --uuid)
    [[ $'\n'$domains$'\n' != *$'\n'"$uuid"$'\n'* ]] || fail 'Allocated UUID already belongs to a domain.'
    trap stop_proof EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    trap 'exit 129' HUP
    timeout 60 virsh -c "$uri" create --paused domain.xml
    verify_domain
    timeout 30 virsh -c "$uri" resume "$uuid"
    printf 'Awaiting serial receipt for %s (up to %s seconds).\n' "$uuid" "$wait_seconds"
    wait_for_proof
}

# Sourceable for fixture tests without running the CLI.
[[ ${BASH_SOURCE[0]} == "$0" ]] || return 0
self=$(realpath -- "$0")
kind=boot cpus=2 ram=2048
case ${1:-} in
    --preview-seed) [[ $# == 1 ]] || exit 2; user_data "!"; exit ;;
    --preview) [[ $# == 1 ]] || exit 2; placement 11111111-1111-4111-8111-111111111111; domain_xml; exit ;;
    --help|-h) usage; exit ;;
    --preflight|--boot|--cleanup|--check|--prove|--prove-runner|--proof-cleanup) ;;
    *) usage >&2; exit 2 ;;
esac
(( EUID == 0 )) || fail 'Run the reviewed host command with sudo.'
case $1 in
    --preflight) [[ $# == 1 ]] || exit 2; preflight ;;
    --boot)
        if [[ $# == 3 ]]; then cpus=$2; ram=$3; else [[ $# == 1 ]] || exit 2; fi
        [[ $cpus =~ ^[1-4]$ && $ram =~ ^[1-9][0-9]{3}$ ]] && (( ram >= 1024 && ram <= 8192 )) || fail 'Use 1-4 CPUs and 1024-8192 MiB.'
        boot ;;
    --prove|--prove-runner)
        [[ $# == 3 || $# == 4 ]] || exit 2
        if [[ $1 == --prove-runner ]]; then runner_lane; fi
        kind=proof; cpus=2; ram=4096; shift; prove "$@" ;;
    --proof-cleanup) [[ $# == 2 ]] || exit 2; kind=proof; placement "$2"; cleanup ;;
    --check|--cleanup)
        [[ $# == 2 ]] || exit 2; placement "$2"
        if [[ $1 == --check ]]; then verify_domain; else cleanup; fi ;;
esac
