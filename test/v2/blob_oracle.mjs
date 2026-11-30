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
