#!/usr/bin/env bash
# Run unprivileged. All database paths are temporary; fake dpkg stops at unpack.
set -euo pipefail
umask 077
[[ $EUID != 0 ]] || { echo 'Run this regression as an ordinary user.' >&2; exit 2; }
here=$(cd -- "$(dirname -- "$0")" && pwd -P)
apt_bin=$(command -v apt-get)
cache_bin=$(command -v apt-cache)
apt_methods=$(realpath -e "$(dirname "$apt_bin")/../lib/apt/methods")
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
export TMPDIR="$work" APT_CONFIG="$work/apt.conf" LC_ALL=C
export unpack="$work/unpack"
mkdir -p "$work"/{etc/empty,lists/partial,oldcache/archives/partial,log,media/debs,repo}
touch "$work"/{status,etc/main,etc/sources.list}
cat > "$work/dpkg" <<'MOCK'
#!/usr/bin/env bash
set -eu
for arg do
    case $arg in
        --unpack)
            for file do
                if [[ $file == *.deb ]]; then printf '%s\n' "$file" >> "$unpack"; fi
            done
            exit 42 ;;
        --print-architecture) echo amd64; exit ;;
        --print-foreign-architectures|--assert-*) exit 0 ;;
    esac
done
echo "Unexpected fake dpkg invocation: $*" >&2
exit 91
MOCK
chmod +x "$work/dpkg"
cat > "$APT_CONFIG" <<CONF
Dir::Etc::parts "$work/etc/empty";
Dir::Etc::main "$work/etc/main";
Dir::Etc::sourcelist "$work/etc/sources.list";
Dir::Etc::sourceparts "$work/etc/empty";
Dir::State "$work/state";
Dir::State::status "$work/status";
Dir::State::lists "$work/lists";
Dir::Cache "$work/oldcache";
Dir::Cache::archives "$work/oldcache/archives";
Dir::Cache::pkgcache "$work/oldcache/pkgcache.bin";
Dir::Cache::srcpkgcache "$work/oldcache/srcpkgcache.bin";
Dir::Log "$work/log";
Dir::Bin::dpkg "$work/dpkg";
Dir::Bin::methods "$apt_methods";
APT::Architecture "amd64";
Debug::NoLocking "true";
APT::Get::List-Cleanup "false";
Acquire::Languages "none";
CONF
make_deb() {
    local name=$1 dest=$2 depends=${3:-} version=1.0
    if [[ $name == tower-fixture-a ]]; then version=1:1.0; fi
    mkdir -p "$work/build-$name/DEBIAN"
    chmod 0755 "$work/build-$name/DEBIAN"
    cat > "$work/build-$name/DEBIAN/control" <<CONTROL
Package: $name
Version: $version
Architecture: all
Maintainer: Fixture <fixture@example.invalid>
Description: offline APT fixture
CONTROL
    if [[ -n $depends ]]; then echo "Depends: $depends" >> "$work/build-$name/DEBIAN/control"; fi
    dpkg-deb --root-owner-group --build "$work/build-$name" "$dest/${name}_${version//:/%3a}_all.deb" >/dev/null
}
make_deb tower-fixture-a "$work/media/debs"
make_deb tower-fixture-b "$work/media/debs" tower-fixture-a
printf 'tower-fixture-a\t1:1.0\tall\ntower-fixture-b\t1.0\tall\n' > "$work/media/packages.tsv"
# Make a real inherited index containing a candidate absent from the stage ISO.
make_deb tower-fixture-only-in-index "$work/repo"
(cd "$work/repo" && dpkg-scanpackages . > Packages 2>/dev/null)
printf 'deb [trusted=yes] file:%s ./\n' "$work/repo" > "$work/etc/sources.list"
"$apt_bin" update > "$work/index.log" 2>&1 || { cat "$work/index.log"; exit 1; }
"$cache_bin" policy tower-fixture-only-in-index | grep -F 'Candidate: 1.0' >/dev/null
echo 'PASS inherited fixture candidate exists before isolation'

run_guest() (
    source "$here/offline-proof-guest.sh"
    apt-get() {
        if [[ ${empty_archive:-no} == yes ]]; then
            "$apt_bin" "$@" -o "Dir::Cache::archives=$work/oldcache/archives"
        else
            "$apt_bin" "$@"
        fi
    }
    install_packages "$1" "$work/plan"
)
rc=0
"$apt_bin" -o Dir::Etc::sourcelist=/dev/null -o Dir::Etc::sourceparts=-     --no-download --no-remove --no-install-recommends -y install "$work"/media/debs/*.deb > "$work/before" 2>&1 || rc=$?
[[ $rc == 100 && ! -e $unpack ]] && grep -F 'Pathname to install is not absolute' "$work/before" >/dev/null || { cat "$work/before"; exit 1; }
echo 'PASS original Noble failure before fake dpkg'

# Use an independent shell so Bash errexit inside install_packages is effective.
export -f run_guest
export here work apt_bin
rc=0
empty_archive=yes bash -ec 'run_guest "$work/media"' > "$work/empty-cache" 2>&1 || rc=$?
[[ $rc == 100 && ! -e $unpack ]] && grep -F 'Pathname to install is not absolute' "$work/empty-cache" >/dev/null || { cat "$work/empty-cache"; exit 1; }
echo 'PASS isolated lists alone reproduce the failure with an empty archive cache'
rc=0
bash -ec 'run_guest "$work/media"' > "$work/after" 2>&1 || rc=$?
[[ $rc == 100 && -f $unpack ]] || { cat "$work/after"; exit 1; }
grep -F '42' "$work/after" >/dev/null || { cat "$work/after"; exit 1; }
if grep -E 'Pathname to install is not absolute|Unable to read' "$work/after"; then exit 1; fi
mapfile -t files < "$unpack"
[[ ${#files[@]} == 2 ]]
for name in tower-fixture-a_1%3a1.0_all.deb tower-fixture-b_1.0_all.deb; do
    found=0
    for f in "${files[@]}"; do
        if [[ $f == "$work"/tower-proof-apt.????????/cache/archives/"$name" ]]; then
            cmp -- "$f" "$work/media/debs/${f##*/}"
            found=1
        fi
    done
    [[ $found == 1 ]]
done
echo 'PASS real APT handed fake dpkg both verified private-cache absolute paths'

mkdir -p "$work/missing/debs"
make_deb tower-fixture-depends "$work/missing/debs" tower-fixture-only-in-index
printf 'tower-fixture-depends\t1.0\tall\n' > "$work/missing/packages.tsv"
rm -- "$unpack"
rc=0
bash -ec 'run_guest "$work/missing"' > "$work/rejected" 2>&1 || rc=$?
cat "$work/plan" >> "$work/rejected"
[[ $rc == 100 && ! -e $unpack ]] && grep -F 'tower-fixture-only-in-index' "$work/rejected" >/dev/null || { cat "$work/rejected"; exit 1; }
grep -Eq 'not installable|unable to locate|cannot be installed|no installation candidate' "$work/rejected" || { cat "$work/rejected"; exit 1; }
echo 'PASS inherited candidate unavailable to isolated guest plan'
"$apt_bin" --version | sed -n '1p'
