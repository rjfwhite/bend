// Evm
// ===
//
// Compiles a checked Book to EVM bytecode, and runs it on a small built-in
// EVM (`bend <file.bend> --evm`, or `-o <out>.evm` for the bytecode as hex).
//
// The program is one contract: a call runs main. Its calldata is IO.args
// (NUL-separated UTF-8). An IO main RETURNs what IO.print and IO.write
// wrote (UTF-8); an IO.print_err line is a LOG0; IO.now is the block's
// time in ms plus what IO.sleep slept (no time passes in a call);
// IO.random_u32 is a xorshift seeded by the block's PREVRANDAO (no
// secret); other effects do not compile. A Halt, or
// an Exit of a nonzero code, REVERTs with Halt(uint256 code, bytes output,
// string message), so the output survives; a fault (a Nat past 2^256, an
// Array past depth 31) REVERTs with Error(string). A pure main RETURNs
// memory, its root at R0, which evm_decode reads back by main's type. F32
// has no EVM form (its ops are host natives).
//
// A book with run and no main is a contract (see bend2/evm.bend): a call
// runs run, and its deploy code (evm_deploy) runs init, which reads its
// args from past the code (TAIL) and returns run's code, kept in its data.
// The library's foreign defs are the EVM's effects, compiled inline, and
// its words (and, keccak2, sel...) the EVM's ops.
//
// Passes, to keep the code small (a byte of contract costs gas to deploy):
// a lambda's param used once takes its arg's term (evaluated where, and if,
// it is used), as does a param a match passes to the one arm that uses it;
// a small def that calls few others is inlined (the library's always, so a
// signature reaches Evm.sel as its literal); a def answering base IO takes
// its R and k (eta), so IO.bind inlines into straight-line code; a call of
// such a def whose continuation is a lambda runs in direct style (it
// answers Emit{x}, and the lambda runs here on x), sound as no code past
// Base builds or reads an IO.OP, and so does a match whose arms share an
// IO.bind's continuation (it runs once, after them); a match loads only
// the fields its arm reads, and one read twice at most from the node where
// it is used. Then the peephole passes: a slot loaded once
// keeps its value on the stack from its store, where straight code allows;
// temporaries whose spans do not meet share a slot, the busiest the lowest;
// a jump to the next instruction goes; and a call's frame head, a
// function's entry check and the Emit continuation are shared code or a
// constant; a pushed value popped at once, a store no load reads, code
// past an unconditional end, a hop through a jump and a label no jump names
// all go. At a join, an arm that hands its value on jumps straight to the
// continuation; arithmetic on constants folds; a Bool match is one JUMPI;
// a return and a revert are shared code. A def no call path leads back to
// (closures' code counted as calling what any closure calls) gets a static
// frame at a fixed address, its slots PUSH2 addr MLOAD, its dynamic callees'
// frames at the global TOP it keeps. $BEND_EVM_{INLINE,SUBST,ETA,DIRECT,
// PEEP,STATIC} turn them off.
//
// Values are 256-bit words. Base's Nat, U32, Char and Bool are immediate;
// a nullary constructor is its tag; any other constructor is a heap node
// [tag, fields...], and a closure [code, captures...]. Tags sit under
// MIN_HEAP, so a match tells a tag from a node by its size. Types, proofs
// and every argument a callee's type marks erased compile to 0, unrun.
//
// Calls never use the EVM stack across a call (it holds 1024 words): every
// intermediate result lands in a slot of its function's frame, on a memory
// stack; a frame is [caller FP, return pc, its segment's end, params,
// slots], and a call in tail position reuses its frame. The stack is a chain
// of segments of SEG words: at each entry a function checks that its frame
// and its calls' heads fit its segment, else it moves its head and params
// to the next segment (made on the heap the first time, then reused), so a
// recursion is as deep as gas allows. Memory is the registers, a global
// word per string literal (built once), the first segment, then the heap,
// which grows up and is never freed.

import * as fs from "node:fs";

import * as Bend from "./bend.ts";

type HTerm = Bend.HTerm;
type Name = Bend.Name;
type Of<K> = Extract<HTerm, { $: K }>;

// Constants
// =========

const M_FP = 0x00;
const M_HP = 0x20;
const M_OUT = 0x40;
const M_REG = 0x60; // twelve scratch words for the runtime routines
const M_CHR = 0x1e0; // a code copy's landing word

const GLOBALS = 0x200;
const SEG_MIN = 1024;

// every heap address is past MIN_HEAP and every tag under it
const MIN_HEAP = GLOBALS + 32 * SEG_MIN;

const U32_MASK = 0xffffffffn;
const PROBE_BASE = 1 << 30;

const OP = {
  STOP: 0x00, ADD: 0x01, MUL: 0x02, SUB: 0x03, DIV: 0x04, MOD: 0x06, EXP: 0x0a,
  LT: 0x10, GT: 0x11, EQ: 0x14, ISZERO: 0x15, AND: 0x16, OR: 0x17, XOR: 0x18,
  NOT: 0x19, SHL: 0x1b, SHR: 0x1c, CALLDATALOAD: 0x35, CALLDATASIZE: 0x36,
  CODECOPY: 0x39, TIMESTAMP: 0x42, PREVRANDAO: 0x44, POP: 0x50, MLOAD: 0x51,
  MSTORE: 0x52, MSTORE8: 0x53, JUMP: 0x56, JUMPI: 0x57, JUMPDEST: 0x5b,
  PUSH0: 0x5f, DUP1: 0x80, DUP2: 0x81, DUP3: 0x82, DUP4: 0x83, SWAP1: 0x90, SWAP2: 0x91,
  LOG0: 0xa0, RETURN: 0xf3, REVERT: 0xfd, INVALID: 0xfe,
  KECCAK256: 0x20, ADDRESS: 0x30, BALANCE: 0x31, ORIGIN: 0x32, CALLER: 0x33,
  CALLVALUE: 0x34, EXTCODESIZE: 0x3b, RETURNDATASIZE: 0x3d,
  RETURNDATACOPY: 0x3e, NUMBER: 0x43, CHAINID: 0x46, SELFBALANCE: 0x47,
  SLOAD: 0x54, SSTORE: 0x55, GAS: 0x5a, TLOAD: 0x5c, TSTORE: 0x5d,
  CALL: 0xf1, STATICCALL: 0xfa, CODESIZE: 0x38, SWAP3: 0x92,
};

// the type formers and proofs: they compile to 0
const ERASED = new Set(["Typ", "All", "ADT", "Eql", "Rfl", "Qnt", "Qua", "Min"]);

// Asm
// ===

// A label is a JUMPDEST; a ref pushes its pc (or a data offset's) in a fixed
// width; a lazy push is a number known once every function is compiled.

type Item =
  | { k: "op"; o: number }
  | { k: "push"; v: bigint }
  | { k: "lazy"; f: () => bigint }
  | { k: "ref"; l: string; add: number }
  | { k: "label"; l: string }
  // a frame slot's load or store (PUSH0 MLOAD PUSH 32s ADD MLOAD/MSTORE),
  // and the start of a function's code, for the peephole pass
  | { k: "ld"; s: number }
  | { k: "st"; s: number }
  | { k: "fn"; f: Fn }
  | { k: "kemit"; g: Gen };

class Asm {
  items: Item[] = [];
  data: number[] = [];
  n = 0;
  // each label's pc, once assembled
  at = new Map<string, number>();
  // the generator, for its static frames' addresses
  owner: unknown;

  op(...os: number[]): void {
    for (const o of os) {
      this.items.push({ k: "op", o });
    }
  }

  push(v: bigint | number): void {
    this.items.push({ k: "push", v: BigInt.asUintN(256, BigInt(v)) });
  }

  lazy(f: () => bigint): void {
    this.items.push({ k: "lazy", f });
  }

  ref(l: string, add = 0): void {
    this.items.push({ k: "ref", l, add });
  }

  label(l: string): void {
    this.items.push({ k: "label", l });
  }

  // per function: a slot loaded once, its load after its store in straight
  // code that leaves the stack below it alone, keeps its value on the stack
  // (the store and the load go); pairs nest, never cross
  stack_temps(): void {
    const drop = new Set<number>();
    let start = 0;
    const scan = (end: number) => {
      const loads = new Map<number, number>();
      for (let i = start; i < end; i++) {
        const it = this.items[i];
        if (it.k === "ld") {
          loads.set(it.s, (loads.get(it.s) ?? 0) + 1);
        }
      }
      const pairs: [number, number][] = [];
      for (let i = start; i < end; i++) {
        const it = this.items[i];
        if (it.k !== "st" || loads.get(it.s) !== 1) {
          continue;
        }
        let depth = 0;
        for (let j = i + 1; j < end; j++) {
          const x = this.items[j];
          if (x.k === "ld" && x.s === it.s) {
            if (depth === 0 && pairs.every(([a, b]) => b < i || (a < i && j < b) || (i < a && b < j))) {
              pairs.push([i, j]);
              drop.add(i);
              drop.add(j);
            }
            break;
          }
          const e = stack_effect(x);
          if (e === null || (x.k === "st" && x.s === it.s) || e[0] > depth) {
            break;
          }
          depth += e[1];
        }
      }
    };
    this.items.forEach((it, i) => {
      if (it.k === "fn") {
        scan(i);
        start = i;
      }
    });
    scan(this.items.length);
    this.items = this.items.filter((_, i) => !drop.has(i));
  }

  // per function: a store then a load of its slot keeps the value on the
  // stack (DUP1), and drops the store and the load if no other load reads
  // the slot (a frame's slots are read only by its own code's loads)
  peephole(): void {
    this.dead_stores();
    const out: Item[] = [];
    let start = 0;
    const flush = (end: number) => {
      const fn = this.items.slice(start, end);
      const loads = new Map<number, number>();
      for (const it of fn) {
        if (it.k === "ld") {
          loads.set(it.s, (loads.get(it.s) ?? 0) + 1);
        }
      }
      for (let i = 0; i < fn.length; i++) {
        const it = fn[i];
        const nx = fn[i + 1];
        if (it.k === "st" && nx?.k === "ld" && nx.s === it.s) {
          if (loads.get(it.s) === 1) {
            i++;
            continue;
          }
          out.push({ k: "op", o: OP.DUP1 }, it);
          i++;
          continue;
        }
        out.push(it);
      }
    };
    this.items.forEach((it, i) => {
      if (it.k === "fn") {
        flush(i);
        start = i;
      }
    });
    flush(this.items.length);
    this.items = out;
    this.stack_temps();
    const xs = this.items;
    this.items = xs.filter((it, i) => !(it.k === "ref" && xs[i + 1]?.k === "op"
      && (xs[i + 1] as { o: number }).o === OP.JUMP && xs[i + 2]?.k === "label"
      && (xs[i + 2] as { l: string }).l === it.l)
      && !(it.k === "op" && it.o === OP.JUMP && xs[i - 1]?.k === "ref" && xs[i + 1]?.k === "label"
      && (xs[i + 1] as { l: string }).l === (xs[i - 1] as { l: string }).l));
    this.pack();
    this.tidy();
  }

  // a push or DUP1 then POP goes; code past an unconditional end (a jump,
  // a return, a revert, a stop) until the next label goes; a jump to a label
  // that only jumps on goes straight there; a label no ref names goes
  // a store no load of its function reads is a POP (before the slots are
  // shared, while each temporary has its own)
  dead_stores(): void {
    let fstart = 0;
    const dead = (end: number) => {
      const read = new Set<number>();
      for (let i = fstart; i < end; i++) {
        const it = this.items[i];
        if (it.k === "ld") {
          read.add(it.s);
        }
      }
      for (let i = fstart; i < end; i++) {
        const it = this.items[i];
        if (it.k === "st" && !read.has(it.s) && it.s >= 3) {
          this.items[i] = { k: "op", o: OP.POP };
        }
      }
    };
    this.items.forEach((it, i) => {
      if (it.k === "fn") {
        dead(i);
        fstart = i;
      }
    });
    dead(this.items.length);
  }

  tidy(): void {
    const ends = new Set<number>([OP.JUMP, OP.RETURN, OP.REVERT, OP.STOP, OP.INVALID]);
    for (let round = 0; round < 4; round++) {
      this.dead_stores();
      let xs = this.items.filter((it, i, all) => !(it.k === "ref" && all[i + 1]?.k === "op"
        && (all[i + 1] as { o: number }).o === OP.JUMP && all[i + 2]?.k === "label"
        && (all[i + 2] as { l: string }).l === it.l)
        && !(it.k === "op" && it.o === OP.JUMP && all[i - 1]?.k === "ref" && all[i + 1]?.k === "label"
        && (all[i + 1] as { l: string }).l === (all[i - 1] as { l: string }).l));
      const out: Item[] = [];
      for (let i = 0; i < xs.length; i++) {
        const it = xs[i];
        const nx = xs[i + 1];
        if (nx?.k === "op" && nx.o === OP.POP && (it.k === "push" || it.k === "ref"
          || (it.k === "op" && (it.o === OP.DUP1 || it.o === OP.PUSH0)))) {
          i++;
          continue;
        }
        out.push(it);
        if (it.k === "op" && ends.has(it.o)) {
          while (i + 1 < xs.length && xs[i + 1].k !== "label" && xs[i + 1].k !== "fn" && xs[i + 1].k !== "kemit") {
            i++;
          }
        }
      }
      xs = out;
      // a label whose code is "ref M; JUMP" forwards to M
      const fwd = new Map<string, string>();
      xs.forEach((it, i) => {
        const a = xs[i + 1];
        const b = xs[i + 2];
        if (it.k === "label" && a?.k === "ref" && a.add === 0 && b?.k === "op" && b.o === OP.JUMP && a.l !== it.l) {
          fwd.set(it.l, a.l);
        }
      });
      const to = (l: string) => {
        for (let n = 0; n < 16 && fwd.has(l); n++) {
          l = fwd.get(l) as string;
        }
        return l;
      };
      xs = xs.map((it, i) => it.k === "ref" && it.add === 0 && xs[i + 1]?.k === "op"
        && ((xs[i + 1] as { o: number }).o === OP.JUMP || (xs[i + 1] as { o: number }).o === OP.JUMPI)
        ? { k: "ref", l: to(it.l), add: 0 } : it);
      const used = new Set<string>(["DATA", "TAIL", "END", "ENTRY", "RET"]);
      for (const it of xs) {
        if (it.k === "ref") {
          used.add(it.l);
        } else if (it.k === "kemit" && it.g.kemit_label !== undefined) {
          used.add(it.g.kemit_label);
        }
      }
      this.items = xs.filter((it) => it.k !== "label" || used.has(it.l) || it.l in ROUTINES);
    }
  }

  // per function: a temporary slot lives from its first access to its last
  // (code only jumps forward, but for a tail call, which starts the frame
  // anew), so temporaries whose spans do not meet share a slot; the params
  // keep theirs. Smaller frames take shorter offsets (PUSH1 under slot 8).
  pack(): void {
    let fn: Fn | undefined;
    let start = 0;
    const done = (end: number) => {
      if (fn === undefined) {
        return;
      }
      const fixed = 3 + fn.params;
      const span = new Map<number, [number, number]>();
      for (let i = start; i < end; i++) {
        const it = this.items[i];
        if ((it.k === "ld" || it.k === "st") && it.s >= fixed) {
          const sp = span.get(it.s);
          span.set(it.s, sp === undefined ? [i, i] : [sp[0], i]);
        }
      }
      const order = [...span.entries()].sort((x, y) => x[1][0] - y[1][0]);
      const free: number[] = [];
      const busy: [number, number][] = [];
      const to = new Map<number, number>();
      let next = fixed;
      for (const [s, [from, until]] of order) {
        busy.sort((x, y) => x[0] - y[0]);
        while (busy.length > 0 && busy[0][0] < from) {
          free.push((busy.shift() as [number, number])[1]);
        }
        free.sort((x, y) => x - y);
        const n = free.length > 0 ? free.shift() as number : next++;
        to.set(s, n);
        busy.push([until, n]);
      }
      // the most used shared slots take the lowest numbers
      const hits = new Map<number, number>();
      for (let i = start; i < end; i++) {
        const it = this.items[i];
        if ((it.k === "ld" || it.k === "st") && to.has(it.s)) {
          const n = to.get(it.s) as number;
          hits.set(n, (hits.get(n) ?? 0) + 1);
        }
      }
      const rank = new Map([...hits.entries()].sort((x, y) => y[1] - x[1])
        .map(([n], i) => [n, fixed + i]));
      for (let i = start; i < end; i++) {
        const it = this.items[i];
        if ((it.k === "ld" || it.k === "st") && to.has(it.s)) {
          this.items[i] = { k: it.k, s: rank.get(to.get(it.s) as number) as number };
        }
      }
      fn.max = Math.max(fixed, next);
    };
    this.items.forEach((it, i) => {
      if (it.k === "fn") {
        done(i);
        fn = it.f;
        start = i;
      }
    });
    done(this.items.length);
  }

  fresh(tag: string): string {
    return tag + "#" + String(this.n++);
  }

  assemble(): Uint8Array {
    if (PEEP) {
      this.peephole();
    }
    let cur: Fn | undefined;
    this.items = this.items.flatMap((it): Item[] => it.k === "fn" ? ((cur = it.f), [])
      : (it.k === "ld" || it.k === "st") && cur?.stat ? ((f: Fn, s: number, o: number): Item[] =>
        [{ k: "lazy", f: () => (this.owner as Gen).static_addr(f) + BigInt(32 * s) }, { k: "op", o }])(
          cur, it.s, it.k === "ld" ? OP.MLOAD : OP.MSTORE)
      : it.k === "kemit"
      ? (it.g.kemit_label === undefined ? [] : [{ k: "ref", l: it.g.kemit_label, add: 0 },
        { k: "push", v: BigInt(it.g.glob("kemit")) }, { k: "op", o: OP.MSTORE }])
      : it.k === "ld" || it.k === "st" ? [{ k: "op", o: OP.PUSH0 }, { k: "op", o: OP.MLOAD },
        { k: "push", v: BigInt(32 * it.s) }, { k: "op", o: OP.ADD },
        { k: "op", o: it.k === "ld" ? OP.MLOAD : OP.MSTORE }]
      : [it]);
    const vals = this.items.map((it) => it.k === "lazy" ? it.f() : 0n);
    for (const w of [2, 3]) {
      const at = new Map<string, number>();
      let pc = 0;
      this.items.forEach((it, i) => {
        if (it.k === "label") {
          at.set(it.l, pc);
        }
        pc += item_size(it, vals[i], w);
      });
      at.set("DATA", pc);
      at.set("TAIL", pc + this.data.length);
      if (pc + this.data.length >= 1 << (8 * w)) {
        continue;
      }
      const out: number[] = [];
      this.items.forEach((it, i) => {
        switch (it.k) {
          case "op": out.push(it.o); break;
          case "label": out.push(OP.JUMPDEST); break;
          case "push": push_bytes(out, it.v); break;
          case "lazy": push_bytes(out, vals[i]); break;
          case "ref": {
            const p = at.get(it.l);
            if (p === undefined) {
              throw new Error("evm: no label " + it.l);
            }
            out.push(0x5f + w);
            for (let b = w - 1; b >= 0; b--) {
              out.push(((p + it.add) >> (8 * b)) & 0xff);
            }
          }
        }
      });
      this.at = at;
      return new Uint8Array([...out, ...this.data]);
    }
    throw new Error("evm: the program is past 16 MB of code");
  }
}

// the ops a constant folds through (undefined: leave it to run time)
const W = (1n << 256n) - 1n;
const FOLD: Record<string, (...xs: bigint[]) => bigint | undefined> = Object.setPrototypeOf({
  "Nat.add": (a: bigint, b: bigint) => a + b <= W ? a + b : undefined,
  "Nat.sub": (a: bigint, b: bigint) => a > b ? a - b : 0n,
  "Nat.mul": (a: bigint, b: bigint) => a * b <= W ? a * b : undefined,
  "Nat.div": (a: bigint, b: bigint) => b === 0n ? 0n : a / b,
  "Nat.mod": (a: bigint, b: bigint) => b === 0n ? a : a % b,
  "Nat.is_eq": (a: bigint, b: bigint) => a === b ? 1n : 0n,
  "Nat.is_ne": (a: bigint, b: bigint) => a !== b ? 1n : 0n,
  "Nat.is_lt": (a: bigint, b: bigint) => a < b ? 1n : 0n,
  "Nat.is_le": (a: bigint, b: bigint) => a <= b ? 1n : 0n,
  "Nat.is_gt": (a: bigint, b: bigint) => a > b ? 1n : 0n,
  "Nat.is_ge": (a: bigint, b: bigint) => a >= b ? 1n : 0n,
  "Bool.not": (a: bigint) => a === 0n ? 1n : 0n,
  "Bool.and": (a: bigint, b: bigint) => a & b,
  "Bool.or": (a: bigint, b: bigint) => a | b,
  "Evm.and": (a: bigint, b: bigint) => a & b,
  "Evm.or": (a: bigint, b: bigint) => a | b,
  "Evm.xor": (a: bigint, b: bigint) => a ^ b,
  "Evm.not": (a: bigint) => a ^ W,
  "Evm.shl": (a: bigint, n: bigint) => n >= 256n ? 0n : (a << n) & W,
  "Evm.shr": (a: bigint, n: bigint) => n >= 256n ? 0n : a >> n,
  "Evm.wadd": (a: bigint, b: bigint) => (a + b) & W,
  "Evm.wsub": (a: bigint, b: bigint) => (a - b) & W,
}, null);

// an item's reach into the stack below it and its net effect, or null for
// one past which code may not run straight on (a jump, a label)
function stack_effect(it: Item): [number, number] | null {
  switch (it.k) {
    case "push": case "lazy": case "ref": case "ld": return [0, 1];
    case "st": return [1, -1];
    case "op": {
      const o = it.o;
      if (o >= OP.DUP1 && o <= 0x8f) return [o - OP.DUP1 + 1, 1];
      if (o >= OP.SWAP1 && o <= 0x9f) return [o - OP.SWAP1 + 2, 0];
      const e = OP_EFFECT[o];
      return e === undefined ? null : e;
    }
    default: return null;
  }
}

// [pops, net] of the straight-line opcodes the compiler emits
const OP_EFFECT: Record<number, [number, number]> = {
  [OP.ADD]: [2, -1], [OP.MUL]: [2, -1], [OP.SUB]: [2, -1], [OP.DIV]: [2, -1],
  [OP.MOD]: [2, -1], [OP.EXP]: [2, -1], [OP.LT]: [2, -1], [OP.GT]: [2, -1],
  [OP.EQ]: [2, -1], [OP.ISZERO]: [1, 0], [OP.AND]: [2, -1], [OP.OR]: [2, -1],
  [OP.XOR]: [2, -1], [OP.NOT]: [1, 0], [OP.SHL]: [2, -1], [OP.SHR]: [2, -1],
  [OP.KECCAK256]: [2, -1], [OP.ADDRESS]: [0, 1], [OP.BALANCE]: [1, 0],
  [OP.ORIGIN]: [0, 1], [OP.CALLER]: [0, 1], [OP.CALLVALUE]: [0, 1],
  [OP.CALLDATALOAD]: [1, 0], [OP.CALLDATASIZE]: [0, 1], [OP.CODESIZE]: [0, 1],
  [OP.CODECOPY]: [3, -3], [OP.EXTCODESIZE]: [1, 0], [OP.RETURNDATASIZE]: [0, 1],
  [OP.RETURNDATACOPY]: [3, -3], [OP.TIMESTAMP]: [0, 1], [OP.NUMBER]: [0, 1],
  [OP.PREVRANDAO]: [0, 1], [OP.CHAINID]: [0, 1], [OP.SELFBALANCE]: [0, 1],
  [OP.POP]: [1, -1], [OP.MLOAD]: [1, 0], [OP.MSTORE]: [2, -2], [OP.MSTORE8]: [2, -2],
  [OP.SLOAD]: [1, 0], [OP.SSTORE]: [2, -2], [OP.GAS]: [0, 1], [OP.TLOAD]: [1, 0],
  [OP.TSTORE]: [2, -2], [OP.PUSH0]: [0, 1], [OP.CALL]: [7, -6], [OP.STATICCALL]: [6, -5],
};

function word_bytes(v: bigint): number[] {
  const bs: number[] = [];
  for (let x = v; x > 0n; x >>= 8n) {
    bs.unshift(Number(x & 0xffn));
  }
  return bs;
}

function item_size(it: Item, lazy: bigint, w: number): number {
  switch (it.k) {
    case "op": case "label": return 1;
    case "push": return 1 + word_bytes(it.v).length;
    case "lazy": return 1 + word_bytes(lazy).length;
    case "ref": return 1 + w;
    default: return 0;
  }
}

function push_bytes(out: number[], v: bigint): void {
  const v2 = BigInt.asUintN(256, v);
  const bs = word_bytes(v2);
  out.push(bs.length === 0 ? OP.PUSH0 : 0x5f + bs.length, ...bs);
}

// Gen
// ===

// a value: in a frame slot, a constant, or a field of the (immutable) node
// an operand holds, read where it is used
type Opnd = { s: number } | { v: bigint } | { node: Opnd; off: number };

type Dest = { tail: true } | { tail: false; s: number };

// a function's frame: its slots (max, the head's three among them), and
// the most args of a call it makes (out) or tail-calls (tail)
type Fn = { label: string; nslots: number; max: number; out: number;
  tail: number; env: Map<number, Opnd>; inlined: number; params: number;
  // a static frame: at a fixed address (the function is never active twice)
  stat: boolean; key: string };

type Job =
  | { $: "def"; k: Name; label: string }
  | { $: "pap"; k: Name; label: string; m: number; n: number }
  | { $: "lam"; label: string; caps: number[]; imms: [number, bigint][];
      p: Of<"Var">; body: HTerm };

type Intrinsic = { n: number; emit: (g: Gen) => void };

type Mode = "pure" | "io" | "run" | "init";

export class Gen {
  book: Bend.Book;
  asm = new Asm();
  tags = new Map<Name, number>();
  shape = new Map<Name, { null: boolean; full: boolean }>();
  defs = new Map<Name, string>();
  jobs: Job[] = [];
  f!: Fn;
  probes = PROBE_BASE;
  routines = new Set<string>();
  fns: Fn[] = [];
  owns = new Map<Name, Bend.Def>();
  inl = new Map<Name, boolean>();
  // the direct-style joins being compiled: their IO.OP slot, value slot and
  // the continuation's label
  joins: { s: number; x: number; label: string }[] = [];
  // whether the program may Halt or Exit (calls IO.die or IO.exit)
  halts = false;
  // direct-style IO calls: sound when no code past Base builds or reads an
  // IO.OP (so an action's answer is its continuation's, or its own Halt)
  direct = false;
  kemit_label: string | undefined;
  // the defs with static frames (set from a first compile's call graph),
  // and the call graph this compile sees: a function's key to the keys it
  // calls ("*closures*" stands for every closure's code)
  statics: Set<string> | undefined;
  calls = new Map<string, Set<string>>();
  // the defs being inlined, which do not inline again inside themselves
  inlining = new Set<Name>();
  // the global words: "s:" and a literal's text, "rng" or "clock"
  globs = new Map<string, number>();
  // Base's types that are words: Nat, U32, F32 and Char
  words: Set<Name>;
  intr: Record<Name, Intrinsic>;
  // what the program runs: main (pure or IO), or a contract's run or init
  // (whose calldata is the code past TAIL, and which returns runtime)
  mode: Mode = "io";
  runtime: Uint8Array = new Uint8Array();

  constructor(book: Bend.Book) {
    this.book = book;
    this.words = new Set(["Nat", "U32", "F32", "Char"].filter((k) => is_base(book, k)));
    let tag = 2;
    for (const [k, tld] of Object.entries(book.tlds)) {
      if (tld.$ !== "ADT") {
        continue;
      }
      const null_ = tld.c.some((c) => c.n === 0);
      const full = tld.c.some((c) => c.n > 0);
      this.shape.set(k, { null: null_, full });
      for (const c of tld.c) {
        this.tags.set(c.k, k === "Bool" ? (c.k === "True" ? 1 : 0) : tag++);
      }
    }
    if (tag >= MIN_HEAP) {
      throw new Error("evm: too many constructors");
    }
    this.intr = intrinsics(this);
    IO_TYPE = () => is_base(book, "IO");
    this.asm.owner = this;
    this.direct = DIRECT && ETA && is_base(book, "IO") && !Object.entries(book.tlds).some(([k, t]) =>
      t.$ === "Def" && t.v !== null && !is_base(book, k) && names_io_op(t.v));
  }

  // Terms

  probe(k: Name, o: Opnd): Of<"Var"> {
    const p = Bend.Var(k, this.probes++) as Of<"Var">;
    this.f.env.set(p.i, o);
    return p;
  }

  tag(k: Name): number {
    const t = this.tags.get(k);
    if (t === undefined) {
      throw new Error("evm: unknown constructor " + k);
    }
    return t;
  }

  // the operand t's value is in: a constant, or a slot it is computed into
  opnd(tm: HTerm): Opnd {
    const t = Bend.term_strip(tm);
    if (t.$ === "Var" && t.i >= PROBE_BASE) {
      return this.var(t);
    }
    if (t.$ === "Lit" && this.words.has(t.k)) {
      return { v: BigInt(t.v) };
    }
    // arithmetic on constants folds
    const c = this.fold(t);
    if (c !== undefined) {
      return { v: c };
    }
    // Evm.sel, Evm.hash and Evm.hex of a literal are constants
    if (t.$ === "App") {
      const f = Bend.term_strip(t.f);
      const x = Bend.term_strip(t.x);
      if (f.$ === "Ref" && x.$ === "Lit" && x.k === "String") {
        const w = evm_word(this.book, f.k);
        const text = x.v as string;
        const h = () => word_of(keccak256(new TextEncoder().encode(text)));
        if (w === "sel") return { v: h() >> 224n };
        if (w === "hash") return { v: h() };
        if (w === "hex" && /^(0x)?[0-9a-fA-F]{1,64}$/.test(text)) {
          return { v: BigInt(text.startsWith("0x") ? text : "0x" + text) };
        }
      }
    }
    if (t.$ === "Ctr" && t.x.length === 0) {
      return { v: this.word_ctr(t.k) ? 0n : BigInt(this.tag(t.k)) };
    }
    if (ERASED.has(t.$)) {
      return { v: 0n };
    }
    const s = this.slot();
    this.expr(t, [], { tail: false, s });
    return { s };
  }

  var(t: Of<"Var">): Opnd {
    const o = this.f.env.get(t.i);
    if (o === undefined) {
      throw new Error("evm: unbound variable " + t.k);
    }
    return o;
  }

  slot(): number {
    const s = this.f.nslots++;
    this.f.max = Math.max(this.f.max, this.f.nslots);
    return s;
  }

  // Emit

  load(o: Opnd): void {
    if ("v" in o) {
      this.asm.push(o.v);
    } else if ("node" in o) {
      this.load(o.node);
      this.asm.push(o.off);
      this.asm.op(OP.ADD, OP.MLOAD);
    } else {
      this.asm.items.push({ k: "ld", s: o.s });
    }
  }

  store(s: number): void {
    this.asm.items.push({ k: "st", s });
  }

  // the value on the stack goes where dest says
  finish(dest: Dest): void {
    if (dest.tail && this.f.stat) {
      // a static frame's return address is in its slot 1
      this.load({ s: 1 });
      this.asm.op(OP.JUMP);
    } else if (dest.tail) {
      this.asm.ref("RET");
      this.asm.op(OP.JUMP);
    } else {
      this.store(dest.s);
    }
  }

  // a node of the words ws, its address left on the stack
  alloc(ws: (() => void)[]): void {
    const a = this.asm;
    a.push(M_HP);
    a.op(OP.MLOAD, OP.DUP1);
    a.push(32 * ws.length);
    a.op(OP.ADD);
    a.push(M_HP);
    a.op(OP.MSTORE);
    ws.forEach((w, j) => {
      w();
      a.op(OP.DUP2);
      if (j > 0) {
        a.push(32 * j);
        a.op(OP.ADD);
      }
      a.op(OP.MSTORE);
    });
  }

  // calls the leaf routine r on the words the thunks push; its result is
  // left on the stack
  leaf(r: string, args: (() => void)[]): void {
    this.routines.add(r);
    const ret = this.asm.fresh("ret");
    this.asm.ref(ret);
    args.forEach((a) => a());
    this.asm.ref(r);
    this.asm.op(OP.JUMP);
    this.asm.label(ret);
  }

  // a call through a fresh frame over this one; target pushes the pc
  // a static callee's frame address (known once every function is built)
  frame_at(callee: string): () => bigint {
    return () => {
      const f = this.fns.find((g) => g.key === callee && g.stat);
      if (f === undefined) {
        throw new Error("evm: no static frame for " + callee);
      }
      return this.static_addr(f);
    };
  }

  is_static(callee?: string): boolean {
    return callee !== undefined && (this.statics?.has(callee) ?? false);
  }

  // [] -> the base a static function's dynamic callees take (its slot 2)
  base(): void {
    this.load({ s: 2 });
  }

  // the args into a static callee's params
  put_static(callee: string, args: Opnd[]): void {
    const a = this.asm;
    const at = this.frame_at(callee);
    args.forEach((o, i) => {
      this.load(o);
      a.lazy(() => at() + BigInt(96 + 32 * i));
      a.op(OP.MSTORE);
    });
  }

  call(target: () => void, args: Opnd[], s: number, callee?: string): void {
    const a = this.asm;
    const f = this.f;
    const ret = a.fresh("ret");
    if (this.is_static(callee)) {
      // the args and the return into its frame; TOP is where this
      // function's dynamic callees go
      const at = this.frame_at(callee as string);
      this.put_static(callee as string, args);
      a.ref(ret);
      a.lazy(() => at() + 32n);
      a.op(OP.MSTORE);
      if (f.stat) {
        this.base();
      } else {
        a.op(OP.PUSH0, OP.MLOAD);
        a.lazy(() => BigInt(32 * f.max));
        a.op(OP.ADD);
      }
      a.push(this.glob("top"));
      a.op(OP.MSTORE);
      target();
      a.op(OP.JUMP);
      a.label(ret);
      this.store(s);
      return;
    }
    if (f.stat) {
      // a dynamic callee of a static function: its frame at the base
      args.forEach((o, i) => {
        this.load(o);
        this.base();
        a.push(96 + 32 * i);
        a.op(OP.ADD, OP.MSTORE);
      });
      this.routines.add("callb");
      a.ref(ret);
      this.base();
      target();
      a.ref("callb");
      a.op(OP.JUMP);
      a.label(ret);
      this.store(s);
      return;
    }
    const fs = () => BigInt(32 * f.max);
    f.out = Math.max(f.out, args.length);
    args.forEach((o, i) => {
      this.load(o);
      a.op(OP.PUSH0, OP.MLOAD);
      a.lazy(() => fs() + BigInt(96 + 32 * i));
      a.op(OP.ADD, OP.MSTORE);
    });
    // the callee's head (caller's FP, return, segment end) is the call
    // routine's to write: [ret, frame size, target]
    this.routines.add("call");
    a.ref(ret);
    a.lazy(fs);
    target();
    a.ref("call");
    a.op(OP.JUMP);
    a.label(ret);
    this.store(s);
  }

  // a call in tail position: this frame's params become the args. The
  // args ride the stack, or past 32 (the EVM stack holds 1024 words), are
  // staged where a call's would go, past the frame. A static frame, or a
  // static callee, takes the paths below instead
  tail(target: () => void, args: Opnd[], callee?: string): void {
    const a = this.asm;
    const f = this.f;
    if (this.is_static(callee)) {
      const at = this.frame_at(callee as string);
      this.put_static(callee as string, args);
      if (f.stat) {
        // its return is ours; its dynamic callees go where ours would
        this.load({ s: 1 });
        a.lazy(() => at() + 32n);
        a.op(OP.MSTORE);
        this.base();
      } else {
        // ours, from our frame, which it frees: the caller's FP back
        a.op(OP.PUSH0, OP.MLOAD);
        a.push(32);
        a.op(OP.ADD, OP.MLOAD);
        a.lazy(() => at() + 32n);
        a.op(OP.MSTORE, OP.PUSH0, OP.MLOAD, OP.DUP1, OP.MLOAD, OP.PUSH0, OP.MSTORE);
      }
      a.push(this.glob("top"));
      a.op(OP.MSTORE);
      target();
      a.op(OP.JUMP);
      return;
    }
    if (f.stat) {
      // a dynamic callee in our stead: its frame at the base, its return ours
      args.forEach((o, i) => {
        this.load(o);
        this.base();
        a.push(96 + 32 * i);
        a.op(OP.ADD, OP.MSTORE);
      });
      a.op(OP.PUSH0, OP.MLOAD);
      this.base();
      a.op(OP.MSTORE);
      this.load({ s: 1 });
      this.base();
      a.push(32);
      a.op(OP.ADD, OP.MSTORE, OP.PUSH0, OP.MLOAD);
      a.push(64);
      a.op(OP.ADD, OP.MLOAD);
      this.base();
      a.push(64);
      a.op(OP.ADD, OP.MSTORE);
      this.base();
      a.op(OP.PUSH0, OP.MSTORE);
      target();
      a.op(OP.JUMP);
      return;
    }
    const put = (i: number) => {
      a.op(OP.PUSH0, OP.MLOAD);
      a.push(96 + 32 * i);
      a.op(OP.ADD, OP.MSTORE);
    };
    f.tail = Math.max(f.tail, args.length);
    target();
    if (args.length <= 32) {
      args.forEach((o) => this.load(o));
      for (let i = args.length - 1; i >= 0; i--) {
        put(i);
      }
    } else {
      const at = (i: number) => () => BigInt(32 * f.max + 96 + 32 * i);
      f.out = Math.max(f.out, args.length);
      args.forEach((o, i) => {
        this.load(o);
        a.op(OP.PUSH0, OP.MLOAD);
        a.lazy(at(i));
        a.op(OP.ADD, OP.MSTORE);
      });
      args.forEach((_, i) => {
        a.op(OP.PUSH0, OP.MLOAD);
        a.lazy(at(i));
        a.op(OP.ADD, OP.MLOAD);
        put(i);
      });
    }
    a.op(OP.JUMP);
  }

  invoke(target: () => void, args: Opnd[], dest: Dest, callee?: string): void {
    if (dest.tail) {
      this.tail(target, args, callee);
    } else {
      this.call(target, args, dest.s, callee);
    }
  }

  // applies the closure in o to each of xs in turn
  apply(o: Opnd, xs: HTerm[], dest: Dest): void {
    this.edge("*closures*");
    const ops = xs.map((x) => this.opnd(x));
    let f = o;
    ops.forEach((x, i) => {
      const last = i === ops.length - 1;
      const d: Dest = last ? dest : { tail: false, s: this.slot() };
      const clo = f;
      this.invoke(() => {
        this.load(clo);
        this.asm.op(OP.MLOAD);
      }, [clo, x], d);
      if (!last) {
        f = { s: (d as { s: number }).s };
      }
    });
  }

  // Expr

  expr(tm: HTerm, args: HTerm[], dest: Dest): void {
    if (args.length === 0 && Bend.term_strip(tm).$ === "App") {
      const c = this.fold(tm);
      if (c !== undefined) {
        this.asm.push(c);
        return this.finish(dest);
      }
    }
    const t = Bend.term_force(tm);
    switch (t.$) {
      case "Ann": {
        const ctx = (t as { ctx?: Set<Name> }).ctx;
        if (ctx === undefined) {
          return this.expr(t.x, args, dest);
        }
        const saved = this.inlining;
        this.inlining = ctx;
        this.expr(t.x, args, dest);
        this.inlining = saved;
        return;
      }
      case "App":
        return this.expr(t.f, [t.x, ...args], dest);
      case "Rwt":
        return this.expr(t.f, args, dest);
      case "Var": {
        if (t.i < PROBE_BASE) {
          throw new Error("evm: a free variable " + t.k);
        }
        const o = this.var(t);
        if (args.length === 0) {
          this.load(o);
          return this.finish(dest);
        }
        return this.apply(o, args, dest);
      }
      case "Lam": {
        if (args.length === 0) {
          this.closure(t);
          return this.finish(dest);
        }
        // a param used once at most takes its arg's term (evaluated where,
        // and if, it is used); else the arg is computed once, here
        if (t.q?.$ === "None" || (SUBST && uses(t) <= 1)) {
          // the arg keeps its call site's inlining context (a body inlined
          // here does not stop the same def inlining inside the arg)
          const x0 = args[0] as HTerm & { ctx?: Set<Name> };
          let w: HTerm = x0;
          if (x0.ctx === undefined) {
            const a0 = Bend.Ann(x0, Bend.Ref("evm~arg")) as HTerm & { ctx?: Set<Name> };
            a0.ctx = new Set(this.inlining);
            w = a0;
          }
          return this.expr(t.f(w), args.slice(1), dest);
        }
        return this.expr(t.f(this.probe(t.k, this.opnd(args[0]))), args.slice(1), dest);
      }
      case "Let": {
        const ps = t.v.map((v, j) => this.probe(t.k[j],
          t.q[j]?.$ === "None" ? { v: 0n } : this.opnd(v)));
        return this.expr(t.f(ps), args, dest);
      }
      case "Mat": {
        if (args.length === 0) {
          this.closure(Bend.Lam("x", 0, (x: HTerm) => Bend.App(t, x)) as Of<"Lam">);
          return this.finish(dest);
        }
        return this.match(t, args, dest);
      }
      case "Ref":
        return this.ref(t.k, args, dest);
      case "Ctr": {
        if (args.length !== 0) {
          // only dead code applies one (a fallback past the last
          // constructor, its param bound to a constructor)
          this.asm.op(OP.INVALID);
          return;
        }
        this.ctr(t);
        return this.finish(dest);
      }
      case "Lit": {
        // Base's words are immediate and its Strings built once; a literal
        // of a type a file declares itself is its constructor tree
        if (this.words.has(t.k)) {
          this.asm.push(BigInt(t.v));
        } else if (t.k === "String" && this.words.has("Char") && is_base(this.book, "String")) {
          this.str(t.v as string);
        } else {
          return this.expr(Bend.lit_step(t), args, dest);
        }
        return this.finish(dest);
      }
      case "Efq": {
        if (args.length === 0) {
          this.closure(Bend.Lam("x", 0, (x: HTerm) => Bend.App(t, x)) as Of<"Lam">);
          return this.finish(dest);
        }
        this.asm.op(OP.INVALID);
        return;
      }
      case "Hol":
        throw new Error("evm: a hole ?" + t.k);
      case "Sub":
        throw new Error("evm: a substitution in a checked term");
      default: {
        // a type or a proof
        this.asm.push(0);
        return this.finish(dest);
      }
    }
  }

  // the value of a term of constant words: a literal, or Base's Nat or
  // Bool ops, or the library's words, on constants (none past 2^256)
  fold(tm: HTerm, depth = 0): bigint | undefined {
    const t = Bend.term_strip(tm);
    if (depth > 16) {
      return undefined;
    }
    if (t.$ === "Lit" && t.k === "Nat" && this.words.has("Nat")) {
      return BigInt(t.v);
    }
    if (t.$ === "Ctr" && t.x.length === 0 && (t.k === "True" || t.k === "False") && is_base(this.book, "Bool")) {
      return t.k === "True" ? 1n : 0n;
    }
    if (t.$ !== "App") {
      return undefined;
    }
    const xs: HTerm[] = [];
    let f: HTerm = t;
    while (f.$ === "App") {
      xs.unshift(f.x);
      f = Bend.term_strip(f.f);
    }
    if (f.$ !== "Ref" || xs.length > 2) {
      return undefined;
    }
    const op = is_base(this.book, f.k) && FOLD[f.k] !== undefined ? FOLD[f.k]
      : FOLD["Evm." + (evm_word(this.book, f.k) ?? "")];
    if (op === undefined || op.length !== xs.length) {
      return undefined;
    }
    const vs = xs.map((x) => this.fold(x, depth + 1));
    if (vs.some((v) => v === undefined)) {
      return undefined;
    }
    const r = op(...(vs as bigint[]));
    return r !== undefined && r >= 0n && r <= M256 ? r : undefined;
  }

  // the address of the global word named k
  glob(k: string): number {
    let g = this.globs.get(k);
    if (g === undefined) {
      g = this.globs.size;
      this.globs.set(k, g);
    }
    return GLOBALS + 32 * g;
  }

  // a literal is built once, then read from its global word
  str(s: string): void {
    const a = this.asm;
    const g = this.glob("s:" + s);
    const have = a.fresh("have");
    a.push(g);
    a.op(OP.MLOAD, OP.DUP1);
    a.ref(have);
    a.op(OP.JUMPI, OP.POP);
    this.build_str(s);
    a.op(OP.DUP1);
    a.push(g);
    a.op(OP.MSTORE);
    a.label(have);
  }

  build_str(s: string): void {
    const cs = [...s].map((c) => c.codePointAt(0) as number);
    const off = this.asm.data.length;
    for (const c of cs) {
      this.asm.data.push((c >>> 24) & 0xff, (c >>> 16) & 0xff, (c >>> 8) & 0xff, c & 0xff);
    }
    this.leaf("mkstr", [() => this.asm.ref("DATA", off), () => this.asm.push(cs.length)]);
  }

  // whether k builds one of Base's word types
  word_ctr(k: Name): boolean {
    return this.words.has(this.book.ctrs[k]?.f);
  }

  ctr(t: Of<"Ctr">): void {
    const a = this.asm;
    const xs = t.x.map((x) => this.opnd(x));
    switch (this.word_ctr(t.k) ? t.k : "") {
      case "Zero": a.push(0); return;
      case "Succ": {
        this.load(xs[0]);
        a.push(1);
        a.op(OP.ADD, OP.DUP1, OP.ISZERO);
        a.ref("NATOVF");
        a.op(OP.JUMPI);
        return;
      }
      case "Chr": this.load(xs[0]); return;
      case "U32": case "F32": this.leaf("w2n", [() => this.load(xs[0])]); return;
    }
    if (xs.length === 0) {
      a.push(this.tag(t.k));
      return;
    }
    const tag = this.tag(t.k);
    this.alloc([() => a.push(tag), ...xs.map((o) => () => this.load(o))]);
  }

  // a closure of the lambda t, over the variables of this frame it reads
  closure(t: Of<"Lam">): void {
    const p = Bend.Var(t.k, this.probes++) as Of<"Var">;
    const body = t.f(p);
    const free = new Set<number>();
    probes_in(body, free, this);
    const caps: number[] = [];
    const imms: [number, bigint][] = [];
    for (const i of free) {
      const o = this.f.env.get(i);
      if (o === undefined) {
        continue;
      }
      if ("v" in o) {
        imms.push([i, o.v]);
      } else {
        caps.push(i);
      }
    }
    const label = this.asm.fresh("lam");
    this.jobs.push({ $: "lam", label, caps, imms, p, body });
    this.alloc([() => this.asm.ref(label),
      ...caps.map((i) => () => this.load(this.f.env.get(i) as Opnd))]);
  }

  // Match

  // a match whose last arg is an IO continuation two arms use: the arms run
  // in direct style (each answers Emit{x}), and the continuation once, after
  match(m: Of<"Mat">, args: HTerm[], dest: Dest): void {
    const last = Bend.term_strip(args[args.length - 1] ?? Bend.Ref(""));
    if (this.direct && args.length >= 2 && last.$ === "Lam" && (last as { kont?: boolean }).kont) {
      let d: HTerm = m;
      const bodies: [HTerm, number][] = [];
      while (d.$ === "Mat") {
        bodies.push([d.h, d.k === "Zero" ? 0 : this.book.ctrs[d.k]?.n ?? 1]);
        d = Bend.term_strip(d.m);
      }
      if (d.$ !== "Efq") {
        bodies.push([d, 1]);
      }
      const j = args.length - 2;
      if (bodies.reduce((n, [h, nf]) => n + arm_uses(h, nf + j), 0) >= 2) {
        // an arm that hands its value straight on jumps to the continuation
        // with it in x; one that returns an IO.OP leaves it in s
        const s = this.slot();
        const x = this.slot();
        const direct = this.asm.fresh("direct");
        this.joins.push({ s, x, label: direct });
        const from = this.asm.items.length;
        this.match_arms(m, [...args.slice(0, -1), Bend.Ref("evm~k0")], { tail: false, s });
        this.joins.pop();
        const returned = this.asm.items.slice(from).some((it) => it.k === "st" && it.s === s);
        return this.resume(s, last, dest, x, direct, returned);
      }
    }
    this.match_arms(m, args, dest);
  }

  match_arms(m: Of<"Mat">, args: HTerm[], dest: Dest): void {
    const a = this.asm;
    const sc = this.opnd(args[0]);
    const arms: [Name, HTerm][] = [];
    let d: HTerm = m;
    while (d.$ === "Mat") {
      arms.push([d.k, d.h]);
      d = Bend.term_strip(d.m);
    }
    const dflt = d.$ === "Efq" ? null : d;
    // an extra arg (a param the match passes through) that one arm at most
    // uses, once, goes to it as its term; else it is computed once, here
    const bodies: [HTerm, number][] = arms.map(([k, h]) =>
      [h, k === "Zero" ? 0 : this.book.ctrs[k]?.n ?? 1]);
    if (dflt !== null) {
      bodies.push([dflt, 1]);
    }
    const rest = args.slice(1).map((x, j) => {
      const n = SUBST ? bodies.reduce((acc, [h, nf]) => acc + arm_uses(h, nf + j), 0) : 2;
      // (the Emit marker and a variable cost nothing to repeat)
      const t = Bend.term_strip(x);
      const cheap = (t.$ === "Ref" && t.k === "evm~k0") || (t.$ === "Var" && t.i >= PROBE_BASE);
      return n <= 1 || cheap ? x : this.probe("r", this.opnd(x));
    });
    const join = a.fresh("join");
    const base = this.f.nslots;
    const arm = (h: HTerm, fs: Opnd[]) => {
      const ps = fs.map((o) => this.probe("f", o));
      this.expr(h, [...ps, ...rest], dest);
      if (!dest.tail) {
        a.ref(join);
        a.op(OP.JUMP);
      }
    };
    const field = (j: number): Opnd => {
      const s = this.slot();
      this.load(sc);
      a.push(32 * (j + 1));
      a.op(OP.ADD, OP.MLOAD);
      this.store(s);
      return { s };
    };
    const other = () => {
      if (dflt === null) {
        a.op(OP.INVALID);
      } else {
        this.f.nslots = base;
        this.expr(dflt, [this.probe("x", sc), ...rest], dest);
        if (!dest.tail) {
          a.ref(join);
          a.op(OP.JUMP);
        }
      }
    };
    const adt = this.book.ctrs[arms[0][0]]?.f;
    if (adt === "Nat" && this.words.has(adt)) {
      const zero = arms.find(([k]) => k === "Zero");
      const succ = arms.find(([k]) => k === "Succ");
      const lsucc = a.fresh("succ");
      this.load(sc);
      a.ref(lsucc);
      a.op(OP.JUMPI);
      zero ? arm(zero[1], []) : other();
      a.label(lsucc);
      if (succ) {
        this.f.nslots = base;
        const s = this.slot();
        this.load(sc);
        a.push(1);
        a.op(OP.SWAP1, OP.SUB);
        this.store(s);
        this.expr(succ[1], [this.probe("p", { s }), ...rest], dest);
        if (!dest.tail) {
          a.ref(join);
          a.op(OP.JUMP);
        }
      } else {
        other();
      }
    } else if (adt !== undefined && this.words.has(adt)) {
      const [k, h] = arms[0];
      this.f.nslots = base;
      let o: Opnd = sc;
      if (k !== "Chr") {
        const s = this.slot();
        this.leaf("n2w", [() => this.load(sc)]);
        this.store(s);
        o = { s };
      }
      this.expr(h, [this.probe("w", o), ...rest], dest);
      if (!dest.tail) {
        a.ref(join);
        a.op(OP.JUMP);
      }
    } else if (adt === "Bool" && is_base(this.book, "Bool") && dflt === null && arms.length === 2) {
      // a Bool is 0 or 1: jump on it
      const yes = arms.find(([k]) => k === "True") as [Name, HTerm];
      const no = arms.find(([k]) => k === "False") as [Name, HTerm];
      const l = a.fresh("true");
      this.load(sc);
      a.ref(l);
      a.op(OP.JUMPI);
      this.f.nslots = base;
      arm(no[1], []);
      a.label(l);
      this.f.nslots = base;
      arm(yes[1], []);
    } else {
      const shape = this.shape.get(adt ?? "");
      if (shape === undefined) {
        throw new Error("evm: a match on " + arms[0][0]);
      }
      // one arm and no default needs no tag (a tuple, say): a 0 stands in
      const only = dflt === null && arms.length === 1;
      this.load(only ? { v: 0n } : sc);
      if (only) {
        // nothing to read
      } else if (shape.null && shape.full) {
        const imm = a.fresh("imm");
        a.op(OP.DUP1);
        a.push(MIN_HEAP);
        a.op(OP.GT);
        a.ref(imm);
        a.op(OP.JUMPI, OP.MLOAD);
        a.label(imm);
      } else if (shape.full) {
        a.op(OP.MLOAD);
      }
      const ls = arms.map(() => a.fresh("arm"));
      const tested = dflt === null ? arms.length - 1 : arms.length;
      for (let i = 0; i < tested; i++) {
        a.op(OP.DUP1);
        a.push(this.tag(arms[i][0]));
        a.op(OP.EQ);
        a.ref(ls[i]);
        a.op(OP.JUMPI);
      }
      const emit = ([k, h]: [Name, HTerm]) => {
        a.op(OP.POP);
        this.f.nslots = base;
        // a field the arm never reads is never loaded
        // and one read twice at most is read from the node where it is used
        arm(h, Array.from({ length: this.book.ctrs[k].n }, (_, j) => {
          const n = arm_uses(h, j);
          return n === 0 ? { v: 0n } : n <= 2 && "s" in sc ? { node: sc, off: 32 * (j + 1) } : field(j);
        }));
      };
      if (dflt !== null) {
        a.op(OP.POP);
        other();
      } else {
        emit(arms[arms.length - 1]);
      }
      for (let i = 0; i < tested; i++) {
        a.label(ls[i]);
        emit(arms[i]);
      }
    }
    this.f.nslots = base;
    if (!dest.tail) {
      a.label(join);
    }
  }

  // Ref

  ref(k: Name, args: HTerm[], dest: Dest): void {
    if (k === "evm~k0") {
      // the direct-style continuation: Emit{x}, or as a value its closure;
      // at a join, x goes straight on
      const join = this.joins[this.joins.length - 1];
      if (args.length >= 1 && join !== undefined && !dest.tail && dest.s === join.s) {
        this.load(this.opnd(args[0]));
        this.store(join.x);
        this.asm.ref(join.label);
        this.asm.op(OP.JUMP);
        return;
      }
      if (args.length === 0) {
        this.load(this.kemit());
      } else {
        this.ctr(Bend.Ctr("Emit", [args[0]]) as Of<"Ctr">);
      }
      return this.finish(dest);
    }
    if ((k === "IO.die" || k === "IO.exit") && is_base(this.book, k)) {
      this.halts = true;
    }
    if (k === "IO.bind" && this.direct && args.length >= 6 && is_base(this.book, k)) {
      // m(R, x => f(x, R, k)), its continuation marked as one
      const [, , m, f, r, kk, ...more] = args;
      const kont = Bend.Lam("x", 0, (x: HTerm) => Bend.App(Bend.App(Bend.App(f, x), r), kk)) as HTerm & { kont?: boolean };
      kont.kont = true;
      return this.expr(Bend.App(Bend.App(m, r), kont), more, dest);
    }
    if (k === "IO~deep") {
      this.asm.ref("DEEP");
      this.asm.op(OP.JUMP);
      return;
    }
    const tld = this.def_of(k);
    if (tld === undefined) {
      throw new Error("evm: unknown name " + k);
    }
    if (tld.$ === "ADT" || type_fun(tld)) {
      this.asm.push(0);
      return this.finish(dest);
    }
    const word = evm_word(this.book, k);
    if (word !== undefined && args.length >= tld.n) {
      return this.evm_word(word, args, dest);
    }
    const intr = this.intr[k];
    if (intr !== undefined && tld.n === intr.n && is_base(this.book, k)
      && args.length >= intr.n) {
      const xs = args.slice(0, intr.n).map((x) => this.opnd(x));
      [...xs].reverse().forEach((o) => this.load(o));
      intr.emit(this);
      if (args.length === intr.n) {
        return this.finish(dest);
      }
      const s = this.slot();
      this.store(s);
      return this.apply({ s }, args.slice(intr.n), dest);
    }
    const atomic = ATOMIC[k];
    if (atomic !== undefined && is_base(this.book, k) && args.length >= atomic.n) {
      return this.expr(atomic.term(args), args.slice(atomic.n), dest);
    }
    const foreign = tld.v === null && tld.i !== undefined;
    const lib = in_evm_bend(this.book, k);
    // (the library's defs never recurse, so they inline at any depth)
    if (!foreign && tld.v !== null && (lib || !this.inlining.has(k))
      && args.length >= (lib ? tld.n : def_live(tld).length)
      && (lib || this.inlining.size < INLINE_DEPTH && this.f.inlined < INLINE_COUNT)
      && this.inlinable(k, tld)) {
      this.f.inlined += 1;
      // the args keep the context of this call
      const ctx = new Set(this.inlining);
      const wrapped = args.map((x) => {
        const w = Bend.Ann(x, Bend.Ref("evm~arg")) as HTerm & { ctx?: Set<Name> };
        w.ctx = ctx;
        return w as HTerm;
      });
      this.inlining.add(k);
      this.expr(tld.v as HTerm, wrapped, dest);
      this.inlining.delete(k);
      return;
    }
    if (tld.v === null && !foreign) {
      throw new Error("evm: " + k + " has no body");
    }
    const live = def_live(tld);
    const n = live.length;
    if (args.length < n) {
      // a partial application: [its code, the args so far]
      const got = args.map((x, i) => live[i] ? this.opnd(x) : { v: 0n });
      const label = this.pap_label(k, got.length, n);
      this.alloc([() => this.asm.ref(label), ...got.map((o) => () => this.load(o))]);
      return this.finish(dest);
    }
    if (foreign) {
      return this.effect(k, args, dest);
    }
    const label = this.def_label(k);
    const target = () => this.asm.ref(label);
    const kont = Bend.term_strip(args[n - 1] ?? Bend.Ref(""));
    if (this.direct && args.length === n && n >= 2 && this.io_def(tld, n) && kont.$ === "Lam") {
      // direct style: the action runs with a continuation that hands its
      // value back as Emit{x}; then kont runs here, on that value
      const xs = args.slice(0, n - 1).map((x, i) => live[i] ? this.opnd(x) : { v: 0n });
      const s = this.slot();
      this.call(target, [...xs, this.kemit()], s, k);
      return this.resume(s, kont, dest);
    }
    const xs = args.slice(0, n).map((x, i) => live[i] ? this.opnd(x) : { v: 0n });
    if (args.length === n) {
      return this.invoke(target, xs, dest, k);
    }
    const s = this.slot();
    this.call(target, xs, s, k);
    this.apply({ s }, args.slice(n), dest);
  }

  // whether the def's last two params are the R and k of base IO
  io_def(tld: Bend.Def, n: number): boolean {
    return n === def_live(tld).length && def_io(tld);
  }

  // a slot holding the closure that answers Emit{x}, built once
  // the closure that answers Emit{x}: a global word holding its code (a
  // closure of no captures), set as the program starts
  kemit(): Opnd {
    this.glob("kemit");
    if (this.kemit_label === undefined) {
      const p = Bend.Var("x", this.probes++) as Of<"Var">;
      this.kemit_label = this.asm.fresh("kemit");
      this.jobs.push({ $: "lam", label: this.kemit_label, caps: [], imms: [], p,
        body: Bend.Ctr("Emit", [p]) });
    }
    return { v: BigInt(this.glob("kemit")) };
  }

  // after a direct-style call: an Emit{x} runs kont on x, here; a Halt or an
  // Exit is the answer as it is
  resume(s: number, kont: HTerm, dest: Dest, xs?: number, direct?: string, returned = true): void {
    const a = this.asm;
    const emitted = a.fresh("emitted");
    const join = a.fresh("join");
    if (xs !== undefined && direct !== undefined && !returned) {
      // every arm went straight on (or ended the call)
      a.label(direct);
      this.expr(kont, [this.probe("x", { s: xs })], dest);
      return;
    }
    this.load({ s });
    a.op(OP.MLOAD);
    a.push(this.tag("Emit"));
    a.op(OP.EQ);
    a.ref(emitted);
    a.op(OP.JUMPI);
    this.load({ s });
    this.finish(dest);
    if (!dest.tail) {
      a.ref(join);
      a.op(OP.JUMP);
    }
    a.label(emitted);
    const x = xs ?? this.slot();
    this.load({ s });
    a.push(32);
    a.op(OP.ADD, OP.MLOAD);
    this.store(x);
    if (direct !== undefined) {
      a.label(direct);
    }
    this.expr(kont, [this.probe("x", { s: x })], dest);
    if (!dest.tail) {
      a.label(join);
    }
  }

  // whether a call of k compiles as k's body in place: a small body that
  // does not call k (its params, used once, then take their args' terms)
  inlinable(k: Name, tld: Bend.Def): boolean {
    let yes = this.inl.get(k);
    if (yes === undefined) {
      const v = tld.v as HTerm;
      // the library's own defs always inline (they are small, and a
      // signature they take must reach Evm.sel as its literal)
      yes = INLINE > 0 && (term_size(v, k, INLINE + 1) <= INLINE && term_calls(v) <= 3
        || in_evm_bend(this.book, k) && term_size(v, k, 4 * INLINE) < 4 * INLINE);
      this.inl.set(k, yes);
    }
    return yes;
  }

  // k's def, or the EVM's own body for one of Base's (see OWN)
  def_of(k: Name): Bend.TLD | undefined {
    const tld = this.book.tlds[k];
    const own = OWN[k];
    if (tld?.$ !== "Def" || own === undefined || !is_base(this.book, k)) {
      return tld;
    }
    let d = this.owns.get(k);
    if (d === undefined) {
      d = { ...tld, v: own(this) };
      this.owns.set(k, d);
    }
    return d;
  }

  // the code of k applied to m of its n args, shared by every such closure
  pap_label(k: Name, m: number, n: number): string {
    const key = "pap:" + k + "/" + String(m);
    let l = this.defs.get(key);
    if (l === undefined) {
      l = this.asm.fresh(key);
      this.defs.set(key, l);
      this.jobs.push({ $: "pap", k, label: l, m, n });
    }
    return l;
  }

  edge(to: string): void {
    const from = this.f?.key ?? "ENTRY";
    let out = this.calls.get(from);
    if (out === undefined) {
      out = new Set();
      this.calls.set(from, out);
    }
    out.add(to);
  }

  def_label(k: Name): string {
    this.edge(k);
    let l = this.defs.get(k);
    if (l === undefined) {
      l = this.asm.fresh("def:" + k);
      this.defs.set(k, l);
      this.jobs.push({ $: "def", k, label: l });
    }
    return l;
  }

  // a foreign IO def, applied to its args, R and k: it does its effect,
  // then applies k to the answer. IO.args reads the calldata, IO.now the
  // block's time.
  effect(k: Name, args: HTerm[], dest: Dest): void {
    const n = (this.book.tlds[k] as Bend.Def).n;
    const a = this.asm;
    const kont = args[n + 1];
    const more = args.slice(n + 2);
    const prim = evm_prim(this.book, k);
    if (prim !== undefined) {
      return this.evm_effect(prim, args.slice(0, n).map((x) => this.opnd(x)), kont, more, dest);
    }
    const flag = PRINTS.get(k);
    if (flag !== undefined) {
      const text = this.opnd(args[0]);
      this.alloc([() => this.load(text), () => a.push(flag), () => {
        a.push(M_OUT);
        a.op(OP.MLOAD);
      }]);
      a.push(M_OUT);
      a.op(OP.MSTORE);
      return this.expr(kont, [Bend.Ctr("Unit", []), ...more], dest);
    }
    if (k === "IO.sleep") {
      // no time passes inside a call, but the program's clock moves on
      const ms = this.opnd(args[0]);
      this.load(ms);
      a.push(this.glob("clock"));
      a.op(OP.MLOAD, OP.ADD);
      a.push(this.glob("clock"));
      a.op(OP.MSTORE);
      return this.expr(kont, [Bend.Ctr("Unit", []), ...more], dest);
    }
    const s = this.slot();
    if (k === "IO.args") {
      this.leaf("args", []);
    } else if (k === "IO.now") {
      // the block's time in ms, and what IO.sleep slept
      a.op(OP.TIMESTAMP);
      a.push(1000);
      a.op(OP.MUL);
      a.push(this.glob("clock"));
      a.op(OP.MLOAD, OP.ADD);
    } else if (k === "IO.random_u32") {
      this.random();
    } else {
      throw new Error("evm: the effect " + k + " has no EVM form (only"
        + " IO.print, IO.write, IO.print_err, IO.args, IO.now, IO.sleep and"
        + " IO.random_u32)");
    }
    this.store(s);
    this.expr(kont, [this.probe("r", { s }), ...more], dest);
  }


  // Contracts

  // one of the words of bend2/evm.bend, applied to its args
  evm_word(w: string, args: HTerm[], dest: Dest): void {
    const a = this.asm;
    const n = (this.book.tlds[evm_key(this.book, w)] as Bend.Def).n;
    if (w === "sel" || w === "hash" || w === "hex") {
      const t = Bend.term_strip(args[0]);
      if (t.$ !== "Lit" || t.k !== "String") {
        throw new Error("evm: Evm." + w + " takes a String literal");
      }
      const text = t.v as string;
      const h = () => word_of(keccak256(new TextEncoder().encode(text)));
      if (w === "hex") {
        if (!/^(0x)?[0-9a-fA-F]{1,64}$/.test(text)) {
          throw new Error("evm: Evm.hex of no hex word: " + text);
        }
        a.push(BigInt(text.startsWith("0x") ? text : "0x" + text));
      } else {
        a.push(w === "sel" ? h() >> 224n : h());
      }
    } else {
      const xs = args.slice(0, n).map((x) => this.opnd(x));
      [...xs].reverse().forEach((o) => this.load(o));
      switch (w) {
        case "and": a.op(OP.AND); break;
        case "or": a.op(OP.OR); break;
        case "xor": a.op(OP.XOR); break;
        case "not": a.op(OP.NOT); break;
        case "shl": a.op(OP.SWAP1, OP.SHL); break;
        case "shr": a.op(OP.SWAP1, OP.SHR); break;
        case "wadd": a.op(OP.ADD); break;
        case "wsub": a.op(OP.SUB); break;
        case "keccak2": {
          // [b, a] -> keccak256(a . b), hashed past HP
          a.push(M_HP);
          a.op(OP.MLOAD, OP.MSTORE);
          a.push(M_HP);
          a.op(OP.MLOAD);
          a.push(32);
          a.op(OP.ADD, OP.MSTORE);
          a.push(64);
          a.push(M_HP);
          a.op(OP.MLOAD, OP.KECCAK256);
          break;
        }
        case "keccak": {
          // [ws] -> keccak256 of the words, laid past HP
          a.push(M_HP);
          a.op(OP.MLOAD);
          this.words_at();
          a.push(M_HP);
          a.op(OP.MLOAD, OP.SWAP1, OP.SUB);
          a.push(M_HP);
          a.op(OP.MLOAD, OP.KECCAK256);
          break;
        }
        default: throw new Error("evm: Evm." + w + " has no EVM form");
      }
    }
    if (args.length === n) {
      return this.finish(dest);
    }
    const s = this.slot();
    this.store(s);
    this.apply({ s }, args.slice(n), dest);
  }

  // [list, dst] -> [end]: the list's words written from dst
  words_at(): void {
    this.routines.add("words");
    const back = this.asm.fresh("ret");
    const a = this.asm;
    // [list, dst] -> [ret, list, dst]
    a.ref(back);
    a.op(OP.SWAP2, OP.SWAP1);
    a.ref("words");
    a.op(OP.JUMP);
    a.label(back);
  }

  // [end] -> [size, HP]: the bytes from HP to end
  span(): void {
    const a = this.asm;
    a.push(M_HP);
    a.op(OP.MLOAD, OP.SWAP1, OP.SUB);
    a.push(M_HP);
    a.op(OP.MLOAD);
  }

  // [] -> [end]: the selector, then the words, from HP
  calldata(sel: Opnd, data: Opnd): void {
    const a = this.asm;
    this.load(sel);
    a.push(224);
    a.op(OP.SHL);
    a.push(M_HP);
    a.op(OP.MLOAD, OP.MSTORE);
    this.load(data);
    a.push(M_HP);
    a.op(OP.MLOAD);
    a.push(4);
    a.op(OP.ADD);
    this.words_at();
  }

  // an effect of bend2/evm.bend: its value goes to the continuation
  evm_effect(op: string, xs: Opnd[], kont: HTerm, more: HTerm[], dest: Dest): void {
    const a = this.asm;
    const ctor = this.mode === "init";
    const unit = () => this.expr(kont, [Bend.Ctr("Unit", []), ...more], dest);
    const simple: Record<string, number> = { caller: OP.CALLER, origin: OP.ORIGIN,
      callvalue: OP.CALLVALUE, address: OP.ADDRESS, timestamp: OP.TIMESTAMP,
      number: OP.NUMBER, chainid: OP.CHAINID, selfbalance: OP.SELFBALANCE,
      balance: OP.BALANCE, extcodesize: OP.EXTCODESIZE, sload: OP.SLOAD,
      tload: OP.TLOAD, gas: OP.GAS, returndatasize: OP.RETURNDATASIZE };
    switch (op) {
      case "sstore": case "tstore": {
        this.load(xs[1]);
        this.load(xs[0]);
        a.op(op === "sstore" ? OP.SSTORE : OP.TSTORE);
        return unit();
      }
      case "log": {
        // the data from HP, then the topics after it
        this.load(xs[1]);
        a.push(M_HP);
        a.op(OP.MLOAD);
        this.words_at();
        this.load(xs[0]);
        a.op(OP.DUP2);
        this.words_at();
        set_reg(a, 1);
        set_reg(a, 0);
        this.leaf("log", []);
        a.op(OP.POP);
        return unit();
      }
      case "ret": {
        // the shared ending: [list] -> RETURN of its words
        this.routines.add("retw");
        this.load(xs[0]);
        a.ref("retw");
        a.op(OP.JUMP);
        return;
      }
      case "revert": {
        // [list, sel] -> REVERT of sel ++ its words
        this.routines.add("revertw");
        this.load(xs[1]);
        this.load(xs[0]);
        a.ref("revertw");
        a.op(OP.JUMP);
        return;
      }
      case "abort": case "stuck": {
        a.op(OP.PUSH0, OP.PUSH0, OP.REVERT);
        return;
      }
      case "revert_bytes": {
        this.load(xs[0]);
        a.push(M_HP);
        a.op(OP.MLOAD);
        this.words_at();
        a.op(OP.POP);
        this.load(xs[1]);
        a.push(M_HP);
        a.op(OP.MLOAD, OP.REVERT);
        return;
      }
    }
    const s = this.slot();
    if (op in simple) {
      xs.forEach((o) => this.load(o));
      a.op(simple[op]);
    } else if (op === "calldatasize") {
      if (ctor) {
        // the args, past a selector of four zero bytes
        a.ref("TAIL", -4);
        a.op(OP.CODESIZE, OP.SUB);
      } else {
        a.op(OP.CALLDATASIZE);
      }
    } else if (op === "calldataload") {
      if (ctor) {
        a.push(32);
        // the args, past a selector of four zero bytes (the code's last
        // four before them stand in for it)
        this.load(xs[0]);
        a.ref("TAIL", -4);
        a.op(OP.ADD);
        a.push(M_CHR);
        a.op(OP.CODECOPY);
        a.push(M_CHR);
        a.op(OP.MLOAD);
      } else {
        this.load(xs[0]);
        a.op(OP.CALLDATALOAD);
      }
    } else if (op === "send") {
      a.op(OP.PUSH0, OP.PUSH0, OP.PUSH0, OP.PUSH0);
      this.load(xs[1]);
      this.load(xs[0]);
      a.op(OP.GAS, OP.CALL);
    } else if (op === "call" || op === "staticcall") {
      const st = op === "staticcall";
      const [to, value, sel, data] = st ? [xs[0], { v: 0n }, xs[1], xs[2]] : xs;
      this.calldata(sel, data);
      this.span();
      // [size, HP] -> call(gas, to, value, HP, size, 0, 0)
      a.op(OP.PUSH0, OP.PUSH0, OP.SWAP3, OP.SWAP1, OP.SWAP2);
      if (!st) {
        this.load(value);
      }
      this.load(to);
      a.op(OP.GAS, st ? OP.STATICCALL : OP.CALL);
      this.leaf_top("rdata");
    } else {
      throw new Error("evm: Evm." + op + " has no EVM form");
    }
    this.store(s);
    this.expr(kont, [this.probe("r", { s }), ...more], dest);
  }

  // [x] -> [r]: the leaf routine r on the word on the stack
  leaf_top(r: string): void {
    this.routines.add(r);
    const back = this.asm.fresh("ret");
    this.asm.ref(back);
    this.asm.op(OP.SWAP1);
    this.asm.ref(r);
    this.asm.op(OP.JUMP);
    this.asm.label(back);
  }

  // Done{x}, x the next of a xorshift32 seeded by the block's PREVRANDAO
  // and time: a contract's caller can foresee it, so it is no secret
  random(): void {
    const a = this.asm;
    const g = this.glob("rng");
    const seeded = a.fresh("seeded");
    const mask = () => {
      a.push(U32_MASK);
      a.op(OP.AND);
    };
    a.push(g);
    a.op(OP.MLOAD, OP.DUP1);
    a.ref(seeded);
    a.op(OP.JUMPI, OP.POP, OP.PREVRANDAO, OP.TIMESTAMP, OP.XOR);
    a.push(1);
    a.op(OP.OR);
    mask();
    a.label(seeded);
    for (const [sh, op] of [[13, OP.SHL], [17, OP.SHR], [5, OP.SHL]]) {
      a.op(OP.DUP1);
      a.push(sh);
      a.op(op, OP.XOR);
      mask();
    }
    a.op(OP.DUP1);
    a.push(g);
    a.op(OP.MSTORE);
    set_reg(a, 10);
    this.alloc([() => a.push(this.tag("Done")), () => get_reg(a, 10)]);
  }

  // Functions

  // a function's entry: if its frame and its calls' heads pass its
  // segment's end, its head and its n params move to the next segment
  begin(label: string, n: number, key?: string): void {
    const stat = key !== undefined && (this.statics?.has(key) ?? false);
    this.f = { label, nslots: 3, max: 3, out: 0, tail: 0, env: new Map(), inlined: 0, params: n,
      stat, key: key ?? (label === "ENTRY" ? "ENTRY" : "*closures*") };
    this.fns.push(this.f);
    const f = this.f;
    const a = this.asm;
    const fits = a.fresh("fits");
    a.items.push({ k: "fn", f });
    a.label(label);
    if (f.stat) {
      // a static frame needs no room on the stack; it keeps where its
      // dynamic callees' frames go (TOP) in its slot 2
      a.push(this.glob("top"));
      a.op(OP.MLOAD);
      this.store(2);
      return;
    }
    this.routines.add("enter");
    this.routines.add("segmove");
    a.ref(fits);
    a.push(n);
    a.lazy(() => BigInt(32 * need(f) + 32));
    a.ref("enter");
    a.op(OP.JUMP);
    a.label(fits);
  }

  // the words of a segment: room for the largest frame and its calls' heads,
  // and the next segment's address in its last word
  seg(): number {
    return Math.max(SEG_MIN, ...this.fns.map((f) => need(f) + 1));
  }

  // the static frames sit past the globals, the stack past them
  static_addr(f: Fn): bigint {
    let at = GLOBALS + 32 * this.globs.size;
    for (const g of this.fns) {
      if (g === f) {
        return BigInt(at);
      }
      if (g.stat) {
        at += 32 * g.max;
      }
    }
    throw new Error("evm: no frame for " + f.label);
  }

  stack_base(): bigint {
    return BigInt(GLOBALS + 32 * this.globs.size
      + this.fns.reduce((n, g) => n + (g.stat ? 32 * g.max : 0), 0));
  }

  heap(): bigint {
    return this.stack_base() + BigInt(32 * this.seg());
  }

  job(j: Job): void {
    if (j.$ === "def") {
      const tld = this.def_of(j.k) as Bend.Def;
      const n = def_live(tld).length;
      this.begin(j.label, n, j.k);
      const ps = Array.from({ length: n }, () => this.probe("p", { s: this.slot() }));
      this.expr(tld.v as HTerm, ps, { tail: true });
    } else if (j.$ === "pap") {
      // [clo, x]: the args so far, then x
      this.begin(j.label, 2);
      const clo = this.slot();
      const x = this.slot();
      const got = Array.from({ length: j.m }, (_, c) => {
        const s = this.slot();
        this.load({ s: clo });
        this.asm.push(32 * (c + 1));
        this.asm.op(OP.ADD, OP.MLOAD);
        this.store(s);
        return { s } as Opnd;
      });
      if (j.m + 1 < j.n) {
        const label = this.pap_label(j.k, j.m + 1, j.n);
        this.alloc([() => this.asm.ref(label), ...[...got, { s: x }].map((o) => () => this.load(o))]);
        this.finish({ tail: true });
      } else {
        this.ref(j.k, [...got, { s: x }].map((o) => this.probe("a", o)), { tail: true });
      }
    } else {
      this.begin(j.label, 2);
      const clo = this.slot();
      this.f.env.set(j.p.i, { s: this.slot() });
      for (const [i, v] of j.imms) {
        this.f.env.set(i, { v });
      }
      j.caps.forEach((i, c) => {
        const s = this.slot();
        this.load({ s: clo });
        this.asm.push(32 * (c + 1));
        this.asm.op(OP.ADD, OP.MLOAD);
        this.store(s);
        this.f.env.set(i, { s });
      });
      this.expr(j.body, [], { tail: true });
    }
  }

  // Program

  program(mode: Mode): Uint8Array {
    if (STATIC && this.statics === undefined) {
      // a first compile finds the call graph: a def that cannot reach itself
      // (a closure's code may call any def a closure's code calls) gets a
      // static frame
      const g0 = new Gen(this.book);
      g0.statics = new Set();
      g0.runtime = this.runtime;
      g0.program(mode);
      const reach = (from: string): Set<string> => {
        const seen = new Set<string>();
        const todo = [...(g0.calls.get(from) ?? [])];
        while (todo.length > 0) {
          const k = todo.pop() as string;
          if (!seen.has(k)) {
            seen.add(k);
            todo.push(...(g0.calls.get(k) ?? []));
          }
        }
        return seen;
      };
      this.statics = new Set([...g0.calls.keys(), ...[...g0.calls.values()].flatMap((s) => [...s])]
        .filter((k) => k !== "*closures*" && k !== "ENTRY" && !reach(k).has(k)
          && this.book.tlds[k]?.$ === "Def" && def_live(this.def_of(k) as Bend.Def).length <= 32));
    }
    this.mode = mode;
    const io = mode !== "pure";
    const a = this.asm;
    a.lazy(() => this.stack_base());
    a.op(OP.PUSH0, OP.MSTORE);
    // the entry frame's caller is itself (a tail call into a static frame
    // restores FP from there)
    a.lazy(() => this.stack_base());
    a.op(OP.DUP1, OP.MSTORE);
    a.lazy(() => this.heap());
    a.push(M_HP);
    a.op(OP.MSTORE);
    a.ref("END");
    a.lazy(() => this.stack_base() + 32n);
    a.op(OP.MSTORE);
    a.lazy(() => this.heap());
    a.lazy(() => this.stack_base() + 64n);
    a.op(OP.MSTORE);
    // where a static function's dynamic callees start, till one sets it
    a.lazy(() => this.stack_base());
    a.push(this.glob("top"));
    a.op(OP.MSTORE);
    // the Emit continuation's closure word, when direct style used it
    a.items.push({ k: "kemit", g: this });
    a.ref("ENTRY");
    a.op(OP.JUMP);
    // RET: [v] -> back to the caller's frame
    a.label("RET");
    a.op(OP.PUSH0, OP.MLOAD, OP.DUP1);
    a.push(32);
    a.op(OP.ADD, OP.MLOAD, OP.SWAP1, OP.MLOAD, OP.PUSH0, OP.MSTORE, OP.JUMP);
    // the entry: main, or main applied to R and a k that Emits
    const entry = mode === "run" || mode === "init" ? mode : "main";
    const body: HTerm = io
      ? Bend.App(Bend.App(Bend.Ref(entry), Bend.Lit("U32", 0)),
        Bend.Lam("x", 0, (x: HTerm) => Bend.Ctr("Emit", [x])) as HTerm)
      : Bend.Ref("main");
    this.begin("ENTRY", 0);
    this.expr(body, [], { tail: true });
    while (this.jobs.length > 0) {
      this.job(this.jobs.shift() as Job);
    }
    // the ends, past the code that may reach them: an error only if
    // something jumps to it, and a contract's end with no Halt or Exit to
    // report (no IO.die, IO.exit) a plain STOP or return
    const refs = new Set(a.items.flatMap((it) => it.k === "ref" ? [it.l] : []));
    if (refs.has("NATOVF")) {
      a.label("NATOVF");
      revert_text(a, "bend: a Nat past 2^256-1");
    }
    if (refs.has("DEEP")) {
      a.label("DEEP");
      revert_text(a, "bend: an array past the deepest block class 31 (depth"
        + " + log2 words per cell)");
    }
    a.label("END");
    if (io && (mode === "io" || this.halts || !this.direct)) {
      this.end_io();
    } else if (io) {
      // [op]: an Emit, as nothing here halts
      a.op(OP.POP);
      this.end_contract();
    } else {
      // the root at R0, then all of memory up to HP
      set_reg(a, 0);
      a.push(M_HP);
      a.op(OP.MLOAD, OP.PUSH0, OP.RETURN);
    }
    // a routine may call another
    for (const done = new Set<string>(); done.size < this.routines.size;) {
      for (const r of [...this.routines].filter((r) => !done.has(r))) {
        done.add(r);
        ROUTINES[r](this);
      }
    }
    if (mode === "init") {
      this.asm.data.push(...this.runtime);
    }
    return a.assemble();
  }

  // a contract's end: a call returns nothing (Evm.ret returns at once); a
  // deploy returns the runtime, which ends the data
  end_contract(): void {
    const a = this.asm;
    if (this.mode === "run") {
      a.op(OP.STOP);
    } else if (this.mode === "init") {
      const n = this.runtime.length;
      a.push(n);
      a.ref("TAIL", -n);
      a.op(OP.PUSH0, OP.CODECOPY);
      a.push(n);
      a.op(OP.PUSH0, OP.RETURN);
    }
  }

  // An Emit returns the output; a Halt, or an Exit of a nonzero code,
  // reverts with Halt(code, output, message), so the output survives.
  end_io(): void {
    const a = this.asm;
    const [halt, exit, emit, fail] = ["halt", "exit", "emit", "fail"].map((x) => a.fresh(x));
    // [op]
    a.op(OP.DUP1, OP.MLOAD, OP.DUP1);
    a.push(this.tag("Halt"));
    a.op(OP.EQ);
    a.ref(halt);
    a.op(OP.JUMPI);
    a.push(this.tag("Exit"));
    a.op(OP.EQ);
    a.ref(exit);
    a.op(OP.JUMPI);
    a.label(emit);
    a.op(OP.POP);
    this.end_contract();
    this.leaf("flush", []);
    a.push(M_HP);
    a.op(OP.MLOAD, OP.SWAP1, OP.SUB);
    a.push(M_HP);
    a.op(OP.MLOAD, OP.RETURN);
    // Halt: [op, tag]: R3 = code, R4 = message
    a.label(halt);
    a.op(OP.POP, OP.DUP1);
    a.push(32);
    a.op(OP.ADD, OP.MLOAD);
    set_reg(a, 3);
    a.push(64);
    a.op(OP.ADD, OP.MLOAD);
    set_reg(a, 4);
    a.ref(fail);
    a.op(OP.JUMP);
    // Exit: [op]: code 0 is an Emit
    a.label(exit);
    a.op(OP.DUP1);
    a.push(32);
    a.op(OP.ADD, OP.MLOAD, OP.DUP1, OP.ISZERO);
    a.ref(emit);
    a.op(OP.JUMPI);
    set_reg(a, 3);
    a.op(OP.POP);
    a.push(this.tag("SNil"));
    set_reg(a, 4);
    // R8 = P, where the revert data starts; the output goes at P + 132
    a.label(fail);
    a.push(M_HP);
    a.op(OP.MLOAD, OP.DUP1);
    set_reg(a, 8);
    a.push(132);
    a.op(OP.ADD);
    a.push(M_HP);
    a.op(OP.MSTORE);
    this.leaf("flush", []);
    // [w'] -> its length at P + 100; R9 = the message's length word
    get_reg(a, 8);
    a.push(132);
    a.op(OP.ADD, OP.SWAP1, OP.SUB, OP.DUP1);
    get_reg(a, 8);
    a.push(100);
    a.op(OP.ADD, OP.MSTORE);
    pad(a);
    get_reg(a, 8);
    a.push(132);
    a.op(OP.ADD, OP.ADD);
    set_reg(a, 9);
    this.routines.add("utf8");
    const back = a.fresh("ret");
    a.ref(back);
    get_reg(a, 4);
    get_reg(a, 9);
    a.push(32);
    a.op(OP.ADD);
    a.ref("utf8");
    a.op(OP.JUMP);
    a.label(back);
    // [w''] -> the message's length at R9
    get_reg(a, 9);
    a.push(32);
    a.op(OP.ADD, OP.SWAP1, OP.SUB, OP.DUP1);
    get_reg(a, 9);
    a.op(OP.MSTORE);
    // the head: selector, code, the two offsets
    a.push(HALT_SEL);
    get_reg(a, 8);
    a.op(OP.MSTORE);
    get_reg(a, 3);
    get_reg(a, 8);
    a.push(4);
    a.op(OP.ADD, OP.MSTORE);
    a.push(0x60);
    get_reg(a, 8);
    a.push(36);
    a.op(OP.ADD, OP.MSTORE);
    get_reg(a, 8);
    a.push(4);
    a.op(OP.ADD);
    get_reg(a, 9);
    a.op(OP.SUB);
    get_reg(a, 8);
    a.push(68);
    a.op(OP.ADD, OP.MSTORE);
    // [len''] -> revert(P, R9 + 32 + pad(len'') - P)
    pad(a);
    get_reg(a, 9);
    a.push(32);
    a.op(OP.ADD, OP.ADD);
    get_reg(a, 8);
    a.op(OP.SWAP1, OP.SUB);
    get_reg(a, 8);
    a.op(OP.REVERT);
  }
}

// [n] -> [n rounded up to a word]
function pad(a: Asm): void {
  a.push(31);
  a.op(OP.ADD);
  a.push(~31n);
  a.op(OP.AND);
}

// Halt(uint256 code, bytes output, string message)
const HALT_SEL = 0xfee28682n << 224n;

// A revert's data is Solidity's Error(string): its selector, the string's
// offset (32), its length and its bytes, padded to a word.
const ERROR_SEL = 0x08c379a0n << 224n;

// reverts with s as an Error(string), built at HP
function revert_text(a: Asm, s: string): void {
  const bs = new TextEncoder().encode(s);
  for (let i = 0; i < bs.length; i += 32) {
    let w = 0n;
    for (let j = 0; j < 32; j++) {
      w = (w << 8n) | BigInt(bs[i + j] ?? 0);
    }
    a.push(w);
    a.push(M_HP);
    a.op(OP.MLOAD);
    a.push(68 + i);
    a.op(OP.ADD, OP.MSTORE);
  }
  a.push(bs.length);
  error_head(a);
}

// [len] of the bytes at HP + 68 -> revert with them as an Error(string)
function error_head(a: Asm): void {
  a.push(M_HP);
  a.op(OP.MLOAD);
  a.push(36);
  a.op(OP.ADD, OP.MSTORE);
  a.push(32);
  a.push(M_HP);
  a.op(OP.MLOAD);
  a.push(4);
  a.op(OP.ADD, OP.MSTORE);
  a.push(ERROR_SEL);
  a.push(M_HP);
  a.op(OP.MLOAD, OP.MSTORE);
  // size: 68 + the length rounded up to a word
  a.push(M_HP);
  a.op(OP.MLOAD);
  a.push(36);
  a.op(OP.ADD, OP.MLOAD);
  a.push(31);
  a.op(OP.ADD);
  a.push(~31n);
  a.op(OP.AND);
  a.push(68);
  a.op(OP.ADD);
  a.push(M_HP);
  a.op(OP.MLOAD, OP.REVERT);
}

// what a revert says: a Halt's code, output and message, an Error's
// message (code 1), or the data as text
export function evm_error(ret: Uint8Array): { code: number; out: string; msg: string } {
  const text = (b: Uint8Array) => new TextDecoder().decode(b);
  const word = (at: number) => Number(BigInt("0x" + (evm_hex(ret.slice(at, at + 32)) || "0")));
  const bytes = (off: number) => ret.slice(4 + off + 32, 4 + off + 32 + word(4 + off));
  const sel = evm_hex(ret.slice(0, 4));
  if (sel === "fee28682" && ret.length >= 132) {
    return { code: word(4), out: text(bytes(word(36))), msg: text(bytes(word(68))) };
  }
  if (sel === "08c379a0" && ret.length >= 68) {
    return { code: 1, out: "", msg: text(bytes(word(4))) };
  }
  return { code: 1, out: "", msg: text(ret) };
}

// a function's frame and its calls' heads, in words
function need(f: Fn): number {
  return Math.max(f.max + 3 + f.out, 3 + f.tail);
}

// Routines
// ========

// A leaf routine takes [ret, args...] (the last arg on top), keeps its state
// in the scratch registers and leaves [result]. utf8 uses R5..R7, so flush
// (R0..R3) may call it.

function reg(i: number): number {
  return M_REG + 32 * i;
}

function set_reg(a: Asm, i: number): void {
  a.push(reg(i));
  a.op(OP.MSTORE);
}

function get_reg(a: Asm, i: number): void {
  a.push(reg(i));
  a.op(OP.MLOAD);
}

const ROUTINES: Record<string, (g: Gen) => void> = {
  // [list] -> RETURN of the list's words, laid from HP
  retw(g) {
    const a = g.asm;
    a.label("retw");
    a.push(M_HP);
    a.op(OP.MLOAD);
    g.words_at();
    g.span();
    a.op(OP.RETURN);
  },

  // [list, sel] -> REVERT of the 4-byte selector, then the list's words
  revertw(g) {
    const a = g.asm;
    a.label("revertw");
    a.push(224);
    a.op(OP.SHL);
    a.push(M_HP);
    a.op(OP.MLOAD, OP.MSTORE);
    a.push(M_HP);
    a.op(OP.MLOAD);
    a.push(4);
    a.op(OP.ADD);
    g.words_at();
    g.span();
    a.op(OP.REVERT);
  },

  // [ret, base, target] -> a frame at base (the caller's FP, ret, the
  // segment's end), then the target, there: a static function's call of a
  // dynamic one
  callb(g) {
    const a = g.asm;
    a.label("callb");
    a.op(OP.SWAP1, OP.PUSH0, OP.MLOAD, OP.DUP2, OP.MSTORE, OP.SWAP2, OP.DUP3);
    a.push(32);
    a.op(OP.ADD, OP.MSTORE, OP.PUSH0, OP.MLOAD);
    a.push(64);
    a.op(OP.ADD, OP.MLOAD, OP.DUP3);
    a.push(64);
    a.op(OP.ADD, OP.MSTORE, OP.SWAP1, OP.PUSH0, OP.MSTORE, OP.JUMP);
  },

  // [ret, n, need] -> back at ret, the frame moved on (segmove) first if
  // need bytes from FP pass its segment's end
  enter(g) {
    const a = g.asm;
    a.label("enter");
    a.op(OP.PUSH0, OP.MLOAD, OP.ADD, OP.PUSH0, OP.MLOAD);
    a.push(64);
    a.op(OP.ADD, OP.MLOAD, OP.SWAP1, OP.GT);
    a.ref("segmove");
    a.op(OP.JUMPI, OP.POP, OP.JUMP);
  },

  // [ret, fs, target] -> a frame at FP + fs (the caller's FP, ret, the
  // segment's end), then the target, there
  call(g) {
    const a = g.asm;
    a.label("call");
    a.op(OP.SWAP1, OP.PUSH0, OP.MLOAD, OP.ADD, OP.PUSH0, OP.MLOAD, OP.DUP2, OP.MSTORE,
      OP.SWAP2, OP.DUP3);
    a.push(32);
    a.op(OP.ADD, OP.MSTORE, OP.PUSH0, OP.MLOAD);
    a.push(64);
    a.op(OP.ADD, OP.MLOAD, OP.DUP3);
    a.push(64);
    a.op(OP.ADD, OP.MSTORE, OP.SWAP1, OP.PUSH0, OP.MSTORE, OP.JUMP);
  },

  // [ret, list, dst] -> [end]: the list's words from dst on
  words(g) {
    const a = g.asm;
    const [loop, done] = [a.fresh("loop"), a.fresh("done")];
    a.label("words");
    a.label(loop);
    a.op(OP.DUP2);
    a.push(g.tag("Nil"));
    a.op(OP.EQ);
    a.ref(done);
    a.op(OP.JUMPI, OP.DUP2);
    a.push(32);
    a.op(OP.ADD, OP.MLOAD, OP.DUP2, OP.MSTORE);
    a.push(32);
    a.op(OP.ADD, OP.SWAP1);
    a.push(64);
    a.op(OP.ADD, OP.MLOAD, OP.SWAP1);
    a.ref(loop);
    a.op(OP.JUMP);
    a.label(done);
    a.op(OP.SWAP1, OP.POP, OP.SWAP1, OP.JUMP);
  },

  // [ret] -> [0]: a log of the data from HP to R0, its topics the words
  // from R0 to R1 (up to four)
  log(g) {
    const a = g.asm;
    const ls = [0, 1, 2, 3, 4].map((n) => a.fresh("log" + String(n)));
    a.label("log");
    ls.forEach((l, n) => {
      get_reg(a, 0);
      get_reg(a, 1);
      a.op(OP.SUB);
      a.push(32 * n);
      a.op(OP.EQ);
      a.ref(l);
      a.op(OP.JUMPI);
    });
    revert_text(a, "bend: a log of more than four topics");
    ls.forEach((l, n) => {
      a.label(l);
      for (let i = n - 1; i >= 0; i--) {
        get_reg(a, 0);
        a.push(32 * i);
        a.op(OP.ADD, OP.MLOAD);
      }
      get_reg(a, 0);
      a.push(M_HP);
      a.op(OP.MLOAD, OP.SWAP1, OP.SUB);
      a.push(M_HP);
      a.op(OP.MLOAD, OP.LOG0 + n, OP.PUSH0, OP.SWAP1, OP.JUMP);
    });
  },

  // [ret, ok] -> Done{the return data's words} if ok, else Fail{them}
  rdata(g) {
    const a = g.asm;
    const [loop, done] = [a.fresh("loop"), a.fresh("done")];
    a.label("rdata");
    set_reg(a, 2);
    a.op(OP.RETURNDATASIZE, OP.DUP1);
    set_reg(a, 0);
    // the last word zeroed, then the data copied to HP
    a.op(OP.PUSH0);
    a.push(M_HP);
    a.op(OP.MLOAD);
    get_reg(a, 0);
    a.push(~31n);
    a.op(OP.AND, OP.ADD, OP.MSTORE, OP.PUSH0);
    a.push(M_HP);
    a.op(OP.MLOAD, OP.RETURNDATACOPY);
    // R1 = its start, HP past its words
    get_reg(a, 0);
    pad(a);
    a.push(M_HP);
    a.op(OP.MLOAD, OP.DUP1);
    set_reg(a, 1);
    a.op(OP.ADD, OP.DUP1);
    set_reg(a, 0);
    a.push(M_HP);
    a.op(OP.MSTORE);
    // the list, built from the last word: R3
    a.push(g.tag("Nil"));
    set_reg(a, 3);
    a.label(loop);
    get_reg(a, 0);
    get_reg(a, 1);
    a.op(OP.EQ);
    a.ref(done);
    a.op(OP.JUMPI);
    a.push(32);
    get_reg(a, 0);
    a.op(OP.SUB, OP.DUP1);
    set_reg(a, 0);
    a.op(OP.MLOAD);
    set_reg(a, 4);
    g.alloc([() => a.push(g.tag("Con")), () => get_reg(a, 4), () => get_reg(a, 3)]);
    set_reg(a, 3);
    a.ref(loop);
    a.op(OP.JUMP);
    a.label(done);
    const [ok, no] = [g.tag("Done"), g.tag("Fail")];
    g.alloc([() => {
      get_reg(a, 2);
      a.push(BigInt.asUintN(256, BigInt(ok - no)));
      a.op(OP.MUL);
      a.push(no);
      a.op(OP.ADD);
    }, () => get_reg(a, 3)]);
    a.op(OP.SWAP1, OP.JUMP);
  },
  // [ret, n] -> [], the frame's head and its n params moved to the next
  // segment, which becomes the frame's (R11 counts the params down)
  segmove(g) {
    const a = g.asm;
    const [loop, done] = [a.fresh("loop"), a.fresh("done")];
    a.label("segmove");
    set_reg(a, 11);
    g.leaf("segnext", []);
    for (const w of [0, 1]) {
      a.op(OP.PUSH0, OP.MLOAD);
      a.push(32 * w);
      a.op(OP.ADD, OP.MLOAD, OP.DUP2);
      a.push(32 * w);
      a.op(OP.ADD, OP.MSTORE);
    }
    a.label(loop);
    get_reg(a, 11);
    a.op(OP.ISZERO);
    a.ref(done);
    a.op(OP.JUMPI);
    get_reg(a, 11);
    a.push(1);
    a.op(OP.SWAP1, OP.SUB, OP.DUP1);
    set_reg(a, 11);
    a.push(5);
    a.op(OP.SHL);
    a.push(96);
    a.op(OP.ADD, OP.DUP1, OP.PUSH0, OP.MLOAD, OP.ADD, OP.MLOAD, OP.SWAP1, OP.DUP3,
      OP.ADD, OP.MSTORE);
    a.ref(loop);
    a.op(OP.JUMP);
    a.label(done);
    a.op(OP.DUP1);
    a.lazy(() => BigInt(32 * g.seg()));
    a.op(OP.ADD, OP.DUP2);
    a.push(64);
    a.op(OP.ADD, OP.MSTORE, OP.PUSH0, OP.MSTORE, OP.JUMP);
  },

  // [ret] -> the segment after this frame's, made on the heap the first time
  segnext(g) {
    const a = g.asm;
    const made = a.fresh("made");
    a.label("segnext");
    a.op(OP.PUSH0, OP.MLOAD);
    a.push(64);
    a.op(OP.ADD, OP.MLOAD);
    a.push(32);
    a.op(OP.SWAP1, OP.SUB, OP.DUP1);
    set_reg(a, 0);
    a.op(OP.MLOAD, OP.DUP1);
    a.ref(made);
    a.op(OP.JUMPI, OP.POP);
    a.push(M_HP);
    a.op(OP.MLOAD, OP.DUP1);
    a.lazy(() => BigInt(32 * g.seg()));
    a.op(OP.ADD);
    a.push(M_HP);
    a.op(OP.MSTORE, OP.DUP1);
    get_reg(a, 0);
    a.op(OP.MSTORE);
    a.label(made);
    a.op(OP.SWAP1, OP.JUMP);
  },

  // [ret, off, n] -> the String of the n code points at code offset off
  mkstr(g) {
    const a = g.asm;
    const [loop, done] = [a.fresh("loop"), a.fresh("done")];
    a.label("mkstr");
    set_reg(a, 1);
    set_reg(a, 0);
    a.push(g.tag("SNil"));
    set_reg(a, 2);
    a.label(loop);
    get_reg(a, 1);
    a.op(OP.ISZERO);
    a.ref(done);
    a.op(OP.JUMPI);
    get_reg(a, 1);
    a.push(1);
    a.op(OP.SWAP1, OP.SUB, OP.DUP1);
    set_reg(a, 1);
    // codecopy(M_CHR, off + 4 * i, 4)
    a.push(4);
    a.op(OP.SWAP1);
    a.push(2);
    a.op(OP.SHL);
    get_reg(a, 0);
    a.op(OP.ADD);
    a.push(M_CHR);
    a.op(OP.CODECOPY);
    g.alloc([() => a.push(g.tag("SCon")), () => {
      a.push(M_CHR);
      a.op(OP.MLOAD);
      a.push(224);
      a.op(OP.SHR);
    }, () => get_reg(a, 2)]);
    set_reg(a, 2);
    a.ref(loop);
    a.op(OP.JUMP);
    a.label(done);
    get_reg(a, 2);
    a.op(OP.SWAP1, OP.JUMP);
  },

  // [ret] -> the calldata as a List<String>: NUL-separated UTF-8 strings.
  // Each list is built forward from a dummy head cell, by its last tail:
  // R0 = position, R2 = list tail field, R3 = string tail field, R4 = the
  // string's dummy head, R5 = the char being read
  args(g) {
    const a = g.asm;
    const L = ["outer", "inner", "endstr", "done", "b2", "b3", "b4", "put", "skip"]
      .map((x) => a.fresh(x));
    const [outer, inner, endstr, done, b2, b3, b4, put, skip] = L;
    const byte_at = () => {
      // calldata byte at R0, then R0 += 1
      get_reg(a, 0);
      a.op(OP.CALLDATALOAD);
      a.push(248);
      a.op(OP.SHR);
      get_reg(a, 0);
      a.push(1);
      a.op(OP.ADD);
      set_reg(a, 0);
    };
    const cont = () => {
      // R5 = (R5 << 6) | (next byte & 0x3f)
      get_reg(a, 5);
      a.push(6);
      a.op(OP.SHL);
      byte_at();
      a.push(0x3f);
      a.op(OP.AND, OP.OR);
      set_reg(a, 5);
    };
    a.label("args");
    a.push(0);
    set_reg(a, 0);
    g.alloc([() => a.push(g.tag("Con")), () => a.push(0), () => a.push(g.tag("Nil"))]);
    a.op(OP.DUP1);
    set_reg(a, 6);
    a.push(64);
    a.op(OP.ADD);
    set_reg(a, 2);
    a.label(outer);
    get_reg(a, 0);
    a.op(OP.CALLDATASIZE, OP.GT, OP.ISZERO);
    a.ref(done);
    a.op(OP.JUMPI);
    g.alloc([() => a.push(g.tag("SCon")), () => a.push(0), () => a.push(g.tag("SNil"))]);
    a.op(OP.DUP1);
    set_reg(a, 4);
    a.push(64);
    a.op(OP.ADD);
    set_reg(a, 3);
    a.label(inner);
    get_reg(a, 0);
    a.op(OP.CALLDATASIZE, OP.GT, OP.ISZERO);
    a.ref(endstr);
    a.op(OP.JUMPI);
    byte_at();
    a.op(OP.DUP1, OP.ISZERO);
    a.ref(skip);
    a.op(OP.JUMPI);
    // [b]
    a.op(OP.DUP1);
    set_reg(a, 5);
    a.push(0x80);
    a.op(OP.GT);
    a.ref(put);
    a.op(OP.JUMPI);
    get_reg(a, 5);
    a.push(0xe0);
    a.op(OP.GT, OP.ISZERO);
    a.ref(b3);
    a.op(OP.JUMPI);
    a.label(b2);
    get_reg(a, 5);
    a.push(0x1f);
    a.op(OP.AND);
    set_reg(a, 5);
    cont();
    a.ref(put);
    a.op(OP.JUMP);
    a.label(b3);
    get_reg(a, 5);
    a.push(0xf0);
    a.op(OP.GT, OP.ISZERO);
    a.ref(b4);
    a.op(OP.JUMPI);
    get_reg(a, 5);
    a.push(0x0f);
    a.op(OP.AND);
    set_reg(a, 5);
    cont();
    cont();
    a.ref(put);
    a.op(OP.JUMP);
    a.label(b4);
    get_reg(a, 5);
    a.push(0x07);
    a.op(OP.AND);
    set_reg(a, 5);
    cont();
    cont();
    cont();
    a.label(put);
    // append Chr R5 to the string
    g.alloc([() => a.push(g.tag("SCon")), () => get_reg(a, 5), () => a.push(g.tag("SNil"))]);
    a.op(OP.DUP1);
    get_reg(a, 3);
    a.op(OP.MSTORE);
    a.push(64);
    a.op(OP.ADD);
    set_reg(a, 3);
    a.ref(inner);
    a.op(OP.JUMP);
    a.label(skip);
    a.op(OP.POP);
    a.label(endstr);
    // append the string to the list
    g.alloc([() => a.push(g.tag("Con")), () => {
      get_reg(a, 4);
      a.push(64);
      a.op(OP.ADD, OP.MLOAD);
    }, () => a.push(g.tag("Nil"))]);
    a.op(OP.DUP1);
    get_reg(a, 2);
    a.op(OP.MSTORE);
    a.push(64);
    a.op(OP.ADD);
    set_reg(a, 2);
    a.ref(outer);
    a.op(OP.JUMP);
    a.label(done);
    get_reg(a, 6);
    a.push(64);
    a.op(OP.ADD, OP.MLOAD);
    a.op(OP.SWAP1, OP.JUMP);
  },

  // [ret, x] -> the Word(32n) of x, its least bit first
  n2w(g) {
    const a = g.asm;
    const [loop, done] = [a.fresh("loop"), a.fresh("done")];
    a.label("n2w");
    set_reg(a, 0);
    a.push(32);
    set_reg(a, 1);
    a.push(g.tag("WNil"));
    set_reg(a, 2);
    a.label(loop);
    get_reg(a, 1);
    a.op(OP.ISZERO);
    a.ref(done);
    a.op(OP.JUMPI);
    get_reg(a, 1);
    a.push(1);
    a.op(OP.SWAP1, OP.SUB);
    set_reg(a, 1);
    g.alloc([() => a.push(g.tag("WCon")), () => {
      get_reg(a, 0);
      get_reg(a, 1);
      a.op(OP.SHR);
      a.push(1);
      a.op(OP.AND);
    }, () => get_reg(a, 2)]);
    set_reg(a, 2);
    a.ref(loop);
    a.op(OP.JUMP);
    a.label(done);
    get_reg(a, 2);
    a.op(OP.SWAP1, OP.JUMP);
  },

  // [ret, w] -> the number a Word spells, its head the least bit
  w2n(g) {
    const a = g.asm;
    const [loop, done] = [a.fresh("loop"), a.fresh("done")];
    a.label("w2n");
    set_reg(a, 0);
    a.push(0);
    set_reg(a, 1);
    a.push(0);
    set_reg(a, 2);
    a.label(loop);
    get_reg(a, 0);
    a.push(MIN_HEAP);
    a.op(OP.GT);
    a.ref(done);
    a.op(OP.JUMPI);
    // acc |= bit << j
    get_reg(a, 0);
    a.push(32);
    a.op(OP.ADD, OP.MLOAD);
    get_reg(a, 2);
    a.op(OP.SHL);
    get_reg(a, 1);
    a.op(OP.OR);
    set_reg(a, 1);
    get_reg(a, 2);
    a.push(1);
    a.op(OP.ADD);
    set_reg(a, 2);
    get_reg(a, 0);
    a.push(64);
    a.op(OP.ADD, OP.MLOAD);
    set_reg(a, 0);
    a.ref(loop);
    a.op(OP.JUMP);
    a.label(done);
    get_reg(a, 1);
    a.op(OP.SWAP1, OP.JUMP);
  },

  // [ret, s, w] -> writes the String s as UTF-8 at w; leaves [w']
  utf8(g) {
    const a = g.asm;
    const [loop, done, b2, b3, b4] = ["loop", "done", "b2", "b3", "b4"].map((x) => a.fresh(x));
    a.label("utf8");
    set_reg(a, 6);
    set_reg(a, 5);
    a.label(loop);
    get_reg(a, 5);
    a.push(MIN_HEAP);
    a.op(OP.GT);
    a.ref(done);
    a.op(OP.JUMPI);
    get_reg(a, 5);
    a.push(32);
    a.op(OP.ADD, OP.MLOAD);
    set_reg(a, 7);
    get_reg(a, 5);
    a.push(64);
    a.op(OP.ADD, OP.MLOAD);
    set_reg(a, 5);
    // a surrogate or a code point past U+10FFFF is U+FFFD
    get_reg(a, 7);
    a.push(0x10ffff);
    a.op(OP.LT);
    get_reg(a, 7);
    a.push(0xd800);
    a.op(OP.SWAP1, OP.SUB);
    a.push(0x800);
    a.op(OP.GT, OP.OR, OP.ISZERO);
    const scalar = a.fresh("scalar");
    a.ref(scalar);
    a.op(OP.JUMPI);
    a.push(0xfffd);
    set_reg(a, 7);
    a.label(scalar);
    // one byte
    get_reg(a, 7);
    a.push(0x80);
    a.op(OP.GT, OP.ISZERO);
    a.ref(b2);
    a.op(OP.JUMPI);
    byte(a, () => get_reg(a, 7));
    a.ref(loop);
    a.op(OP.JUMP);
    a.label(b2);
    get_reg(a, 7);
    a.push(0x800);
    a.op(OP.GT, OP.ISZERO);
    a.ref(b3);
    a.op(OP.JUMPI);
    byte(a, () => cp_bits(a, 6, 0x1f, 0xc0));
    byte(a, () => cp_bits(a, 0, 0x3f, 0x80));
    a.ref(loop);
    a.op(OP.JUMP);
    a.label(b3);
    get_reg(a, 7);
    a.push(0x10000);
    a.op(OP.GT, OP.ISZERO);
    a.ref(b4);
    a.op(OP.JUMPI);
    byte(a, () => cp_bits(a, 12, 0x0f, 0xe0));
    byte(a, () => cp_bits(a, 6, 0x3f, 0x80));
    byte(a, () => cp_bits(a, 0, 0x3f, 0x80));
    a.ref(loop);
    a.op(OP.JUMP);
    a.label(b4);
    byte(a, () => cp_bits(a, 18, 0x07, 0xf0));
    byte(a, () => cp_bits(a, 12, 0x3f, 0x80));
    byte(a, () => cp_bits(a, 6, 0x3f, 0x80));
    byte(a, () => cp_bits(a, 0, 0x3f, 0x80));
    a.ref(loop);
    a.op(OP.JUMP);
    a.label(done);
    get_reg(a, 6);
    a.op(OP.SWAP1, OP.JUMP);
  },

  // [ret] -> writes the output, oldest first, at HP; an err line is a LOG0
  // instead; leaves [w'] (the end of what it wrote)
  flush(g) {
    g.routines.add("utf8");
    const a = g.asm;
    const [rev, rdone, loop, done, nl, err, next] =
      ["rev", "rdone", "loop", "done", "nl", "err", "next"].map((x) => a.fresh(x));
    a.label("flush");
    // reverse the list: R0 = cur, R1 = prev
    a.push(M_OUT);
    a.op(OP.MLOAD);
    set_reg(a, 0);
    a.push(0);
    set_reg(a, 1);
    a.label(rev);
    get_reg(a, 0);
    a.op(OP.ISZERO);
    a.ref(rdone);
    a.op(OP.JUMPI);
    get_reg(a, 0);
    a.push(64);
    a.op(OP.ADD, OP.MLOAD); // [next]
    get_reg(a, 1);
    get_reg(a, 0);
    a.push(64);
    a.op(OP.ADD, OP.MSTORE); // cur.next = prev
    get_reg(a, 0);
    set_reg(a, 1);
    set_reg(a, 0);
    a.ref(rev);
    a.op(OP.JUMP);
    a.label(rdone);
    // R0 = cell, R2 = w
    get_reg(a, 1);
    set_reg(a, 0);
    a.push(M_HP);
    a.op(OP.MLOAD);
    set_reg(a, 2);
    a.label(loop);
    get_reg(a, 0);
    a.op(OP.ISZERO);
    a.ref(done);
    a.op(OP.JUMPI);
    // write the text at w
    const back = a.fresh("ret");
    a.ref(back);
    get_reg(a, 0);
    a.op(OP.MLOAD);
    get_reg(a, 2);
    a.ref("utf8");
    a.op(OP.JUMP);
    a.label(back);
    // [w']
    get_reg(a, 0);
    a.push(32);
    a.op(OP.ADD, OP.MLOAD); // [w', flag]
    a.op(OP.DUP1);
    a.push(2);
    a.op(OP.EQ);
    a.ref(err);
    a.op(OP.JUMPI);
    a.ref(nl);
    a.op(OP.JUMPI);
    set_reg(a, 2);
    a.ref(next);
    a.op(OP.JUMP);
    a.label(nl);
    // [w'] -> w'[0] = '\n'
    a.push(10);
    a.op(OP.DUP2, OP.MSTORE8);
    a.push(1);
    a.op(OP.ADD);
    set_reg(a, 2);
    a.ref(next);
    a.op(OP.JUMP);
    a.label(err);
    // [w', 2] -> log0(w, w' - w), w unchanged
    a.op(OP.POP);
    get_reg(a, 2);
    a.op(OP.SWAP1, OP.SUB);
    get_reg(a, 2);
    a.op(OP.LOG0);
    a.label(next);
    get_reg(a, 0);
    a.push(64);
    a.op(OP.ADD, OP.MLOAD);
    set_reg(a, 0);
    a.ref(loop);
    a.op(OP.JUMP);
    a.label(done);
    get_reg(a, 2);
    a.op(OP.SWAP1, OP.JUMP);
  },
};

// pushes ((R7 >> sh) & mask) | top
function cp_bits(a: Asm, sh: number, mask: number, top: number): void {
  get_reg(a, 7);
  if (sh > 0) {
    a.push(sh);
    a.op(OP.SHR);
  }
  a.push(mask);
  a.op(OP.AND);
  a.push(top);
  a.op(OP.OR);
}

// writes the byte v pushes at R6, then R6 += 1
function byte(a: Asm, v: () => void): void {
  v();
  get_reg(a, 6);
  a.op(OP.MSTORE8);
  get_reg(a, 6);
  a.push(1);
  a.op(OP.ADD);
  set_reg(a, 6);
}

// Intrinsics
// ==========

// Base defs the EVM computes in a few opcodes: their args sit on the stack,
// the first on top.

function intrinsics(g: Gen): Record<Name, Intrinsic> {
  const op = (n: number, ...os: number[]): Intrinsic =>
    ({ n, emit: (g) => g.asm.op(...os) });
  const u32 = (n: number, ...os: number[]): Intrinsic =>
    ({ n, emit: (g) => { g.asm.op(...os); g.asm.push(U32_MASK); g.asm.op(OP.AND); } });
  const cmp = (n: number): Intrinsic => ({ n, emit: (g) => {
    // [b, a]: (a > b) + (a >= b) picks LT, EQ or GT
    const a = g.asm;
    a.op(OP.DUP2, OP.DUP2, OP.LT, OP.ISZERO, OP.SWAP2, OP.LT, OP.ADD);
    a.push(g.tag("LT"));
    a.op(OP.ADD);
  } });
  void g;
  return Object.setPrototypeOf({
    "U32.add": u32(2, OP.ADD),
    "U32.sub": u32(2, OP.SUB),
    "U32.mul": u32(2, OP.MUL),
    "U32.div": op(2, OP.DIV),
    "U32.mod": { n: 2, emit: modz },
    "U32.and": op(2, OP.AND),
    "U32.or": op(2, OP.OR),
    "U32.xor": op(2, OP.XOR),
    "U32.not": u32(1, OP.NOT),
    "U32.inc": { n: 1, emit: (g) => { g.asm.push(1); g.asm.op(OP.ADD); g.asm.push(U32_MASK); g.asm.op(OP.AND); } },
    "U32.shl": { n: 1, emit: (g) => { g.asm.push(1); g.asm.op(OP.SHL); g.asm.push(U32_MASK); g.asm.op(OP.AND); } },
    "U32.shr": { n: 1, emit: (g) => { g.asm.push(1); g.asm.op(OP.SHR); } },
    "U32.shln": u32(2, OP.SWAP1, OP.SHL),
    "U32.shrn": op(2, OP.SWAP1, OP.SHR),
    "U32.is_zero": op(1, OP.ISZERO),
    "U32.is_eq": op(2, OP.EQ),
    "U32.is_ne": op(2, OP.EQ, OP.ISZERO),
    "U32.is_lt": op(2, OP.LT),
    "U32.is_le": op(2, OP.GT, OP.ISZERO),
    "U32.is_gt": op(2, OP.GT),
    "U32.is_ge": op(2, OP.LT, OP.ISZERO),
    "U32.cmp": cmp(2),
    "U32.pow": u32(2, OP.EXP),
    "U32.to_nat": op(1),
    "U32.from_nat": { n: 1, emit: (g) => { g.asm.push(U32_MASK); g.asm.op(OP.AND); } },
    "Nat.add": { n: 2, emit: (g) => {
      // [b, a] -> a + b, past 2^256 if it wraps under a
      const a = g.asm;
      a.op(OP.DUP1, OP.SWAP2, OP.ADD, OP.DUP1, OP.SWAP2, OP.GT);
      a.ref("NATOVF");
      a.op(OP.JUMPI);
    } },
    "Nat.mul": { n: 2, emit: (g) => {
      // [b, a] -> a * b, past 2^256 unless a is 0 or (a * b) / a is b
      const a = g.asm;
      a.op(OP.DUP2, OP.DUP2, OP.MUL, OP.SWAP2, OP.DUP2, OP.DUP4, OP.DIV, OP.EQ,
        OP.SWAP1, OP.ISZERO, OP.OR, OP.ISZERO);
      a.ref("NATOVF");
      a.op(OP.JUMPI);
    } },
    "Nat.double": { n: 1, emit: (g) => {
      const a = g.asm;
      a.op(OP.DUP1);
      a.push(255);
      a.op(OP.SHR);
      a.ref("NATOVF");
      a.op(OP.JUMPI);
      a.push(1);
      a.op(OP.SHL);
    } },
    "Nat.sub": { n: 2, emit: (g) => {
      // [b, a] -> a < b ? 0 : a - b
      const a = g.asm;
      const z = a.fresh("z");
      const d = a.fresh("d");
      a.op(OP.DUP2, OP.DUP2, OP.LT);
      a.ref(z);
      a.op(OP.JUMPI, OP.SUB);
      a.ref(d);
      a.op(OP.JUMP);
      a.label(z);
      a.op(OP.POP, OP.POP, OP.PUSH0);
      a.label(d);
    } },
    "Nat.cmp": cmp(2),
    "Nat.is_lt": op(2, OP.LT),
    "Nat.is_eq": op(2, OP.EQ),
    "Nat.is_ne": op(2, OP.EQ, OP.ISZERO),
    "Nat.is_le": op(2, OP.GT, OP.ISZERO),
    "Nat.is_gt": op(2, OP.GT),
    "Nat.is_ge": op(2, OP.LT, OP.ISZERO),
    "Nat.min": { n: 2, emit: (g) => minmax(g, OP.LT) },
    "Nat.max": { n: 2, emit: (g) => minmax(g, OP.GT) },
    "Nat.div": op(2, OP.DIV),
    "Nat.divmod": { n: 2, emit: (g) => {
      // [b, a] -> (a / b, a % b), (0, a) when b is 0
      const a = g.asm;
      a.op(OP.DUP2, OP.DUP2, OP.DIV, OP.SWAP2, OP.SWAP1);
      modz(g);
      set_reg(a, 1);
      set_reg(a, 0);
      g.alloc([() => a.push(g.tag("Tuple")), () => get_reg(a, 0), () => get_reg(a, 1)]);
    } },
    "Nat.mod": { n: 2, emit: modz },
    "Bool.not": op(1, OP.ISZERO),
    "Bool.and": op(2, OP.AND),
    "Bool.or": op(2, OP.OR),
    "Bool.xor": op(2, OP.XOR),
  } satisfies Record<Name, Intrinsic>, null);
}

// [b, a] -> b == 0 ? a : a % b
function modz(g: Gen): void {
  const a = g.asm;
  const z = a.fresh("z");
  const d = a.fresh("d");
  a.op(OP.DUP2, OP.ISZERO);
  a.ref(z);
  a.op(OP.JUMPI, OP.MOD);
  a.ref(d);
  a.op(OP.JUMP);
  a.label(z);
  a.op(OP.SWAP1, OP.POP);
  a.label(d);
}

// [b, a] -> a (lt or gt) b ? a : b
function minmax(g: Gen, cmp: number): void {
  const a = g.asm;
  const keep = a.fresh("keep");
  a.op(OP.DUP2, OP.DUP2, cmp);
  a.ref(keep);
  a.op(OP.JUMPI, OP.SWAP1);
  a.label(keep);
  a.op(OP.SWAP1, OP.POP);
}

// the output effects, by flag: 0 no newline, 1 a line, 2 a stderr line
const PRINTS = new Map([["IO.write", 0], ["IO.print", 1], ["IO.print_err", 2]]);

// Atomics
// =======

// Array.atomic.op(a, i, v), run alone, is Array.swap(a, i, op(old, v)) for
// the old a[i] that Array.get reads: (the array, old).

const call = (k: Name, ...xs: HTerm[]): HTerm =>
  xs.reduce((f, x) => Bend.App(f, x), Bend.Ref(k) as HTerm);

const pick = (c: HTerm, t: HTerm, f: HTerm): HTerm =>
  Bend.App(Bend.Mat("False", f, Bend.Mat("True", t, { $: "Efq" })), c);

function atomic(n: number, op: (old: HTerm, xs: HTerm[]) => HTerm):
  { n: number; term: (xs: HTerm[]) => HTerm } {
  return { n, term: ([a, i, ...xs]) => Bend.App(Bend.Mat("Tuple",
    Bend.Lam("a", 0, (a1: HTerm) => Bend.Lam("old", 0, (old: HTerm) =>
      call("Array.swap", Bend.Ref("U32"), a1, i, op(old, xs)))) as HTerm,
    { $: "Efq" }), call("Array.get", Bend.Ref("U32"), a, i)) };
}

const ATOMIC: Record<Name, { n: number; term: (xs: HTerm[]) => HTerm }> =
  Object.setPrototypeOf({
    "Array.atomic.add": atomic(3, (o, [v]) => call("U32.add", o, v)),
    "Array.atomic.and": atomic(3, (o, [v]) => call("U32.and", o, v)),
    "Array.atomic.or": atomic(3, (o, [v]) => call("U32.or", o, v)),
    "Array.atomic.xor": atomic(3, (o, [v]) => call("U32.xor", o, v)),
    "Array.atomic.min": atomic(3, (o, [v]) => pick(call("U32.is_lt", o, v), o, v)),
    "Array.atomic.max": atomic(3, (o, [v]) => pick(call("U32.is_lt", o, v), v, o)),
    "Array.atomic.exch": atomic(3, (_, [v]) => v),
    "Array.atomic.cas": atomic(4, (o, [x, v]) => pick(call("U32.is_eq", o, x), v, o)),
  }, null);

// Own
// ===

// Base defs the EVM gives a body of its own, same in value: Array.new
// shares its two halves (cells are immutable trees), so a depth d costs d
// nodes, not 2^d; past depth 31 it fails as the other runtimes do.

const OWN: Record<Name, (g: Gen) => HTerm> = Object.setPrototypeOf({
  "Array.new": (g: Gen) => Bend.Lam("T", 0, (T: HTerm) =>
    Bend.Lam("d", 0, (d: HTerm) => Bend.Lam("v", 0, (v: HTerm) =>
      Bend.App(Bend.Mat("Zero", Bend.Ctr("ALeaf", [v]),
        Bend.Mat("Succ", Bend.Lam("p", 0, (p: HTerm) =>
          Bend.App(Bend.Mat("False",
            Bend.Let(["h"], [0], [call("Array.new", T, p, v)],
              ([h]: HTerm[]) => Bend.Ctr("ANode", [h, h])),
            Bend.Mat("True", call("IO~deep"), { $: "Efq" })),
          call("Nat.is_gt", p, Bend.Lit("Nat", 30)))) as HTerm,
        { $: "Efq" })), d)) as HTerm) as HTerm) as HTerm,
}, null);

// Defs
// ====

let BASE_SRC: string | undefined;
const BASE_FILES = new WeakMap<object, boolean>();

// whether k is Base's own (a file may define a Nat of its own)
function is_base(book: Bend.Book, k: Name): boolean {
  const file = book.tlds[k]?.T.s?.file;
  if (file === undefined) {
    return false;
  }
  let yes = BASE_FILES.get(file);
  if (yes === undefined) {
    BASE_SRC ??= fs.readFileSync(Bend.BASE_BEND, "utf8");
    yes = file.str === BASE_SRC;
    BASE_FILES.set(file, yes);
  }
  return yes;
}

// the def's params, live or erased: its type's (a ~ template param, which
// its type erases, is passed as a value), then the lambdas its body opens
// past them (a foreign def's are R, erased, and k)
function def_live(d: Bend.Def): boolean[] {
  const dummy = (k: Name) => Bend.Var(k, PROBE_BASE - 1) as HTerm;
  const live: boolean[] = [];
  let T = Bend.term_strip(d.T);
  for (let i = 0; i < d.n; i++) {
    live.push(i < d.x || T.$ !== "All" || T.q.$ !== "None");
    T = T.$ === "All" ? Bend.term_strip(T.B(dummy(T.k))) : T;
  }
  if (d.v === null) {
    return d.i !== undefined ? [...live, false, true] : live;
  }
  let v = Bend.term_strip(d.v);
  for (let i = 0; v.$ === "Lam"; i++) {
    if (i >= d.n) {
      live.push(v.q?.$ !== "None");
    }
    v = Bend.term_strip(v.f(dummy(v.k)));
  }
  // a def answering base IO(A) takes its R and k too (an eta expansion), so
  // a call that runs the action runs its body directly
  if (ETA && live.length === d.n && T.$ === "App" && io_type(T)) {
    live.push(false, true);
  }
  return live;
}

// whether d answers base IO(A) past its params (so def_live ends in R, k)
function def_io(d: Bend.Def): boolean {
  if (d.v === null) {
    return d.i !== undefined;
  }
  const dummy = (k: Name) => Bend.Var(k, PROBE_BASE - 1) as HTerm;
  let T = Bend.term_strip(d.T);
  for (let i = 0; i < d.n && T.$ === "All"; i++) {
    T = Bend.term_strip(T.B(dummy(T.k)));
  }
  let v = Bend.term_strip(d.v);
  for (let i = 0; v.$ === "Lam"; i++) {
    if (i >= d.n) {
      return false;
    }
    v = Bend.term_strip(v.f(dummy(v.k)));
  }
  return T.$ === "App" && io_type(T);
}

// whether T is base IO(_)
let IO_TYPE: ((T: HTerm) => boolean) | undefined;
function io_type(T: HTerm): boolean {
  const f = Bend.term_strip((T as Of<"App">).f);
  return f.$ === "Ref" && f.k === "IO" && (IO_TYPE?.(T) ?? true);
}

// whether the def computes a type: its type ends in Kind(_) past its params
function type_fun(d: Bend.Def): boolean {
  let T = Bend.term_strip(d.T);
  for (let i = 0; i < d.n && T.$ === "All"; i++) {
    T = Bend.term_strip(T.B(Bend.Var(T.k, PROBE_BASE - 1)));
  }
  return T.$ === "Typ";
}

// the largest def body (in nodes) a call inlines; $BEND_EVM_INLINE sets it
const INLINE = Number(process.env.BEND_EVM_INLINE ?? 24);
// and how deep inlined bodies nest, and how many one function inlines: an
// inlined body that calls inlined defs twice would otherwise double per level
const INLINE_DEPTH = 8;
const INLINE_COUNT = 512;
const SUBST = process.env.BEND_EVM_SUBST !== "0";
const PEEP = process.env.BEND_EVM_PEEP !== "0";
const STATIC = process.env.BEND_EVM_STATIC !== "0";
const DIRECT = process.env.BEND_EVM_DIRECT !== "0";

// whether t builds or matches an IO.OP (Emit, Halt, Exit)
function names_io_op(tm: HTerm): boolean {
  const ops = new Set(["Emit", "Halt", "Exit"]);
  let yes = false;
  const dummy = (k: Name) => Bend.Var(k, PROBE_BASE - 1) as HTerm;
  const go = (t0: HTerm): void => {
    if (yes) return;
    const x = Bend.term_force(t0);
    switch (x.$) {
      case "Ctr": if (ops.has(x.k)) yes = true; x.x.forEach(go); return;
      case "Mat": if (ops.has(x.k)) yes = true; go(x.h); return go(x.m);
      case "Ann": return go(x.x);
      case "Rwt": return go(x.f);
      case "App": go(x.f); return go(x.x);
      case "Lam": return go(x.f(dummy(x.k)));
      case "Let": x.v.forEach(go); return go(x.f(x.k.map(dummy)));
      default: return;
    }
  };
  go(tm);
  return yes;
}
const ETA = process.env.BEND_EVM_ETA !== "0";

// how many times the lambda's param occurs in its body (types not entered)
function uses(t: Of<"Lam">): number {
  const mark = Bend.Var(t.k, PROBE_BASE - 2) as HTerm;
  let n = 0;
  const go = (tm: HTerm): void => {
    const x = Bend.term_force(tm);
    const dummy = (k: Name) => Bend.Var(k, PROBE_BASE - 1) as HTerm;
    switch (x.$) {
      case "Var": if (x.i === PROBE_BASE - 2) n++; return;
      case "Ann": return go(x.x);
      case "Rwt": return go(x.f);
      case "App": go(x.f); return go(x.x);
      case "Lam": return go(x.f(dummy(x.k)));
      case "Let": x.v.forEach(go); return go(x.f(x.k.map(dummy)));
      case "Mat": go(x.h); return go(x.m);
      case "Ctr": x.x.forEach(go); return;
      default: return;
    }
  };
  go(t.f(mark));
  return n;
}

// how many times the arm uses its param i (a lambda's, past the fields);
// 2 if it is no lambda there
function arm_uses(h: HTerm, i: number): number {
  const dummy = (k: Name) => Bend.Var(k, PROBE_BASE - 1) as HTerm;
  let t = Bend.term_strip(h);
  for (let j = 0; j < i; j++) {
    if (t.$ !== "Lam") {
      return 2;
    }
    t = Bend.term_strip(t.f(dummy(t.k)));
  }
  return t.$ === "Lam" ? uses(t) : 2;
}

// the calls (Refs) in t: a body that calls many defs would, inlined, copy
// their inlined bodies as many times
function term_calls(tm: HTerm): number {
  let n = 0;
  const dummy = (k: Name) => Bend.Var(k, PROBE_BASE - 1) as HTerm;
  const go = (t0: HTerm): void => {
    const x = Bend.term_force(t0);
    switch (x.$) {
      case "Ref": n++; return;
      case "Ann": return go(x.x);
      case "Rwt": return go(x.f);
      case "App": go(x.f); return go(x.x);
      case "Lam": return go(x.f(dummy(x.k)));
      case "Let": x.v.forEach(go); return go(x.f(x.k.map(dummy)));
      case "Mat": go(x.h); return go(x.m);
      case "Ctr": x.x.forEach(go); return;
      default: return;
    }
  };
  go(tm);
  return n;
}

// the nodes of t (types not entered), up to cap; past cap if t names self
function term_size(tm: HTerm, self: Name, cap: number): number {
  let n = 0;
  const dummy = (k: Name) => Bend.Var(k, PROBE_BASE - 1) as HTerm;
  const go = (t0: HTerm): void => {
    if (n > cap) return;
    const x = Bend.term_force(t0);
    n++;
    switch (x.$) {
      case "Ref": if (x.k === self) n = cap + 1; return;
      case "Ann": return go(x.x);
      case "Rwt": return go(x.f);
      case "App": go(x.f); return go(x.x);
      case "Lam": return go(x.f(dummy(x.k)));
      case "Let": x.v.forEach(go); return go(x.f(x.k.map(dummy)));
      case "Mat": go(x.h); return go(x.m);
      case "Ctr": x.x.forEach(go); return;
      default: return;
    }
  };
  go(tm);
  return n;
}

// the probes free in t (types not entered: they compile to 0)
function probes_in(tm: HTerm, out: Set<number>, g: Gen): void {
  const t = Bend.term_force(tm);
  const dummy = (k: Name) => Bend.Var(k, PROBE_BASE - 1) as HTerm;
  switch (t.$) {
    case "Var": if (t.i >= PROBE_BASE) out.add(t.i); return;
    case "Ann": return probes_in(t.x, out, g);
    case "Rwt": return probes_in(t.f, out, g);
    case "App": probes_in(t.f, out, g); return probes_in(t.x, out, g);
    case "Lam": return probes_in(t.f(dummy(t.k)), out, g);
    case "Let": {
      t.v.forEach((v) => probes_in(v, out, g));
      return probes_in(t.f(t.k.map(dummy)), out, g);
    }
    case "Mat": probes_in(t.h, out, g); return probes_in(t.m, out, g);
    case "Ctr": t.x.forEach((x) => probes_in(x, out, g)); return;
    default: return;
  }
}


// The contract library, bend2/evm.bend: its foreign defs are the EVM's
// effects, and its words (and through hex) the EVM's own ops.

const EVM_BEND = Bend.BASE_BEND.replace(/base\.bend$/, "evm.bend");
const EVM_WORDS = new Set(["and", "or", "xor", "not", "shl", "shr", "wadd",
  "wsub", "keccak2", "keccak", "sel", "hash", "hex"]);
let EVM_SRC: string | undefined;

function local(k: Name): string {
  return k.slice(Math.max(k.lastIndexOf(":"), k.lastIndexOf(".")) + 1);
}

function in_evm_bend(book: Bend.Book, k: Name): boolean {
  const file = book.tlds[k]?.T.s?.file;
  // the loader blanks a file's import lines
  const bare = (t: string) => t.replace(/^import\s.*$/gm, "");
  EVM_SRC ??= fs.existsSync(EVM_BEND) ? bare(fs.readFileSync(EVM_BEND, "utf8")) : "\0";
  return file !== undefined && bare(file.str) === EVM_SRC;
}

// the EVM effect k is, if it is one
function evm_prim(book: Bend.Book, k: Name): string | undefined {
  const t = book.tlds[k];
  return t?.$ === "Def" && t.i?.some((p) => p.endsWith("/effs/evm.js"))
    && in_evm_bend(book, k) ? local(k) : undefined;
}

// the EVM word k is, if it is one
function evm_word(book: Bend.Book, k: Name): string | undefined {
  const w = local(k);
  return EVM_WORDS.has(w) && book.tlds[k]?.$ === "Def" && in_evm_bend(book, k) ? w : undefined;
}

// the book's name of the library's word w
function evm_key(book: Bend.Book, w: string): Name {
  const k = Object.keys(book.tlds).find((k) => local(k) === w && in_evm_bend(book, k));
  if (k === undefined) {
    throw new Error("evm: no Evm." + w);
  }
  return k;
}

// API
// ===

function main_def(book: Bend.Book): Bend.Def {
  const main = book.tlds.main;
  if (main === undefined || main.$ !== "Def" || main.v === null) {
    throw new Error("evm: no main to compile");
  }
  return main;
}

// whether main is an IO(A), Base's IO (a file may name a family IO)
export function evm_io(book: Bend.Book): boolean {
  const T = Bend.term_strip(main_def(book).T);
  if (T.$ === "App") {
    const f = Bend.term_strip(T.f);
    return f.$ === "Ref" && f.k === "IO" && is_base(book, "IO");
  }
  return false;
}

// whether the book is a contract: a run and no main
export function evm_contract(book: Bend.Book): boolean {
  return book.tlds.main === undefined && book.tlds.run?.$ === "Def";
}

// the runtime bytecode of the book's main, or of a contract's run
export function evm_compile(book: Bend.Book): Uint8Array {
  if (evm_contract(book)) {
    return new Gen(book).program("run");
  }
  main_def(book);
  return new Gen(book).program(evm_io(book) ? "io" : "pure");
}

// a contract's deploy code: its init (the constructor's args appended to
// it), which returns its run's code; or a plain copy of the code if it has
// no init
export function evm_deploy(book: Bend.Book): Uint8Array {
  const code = evm_compile(book);
  if (book.tlds.init?.$ !== "Def") {
    return evm_initcode(code);
  }
  const g = new Gen(book);
  g.runtime = code;
  return g.program("init");
}

// creation code that deploys code
export function evm_initcode(code: Uint8Array): Uint8Array {
  const n = code.length;
  const head = [0x62, (n >> 16) & 0xff, (n >> 8) & 0xff, n & 0xff, 0x80,
    0x60, 0, 0x5f, 0x39, 0x5f, 0xf3];
  head[6] = head.length;
  return new Uint8Array([...head, ...code]);
}

export function evm_hex(bytes: Uint8Array): string {
  return [...bytes].map((b) => b.toString(16).padStart(2, "0")).join("");
}

// Decode
// ======

// reads a pure main's return data back into a term of main's type
export function evm_decode(book: Bend.Book, ret: Uint8Array): HTerm {
  const word = (at: number): bigint => {
    const off = at;
    let v = 0n;
    for (let i = 0; i < 32; i++) {
      v = (v << 8n) | BigInt(ret[off + i] ?? 0);
    }
    return v;
  };
  const tags = new Map<number, Name>();
  const g = new Gen(book);
  for (const [k, t] of g.tags) {
    tags.set(t, k);
  }
  const num = (v: bigint) => Number(v);
  const go = (v: bigint, ty: HTerm): HTerm => {
    const T = Bend.term_wnf(book, ty);
    if (T.$ === "Eql") {
      return { $: "Rfl" };
    }
    if (T.$ !== "ADT") {
      throw new Error("evm: main's value holds a " + (T.$ === "All"
        ? "function" : "type") + ", which the EVM cannot hand back");
    }
    switch (g.words.has(T.k) || (T.k === "String" && is_base(book, T.k)) ? T.k : "") {
      // term_show expands a Nat literal past 2^32, so a larger one is a
      // name that spells it
      case "Nat": return v > 0xffffffffn ? Bend.Ref(String(v) + "n")
        : Bend.Lit("Nat", num(v));
      case "U32": return Bend.Lit("U32", num(v));
      case "F32": return Bend.Lit("F32", num(v));
      case "Char": return Bend.Ctr("Chr", [Bend.Lit("U32", num(v))]);
      case "String": {
        // a JS string holds scalars only: one that is not is a chain
        const cs: number[] = [];
        for (let p = v; p >= BigInt(MIN_HEAP); p = word(num(p) + 64)) {
          cs.push(num(word(num(p) + 32)));
        }
        return cs.every((c) => c <= 0x10ffff && (c < 0xd800 || c > 0xdfff))
          ? Bend.Lit("String", String.fromCodePoint(...cs))
          : cs.reduceRight<HTerm>((t, c) => Bend.Ctr("SCon",
            [Bend.Ctr("Chr", [Bend.Lit("U32", c)]), t]), Bend.Ctr("SNil", []));
      }
    }
    const node = v >= BigInt(MIN_HEAP);
    const k = tags.get(node ? num(word(num(v))) : num(v));
    const c = k === undefined ? undefined : book.ctrs[k];
    if (c === undefined) {
      throw new Error("evm: main's value has no constructor of " + T.k);
    }
    const adt = book.tlds[c.f] as Bend.ADT;
    let C = c.T;
    for (let i = 0; i < adt.n; i++) {
      const A = Bend.term_strip(C) as Of<"All">;
      C = A.B(T.x[i]);
    }
    const xs: HTerm[] = [];
    for (let j = 0; j < c.n; j++) {
      const A = Bend.term_strip(C) as Of<"All">;
      const x = go(word(num(v) + 32 * (j + 1)), A.A);
      xs.push(x);
      C = A.B(x);
    }
    return Bend.Ctr(c.k, xs);
  };
  return go(word(M_REG), main_def(book).T);
}

// Keccak
// ======

// keccak256 (Keccak-f[1600], rate 136, Ethereum's 0x01 padding)
const KECCAK_RC = [
  "1", "8082", "800000000000808a", "8000000080008000", "808b", "80000001",
  "8000000080008081", "8000000000008009", "8a", "88", "80008009", "8000000a",
  "8000808b", "800000000000008b", "8000000000008089", "8000000000008003",
  "8000000000008002", "8000000000000080", "800a", "800000008000000a",
  "8000000080008081", "8000000000008080", "80000001", "8000000080008008",
].map((h) => BigInt("0x" + h));
const KECCAK_ROT = [0, 1, 62, 28, 27, 36, 44, 6, 55, 20, 3, 10, 43, 25, 39,
  41, 45, 15, 21, 8, 18, 2, 61, 56, 14].map(BigInt);
const M64 = (1n << 64n) - 1n;

export function keccak256(data: Uint8Array): Uint8Array {
  const s = new Array<bigint>(25).fill(0n);
  const buf = new Uint8Array((Math.floor(data.length / 136) + 1) * 136);
  buf.set(data);
  buf[data.length] ^= 0x01;
  buf[buf.length - 1] ^= 0x80;
  const rot = (x: bigint, n: bigint) => n === 0n ? x : ((x << n) | (x >> (64n - n))) & M64;
  const b = new Array<bigint>(25).fill(0n);
  const c = new Array<bigint>(5).fill(0n);
  for (let o = 0; o < buf.length; o += 136) {
    for (let i = 0; i < 17; i++) {
      let w = 0n;
      for (let j = 7; j >= 0; j--) {
        w = (w << 8n) | BigInt(buf[o + 8 * i + j]);
      }
      s[i] ^= w;
    }
    for (let r = 0; r < 24; r++) {
      for (let x = 0; x < 5; x++) {
        c[x] = s[x] ^ s[x + 5] ^ s[x + 10] ^ s[x + 15] ^ s[x + 20];
      }
      for (let x = 0; x < 5; x++) {
        const d = c[(x + 4) % 5] ^ rot(c[(x + 1) % 5], 1n);
        for (let y = 0; y < 25; y += 5) {
          s[x + y] ^= d;
        }
      }
      for (let x = 0; x < 5; x++) {
        for (let y = 0; y < 5; y++) {
          b[y + 5 * ((2 * x + 3 * y) % 5)] = rot(s[x + 5 * y], KECCAK_ROT[x + 5 * y]);
        }
      }
      for (let y = 0; y < 25; y += 5) {
        for (let x = 0; x < 5; x++) {
          s[x + y] = b[x + y] ^ (~b[(x + 1) % 5 + y] & M64 & b[(x + 2) % 5 + y]);
        }
      }
      s[0] ^= KECCAK_RC[r];
    }
  }
  const out = new Uint8Array(32);
  for (let i = 0; i < 4; i++) {
    for (let j = 0; j < 8; j++) {
      out[8 * i + j] = Number((s[i] >> BigInt(8 * j)) & 0xffn);
    }
  }
  return out;
}

export function word_of(bs: Uint8Array): bigint {
  return bs.length === 0 ? 0n : BigInt("0x" + evm_hex(bs));
}

export function bytes_of(v: bigint, n = 32): Uint8Array {
  return Uint8Array.from(Buffer.from(v.toString(16).padStart(2 * n, "0"), "hex"));
}

// Exec
// ====

// A small EVM for the opcodes the compiler emits, with their Cancun gas.

// a run's end: its gas, and the memory it touched, in bytes
export type Exec = { ok: boolean; ret: Uint8Array; logs: Uint8Array[];
  gas: number; mem: number; err?: string };

const GAS: Record<number, number> = {
  [OP.STOP]: 0, [OP.ADD]: 3, [OP.MUL]: 5, [OP.SUB]: 3, [OP.DIV]: 5,
  [OP.MOD]: 5, [OP.EXP]: 10, [OP.LT]: 3, [OP.GT]: 3, [OP.EQ]: 3, [OP.ISZERO]: 3,
  [OP.AND]: 3, [OP.OR]: 3, [OP.XOR]: 3, [OP.NOT]: 3, [OP.SHL]: 3,
  [OP.SHR]: 3, [OP.CALLDATALOAD]: 3, [OP.CALLDATASIZE]: 2,
  [OP.TIMESTAMP]: 2, [OP.PREVRANDAO]: 2, [OP.CODECOPY]: 3, [OP.POP]: 2, [OP.MLOAD]: 3,
  [OP.MSTORE]: 3, [OP.MSTORE8]: 3, [OP.JUMP]: 8, [OP.JUMPI]: 10,
  [OP.JUMPDEST]: 1, [OP.PUSH0]: 2, [OP.LOG0]: 375, [OP.RETURN]: 0,
  [OP.REVERT]: 0,
};

const M256 = (1n << 256n) - 1n;

export function evm_exec(code: Uint8Array, gas_limit = 1e12,
  calldata: Uint8Array = new Uint8Array(), time = Math.floor(Date.now() / 1000),
  randao = BigInt("0x" + evm_hex(crypto.getRandomValues(new Uint8Array(32))))): Exec {
  const dests = new Uint8Array(code.length);
  for (let i = 0; i < code.length; i++) {
    if (code[i] === OP.JUMPDEST) {
      dests[i] = 1;
    } else if (code[i] >= 0x60 && code[i] <= 0x7f) {
      i += code[i] - 0x5f;
    }
  }
  let mem = new Uint8Array(1 << 16);
  let words = 0;
  let gas = 0;
  const st: bigint[] = [];
  const logs: Uint8Array[] = [];
  const fail = (err: string): Exec => ({ ok: false, ret: new Uint8Array(), logs, gas,
    mem: 32 * words, err });
  const grow = (off: bigint, len: bigint) => {
    if (len === 0n) {
      return;
    }
    const end = off + len;
    if (end > 1n << 32n) {
      throw "out of gas (memory)";
    }
    const w = Math.ceil(Number(end) / 32);
    if (w > words) {
      gas += 3 * (w - words) + Math.floor(w * w / 512) - Math.floor(words * words / 512);
      words = w;
      if (w * 32 > mem.length) {
        const m = new Uint8Array(Math.max(w * 32, mem.length * 2));
        m.set(mem);
        mem = m;
      }
    }
  };
  const pop = (): bigint => {
    const v = st.pop();
    if (v === undefined) {
      throw "stack underflow";
    }
    return v;
  };
  const read = (at: number): bigint => {
    let v = 0n;
    for (let i = 0; i < 32; i += 8) {
      let x = 0n;
      for (let j = 0; j < 8; j++) {
        x = (x << 8n) | BigInt(mem[at + i + j]);
      }
      v = (v << 64n) | x;
    }
    return v;
  };
  let pc = 0;
  try {
    while (true) {
      if (gas > gas_limit) {
        throw "out of gas";
      }
      const o = pc < code.length ? code[pc] : OP.STOP;
      pc += 1;
      if (o >= 0x60 && o <= 0x7f) {
        let v = 0n;
        for (let i = 0; i < o - 0x5f; i++) {
          v = (v << 8n) | BigInt(code[pc + i] ?? 0);
        }
        pc += o - 0x5f;
        st.push(v);
        gas += 3;
        continue;
      }
      if (o >= OP.DUP1 && o <= 0x8f) {
        const v = st[st.length - 1 - (o - OP.DUP1)];
        if (v === undefined) {
          throw "stack underflow";
        }
        st.push(v);
        gas += 3;
        continue;
      }
      if (o >= OP.SWAP1 && o <= 0x9f) {
        const i = st.length - 2 - (o - OP.SWAP1);
        if (i < 0) {
          throw "stack underflow";
        }
        [st[i], st[st.length - 1]] = [st[st.length - 1], st[i]];
        gas += 3;
        continue;
      }
      const g = GAS[o];
      if (g === undefined) {
        throw "invalid opcode 0x" + o.toString(16) + " at " + String(pc - 1);
      }
      gas += g;
      switch (o) {
        case OP.STOP: return { ok: true, ret: new Uint8Array(), logs, gas, mem: 32 * words };
        case OP.ADD: st.push((pop() + pop()) & M256); break;
        case OP.MUL: st.push((pop() * pop()) & M256); break;
        case OP.SUB: { const a = pop(); st.push((a - pop()) & M256); break; }
        case OP.DIV: { const a = pop(); const b = pop(); st.push(b === 0n ? 0n : a / b); break; }
        case OP.MOD: { const a = pop(); const b = pop(); st.push(b === 0n ? 0n : a % b); break; }
        case OP.EXP: {
          const b = pop(); let e = pop();
          gas += 50 * word_bytes(e).length;
          let r = 1n;
          for (let x = b; e > 0n; e >>= 1n, x = (x * x) & M256) {
            r = e & 1n ? (r * x) & M256 : r;
          }
          st.push(r);
          break;
        }
        case OP.LT: { const a = pop(); st.push(a < pop() ? 1n : 0n); break; }
        case OP.GT: { const a = pop(); st.push(a > pop() ? 1n : 0n); break; }
        case OP.EQ: st.push(pop() === pop() ? 1n : 0n); break;
        case OP.ISZERO: st.push(pop() === 0n ? 1n : 0n); break;
        case OP.AND: st.push(pop() & pop()); break;
        case OP.OR: st.push(pop() | pop()); break;
        case OP.XOR: st.push(pop() ^ pop()); break;
        case OP.NOT: st.push(pop() ^ M256); break;
        case OP.SHL: { const s = pop(); const v = pop(); st.push(s >= 256n ? 0n : (v << s) & M256); break; }
        case OP.SHR: { const s = pop(); const v = pop(); st.push(s >= 256n ? 0n : v >> s); break; }
        case OP.CODECOPY: {
          const d = pop(); const off = pop(); const n = pop();
          grow(d, n);
          gas += 3 * Math.ceil(Number(n) / 32);
          for (let i = 0; i < Number(n); i++) {
            mem[Number(d) + i] = code[Number(off) + i] ?? 0;
          }
          break;
        }
        case OP.CALLDATALOAD: {
          const at = pop();
          let v = 0n;
          for (let i = 0; i < 32; i++) {
            v = (v << 8n) | BigInt(at + BigInt(i) < BigInt(calldata.length) ? calldata[Number(at) + i] : 0);
          }
          st.push(v);
          break;
        }
        case OP.CALLDATASIZE: st.push(BigInt(calldata.length)); break;
        case OP.TIMESTAMP: st.push(BigInt(time)); break;
        case OP.PREVRANDAO: st.push(randao); break;
        case OP.POP: pop(); break;
        case OP.MLOAD: { const a = pop(); grow(a, 32n); st.push(read(Number(a))); break; }
        case OP.MSTORE: {
          const a = pop(); let v = pop();
          grow(a, 32n);
          for (let i = 31; i >= 0; i--) {
            mem[Number(a) + i] = Number(v & 0xffn);
            v >>= 8n;
          }
          break;
        }
        case OP.MSTORE8: { const a = pop(); const v = pop(); grow(a, 1n); mem[Number(a)] = Number(v & 0xffn); break; }
        case OP.JUMP: case OP.JUMPI: {
          const d = pop();
          if (o === OP.JUMPI && pop() === 0n) {
            break;
          }
          if (d >= BigInt(code.length) || dests[Number(d)] !== 1) {
            throw "bad jump to " + String(d);
          }
          pc = Number(d);
          break;
        }
        case OP.JUMPDEST: break;
        case OP.PUSH0: st.push(0n); break;
        case OP.LOG0: {
          const off = pop(); const n = pop();
          grow(off, n);
          gas += 8 * Number(n);
          logs.push(mem.slice(Number(off), Number(off + n)));
          break;
        }
        case OP.RETURN: case OP.REVERT: {
          const off = pop(); const n = pop();
          grow(off, n);
          const ret = mem.slice(Number(off), Number(off + n));
          return { ok: o === OP.RETURN, ret, logs, gas, mem: 32 * words };
        }
      }
      if (st.length > 1024) {
        throw "stack overflow";
      }
    }
  } catch (e) {
    if (typeof e === "string") {
      return fail(e);
    }
    throw e;
  }
}

// Run
// ===

export type Run = { out: string; err: string; code: number; gas: number };

// the gas a run may burn: a billion (a mainnet block holds tens of
// millions), or $BEND_EVM_GAS
const GAS_LIMIT = Number(process.env.BEND_EVM_GAS ?? 1e9);

// the calldata IO.args reads: each arg's UTF-8, NUL-separated
export function evm_args(args: string[]): Uint8Array {
  return new TextEncoder().encode(args.join("\0"));
}

// compiles main, runs it on the built-in EVM with args as its calldata, and
// says what it printed
export function evm_run(book: Bend.Book, args: string[] = []): Run {
  const io = evm_io(book);
  const r = evm_exec(evm_compile(book), GAS_LIMIT, evm_args(args));
  const text = (b: Uint8Array) => new TextDecoder().decode(b);
  const err = r.logs.map((l) => text(l) + "\n").join("");
  if (r.err !== undefined) {
    return { out: "", err: err + "evm: " + r.err + "\n", code: 1, gas: r.gas };
  }
  if (!r.ok) {
    const h = evm_error(r.ret);
    return { out: h.out, err: err + (h.msg === "" ? "" : h.msg + "\n"),
      code: h.code, gas: r.gas };
  }
  if (io) {
    return { out: text(r.ret), err, code: 0, gas: r.gas };
  }
  const t = evm_decode(book, r.ret);
  return { out: Bend.term_show(Bend.term_lower(t)) + "\n", err, code: 0, gas: r.gas };
}
