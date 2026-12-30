# Solidity from Zig

Compile a set of Solidity sources without installing Node. This package
runs the official Linux compiler with its Standard JSON interface. You can
use the [Zig API](src/root.zig) in a tool or pipe a request to `solc-json`.
The compiler itself ships separately.

## Compile a counter

Start in an empty directory on x86-64 Linux with Git, Zig 0.17.1, Bash,
curl, GNU coreutils and Python 3. The setup needs public access to GitHub
and the Solidity binary archive. After setup the compiler runs offline.

```sh
git clone https://github.com/evmts/solc-zig.git
cd solc-zig
zig build
bash tests/compiler.sh
compiler="$PWD/zig-out/bin/solc-0.8.39"
driver="$PWD/zig-out/bin/solc-json"
work=$(mktemp -d)
"$driver" "$compiler" <examples/request.json >"$work/result.json"
python3 - "$work/result.json" <<'PY'
import json, sys
with open(sys.argv[1]) as f:
    output = json.load(f)
assert not [d for d in output.get("errors", []) if d["severity"] == "error"]
counter = output["contracts"]["src/Counter.sol"]["Counter"]
assert counter["evm"]["bytecode"]["object"]
print(sorted(item["name"] for item in counter["abi"]))
PY
```

Expect `['count', 'increment']`. The [setup script](tests/compiler.sh)
downloads the 0.8.39 Linux binary into `zig-out/bin` and verifies its
SHA-256 against the pinned digest from the [release list](https://binaries.soliditylang.org/linux-amd64/list.json).
Running it again replaces that copy. Use only a trusted executable.
The driver checks its reported release on every invocation.

## Change the input

With the same shell and working directory, edit a copy of the request,
introduce a missing import and restore the working example.

```sh
sed 's/Counter/Tally/g' examples/request.json >"$work/tally.json"
"$driver" "$compiler" <"$work/tally.json" >"$work/edited.json"
grep -qF '"Tally"' "$work/edited.json"

echo '{"language":"Solidity","sources":{"A.sol":{"content":"import \"./B.sol\";"}}}' >"$work/missing.json"
"$driver" "$compiler" <"$work/missing.json" >"$work/native.json"
grep -qF '"errorCode":"6275"' "$work/native.json"
grep -qF 'No import callback.' "$work/native.json"
"$driver" --solc-js "$compiler" <"$work/missing.json" >"$work/js.json"
grep -qF 'File import callback not supported' "$work/js.json"

"$driver" "$compiler" <examples/request.json >"$work/restored.json"
cmp "$work/result.json" "$work/restored.json"
```

The checks print nothing on success. Compilation errors such as a missing
import arrive in the JSON on stdout with status 0. Always examine
`errors[].severity`. A driver failure such as an invalid request or
a mismatched compiler prints a diagnostic on stderr and exits 2.

By default you get the native JSON without its trailing newline.
The optional `--solc-js` mode matches the wording of npm `solc@0.8.39`
for missing imports (6275) and incompatible pragmas (5333). The latter
prints the npm build label `Emscripten.clang` inside the compatibility
message. The process still runs the verified Linux executable.
Use native messages when recording compiler provenance.

## Build the Tevm request

The [example caller](examples/tevm-input.zig) reads trusted files in
argument order. It uses the [same output selection as Tevm](https://github.com/evmts/tevm-cli/blob/99b1c997c179b1256d3c5500f613d0001d599b0a/packages/tevm-cli/src/commands/compile.tsx#L81),
including the ABI and both creation and deployed bytecode.

```sh
zig build-exe --dep solc -Mroot=examples/tevm-input.zig -Msolc=src/root.zig -femit-bin="$work/tevm-input"
printf '%s\n' '// SPDX-License-Identifier: MIT' 'pragma solidity ^0.8.39;' 'contract Demo { uint public n; }' >"$work/Demo.sol"
(
  cd "$work"
  ./tevm-input on Demo.sol >demo.json
  "$driver" "$compiler" <demo.json >artifacts.json
  grep -qF '"Demo"' artifacts.json
  grep -qF '"deployedBytecode"' artifacts.json
)
rm -rf -- "$work"
```

Use `off` to disable optimization. The example emits only a request.
The caller decides which artifacts to store. In a Zig build, add the
`solc` module from [build.zig](build.zig) to the caller's imports and
use the following inside a function that receives an allocator, I/O
context and absolute compiler path.

```zig
const solc = @import("solc");
const request = try solc.tevmInput(allocator, &.{
    .{ .name = "Demo.sol", .content = "contract Demo {}" },
}, true);
defer allocator.free(request);
const result = try solc.compile(allocator, io, compiler, request, .native);
defer allocator.free(result);
```

## Limits

- Use a trusted local compiler and a self-contained set of Solidity files.
  Provide filenames and string contents in `sources`. The adapter disables
  filesystem import resolution and rejects URL sources and model checker settings. Supply every import.
- The JSON request may be up to 8 MiB. Compiler stdout is limited to
  32 MiB and stderr to 256 KiB. The driver rejects a nonzero compiler exit
  or unexpected stderr. It allows 60 seconds to collect compilation output.
- Linux anonymous memory files provide the compiler's input. This client
  does not sandbox the compiler. Isolate untrusted projects separately.
- Keep existing tools for other versions, callbacks, Yul, remote fetching,
  file discovery and artifact writes. Compare both implementations on
  your own inputs before changing a build. To revert, keep using the
  original command and discard the trial checkout.

## Verify the checkout

The unit tests run offline. They use an executable test fixture in the
temporary directory to check version banners, subprocess failures, argument
order, exact source bytes and recovery after a truncated reply. They need
`/bin/sh`, `/bin/chmod`, `cat`, `dirname` and `cmp`. The CLI checks below
also require the real compiler installed in the getting started steps.

```sh
zig fmt --check build.zig build.zig.zon src tests examples
zig build test --summary all
zig build test -Doptimize=ReleaseSafe --summary all
bash tests/cli.sh
```

The command checks print a final `PASS` line. For a full comparison with
the npm compiler, use Node 26.15.1 with npm and public registry access.

```sh
bash tests/compare.sh
```

The last line should read `PASS 52/52 requests`. The test runs 26 cases with optimization on
and off, including sources larger than a pipe buffer. It checks expected
diagnostics and bytecode, then compares the complete JSON and its bytes.
The test removes its temporary npm installation when it finishes.
