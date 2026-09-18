#!/usr/bin/env bash
# Cross-build coreutils (temp tool, Phase 2 milestone 5). See build-temp-tools.sh.
exec "$(dirname "$0")/build-temp-tools.sh" coreutils "$@"
