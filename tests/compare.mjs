import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { isAbsolute } from 'node:path';
import { isDeepStrictEqual } from 'node:util';
import solc from 'solc';

// Differential test: our driver plus the native compiler against solc-js.
// Usage: node tests/compare.mjs /abs/path/to/driver /abs/path/to/solc

const PIPE_BUFFER = 64 * 1024;
const MISSING_IMPORT = '6275';
const MAX_FAILURES = 8;

const HEADER = '// SPDX-License-Identifier: MIT\npragma solidity ^0.8.0;\n';
const sol = (body) => HEADER + body;

// Expected diagnostics name a unique source excerpt that the reported range
// must overlap. Only the missing import code is pinned; parity covers the rest.
const warning = (file, near) => ({ severity: 'warning', file, near });
const error = (file, near) => ({ severity: 'error', file, near });
const missing = (file, near) => ({ ...error(file, near), code: MISSING_IMPORT });

const ODD_PATH = "src/odd name-v1.2_(x)[y]{z}+@,;=&$!~#?%20'.sol";
const QUOTED_PATH = 'odd/quote"and\'colon:name.sol';
const UNICODE_PATH = 'src/Größe/契約.sol';

// The padding sits inside the interface so later source offsets are also large.
const LARGE_SOURCE = sol(`interface Wide {
${`    // ${'x'.repeat(110)}\n`.repeat(2000)}
${Array.from(
  { length: 400 },
  (_, i) => `    function f${i}(uint256 value) external returns (uint256);`,
).join('\n')}
}
contract AfterPadding {
    function answer() external pure returns (uint256) { return 42; }
}
`);

// outcome:  clean (no diagnostics), warning (compiles), or error (no bytecode)
// bytecode: [file, contract] pairs that must have creation and runtime code
// expect:   diagnostics that must be present
// check:    additional assertions on the reference result
const CASES = [
  {
    name: 'storage loop',
    outcome: 'clean',
    optimizerShrinks: true,
    bytecode: [['Counter.sol', 'Counter']],
    sources: {
      'Counter.sol': sol(`contract Counter {
    uint256 private total;
    function add(uint256[] calldata values) external returns (uint256) {
        for (uint256 i = 0; i < values.length; ++i) {
            total += values[i];
        }
        return total;
    }
}
`),
    },
  },
  {
    name: 'structs, events, errors and modifiers',
    outcome: 'clean',
    bytecode: [['Registry.sol', 'Registry']],
    sources: {
      'Registry.sol': sol(`contract Registry {
    struct Entry { address owner; uint64 createdAt; string label; }
    error NotOwner(address caller, uint256 id);
    event Registered(uint256 indexed id, address indexed owner, string label);
    mapping(uint256 => Entry) private entries;

    modifier onlyOwner(uint256 id) {
        if (entries[id].owner != msg.sender) revert NotOwner(msg.sender, id);
        _;
    }
    function register(string calldata label) external returns (uint256 id) {
        id = uint256(keccak256(abi.encode(msg.sender, label)));
        entries[id] = Entry(msg.sender, uint64(block.timestamp), label);
        emit Registered(id, msg.sender, label);
    }
    function rename(uint256 id, string calldata label) external onlyOwner(id) {
        entries[id].label = label;
    }
    function read(uint256 id) external view returns (Entry memory) {
        return entries[id];
    }
}
`),
    },
  },
  {
    name: 'inline assembly',
    outcome: 'clean',
    bytecode: [['Hasher.sol', 'Hasher']],
    sources: {
      'Hasher.sol': sol(`contract Hasher {
    function hashPair(bytes32 a, bytes32 b) external pure returns (bytes32 result) {
        assembly ("memory-safe") {
            mstore(0x00, a)
            mstore(0x20, b)
            result := keccak256(0x00, 0x40)
        }
    }
}
`),
    },
  },
  {
    name: 'immutable references',
    outcome: 'clean',
    bytecode: [['Token.sol', 'Token']],
    sources: {
      'Token.sol': sol(`contract Token {
    address public immutable issuer;
    uint256 public immutable cap;
    constructor(uint256 cap_) {
        issuer = msg.sender;
        cap = cap_;
    }
}
`),
    },
    check({ output }) {
      const { immutableReferences } =
        output.contracts['Token.sol'].Token.evm.deployedBytecode;
      assert.ok(
        Object.keys(immutableReferences ?? {}).length > 0,
        'expected immutable references',
      );
    },
  },
  {
    name: 'interface, abstract base and implementation',
    outcome: 'clean',
    bytecode: [['Shapes.sol', 'Square']],
    sources: {
      'Shapes.sol': sol(`interface IShape {
    function area() external view returns (uint256);
}
abstract contract Named {
    function name() public pure virtual returns (string memory);
}
contract Square is IShape, Named {
    uint256 private side = 3;
    function area() external view override returns (uint256) { return side * side; }
    function name() public pure override returns (string memory) { return "square"; }
}
`),
    },
    check({ output }) {
      for (const contract of ['IShape', 'Named']) {
        const artifact = output.contracts['Shapes.sol'][contract];
        assert.ok(artifact.abi.length > 0, `${contract} should have an ABI`);
        assert.equal(artifact.evm.bytecode.object, '', `${contract} should have no code`);
      }
    },
  },
  {
    name: 'library link references',
    outcome: 'clean',
    bytecode: [['src/User.sol', 'User'], ['src/Lib.sol', 'Lib']],
    sources: {
      'src/Lib.sol': sol(`library Lib {
    function twice(uint256 value) public pure returns (uint256) { return value * 2; }
}
`),
      'src/User.sol': sol(`import {Lib} from "./Lib.sol";
contract User {
    function run(uint256 value) external pure returns (uint256) { return Lib.twice(value); }
}
`),
    },
    check({ output }) {
      const { evm } = output.contracts['src/User.sol'].User;
      for (const code of [evm.bytecode, evm.deployedBytecode]) {
        const references = code.linkReferences?.['src/Lib.sol']?.Lib ?? [];
        assert.ok(references.length > 0, 'expected a link reference to Lib');
        assert.ok(references.every(({ length }) => length === 20), 'expected 20-byte links');
        assert.ok(code.object.includes('__$'), 'expected an unlinked placeholder');
      }
    },
  },
  {
    name: 'aliased and parent-relative imports',
    outcome: 'clean',
    bytecode: [['src/Main.sol', 'Main']],
    sources: {
      'src/Main.sol': sol(`import {clamp as limit} from "./lib/Math.sol";
import "../shared/Types.sol" as Types;
contract Main {
    function run(uint256 a, uint256 b) external pure returns (uint256) {
        return limit(Types.sum(Types.Point({x: a, y: b})), 100);
    }
}
`),
      'src/lib/Math.sol': sol(`function clamp(uint256 value, uint256 max) pure returns (uint256) {
    return value > max ? max : value;
}
`),
      'shared/Types.sol': sol(`struct Point { uint256 x; uint256 y; }
function sum(Point memory point) pure returns (uint256) { return point.x + point.y; }
`),
    },
  },
  {
    name: 'cyclic imports',
    outcome: 'clean',
    bytecode: [['Ping.sol', 'Ping'], ['Pong.sol', 'Pong']],
    sources: {
      'Ping.sol': sol(`import {Pong} from "./Pong.sol";
contract Ping {
    uint256 public hits;
    function hit(Pong next, uint256 depth) external {
        ++hits;
        if (depth > 0) next.hit(this, depth - 1);
    }
}
`),
      'Pong.sol': sol(`import {Ping} from "./Ping.sol";
contract Pong {
    uint256 public hits;
    function hit(Ping next, uint256 depth) external {
        ++hits;
        if (depth > 0) next.hit(this, depth - 1);
    }
}
`),
    },
  },
  {
    name: 'contract creation across files',
    outcome: 'clean',
    bytecode: [['Factory.sol', 'Factory'], ['Child.sol', 'Child']],
    sources: {
      'Child.sol': sol(`contract Child {
    uint256 public value;
    constructor(uint256 initial) { value = initial; }
}
`),
      'Factory.sol': sol(`import "./Child.sol";
contract Factory {
    Child public child;
    function make() external { child = new Child(7); }
}
`),
    },
  },
  {
    name: 'non-ASCII source and filename',
    outcome: 'clean',
    bytecode: [[UNICODE_PATH, 'Greeter']],
    sources: {
      [UNICODE_PATH]: sol(`// Grüße 世界 🌍
contract Greeter {
    function greet() external pure returns (string memory) {
        return unicode"Grüße, 世界 🌍";
    }
}
`),
    },
  },
  {
    name: 'imported filename punctuation',
    outcome: 'clean',
    bytecode: [['src/Main.sol', 'Main'], [ODD_PATH, 'Odd']],
    sources: {
      [ODD_PATH]: sol(`contract Odd {
    function value() public pure returns (uint256) { return 5; }
}
`),
      'src/Main.sol': sol(`import {Odd} from "./${ODD_PATH.slice('src/'.length)}";
contract Main is Odd {}
`),
    },
  },
  {
    name: 'input and output larger than a pipe buffer',
    outcome: 'clean',
    bytecode: [['Large.sol', 'AfterPadding']],
    sources: { 'Large.sol': LARGE_SOURCE },
    check({ input, text }) {
      assert.ok(Buffer.byteLength(input) > PIPE_BUFFER, 'input should exceed a pipe buffer');
      assert.ok(Buffer.byteLength(text) > PIPE_BUFFER, 'output should exceed a pipe buffer');
    },
  },
  {
    name: 'missing license and pragma',
    outcome: 'warning',
    bytecode: [['Bare.sol', 'Bare']],
    expect: [{ severity: 'warning', file: 'Bare.sol' }],
    sources: {
      'Bare.sol': `contract Bare {
    function value() external pure returns (uint256) { return 1; }
}
`,
    },
  },
  {
    name: 'warning offsets after non-ASCII text',
    outcome: 'warning',
    bytecode: [['Offsets.sol', 'Offsets']],
    expect: [warning('Offsets.sol', 'uint256 unused')],
    sources: {
      'Offsets.sol': sol(`// Grüße 世界 🌍
contract Offsets {
    function run() external pure { /* é 世界 🌍 */ uint256 unused; }
}
`),
    },
  },
  {
    name: 'warning with CRLF and a quoted filename',
    outcome: 'warning',
    bytecode: [[QUOTED_PATH, 'Quoted']],
    expect: [warning(QUOTED_PATH, 'uint256 unused')],
    sources: {
      [QUOTED_PATH]: sol(`contract Quoted {
    function run() external pure {
        uint256 unused;
    }
}
`).replaceAll('\n', '\r\n'),
    },
  },
  {
    name: 'warnings in several files',
    outcome: 'warning',
    bytecode: [['A.sol', 'A'], ['B.sol', 'B']],
    expect: [
      warning('A.sol', 'function loose() external returns (uint256) { return 1; }'),
      warning('B.sol', 'uint256 unused'),
    ],
    sources: {
      'B.sol': sol('contract B { function run() external pure { uint256 unused; } }\n'),
      'A.sol': sol(`import "./B.sol";
contract A { function loose() external returns (uint256) { return 1; } }
`),
    },
  },
  {
    name: 'parser error',
    outcome: 'error',
    expect: [error('Parser.sol', 'value = 1\n    }')],
    sources: {
      'Parser.sol': sol(`contract Parser {
    function run() external pure returns (uint256 value) {
        value = 1
    }
}
`),
    },
  },
  {
    name: 'non-ASCII in a plain string',
    outcome: 'error',
    expect: [error('Plain.sol', '"Grüße"')],
    sources: {
      'Plain.sol': sol('contract Plain { string public text = "Grüße"; }\n'),
    },
  },
  {
    name: 'undeclared identifier after non-ASCII text',
    outcome: 'error',
    expect: [error('Undeclared.sol', 'absentName')],
    sources: {
      'Undeclared.sol': sol(`contract Undeclared {
    function run() external pure returns (uint256) { /* 世界 🌍 */ return absentName; }
}
`),
    },
  },
  {
    name: 'unimplemented interface',
    outcome: 'error',
    expect: [error('Broken.sol', 'contract Broken is IThing {}')],
    sources: {
      'IThing.sol': sol('interface IThing { function thing() external; }\n'),
      'Broken.sol': sol('import "./IThing.sol";\ncontract Broken is IThing {}\n'),
    },
  },
  {
    // This diagnostic can quote the compiler's build string, which differs
    // between Emscripten and native builds. Complete parity includes that text.
    name: 'incompatible version pragma',
    outcome: 'error',
    expect: [error('Old.sol', 'pragma solidity ^0.7.0;')],
    sources: {
      'Old.sol':
        '// SPDX-License-Identifier: MIT\npragma solidity ^0.7.0;\ncontract Old {}\n',
    },
  },
  {
    name: 'missing import',
    outcome: 'error',
    expect: [missing('Main.sol', 'import "./Absent.sol";')],
    sources: {
      'Main.sol': sol('import "./Absent.sol";\ncontract Main {}\n'),
    },
  },
  {
    // The next cases catch drivers that normalize callback text by replacing it
    // throughout the output instead of only in the import failure reason.
    name: 'missing imports beside literal callback text',
    outcome: 'error',
    expect: [
      missing('Main.sol', 'import "./One.sol";'),
      missing('Main.sol', 'import "./Two.sol";'),
    ],
    sources: {
      'Main.sol':
        sol(`import "./One.sol"; import "./Two.sol"; // No import callback. File not found.
contract Main {
    string public text = "No import callback.";
    string public other = "File import callback not supported";
}
`),
    },
  },
  {
    name: 'callback text inside a missing import path',
    outcome: 'error',
    expect: [missing('Main.sol', 'import "./No import callback.";')],
    sources: {
      'Main.sol': sol('import "./No import callback.";\ncontract Main {}\n'),
    },
  },
  {
    name: 'callback text in an unrelated type error',
    outcome: 'error',
    expect: [error('Main.sol', 'uint256 value = "No import callback."')],
    sources: {
      'Main.sol': sol(`contract Main {
    function run() external pure {
        uint256 value = "No import callback.";
    }
}
`),
    },
  },
  {
    name: 'transitive missing import with nearby diagnostics',
    outcome: 'error',
    expect: [
      missing('src/Middle.sol', 'import "../gone/Deep.sol";'),
      error('src/Syntax.sol', 'text = "No import callback." }'),
      { severity: 'warning', file: 'src/Middle.sol' },
    ],
    sources: {
      'src/Main.sol': sol('import "./Middle.sol";\ncontract Main is Middle {}\n'),
      // No license here, so a warning accompanies the import error.
      'src/Middle.sol': `pragma solidity ^0.8.0;
/* 世界: No import callback. */ import "../gone/Deep.sol";
contract Middle {}
`,
      'src/Syntax.sol': sol('contract Syntax { string text = "No import callback." }\n'),
    },
  },
];

function makeInput(sources, optimized) {
  return JSON.stringify({
    language: 'Solidity',
    sources: Object.fromEntries(
      Object.entries(sources).map(([file, content]) => [file, { content }]),
    ),
    settings: {
      optimizer: { enabled: optimized, runs: 200 },
      outputSelection: { '*': { '*': ['abi', 'evm.bytecode', 'evm.deployedBytecode'] } },
    },
  });
}

function clip(value, limit = 200) {
  const text = (typeof value === 'string' ? value : JSON.stringify(value)) ?? 'undefined';
  return text.length > limit ? `${text.slice(0, limit)}... (${text.length} chars)` : text;
}

function parseOutput(text, label) {
  try {
    return JSON.parse(text);
  } catch {
    throw new Error(`${label} is not valid JSON: ${clip(text)}`);
  }
}

// Solidity reports UTF-8 byte offsets, not JavaScript string indices.
function byteRange(source, excerpt) {
  const index = source.indexOf(excerpt);
  assert.ok(index >= 0, `fixture excerpt not found: ${clip(excerpt)}`);
  assert.equal(
    source.lastIndexOf(excerpt),
    index,
    `fixture excerpt is not unique: ${clip(excerpt)}`,
  );
  const start = Buffer.byteLength(source.slice(0, index));
  return { start, end: start + Buffer.byteLength(excerpt) };
}

function checkLocation(location, sources) {
  const { file, start, end } = location;
  assert.ok(Object.hasOwn(sources, file), `diagnostic names unknown file ${clip(file)}`);
  // File-level diagnostics use -1 for both offsets.
  if (start === -1 && end === -1) return;
  assert.ok(
    Number.isInteger(start) &&
      Number.isInteger(end) &&
      0 <= start &&
      start <= end &&
      end <= Buffer.byteLength(sources[file]),
    `diagnostic range ${start}..${end} is outside ${clip(file)}`,
  );
}

function matches(diagnostic, expected, sources) {
  const location = diagnostic.sourceLocation;
  if (diagnostic.severity !== expected.severity) return false;
  if (expected.code && diagnostic.errorCode !== expected.code) return false;
  if (location?.file !== expected.file) return false;
  if (!expected.near) return true;

  const range = byteRange(sources[expected.file], expected.near);
  // Treat an empty reported range as covering the byte at its start.
  const end = Math.max(location.end, location.start + 1);
  return location.start >= 0 && location.start < range.end && end > range.start;
}

function checkDiagnostics(testCase, diagnostics) {
  const { sources, expect = [] } = testCase;
  for (const diagnostic of diagnostics) {
    assert.ok(
      ['error', 'warning', 'info'].includes(diagnostic.severity),
      `unknown severity ${clip(diagnostic.severity)}`,
    );
    assert.match(diagnostic.errorCode ?? '', /^\d+$/, 'diagnostic has no numeric code');
    if (diagnostic.sourceLocation) checkLocation(diagnostic.sourceLocation, sources);
    for (const location of diagnostic.secondarySourceLocations ?? []) {
      checkLocation(location, sources);
    }
  }

  const seen = diagnostics
    .map((d) => `${d.severity}:${d.errorCode}@${d.sourceLocation?.file}`)
    .join(', ');
  for (const expected of expect) {
    assert.ok(
      diagnostics.some((diagnostic) => matches(diagnostic, expected, sources)),
      `expected diagnostic ${clip(expected)}; saw ${clip(seen)}`,
    );
  }
  assert.equal(
    diagnostics.filter(({ errorCode }) => errorCode === MISSING_IMPORT).length,
    expect.filter(({ code }) => code === MISSING_IMPORT).length,
    'unexpected number of missing import errors',
  );
}

// Prove that the reference did what the case intends. Without this, two
// identical but irrelevant failures would count as parity.
function checkIntent(testCase, reference) {
  const { output } = reference;
  const diagnostics = output.errors ?? [];
  const severities = new Set(diagnostics.map(({ severity }) => severity));
  const outcome = severities.has('error')
    ? 'error'
    : severities.has('warning')
      ? 'warning'
      : 'clean';

  checkDiagnostics(testCase, diagnostics);
  assert.equal(outcome, testCase.outcome, 'unexpected reference outcome');

  if (outcome === 'error') {
    const compiled = Object.values(output.contracts ?? {})
      .flatMap((contracts) => Object.values(contracts))
      .some((artifact) => artifact.evm?.bytecode?.object);
    assert.ok(!compiled, 'failed compilation produced bytecode');
  } else {
    if (outcome === 'clean') assert.equal(diagnostics.length, 0, 'expected no diagnostics');
    assert.ok(testCase.bytecode?.length > 0, 'fixture must name a contract with bytecode');
    for (const [file, contract] of testCase.bytecode) {
      const evm = output.contracts?.[file]?.[contract]?.evm;
      for (const kind of ['bytecode', 'deployedBytecode']) {
        const object = (evm?.[kind]?.object ?? '').replaceAll(/__\$[0-9a-f]{34}\$__/g, '');
        assert.match(object.slice(0, 64), /^[0-9a-f]+$/, `${contract} has no valid ${kind}`);
        assert.ok(!/[^0-9a-f]/.test(object), `${contract} has malformed ${kind}`);
      }
    }
  }
  testCase.check?.(reference);
  return diagnostics;
}

function runDriver(driver, compiler, input) {
  const result = spawnSync(driver, ['--solc-js', compiler], {
    input,
    encoding: 'utf8',
    timeout: 20_000,
    maxBuffer: 32 * 1024 * 1024,
  });
  if (result.error) throw new Error(`driver did not complete: ${clip(result.error.message)}`);
  assert.equal(
    result.status,
    0,
    `driver status ${result.status}, signal ${result.signal}, stderr: ${clip(result.stderr)}`,
  );
  assert.ok(result.stderr === '', `driver wrote to stderr: ${clip(result.stderr)}`);
  return result.stdout;
}

// Return the first differing JSON path so large artifacts never reach the log.
function firstDifference(actual, expected, path = '$') {
  if (isDeepStrictEqual(actual, expected)) return null;
  const isContainer = (value) => value !== null && typeof value === 'object';
  if (
    isContainer(actual) &&
    isContainer(expected) &&
    Array.isArray(actual) === Array.isArray(expected)
  ) {
    for (const key of new Set([...Object.keys(expected), ...Object.keys(actual)])) {
      const difference = firstDifference(
        actual[key],
        expected[key],
        `${path}[${JSON.stringify(key)}]`,
      );
      if (difference) return difference;
    }
  }
  return `${path}: driver ${clip(actual)}; reference ${clip(expected)}`;
}

const withoutFinalNewline = (text) => (text.endsWith('\n') ? text.slice(0, -1) : text);

function checkParity(actualText, reference) {
  const actual = parseOutput(actualText, 'driver output');
  const difference = firstDifference(actual, reference.output);
  assert.ok(difference === null, `JSON differs at ${difference}`);

  // Equal values can still differ in key order, whitespace or escaping.
  const actualRaw = withoutFinalNewline(actualText);
  const expectedRaw = withoutFinalNewline(reference.text);
  if (actualRaw === expectedRaw) return;
  let index = 0;
  while (actualRaw[index] === expectedRaw[index]) index += 1;
  const excerpt = (text) => JSON.stringify(text.slice(Math.max(0, index - 30), index + 50));
  assert.fail(
    `raw output differs at character ${index}: ` +
      `driver ${excerpt(actualRaw)}; reference ${excerpt(expectedRaw)}`,
  );
}

function runRequest(testCase, optimized, driver, compiler) {
  const input = makeInput(testCase.sources, optimized);
  const text = solc.compile(input);
  const reference = { input, text, output: parseOutput(text, 'reference output') };
  const diagnostics = checkIntent(testCase, reference);
  checkParity(runDriver(driver, compiler, input), reference);
  return { diagnostics, output: reference.output };
}

function main() {
  const [driver, compiler] = process.argv.slice(2);
  if (![driver, compiler].every((path) => path && isAbsolute(path))) {
    console.error('usage: node tests/compare.mjs /abs/path/to/driver /abs/path/to/solc');
    process.exitCode = 2;
    return;
  }
  assert.match(solc.version(), /^0\.8\.39\+/, 'solc-js 0.8.39 is required');
  assert.ok(CASES.length >= 16, 'at least 16 cases are required per optimizer mode');

  const total = CASES.length * 2;
  const outcomes = { clean: 0, warning: 0, error: 0 };
  const severities = { error: 0, warning: 0, info: 0 };
  const failures = [];
  let attempted = 0;
  let passed = 0;

  // Stop early when the driver is broadly broken; each hang costs 20 seconds.
  for (const testCase of CASES) {
    const runtimeSizes = [];
    for (const optimized of [false, true]) {
      if (failures.length >= MAX_FAILURES) break;
      attempted += 1;
      try {
        const { diagnostics, output } = runRequest(testCase, optimized, driver, compiler);
        if (testCase.optimizerShrinks) {
          const [file, contract] = testCase.bytecode[0];
          runtimeSizes.push(
            output.contracts[file][contract].evm.deployedBytecode.object.length,
          );
          // Confirm that the two modes exercise different code generation.
          if (runtimeSizes.length === 2) {
            assert.ok(runtimeSizes[1] < runtimeSizes[0], 'optimizer did not reduce code size');
          }
        }
        passed += 1;
        outcomes[testCase.outcome] += 1;
        for (const { severity } of diagnostics) severities[severity] += 1;
      } catch (cause) {
        const mode = optimized ? 'on' : 'off';
        failures.push(`${testCase.name} [optimizer ${mode}]: ${clip(cause.message, 700)}`);
      }
    }
  }

  for (const failure of failures) console.error(`FAIL ${failure}`);
  if (attempted < total) {
    console.error(`Stopped after ${failures.length} failures; ${total - attempted} not run.`);
  }
  console.log(
    `${CASES.length} cases in two optimizer modes, ` +
      `${outcomes.clean} clean, ${outcomes.warning} warned, ${outcomes.error} with errors. ` +
      `${severities.warning} warnings, ${severities.error} errors, ${severities.info} infos.`,
  );
  console.log(`${failures.length === 0 ? 'PASS' : 'FAIL'} ${passed}/${total} requests`);
  if (failures.length > 0) process.exitCode = 1;
}

main();
