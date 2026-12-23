#!/usr/bin/env bash
# Check a single key-only login using a separately obtained ED25519 host pin.
set -euo pipefail
export LC_ALL=C
umask 077

die() { printf 'check-ssh: %s\n' "$1" >&2; exit 1; }
usage() { printf 'Usage: %s HOST PORT LOGIN IDENTITY_FILE SHA256_HOST_FINGERPRINT\n' "$0"; }
if [[ $# == 1 && $1 == --help ]]; then usage; exit 0; fi
if [[ $# != 5 ]]; then usage >&2; exit 2; fi
host=$1 port=$2 login=$3 pin=$5
# One unbracketed DNS name/address, never keyscan's address list or CIDR syntax.
[[ $host =~ ^[[:alnum:]][[:alnum:].-]*$ || $host =~ ^[[:xdigit:]:.]+$ && $host == *:* ]] ||
    die 'Expected a DNS name or an unbracketed IP address.'
[[ $port =~ ^[1-9][0-9]{0,4}$ ]] && (( port <= 65535 )) || die 'Invalid TCP port.'
[[ $login =~ ^[a-zA-Z_][a-zA-Z0-9_.-]*[$]?$ ]] || die 'Invalid login name.'
[[ $pin =~ ^SHA256:[a-zA-Z0-9+/]{43}$ ]] || die 'Expected a full OpenSSH SHA256 fingerprint.'
identity=$(realpath -e -- "$4") || die 'Identity file unavailable.'
[[ -f $identity && -r $identity && $identity != *%* && $identity != *'$'* &&
   ! $identity =~ [[:cntrl:]] ]] || die 'Expected a readable identity file with a literal path.'

tmp=$(mktemp -d /tmp/check-ssh.XXXXXXXX)
trap 'rm -rf -- "$tmp"' EXIT
trap 'exit 1' HUP INT TERM
ssh-keyscan -T 5 -p "$port" -t ed25519 "$host" > "$tmp/scan" 2>/dev/null ||
    die 'No ED25519 host key received.'
endpoint=$host
if [[ $port != 22 ]]; then endpoint="[$host]:$port"; fi
# Validate the entire scan before invoking either keygen or ssh.
awk -v endpoint="$endpoint" '
    /^[[:space:]]*($|#)/ {next}
    NF != 3 || tolower($1) != tolower(endpoint) || $2 != "ssh-ed25519" ||
        $3 !~ /^[A-Za-z0-9+\/]+=?=?$/ {bad=1; next}
    {print; count++}
    END {if (bad || count != 1) exit 1}
' "$tmp/scan" > "$tmp/known_hosts" || die 'Expected exactly one applicable ED25519 host key.'
result=$(ssh-keygen -E sha256 -lf "$tmp/known_hosts") || die 'Invalid host key.'
read -r _ actual _ <<< "$result"
[[ $actual == "$pin" ]] || die 'Host key does not match the independent pin.'

ssh -F /dev/null -T -n -a -x -p "$port" -l "$login" -i "$identity" \
    -o BatchMode=yes -o NumberOfPasswordPrompts=0 -o PreferredAuthentications=publickey \
    -o PasswordAuthentication=no -o KbdInteractiveAuthentication=no -o GSSAPIAuthentication=no \
    -o IdentitiesOnly=yes -o IdentityFile=none -o IdentityAgent=none -o CertificateFile=none \
    -o 'PubkeyAcceptedAlgorithms=-*-cert-v01@openssh.com' \
    -o HostKeyAlgorithms=ssh-ed25519 -o StrictHostKeyChecking=yes \
    -o "UserKnownHostsFile=$tmp/known_hosts" -o GlobalKnownHostsFile=/dev/null \
    -o VerifyHostKeyDNS=no -o UpdateHostKeys=no -o ClearAllForwardings=yes \
    -o ControlPath=none -o ConnectTimeout=8 -- "$host" 'id -un' > "$tmp/reply" ||
    die 'Restricted login check failed.'
cmp -s "$tmp/reply" <(printf '%s\n' "$login") || die 'Unexpected remote identity or response.'
printf '%s\n' 'PASS: pinned host and requested login verified.'
