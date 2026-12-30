#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."
python3 -B -m unittest discover -s assets/private-access -p 'test_*.py'
python3 -B tests/test_private_cutover.py

# The live WireGuard check is opt-in. It requires Linux network namespaces
# and runs with a separate network stack, never in the host namespace.
if [[ "${RUN_PRIVATE_ACCESS_NETNS:-0}" == 1 ]]; then
  python3 -B assets/private-access/test_netns.py
fi
