#!/usr/bin/env bash
# Build verified offline guest package media. No install, root, mount or daemon.
set -euo pipefail
umask 077
export LC_ALL=C
fail() { printf 'Stopped: %s\n' "$*" >&2; exit 2; }
[[ $EUID != 0 ]] || fail 'Run as an ordinary staging user.'
[[ $# == 3 ]] || fail 'Usage: proxy-media.sh build UBUNTU_KEYRING NEW_TAR | verify TAR REVIEWED_SHA256'
required=(squid squid-common ca-certificates curl nftables iproute2)
fingerprint=F6ECB3762474EDA9D21B7022871920D1991BC93C
case $1 in
build)
    ring=$(realpath -e -- "$2")
    out=$(realpath -m -- "$3")
    [[ -f $ring && ! -e $out && ! -L $3 && $ring =~ ^/[a-zA-Z0-9_./-]+$ ]] || fail 'Invalid keyring or output already exists.'
    st=$(mktemp -d -- "$(dirname -- "$out")/.proxy-media.XXXXXXXX")
    trap 'rm -rf -- "$st"' EXIT
    [[ $st =~ ^/[a-zA-Z0-9_./-]+$ ]] || fail 'Use a simple staging directory.'
    cd "$st"
    mkdir -p apt/{etc/apt.conf.d,etc/preferences.d,etc/sources.list.d,lists/partial,archives/partial,log} payload/debs
    mkdir -m 700 gnupg
    gpg --batch --homedir "$st/gnupg" --no-default-keyring --keyring "$ring" --export "$fingerprint" > trusted.gpg
    actual_fp=$(gpg --batch --homedir "$st/gnupg" --show-keys --with-colons trusted.gpg | awk -F: '$1=="pub"{p=1} p && $1=="fpr"{print $10;p=0}')
    [[ $actual_fp == "$fingerprint" ]] || fail 'Ubuntu archive signing key missing or ambiguous.'
    : > apt/status
    for suite in noble noble-updates noble-security; do
        mirror=https://archive.ubuntu.com/ubuntu
        [[ $suite != noble-security ]] || mirror=https://security.ubuntu.com/ubuntu
        printf 'deb [arch=amd64 signed-by=%s] %s %s main universe\n' "$st/trusted.gpg" "$mirror" "$suite"
    done > apt/etc/sources.list
    cat > apt.conf <<CONF
Dir::Etc "$st/apt/etc";
Dir::State "$st/apt";
Dir::State::status "$st/apt/status";
Dir::Cache "$st/apt";
Dir::Log "$st/apt/log";
APT::Architecture "amd64";
APT::Architectures { "amd64"; };
Acquire::Languages "none";
Acquire::Check-Valid-Until "true";
APT::Get::AllowUnauthenticated "false";
Acquire::AllowInsecureRepositories "false";
APT::Update::Error-Mode "any";
CONF
    relay=()
    if [[ -n ${PROXY_MEDIA_HTTPS_RELAY:-} ]]; then
        [[ $PROXY_MEDIA_HTTPS_RELAY =~ ^https?://[a-zA-Z0-9.-]+(:[0-9]{1,5})?/?$ ]] || fail 'Require a credential-free build relay URL.'
        relay=("https_proxy=$PROXY_MEDIA_HTTPS_RELAY")
    fi
    apt=(env -i "${relay[@]}" HOME=/nonexistent PATH=/usr/sbin:/usr/bin:/bin LC_ALL=C APT_CONFIG="$st/apt.conf" /usr/bin/apt-get)
    "${apt[@]}" update
    "${apt[@]}" --download-only --yes --no-install-recommends install "${required[@]}"
    mv -- apt/archives/*.deb payload/debs/
    cd payload
    for deb in debs/*.deb; do
        dpkg-deb -W --showformat='${Package}\t${Version}\t${Architecture}\n' "$deb"
    done | sort > packages.tsv
    for pkg in "${required[@]}"; do grep -q "^$pkg"$'\t' packages.tsv || fail "Missing $pkg"; done
    sha256sum -- debs/*.deb packages.tsv > SHA256SUMS
    tar --sort=name --mtime=@0 --owner=0 --group=0 --numeric-owner -cf "$st/proxy.tar" SHA256SUMS packages.tsv debs
    ln -- "$st/proxy.tar" "$out"
    sha256sum -- "$out"
    ;;
verify)
    media=$(realpath -e -- "$2")
    [[ -f $media && $3 =~ ^[0-9a-f]{64}$ ]] || fail 'Require regular media and a reviewed SHA-256.'
    st=$(mktemp -d)
    trap 'rm -rf -- "$st"' EXIT
    cd "$st"
    cp -- "$media" media.tar
    actual=$(sha256sum media.tar)
    [[ ${actual%% *} == "$3" ]] || fail 'Media SHA-256 mismatch.'
    # The reviewed outer hash binds the tar. Accept only this exact regular-file
    # layout before extracting anything, including rejecting symlinks and aliases.
    tar --quoting-style=escape -tf media.tar > members
    tar --numeric-owner --quoting-style=escape -tvf media.tar > types
    awk '$0 !~ /^[-d]/ {exit 1}' types || fail 'Unexpected archive member type.'
    awk 'seen[$0]++ || ($0!="SHA256SUMS" && $0!="packages.tsv" && $0!="debs/" && $0 !~ /^debs\/[a-z0-9][a-zA-Z0-9.+:%~_-]*\.deb$/) {exit 1}' members || fail 'Unexpected or duplicate member.'
    mkdir contents
    tar -xf media.tar -C contents --no-same-owner --no-same-permissions
    cd contents
    shopt -s nullglob
    debs=(debs/*.deb)
    (( ${#debs[@]} > 0 )) || fail 'No packages.'
    sha256sum -- "${debs[@]}" packages.tsv > ../sums
    cmp ../sums SHA256SUMS || fail 'Package inventory checksum mismatch.'
    for deb in "${debs[@]}"; do dpkg-deb -W --showformat='${Package}\t${Version}\t${Architecture}\n' "$deb"; done | sort > ../observed
    cmp ../observed packages.tsv || fail 'Package metadata mismatch.'
    awk -F '\t' 'NF!=3 || seen[$1]++ || ($3!="amd64" && $3!="all") {exit 1}' packages.tsv || fail 'Unexpected architecture or duplicate package.'
    for pkg in "${required[@]}"; do grep -q "^$pkg"$'\t' packages.tsv || fail "Missing $pkg"; done
    printf 'PASS media_sha256=%s packages=%s squid=%s\n' "$3" "${#debs[@]}" "$(awk -F '\t' '$1=="squid" {print $2}' packages.tsv)"
    ;;
*) fail 'Use build or verify.' ;;
esac
