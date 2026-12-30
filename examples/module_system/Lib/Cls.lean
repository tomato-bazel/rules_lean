module

public import Lib.Base

/-- Needs `Classical.choice`: the whole-module audit must see inside a module. -/
public theorem one_or_not (p : Prop) : p ∨ ¬p := Classical.em p
