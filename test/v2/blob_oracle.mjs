// Copyright (c) 2026 Boundary contributors. MIT license.
const kindOf = (schema) => typeof schema === "string" ? schema : Object.keys(schema)[0];
const utf8 = new TextDecoder("utf-8", { fatal: true, ignoreBOM: true });

export function sliceAs(target, data, start, end) {
  const kind = kindOf(target), shape = target[kind];
  if (start > end || end > BigInt(data.length)) return { fault: "capacity_exceeded" };
  const length = end - start;
  if (kind.startsWith("bounded_") && length > BigInt(shape)) return { fault: "capacity_exceeded" };
  if (kind === "array" && length !== BigInt(shape.length)) return { fault: "capacity_exceeded" };
  const bytes = data.slice(Number(start), Number(end));
  if (kind === "text" || kind === "bounded_text") {
    try { utf8.decode(bytes); } catch { return { fault: "invalid_utf8" }; }
  }
  return { bytes };
}

export function span(data, start, limit, cls) {
  const end = limit < BigInt(data.length) ? limit : BigInt(data.length);
  if (start >= end) return start;
  for (let index = Number(start); index < Number(end); index++) {
    const byte = data[index];
    if (!((byte >> 3) < cls.length && (cls[byte >> 3] >> (byte & 7)) & 1)) return BigInt(index);
  }
  return end;
}
