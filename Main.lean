/-
  Reproduces the canonical CSDP example problem (`example/example.c`).

  The problem has three blocks (sizes 2, 3, 2-diagonal) and two constraints,
  with known optimal objective tr(C·X) = 2.75.
-/

import CSDP

open CSDP

def cExample : Array Triple := #[
  -- Block 1 (2x2)
  ⟨1, 1, 1, 2.0⟩, ⟨1, 1, 2, 1.0⟩, ⟨1, 2, 2, 2.0⟩,
  -- Block 2 (3x3)
  ⟨2, 1, 1, 3.0⟩, ⟨2, 1, 3, 1.0⟩, ⟨2, 2, 2, 2.0⟩, ⟨2, 3, 3, 3.0⟩
  -- Block 3 (diagonal of size 2): all zero
]

def aExample : Array ConstraintTriple := #[
  -- A₁ block 1: 1,1=3; 1,2=1; 2,2=3
  ⟨1, 1, 1, 1, 3.0⟩, ⟨1, 1, 1, 2, 1.0⟩, ⟨1, 1, 2, 2, 3.0⟩,
  -- A₁ block 3 (diagonal): 1=1
  ⟨1, 3, 1, 1, 1.0⟩,
  -- A₂ block 2: 1,1=3; 1,3=1; 2,2=4; 3,3=5
  ⟨2, 2, 1, 1, 3.0⟩, ⟨2, 2, 1, 3, 1.0⟩, ⟨2, 2, 2, 2, 4.0⟩, ⟨2, 2, 3, 3, 5.0⟩,
  -- A₂ block 3 (diagonal): 2=1
  ⟨2, 3, 2, 2, 1.0⟩
]

def exampleProblem : Problem := {
  blockSizes := #[2, 3, -2],
  b := #[1.0, 2.0],
  c := cExample,
  a := aExample
}

/-!
Inputs on which CSDP calls `exit()` instead of returning (issue
leanprover/sos#95). `solve` must handle them without reaching CSDP's exit.
-/

/-- The example with a zero-order block inserted before its diagonal block and
a redundant empty constraint `0 = 0` inserted between its two constraints. -/
def paddedProblem : Problem := {
  blockSizes := #[2, 3, 0, -2],
  b := #[1.0, 0.0, 2.0],
  c := cExample.map fun t => if t.block = 3 then { t with block := 4 } else t,
  a := aExample.map fun t =>
    { t with
      constraint := if t.constraint = 2 then 3 else t.constraint
      block := if t.block = 3 then 4 else t.block }
}

/-- A constraint `0 = 1` (CSDP's `sort_entries` would `exit(206)`). -/
def emptyRowProblem : Problem := {
  blockSizes := #[2],
  b := #[1.0, 1.0],
  c := #[⟨1, 1, 1, 1.0⟩],
  a := #[⟨2, 1, 1, 1, 1.0⟩]
}

/-- The shape `sos` produced for the false goal `x = 0`: one zero-order block
and one empty constraint with nonzero right-hand side. -/
def zeroBlockProblem : Problem := {
  blockSizes := #[0],
  b := #[-1048576.0],
  c := #[],
  a := #[]
}

/-- An entry outside its block. -/
def outOfRangeProblem : Problem := {
  blockSizes := #[2],
  b := #[1.0],
  c := #[],
  a := #[⟨1, 1, 3, 3, 1.0⟩]
}

def blockOrder : Block → Nat
  | .sdp n _ | .diag n _ => n

/-- Check the inputs above; returns the number of failed checks. -/
def checkGuards : IO Nat := do
  let mut failures := 0
  let sol := solve paddedProblem
  let orders := sol.X.map blockOrder
  IO.println s!"padded: return code {sol.ret}, pobj {sol.pobj}, y = {sol.y.toList}, X orders {orders}"
  unless sol.ret == 0 && (sol.pobj - 2.75).abs ≤ 1e-4 && sol.y.size == 3 &&
      sol.y[1]! == 0.0 && (sol.y[0]! - 0.75).abs ≤ 1e-4 &&
      (sol.y[2]! - 1.0).abs ≤ 1e-4 && orders == #[2, 3, 0, 2] &&
      sol.Z.size == 4 do
    IO.eprintln "padded problem: wrong solution"
    failures := failures + 1
  for (name, p, expected) in [("empty row", emptyRowProblem, retPrimalInfeasible),
      ("zero-order block", zeroBlockProblem, retPrimalInfeasible),
      ("out of range", outOfRangeProblem, retRejected)] do
    let sol := solve p
    IO.println s!"{name}: return code {sol.ret}"
    unless sol.ret == expected do
      IO.eprintln s!"{name}: expected return code {expected}, got {sol.ret}"
      failures := failures + 1
  return failures

def main : IO UInt32 := do
  if (← checkGuards) != 0 then
    return 3
  let sol := solve exampleProblem
  IO.println s!"return code: {sol.ret}"
  IO.println s!"primal objective: {sol.pobj}"
  IO.println s!"dual   objective: {sol.dobj}"
  IO.println s!"y = {sol.y.toList}"
  if sol.ret != 0 then
    IO.eprintln s!"CSDP failed with code {sol.ret}"
    return 1
  -- Sanity check: known optimum is 2.75.
  let expected : Float := 2.75
  let err := (sol.pobj - expected).abs
  if err > 1e-4 then
    IO.eprintln s!"objective {sol.pobj} differs from expected {expected} by {err}"
    return 2
  IO.println "OK"
  return 0
