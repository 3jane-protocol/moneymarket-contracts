#!/usr/bin/env bash
# Verifies that a deployed contract's runtime code was built from this repository's source.
#
# Builds the source with an explicit solc into a fresh artifact directory (never the shared out/, whose cache can hold
# a build made with another compiler or other settings), deploys it locally with the given constructor arguments, and
# compares runtime code with the chain. Exits non-zero on any mismatch.
#
# Usage:
#   yarn verify:bytecode --rpc-url <url> --address <0x...> --source <path.sol> --contract <Name> --solc <x.y.z> \
#     [--args <abi-encoded hex>] [--mode exact|ignore-metadata|address-embeds] [--no-cbor]
#
#   --no-cbor  the deployment was built with FOUNDRY_CBOR_METADATA=false
#   --mode     exact (default); address-embeds for UUPS implementations or linked libraries; see BytecodeChecker
#
# Runs under the default Foundry profile unless FOUNDRY_PROFILE is set: use the profile the deployment was built with.
#
# Example (Base 7-day upgrade timelock):
#   yarn verify:bytecode --rpc-url $BASE_RPC_URL --address 0x3D3C41419Ab401cd25055E8f9421D7D96d887885 \
#     --source lib/openzeppelin/contracts/governance/TimelockController.sol --contract TimelockController \
#     --solc 0.8.22 --no-cbor \
#     --args $(cast abi-encode "c(uint256,address[],address[],address)" 604800 "[$SAFE]" "[$SAFE]" 0x0000000000000000000000000000000000000000)
set -euo pipefail

usage() { sed -n '2,22p' "$0" | sed 's/^# \{0,1\}//'; exit 1; }

RPC_URL="" ADDRESS="" SOURCE="" CONTRACT="" SOLC="" ARGS="" MODE="exact" CBOR="true"
while [[ $# -gt 0 ]]; do
  case "$1" in
    --rpc-url) RPC_URL="$2"; shift 2 ;;
    --address) ADDRESS="$2"; shift 2 ;;
    --source) SOURCE="$2"; shift 2 ;;
    --contract) CONTRACT="$2"; shift 2 ;;
    --solc) SOLC="$2"; shift 2 ;;
    --args) ARGS="$2"; shift 2 ;;
    --mode) MODE="$2"; shift 2 ;;
    --no-cbor) CBOR="false"; shift ;;
    -h|--help) usage ;;
    *) echo "unknown argument: $1" >&2; usage ;;
  esac
done
for v in RPC_URL ADDRESS SOURCE CONTRACT SOLC; do
  [[ -n "${!v}" ]] || { echo "missing --$(tr '[:upper:]_' '[:lower:]-' <<<"$v")" >&2; usage; }
done
[[ -f "$SOURCE" ]] || { echo "source not found: $SOURCE" >&2; exit 1; }

cd "$(dirname "$0")/.."
WORK=cache/verify-bytecode
rm -rf "$WORK"
export FOUNDRY_OUT="$WORK/out" FOUNDRY_CACHE_PATH="$WORK/cache" FOUNDRY_CBOR_METADATA="$CBOR"

echo "== building $SOURCE with solc $SOLC (profile ${FOUNDRY_PROFILE:-default}, CBOR metadata $CBOR)"
forge build "$SOURCE" --use "$SOLC" >/dev/null

FILE=$(basename "$SOURCE")
JSON="$FOUNDRY_OUT/$FILE/$CONTRACT.json"
[[ -f "$JSON" ]] || JSON="$FOUNDRY_OUT/$FILE/$CONTRACT.$SOLC.json"
[[ -f "$JSON" ]] || { echo "no artifact for $CONTRACT in $FOUNDRY_OUT/$FILE" >&2; exit 1; }

echo "== comparing $ADDRESS"
set +e
LOG=$(ADDRESS="$ADDRESS" ARTIFACT="$FILE:$CONTRACT:$SOLC" ARTIFACT_JSON="$JSON" SOLC_VERSION="$SOLC" \
  CONSTRUCTOR_ARGS="${ARGS:-0x}" MODE="$MODE" \
  forge script script/utils/VerifyBytecode.s.sol --rpc-url "$RPC_URL" 2>&1)
STATUS=$?
set -e
# Keep the script's own logs and the result; drop compiler warnings and call traces.
grep -E '^  |^Error|^Script ran' <<<"$LOG" | grep -vE '^ *(\||[0-9]+ \||├|└|│|= note|-->)' || true
if [[ $STATUS -eq 0 ]]; then echo "== MATCH"; else echo "== MISMATCH (exit $STATUS)"; fi
exit "$STATUS"
