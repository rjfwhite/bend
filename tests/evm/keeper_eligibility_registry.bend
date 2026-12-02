# somnia-dex-protocol's KeeperEligibilityRegistry (Ownable2Step) as an EVM
# contract, with the same ABI, events, errors and storage as the Solidity
# build: the allowlist is the mapping at slot 2, the validator committee
# slot 3. isPermitted asks the committee's isActive(keeper) as
# KeeperEligibility does: no committee, a revert or under a word of answer
# is false, else whether the answer's first word is 1.
import Base
import ../../bend2/evm.bend as Evm
import ownable2step.bend as Own

def allowed(keeper: Nat) -> Nat:
  Evm.at(keeper, 2n)

def COMMITTEE() -> Nat:
  3n

def committee_updated(+old: Nat, +new: Nat) -> IO(Unit):
  Evm.emit("ValidatorCommitteeUpdated(address,address)", [old, new], [])

# reverts unless the committee has code (no committee needs none)
def require_code(+committee: Nat) -> IO(Unit):
  do IO<Unit>:
    size : Nat <- Evm.extcodesize(committee)
    Evm.check(Nat.is_eq(committee, 0n) || (size > 0n : Nat), "InvalidValidatorCommittee()", [])

def adopt(+committee: Nat) -> IO(Unit):
  do IO<Unit>:
    require_code(committee)
    Evm.put(COMMITTEE(), committee)
    committee_updated(0n, committee)

def init() -> IO(Unit):
  do IO<Unit>:
    Own.init(0n)
    +committee : Nat <- Evm.arg_address(1n)
    Evm.branch(Nat.is_eq(committee, 0n), Evm.done(), adopt(committee))

def set_keeper_allowed() -> IO(Unit):
  do IO<Unit>:
    Evm.nonpayable(2n)
    +keeper : Nat <- Evm.arg_address(0n)
    +on : Bool <- Evm.arg_bool(1n)
    Own.only_owner()
    Evm.check(Nat.is_ne(keeper, 0n), "InvalidKeeper()", [])
    now : Nat <- Evm.get(allowed(keeper))
    Evm.check(Nat.is_ne(now, Evm.word(on)), "NoStateChange()", [])
    Evm.put(allowed(keeper), Evm.word(on))
    Evm.emit("KeeperAllowlistUpdated(address,bool)", [keeper], [Evm.word(on)])

def set_validator_committee() -> IO(Unit):
  do IO<Unit>:
    Evm.nonpayable(1n)
    +committee : Nat <- Evm.arg_address(0n)
    Own.only_owner()
    +old : Nat <- Evm.get(COMMITTEE())
    Evm.check(Nat.is_ne(committee, old), "NoStateChange()", [])
    require_code(committee)
    Evm.put(COMMITTEE(), committee)
    committee_updated(old, committee)

# whether the committee answered at least a word, its first word 1
def answered_true(answer: Result<&1, &1, List<Nat>, List<Nat>>) -> Bool:
  match answer:
    case Done{Con{w, rest}}:
      Nat.is_eq(w, 1n)
    case _:
      False{}

def ask(+committee: Nat, keeper: Nat) -> IO(Unit):
  do IO<Unit>:
    answer : Result<&1, &1, List<Nat>, List<Nat>> <- Evm.staticcall(committee, Evm.sel("isActive(address)"), [keeper])
    Evm.ret([Evm.word(answered_true(answer))])

def is_permitted() -> IO(Unit):
  do IO<Unit>:
    Evm.nonpayable(1n)
    +keeper : Nat <- Evm.arg_address(0n)
    on : Nat <- Evm.get(allowed(keeper))
    +committee : Nat <- Evm.get(COMMITTEE())
    Evm.branch(Nat.is_eq(on, 1n), Evm.ret([1n]),
      Evm.branch(Nat.is_eq(committee, 0n), Evm.ret([0n]), ask(committee, keeper)))

def is_allowlisted() -> IO(Unit):
  do IO<Unit>:
    Evm.nonpayable(1n)
    keeper : Nat <- Evm.arg_address(0n)
    on : Nat <- Evm.get(allowed(keeper))
    Evm.ret([on])

def dispatch(+s: Nat) -> IO(Unit):
  Evm.on(s, "isPermitted(address)", is_permitted(),
  Evm.on(s, "isAllowlisted(address)", is_allowlisted(),
  Evm.on(s, "getValidatorCommittee()", Own.view(COMMITTEE()),
  Evm.on(s, "setKeeperAllowed(address,bool)", set_keeper_allowed(),
  Evm.on(s, "setValidatorCommittee(address)", set_validator_committee(),
  Own.dispatch(s))))))

def run() -> IO(Unit):
  Evm.serve(dispatch)

#|SOME PROOFS FAIL
#|Error: 59 defs rely on unsafe or foreign code:
#|defs that depend on foreign effects: ../../bend2/evm.calldatasize, ../../bend2/evm.calldataload, ../../bend2/evm.caller, ../../bend2/evm.origin, ../../bend2/evm.callvalue, ../../bend2/evm.address, ../../bend2/evm.timestamp, ../../bend2/evm.number, ../../bend2/evm.chainid, ../../bend2/evm.selfbalance, ../../bend2/evm.balance, ../../bend2/evm.extcodesize, ../../bend2/evm.sload, ../../bend2/evm.sstore, ../../bend2/evm.tload, ../../bend2/evm.tstore, ../../bend2/evm.log, ../../bend2/evm.ret, ../../bend2/evm.revert, ../../bend2/evm.abort, ../../bend2/evm.stuck, ../../bend2/evm.revert_bytes, ../../bend2/evm.gas, ../../bend2/evm.returndatasize, ../../bend2/evm.call, ../../bend2/evm.staticcall, ../../bend2/evm.send, ../../bend2/evm.when, ../../bend2/evm.require, ../../bend2/evm.selector, ../../bend2/evm.arg, ../../bend2/evm.arg_address, ../../bend2/evm.arg_bool, ../../bend2/evm.nonpayable, ../../bend2/evm.get, ../../bend2/evm.put, ../../bend2/evm.check, ../../bend2/evm.fail, ../../bend2/evm.emit, ../../bend2/evm.serve, ownable2step.only_owner, ownable2step.transfer, ownable2step.init, ownable2step.view, ownable2step.transfer_ownership, ownable2step.accept_ownership, ownable2step.renounce_ownership, ownable2step.dispatch, committee_updated, require_code, adopt, init, set_keeper_allowed, set_validator_committee, ask, is_permitted, is_allowlisted, dispatch, run
#|exit 1
