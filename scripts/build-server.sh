#!/bin/bash
# Builds the server with the web app inside: build-server.sh <os>/<arch> <output>
# Build web/dist first; without it the server has no web app.
set -euo pipefail
output="$PWD/$2"
[[ "$2" != /* ]] || output="$2"
cd "$(dirname "$0")/.."
CGO_ENABLED=0 GOOS="${1%/*}" GOARCH="${1#*/}" go build -trimpath \
  -ldflags "-s -w -X main.version=${APP_VERSION:-dev}" -o "$output" ./cmd/tally
