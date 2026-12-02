# a recursion 3000 calls deep that is not a tail call: its frames fill
# the first stack segment and spill into more, made on the heap, then
# reused by a second descent
import Base

def build(n: Nat) -> List<Nat>:
  match n:
    case 0n:
      []
    case 1n+(+p):
      p <> build(p)

def total(xs: List<Nat>) -> Nat:
  match xs:
    case []:
      0n
    case x <> rest:
      Nat.add(x, total(rest))

def main() -> IO(Unit):
  do IO<Unit>:
    IO.print(Nat.show(total(build(3000n))))
    IO.print(Nat.show(total(build(3000n))))

#|4498500
#|4498500
