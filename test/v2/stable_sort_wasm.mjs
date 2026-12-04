import { readFile } from "node:fs/promises";
import { WASI } from "node:wasi";

const wasi = new WASI({ version: "preview1", args: [process.argv[2]] });
const { instance } = await WebAssembly.instantiate(
  await readFile(process.argv[2]), wasi.getImportObject(),
);
process.exitCode = wasi.start(instance);
