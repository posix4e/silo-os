import Kernel.Direct

/-! # What a lent buffer rules out

`Hw.lend` takes a `@* ByteArray`: the device gets the buffer itself, so nobody else may hold it. Each
definition below breaks that in a different way, and each is refused when it is compiled, which is what
this file checks. The last two are the same code done properly.

A buffer that is still held when it reaches the machine would stop it (`direct-test` shows that with a
false `claim%`); here it does not get that far. -/

open Kernel Kernel.Virtio

/-! Read after the device was given it. -/
/--
error: `Kernel.Virtio.Queue.giveDirect` needs `buffer` unique (`@*`), but in `usedAfterLending` the value passed may have another reference
-/
#guard_msgs in
def usedAfterLending (q : Queue) : BaseIO Nat := do
  let buffer ← Hw.buffer 64
  let _ ← q.giveDirect 0 buffer
  return buffer.size

/-! Lent while the caller still has it. -/
/--
error: `Kernel.Virtio.Queue.giveDirect` needs `buffer` unique (`@*`), but in `lentWhileHeld` the value passed may have another reference
-/
#guard_msgs in
def lentWhileHeld (q : Queue) (buffer : ByteArray) : BaseIO Queue :=
  q.giveDirect 0 buffer

/-! Lent for two entries. -/
/--
error: `Kernel.Virtio.Queue.giveDirect` needs `buffer` unique (`@*`), but in `lentTwice` the value passed may have another reference

Note: `Kernel.Virtio.Queue.giveDirect` is named 2 times in this declaration, and the compiled code does not say which of them this is. The first is shown.
-/
#guard_msgs in
def lentTwice (q : Queue) : BaseIO Queue := do
  let buffer ← Hw.buffer 64
  let q ← q.giveDirect 0 buffer
  q.giveDirect 1 buffer

/-! Kept in a table and lent. -/
/--
error: `Kernel.Virtio.Queue.giveDirect` needs `buffer` unique (`@*`), but in `keptAndLent` the value passed may have another reference
-/
#guard_msgs in
def keptAndLent (q : Queue) (kept : Array ByteArray) : BaseIO (Queue × Array ByteArray) := do
  let buffer ← Hw.buffer 64
  let kept := kept.push buffer
  return (← q.giveDirect 0 buffer, kept)

/-! Written after the device was given it: the packet would change under the device. -/
/--
error: `Kernel.Virtio.Queue.giveDirect` needs `buffer` unique (`@*`), but in `writtenAfterLending` the value passed may have another reference
-/
#guard_msgs in
def writtenAfterLending (q : Queue) : BaseIO (Queue × Nat) := do
  let buffer ← Hw.buffer 64
  let q ← q.giveDirect 0 buffer
  return (q, (buffer.push 1).size)

/-! Done properly: written, lent, and taken back before it is read again. -/
#guard_msgs in
def lentOnce (q : Queue) (packet : Vsock.Packet) : BaseIO Queue := do
  let buffer ← Hw.buffer 8192
  q.giveDirect 0 (packet.encodeInto buffer)

#guard_msgs in
def takenBack (q : Queue) (written : Nat) : BaseIO (Nat × Queue) := do
  let buffer ← q.reclaim 0 written
  let size := buffer.size
  return (size, ← q.offerDirect 0 buffer)

/-! # What a lent region rules out

The same five, with a region (`Kernel/Region.lean`) where the byte array was. Here the check carries more
weight: a byte array that is written while something else holds it is copied first, and a region cannot
be. -/

/-! Read after the device was given it. -/
/--
error: `Kernel.Virtio.Queue.giveRegion` needs `region` unique (`@*`), but in `regionUsedAfterLending` the value passed may have another reference
-/
#guard_msgs in
def regionUsedAfterLending (q : Queue) : BaseIO USize := do
  let region ← DeviceRegion.new 64
  let _ ← q.giveRegion 0 region 64
  return region.size

/-! Lent while the caller still has it. -/
/--
error: `Kernel.Virtio.Queue.giveRegion` needs `region` unique (`@*`), but in `regionLentWhileHeld` the value passed may have another reference
-/
#guard_msgs in
def regionLentWhileHeld (q : Queue) (region : DeviceRegion) : BaseIO Queue :=
  q.giveRegion 0 region 64

/-! Lent for two entries. -/
/--
error: `Kernel.Virtio.Queue.giveRegion` needs `region` unique (`@*`), but in `regionLentTwice` the value passed may have another reference

Note: `Kernel.Virtio.Queue.giveRegion` is named 2 times in this declaration, and the compiled code does not say which of them this is. The first is shown.
-/
#guard_msgs in
def regionLentTwice (q : Queue) : BaseIO Queue := do
  let region ← DeviceRegion.new 64
  let q ← q.giveRegion 0 region 64
  q.giveRegion 1 region 64

/-! Kept in a table and lent. -/
/--
error: `Kernel.Virtio.Queue.giveRegion` needs `region` unique (`@*`), but in `regionKeptAndLent` the value passed may have another reference
-/
#guard_msgs in
def regionKeptAndLent (q : Queue) (kept : Array DeviceRegion) : BaseIO (Queue × Array DeviceRegion) := do
  let region ← DeviceRegion.new 64
  let kept := kept.push region
  return (← q.giveRegion 0 region 64, kept)

/-! Written after the device was given it: the packet would change under the device. -/
/--
error: `Kernel.Virtio.Queue.giveRegion` needs `region` unique (`@*`), but in `regionWrittenAfterLending` the value passed may have another reference
-/
#guard_msgs in
def regionWrittenAfterLending (q : Queue) : BaseIO (Queue × USize) := do
  let region ← DeviceRegion.new 64
  let q ← q.giveRegion 0 region 64
  return (q, (region.set8 0 1).size)

/-! Split in two, and the whole written as well: three writers of the same bytes. -/
/--
error: `Kernel.Region.split` needs `r` unique (`@*`), but in `wholeAfterSplit` the value passed may have another reference
-/
#guard_msgs in
def wholeAfterSplit (r : @* Region) : @* Region × @* Region × @* Region :=
  let (first, rest) := r.split 8
  (first.set8 0 1, rest.set8 0 2, r.set8 0 3)

/-! Written twice from one handle: the second write would not see the first. -/
/--
error: `Kernel.Region.set8` needs `r` unique (`@*`), but in `writtenTwice` the value passed may have another reference

Note: `Kernel.Region.set8` is named 2 times in this declaration, and the compiled code does not say which of them this is. The first is shown. The value passed is `r`.
-/
#guard_msgs in
def writtenTwice (r : @* Region) : @* Region × @* Region :=
  (r.set8 0 1, r.set8 0 2)

/-! Made by hand, from the inside of another: only the machine makes a handle. -/
/--
error: Invalid `⟨...⟩` notation: Constructor for `Kernel.Region` is marked as private
-/
#guard_msgs in
def forged (r : Region) : Region := ⟨r.mark, 64⟩

/-! Made from nothing. -/
/--
error: failed to synthesize instance of type class
  Inhabited Region

Hint: Adding the command `deriving instance Inhabited for Kernel.Region` may allow Lean to derive the missing instance.
-/
#guard_msgs in
def conjured : Region := default

/-! Nor does deriving one work, which the message above suggests. -/
/--
error: failed to generate `Inhabited` instance for `Region`
-/
#guard_msgs in
deriving instance Inhabited for Kernel.Region

/-! Read in place, where a device can change the bytes: there is no function that does it. -/
/--
error: Invalid field `get8`: The environment does not contain `Kernel.DeviceRegion.get8`, so it is not possible to project the field `get8` from an expression
  r
of type `DeviceRegion`
-/
#guard_msgs in
def deviceMemoryRead (r : @& DeviceRegion) : UInt8 := r.get8 0

/-! Done properly: written, lent, and written again only once it is back. -/
#guard_msgs in
def regionLentOnce (q : Queue) (packet : Vsock.Packet) : BaseIO Queue := do
  let region ← DeviceRegion.new 8192
  let region := (packet.header.store region).fill 44 packet.payload packet.payload.size.toUSize
  q.giveRegion 0 region (44 + packet.payload.size)

#guard_msgs in
def regionTakenBack (q : Queue) (packet : Vsock.Packet) : BaseIO Queue := do
  let region ← q.reclaimRegion 0
  q.giveRegion 0 (packet.header.store region) 44

/-! Two halves written apart and put together again. -/
#guard_msgs in
def halves (r : @* Region) : @* Region :=
  let (first, rest) := r.split 8
  (first.set8 0 1).join (rest.set8 0 2)

/-! Read, then written with what was read. -/
#guard_msgs in
def readThenWritten (r : @* Region) : @* Region :=
  let seen := r.get8 0
  r.set8 1 seen

/-! What a device wrote, copied out and read where it cannot be changed. -/
#guard_msgs in
def copiedOut (address : UInt64) (scratch : @* Region) : BaseIO (UInt32 × @* Region) := do
  let scratch ← Hw.copyOut address 44 scratch 0
  return ((Vsock.Header.load scratch).len, scratch)

/-! A driver's state that holds its region: unique as long as the state is. -/
structure Scribe where
  page : @* Region
  lines : Nat

#guard_msgs in
def Scribe.note (s : @* Scribe) (b : UInt8) : @* Scribe :=
  { s with page := s.page.set8 0 b, lines := s.lines + 1 }

/-! # A use that is right and is refused

Not a rule about regions: a gap in the check, kept here so that it is noticed when it closes.

`Region.new` is an action of `BaseIO`. Used in `IO` it goes through a small function that lifts it, and
of three uses of the same action the compiler makes one such function. In `refusedThough` the second use
reaches the check as a call of a function it was only handed, so the check cannot tell what the call
returns and takes the new region to be held by someone else.

The verdict turns on things that have nothing to do with who holds the region. The same lines are
accepted without the `match` in front, with two regions where there are three, with three different
sizes, with an action of `BaseIO` where `told` is, and in `BaseIO` altogether. A byte array from
`Hw.buffer` is refused the same way. It errs on the safe side, and it is why the checks of
`DirectTest.lean` are written in `BaseIO`. -/

@[noinline] def letGo (r : @* Region) : BaseIO Unit :=
  discard <| pure r.size

@[noinline] def told (holds : Bool) : IO Unit :=
  unless holds do IO.eprintln "no"

@[noinline] def toldBase (holds : Bool) : BaseIO Unit :=
  discard <| pure holds

/--
error: `Kernel.Region.set8` needs `r` unique (`@*`), but in `refusedThough` the value passed may have another reference
-/
#guard_msgs in
def refusedThough (args : List String) : IO Unit := do
  match args with
  | ["early"] => return
  | _ => pure ()
  let r ← Region.new 64
  told (r.get8 0 == 1 && r.get8 1 == 2)
  letGo ((← Region.new 64).set8 0 1)
  letGo (← Region.new 64)

#guard_msgs in
def withoutTheMatch : IO Unit := do
  let r ← Region.new 64
  told (r.get8 0 == 1 && r.get8 1 == 2)
  letGo ((← Region.new 64).set8 0 1)
  letGo (← Region.new 64)

#guard_msgs in
def inBaseIO (args : List String) : BaseIO Unit := do
  match args with
  | ["early"] => return
  | _ => pure ()
  let r ← Region.new 64
  toldBase (r.get8 0 == 1 && r.get8 1 == 2)
  letGo ((← Region.new 64).set8 0 1)
  letGo (← Region.new 64)
