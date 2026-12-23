#!/usr/bin/env bash
# Read hosted evidence or build public offline media. No installs, mounts, NICs or JIT operations.
set -euo pipefail
export LC_ALL=C
umask 077
fail() { printf 'Stopped: %s\n' "$*" >&2; exit 1; }
usage() { echo 'guest-stage.sh pins OWNER/REPO HOSTED_RUN_ID | media PINS.json NEW.iso | verify-image DIR REFERENCE CONFIG_ID'; }
pins() {
    local repo=$1 run=$2 head job evidence versions receipts version image id
    [[ $repo =~ ^[a-zA-Z0-9_.-]+/[a-zA-Z0-9_.-]+$ && $run =~ ^[1-9][0-9]*$ ]] || fail 'Invalid repository or run.'
    head=$(gh api --hostname github.com "repos/$repo/actions/runs/$run" |
        jq -er --arg repo "$repo" --arg id "$run" 'select(.repository.full_name==$repo and .repository.private==true and
        .head_repository.full_name==$repo and (.id|tostring)==$id and .event=="workflow_dispatch" and
        .run_attempt==1 and .conclusion=="success" and .path==".github/workflows/tower-ci-smoke.yml")|.head_sha')
    [[ $head =~ ^[a-f0-9]{40}$ ]] || fail 'Hosted run identity mismatch.'
    job=$(gh api --hostname github.com "repos/$repo/actions/runs/$run/attempts/1/jobs?per_page=2" |
        jq -er --arg sha "$head" 'select(.total_count==1 and (.jobs|length)==1)|.jobs[0]|
        select(.head_sha==$sha and .conclusion=="success" and (.labels|index("ubuntu-24.04")!=null))|.id')
    [[ $job =~ ^[1-9][0-9]*$ ]] || fail 'Expected one successful hosted job.'
    # Emit only validated fields. Never save or forward the private job log.
    evidence=$(GH_HOST=github.com gh run view --repo "$repo" --job "$job" --log |
        sed -nE "s/.*Current runner version: '([0-9]+\\.[0-9]+\\.[0-9]+)'.*/version \\1/p; s/.*PASS image=(docker\\.io\\/library\\/gradle(:[a-zA-Z0-9_.-]+)?@sha256:[a-f0-9]{64}) local-id=(sha256:)?([a-f0-9]{64}) network=none[[:space:]]*$/image \\1 \\4/p")
    versions=$(awk '$1=="version"{print $2}' <<<"$evidence"|sort -u)
    receipts=$(awk '$1=="image"{print $2,$3}' <<<"$evidence"|sort -u)
    [[ $versions =~ ^[0-9]+\.[0-9]+\.[0-9]+$ && -n $receipts && $receipts != *$'\n'* ]] || fail 'Missing or ambiguous hosted runner/image receipt. Recheck the exact selected job.'
    read -r image id <<<"$receipts"
    local file blob blobs=()
    for file in verify.sh build-fixture.sh; do
        blob=$(gh api --hostname github.com "repos/$repo/contents/tools/tower/ci/$file?ref=$head" | jq -er 'select(.type=="file")|.sha')
        [[ $blob =~ ^[a-f0-9]{40}$ ]] || fail 'Invalid hosted script blob ID.'
        blobs+=("$blob")
    done
    jq -n --arg verify "${blobs[0]}" --arg fixture "${blobs[1]}" --arg repo "$repo" --arg run "$run" --arg head "$head" --arg version "$versions" --arg image "$image" --arg id "$id" \
       '{repository:$repo,run:$run,head:$head,runner_version:$version,image:$image,config_id:$id,verify_blob:$verify,fixture_blob:$fixture}'
}
public_get() { curl --disable --proto '=https' --proto-redir '=https' --fail --silent --show-error --location --retry 2 "$1" -o "$2"; }
verify_image() {
    local dir=$1 image=$2 id=$3 index="$1/manifest.json" digest platform instance blob
    [[ $image =~ ^docker\.io/library/gradle(:[a-zA-Z0-9_.-]+)?@sha256:[a-f0-9]{64}$ && $id =~ ^[a-f0-9]{64}$ ]] || fail 'Invalid image pin.'
    digest=${image##*@sha256:}
    printf '%s  %s\n' "$digest" "$index" | sha256sum --strict -c -
    if jq -e 'has("manifests")' "$index" >/dev/null; then
        platform=$(jq -er '[.manifests[]|select(.platform.os=="linux" and .platform.architecture=="amd64")|.digest]|select(length==1)|.[0]' "$index")
        [[ $platform =~ ^sha256:[a-f0-9]{64}$ ]] || fail 'Invalid amd64 manifest digest.'
        instance="$dir/${platform#sha256:}.manifest.json"
        printf '%s  %s\n' "${platform#sha256:}" "$instance" | sha256sum --strict -c -
    else
        instance=$index
    fi
    jq -e --arg id "sha256:$id" '.schemaVersion==2 and .config.digest==$id and (.layers|type=="array" and length>0)' "$instance" >/dev/null || fail 'Unexpected hosted config ID or manifest.'
    jq -er '.config.digest,.layers[].digest' "$instance" | while read -r blob; do
        [[ $blob =~ ^sha256:[a-f0-9]{64}$ ]] || fail 'Invalid blob digest.'
        printf '%s  %s\n' "${blob#sha256:}" "$dir/${blob#sha256:}" | sha256sum --strict -c - >/dev/null
    done
    jq -e '.os=="linux" and .architecture=="amd64"' "$dir/$id" >/dev/null || fail 'Image config is not linux/amd64.'
    echo 'PASS hosted index, amd64 manifest, config ID and every layer'
}
media() (
    local pins dest=$2
    pins=$(realpath -e -- "$1")
    local tool version image id prefix digest release asset sum plat
    (( EUID != 0 )) || fail 'Stage as an ordinary user on a trusted Ubuntu machine.'
    for tool in git jq curl skopeo apt-get dpkg-deb xorriso sha256sum; do command -v "$tool" >/dev/null || fail "Missing $tool"; done
    [[ -r /usr/share/keyrings/ubuntu-archive-keyring.gpg && ! -e $dest && ! -L $dest ]] || fail 'Require the authenticated Ubuntu archive keyring and a new ISO path.'
    dest=$(realpath -m -- "$dest")
    version=$(jq -er '.runner_version' "$pins"); image=$(jq -er '.image' "$pins"); id=$(jq -er '.config_id' "$pins")
    [[ $version =~ ^[0-9]+\.[0-9]+\.[0-9]+$ && $id =~ ^[a-f0-9]{64}$ &&
       $image =~ ^docker\.io/library/gradle(:[a-zA-Z0-9_.-]+)?@sha256:[a-f0-9]{64}$ ]] || fail 'Invalid public artifact pins.'
    stage=$(mktemp -d -- "$(dirname -- "$dest")/.guest-stage.XXXXXXXX")
    trap 'rm -rf -- "$stage"' EXIT
    mkdir -p "$stage"/{home,media/image,apt/lists/partial,apt/archives/partial,apt/etc}
    export HOME="$stage/home"
    cd "$stage"
    # The private CLI credential is never passed to downloads or archive tooling.
    unset GH_TOKEN GITHUB_TOKEN GH_ENTERPRISE_TOKEN GITHUB_ENTERPRISE_TOKEN REGISTRY_AUTH_FILE DOCKER_CONFIG
    printf '{"auths":{}}\n' > empty-auth
    local file field blob public_ref=01032258dd9f9e4ba55f905fa32ef35516a602a9
    mkdir media/fixture
    for file in verify.sh build-fixture.sh; do
        field=verify_blob; [[ $file == verify.sh ]] || field=fixture_blob
        blob=$(jq -er --arg key "$field" '.[$key]' "$pins")
        [[ $blob =~ ^[a-f0-9]{40}$ ]] || fail 'Missing hosted script blob.'
        public_get "https://raw.githubusercontent.com/WtiBot/wti-ai/$public_ref/tools/tower/ci/$file" "media/fixture/$file"
        [[ $(git hash-object "media/fixture/$file") == "$blob" ]] || fail "Public fixture differs from hosted $file; review before staging."
    done
    asset=actions-runner-linux-x64-$version.tar.gz
    public_get "https://api.github.com/repos/actions/runner/releases/tags/v$version" release.json
    sum=$(jq -er --arg a "$asset" --arg t "v$version" 'select(.tag_name==$t and .draft==false and .prerelease==false)|
        [.assets[]|select(.name==$a)|.digest]|select(length==1)|.[0]|strings|select(test("^sha256:[0-9a-f]{64}$"))|ltrimstr("sha256:")' release.json)
    public_get "https://github.com/actions/runner/releases/download/v$version/$asset" "media/$asset"
    printf '%s  %s\n' "$sum" "media/$asset" | sha256sum -c -
    digest=${image##*@sha256:}
    prefix=docker.io/library/gradle
    skopeo inspect --authfile "$stage/empty-auth" --raw "docker://$image" > media/index.json
    printf '%s  media/index.json\n' "$digest" | sha256sum -c -
    if jq -e 'has("manifests")' media/index.json >/dev/null; then
        plat=$(jq -er '[.manifests[]|select(.platform.os=="linux" and .platform.architecture=="amd64")|.digest]|select(length==1)|.[0]' media/index.json)
    else
        plat=sha256:$digest
    fi
    [[ $plat =~ ^sha256:[a-f0-9]{64}$ ]] || fail 'Ambiguous amd64 image.'
    skopeo copy --src-authfile "$stage/empty-auth" --preserve-digests "docker://$prefix@$plat" "dir:$stage/media/image"
    if [[ $plat != "sha256:$digest" ]]; then
        mv media/image/manifest.json "media/image/${plat#sha256:}.manifest.json"
        cp media/index.json media/image/manifest.json
    fi
    verify_image media/image "$image" "$id"
    skopeo --override-os linux --override-arch amd64 inspect --config dir:media/image |
        jq -e '.architecture=="amd64" and .os=="linux"' >/dev/null
    # Resolve an independent Noble/amd64 guest closure against signed official indexes.
    # Empty package database includes dependencies even if installed on the staging host.
    : > apt/status
    cat > apt/etc/sources.list <<'SOURCES'
deb [arch=amd64 signed-by=/usr/share/keyrings/ubuntu-archive-keyring.gpg] https://archive.ubuntu.com/ubuntu noble main universe
deb [arch=amd64 signed-by=/usr/share/keyrings/ubuntu-archive-keyring.gpg] https://archive.ubuntu.com/ubuntu noble-updates main universe
deb [arch=amd64 signed-by=/usr/share/keyrings/ubuntu-archive-keyring.gpg] https://security.ubuntu.com/ubuntu noble-security main universe
SOURCES
    # Paths are embedded in APT's config language. Reject unusual staging paths.
    [[ $stage =~ ^/[a-zA-Z0-9_./-]+$ ]] || fail 'Use a simple absolute staging path.'
    cat > apt.conf <<CONF
Dir::Etc "$stage/apt/etc";
Dir::State "$stage/apt";
Dir::State::status "$stage/apt/status";
Dir::Cache "$stage/apt";
Dir::Log "$stage/apt";
APT::Architecture "amd64";
APT::Architectures { "amd64"; };
Acquire::Languages "none";
APT::Get::AllowUnauthenticated "false";
Acquire::AllowInsecureRepositories "false";
CONF
    export APT_CONFIG="$stage/apt.conf"
    apt-get -o APT::Update::Error-Mode=any update
    apt-get --yes --download-only --no-install-recommends install ca-certificates curl git jq podman skopeo uidmap slirp4netns fuse-overlayfs dbus-user-session libicu74 libssl3t64 zlib1g libkrb5-3 liblttng-ust1t64
    mkdir media/debs
    mv apt/archives/*.deb media/debs/
    for f in media/debs/*.deb; do dpkg-deb -W --showformat='${Package}\t${Version}\t${Architecture}\n' "$f"; done | sort > media/packages.tsv
    jq -n --arg image "$image" --arg config "$id" --arg platform "$plat" --arg runner "$asset" \
       '{image:$image,config_id:$config,platform_digest:$platform,runner:$runner}' > media/artifacts.json
    (cd media && find . -type f ! -name SHA256SUMS -print0 | sort -z | xargs -0 sha256sum > SHA256SUMS && sha256sum --quiet -c SHA256SUMS)
    xorriso -as mkisofs -quiet -iso-level 3 -R -J -V TOWER_STAGE -o "$stage/guest.iso" media
    ln -- "$stage/guest.iso" "$dest"
    sha256sum "$dest"
)
case ${1:-} in
    verify-image) [[ $# == 4 ]] || exit 2; verify_image "$2" "$3" "$4";;
    pins) [[ $# == 3 ]] || exit 2; pins "$2" "$3";;
    media) [[ $# == 3 ]] || exit 2; exec env -i PATH="$PATH" HOME=/nonexistent bash "$0" --public-media "$2" "$3";;
    --public-media) [[ $# == 3 ]] || exit 2; media "$2" "$3";;
    --help|-h) usage;;
    *) usage >&2; exit 2;;
esac
