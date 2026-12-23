#!/usr/bin/env bash
# Offline CLI regression. All logs, refs, image bytes and addresses are synthetic.
set -euo pipefail
d=$(cd -- "$(dirname -- "$0")" && pwd)
st=$(mktemp -d); trap 'rm -rf -- "$st"' EXIT
cd "$st"
export PATH="$st:$PATH"
mkdir image
printf '{"os":"linux","architecture":"amd64"}' > config
printf 'fixture layer' > layer
digest() { sha256sum "$1" | cut -d' ' -f1; }
id=$(digest config); l=$(digest layer)
cp config "image/$id"; cp layer "image/$l"
jq -nc --arg id "$id" --arg l "$l" '{schemaVersion:2,config:{digest:("sha256:"+$id)},layers:[{digest:("sha256:"+$l)}]}' > instance
m=$(digest instance); cp instance "image/$m.manifest.json"
jq -nc --arg m "$m" '{schemaVersion:2,manifests:[{digest:("sha256:"+$m),platform:{os:"linux",architecture:"amd64"}}]}' > image/manifest.json
img="docker.io/library/gradle@sha256:$(digest image/manifest.json)"
export ID="$id" IMG="$img" MOCK="$st"
cat > gh <<'MOCK'
#!/usr/bin/env bash
set -eu
sha=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
case "$*" in
    'api --hostname github.com repos/example/trial/actions/runs/123')
      jq -n --arg h "$sha" '{repository:{private:true,full_name:"example/trial"},head_repository:{full_name:"example/trial"},id:123,run_attempt:1,event:"workflow_dispatch",path:".github/workflows/tower-ci-smoke.yml",head_sha:$h,conclusion:"success"}';;
    'api --hostname github.com repos/example/trial/actions/runs/123/attempts/1/jobs?per_page=2')
      jq -n --arg h "$sha" '{total_count:1,jobs:[{id:99,conclusion:"success",head_sha:$h,labels:["ubuntu-24.04"]}]}';;
    'api --hostname github.com repos/example/trial/contents/tools/tower/ci/'*) echo '{"type":"file","sha":"cccccccccccccccccccccccccccccccccccccccc"}';;
    'run view --repo example/trial --job 99 --log')
      echo "setup Current runner version: '2.300.1'"
      echo 'private-log-marker'
      echo "PASS image=$IMG local-id=$ID network=none"
      if [[ -f $MOCK/ambiguous ]]; then echo "setup Current runner version: '2.300.2'"; fi;;
    *) exit 98;;
esac
MOCK
chmod +x gh
"$d/guest-stage.sh" pins example/trial 123 > pins.json
jq -e --arg id "$id" --arg img "$img" '.runner_version=="2.300.1" and .config_id==$id and .image==$img and length==8' pins.json >/dev/null
! grep -Fq private-log-marker pins.json
echo 'PASS hosted pins extracted without private log body'
touch ambiguous
if "$d/guest-stage.sh" pins example/trial 123 >/dev/null 2>&1; then exit 1; fi
echo 'PASS ambiguous runner version refused'
"$d/guest-stage.sh" verify-image image "$img" "$id"
if "$d/guest-stage.sh" verify-image image "$img" "$l" >/dev/null 2>&1; then exit 1; fi
echo 'PASS wrong hosted config ID refused'
printf X >> "image/$l"
if "$d/guest-stage.sh" verify-image image "$img" "$id" >/dev/null 2>&1; then exit 1; fi
echo 'PASS damaged layer refused'
"$d/proxy-link.sh" link aabbccdd 10.44.55.1 10.44.55.2 3128
grep -Fq 'ct state established ct direction reply' link/link.nft
grep -Fq 'http_access deny !github' link/squid.conf
! grep -Eq '<forward|<ip[ >]|<dhcp|default' link/network.xml
for f in link/*-address.sh; do bash -n "$f"; done
if "$d/proxy-link.sh" link aabbccdd 10.44.55.1 10.44.55.2 3128 >/dev/null 2>&1; then exit 1; fi
if "$d/proxy-link.sh" bad aabbccdd 10.44.55.1 10.44.55.1 3128 >/dev/null 2>&1; then exit 1; fi
echo 'PASS isolated link, fixed peer tuples, existing destination and duplicate address refusals'
