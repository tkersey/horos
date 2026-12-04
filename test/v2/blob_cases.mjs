// Copyright (c) 2026 Boundary contributors. MIT license.
import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";
import { parseExactJson } from "../../tools/v2/exact_json.mjs";
import { sliceAs, span } from "./blob_oracle.mjs";

const hex = (text) => Uint8Array.from(text.match(/../g) ?? [], (pair) => parseInt(pair, 16));
const lines = (await readFile(process.argv[2], "utf8")).split("\n").filter(Boolean);
const lengths = new Set(), classLengths = new Set(), outcomes = new Map();
const count = (key) => outcomes.set(key, (outcomes.get(key) ?? 0) + 1);
let data;
for (const line of lines) {
  const record = parseExactJson(line);
  if ("blob" in record) {
    data = hex(record.blob);
    lengths.add(data.length);
  } else if ("utf8" in record) {
    data = hex(record.utf8);
    const expected = record.valid ? "valid" : "invalid_utf8";
    const oracle = sliceAs("text", data, 0n, BigInt(data.length));
    assert.equal(record.result, expected, `kernel: ${line}`);
    assert.equal(oracle.fault ?? "valid", expected, `oracle: ${line}`);
    count(`utf8 ${expected}`);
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
  } else if ("span" in record) {
    const [start, limit, cls] = record.span.map((item, index) => index < 2 ? BigInt(item) : hex(item));
    const expected = span(data, start, limit, cls);
    assert.equal(BigInt(record.result), expected, line.slice(0, 200));
    const end = limit < BigInt(data.length) ? limit : BigInt(data.length);
    classLengths.add(cls.length);
    count(start >= end ? "span empty" : expected < end ? "span stops" : "span reaches end");
  } else throw new Error(`unknown blob case: ${line.slice(0, 200)}`);
}
assert.deepEqual([...lengths], [0, 1, 7, 8, 9, 64, 16384]);
assert.deepEqual([...classLengths], [0, 1, 16, 31, 32, 33]);
for (const key of ["utf8 valid", "utf8 invalid_utf8", "slice bytes", "slice capacity_exceeded", "slice invalid_utf8", "span empty", "span stops", "span reaches end"]) {
  assert.ok(outcomes.get(key) > 0, key);
}
assert.equal(outcomes.get("utf8 valid"), 13);
assert.equal(outcomes.get("utf8 invalid_utf8"), 25);
console.log(`blob kernel agrees with the JS oracle: ${JSON.stringify(Object.fromEntries(outcomes))}`);
