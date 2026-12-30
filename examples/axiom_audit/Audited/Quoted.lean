/-
A warning that quotes the words of the `sorry` warning without being one.
`//examples/axiom_audit:quoted_words_test` must PASS: nothing here is admitted.
-/

namespace Audited

@[deprecated "declaration uses the old interface" (since := "2026-01-01")]
def old : Nat := 1

def current : Nat := old

end Audited
