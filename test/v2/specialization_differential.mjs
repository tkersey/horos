// Copyright (c) 2026 Boundary contributors. MIT license.
import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";
import { parseExactJson } from "../../tools/v2/exact_json.mjs";
import { execute } from "./source_oracle.mjs";

const word = (value) => Array.from({ length: 8 }, (_, i) => Number((BigInt(value) >> BigInt(8 * i)) & 255n));
const pairs = parseExactJson(await readFile(process.argv[2]));
const expectedVariants = { dynamic_bound: 1, known_bound: 5, callee_control: 8, carried: 1, mutual: 1, known_table: 5 };
const bounds = [0n, 1n, 2n, 3n, 4n, 5n, 7n, 8n, 9n, 16n, 33n, 100n];
const starts = [0n, 1n, 41n, (1n << 64n) - 1n, (1n << 64n) - 200n];
assert.equal(pairs.length, Object.keys(expectedVariants).length);
let compared = 0;
for (const pair of pairs) {
  assert.equal(pair.variants, expectedVariants[pair.loop], `${pair.loop} variants`);
  for (const start of starts) for (const bound of bounds) {
    const input = [...word(start), ...word(bound)];
    const original = execute(pair.original, input);
    const specialized = execute(pair.specialized, input);
    assert.deepEqual(specialized, original, `${pair.loop} start ${start} bound ${bound}`);
    compared++;
  }
}
console.log(`specialization differential: ${pairs.length} loops, ${compared} executions agree`);
