# somnia-dex-protocol's BinaryPool as an EVM contract: one book trading
# YES vs NO outcome tokens (on the shared ERC-6909 singleton, under ids
# derived from this pool's address) against an ERC-20 collateral, with the
# Solidity pool's four-case fill matrix (a direct YES or NO trade, a pair
# minted from two buyers, a pair burned from two sellers), its locks and
# refunds, mintSet and burnSet, the closing-price capture, finalize to the
# settlement, the vault, the order book's core (as in spot_pool.bend) and
# the getters, with the same ABI, events and errors. Not ported (they
# revert as unknown selectors, or with no data for a builder): recycle,
# batches, amends, the ...For entries, sweeps, builders and the
# reentrancy guard.
#
# code budget: 190000 bytes (past EIP-170; Somnia allows it)
import Base
import ../../bend2/evm.bend as Evm
import ownable2step.bend as Own
import orderbook.bend as B

# Storage
# -------

def COLLATERAL() -> Nat:
  73n

def ONE() -> Nat:
  75n

def MARKET() -> Nat:
  90n

def OUTCOME_TOKEN() -> Nat:
  91n

def BACKING() -> Nat:
  92n

def SETTLEMENT() -> Nat:
  93n

def NONCE() -> Nat:
  94n

def FINALIZED() -> Nat:
  95n

def EXPIRY() -> Nat:
  96n

def CLOSING_MID() -> Nat:
  97n

def CLOSE_STATE() -> Nat:
  98n

# the parameters, in BinaryPoolParameters' order
def MAKER_FEE() -> Nat:
  100n

def TAKER_FEE() -> Nat:
  101n

def MAX_BUILDER_FEE() -> Nat:
  102n

def SETTLEMENT_FEE() -> Nat:
  103n

def FEE_RECIPIENT() -> Nat:
  104n

def INITIALIZED() -> Nat:
  86n

# an order's settlement (BinaryPool's OrderInfo, in getOrderInfo's order
# from its id): its locked collateral and outcome tokens, its outcome (YES 0,
# NO 1), whether it buys, its builder and builder fee
def info(+i: Nat, +f: Nat) -> Nat:
  Evm.field(Evm.at(i, 11n), f)

def locked_collateral(+i: Nat) -> Nat:
  info(i, 0n)

def locked_outcome(+i: Nat) -> Nat:
  info(i, 1n)

def outcome_of(+i: Nat) -> Nat:
  info(i, 2n)

def buys(+i: Nat) -> Nat:
  info(i, 3n)

def info_id(+i: Nat) -> Nat:
  info(i, 4n)

def less(+at: Nat, +amount: Nat) -> IO(Unit):
  do IO<Unit>:
    have : Nat <- Evm.get(at)
    Evm.put(at, (have - amount : Nat))

def more(+at: Nat, +amount: Nat) -> IO(Unit):
  do IO<Unit>:
    have : Nat <- Evm.get(at)
    Evm.put(at, (have + amount : Nat))

# Calls
# -----

# a Solidity high-level call's answer: a revert bubbles up, and the answer
# must hold n words
def answer(+n: Nat, got: Result<&1, &1, List<Nat>, List<Nat>>) -> IO(List<Nat>):
  match got:
    case Fail{ws}:
      do IO<List<Nat>>:
        size : Nat <- Evm.returndatasize()
        Evm.revert_bytes(ws, size)
        Evm.stuck(List<Nat>)
    case Done{ws}:
      do IO<List<Nat>>:
        size : Nat <- Evm.returndatasize()
        Evm.when((size >= 32n * n : Nat))
        IO.pure(List<Nat>, ws)

# a high-level call (a contract with no code reverts with no data)
def call(+to: Nat, +sel: Nat, args: List<Nat>, +n: Nat) -> IO(List<Nat>):
  do IO<List<Nat>>:
    code : Nat <- Evm.extcodesize(to)
    Evm.when((code > 0n : Nat))
    got : Result<&1, &1, List<Nat>, List<Nat>> <- Evm.call(to, 0n, sel, args)
    answer(n, got)

def ask(+to: Nat, +sel: Nat, args: List<Nat>, +n: Nat) -> IO(List<Nat>):
  do IO<List<Nat>>:
    code : Nat <- Evm.extcodesize(to)
    Evm.when((code > 0n : Nat))
    got : Result<&1, &1, List<Nat>, List<Nat>> <- Evm.staticcall(to, sel, args)
    answer(n, got)

# an answer that is a bool word
def boolean(ws: List<Nat>) -> IO(Bool):
  do IO<Bool>:
    +w : Nat = B.head(ws)
    Evm.when((w < 2n : Nat))
    return Nat.is_eq(w, 1n)

# the market's answer to a view with no args (tradingActive, isResolved...)
def market(+sel: Nat) -> IO(Bool):
  do IO<Bool>:
    m : Nat <- Evm.get(MARKET())
    ws : List<Nat> <- ask(m, sel, [], 1n)
    boolean(ws)

def trading_active() -> IO(Unit):
  do IO<Unit>:
    on : Bool <- market(Evm.sel("tradingActive()"))
    Evm.check(on, "TradingNotActive()", [])

# an outcome's id: this pool, the market's nonce, YES 0 or NO 1
def outcome_id_of(+outcome: Nat) -> IO(Nat):
  do IO<Nat>:
    pool : Nat <- Evm.address()
    nonce : Nat <- Evm.get(NONCE())
    return Evm.or(Evm.or(Evm.shl(pool, 72n), Evm.shl(nonce, 8n)), outcome)

def outcome_token(+sel: Nat, args: List<Nat>) -> IO(Unit):
  do IO<Unit>:
    t : Nat <- Evm.get(OUTCOME_TOKEN())
    _ : List<Nat> <- call(t, sel, args, 0n)
    Evm.done()

def outcome_move(+sel: Nat, args: List<Nat>) -> IO(Unit):
  do IO<Unit>:
    t : Nat <- Evm.get(OUTCOME_TOKEN())
    ws : List<Nat> <- call(t, sel, args, 1n)
    ok : Bool <- boolean(ws)
    Evm.check(ok, "OutcomeTransferFailed()", [])

def give_outcome(+to: Nat, +outcome: Nat, +q: Nat) -> IO(Unit):
  do IO<Unit>:
    id : Nat <- outcome_id_of(outcome)
    outcome_move(Evm.sel("transfer(address,uint256,uint256)"), [to, id, q])

def take_outcome(+from: Nat, +outcome: Nat, +q: Nat) -> IO(Unit):
  do IO<Unit>:
    pool : Nat <- Evm.address()
    id : Nat <- outcome_id_of(outcome)
    outcome_move(Evm.sel("transferFrom(address,address,uint256,uint256)"), [from, pool, id, q])

def mint(+to: Nat, +outcome: Nat, +q: Nat) -> IO(Unit):
  do IO<Unit>:
    id : Nat <- outcome_id_of(outcome)
    outcome_token(Evm.sel("mint(address,uint256,uint256)"), [to, id, q])

def burn(+from: Nat, +outcome: Nat, +q: Nat) -> IO(Unit):
  do IO<Unit>:
    id : Nat <- outcome_id_of(outcome)
    outcome_token(Evm.sel("burn(address,uint256,uint256)"), [from, id, q])

# Payouts
# -------

# _trySendExternal's verdict on transfer(to, amount)
def sent(+t: Nat, got: Result<&1, &1, List<Nat>, List<Nat>>) -> IO(Bool):
  match got:
    case Fail{_}:
      IO.pure(Bool, False{})
    case Done{ws}:
      do IO<Bool>:
        +n : Nat <- Evm.returndatasize()
        code : Nat <- Evm.extcodesize(t)
        +w : Nat = B.head(ws)
        Evm.when(Nat.is_ne(n, 32n) || (w < 2n : Nat))
        return Bool.pick(Bool, Nat.is_eq(n, 0n), (code > 0n : Nat), Nat.is_eq(n, 32n) && Nat.is_eq(w, 1n))

def kept(ok: Bool, +owner: Nat, +t: Nat, +amount: Nat) -> IO(Unit):
  match ok:
    case True{}:
      Evm.done()
    case False{}:
      do IO<Unit>:
        B.credit(owner, t, amount)
        Evm.emit("PayoutFallbackToVault(address,address,uint256)", [owner, t], [amount])

# _deliverCollateral: to the wallet, else into the vault
def deliver(+owner: Nat, +amount: Nat) -> IO(Unit):
  Evm.branch(Nat.is_eq(amount, 0n), Evm.done(), do IO<Unit>:
    +t : Nat <- Evm.get(COLLATERAL())
    +gas : Nat <- Evm.gas()
    Evm.check((gas >= 1500000n : Nat), "InsufficientGasForPayout(uint256)", [gas])
    got : Result<&1, &1, List<Nat>, List<Nat>> <- Evm.call(t, 0n, Evm.sel("transfer(address,uint256)"), [owner, amount])
    ok : Bool <- sent(t, got)
    kept(ok, owner, t, amount))

# Kinds
# -----

# an order's kind: BUY_YES 0, SELL_YES 1, BUY_NO 2, SELL_NO 3
def kind_of(+i: Nat) -> IO(Nat):
  do IO<Nat>:
    outcome : Nat <- Evm.get(outcome_of(i))
    buy : Nat <- Evm.get(buys(i))
    return (outcome * 2n + (1n - buy) : Nat)

def buying(+kind: Nat) -> Bool:
  Nat.is_eq(kind, 0n) || Nat.is_eq(kind, 2n)

# what a buyer of the kind pays a unit, at a (YES-side) price
def unit_price(+kind: Nat, +price: Nat, +one: Nat) -> Nat:
  Bool.pick(Nat, Nat.is_eq(kind, 2n), (one - price : Nat), price)

def of(+q: Nat, +price: Nat, +one: Nat) -> Nat:
  (q * price / one : Nat)

# Settlement
# ----------

def protocol_fee(+id: Nat, +fee: Nat, +taker: Bool) -> IO(Unit):
  do IO<Unit>:
    recipient : Nat <- Evm.get(FEE_RECIPIENT())
    c : Nat <- Evm.get(COLLATERAL())
    Evm.emit("ProtocolFeeCharged(uint128,address,address,uint256,bool)", [id, recipient, c], [fee, Evm.word(taker)])

# _applyFees: the fee on proceeds at the taker's or the maker's rate
def fee_on(+proceeds: Nat, +taker: Bool) -> IO(Nat):
  do IO<Nat>:
    rate : Nat <- Evm.get(Bool.pick(Nat, taker, TAKER_FEE(), MAKER_FEE()))
    return B.bps_floor(proceeds, rate)

# a buyer paid paid for q at ppu a unit: the rest of its share comes back
def buyer_leg(+o: B.Order, +q: Nat, +ppu: Nat, +paid: Nat) -> IO(Unit):
  do IO<Unit>:
    one : Nat <- Evm.get(ONE())
    deliver(B.Order.owner(o), (of(q, ppu, one) - paid : Nat))

# a seller's proceeds, less the taker fee
def seller_leg(+o: B.Order, +proceeds: Nat) -> IO(Unit):
  do IO<Unit>:
    +fee : Nat <- fee_on(proceeds, True{})
    deliver(B.Order.owner(o), (proceeds - fee : Nat))
    recipient : Nat <- Evm.get(FEE_RECIPIENT())
    deliver(recipient, fee)
    protocol_fee(B.Order.id(o), fee, True{})

# a seller's proceeds from a burned pair, less the maker fee: the fee
def seller_leg_maker(+o: B.Order, +proceeds: Nat) -> IO(Nat):
  do IO<Nat>:
    +fee : Nat <- fee_on(proceeds, False{})
    deliver(B.Order.owner(o), (proceeds - fee : Nat))
    protocol_fee(B.Order.id(o), fee, False{})
    return fee

# a direct trade of q of the outcome at fill: the buyer pays the seller
def direct(+buyer: B.Order, +seller: B.Order, +q: Nat, +fill: Nat, +outcome: Nat) -> IO(Unit):
  do IO<Unit>:
    +one : Nat <- Evm.get(ONE())
    +kind : Nat = (outcome * 2n : Nat)
    +paid : Nat = of(q, unit_price(kind, fill, one), one)
    buyer_leg(buyer, q, unit_price(kind, B.Order.price(buyer), one), paid)
    seller_leg(seller, paid)
    give_outcome(B.Order.owner(buyer), outcome, q)

def mint_leg(+o: B.Order, +q: Nat, +ppu: Nat, +charge: Nat) -> IO(Unit):
  do IO<Unit>:
    one : Nat <- Evm.get(ONE())
    +release : Nat = Nat.max(of(q, ppu, one), charge)
    less(locked_collateral(B.Order.index(o)), release)
    deliver(B.Order.owner(o), (release - charge : Nat))

# a YES buyer and a NO buyer mint a pair: the maker pays its own price, by
# its rounded-up running total, and the taker the rest of a unit
def mint_pair(+yes: B.Order, +no: B.Order, +q: Nat, +fill: Nat, +yes_takes: Bool) -> IO(Unit):
  do IO<Unit>:
    +one : Nat <- Evm.get(ONE())
    +maker : B.Order = Bool.pick(B.Order, yes_takes, no, yes)
    +price : Nat = Bool.pick(Nat, yes_takes, (one - fill : Nat), fill)
    +filled : Nat = (B.Order.full(maker) - B.Order.left(maker) : Nat)
    +charge : Nat = (B.div_ceil((filled * price : Nat), one) - B.div_ceil(((filled - q) * price : Nat), one) : Nat)
    mint_leg(yes, q, B.Order.price(yes), Bool.pick(Nat, yes_takes, (q - charge : Nat), charge))
    mint_leg(no, q, (one - B.Order.price(no) : Nat), Bool.pick(Nat, yes_takes, charge, (q - charge : Nat)))
    more(BACKING(), q)
    mint(B.Order.owner(yes), 0n, q)
    mint(B.Order.owner(no), 1n, q)
    pool : Nat <- Evm.address()
    Evm.emit("SetMinted(address,address,address,uint256)", [pool, B.Order.owner(yes), B.Order.owner(no)], [q])

# a YES seller and a NO seller burn a pair: each gets its side of a unit
def burn_pair(+yes: B.Order, +no: B.Order, +q: Nat, +fill: Nat) -> IO(Unit):
  do IO<Unit>:
    +one : Nat <- Evm.get(ONE())
    +pool : Nat <- Evm.address()
    burn(pool, 0n, q)
    burn(pool, 1n, q)
    less(BACKING(), q)
    +yes_fee : Nat <- seller_leg_maker(yes, of(q, fill, one))
    +no_fee : Nat <- seller_leg_maker(no, of(q, (one - fill : Nat), one))
    recipient : Nat <- Evm.get(FEE_RECIPIENT())
    deliver(recipient, (yes_fee + no_fee : Nat))
    Evm.emit("SetBurned(address,uint256)", [pool], [q])

# _decrementOne: what a fill of q took from the order's lock
def consume(+o: B.Order, +q: Nat) -> IO(Unit):
  do IO<Unit>:
    +i : Nat = B.Order.index(o)
    +kind : Nat <- kind_of(i)
    +one : Nat <- Evm.get(ONE())
    Evm.branch(buying(kind),
      less(locked_collateral(i), of(q, unit_price(kind, B.Order.price(o), one), one)),
      less(locked_outcome(i), q))

def pair(+a: Nat, +b: Nat, +x: Nat, +y: Nat) -> Bool:
  (Nat.is_eq(a, x) && Nat.is_eq(b, y)) || (Nat.is_eq(a, y) && Nat.is_eq(b, x))

# the four fill cases: the first of each pair from the taker's kind
def settle(+t: B.Order, +m: B.Order, +tk: Nat, +mk: Nat, +q: Nat, +fill: Nat) -> IO(Unit):
  Evm.branch(pair(tk, mk, 0n, 1n), direct(Bool.pick(B.Order, Nat.is_eq(tk, 0n), t, m), Bool.pick(B.Order, Nat.is_eq(tk, 0n), m, t), q, fill, 0n),
  Evm.branch(pair(tk, mk, 0n, 2n), mint_pair(Bool.pick(B.Order, Nat.is_eq(tk, 0n), t, m), Bool.pick(B.Order, Nat.is_eq(tk, 0n), m, t), q, fill, Nat.is_eq(tk, 0n)),
  Evm.branch(pair(tk, mk, 1n, 3n), burn_pair(Bool.pick(B.Order, Nat.is_eq(tk, 1n), t, m), Bool.pick(B.Order, Nat.is_eq(tk, 1n), m, t), q, fill),
  Evm.branch(pair(tk, mk, 2n, 3n), direct(Bool.pick(B.Order, Nat.is_eq(tk, 2n), t, m), Bool.pick(B.Order, Nat.is_eq(tk, 2n), m, t), q, fill, 1n),
  Evm.fail("UnexpectedFillPair(uint8,uint8)", [tk, mk])))))

# _onOrderFilled
def on_filled(+taker: B.Order, +maker: B.Order, +q: Nat) -> IO(Unit):
  do IO<Unit>:
    +tk : Nat <- kind_of(B.Order.index(taker))
    +mk : Nat <- kind_of(B.Order.index(maker))
    settle(taker, maker, tk, mk, q, B.Order.price(maker))
    Evm.branch(pair(tk, mk, 0n, 2n), Evm.done(), do IO<Unit>:
      consume(taker, q)
      consume(maker, q))

# _refundPartial: a reduction's share of the lock back
def refund_partial(+o: B.Order, +q: Nat) -> IO(Unit):
  do IO<Unit>:
    +i : Nat = B.Order.index(o)
    +kind : Nat <- kind_of(i)
    +one : Nat <- Evm.get(ONE())
    Evm.branch(buying(kind), do IO<Unit>:
      +amount : Nat = of(q, unit_price(kind, B.Order.price(o), one), one)
      less(locked_collateral(i), amount)
      deliver(B.Order.owner(o), amount), do IO<Unit>:
      less(locked_outcome(i), q)
      give_outcome(B.Order.owner(o), (kind / 2n : Nat), q))

# _refundAll: the whole lock back
def refund_all(+o: B.Order) -> IO(Unit):
  do IO<Unit>:
    +i : Nat = B.Order.index(o)
    buy : Nat <- Evm.get(buys(i))
    Evm.branch(Nat.is_eq(buy, 1n), do IO<Unit>:
      amount : Nat <- Evm.get(locked_collateral(i))
      Evm.put(locked_collateral(i), 0n)
      deliver(B.Order.owner(o), amount), do IO<Unit>:
      +amount : Nat <- Evm.get(locked_outcome(i))
      Evm.put(locked_outcome(i), 0n)
      outcome : Nat <- Evm.get(outcome_of(i))
      Evm.branch((amount > 0n : Nat), give_outcome(B.Order.owner(o), outcome, amount), Evm.done()))

# _enforceCloseLock: an order expiring with the market, removed after the
# expiry, needs the close captured first (unless the market has settled)
def close_lock(+o: B.Order) -> IO(Unit):
  do IO<Unit>:
    now : Nat <- B.now_ns()
    state : Nat <- Evm.get(CLOSE_STATE())
    expiry : Nat <- Evm.get(EXPIRY())
    +free : Bool = (now < B.Order.expiry(o) : Nat) || Nat.is_ne(state, 0n) || Nat.is_ne(B.Order.expiry(o), expiry)
    Evm.branch(free, Evm.done(), do IO<Unit>:
      resolved : Bool <- market(Evm.sel("isResolved()"))
      voided : Bool <- market(Evm.sel("isVoided()"))
      Evm.branch(resolved || voided, Evm.put(CLOSE_STATE(), 3n), Evm.fail("CloseNotCaptured()", [])))

def on_removed(+o: B.Order) -> IO(Unit):
  do IO<Unit>:
    close_lock(o)
    refund_all(o)

# _cleanupRemovedOrder
def cleanup(+i: Nat, +o: B.Order) -> IO(Unit):
  do IO<Unit>:
    on_removed(o)
    B.user_remove(B.Order.owner(o), i)
    B.clear(i)
    B.free_index(i)

# Placement
# ---------

# _pullAndLock: from the vault first (moved out to the pool's own balance),
# the rest from the wallet
def pull_and_lock(+owner: Nat, +amount: Nat) -> IO(Unit):
  do IO<Unit>:
    +t : Nat <- Evm.get(COLLATERAL())
    +have : Nat <- B.balance(owner, t)
    +pool : Nat <- Evm.address()
    +from_vault : Nat = Nat.min(have, amount)
    Evm.branch((from_vault > 0n : Nat), do IO<Unit>:
      B.use(owner, t, from_vault)
      B.debit(pool, t, from_vault)
      B.safe_transfer(t, pool, from_vault), Evm.done())
    Evm.branch((amount > have : Nat), B.safe_transfer_from(t, owner, pool, (amount - have : Nat)), Evm.done())

# _onOrderPlaced: the kind's lock, collateral or outcome tokens (kind 4 is a
# generic placeOrder, which a binary pool refuses)
def on_placed(+o: B.Order, +kind: Nat, +builder: Nat, +builder_fee: Nat) -> IO(Unit):
  do IO<Unit>:
    trading_active()
    Evm.check((kind < 4n : Nat), "UseBinaryPlacement()", [])
    expiry : Nat <- Evm.get(EXPIRY())
    Evm.check((B.Order.expiry(o) > 0n : Nat) && (B.Order.expiry(o) <= expiry : Nat), "OrderExpiryBeyondMarket()", [])
    Evm.branch(Nat.is_eq(builder, 0n), Evm.check(Nat.is_eq(builder_fee, 0n), "BuilderFeeExceedsCap()", []), Evm.abort())
    +one : Nat <- Evm.get(ONE())
    Evm.check((B.Order.price(o) > 0n : Nat) && (B.Order.price(o) < one : Nat), "PriceOutOfBounds()", [])
    +buy : Bool = buying(kind)
    +outcome : Nat = (kind / 2n : Nat)
    +collateral : Nat = Bool.pick(Nat, buy, B.div_ceil((B.Order.full(o) * unit_price(kind, B.Order.price(o), one) : Nat), one), 0n)
    +tokens : Nat = Bool.pick(Nat, buy, 0n, B.Order.full(o))
    Evm.branch((collateral > 0n : Nat), pull_and_lock(B.Order.owner(o), collateral), take_outcome(B.Order.owner(o), outcome, tokens))
    +i : Nat = B.Order.index(o)
    Evm.put(info_id(i), B.Order.id(o))
    Evm.put(locked_collateral(i), collateral)
    Evm.put(locked_outcome(i), tokens)
    Evm.put(outcome_of(i), outcome)
    Evm.put(buys(i), Evm.word(buy))
    Evm.put(info(i, 5n), 0n)
    Evm.put(info(i, 6n), 0n)
    Evm.emit("BinaryOrderPlaced(uint128,uint8)", [B.Order.id(o)], [kind])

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

def is_type(+order_type: Nat, +n: Nat) -> Bool:
  Nat.is_eq(order_type, n)

# after the dry run left r: the order type's verdict, then the real run
def place_checked(+taker: B.Order, +kind: Nat, +order_type: Nat, +cancel_maker: Bool, +now: Nat, +builder: Nat, +builder_fee: Nat, +r: Nat) -> IO(Unit):
  do IO<Unit>:
    +qty : Nat = B.Order.full(taker)
    Evm.check(Bool.not(is_type(order_type, 3n) && Nat.is_ne(r, qty)), "PostOnlyWouldCross()", [])
    Evm.check(Bool.not(is_type(order_type, 1n) && Nat.is_ne(r, 0n)), "FillOrKillNotFillable()", [])
    Evm.check(Bool.not(is_type(order_type, 2n) && Nat.is_eq(r, qty)), "ImmediateOrCancelNoFill()", [])
    +i : Nat = B.Order.index(taker)
    +other : Bool = Bool.not(B.Order.bid(taker))
    B.user_add(B.Order.owner(taker), i)
    on_placed(taker, kind, builder, builder_fee)
    first : Nat <- B.best(other)
    w : Walk <- walk(Evm.FUEL(), taker, other, first, qty, cancel_maker, False{}, now)
    +o : B.Order = B.Order.with_left(taker, Walk.left(w))
    B.placed(o)
    Evm.branch(Nat.is_eq(B.Order.left(o), 0n) || is_type(order_type, 2n), cleanup(i, o), do IO<Unit>:
      B.store(i, o)
      B.insert(B.Order.bid(o), B.priority(B.Order.bid(o), B.Order.price(o)), i)
      B.rested(B.Order.id(o)))
    Evm.ret([1n, B.Order.id(o)])

def place(+kind: Nat, +bid: Bool, +user: Nat, +price: Nat, +qty: Nat, +expiry: Nat, +order_type: Nat, +cancel_maker: Bool, +builder: Nat, +builder_fee: Nat) -> IO(Unit):
  do IO<Unit>:
    v : Nat <- Evm.callvalue()
    Evm.check(Nat.is_eq(v, 0n), "UnexpectedNativeDeposit()", [])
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
    Evm.branch(Walk.ok(w), place_checked(taker, kind, order_type, cancel_maker, now, builder, builder_fee, Walk.left(w)),
      Evm.fail("SelfMatchCancelTaker()", []))

def place_binary_order() -> IO(Unit):
  do IO<Unit>:
    size : Nat <- Evm.calldatasize()
    Evm.when((size >= 292n : Nat))
    +kind : Nat <- Evm.arg(0n)
    Evm.when((kind < 4n : Nat))
    +price : Nat <- Evm.arg(1n)
    +qty : Nat <- Evm.arg(2n)
    +expiry : Nat <- Evm.arg(3n)
    Evm.when(Nat.is_eq(Evm.shr(expiry, 64n), 0n))
    +order_type : Nat <- Evm.arg(4n)
    Evm.when((order_type < 4n : Nat))
    +self_match : Nat <- Evm.arg(5n)
    Evm.when((self_match < 2n : Nat))
    +builder : Nat <- Evm.arg_address(6n)
    +builder_fee : Nat <- Evm.arg(7n)
    Evm.when(Nat.is_eq(Evm.shr(builder_fee, 96n), 0n))
    +user : Nat <- Evm.arg(8n)
    Evm.when(Nat.is_eq(Evm.shr(user, 64n), 0n))
    place(kind, Nat.is_eq(kind, 0n) || Nat.is_eq(kind, 3n), user, price, qty, expiry, order_type, Nat.is_eq(self_match, 1n), builder, builder_fee)

# the generic placeOrder, which a binary pool refuses at the lock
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
    +order_type : Nat <- Evm.arg(5n)
    Evm.when((order_type < 4n : Nat))
    +self_match : Nat <- Evm.arg(6n)
    Evm.when((self_match < 2n : Nat))
    +builder : Nat <- Evm.arg_address(7n)
    +builder_fee : Nat <- Evm.arg(8n)
    Evm.when(Nat.is_eq(Evm.shr(builder_fee, 96n), 0n))
    place(4n, bid, user, price, qty, expiry, order_type, Nat.is_eq(self_match, 1n), builder, builder_fee)

# Cancel, reduce
# --------------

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
    refund_partial(reduced, reduction)
    Evm.emit("OrderReduced(uint128,uint256)", [id], [qty])

# Sets, vault
# -----------

def mint_set() -> IO(Unit):
  do IO<Unit>:
    Evm.nonpayable(3n)
    +yes : Nat <- Evm.arg_address(0n)
    +no : Nat <- Evm.arg_address(1n)
    +amount : Nat <- Evm.arg(2n)
    Evm.check((amount > 0n : Nat), "ZeroAmount()", [])
    trading_active()
    +who : Nat <- Evm.caller()
    pool : Nat <- Evm.address()
    t : Nat <- Evm.get(COLLATERAL())
    B.safe_transfer_from(t, who, pool, amount)
    more(BACKING(), amount)
    mint(yes, 0n, amount)
    mint(no, 1n, amount)
    Evm.emit("SetMinted(address,address,address,uint256)", [who, yes, no], [amount])

def burn_set() -> IO(Unit):
  do IO<Unit>:
    Evm.nonpayable(1n)
    +amount : Nat <- Evm.arg(0n)
    Evm.check((amount > 0n : Nat), "ZeroAmount()", [])
    trading_active()
    backing : Nat <- Evm.get(BACKING())
    Evm.check((amount <= backing : Nat), "InsufficientBacking()", [])
    +who : Nat <- Evm.caller()
    burn(who, 0n, amount)
    burn(who, 1n, amount)
    less(BACKING(), amount)
    deliver(who, amount)
    Evm.emit("SetBurned(address,uint256)", [who], [amount])

def NATIVE() -> Nat:
  Evm.hex("28f34DeFd2b4CB48d9eE6d89f2Be4Bc601694c00")

def require_collateral(+t: Nat) -> IO(Unit):
  do IO<Unit>:
    c : Nat <- Evm.get(COLLATERAL())
    Evm.check(Nat.is_eq(t, c), "InvalidDepositOrWithdrawal()", [])

def deposit() -> IO(Unit):
  do IO<Unit>:
    Evm.nonpayable(2n)
    +t : Nat <- Evm.arg_address(0n)
    +amount : Nat <- Evm.arg(1n)
    Evm.check(Nat.is_ne(t, NATIVE()), "UseDepositNative()", [])
    +who : Nat <- Evm.caller()
    Evm.check((amount > 0n : Nat), "InvalidAmount()", [])
    require_collateral(t)
    pool : Nat <- Evm.address()
    B.safe_transfer_from(t, who, pool, amount)
    B.credit(who, t, amount)

def withdraw() -> IO(Unit):
  do IO<Unit>:
    Evm.nonpayable(2n)
    +t : Nat <- Evm.arg_address(0n)
    +amount : Nat <- Evm.arg(1n)
    Evm.check((amount > 0n : Nat), "InvalidAmount()", [])
    require_collateral(t)
    +who : Nat <- Evm.caller()
    B.debit(who, t, amount)
    B.safe_transfer(t, who, amount)

# Close, finalize
# ---------------

# a scan's best price, and whether it found one
type Top is Data:
  Top{price: Nat, found: Bool}

def Top.price(t: Top) -> Nat:
  match t:
    case Top{price, _}:
      price

def Top.found(t: Top) -> Bool:
  match t:
    case Top{_, found}:
      found

# _scanBestClosing: the best price of an order alive at now (past the
# expiry, of one expiring with the market), in max steps at most
def closing(+fuel: Nat, +bids: Bool, +at: Nat, +now: Nat, +expiry: Nat, +steps: Nat, +max: Nat) -> IO(Top):
  match fuel:
    case 0n:
      Evm.stuck(Top)
    case 1n+fuel:
      Bool.pick(IO(Top), Nat.is_eq(at, 0n), IO.pure(Top, Top{0n, False{}}), do IO<Top>:
        Evm.check(Nat.is_ne(steps, max), "CaptureStepsExhausted()", [])
        +o : B.Order <- B.load(at)
        after : Nat <- B.next(bids, at)
        +hit : Bool = Bool.pick(Bool, (now >= expiry : Nat), Nat.is_eq(B.Order.expiry(o), expiry), (B.Order.expiry(o) >= now : Nat))
        Bool.pick(IO(Top), hit, IO.pure(Top, Top{B.Order.price(o), True{}}), closing(fuel, bids, after, now, expiry, (steps + 1n : Nat), max)))

def scan(+bids: Bool, +now: Nat, +expiry: Nat, +max: Nat) -> IO(Top):
  do IO<Top>:
    first : Nat <- B.best(bids)
    closing(Evm.FUEL(), bids, first, now, expiry, 0n, max)

def budget(+n: Nat) -> Nat:
  Bool.pick(Nat, Nat.is_eq(n, 0n), 256n, n)

def capture_close() -> IO(Unit):
  do IO<Unit>:
    Evm.nonpayable(1n)
    +max : Nat <- Evm.arg(0n)
    +expiry : Nat <- Evm.get(EXPIRY())
    now : Nat <- B.now_ns()
    Evm.check((now >= expiry : Nat), "CaptureTooEarly()", [])
    state : Nat <- Evm.get(CLOSE_STATE())
    Evm.check(Nat.is_eq(state, 0n), "CloseAlreadyCaptured()", [])
    +bid : Top <- scan(True{}, expiry, expiry, budget(max))
    +ask : Top <- scan(False{}, expiry, expiry, budget(max))
    +both : Bool = Top.found(bid) && Top.found(ask)
    +mid : Nat = Bool.pick(Nat, both, ((Top.price(bid) + Top.price(ask)) / 2n : Nat), 0n)
    +captured : Nat = Bool.pick(Nat, both, 1n, 2n)
    Evm.branch(both, Evm.put(CLOSING_MID(), mid), Evm.done())
    Evm.put(CLOSE_STATE(), captured)
    nonce : Nat <- Evm.get(NONCE())
    Evm.emit("ClosingCaptured(uint64,uint256,uint256,uint256,uint8)", [nonce], [Top.price(bid), Top.price(ask), mid, captured])

def closing_top() -> IO(Unit):
  do IO<Unit>:
    Evm.nonpayable(1n)
    +max : Nat <- Evm.arg(0n)
    +expiry : Nat <- Evm.get(EXPIRY())
    +now : Nat <- B.now_ns()
    +bid : Top <- scan(True{}, now, expiry, budget(max))
    +ask : Top <- scan(False{}, now, expiry, budget(max))
    Evm.ret([Top.price(bid), Top.price(ask), Evm.word(Top.found(bid)), Evm.word(Top.found(ask))])

def closing_price() -> IO(Unit):
  do IO<Unit>:
    Evm.nonpayable(0n)
    mid : Nat <- Evm.get(CLOSING_MID())
    one : Nat <- Evm.get(ONE())
    state : Nat <- Evm.get(CLOSE_STATE())
    Evm.ret([mid, one, state])

# finalize's answer: the snapshot, the market's payout numerators (an
# array: offset, count, words) at its end
def snapshot(+t: Nat, +backing: Nat, +yes: Nat, +no: Nat, +voided: Bool, nums: List<Nat>, +fee: Nat, +recipient: Nat) -> List<Nat>:
  match nums:
    case Con{_, rest}:
      List.append(&1, Nat, [32n, t, backing, yes, no, Evm.word(voided), 256n, fee, recipient], rest)
    case Nil{}:
      []

def finalize() -> IO(Unit):
  do IO<Unit>:
    Evm.nonpayable(0n)
    +who : Nat <- Evm.caller()
    +settlement : Nat <- Evm.get(SETTLEMENT())
    Evm.check(Nat.is_eq(who, settlement), "NotSettlement()", [])
    done : Nat <- Evm.get(FINALIZED())
    Evm.check(Nat.is_eq(done, 0n), "AlreadyFinalized()", [])
    +voided : Bool <- market(Evm.sel("isVoided()"))
    resolved : Bool <- market(Evm.sel("isResolved()"))
    Evm.check(resolved || voided, "MarketNotSettled()", [])
    +backing : Nat <- Evm.get(BACKING())
    +t : Nat <- Evm.get(COLLATERAL())
    yes : Nat <- outcome_id_of(0n)
    no : Nat <- outcome_id_of(1n)
    m : Nat <- Evm.get(MARKET())
    nums : List<Nat> <- ask(m, Evm.sel("payoutNumerators()"), [], 2n)
    fee : Nat <- Evm.get(SETTLEMENT_FEE())
    recipient : Nat <- Evm.get(FEE_RECIPIENT())
    Evm.put(BACKING(), 0n)
    Evm.put(FINALIZED(), 1n)
    Evm.branch((backing > 0n : Nat), B.safe_transfer(t, settlement, backing), Evm.done())
    nonce : Nat <- Evm.get(NONCE())
    Evm.emit("PoolFinalized(uint64,uint256)", [nonce], [backing])
    Evm.ret(snapshot(t, backing, yes, no, voided, nums, fee, recipient))

# Views
# -----

def view(+at: Nat) -> IO(Unit):
  do IO<Unit>:
    Evm.nonpayable(0n)
    v : Nat <- Evm.get(at)
    Evm.ret([v])

def outcome_id() -> IO(Unit):
  do IO<Unit>:
    Evm.nonpayable(1n)
    +outcome : Nat <- Evm.arg(0n)
    Evm.when((outcome < 256n : Nat))
    Evm.check((outcome <= 1n : Nat), "InvalidOutcomeIndex()", [])
    id : Nat <- outcome_id_of(outcome)
    Evm.ret([id])

def books_empty() -> IO(Unit):
  do IO<Unit>:
    Evm.nonpayable(0n)
    bid : Nat <- B.best(True{})
    ask : Nat <- B.best(False{})
    Evm.ret([Evm.word(Nat.is_eq(bid, 0n) && Nat.is_eq(ask, 0n))])

def get_order_info() -> IO(Unit):
  do IO<Unit>:
    Evm.nonpayable(1n)
    +id : Nat <- order_arg()
    +i : Nat = B.index(id)
    +stored : Nat <- Evm.get(info_id(i))
    Evm.check(Nat.is_eq(stored, id), "OrderInfoIdMismatch()", [])
    collateral : Nat <- Evm.get(locked_collateral(i))
    tokens : Nat <- Evm.get(locked_outcome(i))
    outcome : Nat <- Evm.get(outcome_of(i))
    buy : Nat <- Evm.get(buys(i))
    builder : Nat <- Evm.get(info(i, 5n))
    builder_fee : Nat <- Evm.get(info(i, 6n))
    Evm.ret([stored, collateral, tokens, outcome, buy, builder, builder_fee])

def get_binary_pool_params() -> IO(Unit):
  do IO<Unit>:
    Evm.nonpayable(0n)
    c : Nat <- Evm.get(COLLATERAL())
    m : Nat <- Evm.get(MARKET())
    o : Nat <- Evm.get(OUTCOME_TOKEN())
    yes : Nat <- outcome_id_of(0n)
    no : Nat <- outcome_id_of(1n)
    one : Nat <- Evm.get(ONE())
    backing : Nat <- Evm.get(BACKING())
    recipient : Nat <- Evm.get(FEE_RECIPIENT())
    maker : Nat <- Evm.get(MAKER_FEE())
    taker : Nat <- Evm.get(TAKER_FEE())
    builder : Nat <- Evm.get(MAX_BUILDER_FEE())
    settlement_fee : Nat <- Evm.get(SETTLEMENT_FEE())
    settlement : Nat <- Evm.get(SETTLEMENT())
    nonce : Nat <- Evm.get(NONCE())
    finalized : Nat <- Evm.get(FINALIZED())
    Evm.ret([c, m, o, yes, no, one, backing, recipient, maker, taker, builder, settlement_fee, settlement, nonce, finalized])

def validate_book(+tick: Nat, +min: Nat, +lot: Nat) -> IO(Unit):
  do IO<Unit>:
    Evm.check(Nat.is_ne(min, 0n), "InvalidMinQuantity()", [])
    Evm.check(Nat.is_ne(tick, 0n), "InvalidTickSize()", [])
    Evm.check(Nat.is_ne(lot, 0n), "InvalidLotSize()", [])
    Evm.check(Nat.is_eq((min % lot : Nat), 0n), "InconsistentMinQuantityAndLotSize()", [])
    one : Nat <- Evm.get(ONE())
    Evm.check((lot * tick >= one : Nat), "ZeroCollateralFillsAllowed()", [])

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

# Initialize
# ----------

def decimals(got: Result<&1, &1, List<Nat>, List<Nat>>) -> IO(Nat):
  match got:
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
  do IO<Nat>:
    code : Nat <- Evm.extcodesize(t)
    Evm.when((code > 0n : Nat))
    got : Result<&1, &1, List<Nat>, List<Nat>> <- Evm.staticcall(t, Evm.sel("decimals()"), [])
    decimals(got)

def initialize() -> IO(Unit):
  do IO<Unit>:
    Evm.nonpayable(14n)
    done : Nat <- Evm.get(INITIALIZED())
    Evm.check(Nat.is_eq(done, 0n), "InvalidInitialization()", [])
    Evm.put(INITIALIZED(), 1n)
    +admin : Nat <- Evm.arg_address(0n)
    +collateral : Nat <- Evm.arg_address(1n)
    +market : Nat <- Evm.arg_address(2n)
    +outcome_token : Nat <- Evm.arg_address(3n)
    +settlement : Nat <- Evm.arg_address(4n)
    +expiry : Nat <- Evm.arg(5n)
    Evm.when(Nat.is_eq(Evm.shr(expiry, 64n), 0n))
    +maker : Nat <- Evm.arg(6n)
    +taker : Nat <- Evm.arg(7n)
    +max_builder : Nat <- Evm.arg(8n)
    +settlement_fee : Nat <- Evm.arg(9n)
    +recipient : Nat <- Evm.arg_address(10n)
    +tick : Nat <- Evm.arg(11n)
    +min : Nat <- Evm.arg(12n)
    +lot : Nat <- Evm.arg(13n)
    Evm.check(Nat.is_ne(outcome_token, 0n), "InvalidOutcomeToken()", [])
    Evm.check(Nat.is_ne(settlement, 0n), "InvalidSettlement()", [])
    Evm.check(Nat.is_ne(expiry, 0n), "InvalidMarketExpiry()", [])
    now : Nat <- B.now_ns()
    Evm.check((expiry > now : Nat), "MarketExpiryInPast()", [])
    +all : Nat = 10000000n
    Evm.check((taker <= all : Nat), "FeeTooHigh()", [])
    Evm.check((maker <= all : Nat), "FeeTooHigh()", [])
    Evm.check((settlement_fee <= all : Nat), "FeeTooHigh()", [])
    Evm.check(Nat.is_ne(recipient, 0n), "InvalidFeeRecipient()", [])
    Evm.check((maker + max_builder <= all : Nat), "BuilderFeeExceedsCap()", [])
    Evm.check((taker + max_builder <= all : Nat), "BuilderFeeExceedsCap()", [])
    Evm.put(COLLATERAL(), collateral)
    +one : Nat <- unit_of(collateral)
    Evm.put(ONE(), one)
    Evm.check(Nat.is_eq(Evm.shr(one, 128n), 0n), "CollateralScaleTooLarge()", [])
    Evm.put(MARKET(), market)
    Evm.put(OUTCOME_TOKEN(), outcome_token)
    Evm.put(SETTLEMENT(), settlement)
    Evm.put(EXPIRY(), expiry)
    Evm.put(NONCE(), 1n)
    Evm.put(MAKER_FEE(), maker)
    Evm.put(TAKER_FEE(), taker)
    Evm.put(MAX_BUILDER_FEE(), max_builder)
    Evm.put(SETTLEMENT_FEE(), settlement_fee)
    Evm.put(FEE_RECIPIENT(), recipient)
    Evm.check(Nat.is_ne(admin, 0n), "OwnableInvalidOwner(address)", [0n])
    Own.transfer(admin)
    B.init_book()
    set_book(tick, min, lot)
    Evm.emit("Initialized(uint64)", [], [1n])

def dispatch(+s: Nat) -> IO(Unit):
  Evm.on(s, "placeBinaryOrder(uint8,uint256,uint256,uint64,uint8,uint8,address,uint96,uint64)", place_binary_order(),
  Evm.on(s, "placeOrder(bool,uint64,uint256,uint256,uint64,uint8,uint8,address,uint96)", place_order(),
  Evm.on(s, "cancelOrder(uint128)", cancel_order(),
  Evm.on(s, "reduceOrder(uint128,uint256)", reduce_order(),
  Evm.on(s, "mintSet(address,address,uint256)", mint_set(),
  Evm.on(s, "burnSet(uint256)", burn_set(),
  Evm.on(s, "deposit(address,uint256)", deposit(),
  Evm.on(s, "withdraw(address,uint256)", withdraw(),
  Evm.on(s, "getOrder(uint128)", B.get_order(),
  Evm.on(s, "getOrderInfo(uint128)", get_order_info(),
  Evm.on(s, "getBookLevels(bool,uint64)", B.get_book_levels(),
  Evm.on(s, "getOwnOpenOrders()", B.get_own_open_orders(),
  Evm.on(s, "getWithdrawableBalance(address,address)", B.get_withdrawable_balance(),
  Evm.on(s, "getOrderBookParameters()", B.get_book_parameters(),
  Evm.on(s, "getBinaryPoolParams()", get_binary_pool_params(),
  Evm.on(s, "outcomeId(uint8)", outcome_id(),
  Evm.on(s, "collateralToken()", view(COLLATERAL()),
  Evm.on(s, "market()", view(MARKET()),
  Evm.on(s, "outcomeToken()", view(OUTCOME_TOKEN()),
  Evm.on(s, "setBacking()", view(BACKING()),
  Evm.on(s, "settlement()", view(SETTLEMENT()),
  Evm.on(s, "marketNonce()", view(NONCE()),
  Evm.on(s, "finalized()", view(FINALIZED()),
  Evm.on(s, "marketExpiryNs()", view(EXPIRY()),
  Evm.on(s, "getMaxBuilderFeeBpsTimes1k()", view(MAX_BUILDER_FEE()),
  Evm.on(s, "booksEmpty()", books_empty(),
  Evm.on(s, "closingPrice()", closing_price(),
  Evm.on(s, "closingTop(uint256)", closing_top(),
  Evm.on(s, "captureClose(uint256)", capture_close(),
  Evm.on(s, "finalize()", finalize(),
  Evm.on(s, "updateOrderBookParameters((uint256,uint256,uint256))", update_book_parameters(),
  Evm.on(s, "initialize(address,address,address,address,address,uint64,(uint256,uint256,uint256,uint256,address),(uint256,uint256,uint256))", initialize(),
  Own.dispatch(s)))))))))))))))))))))))))))))))))

def run() -> IO(Unit):
  Evm.serve(dispatch)

#|SOME PROOFS FAIL
#|Error: 165 defs rely on unsafe or foreign code:
#|defs that depend on foreign effects: ../../bend2/evm.calldatasize, ../../bend2/evm.calldataload, ../../bend2/evm.caller, ../../bend2/evm.origin, ../../bend2/evm.callvalue, ../../bend2/evm.address, ../../bend2/evm.timestamp, ../../bend2/evm.number, ../../bend2/evm.chainid, ../../bend2/evm.selfbalance, ../../bend2/evm.balance, ../../bend2/evm.extcodesize, ../../bend2/evm.sload, ../../bend2/evm.sstore, ../../bend2/evm.tload, ../../bend2/evm.tstore, ../../bend2/evm.log, ../../bend2/evm.ret, ../../bend2/evm.revert, ../../bend2/evm.abort, ../../bend2/evm.stuck, ../../bend2/evm.revert_bytes, ../../bend2/evm.gas, ../../bend2/evm.returndatasize, ../../bend2/evm.call, ../../bend2/evm.staticcall, ../../bend2/evm.send, ../../bend2/evm.when, ../../bend2/evm.require, ../../bend2/evm.selector, ../../bend2/evm.arg, ../../bend2/evm.arg_address, ../../bend2/evm.arg_bool, ../../bend2/evm.nonpayable, ../../bend2/evm.get, ../../bend2/evm.put, ../../bend2/evm.check, ../../bend2/evm.fail, ../../bend2/evm.emit, ../../bend2/evm.serve, ownable2step.only_owner, ownable2step.transfer, ownable2step.init, ownable2step.view, ownable2step.transfer_ownership, ownable2step.accept_ownership, ownable2step.renounce_ownership, ownable2step.dispatch, orderbook.load, orderbook.store, orderbook.clear, orderbook.now_ns, orderbook.fresh_index, orderbook.reuse_index, orderbook.alloc_index, orderbook.free_index, orderbook.next_id, orderbook.init_book, orderbook.user_next, orderbook.user_add, orderbook.user_remove, orderbook.best, orderbook.next, orderbook.splice, orderbook.find_level, orderbook.insert, orderbook.priority_before, orderbook.erase, orderbook.balance, orderbook.credit, orderbook.debit, orderbook.transfer, orderbook.use, orderbook.release, orderbook.safe_result, orderbook.safe_transfer_from, orderbook.safe_transfer, orderbook.placed, orderbook.rested, orderbook.cancelled, orderbook.expired, orderbook.self_matched, orderbook.filled, orderbook.get_order, orderbook.levels, orderbook.get_book_levels, orderbook.open_orders, orderbook.get_own_open_orders, orderbook.get_book_parameters, orderbook.get_withdrawable_balance, less, more, answer, call, ask, boolean, market, trading_active, outcome_id_of, outcome_token, outcome_move, give_outcome, take_outcome, mint, burn, sent, kept, deliver, kind_of, protocol_fee, fee_on, buyer_leg, seller_leg, seller_leg_maker, direct, mint_leg, mint_pair, burn_pair, consume, settle, on_filled, refund_partial, refund_all, close_lock, on_removed, cleanup, pull_and_lock, on_placed, self_match, fill, step, walk, sweep, place_checked, place, place_binary_order, place_order, owned, order_arg, cancel_order, reduce_order, mint_set, burn_set, require_collateral, deposit, withdraw, closing, scan, capture_close, closing_top, closing_price, finalize, view, outcome_id, books_empty, get_order_info, get_binary_pool_params, validate_book, set_book, update_book_parameters, decimals, unit_of, initialize, dispatch, run
#|exit 1
