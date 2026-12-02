# a datatype of nullary and boxed constructors: a nullary one is its tag,
# a boxed one a heap node, and a match tells them apart by size; default
# arms, nested matches, Cmp from the native compare, and an Array updated
# and read back through Base's tree
import Base

type Shape is Data:
  Dot{}
  Line{len: U32}
  Box{w: U32, h: U32}
  Void{}

def area(s: Shape) -> U32:
  match s:
    case Box{w, h}:
      U32.mul(w, h)
    case Line{len}:
      len
    case _:
      0

def name(s: Shape) -> String:
  match s:
    case Dot{}:
      "dot"
    case Void{}:
      "void"
    case _:
      "solid"

def sign(c: Cmp) -> String:
  match c:
    case LT{}:
      "<"
    case EQ{}:
      "="
    case GT{}:
      ">"

def order(a: U32, b: U32) -> String:
  sign(U32.cmp(a, b))

def fill(+n: Nat, a: Array<U32>) -> Array<U32>:
  match n:
    case 0n:
      a
    case 1n+p:
      fill(p, Array.set(U32, a, U32.from_nat(p), U32.mul(U32.from_nat(p), 7)))

def at(r: Array<U32> & U32) -> U32:
  (a, x) = r
  x

def main() -> IO(Unit):
  do IO<Unit>:
    IO.print(U32.show(area(Box{6, 7})) ++ " " ++ U32.show(area(Line{9}))
      ++ " " ++ U32.show(area(Dot{})) ++ " " ++ U32.show(area(Void{})))
    IO.print(name(Dot{}) ++ " " ++ name(Box{1, 1}) ++ " " ++ name(Void{}))
    IO.print(order(1, 2) ++ order(2, 2) ++ order(3, 2))
    IO.print(U32.show(at(Array.get(U32, fill(16n, [0 : U32*16n]), 11))))

#|42 9 0 0
#|dot solid void
#|<=>
#|77
