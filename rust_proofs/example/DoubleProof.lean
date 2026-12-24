import Double

open Aeneas Aeneas.Std Result

/-- For every input, `double` returns, and what it returns is twice the input, capped. -/
theorem double.double_ok (n : U32) : double.double n ⦃ m => m.val = min U32.max (2 * n.val) ⦄ := by
  have max : U32.max = 4294967295 := by simp [U32.max_eq]
  have rMax : U32.rMax = 4294967295 := rfl
  have MAX : core.num.U32.MAX.val = 4294967295 := by simp [core.num.U32.MAX, rMax]
  unfold double.double
  step*
