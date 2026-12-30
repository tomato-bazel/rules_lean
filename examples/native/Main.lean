import Greet.Basic

def main (args : List String) : IO UInt32 := do
  IO.println (Greet.greeting (args.headD "world"))
  return 0
