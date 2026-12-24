#!/usr/bin/env bash
# Usage: packaging/docker/smoke.sh <local image or registry digest> <architecture>
set -euo pipefail

image="${1:?missing image}"
arch="${2:?missing architecture}"
platform=$(docker image inspect --format '{{.Os}}/{{.Architecture}}' "$image")
echo "$platform image size $(docker image inspect --format '{{.Size}}' "$image") bytes"
[[ "$platform" == "linux/$arch" ]]

# Keep the CLI invocation used by existing images and allow only the report
# directory to be writable. Empty input exercises serialization offline.
flags=(--rm --network none --read-only --user 65532:65532 --cap-drop ALL)
docker run "${flags[@]}" "$image" deadfinder version
docker run "${flags[@]}" --tmpfs /out:size=1m,mode=1777 "$image" sh -ec '
  test -s /etc/ssl/certs/ca-certificates.crt
  deadfinder pipe -s -o /out/report.json </dev/null
  test "$(cat /out/report.json)" = "{}"
'
