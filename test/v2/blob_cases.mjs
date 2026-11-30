// Copyright (c) 2026 Boundary contributors. MIT license.
import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";
import { parseExactJson } from "../../tools/v2/exact_json.mjs";
import { sliceAs } from "./blob_oracle.mjs";

const hex = (text) => Uint8Array.from(text.match(/../g) ?? [], (pair) => parseInt(pair, 16));
const lines = (await readFile(process.argv[2], "utf8")).split("\n").filter(Boolean);
const lengths = new Set(), outcomes = new Map();
const count = (key) => outcomes.set(key, (outcomes.get(key) ?? 0) + 1);
let data;
for (const line of lines) {
  const record = parseExactJson(line);
  if ("blob" in record) {
    data = hex(record.blob);
    lengths.add(data.length);
  } else if ("slice" in record) {
    const [target, start, end] = record.slice.map((item, index) => index ? BigInt(item) : item);
    const expected = sliceAs(target, data, start, end);
    if (expected.fault) {
      assert.equal(record.result, expected.fault, line.slice(0, 200));
      count(`slice ${expected.fault}`);
    } else {
      assert.equal(BigInt(record.result.at), start, line.slice(0, 200));
      assert.equal(BigInt(record.result.length), BigInt(expected.bytes.length), line.slice(0, 200));
      count("slice bytes");
    }
  } else throw new Error(`unknown blob case: ${line.slice(0, 200)}`);
}
assert.deepEqual([...lengths], [0, 1, 7, 8, 9, 64, 16384]);
for (const key of ["slice bytes", "slice capacity_exceeded", "slice invalid_utf8"]) {
  assert.ok(outcomes.get(key) > 0, key);
}
console.log(`blob kernel agrees with the JS oracle: ${JSON.stringify(Object.fromEntries(outcomes))}`);
