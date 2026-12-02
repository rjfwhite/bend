# OpenZeppelin's Ownable2Step as a contract's part: the owner at slot 0,
# the pending owner at slot 1, their events and errors, and the five
# functions, which dispatch routes (an unknown selector reverts with no
# data, as a contract with no fallback does)
import Base
import ../../bend2/evm.bend as Evm

def OWNER() -> Nat:
  0n

def PENDING() -> Nat:
  1n

# reverts unless the caller is the owner
def only_owner() -> IO(Unit):
  do IO<Unit>:
    +who : Nat <- Evm.caller()
    owner : Nat <- Evm.get(OWNER())
    Evm.check(Nat.is_eq(owner, who), "OwnableUnauthorizedAccount(address)", [who])

# hands the contract to a new owner, dropping the pending one
def transfer(+to: Nat) -> IO(Unit):
  do IO<Unit>:
    Evm.put(PENDING(), 0n)
    old : Nat <- Evm.get(OWNER())
    Evm.put(OWNER(), to)
    Evm.emit("OwnershipTransferred(address,address)", [old, to], [])

# the constructor's Ownable(owner), owner the i-th arg
def init(+i: Nat) -> IO(Unit):
  do IO<Unit>:
    +owner : Nat <- Evm.arg_address(i)
    Evm.check(Nat.is_ne(owner, 0n), "OwnableInvalidOwner(address)", [0n])
    transfer(owner)

def view(slot: Nat) -> IO(Unit):
  do IO<Unit>:
    Evm.nonpayable(0n)
    v : Nat <- Evm.get(slot)
    Evm.ret([v])

def transfer_ownership() -> IO(Unit):
  do IO<Unit>:
    Evm.nonpayable(1n)
    +to : Nat <- Evm.arg_address(0n)
    only_owner()
    Evm.put(PENDING(), to)
    owner : Nat <- Evm.get(OWNER())
    Evm.emit("OwnershipTransferStarted(address,address)", [owner, to], [])

def accept_ownership() -> IO(Unit):
  do IO<Unit>:
    Evm.nonpayable(0n)
    +who : Nat <- Evm.caller()
    pending : Nat <- Evm.get(PENDING())
    Evm.check(Nat.is_eq(pending, who), "OwnableUnauthorizedAccount(address)", [who])
    transfer(who)

def renounce_ownership() -> IO(Unit):
  do IO<Unit>:
    Evm.nonpayable(0n)
    only_owner()
    transfer(0n)

def dispatch(+s: Nat) -> IO(Unit):
  Evm.on(s, "owner()", view(OWNER()),
  Evm.on(s, "pendingOwner()", view(PENDING()),
  Evm.on(s, "transferOwnership(address)", transfer_ownership(),
  Evm.on(s, "acceptOwnership()", accept_ownership(),
  Evm.on(s, "renounceOwnership()", renounce_ownership(),
  Evm.abort())))))

#|SOME PROOFS FAIL
#|Error: 48 defs rely on unsafe or foreign code:
#|defs that depend on foreign effects: ../../bend2/evm.calldatasize, ../../bend2/evm.calldataload, ../../bend2/evm.caller, ../../bend2/evm.origin, ../../bend2/evm.callvalue, ../../bend2/evm.address, ../../bend2/evm.timestamp, ../../bend2/evm.number, ../../bend2/evm.chainid, ../../bend2/evm.selfbalance, ../../bend2/evm.balance, ../../bend2/evm.extcodesize, ../../bend2/evm.sload, ../../bend2/evm.sstore, ../../bend2/evm.tload, ../../bend2/evm.tstore, ../../bend2/evm.log, ../../bend2/evm.ret, ../../bend2/evm.revert, ../../bend2/evm.abort, ../../bend2/evm.stuck, ../../bend2/evm.revert_bytes, ../../bend2/evm.gas, ../../bend2/evm.returndatasize, ../../bend2/evm.call, ../../bend2/evm.staticcall, ../../bend2/evm.send, ../../bend2/evm.when, ../../bend2/evm.require, ../../bend2/evm.selector, ../../bend2/evm.arg, ../../bend2/evm.arg_address, ../../bend2/evm.arg_bool, ../../bend2/evm.nonpayable, ../../bend2/evm.get, ../../bend2/evm.put, ../../bend2/evm.check, ../../bend2/evm.fail, ../../bend2/evm.emit, ../../bend2/evm.serve, only_owner, transfer, init, view, transfer_ownership, accept_ownership, renounce_ownership, dispatch
#|exit 1
