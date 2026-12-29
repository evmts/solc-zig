#!/usr/bin/env bash
# Verify the Linux executable against the digest for 0.8.39+commit.ce47f2c8
# in https://binaries.soliditylang.org/linux-amd64/list.json.
set -euo pipefail
bin=solc-linux-amd64-v0.8.39+commit.ce47f2c8
digest=b8b0642d46838575d3177628b685564b52f51f2aee546cb4dce781951d23c666
mkdir -p zig-out/bin
tmp=$(mktemp zig-out/bin/solc.XXXXXXXX)
trap 'rm -f -- "$tmp"' EXIT
curl --max-time 90 --retry 2 -fsSL "https://binaries.soliditylang.org/linux-amd64/$bin" -o "$tmp"
echo "$digest  $tmp" | sha256sum -c -
chmod 755 "$tmp"
mv "$tmp" zig-out/bin/solc-0.8.39
zig-out/bin/solc-0.8.39 --version
