# somnia-dex-protocol's ManualOracle (Ownable2Step + IOracle) as an EVM
# contract: the same ABI, events, errors and storage slots as the Solidity
# build (_owner 0, _pendingOwner 1, then each price and its time)
import Base
import ../../bend2/evm.bend as Evm
import ownable2step.bend as Own

# which price: the index price (False) or the mark price (True)
def slot(mark: Bool) -> Nat:
  match mark:
    case False{}:
      2n
    case True{}:
      4n

def init() -> IO(Unit):
  Own.init(0n)

def updated(mark: Bool, +price: Nat, +time: Nat) -> IO(Unit):
  match mark:
    case False{}:
      Evm.emit("PriceUpdated(uint256,uint256)", [], [price, time])
    case True{}:
      Evm.emit("MarkPriceUpdated(uint256,uint256)", [], [price, time])

# sets a price, stamped with time
def set(+mark: Bool, +price: Nat, +time: Nat) -> IO(Unit):
  do IO<Unit>:
    Evm.check((price > 0n : Nat), "InvalidPrice()", [])
    Evm.put(slot(mark), price)
    Evm.put((slot(mark) + 1n : Nat), time)
    updated(mark, price, time)

# setPrice / setMarkPrice: stamped with the block's time
def set_now(+mark: Bool) -> IO(Unit):
  do IO<Unit>:
    Evm.nonpayable(1n)
    price : Nat <- Evm.arg(0n)
    Own.only_owner()
    time : Nat <- Evm.timestamp()
    set(mark, price, time)

# setPriceWithTimestamp / setMarkPriceWithTimestamp
def set_at(+mark: Bool) -> IO(Unit):
  do IO<Unit>:
    Evm.nonpayable(2n)
    price : Nat <- Evm.arg(0n)
    time : Nat <- Evm.arg(1n)
    Own.only_owner()
    set(mark, price, time)

def set_both() -> IO(Unit):
  do IO<Unit>:
    Evm.nonpayable(2n)
    +price : Nat <- Evm.arg(0n)
    +mark : Nat <- Evm.arg(1n)
    Own.only_owner()
    Evm.check((price > 0n : Nat) && (mark > 0n : Nat), "InvalidPrice()", [])
    +time : Nat <- Evm.timestamp()
    set(False{}, price, time)
    set(True{}, mark, time)

# getPrice / getMarkPrice
def get(+mark: Bool) -> IO(Unit):
  do IO<Unit>:
    Evm.nonpayable(0n)
    +price : Nat <- Evm.get(slot(mark))
    Evm.check((price > 0n : Nat), "OracleNotInitialized()", [])
    time : Nat <- Evm.get((slot(mark) + 1n : Nat))
    Evm.ret([price, time])

def dispatch(+s: Nat) -> IO(Unit):
  Evm.on(s, "setPrice(uint256)", set_now(False{}),
  Evm.on(s, "setMarkPrice(uint256)", set_now(True{}),
  Evm.on(s, "setPriceWithTimestamp(uint256,uint256)", set_at(False{}),
  Evm.on(s, "setMarkPriceWithTimestamp(uint256,uint256)", set_at(True{}),
  Evm.on(s, "setBothPrices(uint256,uint256)", set_both(),
  Evm.on(s, "getPrice()", get(False{}),
  Evm.on(s, "getMarkPrice()", get(True{}),
  Own.dispatch(s))))))))

def run() -> IO(Unit):
  Evm.serve(dispatch)

#|SOME PROOFS FAIL
#|Error: 57 defs rely on unsafe or foreign code:
#|defs that depend on foreign effects: ../../bend2/evm.calldatasize, ../../bend2/evm.calldataload, ../../bend2/evm.caller, ../../bend2/evm.origin, ../../bend2/evm.callvalue, ../../bend2/evm.address, ../../bend2/evm.timestamp, ../../bend2/evm.number, ../../bend2/evm.chainid, ../../bend2/evm.selfbalance, ../../bend2/evm.balance, ../../bend2/evm.extcodesize, ../../bend2/evm.sload, ../../bend2/evm.sstore, ../../bend2/evm.tload, ../../bend2/evm.tstore, ../../bend2/evm.log, ../../bend2/evm.ret, ../../bend2/evm.revert, ../../bend2/evm.abort, ../../bend2/evm.stuck, ../../bend2/evm.revert_bytes, ../../bend2/evm.gas, ../../bend2/evm.returndatasize, ../../bend2/evm.call, ../../bend2/evm.staticcall, ../../bend2/evm.send, ../../bend2/evm.when, ../../bend2/evm.require, ../../bend2/evm.selector, ../../bend2/evm.arg, ../../bend2/evm.arg_address, ../../bend2/evm.arg_bool, ../../bend2/evm.nonpayable, ../../bend2/evm.get, ../../bend2/evm.put, ../../bend2/evm.check, ../../bend2/evm.fail, ../../bend2/evm.emit, ../../bend2/evm.serve, ownable2step.only_owner, ownable2step.transfer, ownable2step.init, ownable2step.view, ownable2step.transfer_ownership, ownable2step.accept_ownership, ownable2step.renounce_ownership, ownable2step.dispatch, init, updated, set, set_now, set_at, set_both, get, dispatch, run
#|exit 1
