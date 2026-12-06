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
