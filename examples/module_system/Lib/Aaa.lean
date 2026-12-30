module

public import Lib.Base

public def two : Nat := one + 1

public theorem add_one_pos (n : Nat) : 0 < n + 1 := Nat.succ_pos n
