#!/usr/bin/env bash
set -euo pipefail

module_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
mkdir -p "$module_dir/../.tmp"
context=$(mktemp -d "$module_dir/../.tmp/ansible-tests.XXXXXXXX")
image_tag=
cleanup() {
    if [[ -n "$image_tag" ]]; then
        docker_at image rm "$image_tag" >/dev/null 2>&1 || true
    fi
    rm -rf -- "$context"
}
trap cleanup EXIT

# Copy the example rather than any working inventory or local secrets.
cp -R "$module_dir"/{ansible.cfg,playbook.yml,requirements.txt,filter_plugins,library,roles,tests} "$context/"
mkdir -p "$context/inventories/example"
cp "$module_dir/inventories/example/inventory.yaml" "$context/inventories/example/"

images=("${@}")
if [ "${#images[@]}" -eq 0 ]; then
    images=(python:3.12-bookworm ubuntu:24.04)
fi

if [[ -n "${DOCKER_CONTEXT:-}" ]]; then
    endpoint=$(docker context inspect "$DOCKER_CONTEXT" --format '{{.Endpoints.docker.Host}}')
elif [[ -n "${DOCKER_HOST:-}" ]]; then
    endpoint=$DOCKER_HOST
else
    endpoint=$(docker context inspect --format '{{.Endpoints.docker.Host}}')
fi
case "$endpoint" in
    unix:///*|npipe:////./pipe/*) ;;
    *)
        echo 'Ansible setup tests require a local Docker socket or Windows named pipe.' >&2
        exit 1
        ;;
esac
docker_at() { env -u DOCKER_CONTEXT -u DOCKER_HOST docker --host "$endpoint" "$@"; }

for base_image in "${images[@]}"; do
    image_selector=${base_image##*/}
    if [[ "$base_image" == *@* || ! "$image_selector" =~ ^[^:]+:(latest|v?[0-9]+([.][0-9]+)*([-+][A-Za-z0-9.-]+)?)$ ]]; then
        echo "Expected a versioned test image or an explicit latest tag: $base_image" >&2
        exit 1
    fi
    # Keep our build addressable while another run can build the same base tag.
    image_tag="ansible-setup-test:${base_image//[\/:]/-}-${context##*.}"
    iidfile="$context/image.iid"
    rm -f -- "$iidfile"
    docker_at build --build-arg "BASE_IMAGE=$base_image" --file "$context/tests/Dockerfile" --iidfile "$iidfile" \
        --tag "$image_tag" "$context"
    image_id=$(docker_at image inspect --format '{{.Id}}' "$(<"$iidfile")")
    docker_at run --rm --network none --hostname localhost "$image_id"
    bash "$module_dir/tests/remote-smoke.sh" "$endpoint" "$image_id"
    docker_at image rm "$image_tag" >/dev/null
    image_tag=
done
