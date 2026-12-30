/-
An admitted goal with its warning switched off, on purpose.

`//examples/axiom_audit:silenced_sorry_is_rejected` is a NEGATIVE test: it is
expected to FAIL, and CI asserts that it does. With `warn.sorry` off, `lean`
prints nothing about the `sorry` below, so a gate that only reads compiler
output passes this file. The gate has to read the compiled declaration.
-/

set_option warn.sorry false

namespace Audited

theorem silenced : 1 = 2 := by sorry

end Audited
