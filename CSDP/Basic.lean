/-
  Lean wrapper for CSDP's `easy_sdp` interface.

  CSDP solves the standard-form semidefinite program

      maximise     tr(C · X)
      subject to   tr(Aᵢ · X) = bᵢ   for i = 1, …, k
                   X ⪰ 0  with block-diagonal structure

  All matrices are block-diagonal with a uniform block layout. Each block is
  either a symmetric SDP block (size n, the upper triangle of an n×n matrix)
  or an LP-style diagonal block (size n, just the n diagonal entries).
-/

module

public section

namespace CSDP

/--
A nonzero entry in a block-diagonal symmetric matrix. Indices are 1-based,
matching CSDP's conventions. `block` is the 1-based block index; `row` and
`col` index within that block. For SDP blocks, only the upper triangle
(`row ≤ col`) need be supplied; CSDP assumes symmetry.
-/
structure Triple where
  block : UInt32
  row   : UInt32
  col   : UInt32
  value : Float
deriving Repr

/--
A nonzero entry in a constraint matrix `Aᵢ`. Identifies the constraint
(1-based), the block, and the (row, col) within that block.
-/
structure ConstraintTriple where
  constraint : UInt32
  block      : UInt32
  row        : UInt32
  col        : UInt32
  value      : Float
deriving Repr

/--
SDP problem in CSDP's native form.

* `blockSizes`: one entry per block. Positive `n` denotes a symmetric SDP
  block of order `n`; negative `n` denotes a diagonal (LP) block of order
  `|n|`.
* `b`: right-hand side, of length `k = numConstraints`.
* `c`: nonzero entries of the cost matrix `C` (upper triangle).
* `a`: nonzero entries of the constraint matrices `A₁, …, Aₖ` (upper
  triangle).
* `constantOffset`: optional constant added to the objective value.
-/
structure Problem where
  blockSizes     : Array Int32
  b              : Array Float
  c              : Array Triple
  a              : Array ConstraintTriple
  constantOffset : Float := 0.0
deriving Repr

/-- Number of constraints (equal to `b.size`). -/
def Problem.numConstraints (p : Problem) : Nat := p.b.size

/-- Number of blocks (equal to `blockSizes.size`). -/
def Problem.numBlocks (p : Problem) : Nat := p.blockSizes.size

/-- Total ambient dimension `n = Σ |blockSizes[i]|`. -/
def Problem.totalDim (p : Problem) : Nat :=
  p.blockSizes.foldl (init := 0) fun acc s =>
    acc + (if s < 0 then (-s).toNatClampNeg else s.toNatClampNeg)

/--
Internal raw solution returned from FFI. Field order is fixed and must
match the C bridge in `ffi/lean_csdp_bridge.c`.
-/
structure RawSolution where
  ret  : Nat
  pobj : Float
  dobj : Float
  X    : FloatArray
  y    : FloatArray
  Z    : FloatArray
deriving Nonempty

@[extern "lean_csdp_solve_ffi"]
private opaque solveImpl
    (blockSizes : @& ByteArray) (b : @& FloatArray)
    (cBlocks : @& ByteArray) (cI : @& ByteArray) (cJ : @& ByteArray)
    (cVals : @& FloatArray)
    (aConstraints : @& ByteArray) (aBlocks : @& ByteArray)
    (aI : @& ByteArray) (aJ : @& ByteArray) (aVals : @& FloatArray)
    (constantOffset : Float) : RawSolution

/-- Pack a `UInt32` little-endian onto a `ByteArray`. -/
@[inline] private def pushU32LE (bs : ByteArray) (u : UInt32) : ByteArray :=
  bs.push (u &&& 0xff).toUInt8
    |>.push ((u >>> 8) &&& 0xff).toUInt8
    |>.push ((u >>> 16) &&& 0xff).toUInt8
    |>.push ((u >>> 24) &&& 0xff).toUInt8

/-- Pack an `Array Int32` into a little-endian `ByteArray`. -/
private def packInt32Array (xs : Array Int32) : ByteArray := Id.run do
  let mut bs := ByteArray.empty
  for x in xs do bs := pushU32LE bs x.toUInt32
  return bs

private def packUInt32Array (xs : Array UInt32) : ByteArray := Id.run do
  let mut bs := ByteArray.empty
  for x in xs do bs := pushU32LE bs x
  return bs

private def floatArrayOfArray (xs : Array Float) : FloatArray := Id.run do
  let mut a := FloatArray.empty
  for x in xs do a := a.push x
  return a

/--
Block within a flat output buffer. Either a square SDP block of side `n`
stored column-major, or a diagonal block of side `n` storing just the
diagonal entries.
-/
inductive Block where
  /-- Symmetric `n × n` block stored column-major (`n^2` entries). -/
  | sdp  (n : Nat) (entries : FloatArray)
  /-- Diagonal block of order `n` (just the `n` diagonal entries). -/
  | diag (n : Nat) (entries : FloatArray)

/--
Solution returned by `solve`. `ret = 0` indicates success per CSDP
conventions; nonzero values correspond to CSDP failure codes (with `99`
reserved for an internal allocation failure in the bridge, and `100` for a
problem `solve` refuses to pass to CSDP; see `solve`).
-/
structure Solution where
  /-- CSDP return code; `0` means success. -/
  ret  : Nat
  /-- Primal objective value. -/
  pobj : Float
  /-- Dual objective value. -/
  dobj : Float
  /-- Primal variable `X`, split into its blocks. -/
  X    : Array Block
  /-- Dual variable `y` (length `k`). -/
  y    : FloatArray
  /-- Dual slack `Z`, split into its blocks. -/
  Z    : Array Block

/-- Slice a flat blockmatrix buffer into per-block `Block` values. -/
private def splitBlocks (blockSizes : Array Int32) (flat : FloatArray) :
    Array Block := Id.run do
  let mut out : Array Block := Array.mkEmpty blockSizes.size
  let mut off : Nat := 0
  for s in blockSizes do
    if s < 0 then
      let n := (-s).toNatClampNeg
      let mut e : FloatArray := FloatArray.empty
      for i in [0 : n] do e := e.push flat[off + i]!
      out := out.push (.diag n e)
      off := off + n
    else
      let n := s.toNatClampNeg
      let total := n * n
      let mut e : FloatArray := FloatArray.empty
      for i in [0 : total] do e := e.push flat[off + i]!
      out := out.push (.sdp n e)
      off := off + total
  return out

/-- Pass `p` to CSDP's `easy_sdp` as is. Only for problems `solve` has
checked: CSDP terminates the process on some inputs. -/
private def solveUnchecked (p : Problem) : Solution :=
  let nb := p.numBlocks
  let nc := p.numConstraints
  let _ := (nb, nc) -- consume to avoid unused-variable warning in v0
  let blockSizes := packInt32Array p.blockSizes
  let bArr := floatArrayOfArray p.b
  let cBlocks := packUInt32Array (p.c.map (·.block))
  let cI      := packUInt32Array (p.c.map (·.row))
  let cJ      := packUInt32Array (p.c.map (·.col))
  let cVals   := floatArrayOfArray (p.c.map (·.value))
  let aCs     := packUInt32Array (p.a.map (·.constraint))
  let aBs     := packUInt32Array (p.a.map (·.block))
  let aI      := packUInt32Array (p.a.map (·.row))
  let aJ      := packUInt32Array (p.a.map (·.col))
  let aVals   := floatArrayOfArray (p.a.map (·.value))
  let raw := solveImpl blockSizes bArr cBlocks cI cJ cVals
                       aCs aBs aI aJ aVals p.constantOffset
  { ret  := raw.ret
    pobj := raw.pobj
    dobj := raw.dobj
    X    := splitBlocks p.blockSizes raw.X
    y    := raw.y
    Z    := splitBlocks p.blockSizes raw.Z }

/-- Return code for a problem `solve` does not pass to CSDP: an entry names a
constraint, block, row or column out of range, or no constraint has any
entries. -/
def retRejected : Nat := 100

/-- Return code for a constraint `0 = bᵢ` with `bᵢ ≠ 0`: the problem is
primal infeasible on its face, matching CSDP's own code `1`. -/
def retPrimalInfeasible : Nat := 1

/-- Order of a block, ignoring whether it is an SDP or a diagonal block. -/
private def blockOrder (s : Int32) : Nat :=
  if s < 0 then (-s).toNatClampNeg else s.toNatClampNeg

/-- A failed solution that never reached CSDP. -/
private def notSolved (ret : Nat) : Solution :=
  { ret, pobj := 0, dobj := 0, X := #[], y := .empty, Z := #[] }

/--
Solve `p` via CSDP's `easy_sdp`.

CSDP runs in this process, and it calls `exit()` on some inputs instead of
returning an error: `sort_entries` exits (code 206) on a constraint `Aᵢ`
with no entries, and `initsoln` hands a zero-order block to BLAS `dgemm`,
which some BLAS implementations (Accelerate) answer by exiting. So `solve`
first removes or rejects these inputs, and CSDP never sees them:

* a constraint with no entries and `bᵢ = 0` holds for every `X`: it is
  dropped, and gets `yᵢ = 0` in the returned solution;
* a constraint with no entries and `bᵢ ≠ 0` reads `0 = bᵢ`: `solve` returns
  `retPrimalInfeasible` without calling CSDP;
* a zero-order block carries no variables: it is dropped, and gets an empty
  block in the returned `X` and `Z`, so block numbers are unchanged;
* an entry out of range, or a problem with no nonempty constraint left, is
  rejected with `retRejected`.

A solution that never reached CSDP has empty `X`, `y` and `Z`.
-/
def solve (p : Problem) : Solution := Id.run do
  let k := p.numConstraints
  let nb := p.numBlocks
  let orders : Array Nat := p.blockSizes.map blockOrder
  -- Entries must name a nonzero-order block and lie inside it.
  let inRange (blk row col : UInt32) : Bool :=
    1 ≤ blk.toNat && blk.toNat ≤ nb &&
      (let o := orders[blk.toNat - 1]!
       1 ≤ row.toNat && row.toNat ≤ o && 1 ≤ col.toNat && col.toNat ≤ o)
  let mut used : Array Bool := Array.replicate k false
  for t in p.a do
    let i := t.constraint.toNat
    if !(1 ≤ i && i ≤ k && inRange t.block t.row t.col) then
      return notSolved retRejected
    used := used.set! (i - 1) true
  for t in p.c do
    if !inRange t.block t.row t.col then return notSolved retRejected
  -- New 1-based constraint numbers; `0` marks a dropped constraint.
  let mut newRow : Array Nat := Array.replicate k 0
  let mut b' : Array Float := #[]
  for i in [0:k] do
    if used[i]! then
      b' := b'.push p.b[i]!
      newRow := newRow.set! i b'.size
    else if p.b[i]! != 0.0 then
      return notSolved retPrimalInfeasible
  if b'.isEmpty then return notSolved retRejected
  -- New 1-based block numbers; `0` marks a dropped block.
  let mut newBlock : Array Nat := Array.replicate nb 0
  let mut sizes' : Array Int32 := #[]
  for j in [0:nb] do
    if orders[j]! ≠ 0 then
      sizes' := sizes'.push p.blockSizes[j]!
      newBlock := newBlock.set! j sizes'.size
  if b'.size = k ∧ sizes'.size = nb then
    return solveUnchecked p
  let reBlock (blk : UInt32) : UInt32 := UInt32.ofNat newBlock[blk.toNat - 1]!
  let sol := solveUnchecked
    { p with
      blockSizes := sizes'
      b := b'
      c := p.c.map fun t => { t with block := reBlock t.block }
      a := p.a.map fun t =>
        { t with
          constraint := UInt32.ofNat newRow[t.constraint.toNat - 1]!
          block := reBlock t.block } }
  -- Put the dropped constraints and blocks back.
  let y : FloatArray := Id.run do
    if sol.y.size ≠ b'.size then return sol.y
    let mut y := FloatArray.empty
    for i in [0:k] do
      let r := newRow[i]!
      y := y.push (if r = 0 then 0.0 else sol.y[r - 1]!)
    return y
  let expand (blocks : Array Block) : Array Block := Id.run do
    if blocks.size ≠ sizes'.size then return blocks
    let mut out : Array Block := Array.mkEmpty nb
    for j in [0:nb] do
      let r := newBlock[j]!
      if r = 0 then
        out := out.push
          (if p.blockSizes[j]! < 0 then .diag 0 .empty else .sdp 0 .empty)
      else
        out := out.push (blocks[r - 1]?.getD (.sdp 0 .empty))
    return out
  return { sol with y, X := expand sol.X, Z := expand sol.Z }

end CSDP
