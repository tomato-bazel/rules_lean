import Lib.Aaa

def main : IO UInt32 := do
  IO.println s!"two = {two}"
  return (if two == 2 then 0 else 1)
