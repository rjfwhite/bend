# U32s are words: the native ops wrap at 2^32, and a match on U32{w}
# reads a U32 into its Word(32n) and back
import Base

def flip(x: U32) -> U32:
  match x:
    case U32{w}:
      U32{Word.not(32n, w)}

def main() -> IO(Unit):
  do IO<Unit>:
    IO.print(U32.show(U32.add(4294967295, 2)))
    IO.print(U32.show(U32.sub(1, 2)))
    IO.print(U32.show(U32.mul(65536, 65537)))
    IO.print(U32.show(U32.div(100, 7)) ++ " " ++ U32.show(U32.mod(100, 7)))
    IO.print(U32.show(U32.div(5, 0)) ++ " " ++ U32.show(U32.mod(5, 0)))
    IO.print(U32.show(U32.shln(1, 31n)) ++ " " ++ U32.show(U32.shln(1, 32n)))
    IO.print(U32.show(U32.pow(3, 40n)))
    IO.print(Bool.show(U32.is_lt(3, 5)) ++ " " ++ Bool.show(U32.is_ge(3, 5)))
    IO.print(U32.show(flip(5)))

#|1
#|4294967295
#|65536
#|14 2
#|0 5
#|2147483648 0
#|689956897
#|True False
#|4294967290
