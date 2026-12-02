#!/usr/bin/env bun
// Runs every test under tests/evm/ on the EVM backend, here, in one
// process: each is checked, compiled to EVM bytecode and run on the
// built-in EVM with its path as its one arg (as `bend t.bend --evm` would),
// and passes when it prints its `#|` lines. The same files run on the
// interpreter, C and JS in the test gate, so the lanes agree.
//
// A contract (a run, no main) passes when it builds within EIP-170's size.
//
// `bun gates/evm.ts <file.bend>...` runs those files instead, and prints
// each one's verdict and gas.

import * as fs from "node:fs";
import * as path from "node:path";

import * as Bend from "../bend2/bend.ts";
import * as Evm from "../bend2/evm.ts";
import * as lib from "./_lib";

const DIR = path.join(lib.ROOT, "tests", "evm");

async function run(file: string): Promise<[boolean, string]> {
  const src = fs.readFileSync(file, "utf8");
  const want = src.split("\n").filter((l) => l.startsWith("#|"))
    .map((l) => l.slice(2)).join("\n");
  const book = Bend.book_nil();
  let got: string;
  let gas = 0;
  try {
    await Bend.book_load(book, file, "", new Map());
    Bend.book_valid(book);
    if (Evm.evm_contract(book)) {
      // a contract builds: its deploy code, and its code within EIP-170's
      // 24576 bytes, or the budget its file states ("# code budget: N
      // bytes", for a chain that allows more); testnet runs check what it does
      const code = Evm.evm_compile(book);
      Evm.evm_deploy(book);
      const budget = Number(/^# code budget: (\d+) bytes/m.exec(src)?.[1] ?? 24576);
      const ok = code.length <= budget;
      return [ok, (ok ? "" : "past its budget (" + String(budget) + "): ") + "contract, "
        + String(code.length) + " bytes"];
    }
    const r = Evm.evm_run(book, [file]);
    gas = r.gas;
    got = (r.out + r.err + (r.code === 0 ? "" : "exit " + String(r.code)))
      .replace(/\n$/, "");
  } catch (e) {
    got = e && typeof e === "object" && "$" in e && e.$ === "Err"
      ? Bend.err_show(e as Bend.Err) : String(e);
  }
  const ok = got === want;
  return [ok, ok ? "gas " + String(gas)
    : "want:\n" + want + "\ngot:\n" + got];
}

const args = process.argv.slice(2).filter((a) => a !== "--gate");
// a file with neither main nor run is a contract's part, built with it
const files = args.length > 0 ? args : fs.readdirSync(DIR)
  .filter((f) => f.endsWith(".bend")).sort().map((f) => path.join(DIR, f))
  .filter((f) => /^def (main|run)\(/m.test(fs.readFileSync(f, "utf8")));
let pass = 0;
for (const file of files) {
  const [ok, say] = await run(file);
  pass += ok ? 1 : 0;
  if (!ok || !lib.GATE) {
    console.log((ok ? "PASS " : "FAIL ") + path.relative(lib.ROOT, file)
      + (ok ? " (" + say + ")" : "\n" + say));
  }
}
lib.verdict(pass, files.length);
