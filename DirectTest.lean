import DirectRig

/-! # A buffer lent to a device: that it carries the same bytes, and what it must survive

`DirectRig.lean` drives a queue four ways. This checks, on a machine made of ordinary memory with the test
as its device (`rt/hosted/machine_direct.c`):

  - that the four ways put the same bytes in front of the device and hand the same packets up;
  - that a device which lies about which buffer it used and how much it wrote gets nothing longer than a
    buffer out of the driver, and does not stop the machine;
  - that a buffer the driver did not give back is replaced;
  - that the machine stops when a buffer reaches it still held by someone else, when it has less room than
    the device was told, and when an entry is lent a second one. The compiler refuses the first of these
    (`DirectCheck.lean`), so it is done here with a `claim%` that is false.

The last three stop the process, so each is run as a process of its own: `direct-test held`, and so on. -/

open Kernel Kernel.Virtio

/-- A source of numbers that is the same on every run. -/
structure Numbers where
  state : UInt64

def Numbers.next (n : Numbers) : Nat × Numbers :=
  let state := n.state * 6364136223846793005 + 1442695040888963407
  ((state >>> 33).toNat, { state })

/-- Numbers a device might report that a driver has to survive. -/
def awkwardNumbers : Array Nat :=
  #[0, 1, 2, 3, 15, 16, 17, 43, 44, 45, 255, 256, 4095, 4096, 8191, 8192, 8193, 65535, 65536, 0x7FFFFFFF, 0xFFFFFFFF]

/-- A payload whose bytes differ from place to place. -/
def payloadOf (size : Nat) : ByteArray := Id.run do
  let mut out := ByteArray.emptyWithCapacity size
  for i in [0:size] do
    out := out.push (i * 7 + size).toUInt8
  return out

/-- What the device sees when `packet` is sent, as a hash of every byte, and whether it was taken. -/
def sentAs (variant : Variant) (packet : Vsock.Packet) (times : Nat) : BaseIO (Option (Array UInt64)) := do
  let some rig ← Rig.start variant | return none
  let mut rig := rig
  let mut seen := #[]
  for _ in [0:times] do
    rig ← rig.send packet
    seen := seen.push (← deviceTransmit rig.transmit.tables rig.transmit.layout.size.toUSize true)
    let (taken, next) ← rig.sent
    rig := next
    unless taken do return none
  return some seen

/-- What is handed up when the device delivers `packet` `times` times: how many came up equal to it. -/
def receivedAs (variant : Variant) (packet : Vsock.Packet) (times : Nat) : BaseIO Nat := do
  let some rig ← Rig.start variant | return 0
  let mut rig := rig
  let mut equal := 0
  let bytes := packet.encode
  for _ in [0:times] do
    unless (← deviceReceive rig.receive.tables rig.receive.layout.size.toUSize bytes true) do return equal
    let (arrived, next) ← rig.take
    rig := next
    if let some got := arrived then
      if got.header == packet.header && got.payload == packet.payload then equal := equal + 1
  return equal

/-- A buffer something else still holds, lent on the strength of a claim that is false. -/
def heldAndLent : BaseIO Nat := do
  let some rig ← Rig.start .direct | return 0
  let buffer ← Hw.buffer 64
  let kept := #[buffer]
  let _ ← rig.transmit.giveDirect 1 (claim% "nobody else holds this buffer" buffer)
  return kept.size + kept[0]!.size

/-- A buffer with room for 16 bytes, offered to a device that was told it may write a whole buffer. -/
def tooSmall : BaseIO Nat := do
  let some rig ← Rig.start .directSend | return 0
  let receive ← rig.receive.offerDirect 0 (← Hw.buffer 16)
  return receive.offered

/-- Two buffers lent for one entry. -/
def twoForOne : BaseIO Nat := do
  let some rig ← Rig.start .directSend | return 0
  let transmit ← rig.transmit.giveDirect 1 (← Hw.buffer 64)
  let transmit ← transmit.giveDirect 1 (← Hw.buffer 64)
  return transmit.offered

def main (args : List String) : IO UInt32 := do
  match args with
  | ["held"] => return (← heldAndLent).toUInt32
  | ["small"] => return (← tooSmall).toUInt32
  | ["twice"] => return (← twoForOne).toUInt32
  | _ => pure ()
  let failures ← IO.mkRef 0
  let check (name : String) (holds : Bool) : IO Unit := do
    unless holds do
      IO.eprintln s!"FAIL {name}"
      failures.modify (· + 1)
  -- The same bytes, whichever way.
  for size in [0, 1, 48, 1024, maxPayload] do
    let packet : Vsock.Packet := { header := header size, payload := payloadOf size }
    let expected ← sentAs .today packet 40
    check s!"{size} bytes: the device takes what is sent today" expected.isSome
    for variant in Variant.all do
      check s!"{size} bytes, {variant.name}: the device sees the bytes it sees today"
        ((← sentAs variant packet 40) == expected)
      check s!"{size} bytes, {variant.name}: every packet delivered is handed up as it was"
        ((← receivedAs variant packet 40) == 40)
  -- A packet longer than a buffer is cut to one, as today.
  let long : Vsock.Packet := { header := header (packetBuffer + 100), payload := payloadOf (packetBuffer + 100) }
  let expected ← sentAs .today long 3
  for variant in Variant.all do
    check s!"too long, {variant.name}: the device sees what it sees today" ((← sentAs variant long 3) == expected)
  -- A buffer that was not given back.
  let packet : Vsock.Packet := { header := header 48, payload := payloadOf 48 }
  let expected ← sentAs .today packet 1
  if let some rig ← Rig.start .direct then
    let lost ← rig.transmit.reclaim 0 0
    check "a buffer taken back is empty and has a buffer's room" (lost.size == 0)
    let rig ← rig.send packet
    let seen ← deviceTransmit rig.transmit.tables rig.transmit.layout.size.toUSize true
    check "a buffer that was not given back is replaced" (some #[seen] == expected)
  else check "the machine starts" false
  -- A device that lies about its receive queue.
  let mut n : Numbers := { state := 0x51105110 }
  let mut handed := 0
  let mut refused := 0
  if let some rig ← Rig.start .direct then
    let mut receive := rig.receive
    let size := receive.layout.size
    for step in [0:20000] do
      let (kind, n1) := n.next
      n := n1
      let (a, n2) := n.next
      n := n2
      let (b, n3) := n.next
      n := n3
      -- Which buffer the device says it used and how much it says it wrote: the truth, or not.
      let slot := if kind % 4 == 0 then awkwardNumbers[a % awkwardNumbers.size]! else a % size
      let length := if kind % 3 == 0 then awkwardNumbers[b % awkwardNumbers.size]! else b % 9000
      Hw.store (receive.tables + (receive.layout.usedSlot receive.taken).toUInt64)
        (Virtq.le (slot % 0x100000000) 4 ++ Virtq.le (length % 0x100000000) 4)
      Hw.store (receive.tables + receive.layout.usedIndex.toUInt64) (Virtq.le ((receive.taken + 1) % 65536) 2)
      let (arrived, next) ← receive.takeTidy?
      receive := next
      let some (slot, written) := arrived
        | do check s!"step {step}: the driver sees the entry the device wrote" false; continue
      check s!"step {step}: what the device wrote is no more than a buffer" (written ≤ packetBuffer)
      if ← receive.lent slot then
        let raw ← receive.reclaim slot written
        check s!"step {step}: the buffer handed up is no longer than a buffer" (raw.size ≤ packetBuffer)
        check s!"step {step}: the buffer handed up holds what the device wrote" (raw.size == written)
        handed := handed + 1
        -- Most of the time the device gets it back; sometimes it is kept, and the entry stays empty.
        if kind % 16 != 7 then receive ← receive.offerDirect slot raw
      else
        refused := refused + 1
        if kind % 2 == 0 then receive ← receive.offerDirect slot (← Hw.buffer packetBuffer.toUSize)
  else check "the machine starts" false
  check "the lying device was handed buffers and was refused some" (handed > 1000 && refused > 100)
  -- What must stop the machine.
  let self := (← IO.appPath).toString
  for (mode, why) in [("held", "while something else still holds it"), ("small", "less room than the device was told"),
      ("twice", "a second buffer for one entry")] do
    let out ← IO.Process.output { cmd := self, args := #[mode] }
    check s!"{mode}: the machine stops" (out.exitCode == 3)
    check s!"{mode}: and says why" ((out.stderr.splitOn why).length > 1)
  let failed ← failures.get
  IO.println s!"direct-test: {handed} buffers handed up by a lying device, {refused} entries it was never lent"
  if failed == 0 then
    IO.println "direct-test: all checks passed"
    return 0
  IO.eprintln s!"direct-test: {failed} checks failed"
  return 1
