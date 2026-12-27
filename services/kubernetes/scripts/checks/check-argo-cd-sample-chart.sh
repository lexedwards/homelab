#!/usr/bin/env bash
set -euo pipefail

sample=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../../examples/argo-cd-sample" && pwd)
render=("${HELM:-helm}" template argo-cd-sample "$sample/chart" --namespace argo-cd-sample)
repository=docker.io/rancher/mirrored-pause

check_image() {
  local file=$1 expected=$2
  "${render[@]}" --set-file "imageDigest=$file" |
    grep -Fx "          image: \"$repository@$expected\""
}

check_image "$sample/release.digest" "$(cat "$sample/release.digest")"
alternate=sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef
check_image <(printf '%s\n' "$alternate") "$alternate"
"${render[@]}" --set-string imageRepository=ghcr.io/example/image --set-file "imageDigest=$sample/release.digest" |
  grep -Fx "          image: \"ghcr.io/example/image@$(cat "$sample/release.digest")\""

reject() {
  local output
  if output=$("${render[@]}" "$@" 2>&1); then
    printf 'Helm accepted an invalid or missing imageDigest\n' >&2
    return 1
  fi
  grep -E 'imageDigest (is required|must contain one lowercase sha256 digest)' <<<"$output"
}

reject
reject_file() {
  reject --set-file "imageDigest=$1"
}
reject_file /dev/null
reject_file <(printf '%s\n' latest)
reject_file <(printf '%s\n%s\n' "$alternate" "$alternate")
