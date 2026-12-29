#!/usr/bin/env bash
set -euo pipefail
driver="$PWD/zig-out/bin/solc-json"
compiler="$PWD/zig-out/bin/solc-0.8.39"
example="$PWD/examples/request.json"
zig build-exe --dep solc -Mroot=examples/tevm-input.zig -Msolc=src/root.zig -femit-bin=zig-out/bin/tevm-input
builder="$PWD/zig-out/bin/tevm-input"
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
cd "$work"
reject() {
  local reason=$1
  shift
  local status=0
  "$driver" "$@" >out 2>err || status=$?
  test "$status" = 2
  test ! -s out
  grep -qF "$reason" err
}

reject 'usage:' <"$example"
reject InvalidCompilerPath solc <"$example"
reject WrongCompiler /bin/true <"$example"
reject InvalidJson "$compiler" <<<'{'
reject ExpectedContent "$compiler" <<<'{"language":"Solidity","sources":{"foo":{"urls":["foo.sol"]}}}'

# The compiler must not resolve missing sources from its working directory.
printf 'contract Hidden {}\n' >Hidden.sol
echo '{"language":"Solidity","sources":{"a.sol":{"content":"import \"./Hidden.sol\";"}}}' >missing.json
"$driver" "$compiler" <missing.json >native
"$driver" --solc-js "$compiler" <missing.json >npm
grep -qF 'No import callback.' native
grep -qF 'File import callback not supported' npm
grep -qF '"errorCode":"6275"' native
test "$(cat Hidden.sol)" = "contract Hidden {}"

# Reject one byte over the limit. An exactly full valid request still works.
cp "$example" boundary
head -c "$((8388608 - $(wc -c <boundary)))" /dev/zero | tr '\0' ' ' >>boundary
"$driver" "$compiler" <boundary >full
echo >>boundary
reject RequestTooLarge "$compiler" <boundary
"$driver" "$compiler" <"$example" >small
cmp full small
grep -qF '"Counter"' small

printf '// SPDX-License-Identifier: MIT\npragma solidity ^0.8.39;\ncontract Demo { uint public count; }\n' >Demo.sol
for mode in on off; do
  "$builder" "$mode" Demo.sol >request
  "$driver" "$compiler" <request >result
  grep -qF '"Demo"' result
  grep -qF '"bytecode"' result
  grep -qF '"deployedBytecode"' result
done
echo 'PASS command errors, imports, exact size limit, Tevm requests and recovery'

# Keep process failures distinct from a valid Solidity error response.
"$driver" --help </dev/null >help
grep -qF 'usage:' help
reject 'usage:' --solc-js </dev/null
cat >stub <<'SH'
#!/usr/bin/env bash
if [[ $1 = --version ]]; then
  printf '%s\n' 'solc, the solidity compiler commandline interface' 'Version: 0.8.39+commit.ce47f2c8.Linux.g++'
  exit 0
fi
case "$STUB_MODE" in
  exit) exit 8 ;;
  stderr) echo warning >&2 ;;
  longerr) head -c 262145 /dev/zero >&2 ;;
  longout) head -c 33554433 /dev/zero ;;
  invalid) echo 'oops' ;;
  empty) exit 0 ;;
esac
SH
chmod +x stub
STUB_MODE=exit reject SolcFailed "$work/stub" <"$example"
STUB_MODE=stderr reject SolcWroteStderr "$work/stub" <"$example"
STUB_MODE=longerr reject SolcStderrTooLong "$work/stub" <"$example"
STUB_MODE=longout reject SolcStdoutTooLong "$work/stub" <"$example"
STUB_MODE=invalid reject InvalidCompilerOutput "$work/stub" <"$example"
STUB_MODE=empty reject InvalidCompilerOutput "$work/stub" <"$example"
"$driver" "$compiler" <"$example" >recovered
cmp recovered small
echo 'PASS compiler failure, stream limits, invalid output and recovery'
