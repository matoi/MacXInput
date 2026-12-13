#!/usr/bin/env bash
set -euo pipefail

# Removes temporary verification artifacts in /tmp only.
# NEVER deletes .build/verify-evidence/!
rm -rf /tmp/macxinput-verify-bottles.*
rm -rf /tmp/macxinput-script-tests.*
rm -rf /tmp/macxinput-bridge-test.*
rm -rf /tmp/macxinput-slot-test.*
rm -f /tmp/macxinput-test-*.shm

echo "Cleanup complete (temporary /tmp files removed; .build/verify-evidence/ preserved)."
