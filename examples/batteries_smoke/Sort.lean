import Batteries.Data.BinaryHeap

/-- Sorts its arguments with the heap sort of Batteries and prints them. Run
as a native executable, this shows that the package's compiled code is linked
in. -/
def main (args : List String) : IO UInt32 := do
  let sorted := args.toArray.heapSort (· < ·)
  IO.println (" ".intercalate sorted.toList)
  return 0
