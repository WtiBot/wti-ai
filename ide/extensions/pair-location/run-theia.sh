#!/usr/bin/env bash
# Run a dedicated, local-only Theia pairing workspace with a prebuilt WTI image.
set -euo pipefail
umask 077
: "${WTI_THEIA_IMAGE:?an existing local WTI Theia image}"
: "${WTI_PAIR_CHECKOUT:?path to the trusted Git checkout}"
: "${WTI_PAIR_SESSION_PARENT:?existing owner-only folder for local pairing sessions}"
port=${WTI_PAIR_PORT:-1772}
mode=${WTI_PAIR_MODE:-ro}
[[ $port =~ ^[1-9][0-9]{3,4}$ && $port -ge 1024 && $port -le 65535 ]]
[[ $mode == ro || $mode == rw ]]
[[ $(podman info --format '{{.Host.Security.Rootless}}') == true ]]
podman image exists "$WTI_THEIA_IMAGE"
extension=$(cd -- "$(dirname -- "$0")" && pwd -P)
checkout=$(realpath -e -- "$WTI_PAIR_CHECKOUT")
parent=$(realpath -e -- "$WTI_PAIR_SESSION_PARENT")
[[ $(stat -c '%a:%u' -- "$parent") == "700:$(id -u)" && -f $extension/dist/extension.js ]]
[[ $(git -C "$checkout" rev-parse --show-toplevel) == "$checkout" ]]
for mount in "$extension" "$checkout" "$parent"; do [[ $mount != *:* && $mount != *$'\n'* ]]; done
(( $(awk '/^MemAvailable:/ { print $2 }' /proc/meminfo) >= 10485760 )) ||
    { echo 'Not starting Theia: less than 10 GiB RAM available.' >&2; exit 1; }
session=$(mktemp -d "$parent/pair.XXXXXXXX")
state=$session/state
mkdir -m 700 "$state"
jdk_args=()
if [[ -n ${WTI_PAIR_JDK21:-} ]]; then
    jdk=$(realpath -e -- "$WTI_PAIR_JDK21")
    [[ $jdk != *:* && $jdk != *$'\n'* && -x $jdk/bin/java && -x $jdk/bin/javac ]]
    "$jdk/bin/java" -version 2>&1 | grep -E '^(openjdk|java) version "21([."]|$)' >/dev/null ||
        { echo 'WTI_PAIR_JDK21 must point to a JDK 21 installation.' >&2; exit 1; }
    jdk_args=(--volume "$jdk:/opt/jdk:ro" --env JAVA_HOME=/opt/jdk)
    printf '%s\n' '{"folders":[{"path":"/workspace/pair-project"}],"settings":{"java.jdt.ls.java.home":"/opt/jdk"}}' > "$session/Pair.theia-workspace"
else
    printf '%s\n' '{"folders":[{"path":"/workspace/pair-project"}]}' > "$session/Pair.theia-workspace"
fi
name=wti-theia-${session##*/}
podman run --rm --detach --name "$name" --label wti.pair=true --init \
 --cap-drop all --security-opt no-new-privileges --pids-limit 350 --memory 2g --network pasta \
 --publish "127.0.0.1:$port:1771" --workdir /work/apps/wti-ide --entrypoint /usr/local/bin/node \
 --env WTI_PAIR_DIR=/pair-exchange --env WTI_PAIR_ROOT=/workspace/pair-project --env WTI_PAIR_AUTOSTART=1 \
 "${jdk_args[@]}" \
 --volume "$extension:/work/apps/wti-ide/plugins/wti.pair-location:ro" --volume "$state:/pair-exchange:rw" \
 --volume "$session/Pair.theia-workspace:/workspace/Pair.theia-workspace:ro" \
 --volume "$checkout:/workspace/pair-project:$mode" \
 "$WTI_THEIA_IMAGE" lib/backend/main.js /workspace/Pair.theia-workspace --plugins=local-dir:plugins --hostname 0.0.0.0 --port 1771
printf 'Theia: http://127.0.0.1:%s/\nLocal exchange: %s\nStop: podman stop %s\n' "$port" "$state" "$name"
