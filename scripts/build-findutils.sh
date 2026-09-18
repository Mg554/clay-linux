#!/usr/bin/env bash
# Cross-build findutils (temp tool, Phase 2 milestone 5). See build-temp-tools.sh.
exec "$(dirname "$0")/build-temp-tools.sh" findutils "$@"
