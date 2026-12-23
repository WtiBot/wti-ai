#!/usr/bin/env bash
# Local fixtures. The only virtualization tools invoked are the mocks created below.
set -euo pipefail
here=$(cd -- "$(dirname -- "$0")" && pwd -P)
test_path=$PATH
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
export work
mkdir "$work"/{bin,storage}
old=aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa
export old
printf 'stage fixture\n' > "$work/input.iso"
expected_sha=$(sha256sum "$work/input.iso" | cut -d' ' -f1)
export expected_sha

cat > "$work/bin/qemu-img" <<'MOCK'
#!/usr/bin/env bash
[[ "$*" == 'info --output=json -f qcow2 overlay.qcow2' ]] || exit 77
echo '{"virtual-size":21474836480}'
MOCK
cat > "$work/bin/virsh" <<'MOCK'
#!/usr/bin/env bash
set -eu
[[ $1 == -c && $2 == qemu:///system ]]
shift 2
id=$(cat trial-id)
case "$1" in
    create) [[ "$*" == 'create --paused domain.xml' ]]; echo "$id" > active ;;
    dumpxml)
        [[ $2 == "$id" ]]
        if [[ $scenario == nic ]]; then sed 's@<devices>@<devices><interface type="user"/>@' domain.xml
        else cat domain.xml; fi ;;
    resume)
        [[ $2 == "$id" && -e active ]]
        printf 'TOWER_PROOF_V1 %s %s pass complete 0\n' "$old" "$expected_sha" > proof.serial
        printf 'TOWER_PROOF_V1 %s %064d pass complete 0\n' "$id" 0 >> proof.serial
        case $scenario in
            pass) printf 'TOWER_PROOF_V1 %s %s pass complete 0\r\n' "$id" "$expected_sha" >> proof.serial ;;
            fail) printf 'TOWER_PROOF_V1 %s %s fail packages 37\n' "$id" "$expected_sha" >> proof.serial ;;
            timeout) printf 'TOWER_RUNNER_V1 %s %s pass complete 0 %s %s\n' "$id" "$expected_sha" "$runner_version" "$runner_digest" >> proof.serial ;;
            runner|mixed)
                printf 'TOWER_PROOF_V1 %s %s pass complete 0\n' "$id" "$expected_sha" >> proof.serial
                printf 'TOWER_RUNNER_V1 %s %s pass complete 0 %s %064d\n' "$id" "$expected_sha" "$runner_version" 0 >> proof.serial
                if [[ $scenario == runner ]]; then
                    printf 'TOWER_RUNNER_V1 %s %s pass complete 0 %s %s\n' "$id" "$expected_sha" "$runner_version" "$runner_digest" >> proof.serial
                fi ;;
            *) exit 78 ;;
        esac ;;
    list) [[ "$*" == 'list --all --uuid' ]]; echo "$old"; if [[ -f active ]]; then cat active; fi ;;
    domname) [[ $2 == "$id" ]]; echo "offline-proof-$id" ;;
    destroy) [[ $2 == "$id" && $2 != "$old" && $(cat active) == "$id" ]]; rm active; echo "$id" >> "$work/retired" ;;
    *) exit 79 ;;
esac
MOCK
chmod +x "$work/bin/"*
launch() (
    # Only KVM, network download and disk creation are substituted. Real cloud-localds,
    # isoinfo, xmllint, the receipt parser, retirement trap and CLI proof body run here.
    source "$here/tower-offline-boot.sh"
    PATH="$work/bin:$test_path"
    export scenario=$1 runner_version runner_digest
    if [[ $scenario == runner || $scenario == mixed ]]; then runner_lane; fi
    # The sourced proof driver reads these settings.
    # shellcheck disable=SC2034
    parent="$work/storage" kind=proof cpus=2 ram=4096 self="$here/tower-offline-boot.sh"
    preflight() { :; }
    prepare_overlay() { : > overlay.qcow2; }
    prove "$work/input.iso" "${2:-$expected_sha}" 2
)
for scenario in pass fail timeout nic digest runner mixed; do
    rc=0
    # Invoke in a fresh shell so condition tests in this driver cannot disable errexit
    # inside the proof under test.
    export -f launch
    export here test_path
    sha=$expected_sha
    if [[ $scenario == digest ]]; then sha=$(printf '%064d' 0); fi
    bash -c 'set -eu; launch "$@"' _ "$scenario" "$sha" > "$work/$scenario.log" 2>&1 || rc=$?
    dir=$(sed -n 's/^Directory //p' "$work/$scenario.log")
    [[ -d $dir ]] || { cat "$work/$scenario.log"; exit 1; }
    if [[ $scenario == pass || $scenario == fail || $scenario == timeout ]]; then
        jq -e --arg result "$scenario" --arg u "$(<"$dir/trial-id")" --arg h "$expected_sha"             '.result==$result and .uuid==$u and .iso_sha256==$h' "$dir/receipt.json" >/dev/null
    fi
    case $scenario in
        pass) [[ $rc == 0 ]]; jq -e '.phase=="complete" and .guest_exit==0' "$dir/receipt.json" >/dev/null
            sed -n 's/^    content: //p' "$dir/user-data" | base64 -d | cmp -- "$here/offline-proof-guest.sh" -
            grep -Fxq '  - [systemctl, mask, --now, serial-getty@ttyS0.service]' "$dir/user-data"
            grep -Fxq 'users: []' "$dir/user-data"; grep -Fxq 'ssh_pwauth: false' "$dir/user-data" ;;
        fail) [[ $rc == 1 ]]; jq -e '.phase=="packages" and .guest_exit==37' "$dir/receipt.json" >/dev/null ;;
        timeout) [[ $rc == 124 ]]; jq -e '.schema=="tower-offline-proof-v1" and (has("expected_runner_sha256")|not)' "$dir/receipt.json" >/dev/null ;;
        runner|mixed)
            grep -Eq 'exec bash /usr/local/libexec/tower-proof [^ ]+ [0-9a-f]{64} 2\.338\.2 [0-9a-f]{64}' "$dir/user-data"
            jq -e '.schema=="tower-offline-runner-v1" and .expected_runner_version=="2.338.2" and (.expected_runner_sha256|length)==64' "$dir/receipt.json" >/dev/null
            if [[ $scenario == runner ]]; then [[ $rc == 0 ]]; jq -e '.result=="pass" and .guest_exit==0' "$dir/receipt.json" >/dev/null
            else [[ $rc == 124 ]]; jq -e '.result=="timeout"' "$dir/receipt.json" >/dev/null; fi ;;
        nic) [[ $rc != 0 && ! -s $dir/proof.serial ]]; grep -q 'Unexpected guest device' "$work/nic.log" ;;
        digest) [[ $rc != 0 && ! -e $dir/seed.iso && ! -e $dir/overlay.qcow2 ]] ;;
    esac
    [[ ! -e $dir/active ]]
    echo "PASS host scenario=$scenario exit=$rc"
done
[[ $(sort -u "$work/retired" | wc -l) == 6 ]]
if grep -Fxq "$old" "$work/retired"; then exit 1; fi
echo 'PASS six exact fresh UUID retirements; unrelated fixture VM preserved'

interactive_seed=$(bash "$here/tower-offline-boot.sh" --preview-seed)
[[ $interactive_seed != *serial-getty* && $interactive_seed == *'name: trial'* ]]
echo 'PASS interactive trial seed keeps its login console'

mkdir -p "$work/media/fixture"
ref="docker.io/library/gradle@sha256:$(printf '%064d' 1)"
image_id=$(printf '%064d' 2)
export ref image_id
jq -n --arg r "$ref" --arg i "$image_id" '{image:$r,config_id:$i}' > "$work/media/artifacts.json"
cat > "$work/media/fixture/verify.sh" <<'MOCK'
#!/usr/bin/env bash
set -eu
[[ $# == 2 && $1 == --image && $2 == "$ref" ]]
echo 'PASS fixture-tree=f2013296c2b3673781281284b3f8f789872fc3d2 checkout=7256ba9b47733ca7297977b388374ced146189bf build=gradle-offline result=synthetic-ok'
echo "PASS image=$ref local-id=$image_id network=none"
if [[ $mode != leftovers ]]; then echo "Removed container $image_id"; fi
MOCK
guest_test() (
    source "$here/offline-proof-guest.sh"
    export HOME=/home/towerproof mode=$1
    only_lo() { return 0; }
    id() { case $1 in -un|-Gn) echo towerproof ;; -u) echo 1001 ;; *) return 99 ;; esac; }
    podman() {
        [[ $1 == --remote=false ]]; shift
        case $1 in
            info) echo 'true v2 systemd' ;;
            unshare) [[ "$*" == "unshare skopeo --override-os linux --override-arch amd64 copy --preserve-digests dir:$work/media/image containers-storage:$ref" ]] ;;
            image) [[ ${!#} == "$ref" ]]; if [[ $mode == wrongid ]]; then printf '%064d\n' 5; else echo "$image_id"; fi ;;
            ps) [[ $mode != enginefail ]] || return 42 ;;
            *) return 97 ;;
        esac
    }
    worker_build "$work/media"
)
export -f guest_test
for mode in ok wrongid leftovers enginefail; do
    rc=0
    bash -c 'set -eu; guest_test "$1"' _ "$mode" > "$work/worker-$mode.log" 2>&1 || rc=$?
    if [[ $mode == ok ]]; then [[ $rc == 0 ]]; else [[ $rc != 0 ]]; fi
    echo "PASS worker scenario=$mode exit=$rc"
done

mkdir -p "$work/pkgmedia/debs"
touch "$work/pkgmedia/debs/local.deb"
printf 'demo\t1.0\tamd64\n' > "$work/pkgmedia/packages.tsv"
pkg_test() (
    source "$here/offline-proof-guest.sh"
    mode=$1
    apt-get() {
        [[ " $* " == *' --no-download --no-remove --no-install-recommends '* &&
           " $* " == *" Dir::Etc::sourcelist=$work/tower-proof-apt."* &&
           " $* " == *" Dir::Cache::archives=$work/tower-proof-apt."* && ${!#} == "$work/pkgmedia/debs/local.deb" ]] || return 83
        if [[ " $* " == *' -s '* ]]; then
            if [[ $mode == downgrade ]]; then echo 'The following packages will be DOWNGRADED:'; fi
        else
            echo applied >> "$work/apt-$mode"
        fi
    }
    dpkg-query() {
        [[ $* == *'demo' ]] || return 84
        if [[ $mode == version ]]; then echo 'ii  2.0 amd64'; else echo 'ii  1.0 amd64'; fi
    }
    export TMPDIR="$work"
    install_packages "$work/pkgmedia" "$work/plan-$mode"
)
export -f pkg_test
for mode in matching downgrade version; do
    rc=0
    bash -c 'set -eu; pkg_test "$1"' _ "$mode" >/dev/null 2>&1 || rc=$?
    if [[ $mode == matching ]]; then [[ $rc == 0 && -s $work/apt-$mode ]]; else [[ $rc != 0 ]]; fi
    if [[ $mode == downgrade ]]; then [[ ! -e $work/apt-$mode ]]; fi
    echo "PASS guest package fixture=$mode exit=$rc"
done

proof_dir=$(sed -n 's/^Directory //p' "$work/pass.log")
cleanup_test() (
    source "$here/tower-offline-boot.sh"
    # shellcheck disable=SC2034
    kind=proof parent="$work/storage"
    uuid=$(< "$proof_dir/trial-id")
    placement "$uuid"
    storage_check() { [[ $dir == "$proof_dir" && $parent == "$work/storage" ]]; }
    # Simulate the root owner of this one scratch directory for the cleanup guard.
    stat() { [[ "$*" == "-c %u $proof_dir" ]] && echo 0; }
    v() { [[ "$*" == 'list --all --uuid' ]]; echo "$old"; if [[ $active == yes ]]; then echo "$uuid"; fi; }
    cleanup
)
export proof_dir
export -f cleanup_test
export active=yes
if bash -ec cleanup_test >/dev/null 2>&1; then exit 1; fi
[[ -f $proof_dir/receipt.json ]]
active=no
bash -ec cleanup_test >/dev/null
[[ ! -e $proof_dir ]]
echo 'PASS active UUID cleanup refused, retired proof files removed'
