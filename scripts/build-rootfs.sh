#!/usr/bin/env bash

set -euo pipefail

source "$(dirname "$0")/common.sh"

exec "$ROOT_DIR/scripts/build-arm64-rootfs.sh"
