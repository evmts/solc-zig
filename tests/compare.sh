#!/usr/bin/env bash
set -euo pipefail
test "$(node --version)" = v26.15.1
test -x zig-out/bin/solc-json
test -x zig-out/bin/solc-0.8.39
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
cp tests/compare.mjs "$work/"
npm install --prefix "$work" --ignore-scripts --no-audit --no-fund solc@0.8.39
node "$work/compare.mjs" "$PWD/zig-out/bin/solc-json" "$PWD/zig-out/bin/solc-0.8.39"
