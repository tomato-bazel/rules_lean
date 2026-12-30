import Model.Basic

-- A counter is not a number: Lean must refuse this.
def broken : Nat := Counter.step ⟨0⟩
