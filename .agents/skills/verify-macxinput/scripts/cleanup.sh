#!/usr/bin/env bash
set -euo pipefail

# Removes temporary verification artifacts in /tmp only.
# NEVER deletes .build/verify-evidence/!
rm -rf /tmp/macxinput-verify-bottles.*
rm -f /tmp/macxinput-test-*.shm

echo "Cleanup complete (temporary /tmp files removed; .build/verify-evidence/ preserved)."
