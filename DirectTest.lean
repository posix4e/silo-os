import DirectRig

/-! # A buffer lent to a device: that it carries the same bytes, and what it must survive

`DirectRig.lean` drives a queue five ways. This checks, on a machine made of ordinary memory with the test
as its device (`rt/hosted/machine_direct.c`):

  - that the five ways put the same bytes in front of the device and hand the same packets up;
  - that a device which lies about which buffer it used and how much it wrote gets nothing longer than a
    buffer out of the driver, and does not stop the machine;
  - that a buffer the driver did not give back is replaced;
  - that the machine stops when a buffer reaches it still held by someone else, when it has less room than
    the device was told, and when an entry is lent a second one. The compiler refuses the first of these
    (`DirectCheck.lean`), so it is done here with a `claim%` that is false.

And of memory that is not in Lean's heap (`Kernel/Region.lean`, `rt/hosted/machine_region.c`):

  - that a region reads back what was written to it, and that one split in two and joined is the region
    it was;
  - that a lent region lies in the memory devices reach, which a lent byte array does not;
  - that a region gives its bytes back, wiped, when it is released, dropped, or the machine starts again;
  - that a device which lies about what it wrote gets nothing longer than a buffer handed up, with the
    copies `region` makes;
  - that the machine stops when a region is written or read past its end, lent while something else holds
    it, lent with less room than the device was told, taken back twice, joined to one that is not its
    neighbour, asked for when every buffer is held, or still held when the machine starts again.

Whatever stops the machine stops the process, so each is run as a process of its own: `direct-test held`,
and so on. -/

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

/-! ## Regions -/

/-- Takes a region and does nothing with it: the handle is dropped, not released. -/
@[noinline] def forget (r : @* Region) : BaseIO Unit :=
  discard <| pure r.size

/-- A driver's state that holds its region itself, and writes it in place. -/
structure Scribe where
  page : @* Region
  lines : Nat

def Scribe.note (s : @* Scribe) (b : UInt8) : @* Scribe :=
  { s with page := s.page.set8 s.lines.toUSize b, lines := s.lines + 1 }

/-- A region something else still holds, lent on the strength of a claim that is false. -/
def regionHeldAndLent : BaseIO Nat := do
  let some rig ← Rig.start .region | return 0
  let region ← DeviceRegion.new 64
  let kept := #[region]
  let _ ← rig.transmit.giveRegion 1 (claim% "nobody else holds this region" region) 64
  return kept.size

/-- A region something else still holds, written on the strength of a claim that is false. -/
def regionHeldAndWritten : BaseIO Nat := do
  let r ← Region.new 16
  let kept := #[r]
  let r := (claim% "nobody else holds this region" r).set8 0 1
  return kept.size + r.size.toNat

/-- The same for a region that is given back, split, joined to another, or put away. -/
def regionHeldAnd (what : String) : BaseIO Nat := do
  let r ← Region.new 16
  let kept := #[r]
  let r := claim% "nobody else holds this region" r
  match what with
  | "released" => r.release
  | "split" => let (first, rest) := r.split 8; first.release; rest.release
  | "joined" => ((← Region.new 16).join r).release
  | _ => r.putAway 1
  return kept.size

/-- A second region lent for one entry. -/
def regionTwoForOne : BaseIO Nat := do
  let some rig ← Rig.start .region | return 0
  let transmit ← rig.transmit.giveRegion 1 (← DeviceRegion.new 64) 64
  let transmit ← transmit.giveRegion 1 (← DeviceRegion.new 64) 64
  return transmit.offered

/-- A region put away where one already is, and one taken out twice. -/
def regionPutAwayTwice : BaseIO Nat := do
  (← Region.new 8).putAway 1
  (← Region.new 8).putAway 1
  return 0

def regionTakenOutTwice : BaseIO Nat := do
  (← Region.new 8).putAway 1
  let first ← Region.takeOut 1
  let second ← Region.takeOut 1
  return (first.size + second.size).toNat

/-- A region larger than a buffer. -/
def regionTooLarge : BaseIO Nat := do
  return (← Region.new (Region.most + 1).toUSize).size.toNat

/-- One region cut into more pieces than the machine keeps count of. They are kept in an array, which
is allowed: what is given up is writing them. -/
def regionsTooMany : BaseIO Nat := do
  let mut kept : Array Region := #[]
  let mut r ← Region.new 256
  for _ in [0:200] do
    let (first, rest) := r.split 1
    kept := kept.push first
    r := rest
  return kept.size + r.size.toNat

/-- More bytes asked of a byte array than it has. -/
def regionOverfilled : BaseIO Nat := do
  let r ← Region.new 64
  return (r.fill 0 (payloadOf 8) 9).size.toNat

/-- What a device wrote, copied to a region with no room for it. -/
def copiedOutPast : BaseIO Nat := do
  let some rig ← Rig.start .region | return 0
  let scratch ← Hw.copyOut (rig.receive.bufferAddress 0) 44 (← Region.new 16) 0
  return scratch.size.toNat

/-- A number written across the end of a region. -/
def regionWrittenPast : BaseIO Nat := do
  let r ← Region.new 16
  return (r.set32 14 1).size.toNat

/-- A region of 16 bytes split after its seventeenth. -/
def regionSplitPast : BaseIO Nat := do
  let (first, rest) := (← Region.new 16).split 17
  return (first.size + rest.size).toNat

/-- A byte read from just past the end of a region. -/
def regionReadPast : BaseIO Nat := do
  let r ← Region.new 16
  return (r.get8 16).toNat

/-- A region of 16 bytes, lent to a device that is told it may read 64. -/
def regionTooShort : BaseIO Nat := do
  let some rig ← Rig.start .region | return 0
  let transmit ← rig.transmit.giveRegion 1 (← DeviceRegion.new 16) 64
  return transmit.offered

/-- A region taken back from the device twice. -/
def regionTakenBackTwice : BaseIO Nat := do
  let some rig ← Rig.start .region | return 0
  let first ← rig.transmit.reclaimRegion 0
  let second ← rig.transmit.reclaimRegion 0
  return (first.size + second.size).toNat

/-- Two regions joined that were never one. -/
def regionsApart : BaseIO Nat := do
  let first ← Region.new 8
  let second ← Region.new 8
  return (first.join second).size.toNat

/-- More regions than there are buffers. -/
def regionsRunOut : BaseIO Nat := do
  machineReset
  for key in [0:40] do
    discard <| DeviceRegion.lend key.toUInt64 0 (← DeviceRegion.new 16)
  return 0

/-- A region held while the machine is started again. -/
def regionAcrossMachines : BaseIO Nat := do
  let r ← Region.new 8
  machineReset
  return r.size.toNat

/-- A check, and whether it held. -/
abbrev Results := Array (String × Bool)

/-! The checks below are functions in `BaseIO` that say what held, and `main` reports it. They were
written so when the uniqueness check did not always see through a function lifted from `BaseIO` into
`IO` (`DirectCheck.lean`, the last section). It does now, and they could as well be in `IO`. -/

/-- That a region reads back what was written to it, that one split in two and joined is the region it
was, and that it gives its bytes back, wiped, however it goes. -/
def regionChecks : BaseIO Results := do
  let mut results : Results := #[]
  machineReset
  results := results.push ("a new machine holds no region", (← regionsOut) == 0)
  let r ← Region.new 64
  results := results.push ("a new region has the size asked for and is all zero",
    r.size == 64 && (List.range 8).all fun i => r.get64 (8 * i).toUSize == 0)
  let r := r.set8 0 0x11 |>.set16 1 0x2233 |>.set32 3 0x44556677 |>.set64 7 0x8899AABBCCDDEEFF
  results := results.push ("numbers are written little-endian, wherever they start",
    r.extract 0 15 == ⟨#[0x11, 0x33, 0x22, 0x77, 0x66, 0x55, 0x44, 0xFF, 0xEE, 0xDD, 0xCC, 0xBB, 0xAA, 0x99, 0x88]⟩)
  results := results.push ("and read back as they were written",
    r.get8 0 == 0x11 && r.get16 1 == 0x2233 && r.get32 3 == 0x44556677 && r.get64 7 == 0x8899AABBCCDDEEFF)
  let r := r.set64 56 0x0102030405060708 |>.fill 20 (payloadOf 300) 30
  results := results.push ("the last bytes can be written, and bytes copied in",
    r.get8 63 == 0x01 && r.get16 62 == 0x0102 && r.extract 20 30 == (payloadOf 300).extract 0 30)
  let whole ← Region.new Region.most.toUSize
  results := results.push ("a region as long as a buffer can be made, and its last byte written",
    whole.size == Region.most.toUSize && (whole.set8 (Region.most - 1).toUSize 7).get8 (Region.most - 1).toUSize == 7)
  -- One region as two, and two as one.
  let (first, rest) := r.split 16
  results := results.push ("a region split in two is two regions of the sizes asked for",
    first.size == 16 && rest.size == 48 && (← regionsOut) == 2)
  results := results.push ("each half holds its part of what was written", first.get8 0 == 0x11 && rest.get8 47 == 0x01)
  let first := first.set8 15 0x77
  let rest := rest.set8 0 0x99
  let r := first.join rest
  results := results.push ("joined, they are the region they were, with what each half was given",
    r.size == 64 && r.get8 0 == 0x11 && r.get8 15 == 0x77 && r.get8 16 == 0x99 && r.get8 63 == 0x01
      && (← regionsOut) == 1)
  -- A region gives its bytes back.
  r.release
  results := results.push ("a region released is no longer out", (← regionsOut) == 0)
  let again ← Region.new 64
  results := results.push ("and its bytes come back wiped", (List.range 8).all fun i => again.get64 (8 * i).toUSize == 0)
  forget (again.set64 0 0xFFFFFFFFFFFFFFFF)
  results := results.push ("a region dropped is no longer out either", (← regionsOut) == 0)
  let (first, rest) := (← Region.new 64).split 32
  forget (first.set8 0 0xEE)
  results := results.push ("half of a region dropped leaves the other half out", (← regionsOut) == 1 && rest.size == 32)
  forget rest
  let again ← Region.new 64
  results := results.push ("and the buffer comes back, wiped, when both halves are gone",
    (← regionsOut) == 1 && again.get8 0 == 0)
  again.release
  -- More regions, one after another, than the pool has buffers.
  for round in [0:100] do
    let r ← Region.new 64
    let r := r.set8 0 round.toUInt8
    if round % 2 == 0 then r.release else forget r
  results := results.push ("a hundred regions made and given back leave none out", (← regionsOut) == 0)
  -- A driver's state may hold its region itself, if the state has one holder.
  let mut scribe : Scribe := { page := ← Region.new 8, lines := 0 }
  for b in [0x41, 0x42, 0x43] do
    scribe := scribe.note b
  results := results.push ("a region held in a structure is written in place",
    scribe.lines == 3 && scribe.page.extract 0 4 == ⟨#[0x41, 0x42, 0x43, 0]⟩ && (← regionsOut) == 1)
  return results

/-- That a lent region lies in the memory devices reach, and that one which was not given back is
replaced. `expected` is what the device sees when `packet` is sent as it is today. -/
def regionLendingChecks (packet : Vsock.Packet) (expected : Option (Array UInt64)) : BaseIO Results := do
  let some rig ← Rig.start .region | return #[("the machine starts", false)]
  let mut results : Results := #[]
  results := results.push ("a machine driven with regions starts with two: one to send from, one to read headers in",
    (← regionsOut) == 2)
  let region ← DeviceRegion.new 64
  let address ← DeviceRegion.lend (rig.transmit.key 1) 64 (region.set32 0 0xDEADBEEF |>.set16 4 0x1234)
  -- `Hw.load` stops the machine if `address` is not memory shared with devices.
  results := results.push ("a lent region is in the memory devices reach, and holds what was written",
    (← Hw.load address 6) == ⟨#[0xEF, 0xBE, 0xAD, 0xDE, 0x34, 0x12]⟩)
  let scratch ← Hw.copyOut (address + 1) 5 (← Region.new 16) 10
  results := results.push ("what is copied out of device memory lands where it was sent, and nowhere else",
    scratch.extract 9 7 == ⟨#[0, 0xBE, 0xAD, 0xDE, 0x34, 0x12, 0]⟩)
  scratch.release
  let region ← DeviceRegion.reclaim (rig.transmit.key 1)
  results := results.push ("taken back, it is as long as it was", region.size == 64)
  region.release
  -- A length longer than a buffer is cut to one, as `give` cuts it.
  let transmit ← rig.transmit.giveRegion 2 (← DeviceRegion.new packetBuffer.toUSize) (packetBuffer + 100)
  let descriptor := transmit.tables + (transmit.layout.descriptors + Virtq.descriptorSize * 2).toUInt64
  results := results.push ("a region given with more than a buffer's length is given as a buffer",
    (← Hw.load32 (descriptor + 8)) == packetBuffer.toUInt32)
  let lost ← rig.transmit.reclaimRegion 0
  results := results.push ("a region taken back is a whole buffer", lost.size == packetBuffer.toUSize)
  let rig ← rig.send packet
  let seen ← deviceTransmit rig.transmit.tables rig.transmit.layout.size.toUSize true
  results := results.push ("a region that was not given back is replaced", some #[seen] == expected)
  -- Packets go out and come in through the two regions the machine has: no handle is made for one.
  let made ← regionsMade
  let mut rig := rig
  for _ in [0:40] do
    rig := (← (← rig.send packet).sent).2
    discard <| deviceTransmit rig.transmit.tables rig.transmit.layout.size.toUSize false
    discard <| deviceReceive rig.receive.tables rig.receive.layout.size.toUSize packet.encode true
    rig := (← rig.take).2
  results := results.push ("forty packets out and forty in make no new handle", (← regionsMade) == made)
  return results

/-- A device that lies about its receive queue, with the copies `region` makes. How many times what was
handed up was longer than a buffer holds or than its header says, how many packets were handed up, and how
many were dropped. -/
def regionLiar (packet : Vsock.Packet) : BaseIO (Nat × Nat × Nat) := do
  let some rig ← Rig.start .region | return (1, 0, 0)
  let mut rig := rig
  let mut n : Numbers := { state := 0x0BADC0DE }
  let mut wrong := 0
  let mut handedUp := 0
  let mut dropped := 0
  let size := rig.receive.layout.size
  -- Every buffer holds `packet`, delivered as it should be.
  for _ in [0:size] do
    discard <| deviceReceive rig.receive.tables size.toUSize packet.encode true
    let (arrived, next) ← rig.take
    rig := next
    unless arrived.isSome do wrong := wrong + 1
  for _ in [0:20000] do
    let (kind, n1) := n.next
    n := n1
    let (a, n2) := n.next
    n := n2
    let (b, n3) := n.next
    n := n3
    -- Which buffer the device says it used and how much it says it wrote: an awkward number, the length
    -- of the packet that is there, or any number.
    let slot := if kind % 4 == 0 then awkwardNumbers[a % awkwardNumbers.size]! else a % size
    let length := if kind % 3 == 0 then awkwardNumbers[b % awkwardNumbers.size]!
      else if kind % 3 == 1 then Vsock.headerSize + packet.payload.size else b % 9000
    let receive := rig.receive
    -- Now and then the header in the buffer agrees with the lie, or is that of a packet with nothing
    -- in it, which a length shorter than a header must not be taken for.
    if kind % 5 == 2 && length ≥ Vsock.headerSize then
      Hw.store (receive.bufferAddress slot) (header (min length packetBuffer - Vsock.headerSize)).encode
    if kind % 5 == 3 then
      Hw.store (receive.bufferAddress slot) (header 0).encode
    Hw.store (receive.tables + (receive.layout.usedSlot receive.taken).toUInt64)
      (Virtq.le (slot % 0x100000000) 4 ++ Virtq.le (length % 0x100000000) 4)
    Hw.store (receive.tables + receive.layout.usedIndex.toUInt64) (Virtq.le ((receive.taken + 1) % 65536) 2)
    let (arrived, next) ← rig.take
    rig := next
    match arrived with
    | some got =>
      -- What is handed up is what the device said it wrote, cut to a buffer, and a whole header of it.
      let written := min length packetBuffer
      unless written ≥ Vsock.headerSize && got.payload.size == written - Vsock.headerSize
          && got.payload.size == got.header.len.toNat do
        wrong := wrong + 1
      handedUp := handedUp + 1
    | none => dropped := dropped + 1
  -- The device changed how many regions there are by none.
  unless (← regionsOut) == 2 do wrong := wrong + 1
  return (wrong, handedUp, dropped)

/-- A lent byte array is an object of Lean's heap: where the device is sent is not memory it shares. -/
def bufferOutsideDeviceMemory : BaseIO Nat := do
  let some rig ← Rig.start .direct | return 0
  let address ← Hw.lend (rig.transmit.key 1) 4 (← Hw.buffer 64)
  return (← Hw.load address 4).size

def main (args : List String) : IO UInt32 := do
  match args with
  | ["held"] => return (← heldAndLent).toUInt32
  | ["small"] => return (← tooSmall).toUInt32
  | ["twice"] => return (← twoForOne).toUInt32
  | ["region-held"] => return (← regionHeldAndLent).toUInt32
  | ["region-written-held"] => return (← regionHeldAndWritten).toUInt32
  | ["region-released-held"] => return (← regionHeldAnd "released").toUInt32
  | ["region-split-held"] => return (← regionHeldAnd "split").toUInt32
  | ["region-joined-held"] => return (← regionHeldAnd "joined").toUInt32
  | ["region-put-away-held"] => return (← regionHeldAnd "put away").toUInt32
  | ["region-two-for-one"] => return (← regionTwoForOne).toUInt32
  | ["region-put-away-twice"] => return (← regionPutAwayTwice).toUInt32
  | ["region-taken-out-twice"] => return (← regionTakenOutTwice).toUInt32
  | ["region-too-large"] => return (← regionTooLarge).toUInt32
  | ["region-many"] => return (← regionsTooMany).toUInt32
  | ["region-overfilled"] => return (← regionOverfilled).toUInt32
  | ["region-copied-past"] => return (← copiedOutPast).toUInt32
  | ["region-written-past"] => return (← regionWrittenPast).toUInt32
  | ["region-read-past"] => return (← regionReadPast).toUInt32
  | ["region-split-past"] => return (← regionSplitPast).toUInt32
  | ["region-short"] => return (← regionTooShort).toUInt32
  | ["region-twice"] => return (← regionTakenBackTwice).toUInt32
  | ["region-apart"] => return (← regionsApart).toUInt32
  | ["region-none"] => return (← regionsRunOut).toUInt32
  | ["region-kept"] => return (← regionAcrossMachines).toUInt32
  | ["buffer-outside"] => return (← bufferOutsideDeviceMemory).toUInt32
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
  -- Memory that is not in Lean's heap.
  for (name, holds) in ← regionChecks do check name holds
  for (name, holds) in ← regionLendingChecks packet expected do check name holds
  let (wrong, handedUp, dropped) ← regionLiar packet
  check "nothing a lying device says takes a packet copied out past a buffer" (wrong == 0)
  check "the lying device had packets handed up and had some dropped" (handedUp > 1000 && dropped > 1000)
  machineReset
  check "a machine started again holds no region" ((← regionsOut) == 0)
  -- What must stop the machine.
  let self := (← IO.appPath).toString
  for (mode, why) in [("held", "while something else still holds it"), ("small", "less room than the device was told"),
      ("twice", "a second buffer for one entry"),
      ("region-held", "a region was lent to a device while something else still holds it"),
      ("region-written-held", "a region was written while something else holds it"),
      ("region-released-held", "a region was given back while something else holds it"),
      ("region-split-held", "a region was split while something else holds it"),
      ("region-joined-held", "a region was joined to another while something else holds it"),
      ("region-put-away-held", "a region was put away while something else holds it"),
      ("region-two-for-one", "a device was lent a second region for one entry"),
      ("region-put-away-twice", "a region was put away where one already is"),
      ("region-taken-out-twice", "a region was taken out that was not put away"),
      ("region-too-large", "a region was asked for that is larger than a buffer"),
      ("region-many", "more regions are held than the machine keeps count of"),
      ("region-overfilled", "a region was filled with more bytes than it was given"),
      ("region-copied-past", "a region was written past its end"),
      ("region-written-past", "a region was written past its end"),
      ("region-read-past", "a region was read past its end"),
      ("region-split-past", "a region was split past its end"),
      ("region-short", "a region was lent to a device with less room than the device was told"),
      ("region-twice", "a region was taken back for an entry that was lent none"),
      ("region-apart", "two regions were joined that do not lie end to end"),
      ("region-none", "every buffer shared with devices is held"),
      ("region-kept", "the machine was started again while a region was still held"),
      ("buffer-outside", "a driver reached for memory outside what it shares with devices")] do
    let out ← IO.Process.output { cmd := self, args := #[mode] }
    check s!"{mode}: the machine stops" (out.exitCode == 3)
    check s!"{mode}: and says why" ((out.stderr.splitOn why).length > 1)
  let failed ← failures.get
  IO.println s!"direct-test: {handed} buffers handed up by a lying device, {refused} entries it was never lent"
  IO.println s!"direct-test: {handedUp} packets copied out for a lying device, {dropped} dropped"
  if failed == 0 then
    IO.println "direct-test: all checks passed"
    return 0
  IO.eprintln s!"direct-test: {failed} checks failed"
  return 1
