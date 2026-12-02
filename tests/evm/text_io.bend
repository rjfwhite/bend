# Strings are lists of Chars: literals (built once, however often run),
# UTF-8 out of one to four bytes, a code point that is no scalar as
# U+FFFD, IO.write's text with no newline, and the args (this file's path)
import Base

def bang(n: Nat, s: String) -> String:
  match n:
    case 0n:
      s
    case 1n+p:
      bang(p, String.append(s, "!"))

def main() -> IO(Unit):
  do IO<Unit>:
    xs : List<String> <- IO.args()
    IO.print(Nat.show(List.length(&1, String, xs)))
    IO.print("aé€😀 " ++ Nat.show(String.length("aé€😀")))
    IO.print(SCon{Char.from_u32(55296), "|"})
    IO.write("no newline, ")
    IO.print(bang(3n, "then"))

#|1
#|aé€😀 4
#|�|
#|no newline, then!!!
