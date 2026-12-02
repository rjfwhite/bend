# Nats are words, lists are heap nodes, a closure captures its frame's
# values: sums, maps and folds over a list built by a recursion, and a
# tail loop of 100000 steps that runs in one frame
import Base

def range(+n: Nat, acc: List<Nat>) -> List<Nat>:
  match n:
    case 0n:
      acc
    case 1n+p:
      range(p, p <> acc)

def sum(xs: List<Nat>, acc: Nat) -> Nat:
  match xs:
    case []:
      acc
    case x <> rest:
      sum(rest, Nat.add(acc, x))

def count(n: Nat, acc: Nat) -> Nat:
  match n:
    case 0n:
      acc
    case 1n+p:
      count(p, 1n+acc)

def times(k: Nat) -> Nat -> Nat:
  x => Nat.mul(x, k)

def xs() -> List<Nat>:
  range(10n, [])

def main() -> IO(Unit):
  do IO<Unit>:
    IO.print(Nat.show(sum(xs(), 0n)))
    IO.print(Nat.show(sum(List.map(~Nat, ~Nat, ~(x => Nat.mul(x, 3n)), xs()), 0n)))
    IO.print(Nat.show(List.foldl(~&1, ~Nat, ~Nat, ~(a => b => Nat.add(Nat.double(a), b)), xs(), 0n)))
    IO.print(Nat.show(count(100000n, 0n)))
    IO.print(Nat.show(times(6n)(7n)))
    IO.print(Nat.show(Nat.pow(2n, 40n)))

#|45
#|135
#|1013
#|100000
#|42
#|1099511627776
