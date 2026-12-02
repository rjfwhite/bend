# somnia-dex-protocol's OrderBook and ERC20Vault, the parts a pool shares:
# the orders, the index allocator (a LIFO free list, so ids match the
# Solidity book's), each side's price-time list, each owner's list (newest
# first), the vault's balances and token transfers, the events, the fee
# math and the getters. A pool brings the matching walk and its own hooks.
#
# Storage is this contract's own (not the Solidity book's ERC-7201 layout):
# an order's fields from keccak(index . 10), its place on its side from
# keccak(index . 20 + side) (next, previous, priority), and on its owner's
# list from keccak(index . 41) (next, previous).
import Base
import ../../bend2/evm.bend as Evm

# Orders
# ------

# an order: bid on the bids side, left what has not filled, expiry in ns
type Order is Data:
  Order{id: Nat, bid: Bool, owner: Nat, user: Nat, price: Nat, full: Nat, left: Nat, expiry: Nat}

def Order.id(o: Order) -> Nat:
  match o:
    case Order{id, _, _, _, _, _, _, _}:
      id

def Order.bid(o: Order) -> Bool:
  match o:
    case Order{_, bid, _, _, _, _, _, _}:
      bid

def Order.owner(o: Order) -> Nat:
  match o:
    case Order{_, _, owner, _, _, _, _, _}:
      owner

def Order.price(o: Order) -> Nat:
  match o:
    case Order{_, _, _, _, price, _, _, _}:
      price

def Order.full(o: Order) -> Nat:
  match o:
    case Order{_, _, _, _, _, full, _, _}:
      full

def Order.left(o: Order) -> Nat:
  match o:
    case Order{_, _, _, _, _, _, left, _}:
      left

def Order.expiry(o: Order) -> Nat:
  match o:
    case Order{_, _, _, _, _, _, _, expiry}:
      expiry

# an order's slot in the book: its id's high half
def index(id: Nat) -> Nat:
  Evm.and(Evm.shr(id, 64n), Evm.hex("ffffffffffffffff"))

def Order.index(o: Order) -> Nat:
  index(Order.id(o))

def Order.with_left(o: Order, +left: Nat) -> Order:
  match o:
    case Order{id, bid, owner, user, price, full, _, expiry}:
      Order{id, bid, owner, user, price, full, left, expiry}

# the struct's ABI words, as OrderPlaced and getOrder give them
def Order.words(o: Order) -> List<Nat>:
  match o:
    case Order{id, bid, owner, user, price, full, left, expiry}:
      [id, Evm.word(bid), owner, user, price, full, left, expiry]

# whether a resting order crosses a taker's limit price
def Order.crosses(o: Order, +limit: Nat) -> Bool:
  match o:
    case Order{_, True{}, _, _, price, _, _, _}:
      (price >= limit : Nat)
    case Order{_, False{}, _, _, price, _, _, _}:
      (price <= limit : Nat)

def Order.alive(o: Order, +now: Nat) -> Bool:
  (now <= Order.expiry(o) : Nat)

def slot(+i: Nat, +f: Nat) -> Nat:
  Evm.field(Evm.at(i, 10n), f)

def load(+i: Nat) -> IO(Order):
  do IO<Order>:
    id : Nat <- Evm.get(slot(i, 0n))
    bid : Nat <- Evm.get(slot(i, 1n))
    owner : Nat <- Evm.get(slot(i, 2n))
    user : Nat <- Evm.get(slot(i, 3n))
    price : Nat <- Evm.get(slot(i, 4n))
    full : Nat <- Evm.get(slot(i, 5n))
    left : Nat <- Evm.get(slot(i, 6n))
    expiry : Nat <- Evm.get(slot(i, 7n))
    return Order{id, Nat.is_eq(bid, 1n), owner, user, price, full, left, expiry}

def store(+i: Nat, o: Order) -> IO(Unit):
  match o:
    case Order{id, bid, owner, user, price, full, left, expiry}:
      do IO<Unit>:
        Evm.put(slot(i, 0n), id)
        Evm.put(slot(i, 1n), Evm.word(bid))
        Evm.put(slot(i, 2n), owner)
        Evm.put(slot(i, 3n), user)
        Evm.put(slot(i, 4n), price)
        Evm.put(slot(i, 5n), full)
        Evm.put(slot(i, 6n), left)
        Evm.put(slot(i, 7n), expiry)

# zeroes an order's slot but its expiry, as the Solidity book does
def clear(+i: Nat) -> IO(Unit):
  do IO<Unit>:
    Evm.put(slot(i, 0n), 0n)
    Evm.put(slot(i, 1n), 0n)
    Evm.put(slot(i, 2n), 0n)
    Evm.put(slot(i, 3n), 0n)
    Evm.put(slot(i, 4n), 0n)
    Evm.put(slot(i, 5n), 0n)
    Evm.put(slot(i, 6n), 0n)

# Parameters
# ----------

def TICK() -> Nat:
  70n

def MIN_QUANTITY() -> Nat:
  71n

def LOT() -> Nat:
  72n

def BASE() -> Nat:
  73n

def QUOTE() -> Nat:
  74n

def ONE_BASE() -> Nat:
  75n

# Math
# ----

def now_ns() -> IO(Nat):
  do IO<Nat>:
    t : Nat <- Evm.timestamp()
    return (t * 1000000000n : Nat)

def div_ceil(+a: Nat, +b: Nat) -> Nat:
  Bool.pick(Nat, Nat.is_eq(a, 0n), 0n, ((a - 1n) / b + 1n : Nat))

# a fee of rate (bps times 1000) on v, rounded up or down
def bps_ceil(+v: Nat, +rate: Nat) -> Nat:
  div_ceil((rate * v : Nat), 10000000n)

def bps_floor(+v: Nat, +rate: Nat) -> Nat:
  (rate * v / 10000000n : Nat)

# a price's priority on its side: lower is better, bids by price downward
def priority(bid: Bool, +price: Nat) -> Nat:
  match bid:
    case True{}:
      Evm.wsub(Evm.not(0n), price)
    case False{}:
      (price + 1n : Nat)

# Allocator
# ---------

def FREE_COUNT() -> Nat:
  50n

def NEXT_INDEX() -> Nat:
  52n

def NEXT_UID() -> Nat:
  53n

def free_slot(+n: Nat) -> Nat:
  Evm.at(n, 51n)

def fresh_index() -> IO(Nat):
  do IO<Nat>:
    +i : Nat <- Evm.get(NEXT_INDEX())
    Evm.put(NEXT_INDEX(), (i + 1n : Nat))
    return i

def reuse_index(+free: Nat) -> IO(Nat):
  do IO<Nat>:
    +i : Nat <- Evm.get(free_slot((free - 1n : Nat)))
    Evm.put(free_slot((free - 1n : Nat)), 0n)
    Evm.put(FREE_COUNT(), (free - 1n : Nat))
    return i

# the last index freed, else a new one
def alloc_index() -> IO(Nat):
  do IO<Nat>:
    +free : Nat <- Evm.get(FREE_COUNT())
    Bool.pick(IO(Nat), Nat.is_eq(free, 0n), fresh_index(), reuse_index(free))

def free_index(+i: Nat) -> IO(Unit):
  do IO<Unit>:
    +free : Nat <- Evm.get(FREE_COUNT())
    Evm.put(free_slot(free), i)
    Evm.put(FREE_COUNT(), (free + 1n : Nat))

# a fresh order id: its index, then a counter (createOrderId)
def next_id() -> IO(Nat):
  do IO<Nat>:
    i : Nat <- alloc_index()
    +uid : Nat <- Evm.get(NEXT_UID())
    Evm.put(NEXT_UID(), (uid + 1n : Nat))
    return Evm.or(Evm.shl(i, 64n), uid)

def init_book() -> IO(Unit):
  do IO<Unit>:
    Evm.put(NEXT_INDEX(), 1n)
    Evm.put(NEXT_UID(), 1n)

# Owner lists
# -----------

def latest(+owner: Nat) -> Nat:
  Evm.at(owner, 40n)

def owned(+i: Nat, +f: Nat) -> Nat:
  Evm.field(Evm.at(i, 41n), f)

def user_next(+i: Nat) -> IO(Nat):
  Evm.get(owned(i, 0n))

# puts i first on its owner's list
def user_add(+owner: Nat, +i: Nat) -> IO(Unit):
  do IO<Unit>:
    +first : Nat <- Evm.get(latest(owner))
    Evm.put(owned(i, 0n), first)
    Evm.put(owned(i, 1n), 0n)
    Evm.branch(Nat.is_eq(first, 0n), Evm.done(), Evm.put(owned(first, 1n), i))
    Evm.put(latest(owner), i)

def user_remove(+owner: Nat, +i: Nat) -> IO(Unit):
  do IO<Unit>:
    +next : Nat <- Evm.get(owned(i, 0n))
    +prev : Nat <- Evm.get(owned(i, 1n))
    Evm.branch(Nat.is_eq(prev, 0n), Evm.done(), Evm.put(owned(prev, 0n), next))
    Evm.branch(Nat.is_eq(next, 0n), Evm.done(), Evm.put(owned(next, 1n), prev))
    Evm.put(owned(i, 0n), 0n)
    Evm.put(owned(i, 1n), 0n)
    first : Nat <- Evm.get(latest(owner))
    Evm.branch(Nat.is_eq(first, i), Evm.put(latest(owner), next), Evm.done())

# Sides
# -----

# a side of the book: the bids (True) or the asks, as storage numbers them
def side(bids: Bool) -> Nat:
  Evm.word(bids)

def best_slot(bids: Bool) -> Nat:
  (30n + side(bids) : Nat)

def link(+i: Nat, bids: Bool, +f: Nat) -> Nat:
  Evm.field(Evm.at(i, (20n + side(bids) : Nat)), f)

def level_tail(+priority: Nat, bids: Bool) -> Nat:
  Evm.at(priority, (32n + side(bids) : Nat))

def best(+bids: Bool) -> IO(Nat):
  Evm.get(best_slot(bids))

def next(+bids: Bool, +i: Nat) -> IO(Nat):
  Evm.get(link(i, bids, 0n))

# links i between prev and next (either 0 at an end)
def splice(+bids: Bool, +prev: Nat, +next: Nat, +i: Nat) -> IO(Unit):
  do IO<Unit>:
    Evm.put(link(i, bids, 0n), next)
    Evm.put(link(i, bids, 1n), prev)
    Evm.branch(Nat.is_eq(prev, 0n), Evm.put(best_slot(bids), i), Evm.put(link(prev, bids, 0n), i))
    Evm.branch(Nat.is_eq(next, 0n), Evm.done(), Evm.put(link(next, bids, 1n), i))

# a new price level: i goes before the first order of a worse priority
def find_level(fuel: Nat, +bids: Bool, +p: Nat, +prev: Nat, +at: Nat, +i: Nat) -> IO(Unit):
  match fuel:
    case 0n:
      Evm.stuck(Unit)
    case 1n+fuel:
      Evm.branch(Nat.is_eq(at, 0n), splice(bids, prev, 0n, i), do IO<Unit>:
        q : Nat <- Evm.get(link(at, bids, 2n))
        +after : Nat <- next(bids, at)
        Evm.branch((q > p : Nat), splice(bids, prev, at, i), find_level(fuel, bids, p, at, after, i)))

# rests i on its side at priority p: last at its level (price-time)
def insert(+bids: Bool, +p: Nat, +i: Nat) -> IO(Unit):
  do IO<Unit>:
    Evm.put(link(i, bids, 2n), p)
    +tail : Nat <- Evm.get(level_tail(p, bids))
    +first : Nat <- best(bids)
    Evm.branch(Nat.is_eq(tail, 0n), find_level(Evm.FUEL(), bids, p, 0n, first, i), do IO<Unit>:
      after : Nat <- next(bids, tail)
      splice(bids, tail, after, i))
    Evm.put(level_tail(p, bids), i)

# the priority of the order before i (none: 0)
def priority_before(+prev: Nat, +bids: Bool) -> IO(Nat):
  Bool.pick(IO(Nat), Nat.is_eq(prev, 0n), Evm.pure(0n), Evm.get(link(prev, bids, 2n)))

# takes i out of its side: the order after it
def erase(+bids: Bool, +i: Nat) -> IO(Nat):
  do IO<Nat>:
    +p : Nat <- Evm.get(link(i, bids, 2n))
    +next : Nat <- next(bids, i)
    +prev : Nat <- Evm.get(link(i, bids, 1n))
    first : Nat <- best(bids)
    Evm.branch(Nat.is_eq(first, i), Evm.put(best_slot(bids), next), Evm.done())
    tail : Nat <- Evm.get(level_tail(p, bids))
    q : Nat <- priority_before(prev, bids)
    +new_tail : Nat = Bool.pick(Nat, Nat.is_ne(prev, 0n) && Nat.is_eq(q, p), prev, 0n)
    Evm.branch(Nat.is_eq(tail, i), Evm.put(level_tail(p, bids), new_tail), Evm.done())
    Evm.branch(Nat.is_eq(prev, 0n), Evm.done(), Evm.put(link(prev, bids, 0n), next))
    Evm.branch(Nat.is_eq(next, 0n), Evm.done(), Evm.put(link(next, bids, 1n), prev))
    Evm.put(link(i, bids, 0n), 0n)
    Evm.put(link(i, bids, 1n), 0n)
    Evm.put(link(i, bids, 2n), 0n)
    return next

# Vault
# -----

def balance_slot(+owner: Nat, +token: Nat) -> Nat:
  Evm.at(token, Evm.at(owner, 60n))

def balance(+owner: Nat, +token: Nat) -> IO(Nat):
  Evm.get(balance_slot(owner, token))

def credit(+owner: Nat, +token: Nat, +amount: Nat) -> IO(Unit):
  do IO<Unit>:
    have : Nat <- balance(owner, token)
    Evm.put(balance_slot(owner, token), (have + amount : Nat))

def debit(+owner: Nat, +token: Nat, +amount: Nat) -> IO(Unit):
  do IO<Unit>:
    +have : Nat <- balance(owner, token)
    Evm.check((have >= amount : Nat), "InsufficientBalance(uint256,uint256)", [have, amount])
    Evm.put(balance_slot(owner, token), (have - amount : Nat))

def transfer(+from: Nat, +to: Nat, +token: Nat, +amount: Nat) -> IO(Unit):
  Evm.branch(Nat.is_eq(amount, 0n), Evm.done(), do IO<Unit>:
    debit(from, token, amount)
    credit(to, token, amount))

# an owner's balance into the pool's own (a lock), and back out
def use(+owner: Nat, +token: Nat, +amount: Nat) -> IO(Unit):
  do IO<Unit>:
    pool : Nat <- Evm.address()
    transfer(owner, pool, token, amount)

def release(+owner: Nat, +token: Nat, +amount: Nat) -> IO(Unit):
  do IO<Unit>:
    pool : Nat <- Evm.address()
    transfer(pool, owner, token, amount)

def head(ws: List<Nat>) -> Nat:
  match ws:
    case Con{h, _}:
      h
    case Nil{}:
      0n

# SafeERC20's verdict on a token call: a revert bubbles up; an answer of no
# data needs the token to have code, else its first word must be 1
def safe_result(+token: Nat, answer: Result<&1, &1, List<Nat>, List<Nat>>) -> IO(Unit):
  match answer:
    case Fail{ws}:
      do IO<Unit>:
        n : Nat <- Evm.returndatasize()
        Evm.revert_bytes(ws, n)
    case Done{ws}:
      do IO<Unit>:
        +n : Nat <- Evm.returndatasize()
        code : Nat <- Evm.extcodesize(token)
        +ok : Bool = Bool.pick(Bool, Nat.is_eq(n, 0n), (code > 0n : Nat), Nat.is_eq(head(ws), 1n))
        Evm.check(ok, "SafeERC20FailedOperation(address)", [token])

def safe_transfer_from(+token: Nat, +from: Nat, +to: Nat, +amount: Nat) -> IO(Unit):
  do IO<Unit>:
    answer : Result<&1, &1, List<Nat>, List<Nat>> <- Evm.call(token, 0n, Evm.sel("transferFrom(address,address,uint256)"), [from, to, amount])
    safe_result(token, answer)

def safe_transfer(+token: Nat, +to: Nat, +amount: Nat) -> IO(Unit):
  do IO<Unit>:
    answer : Result<&1, &1, List<Nat>, List<Nat>> <- Evm.call(token, 0n, Evm.sel("transfer(address,uint256)"), [to, amount])
    safe_result(token, answer)

# Events
# ------

def placed(+o: Order) -> IO(Unit):
  Evm.emit("OrderPlaced(uint128,(uint128,bool,address,uint64,uint256,uint256,uint256,uint64))", [Order.id(o)], Order.words(o))

def rested(+id: Nat) -> IO(Unit):
  Evm.emit("OrderRested(uint128)", [id], [])

def cancelled(+id: Nat) -> IO(Unit):
  Evm.emit("OrderCancelled(uint128)", [id], [])

def expired(+id: Nat) -> IO(Unit):
  Evm.emit("OrderExpired(uint128)", [id], [])

def self_matched(+id: Nat) -> IO(Unit):
  Evm.emit("OrderCancelledSelfMatch(uint128)", [id], [])

# a fill of q: the taker and the maker after it
def filled(+taker: Order, +maker: Order, +q: Nat) -> IO(Unit):
  Evm.emit("OrderFilled(uint128,uint128,uint256,uint256,uint256,uint256)", [Order.id(taker), Order.id(maker)],
    [q, Order.left(taker), Order.left(maker), Order.price(maker)])

# Getters
# -------

# a list with its length
def cons_counted(h: Nat, p: Nat & List<Nat>) -> Nat & List<Nat>:
  (n, rest) = p
  ((n + 1n : Nat), h <> rest)

def counted(ls: List<Nat>) -> Nat & List<Nat>:
  match ls:
    case Nil{}:
      (0n, [])
    case Con{h, t}:
      cons_counted(h, counted(t))

def abi_counted(+width: Nat, p: Nat & List<Nat>) -> List<Nat>:
  (len, ws) = p
  32n <> ((len / width : Nat) <> ws)

# the ABI answer of a dynamic array of width-word items: offset, count, words
def abi_array(+width: Nat, ws: List<Nat>) -> List<Nat>:
  abi_counted(width, counted(ws))

def get_order() -> IO(Unit):
  do IO<Unit>:
    Evm.nonpayable(1n)
    +id : Nat <- Evm.arg(0n)
    Evm.when(Nat.is_eq(Evm.shr(id, 128n), 0n))
    +o : Order <- load(index(id))
    Evm.check(Nat.is_eq(Order.id(o), id), "IncorrectOrder()", [])
    Evm.ret(Order.words(o))

# a level's (price, quantity) words; none before the first
def level(+count: Nat, +price: Nat, +qty: Nat) -> List<Nat>:
  Bool.pick(List<Nat>, Nat.is_eq(count, 0n), [], [price, qty])

# the side's levels from its best, max at most, as (price, quantity) words:
# count levels so far, the last (price, qty) still open
def levels(+fuel: Nat, +bids: Bool, +at: Nat, +now: Nat, +max: Nat, +count: Nat, +price: Nat, +qty: Nat) -> IO(List<Nat>):
  match fuel:
    case 0n:
      Evm.stuck(List<Nat>)
    case 1n+fuel:
      Bool.pick(IO(List<Nat>), Nat.is_eq(at, 0n), IO.pure(List<Nat>, level(count, price, qty)), do IO<List<Nat>>:
        +o : Order <- load(at)
        +after : Nat <- next(bids, at)
        +same : Bool = (count > 0n : Nat) && Nat.is_eq(Order.price(o), price)
        Bool.pick(IO(List<Nat>), Bool.not(Order.alive(o, now)), levels(fuel, bids, after, now, max, count, price, qty),
        Bool.pick(IO(List<Nat>), same, levels(fuel, bids, after, now, max, count, price, (qty + Order.left(o) : Nat)),
        Bool.pick(IO(List<Nat>), Nat.is_eq(count, max), IO.pure(List<Nat>, level(count, price, qty)), do IO<List<Nat>>:
          rest : List<Nat> <- levels(fuel, bids, after, now, max, (count + 1n : Nat), Order.price(o), Order.left(o))
          return List.append(&1, Nat, level(count, price, qty), rest)))))

def get_book_levels() -> IO(Unit):
  do IO<Unit>:
    Evm.nonpayable(2n)
    +bids : Bool <- Evm.arg_bool(0n)
    +max : Nat <- Evm.arg(1n)
    Evm.when(Nat.is_eq(Evm.shr(max, 64n), 0n))
    +now : Nat <- now_ns()
    first : Nat <- best(bids)
    ls : List<Nat> <- levels(Evm.FUEL(), bids, first, now, max, 0n, 0n, 0n)
    Evm.ret(abi_array(2n, ls))

def keep_if(c: Bool, x: Nat, rest: List<Nat>) -> List<Nat>:
  match c:
    case True{}:
      x <> rest
    case False{}:
      rest

# the owner's live orders from at, newest first
def open_orders(+fuel: Nat, +at: Nat, +now: Nat) -> IO(List<Nat>):
  match fuel:
    case 0n:
      Evm.stuck(List<Nat>)
    case 1n+fuel:
      Bool.pick(IO(List<Nat>), Nat.is_eq(at, 0n), IO.pure(List<Nat>, []), do IO<List<Nat>>:
        +o : Order <- load(at)
        after : Nat <- user_next(at)
        rest : List<Nat> <- open_orders(fuel, after, now)
        return keep_if(Order.alive(o, now), Order.id(o), rest))

def get_own_open_orders() -> IO(Unit):
  do IO<Unit>:
    Evm.nonpayable(0n)
    +who : Nat <- Evm.caller()
    +now : Nat <- now_ns()
    first : Nat <- Evm.get(latest(who))
    ids : List<Nat> <- open_orders(Evm.FUEL(), first, now)
    Evm.ret(abi_array(1n, ids))

def get_book_parameters() -> IO(Unit):
  do IO<Unit>:
    Evm.nonpayable(0n)
    tick : Nat <- Evm.get(TICK())
    min : Nat <- Evm.get(MIN_QUANTITY())
    lot : Nat <- Evm.get(LOT())
    Evm.ret([tick, min, lot])

def get_withdrawable_balance() -> IO(Unit):
  do IO<Unit>:
    Evm.nonpayable(2n)
    +owner : Nat <- Evm.arg_address(0n)
    +token : Nat <- Evm.arg_address(1n)
    have : Nat <- balance(owner, token)
    Evm.ret([have])

#|SOME PROOFS FAIL
#|Error: 82 defs rely on unsafe or foreign code:
#|defs that depend on foreign effects: ../../bend2/evm.calldatasize, ../../bend2/evm.calldataload, ../../bend2/evm.caller, ../../bend2/evm.origin, ../../bend2/evm.callvalue, ../../bend2/evm.address, ../../bend2/evm.timestamp, ../../bend2/evm.number, ../../bend2/evm.chainid, ../../bend2/evm.selfbalance, ../../bend2/evm.balance, ../../bend2/evm.extcodesize, ../../bend2/evm.sload, ../../bend2/evm.sstore, ../../bend2/evm.tload, ../../bend2/evm.tstore, ../../bend2/evm.log, ../../bend2/evm.ret, ../../bend2/evm.revert, ../../bend2/evm.abort, ../../bend2/evm.stuck, ../../bend2/evm.revert_bytes, ../../bend2/evm.gas, ../../bend2/evm.returndatasize, ../../bend2/evm.call, ../../bend2/evm.staticcall, ../../bend2/evm.send, ../../bend2/evm.when, ../../bend2/evm.require, ../../bend2/evm.selector, ../../bend2/evm.arg, ../../bend2/evm.arg_address, ../../bend2/evm.arg_bool, ../../bend2/evm.nonpayable, ../../bend2/evm.get, ../../bend2/evm.put, ../../bend2/evm.check, ../../bend2/evm.fail, ../../bend2/evm.emit, ../../bend2/evm.serve, load, store, clear, now_ns, fresh_index, reuse_index, alloc_index, free_index, next_id, init_book, user_next, user_add, user_remove, best, next, splice, find_level, insert, priority_before, erase, balance, credit, debit, transfer, use, release, safe_result, safe_transfer_from, safe_transfer, placed, rested, cancelled, expired, self_matched, filled, get_order, levels, get_book_levels, open_orders, get_own_open_orders, get_book_parameters, get_withdrawable_balance
#|exit 1
