# a main that is no IO returns its value: the EVM hands back its root and
# heap, read back by main's type into what the interpreter prints
import Base

def main() -> List<Nat> & Maybe<U32> & String & Bool & Char & Nat & {3n == 3n : Nat}:
  ([1n, 2n, 3n], Some{7}, "héllo", True{}, 'x', 4000000000n, {==})

#|([1n, 2n, 3n], Some{7}, "héllo", True{}, 'x', 4000000000n, {==})
