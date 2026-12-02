# somnia-dex-protocol's SpotPoolRegistry (Ownable2Step + ISpotPoolRegistry)
# as an EVM contract, with the same ABI, events, errors and storage as the
# Solidity build: isRegistered is the mapping at slot 2. A pool registers
# only if it has code and answers getPoolParams() (a revert there is
# NotASpotPool; return data too short to decode reverts with no data).
import Base
import ../../bend2/evm.bend as Evm
import ownable2step.bend as Own

def registered(pool: Nat) -> Nat:
  Evm.at(pool, 2n)

def is_address(w: Nat) -> Bool:
  Nat.is_eq(Evm.shr(w, 160n), 0n)

# getPoolParams()'s answer, decoded: seven words, the first two addresses
def pool_shaped(ws: List<Nat>) -> Bool:
  match ws:
    case Con{a, Con{b, Con{c, Con{d, Con{e, Con{f, Con{g, rest}}}}}}}:
      is_address(a) && is_address(b)
    case _:
      False{}

def probed(+pool: Nat, answer: Result<&1, &1, List<Nat>, List<Nat>>) -> IO(Unit):
  match answer:
    case Done{ws}:
      Evm.when(pool_shaped(ws))
    case Fail{ws}:
      Evm.fail("NotASpotPool(address)", [pool])

def require_pool(+pool: Nat) -> IO(Unit):
  do IO<Unit>:
    size : Nat <- Evm.extcodesize(pool)
    Evm.check((size > 0n : Nat), "NotASpotPool(address)", [pool])
    answer : Result<&1, &1, List<Nat>, List<Nat>> <- Evm.staticcall(pool, Evm.sel("getPoolParams()"), [])
    probed(pool, answer)

def announce(on: Bool, +pool: Nat) -> IO(Unit):
  match on:
    case True{}:
      Evm.emit("PoolRegistered(address)", [pool], [])
    case False{}:
      Evm.emit("PoolUnregistered(address)", [pool], [])

def probe_if(on: Bool, +pool: Nat) -> IO(Unit):
  match on:
    case True{}:
      require_pool(pool)
    case False{}:
      Evm.done()

def set_registration(+pool: Nat, +on: Bool) -> IO(Unit):
  do IO<Unit>:
    Evm.check(Nat.is_ne(pool, 0n), "InvalidPool()", [])
    now : Nat <- Evm.get(registered(pool))
    Evm.check(Nat.is_ne(now, Evm.word(on)), "PoolStateUnchanged()", [])
    probe_if(on, pool)
    Evm.put(registered(pool), Evm.word(on))
    announce(on, pool)

# registerPool / unregisterPool
def one(+on: Bool) -> IO(Unit):
  do IO<Unit>:
    Evm.nonpayable(1n)
    +pool : Nat <- Evm.arg_address(0n)
    Own.only_owner()
    set_registration(pool, on)

# the i-th address of a calldata address[] whose words start at base
def elem(+base: Nat, +i: Nat) -> IO(Nat):
  do IO<Nat>:
    +w : Nat <- Evm.calldataload((base + 32n * i : Nat))
    Evm.when(is_address(w))
    return w

# the address[] that is the first arg, checked as Solidity's decoder does:
# f of where its words start and how many there are
def with_array(f: Nat -> Nat -> IO(Unit)) -> IO(Unit):
  do IO<Unit>:
    Evm.nonpayable(1n)
    +at : Nat <- Evm.arg(0n)
    +size : Nat <- Evm.calldatasize()
    Evm.when((at < Evm.hex("10000000000000000") : Nat))
    Evm.when((at + 35n < size : Nat))
    +len : Nat <- Evm.calldataload((at + 4n : Nat))
    Evm.when((len < Evm.hex("10000000000000000") : Nat))
    Evm.when((at + 36n + len * 32n <= size : Nat))
    f((at + 36n : Nat), len)

def each(n: Nat, +base: Nat, +i: Nat, +on: Bool) -> IO(Unit):
  match n:
    case 0n:
      Evm.done()
    case 1n+p:
      do IO<Unit>:
        pool : Nat <- elem(base, i)
        set_registration(pool, on)
        each(p, base, (i + 1n : Nat), on)

# registerPools / unregisterPools
def many(+on: Bool) -> IO(Unit):
  with_array(base => n => do IO<Unit>:
    Own.only_owner()
    each(n, base, 0n, on))

def flags(n: Nat, +base: Nat, +i: Nat) -> IO(List<Nat>):
  match n:
    case 0n:
      IO.pure(List<Nat>, [])
    case 1n+p:
      do IO<List<Nat>>:
        pool : Nat <- elem(base, i)
        flag : Nat <- Evm.get(registered(pool))
        rest : List<Nat> <- flags(p, base, (i + 1n : Nat))
        return flag <> rest

def are_registered() -> IO(Unit):
  with_array(base => +n => do IO<Unit>:
    fs : List<Nat> <- flags(n, base, 0n)
    Evm.ret(32n <> (n <> fs)))

def is_registered() -> IO(Unit):
  do IO<Unit>:
    Evm.nonpayable(1n)
    pool : Nat <- Evm.arg_address(0n)
    flag : Nat <- Evm.get(registered(pool))
    Evm.ret([flag])

def init() -> IO(Unit):
  Own.init(0n)

def dispatch(+s: Nat) -> IO(Unit):
  Evm.on(s, "isRegistered(address)", is_registered(),
  Evm.on(s, "registerPool(address)", one(True{}),
  Evm.on(s, "unregisterPool(address)", one(False{}),
  Evm.on(s, "registerPools(address[])", many(True{}),
  Evm.on(s, "unregisterPools(address[])", many(False{}),
  Evm.on(s, "areRegistered(address[])", are_registered(),
  Own.dispatch(s)))))))

def run() -> IO(Unit):
  Evm.serve(dispatch)

#|SOME PROOFS FAIL
#|Error: 64 defs rely on unsafe or foreign code:
#|defs that depend on foreign effects: ../../bend2/evm.calldatasize, ../../bend2/evm.calldataload, ../../bend2/evm.caller, ../../bend2/evm.origin, ../../bend2/evm.callvalue, ../../bend2/evm.address, ../../bend2/evm.timestamp, ../../bend2/evm.number, ../../bend2/evm.chainid, ../../bend2/evm.selfbalance, ../../bend2/evm.balance, ../../bend2/evm.extcodesize, ../../bend2/evm.sload, ../../bend2/evm.sstore, ../../bend2/evm.tload, ../../bend2/evm.tstore, ../../bend2/evm.log, ../../bend2/evm.ret, ../../bend2/evm.revert, ../../bend2/evm.abort, ../../bend2/evm.stuck, ../../bend2/evm.revert_bytes, ../../bend2/evm.gas, ../../bend2/evm.returndatasize, ../../bend2/evm.call, ../../bend2/evm.staticcall, ../../bend2/evm.send, ../../bend2/evm.when, ../../bend2/evm.require, ../../bend2/evm.selector, ../../bend2/evm.arg, ../../bend2/evm.arg_address, ../../bend2/evm.arg_bool, ../../bend2/evm.nonpayable, ../../bend2/evm.get, ../../bend2/evm.put, ../../bend2/evm.check, ../../bend2/evm.fail, ../../bend2/evm.emit, ../../bend2/evm.serve, ownable2step.only_owner, ownable2step.transfer, ownable2step.init, ownable2step.view, ownable2step.transfer_ownership, ownable2step.accept_ownership, ownable2step.renounce_ownership, ownable2step.dispatch, probed, require_pool, announce, probe_if, set_registration, one, elem, with_array, each, many, flags, are_registered, is_registered, init, dispatch, run
#|exit 1
