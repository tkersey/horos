import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import { readdir, readFile } from "node:fs/promises";
import { join } from "node:path";

const [probePath, fixtureDir] = process.argv.slice(2);
const module = new WebAssembly.Module(await readFile(probePath));
assert.deepEqual(WebAssembly.Module.imports(module), []);
// Independent scalar terminal and mid-instruction activation grammar witnesses.
const cases = [
  [4, 0, 0, 0, 1, 0, 0, 1, 23, 0, 0, 0, ...Array(8).fill(0), ...Array(7).fill(0)],
  [0, 1, 0, 0, 0, 0, 0, // active; current node 0; other roots absent
    1, 0, 0, 0, 0, 0, // one control: tag, block, parent, evidence, region
    1, 3, 0, 1, 8, 0, 0, 42, ...Array(7).fill(0), 0, 0],
];
for (const fields of cases) {
  const body = new Uint8Array([...Array(32).fill(0), ...fields]);
  const bytes = new Uint8Array(20 + body.length);
  bytes.set(new TextEncoder().encode("ABL_PST3"));
  const header = new DataView(bytes.buffer);
  header.setUint16(8, 3, true);
  header.setBigUint64(12, BigInt(body.length), true);
  bytes.set(body, 20);
  const { exports } = new WebAssembly.Instance(module, {});
  assert.ok(!(exports.memory.buffer instanceof SharedArrayBuffer));
  const input = new Uint8Array(exports.memory.buffer, exports.compact_input_ptr(), bytes.length);
  input.set(bytes);
  const length = exports.state_encode(bytes.length);
  assert.equal(length, bytes.length);
  assert.deepEqual(new Uint8Array(exports.memory.buffer, exports.compact_output_ptr(), length), bytes);
  input[10] = 1;
  assert.equal(exports.state_encode(bytes.length), 0);
}
console.log("PST3 wasm32 golden re-encoding and malformed framing: 2 cases passed");

const { exports } = new WebAssembly.Instance(module, {});
const memory = exports.memory.buffer;
let count = 0;
for (const entry of await readdir(fixtureDir, { withFileTypes: true })) {
  if (!entry.isFile() || !entry.name.endsWith(".pst3")) continue;
  const bytes = await readFile(join(fixtureDir, entry.name));
  const expected = createHash("sha256")
    .update("boundary.pending-state/v3\0").update(bytes).digest();
  const output = Buffer.from(memory, exports.compact_output_ptr(), bytes.length);
  const digest = Buffer.from(memory, exports.state_digest_ptr(), expected.length);
  const sentinel = Buffer.alloc(bytes.length, 0xa5);
  Buffer.from(memory, exports.compact_input_ptr(), bytes.length).set(bytes);
  for (const capacity of [bytes.length, bytes.length - 1, 0]) {
    output.set(sentinel);
    digest.fill(0);
    const label = `${entry.name} capacity=${capacity}`;
    const retain = capacity === bytes.length;
    assert.equal(exports.state_allocate_if_granted(bytes.length, capacity), retain ? 2 : 1, label);
    assert.deepEqual(output, retain ? bytes : sentinel, label);
    assert.deepEqual(digest, expected, label);
  }
  count++;
}
assert.ok(count > 0);
console.log(`PST3 wasm32 optional output and independent digest: ${count} fixtures passed`);
