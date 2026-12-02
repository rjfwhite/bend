# IO.die reverts the call, and its revert data, Halt(code, output,
# message), keeps what ran before it: the output, then the message and the
# code; nothing after it runs
import Base

def main() -> IO(Unit):
  do IO<Unit>:
    IO.print("before")
    IO.write("même ")
    IO.die(Unit, 3, "boom ✗")
    IO.print("after")

#|before
#|même boom ✗
#|exit 3
