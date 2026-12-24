#!/bin/bash
# Builds dist/vitrine-gateway, the network gateway of VMs that are offline or limited to allowed sites (gateway/).
set -euo pipefail
cd "$(dirname "$0")/.."
GO="${GO:-go}"
mkdir -p dist
(cd gateway && CGO_ENABLED=0 GOOS=darwin GOARCH=arm64 "$GO" build -trimpath -ldflags "-s -w" -o ../dist/vitrine-gateway ./cmd/vitrine-gateway)
echo "$PWD/dist/vitrine-gateway"
