import Demo

/-! # What the request path costs

Times the frame decoder on the shapes a connection really sees, on the machine it is run on. The
numbers are for comparing one build with another on the same machine; they are printed, never
checked, because a shared CI machine's clock proves nothing. What is checked is that every run
decoded what it was given, so the benchmark cannot quietly measure a decoder that stopped working.

The second half measures the same bytes through a decoder whose buffer somebody else also holds.
That is what `@*` on `Decoder.pending` rules out: each piece that arrives then copies everything
that arrived before it. -/

open Demo Demo.Wire

def filled (n : Nat) (b : UInt8) : ByteArray := ⟨Array.replicate n b⟩

/-- `b` in `pieces` nearly equal parts. -/
def inPieces (b : ByteArray) (pieces : Nat) : Array ByteArray := Id.run do
  let step := (b.size + pieces - 1) / pieces
  let mut out := #[]
  let mut pos := 0
  while pos < b.size do
    out := out.push (b.extract pos (min b.size (pos + step)))
    pos := pos + step
  return out

/-- Feeds the chunks from `i` on; the total size of the payloads that came out. Written as a
recursion, not a `for` loop: the loop would return early on a fault, and a loop that does carries
the decoder two levels down inside its state, where the checker follows a `@*` value one level into
a result. -/
def decodeFrom (chunks : @& Array ByteArray) (i : Nat) (decoder : @* Decoder) (total : Nat) : Nat :=
  if h : i < chunks.size then
    match decoder.feed chunks[i] with
    | .fault _ => 0
    | .frames next payloads => decodeFrom chunks (i + 1) next (payloads.foldl (· + ·.size) total)
  else total

/-- Feeds every chunk to a fresh decoder. -/
@[noinline] def decode (chunks : @& Array ByteArray) : Nat := decodeFrom chunks 0 Decoder.fresh 0

/-- The same accumulation with the buffer held twice: `seen` keeps the buffer as it was before each
piece, the way a table of connections did before the contract (silo-os#3). Returns the size reached. -/
@[noinline] def accumulateHeld (chunks : @& Array ByteArray) : Nat := Id.run do
  let mut pending := ByteArray.emptyWithCapacity 0
  let mut seen := pending
  for chunk in chunks do
    seen := pending
    pending := pending ++ chunk
  -- `seen` is used so that the second reference is really kept until the end.
  return pending.size + (seen.size - seen.size)

/-- The same accumulation with the buffer held once. -/
@[noinline] def accumulateOwned (chunks : @& Array ByteArray) : Nat := Id.run do
  let mut pending := ByteArray.emptyWithCapacity 0
  for chunk in chunks do
    pending := pending ++ chunk
  return pending.size

/-- Runs `f` `rounds` times; microseconds per round, and whether every round returned `expected`. -/
def time (rounds : Nat) (expected : Nat) (f : Unit → Nat) : IO (Float × Bool) := do
  let mut ok := true
  let start ← IO.monoNanosNow
  for _ in [0:rounds] do
    if f () != expected then ok := false
  let stop ← IO.monoNanosNow
  return ((stop - start).toFloat / rounds.toFloat / 1000.0, ok)

def main (args : List String) : IO UInt32 := do
  let rounds := (args.head?.bind String.toNat?).getD 2000
  let big := filled maxPayload 0xAB
  let small := filled 48 0x11
  let manySmall := (List.replicate 256 (frame small)).foldl (· ++ ·) ByteArray.empty
  let cases : List (String × Array ByteArray × Nat) := [
    ("one 64 KiB frame, in one piece", #[frame big], maxPayload),
    ("one 64 KiB frame, in 17 pieces", inPieces (frame big) 17, maxPayload),
    ("one 64 KiB frame, in 64 pieces", inPieces (frame big) 64, maxPayload),
    ("256 frames of 48 bytes, in one piece", #[manySmall], 256 * 48),
    ("256 frames of 48 bytes, in 64 pieces", inPieces manySmall 64, 256 * 48)]
  let mut failed := false
  IO.println s!"decoder, {rounds} rounds each, microseconds per round"
  for (name, chunks, expected) in cases do
    let (us, ok) ← time rounds expected fun _ => decode chunks
    unless ok do failed := true
    IO.println s!"  {us}  {name}{if ok then "" else "  WRONG RESULT"}"
  IO.println "the buffer alone, 64 KiB in 17 pieces"
  let pieces := inPieces (frame big) 17
  let (owned, ok₁) ← time rounds (maxPayload + 4) fun _ => accumulateOwned pieces
  let (held, ok₂) ← time rounds (maxPayload + 4) fun _ => accumulateHeld pieces
  unless ok₁ && ok₂ do failed := true
  IO.println s!"  {owned}  held once"
  IO.println s!"  {held}  held twice (each piece copies what came before)"
  if failed then
    IO.eprintln "bench: a run decoded something other than what it was given"
    return 1
  return 0
