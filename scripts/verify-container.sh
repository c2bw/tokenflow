#!/usr/bin/env bash
# Starts an image with compose.yml, on temporary folders of its own, and checks
# that it becomes healthy, wants the token and can read all four harness folders.
# It needs port 4100.
#
#   scripts/verify-container.sh IMAGE
set -euo pipefail

image=${1:?Usage: verify-container.sh IMAGE}
repo=$(cd "$(dirname "$0")/.." && pwd)
work=$(mktemp -d)

compose() {
  docker compose --project-directory "$work" --project-name "token-flow-verify-$$" \
    -f "$repo/compose.yml" -f "$work/image.yml" "$@"
}

cleanup() {
  status=$?
  if [[ $status != 0 ]]; then compose logs || true; fi
  compose down --volumes || true
  rm -rf -- "$work"
}

mkdir "$work"/{data,secrets,claude,codex,agy,pi}
(umask 077; openssl rand -hex 32 >"$work/secrets/token")
printf 'services:\n  token_flow:\n    image: %s\n' "$image" >"$work/image.yml"

# All four are set, so that the folders in your home are never mounted.
export TOKEN_FLOW_CLAUDE_HOST_DIR=$work/claude
export TOKEN_FLOW_CODEX_HOST_DIR=$work/codex
export TOKEN_FLOW_AGY_HOST_DIR=$work/agy
export TOKEN_FLOW_PI_HOST_DIR=$work/pi
export TOKEN_FLOW_ADDRESS=127.0.0.1
TOKEN_FLOW_UID=$(id -u)
TOKEN_FLOW_GID=$(id -g)
export TOKEN_FLOW_UID TOKEN_FLOW_GID
trap cleanup EXIT

compose up --detach --no-build --pull never --wait --wait-timeout 60

url=http://127.0.0.1:4100
curl -fsS "$url/health"
echo
test "$(curl -sS -o /dev/null -w '%{http_code}' "$url/v1/now")" = 401
now=$(printf 'Authorization: Bearer %s' "$(cat "$work/secrets/token")" |
  curl -fsS -H @- "$url/v1/now")
echo "$now"
for harness in claude codex agy pi; do
  if [[ $now != *"\"$harness\":{\"state\":\"ok\"}"* ]]; then
    echo "The reader of $harness is not ok." >&2
    exit 1
  fi
done
