# somnia-dex-protocol's SpotPool as an EVM contract: the order book's core
# (placeOrder of every order type and self-match option, the price-time
# matching walk, cancelOrder, reduceOrder, the lazy expiry of an owner's
# orders), SpotPool's settlement (the auto-pull of a placement's funds from
# the wallet, the locks, maker and taker fees, the auto-delivered payouts)
# and its midpoint EMA, the vault (deposit, withdraw) and the getters, with
# the Solidity pool's ABI, events and errors. Not ported (they revert as
# unknown selectors): batches, amends, the ...For entries, sweeps, builders,
# the operator registry, the native token and the reentrancy guard.
#
# code budget: 150000 bytes (past EIP-170; Somnia allows it)
import Base
import ../../bend2/evm.bend as Evm
import ownable2step.bend as Own
import orderbook.bend as B

# Storage
# -------

def ONE_QUOTE() -> Nat:
  76n

def TAKER_FEE() -> Nat:
  77n

def MAKER_FEE() -> Nat:
  78n

def FEE_RECIPIENT() -> Nat:
  79n

def MAX_BUILDER_FEE() -> Nat:
  80n

# the midpoint EMA: its interval and alpha, its value and time, and the last
# mark price emitted
def EMA_INTERVAL() -> Nat:
  81n

def EMA_ALPHA() -> Nat:
  82n

def EMA() -> Nat:
  83n

def EMA_AT() -> Nat:
  84n

def LAST_MARK() -> Nat:
  85n

def INITIALIZED() -> Nat:
  86n

def manual_vault(+user: Nat) -> Nat:
  Evm.at(user, 61n)

# an order's settlement (SpotPool's OrderInfo): its locked base and quote,
# whether its payouts go to the wallet, and its id
def settlement(+i: Nat, +f: Nat) -> Nat:
  Evm.field(Evm.at(i, 11n), f)

def locked_base(+i: Nat) -> Nat:
  settlement(i, 0n)

def locked_quote(+i: Nat) -> Nat:
  settlement(i, 1n)

def auto_deliver(+i: Nat) -> Nat:
  settlement(i, 2n)

def info_id(+i: Nat) -> Nat:
  settlement(i, 3n)

# the slot of what the order locks: quote for a bid, base for an ask
def locked(+o: B.Order) -> Nat:
  Bool.pick(Nat, B.Order.bid(o), locked_quote(B.Order.index(o)), locked_base(B.Order.index(o)))

def less(+at: Nat, +amount: Nat) -> IO(Unit):
  do IO<Unit>:
    have : Nat <- Evm.get(at)
    Evm.put(at, (have - amount : Nat))

# base at a price, in quote, rounded down or up
def quote_floor(+q: Nat, +price: Nat) -> IO(Nat):
  do IO<Nat>:
    one : Nat <- Evm.get(B.ONE_BASE())
    return (q * price / one : Nat)

def quote_ceil(+q: Nat, +price: Nat) -> IO(Nat):
  do IO<Nat>:
    one : Nat <- Evm.get(B.ONE_BASE())
    return B.div_ceil((q * price : Nat), one)

# the order's token: quote for a bid, base for an ask
def token(+o: B.Order) -> IO(Nat):
  Bool.pick(IO(Nat), B.Order.bid(o), Evm.get(B.QUOTE()), Evm.get(B.BASE()))

# Midpoint EMA
# ------------

# the first live order of a side from at (none: 0)
def best_live(+fuel: Nat, +bids: Bool, +at: Nat, +now: Nat) -> IO(Nat):
  match fuel:
    case 0n:
      Evm.stuck(Nat)
    case 1n+fuel:
      Bool.pick(IO(Nat), Nat.is_eq(at, 0n), Evm.pure(0n), do IO<Nat>:
        expiry : Nat <- Evm.get(B.slot(at, 7n))
        after : Nat <- B.next(bids, at)
        Bool.pick(IO(Nat), (now <= expiry : Nat), Evm.pure(at), best_live(fuel, bids, after, now)))

# the EMA is settled for this block's time: no more updates in this tx
def settle_ema(+now: Nat) -> IO(Unit):
  Evm.tstore(1n, now)

def mark_price(+mark: Nat, +raw: Nat) -> IO(Unit):
  do IO<Unit>:
    last : Nat <- Evm.get(LAST_MARK())
    Evm.branch(Nat.is_eq(mark, last), Evm.done(), do IO<Unit>:
      Evm.put(LAST_MARK(), mark)
      base : Nat <- Evm.get(B.BASE())
      Evm.emit("MarkPriceUpdated(address,uint256,uint256)", [base], [mark, raw]))

def ONE() -> Nat:
  Evm.hex("de0b6b3a7640000")

def ema_step(+now: Nat, +raw: Nat, +ema: Nat) -> IO(Unit):
  do IO<Unit>:
    interval : Nat <- Evm.get(EMA_INTERVAL())
    +alpha : Nat <- Evm.get(EMA_ALPHA())
    +next : Nat = ((alpha * raw + (ONE() - alpha) * ema) / ONE() : Nat)
    Evm.branch(Nat.is_eq(interval, 0n), mark_price(raw, raw), do IO<Unit>:
      Evm.put(EMA_AT(), now)
      Evm.put(EMA(), next)
      settle_ema(now)
      mark_price(next, raw))

# the midpoint of the best bid and ask, capped, into the EMA
def midpoint(+now: Nat, +bid: Nat, +ask: Nat) -> IO(Unit):
  Evm.branch(Nat.is_eq(bid, 0n) || Nat.is_eq(ask, 0n), Evm.done(), do IO<Unit>:
    +b : Nat <- Evm.get(B.slot(bid, 4n))
    +a : Nat <- Evm.get(B.slot(ask, 4n))
    +cap : Nat = Evm.hex("197d4df19d605767337e9f14d3eec8920e400000000000000")
    +raw : Nat = Nat.min((b / 2n + a / 2n + (b % 2n + a % 2n) / 2n : Nat), cap)
    +ema : Nat <- Evm.get(EMA())
    Evm.branch(Nat.is_eq(ema, 0n), do IO<Unit>:
      Evm.put(EMA(), raw)
      Evm.put(EMA_AT(), now)
      mark_price(raw, raw), ema_step(now, raw, ema)))

def ema_due(+now: Nat) -> IO(Bool):
  do IO<Bool>:
    ema : Nat <- Evm.get(EMA())
    +interval : Nat <- Evm.get(EMA_INTERVAL())
    at : Nat <- Evm.get(EMA_AT())
    return Nat.is_eq(ema, 0n) || Nat.is_eq(interval, 0n) || (Evm.wsub(now, at) >= interval * 1000000000n : Nat)

# _checkAndEmitMidpointChange
def check_mid() -> IO(Unit):
  do IO<Unit>:
    +now : Nat <- B.now_ns()
    settled : Nat <- Evm.tload(1n)
    Evm.branch(Nat.is_eq(settled, now), Evm.done(), do IO<Unit>:
      due : Bool <- ema_due(now)
      Evm.branch(due, do IO<Unit>:
        top_bid : Nat <- B.best(True{})
        bid : Nat <- best_live(Evm.FUEL(), True{}, top_bid, now)
        top_ask : Nat <- B.best(False{})
        ask : Nat <- best_live(Evm.FUEL(), False{}, top_ask, now)
        midpoint(now, bid, ask), settle_ema(now)))

# Payouts
# -------

# _trySendExternal's verdict on transfer(to, amount): no data needs code,
# else the answer must be a bool word, and true
def sent(+t: Nat, answer: Result<&1, &1, List<Nat>, List<Nat>>) -> IO(Bool):
  match answer:
    case Fail{_}:
      IO.pure(Bool, False{})
    case Done{ws}:
      do IO<Bool>:
        +n : Nat <- Evm.returndatasize()
        code : Nat <- Evm.extcodesize(t)
        +w : Nat = B.head(ws)
        Evm.when(Nat.is_ne(n, 32n) || (w < 2n : Nat))
        return Bool.pick(Bool, Nat.is_eq(n, 0n), (code > 0n : Nat), Nat.is_eq(n, 32n) && Nat.is_eq(w, 1n))

def try_send(+to: Nat, +t: Nat, +amount: Nat) -> IO(Bool):
  do IO<Bool>:
    +gas : Nat <- Evm.gas()
    Evm.check((gas >= 1500000n : Nat), "InsufficientGasForPayout(uint256)", [gas])
    answer : Result<&1, &1, List<Nat>, List<Nat>> <- Evm.call(t, 0n, Evm.sel("transfer(address,uint256)"), [to, amount])
    sent(t, answer)

def kept(ok: Bool, +owner: Nat, +t: Nat, +amount: Nat) -> IO(Unit):
  match ok:
    case True{}:
      Evm.done()
    case False{}:
      do IO<Unit>:
        B.credit(owner, t, amount)
        Evm.emit("PayoutFallbackToVault(address,address,uint256)", [owner, t], [amount])

# _dispatchPayout: an auto-pulled order's payout goes to the wallet, kept in
# the vault if the send fails
def payout(+owner: Nat, +i: Nat, +t: Nat, +amount: Nat) -> IO(Unit):
  do IO<Unit>:
    auto : Nat <- Evm.get(auto_deliver(i))
    Evm.branch(Nat.is_eq(amount, 0n) || Nat.is_eq(auto, 0n), Evm.done(), do IO<Unit>:
      B.debit(owner, t, amount)
      ok : Bool <- try_send(owner, t, amount)
      kept(ok, owner, t, amount))

# Hooks
# -----

# _onOrderRemoved: the locks back to the owner
def on_removed(+o: B.Order) -> IO(Unit):
  do IO<Unit>:
    +i : Nat = B.Order.index(o)
    +owner : Nat = B.Order.owner(o)
    +quote_left : Nat <- Evm.get(locked_quote(i))
    +base_left : Nat <- Evm.get(locked_base(i))
    Evm.put(locked_base(i), 0n)
    Evm.put(locked_quote(i), 0n)
    Evm.put(info_id(i), 0n)
    +quote : Nat <- Evm.get(B.QUOTE())
    +base : Nat <- Evm.get(B.BASE())
    B.release(owner, quote, quote_left)
    B.release(owner, base, base_left)
    payout(owner, i, quote, quote_left)
    payout(owner, i, base, base_left)
    Evm.put(auto_deliver(i), 0n)
    check_mid()

# _cleanupRemovedOrder
def cleanup(+i: Nat, +o: B.Order) -> IO(Unit):
  do IO<Unit>:
    on_removed(o)
    B.user_remove(B.Order.owner(o), i)
    B.clear(i)
    B.free_index(i)

# an order's fee on a fill of q at price: in quote for a bid, base for an ask
def fee(+o: B.Order, +q: Nat, +price: Nat, +rate: Nat) -> IO(Nat):
  Bool.pick(IO(Nat), B.Order.bid(o), do IO<Nat>:
    quote : Nat <- quote_floor(q, price)
    return B.bps_floor(quote, rate), Evm.pure(B.bps_floor(q, rate)))

# _onOrderFilled: the maker pays its fee from its lock and the taker from its
# vault; each side's proceeds come out of the other's lock
def on_filled(+taker: B.Order, +maker: B.Order, +q: Nat) -> IO(Unit):
  do IO<Unit>:
    +ti : Nat = B.Order.index(taker)
    +mi : Nat = B.Order.index(maker)
    +price : Nat = B.Order.price(maker)
    +recipient : Nat <- Evm.get(FEE_RECIPIENT())
    maker_rate : Nat <- Evm.get(MAKER_FEE())
    taker_rate : Nat <- Evm.get(TAKER_FEE())
    +maker_fee : Nat <- fee(maker, q, price, maker_rate)
    maker_token : Nat <- token(maker)
    less(locked(maker), maker_fee)
    B.release(recipient, maker_token, maker_fee)
    taker_fee : Nat <- fee(taker, q, price, taker_rate)
    taker_token : Nat <- token(taker)
    B.transfer(B.Order.owner(taker), recipient, taker_token, taker_fee)
    +quote_q : Nat <- quote_floor(q, price)
    +quote : Nat <- Evm.get(B.QUOTE())
    +base : Nat <- Evm.get(B.BASE())
    Evm.branch(B.Order.bid(maker), do IO<Unit>:
      less(locked_quote(mi), quote_q)
      less(locked_base(ti), q)
      B.release(B.Order.owner(taker), quote, quote_q)
      B.release(B.Order.owner(maker), base, q)
      payout(B.Order.owner(taker), ti, quote, quote_q)
      payout(B.Order.owner(maker), mi, base, q), do IO<Unit>:
      less(locked_base(mi), q)
      less(locked_quote(ti), quote_q)
      B.release(B.Order.owner(taker), base, q)
      B.release(B.Order.owner(maker), quote, quote_q)
      payout(B.Order.owner(taker), ti, base, q)
      payout(B.Order.owner(maker), mi, quote, quote_q))
    check_mid()

# _onOrderReduced: the reduction's share of the lock back
def on_reduced(+o: B.Order, +reduction: Nat) -> IO(Unit):
  do IO<Unit>:
    +i : Nat = B.Order.index(o)
    +owner : Nat = B.Order.owner(o)
    +rate : Nat <- Evm.get(MAKER_FEE())
    Evm.branch(B.Order.bid(o), do IO<Unit>:
      +q : Nat <- quote_floor(reduction, B.Order.price(o))
      +back : Nat = (q + B.bps_floor(q, rate) : Nat)
      +quote : Nat <- Evm.get(B.QUOTE())
      less(locked_quote(i), back)
      B.release(owner, quote, back)
      payout(owner, i, quote, back), do IO<Unit>:
      +back : Nat = (reduction + B.bps_floor(reduction, rate) : Nat)
      +base : Nat <- Evm.get(B.BASE())
      less(locked_base(i), back)
      B.release(owner, base, back)
      payout(owner, i, base, back))

# Vault
# -----

def NATIVE() -> Nat:
  Evm.hex("28f34DeFd2b4CB48d9eE6d89f2Be4Bc601694c00")

def require_pool_token(+t: Nat) -> IO(Unit):
  do IO<Unit>:
    base : Nat <- Evm.get(B.BASE())
    quote : Nat <- Evm.get(B.QUOTE())
    Evm.check(Nat.is_eq(t, base) || Nat.is_eq(t, quote), "InvalidDepositOrWithdrawal()", [])

# ERC20Vault._depositFor
def deposit_for(+user: Nat, +t: Nat, +amount: Nat) -> IO(Unit):
  do IO<Unit>:
    Evm.check((amount > 0n : Nat), "InvalidAmount()", [])
    require_pool_token(t)
    pool : Nat <- Evm.address()
    B.safe_transfer_from(t, user, pool, amount)
    B.credit(user, t, amount)

def deposit() -> IO(Unit):
  do IO<Unit>:
    Evm.nonpayable(2n)
    +t : Nat <- Evm.arg_address(0n)
    +amount : Nat <- Evm.arg(1n)
    Evm.check(Nat.is_ne(t, NATIVE()), "UseDepositNative()", [])
    who : Nat <- Evm.caller()
    deposit_for(who, t, amount)

def withdraw() -> IO(Unit):
  do IO<Unit>:
    Evm.nonpayable(2n)
    +t : Nat <- Evm.arg_address(0n)
    +amount : Nat <- Evm.arg(1n)
    Evm.check((amount > 0n : Nat), "InvalidAmount()", [])
    require_pool_token(t)
    +who : Nat <- Evm.caller()
    B.debit(who, t, amount)
    B.safe_transfer(t, who, amount)

# Placement
# ---------

# _calcAutoPullRequirement (no builder fee): the principal and the worst fee
def pull_need(+o: B.Order) -> IO(Nat):
  do IO<Nat>:
    taker : Nat <- Evm.get(TAKER_FEE())
    maker : Nat <- Evm.get(MAKER_FEE())
    +worst : Nat = Nat.max(taker, maker)
    one : Nat <- Evm.get(B.ONE_BASE())
    +principal : Nat = B.div_ceil((B.Order.full(o) * B.Order.price(o) : Nat), one)
    return Bool.pick(Nat, B.Order.bid(o), (principal + B.bps_ceil(principal, worst) : Nat),
      (B.Order.full(o) + B.bps_ceil(B.Order.full(o), worst) : Nat))

def no_value() -> IO(Unit):
  do IO<Unit>:
    v : Nat <- Evm.callvalue()
    Evm.check(Nat.is_eq(v, 0n), "UnexpectedNativeDeposit()", [])

# pulls from the wallet what the vault lacks of the order's need
def auto_pull(+o: B.Order) -> IO(Unit):
  do IO<Unit>:
    +owner : Nat = B.Order.owner(o)
    +t : Nat <- token(o)
    +need : Nat <- pull_need(o)
    +have : Nat <- B.balance(owner, t)
    no_value()
    Evm.branch((need > have : Nat), deposit_for(owner, t, (need - have : Nat)), Evm.done())

def no_builder(+builder: Nat, +builder_fee: Nat) -> IO(Unit):
  do IO<Unit>:
    cap : Nat <- Evm.get(MAX_BUILDER_FEE())
    Evm.branch(Nat.is_eq(builder, 0n), Evm.check(Nat.is_eq(builder_fee, 0n), "InvalidBuilder()", []),
      Evm.branch(Nat.is_eq(cap, 0n), Evm.fail("BuilderCodesNotSupported()", []), Evm.abort()))

# _onOrderPlaced: pulls what the order needs, then locks its principal and
# the maker fee on what will rest
def on_placed(+o: B.Order, +on_book: Nat, +builder: Nat, +builder_fee: Nat) -> IO(Unit):
  do IO<Unit>:
    +owner : Nat = B.Order.owner(o)
    +i : Nat = B.Order.index(o)
    manual : Nat <- Evm.get(manual_vault(owner))
    +auto : Bool = Nat.is_eq(manual, 0n)
    Evm.branch(auto, auto_pull(o), no_value())
    no_builder(builder, builder_fee)
    Evm.put(info_id(i), B.Order.id(o))
    Evm.put(auto_deliver(i), Evm.word(auto))
    +rate : Nat <- Evm.get(MAKER_FEE())
    Evm.branch(B.Order.bid(o), do IO<Unit>:
      +principal : Nat <- quote_ceil(B.Order.full(o), B.Order.price(o))
      +resting : Nat <- quote_ceil(on_book, B.Order.price(o))
      +need : Nat = (principal + Bool.pick(Nat, (on_book > 0n : Nat), B.bps_ceil(resting, rate), 0n) : Nat)
      quote : Nat <- Evm.get(B.QUOTE())
      B.use(owner, quote, need)
      Evm.put(locked_quote(i), need), do IO<Unit>:
      +need : Nat = (B.Order.full(o) + Bool.pick(Nat, (on_book > 0n : Nat), B.bps_ceil(on_book, rate), 0n) : Nat)
      base : Nat <- Evm.get(B.BASE())
      B.use(owner, base, need)
      Evm.put(locked_base(i), need))

# Matching
# --------

# where the taker's walk is: stopped (ok false: a CancelTaker self-match
# on a dry run), or going on at the order at with left to fill
type Walk is Data:
  Walk{stopped: Bool, ok: Bool, at: Nat, left: Nat}

def Walk.stopped(w: Walk) -> Bool:
  match w:
    case Walk{stopped, _, _, _}:
      stopped

def Walk.ok(w: Walk) -> Bool:
  match w:
    case Walk{_, ok, _, _}:
      ok

def Walk.at(w: Walk) -> Nat:
  match w:
    case Walk{_, _, at, _}:
      at

def Walk.left(w: Walk) -> Nat:
  match w:
    case Walk{_, _, _, left}:
      left

def go(+at: Nat, +left: Nat) -> IO(Walk):
  IO.pure(Walk, Walk{False{}, True{}, at, left})

def stop(+ok: Bool, +left: Nat) -> IO(Walk):
  IO.pure(Walk, Walk{True{}, ok, 0n, left})

# the taker meets its owner's order: CancelMaker skips it (dry) or removes
# it; CancelTaker stops a dry run
def self_match(+bids: Bool, +at: Nat, +after: Nat, +o: B.Order, +left: Nat, +cancel_maker: Bool, +dry: Bool) -> IO(Walk):
  Bool.pick(IO(Walk), cancel_maker,
    Bool.pick(IO(Walk), dry, go(after, left), do IO<Walk>:
      +next : Nat <- B.erase(bids, at)
      cleanup(at, o)
      B.self_matched(B.Order.id(o))
      go(next, left)),
    Bool.pick(IO(Walk), dry, stop(False{}, 0n), Evm.stuck(Walk)))

# the taker fills against the order at (a dry run only counts it)
def fill(+taker: B.Order, +bids: Bool, +at: Nat, +after: Nat, +maker: B.Order, +left: Nat, +dry: Bool) -> IO(Walk):
  do IO<Walk>:
    +q : Nat = Nat.min(left, B.Order.left(maker))
    +taker_left : Nat = (left - q : Nat)
    +maker_left : Nat = (B.Order.left(maker) - q : Nat)
    +done : B.Order = B.Order.with_left(maker, maker_left)
    Bool.pick(IO(Walk), dry, go(after, taker_left), do IO<Walk>:
      Evm.put(B.slot(at, 6n), maker_left)
      on_filled(B.Order.with_left(taker, taker_left), done, q)
      B.filled(B.Order.with_left(taker, taker_left), done, q)
      Bool.pick(IO(Walk), Nat.is_eq(maker_left, 0n), do IO<Walk>:
        +next : Nat <- B.erase(bids, at)
        cleanup(at, done)
        go(next, taker_left), go(after, taker_left)))

# one step of the walk, at the order at: an expired one is passed by, one
# that does not cross stops it
def step(+taker: B.Order, +bids: Bool, +at: Nat, +left: Nat, +cancel_maker: Bool, +dry: Bool, +now: Nat) -> IO(Walk):
  do IO<Walk>:
    +o : B.Order <- B.load(at)
    +after : Nat <- B.next(bids, at)
    Bool.pick(IO(Walk), Bool.not(B.Order.alive(o, now)), go(after, left),
    Bool.pick(IO(Walk), Bool.not(B.Order.crosses(o, B.Order.price(taker))), stop(True{}, left), do IO<Walk>:
      Evm.check((B.Order.left(o) > 0n : Nat), "ZeroOrder()", [])
      Bool.pick(IO(Walk), Nat.is_eq(B.Order.owner(o), B.Order.owner(taker)),
        self_match(bids, at, after, o, left, cancel_maker, dry),
        fill(taker, bids, at, after, o, left, dry))))

# the taker's walk over the other side, from at, until it fills or stops
def walk(+fuel: Nat, +taker: B.Order, +bids: Bool, +at: Nat, +left: Nat, +cancel_maker: Bool, +dry: Bool, +now: Nat) -> IO(Walk):
  match fuel:
    case 0n:
      Evm.stuck(Walk)
    case 1n+fuel:
      Bool.pick(IO(Walk), Nat.is_eq(at, 0n) || Nat.is_eq(left, 0n), stop(True{}, left), do IO<Walk>:
        +w : Walk <- step(taker, bids, at, left, cancel_maker, dry, now)
        Bool.pick(IO(Walk), Walk.stopped(w), IO.pure(Walk, w),
          walk(fuel, taker, bids, Walk.at(w), Walk.left(w), cancel_maker, dry, now)))

# _cleanupUserExpiredOrders: the owner's expired orders, newest first
def sweep(+fuel: Nat, +at: Nat, +now: Nat) -> IO(Unit):
  match fuel:
    case 0n:
      Evm.stuck(Unit)
    case 1n+fuel:
      Evm.branch(Nat.is_eq(at, 0n), Evm.done(), do IO<Unit>:
        +o : B.Order <- B.load(at)
        +after : Nat <- B.user_next(at)
        Evm.branch(B.Order.alive(o, now), sweep(fuel, after, now), do IO<Unit>:
          _ : Nat <- B.erase(B.Order.bid(o), at)
          cleanup(at, o)
          B.expired(B.Order.id(o))
          sweep(fuel, after, now)))

# order types: 0 normal, 1 fill-or-kill, 2 immediate-or-cancel, 3 post-only
def is_type(+kind: Nat, +n: Nat) -> Bool:
  Nat.is_eq(kind, n)

# after the dry run left r: the type's verdict, then the real run
def place_checked(+taker: B.Order, +kind: Nat, +cancel_maker: Bool, +now: Nat, +builder: Nat, +builder_fee: Nat, +r: Nat) -> IO(Unit):
  do IO<Unit>:
    +qty : Nat = B.Order.full(taker)
    Evm.check(Bool.not(is_type(kind, 3n) && Nat.is_ne(r, qty)), "PostOnlyWouldCross()", [])
    Evm.check(Bool.not(is_type(kind, 1n) && Nat.is_ne(r, 0n)), "FillOrKillNotFillable()", [])
    Evm.check(Bool.not(is_type(kind, 2n) && Nat.is_eq(r, qty)), "ImmediateOrCancelNoFill()", [])
    +i : Nat = B.Order.index(taker)
    +other : Bool = Bool.not(B.Order.bid(taker))
    B.user_add(B.Order.owner(taker), i)
    on_placed(taker, Bool.pick(Nat, is_type(kind, 2n), 0n, r), builder, builder_fee)
    first : Nat <- B.best(other)
    w : Walk <- walk(Evm.FUEL(), taker, other, first, qty, cancel_maker, False{}, now)
    +o : B.Order = B.Order.with_left(taker, Walk.left(w))
    B.placed(o)
    Evm.branch(Nat.is_eq(B.Order.left(o), 0n) || is_type(kind, 2n), cleanup(i, o), do IO<Unit>:
      B.store(i, o)
      B.insert(B.Order.bid(o), B.priority(B.Order.bid(o), B.Order.price(o)), i)
      B.rested(B.Order.id(o))
      check_mid())
    Evm.ret([1n, B.Order.id(o)])

def place(+bid: Bool, +user: Nat, +price: Nat, +qty: Nat, +expiry: Nat, +kind: Nat, +cancel_maker: Bool, +builder: Nat, +builder_fee: Nat) -> IO(Unit):
  do IO<Unit>:
    +tick : Nat <- Evm.get(B.TICK())
    +lot : Nat <- Evm.get(B.LOT())
    +min : Nat <- Evm.get(B.MIN_QUANTITY())
    Evm.check((price > 0n : Nat), "InvalidPrice(uint256,uint256)", [price, tick])
    Evm.check(Nat.is_eq((price % tick : Nat), 0n), "InvalidPrice(uint256,uint256)", [price, tick])
    Evm.check(Nat.is_eq((qty % lot : Nat), 0n), "InvalidQuantity(uint256,uint256)", [qty, lot])
    +now : Nat <- B.now_ns()
    Evm.check((expiry >= now : Nat), "OrderAlreadyExpired()", [])
    +owner : Nat <- Evm.caller()
    mine : Nat <- Evm.get(B.latest(owner))
    sweep(Evm.FUEL(), mine, now)
    Evm.check((qty >= min : Nat), "QuantityBelowMinimum(uint256,uint256)", [qty, min])
    +id : Nat <- B.next_id()
    +taker : B.Order = B.Order{id, bid, owner, user, price, qty, qty, expiry}
    +other : Bool = Bool.not(bid)
    first : Nat <- B.best(other)
    +w : Walk <- walk(Evm.FUEL(), taker, other, first, qty, cancel_maker, True{}, now)
    Evm.branch(Walk.ok(w), place_checked(taker, kind, cancel_maker, now, builder, builder_fee, Walk.left(w)),
      Evm.fail("SelfMatchCancelTaker()", []))

def place_order() -> IO(Unit):
  do IO<Unit>:
    size : Nat <- Evm.calldatasize()
    Evm.when((size >= 292n : Nat))
    +bid : Bool <- Evm.arg_bool(0n)
    +user : Nat <- Evm.arg(1n)
    Evm.when(Nat.is_eq(Evm.shr(user, 64n), 0n))
    +price : Nat <- Evm.arg(2n)
    +qty : Nat <- Evm.arg(3n)
    +expiry : Nat <- Evm.arg(4n)
    Evm.when(Nat.is_eq(Evm.shr(expiry, 64n), 0n))
    +kind : Nat <- Evm.arg(5n)
    Evm.when((kind < 4n : Nat))
    +self_match : Nat <- Evm.arg(6n)
    Evm.when((self_match < 2n : Nat))
    +builder : Nat <- Evm.arg_address(7n)
    +builder_fee : Nat <- Evm.arg(8n)
    Evm.when(Nat.is_eq(Evm.shr(builder_fee, 96n), 0n))
    place(bid, user, price, qty, expiry, kind, Nat.is_eq(self_match, 1n), builder, builder_fee)

# Cancel, reduce
# --------------

# the caller's order, as stored
def owned(+id: Nat, +o: B.Order) -> IO(Unit):
  do IO<Unit>:
    +who : Nat <- Evm.caller()
    Evm.check(Nat.is_eq(B.Order.owner(o), who), "IncorrectSender(address,address)", [who, B.Order.owner(o)])
    Evm.check(Nat.is_eq(B.Order.id(o), id), "IncorrectOrder()", [])

def order_arg() -> IO(Nat):
  do IO<Nat>:
    +id : Nat <- Evm.arg(0n)
    Evm.when(Nat.is_eq(Evm.shr(id, 128n), 0n))
    return id

def cancel_order() -> IO(Unit):
  do IO<Unit>:
    Evm.nonpayable(1n)
    +id : Nat <- order_arg()
    +i : Nat = B.index(id)
    +o : B.Order <- B.load(i)
    owned(id, o)
    _ : Nat <- B.erase(B.Order.bid(o), i)
    cleanup(i, o)
    now : Nat <- B.now_ns()
    Evm.branch(B.Order.alive(o, now), B.cancelled(id), B.expired(id))

def reduce_order() -> IO(Unit):
  do IO<Unit>:
    Evm.nonpayable(2n)
    +id : Nat <- order_arg()
    +qty : Nat <- Evm.arg(1n)
    +i : Nat = B.index(id)
    +o : B.Order <- B.load(i)
    owned(id, o)
    now : Nat <- B.now_ns()
    Evm.check(B.Order.alive(o, now), "ExpiredOrderMustBeCancelled(uint128)", [id])
    +min : Nat <- Evm.get(B.MIN_QUANTITY())
    +lot : Nat <- Evm.get(B.LOT())
    Evm.check((qty >= min : Nat), "QuantityBelowMinimum(uint256,uint256)", [qty, min])
    Evm.check(Nat.is_eq((qty % lot : Nat), 0n), "InvalidQuantity(uint256,uint256)", [qty, lot])
    Evm.check((qty <= B.Order.left(o) : Nat), "InvalidQuantity(uint256,uint256)", [qty, B.Order.left(o)])
    +reduction : Nat = (B.Order.left(o) - qty : Nat)
    Evm.put(B.slot(i, 5n), (B.Order.full(o) - reduction : Nat))
    Evm.put(B.slot(i, 6n), qty)
    reduced : B.Order <- B.load(i)
    on_reduced(reduced, reduction)
    Evm.emit("OrderReduced(uint128,uint256)", [id], [qty])

# Admin, views
# ------------

def validate_book(+tick: Nat, +min: Nat, +lot: Nat) -> IO(Unit):
  do IO<Unit>:
    Evm.check(Nat.is_ne(min, 0n), "InvalidMinQuantity()", [])
    Evm.check(Nat.is_ne(tick, 0n), "InvalidTickSize()", [])
    Evm.check(Nat.is_ne(lot, 0n), "InvalidLotSize()", [])
    Evm.check(Nat.is_eq((min % lot : Nat), 0n), "InconsistentMinQuantityAndLotSize()", [])
    one : Nat <- Evm.get(B.ONE_BASE())
    Evm.check((lot * tick >= one : Nat), "ZeroQuoteFillsAllowed()", [])

def set_book(+tick: Nat, +min: Nat, +lot: Nat) -> IO(Unit):
  do IO<Unit>:
    Evm.put(B.TICK(), tick)
    Evm.put(B.MIN_QUANTITY(), min)
    Evm.put(B.LOT(), lot)
    validate_book(tick, min, lot)

def update_book_parameters() -> IO(Unit):
  do IO<Unit>:
    Evm.nonpayable(3n)
    +tick : Nat <- Evm.arg(0n)
    +min : Nat <- Evm.arg(1n)
    +lot : Nat <- Evm.arg(2n)
    Own.only_owner()
    set_book(tick, min, lot)
    Evm.emit("OrderBookParametersUpdated((uint256,uint256,uint256))", [], [tick, min, lot])

def set_manual_vault_mode() -> IO(Unit):
  do IO<Unit>:
    Evm.nonpayable(1n)
    +on : Bool <- Evm.arg_bool(0n)
    +who : Nat <- Evm.caller()
    Evm.put(manual_vault(who), Evm.word(on))
    Evm.emit("ManualVaultModeUpdated(address,bool)", [who], [Evm.word(on)])

def update_fee_recipient() -> IO(Unit):
  do IO<Unit>:
    Evm.nonpayable(1n)
    +to : Nat <- Evm.arg_address(0n)
    +current : Nat <- Evm.get(FEE_RECIPIENT())
    who : Nat <- Evm.caller()
    Evm.check(Nat.is_eq(who, current), "InvalidFeeRecipient()", [])
    Evm.check(Nat.is_ne(to, 0n), "InvalidFeeRecipient()", [])
    Evm.check(Nat.is_ne(current, to), "InvalidFeeRecipient()", [])
    Evm.emit("FeeRecipientUpdated(address,address)", [current, to], [])
    Evm.put(FEE_RECIPIENT(), to)

# the words in n slots from at
def words(n: Nat, +at: Nat) -> IO(List<Nat>):
  match n:
    case 0n:
      IO.pure(List<Nat>, [])
    case 1n+n:
      do IO<List<Nat>>:
        w : Nat <- Evm.get(at)
        rest : List<Nat> <- words(n, (at + 1n : Nat))
        return w <> rest

def view(+n: Nat, +at: Nat) -> IO(Unit):
  do IO<Unit>:
    Evm.nonpayable(0n)
    ws : List<Nat> <- words(n, at)
    Evm.ret(ws)

def get_pool_params() -> IO(Unit):
  do IO<Unit>:
    Evm.nonpayable(0n)
    base : Nat <- Evm.get(B.BASE())
    quote : Nat <- Evm.get(B.QUOTE())
    maker : Nat <- Evm.get(MAKER_FEE())
    taker : Nat <- Evm.get(TAKER_FEE())
    book : List<Nat> <- words(3n, B.TICK())
    Evm.ret(List.append(&1, Nat, [base, quote, maker, taker], book))

def get_manual_vault_mode() -> IO(Unit):
  do IO<Unit>:
    Evm.nonpayable(1n)
    who : Nat <- Evm.arg_address(0n)
    on : Nat <- Evm.get(manual_vault(who))
    Evm.ret([on])

def convert_to_quote_ceil() -> IO(Unit):
  do IO<Unit>:
    Evm.nonpayable(2n)
    q : Nat <- Evm.arg(0n)
    price : Nat <- Evm.arg(1n)
    v : Nat <- quote_ceil(q, price)
    Evm.ret([v])

# Initialize
# ----------

def decimals(answer: Result<&1, &1, List<Nat>, List<Nat>>) -> IO(Nat):
  match answer:
    case Fail{ws}:
      do IO<Nat>:
        n : Nat <- Evm.returndatasize()
        Evm.revert_bytes(ws, n)
        Evm.stuck(Nat)
    case Done{ws}:
      do IO<Nat>:
        n : Nat <- Evm.returndatasize()
        Evm.when((n >= 32n : Nat))
        +d : Nat = B.head(ws)
        Evm.when((d < 256n : Nat))
        return Nat.pow(10n, d)

# a unit of the token: 10^decimals()
def unit_of(+t: Nat) -> IO(Nat):
  Bool.pick(IO(Nat), Nat.is_eq(t, NATIVE()), Evm.pure(ONE()), do IO<Nat>:
    code : Nat <- Evm.extcodesize(t)
    Evm.when((code > 0n : Nat))
    answer : Result<&1, &1, List<Nat>, List<Nat>> <- Evm.staticcall(t, Evm.sel("decimals()"), [])
    decimals(answer))

def initialize() -> IO(Unit):
  do IO<Unit>:
    Evm.nonpayable(12n)
    done : Nat <- Evm.get(INITIALIZED())
    Evm.check(Nat.is_eq(done, 0n), "InvalidInitialization()", [])
    Evm.put(INITIALIZED(), 1n)
    +admin : Nat <- Evm.arg_address(0n)
    +base : Nat <- Evm.arg_address(1n)
    +quote : Nat <- Evm.arg_address(2n)
    +taker : Nat <- Evm.arg(3n)
    +maker : Nat <- Evm.arg(4n)
    +recipient : Nat <- Evm.arg_address(5n)
    +max_builder : Nat <- Evm.arg(6n)
    +tick : Nat <- Evm.arg(7n)
    +min : Nat <- Evm.arg(8n)
    +lot : Nat <- Evm.arg(9n)
    +interval : Nat <- Evm.arg(10n)
    +alpha : Nat <- Evm.arg(11n)
    Evm.put(B.BASE(), base)
    Evm.put(B.QUOTE(), quote)
    one_base : Nat <- unit_of(base)
    Evm.put(B.ONE_BASE(), one_base)
    one_quote : Nat <- unit_of(quote)
    Evm.put(ONE_QUOTE(), one_quote)
    Evm.check(Nat.is_ne(admin, 0n), "OwnableInvalidOwner(address)", [0n])
    Own.transfer(admin)
    B.init_book()
    set_book(tick, min, lot)
    +all : Nat = 10000000n
    Evm.check((taker <= all : Nat), "FeeTooHigh()", [])
    Evm.check((maker <= all : Nat), "FeeTooHigh()", [])
    Evm.check(Nat.is_ne(recipient, 0n), "InvalidFeeRecipient()", [])
    Evm.check((maker + max_builder <= all : Nat), "BuilderFeeExceedsCap()", [])
    Evm.check((taker + max_builder <= all : Nat), "BuilderFeeExceedsCap()", [])
    Evm.put(TAKER_FEE(), taker)
    Evm.put(MAKER_FEE(), maker)
    Evm.put(FEE_RECIPIENT(), recipient)
    Evm.put(MAX_BUILDER_FEE(), max_builder)
    Evm.check((interval > 0n : Nat) && (interval <= 86400n : Nat) && (alpha > 0n : Nat) && (alpha <= ONE() : Nat),
      "InvalidMidpointEmaParameters()", [])
    Evm.put(EMA_INTERVAL(), interval)
    Evm.put(EMA_ALPHA(), alpha)
    Evm.emit("Initialized(uint64)", [], [1n])

def dispatch(+s: Nat) -> IO(Unit):
  Evm.on(s, "placeOrder(bool,uint64,uint256,uint256,uint64,uint8,uint8,address,uint96)", place_order(),
  Evm.on(s, "cancelOrder(uint128)", cancel_order(),
  Evm.on(s, "reduceOrder(uint128,uint256)", reduce_order(),
  Evm.on(s, "getOrder(uint128)", B.get_order(),
  Evm.on(s, "getBookLevels(bool,uint64)", B.get_book_levels(),
  Evm.on(s, "getOwnOpenOrders()", B.get_own_open_orders(),
  Evm.on(s, "getWithdrawableBalance(address,address)", B.get_withdrawable_balance(),
  Evm.on(s, "deposit(address,uint256)", deposit(),
  Evm.on(s, "withdraw(address,uint256)", withdraw(),
  Evm.on(s, "getPoolParams()", get_pool_params(),
  Evm.on(s, "getOrderBookParameters()", B.get_book_parameters(),
  Evm.on(s, "getMidpointEmaState()", view(2n, EMA()),
  Evm.on(s, "getMidpointEmaParameters()", view(2n, EMA_INTERVAL()),
  Evm.on(s, "getMaxBuilderFeeBpsTimes1k()", view(1n, MAX_BUILDER_FEE()),
  Evm.on(s, "getManualVaultMode(address)", get_manual_vault_mode(),
  Evm.on(s, "setManualVaultMode(bool)", set_manual_vault_mode(),
  Evm.on(s, "updateFeeRecipient(address)", update_fee_recipient(),
  Evm.on(s, "updateOrderBookParameters((uint256,uint256,uint256))", update_book_parameters(),
  Evm.on(s, "convertToQuoteAtPriceCeil(uint256,uint256)", convert_to_quote_ceil(),
  Evm.on(s, "initialize(address,address,address,(uint256,uint256,address,uint256),(uint256,uint256,uint256),(uint256,uint256))", initialize(),
  Own.dispatch(s)))))))))))))))))))))

def run() -> IO(Unit):
  Evm.serve(dispatch)

#|SOME PROOFS FAIL
#|Error: 146 defs rely on unsafe or foreign code:
#|defs that depend on foreign effects: ../../bend2/evm.calldatasize, ../../bend2/evm.calldataload, ../../bend2/evm.caller, ../../bend2/evm.origin, ../../bend2/evm.callvalue, ../../bend2/evm.address, ../../bend2/evm.timestamp, ../../bend2/evm.number, ../../bend2/evm.chainid, ../../bend2/evm.selfbalance, ../../bend2/evm.balance, ../../bend2/evm.extcodesize, ../../bend2/evm.sload, ../../bend2/evm.sstore, ../../bend2/evm.tload, ../../bend2/evm.tstore, ../../bend2/evm.log, ../../bend2/evm.ret, ../../bend2/evm.revert, ../../bend2/evm.abort, ../../bend2/evm.stuck, ../../bend2/evm.revert_bytes, ../../bend2/evm.gas, ../../bend2/evm.returndatasize, ../../bend2/evm.call, ../../bend2/evm.staticcall, ../../bend2/evm.send, ../../bend2/evm.when, ../../bend2/evm.require, ../../bend2/evm.selector, ../../bend2/evm.arg, ../../bend2/evm.arg_address, ../../bend2/evm.arg_bool, ../../bend2/evm.nonpayable, ../../bend2/evm.get, ../../bend2/evm.put, ../../bend2/evm.check, ../../bend2/evm.fail, ../../bend2/evm.emit, ../../bend2/evm.serve, ownable2step.only_owner, ownable2step.transfer, ownable2step.init, ownable2step.view, ownable2step.transfer_ownership, ownable2step.accept_ownership, ownable2step.renounce_ownership, ownable2step.dispatch, orderbook.load, orderbook.store, orderbook.clear, orderbook.now_ns, orderbook.fresh_index, orderbook.reuse_index, orderbook.alloc_index, orderbook.free_index, orderbook.next_id, orderbook.init_book, orderbook.user_next, orderbook.user_add, orderbook.user_remove, orderbook.best, orderbook.next, orderbook.splice, orderbook.find_level, orderbook.insert, orderbook.priority_before, orderbook.erase, orderbook.balance, orderbook.credit, orderbook.debit, orderbook.transfer, orderbook.use, orderbook.release, orderbook.safe_result, orderbook.safe_transfer_from, orderbook.safe_transfer, orderbook.placed, orderbook.rested, orderbook.cancelled, orderbook.expired, orderbook.self_matched, orderbook.filled, orderbook.get_order, orderbook.levels, orderbook.get_book_levels, orderbook.open_orders, orderbook.get_own_open_orders, orderbook.get_book_parameters, orderbook.get_withdrawable_balance, less, quote_floor, quote_ceil, token, best_live, settle_ema, mark_price, ema_step, midpoint, ema_due, check_mid, sent, try_send, kept, payout, on_removed, cleanup, fee, on_filled, on_reduced, require_pool_token, deposit_for, deposit, withdraw, pull_need, no_value, auto_pull, no_builder, on_placed, self_match, fill, step, walk, sweep, place_checked, place, place_order, owned, order_arg, cancel_order, reduce_order, validate_book, set_book, update_book_parameters, set_manual_vault_mode, update_fee_recipient, words, view, get_pool_params, get_manual_vault_mode, convert_to_quote_ceil, decimals, unit_of, initialize, dispatch, run
#|exit 1
