# Evm
# ===
#
# A contract for the EVM backend: `import ../bend2/evm.bend as Evm` (the
# path from your file), then `def run() -> IO(Unit)`, which every call runs,
# and, if it has one, `def init() -> IO(Unit)`, which its deploy runs (its
# calldata is the constructor's args, appended to the deploy code, behind
# a 4-byte selector, so Evm.arg reads them as it reads a call's).
# `bend C.bend -o C.evm` writes the deploy code as hex. A word is a Nat
# under 2^256 (an address too); a run that falls off its end STOPs.
#
# The effects below are the EVM's own (only the EVM backend runs them). So
# are the pure words: and through hex, whose bodies only stand in for the
# checker; sel, hash and hex take a String literal and fold at compile time.

import Base

# Effects
# -------

def calldatasize() -> IO(Nat):
  import "./effs/evm.js"

# the word at byte off of the calldata (zeros past its end)
def calldataload(off: Nat) -> IO(Nat):
  import "./effs/evm.js"

def caller() -> IO(Nat):
  import "./effs/evm.js"

def origin() -> IO(Nat):
  import "./effs/evm.js"

def callvalue() -> IO(Nat):
  import "./effs/evm.js"

# this contract's address
def address() -> IO(Nat):
  import "./effs/evm.js"

def timestamp() -> IO(Nat):
  import "./effs/evm.js"

def number() -> IO(Nat):
  import "./effs/evm.js"

def chainid() -> IO(Nat):
  import "./effs/evm.js"

def selfbalance() -> IO(Nat):
  import "./effs/evm.js"

def balance(addr: Nat) -> IO(Nat):
  import "./effs/evm.js"

def extcodesize(addr: Nat) -> IO(Nat):
  import "./effs/evm.js"

def sload(key: Nat) -> IO(Nat):
  import "./effs/evm.js"

def sstore(key: Nat, val: Nat) -> IO(Unit):
  import "./effs/evm.js"

def tload(key: Nat) -> IO(Nat):
  import "./effs/evm.js"

def tstore(key: Nat, val: Nat) -> IO(Unit):
  import "./effs/evm.js"

# a log of up to four topics, its data the words
def log(topics: List<Nat>, data: List<Nat>) -> IO(Unit):
  import "./effs/evm.js"

# ends the call, returning the words
def ret(data: List<Nat>) -> IO(Unit):
  import "./effs/evm.js"

# ends the call, reverting with a 4-byte selector, then the words (an
# error's ABI encoding)
def revert(sel: Nat, data: List<Nat>) -> IO(Unit):
  import "./effs/evm.js"

# ends the call, reverting with no data
def abort() -> IO(Unit):
  import "./effs/evm.js"

# ends the call, reverting with no data, as an action of any result (a
# walk out of fuel, a state that cannot be)
def stuck(-A: Type) -> IO(A):
  import "./effs/evm.js"

# ends the call, reverting with the first len bytes of the words (a callee's
# revert data, bubbled)
def revert_bytes(data: List<Nat>, len: Nat) -> IO(Unit):
  import "./effs/evm.js"

# the gas left
def gas() -> IO(Nat):
  import "./effs/evm.js"

# the byte length of the last call's return (or revert) data
def returndatasize() -> IO(Nat):
  import "./effs/evm.js"

# calls to with value attached and calldata sel ++ the words, passing on
# all the gas it may: Done{its return data} or Fail{its revert data}, as
# words (the last padded with zeros)
def call(to: Nat, value: Nat, sel: Nat, data: List<Nat>) -> IO(Result<&1, &1, List<Nat>, List<Nat>>):
  import "./effs/evm.js"

def staticcall(to: Nat, sel: Nat, data: List<Nat>) -> IO(Result<&1, &1, List<Nat>, List<Nat>>):
  import "./effs/evm.js"

# sends value to to with empty calldata: whether the call succeeded
def send(to: Nat, value: Nat) -> IO(Bool):
  import "./effs/evm.js"

# Words
# -----

def and(a: Nat, b: Nat) -> Nat:
  0n

def or(a: Nat, b: Nat) -> Nat:
  0n

def xor(a: Nat, b: Nat) -> Nat:
  0n

def not(a: Nat) -> Nat:
  0n

# a << n and a >> n, as 256-bit words
def shl(a: Nat, n: Nat) -> Nat:
  0n

def shr(a: Nat, n: Nat) -> Nat:
  0n

# a + b and a - b modulo 2^256
def wadd(a: Nat, b: Nat) -> Nat:
  0n

def wsub(a: Nat, b: Nat) -> Nat:
  0n

# keccak256 of the two words, Solidity's mapping slot: keccak2(key, slot)
def keccak2(a: Nat, b: Nat) -> Nat:
  0n

# keccak256 of the words
def keccak(ws: List<Nat>) -> Nat:
  0n

# a function's or error's 4-byte selector, from its signature
def sel(sig: String) -> Nat:
  0n

# keccak256 of the text: an event's topic, from its signature
def hash(text: String) -> Nat:
  0n

# the word a hex literal ("0x" optional) spells
def hex(text: String) -> Nat:
  0n

# ABI
# ---

# fuel for a walk whose length storage bounds (a list, a book): a structural
# recursion counts it down, and the EVM's gas runs out long before it does
def FUEL() -> Nat:
  4294967295n

def pure(x: Nat) -> IO(Nat):
  IO.pure(Nat, x)

def done() -> IO(Unit):
  IO.pure(Unit, Unit{})

# the action t if c, else f (only the one picked runs)
def branch(c: Bool, t: IO(Unit), f: IO(Unit)) -> IO(Unit):
  match c:
    case True{}:
      t
    case False{}:
      f

# carries on if c, else reverts with no data
def when(c: Bool) -> IO(Unit):
  branch(c, done(), abort())

# carries on if c, else reverts with the error sel(args)
def require(c: Bool, sel: Nat, args: List<Nat>) -> IO(Unit):
  branch(c, done(), revert(sel, args))

# the call's 4-byte selector
def selector() -> IO(Nat):
  do IO<Nat>:
    w : Nat <- calldataload(0n)
    return shr(w, 224n)

# the i-th word of the args
def arg(+i: Nat) -> IO(Nat):
  calldataload(Nat.add(4n, Nat.mul(32n, i)))

# the i-th word of the args, an address: a dirty one reverts, as Solidity's
# decoder does
def arg_address(+i: Nat) -> IO(Nat):
  do IO<Nat>:
    +w : Nat <- arg(i)
    when(Nat.is_lt(shr(w, 160n), 1n))
    return w

# the i-th word of the args, a bool
def arg_bool(+i: Nat) -> IO(Bool):
  do IO<Bool>:
    +w : Nat <- arg(i)
    when(Nat.is_lt(w, 2n))
    return Nat.is_eq(w, 1n)

# reverts (with no data) on attached value or args shorter than n words, as
# a non-payable Solidity function does
def nonpayable(+n: Nat) -> IO(Unit):
  do IO<Unit>:
    v : Nat <- callvalue()
    when(Nat.is_eq(v, 0n))
    size : Nat <- calldatasize()
    when(Nat.is_ge(size, Nat.add(4n, Nat.mul(32n, n))))

# a bool as a word
def word(b: Bool) -> Nat:
  match b:
    case True{}:
      1n
    case False{}:
      0n

# Contracts
# ---------
#
# What a contract reads like: storage by slot, errors and events by their
# signatures (folded at compile time), and a router from selectors to
# handlers.

# the word at a slot, and a write to it
def get(slot: Nat) -> IO(Nat):
  sload(slot)

def put(slot: Nat, val: Nat) -> IO(Unit):
  sstore(slot, val)

# a mapping's slot for a key (Solidity's keccak256(key . slot)), and a
# struct's field i past a base slot
def at(key: Nat, slot: Nat) -> Nat:
  keccak2(key, slot)

def field(base: Nat, i: Nat) -> Nat:
  wadd(base, i)

# carries on if c, else reverts with the error the signature names
def check(c: Bool, sig: String, args: List<Nat>) -> IO(Unit):
  branch(c, done(), revert(sel(sig), args))

def fail(sig: String, args: List<Nat>) -> IO(Unit):
  revert(sel(sig), args)

# the event the signature names: its indexed topics, then its data
def emit(sig: String, topics: List<Nat>, data: List<Nat>) -> IO(Unit):
  log(hash(sig) <> topics, data)

# the handler for the selector s if it names the signature, else the rest
def on(+s: Nat, sig: String, handler: IO(Unit), rest: IO(Unit)) -> IO(Unit):
  branch(Nat.is_eq(s, sel(sig)), handler, rest)

# a call: runs route on its selector (calldata under four bytes reverts)
def serve(route: @+s: Nat -> IO(Unit)) -> IO(Unit):
  do IO<Unit>:
    size : Nat <- calldatasize()
    when(Nat.is_ge(size, 4n))
    s : Nat <- selector()
    route(s)
