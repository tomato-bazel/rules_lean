/-- A counter that can only go up. -/
structure Counter where
  value : Nat

def Counter.step (c : Counter) : Counter := ⟨c.value + 1⟩

theorem Counter.step_grows (c : Counter) : c.value < c.step.value := Nat.lt_succ_self _
