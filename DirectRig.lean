import Kernel.Direct

/-! # One packet out and one packet in, five ways

What `direct-test` and `direct-bench` share: a machine with one device and two queues, a device that takes
what is sent and delivers what it is given (`rt/hosted/machine_direct.c`), and the same step of a driver
written five ways.

  - `today`: `Queue.give`, `Queue.take?`, `Queue.read` and `Queue.offer` as the drivers use them.
  - `tidy`: the same copies in and out of device memory, without the byte arrays built to read and write
    each field of the tables, and without the extra copy `give` makes. It needs nothing new.
  - `directSend`: `tidy`, and a packet is written once into a buffer that is lent to the device.
  - `direct`: `directSend`, and what the device filled comes back as the buffer itself.
  - `region`: `tidy`, with memory that is not in Lean's heap (`Kernel/Region.lean`). A packet is written
    once into a region of the memory devices reach, its header a field at a time, and the region is lent.
    What the device filled is copied out once: the header into a region of the machine's own, where it
    is read a field at a time, and the payload into the bytes handed up.

`tidy` is what the other three have to be compared with. The difference between `today` and `tidy` is
owed to nothing but care.

`direct` lends an object of Lean's heap, which a real device could not be given, and reads what a device
wrote where the device can still change it. `region` does neither. -/

open Kernel Kernel.Virtio

inductive Variant where
  | today | tidy | directSend | direct | region
  deriving BEq, Repr, Inhabited

def Variant.all : List Variant := [.today, .tidy, .directSend, .direct, .region]

def Variant.name : Variant → String
  | .today => "today"
  | .tidy => "tidy"
  | .directSend => "direct-send"
  | .direct => "direct"
  | .region => "region"

def Variant.named? (name : String) : Option Variant :=
  Variant.all.find? (·.name == name)

@[extern "silo_machine_region_reset"]
opaque machineReset : BaseIO Unit

/-- The device takes everything offered on a queue it reads; a number made from what it took, from every
byte if `whole`. -/
@[extern "silo_device_transmit"]
opaque deviceTransmit (tables : UInt64) (size : USize) (whole : Bool) : BaseIO UInt64

/-- The device puts `packet` into the next buffer offered on a queue it writes. `false` if none is. -/
@[extern "silo_device_receive"]
opaque deviceReceive (tables : UInt64) (size : USize) (packet : @& ByteArray) (fill : Bool) : BaseIO Bool

/-- The size of a buffer, as the socket driver has it. -/
def packetBuffer : Nat := 8192

/-- The largest payload a packet in one buffer carries. -/
def maxPayload : Nat := packetBuffer - Vsock.headerSize

/-- Where the region a header is read in rests between two packets (`Region.putAway`). -/
def headerPlace : UInt64 := 0

structure Rig where
  variant : Variant
  receive : Queue
  transmit : Queue
  deriving Inhabited

/-- A new machine, its device's two queues, and every receive buffer with the device. -/
def Rig.start (variant : Variant) : BaseIO (Option Rig) := do
  machineReset
  let window := (← Hw.windows)[0]!
  let device : Device := { base := window.base, id := idSocket }
  Hw.write32 (window.base + regQueueNumMax) 16
  let some receive ← Queue.create device 0 packetBuffer | return none
  let some transmit ← Queue.create device 1 packetBuffer | return none
  let mut receive := receive
  for slot in [0:receive.layout.size] do
    match variant with
    | .today => receive ← receive.offer slot packetBuffer true
    | .tidy | .directSend | .region => receive ← receive.offerTidy slot packetBuffer true
    | .direct => receive ← receive.offerDirect slot (← Hw.buffer packetBuffer.toUSize)
  -- A buffer that is not with the device rests with its entry: a packet is written into it when there
  -- is one to send.
  if variant == .directSend || variant == .direct then
    discard <| Hw.lend (transmit.key 0) 0 (← Hw.buffer packetBuffer.toUSize)
  -- So does a region, and the one a header is read in is put away: a `Rig` is passed about and kept,
  -- so it cannot itself hold what must have one holder.
  if variant == .region then
    discard <| DeviceRegion.lend (transmit.key 0) 0 (← DeviceRegion.new packetBuffer.toUSize)
    Region.putAway headerPlace (← Region.new Vsock.headerSize.toUSize)
  return some { variant, receive, transmit }

/-- Hands the device one packet. -/
def Rig.send (r : Rig) (packet : Vsock.Packet) : BaseIO Rig := do
  match r.variant with
  | .today => return { r with transmit := ← r.transmit.give 0 packet.encode }
  | .tidy => return { r with transmit := ← r.transmit.giveTidy 0 packet.encode }
  | .directSend | .direct =>
    -- The entry's buffer, emptied; a new one if the last was not given back.
    let buffer ← if (← r.transmit.lent 0) then r.transmit.reclaim 0 0 else Hw.buffer packetBuffer.toUSize
    return { r with transmit := ← r.transmit.giveDirect 0 (packet.encodeInto buffer) }
  | .region =>
    -- The entry's region; a new one if the last was not given back.
    let region ← if (← r.transmit.lentRegion 0) then r.transmit.reclaimRegion 0
      else DeviceRegion.new packetBuffer.toUSize
    -- A packet longer than a buffer is cut to one, as `give` cuts it.
    let length := min (Vsock.headerSize + packet.payload.size) packetBuffer
    let region := (packet.header.store region).fill Vsock.headerSize.toUSize packet.payload
      (length - Vsock.headerSize).toUSize
    return { r with transmit := ← r.transmit.giveRegion 0 region length }

/-- Whether the device has taken what was sent. -/
def Rig.sent (r : Rig) : BaseIO (Bool × Rig) := do
  let (done, transmit) ← if r.variant == .today then r.transmit.take? else r.transmit.takeTidy?
  return (done.isSome, { r with transmit })

/-- Takes one packet from the device, if one is waiting, and gives the device its buffer back. `none` also
for what is not a packet. -/
def Rig.take (r : Rig) : BaseIO (Option Vsock.Packet × Rig) := do
  match r.variant with
  | .today =>
    let (arrived, receive) ← r.receive.take?
    let some (slot, written) := arrived | return (none, { r with receive })
    let raw ← receive.read slot written
    let receive ← receive.offer slot packetBuffer true
    return (Vsock.Packet.decode? raw, { r with receive })
  | .tidy | .directSend =>
    let (arrived, receive) ← r.receive.takeTidy?
    let some (slot, written) := arrived | return (none, { r with receive })
    let raw ← Hw.load (receive.bufferAddress slot) written.toUSize
    let receive ← receive.offerTidy slot packetBuffer true
    return (Vsock.Packet.decode? raw, { r with receive })
  | .direct =>
    let (arrived, receive) ← r.receive.takeTidy?
    let some (slot, written) := arrived | return (none, { r with receive })
    -- The device may name an entry it was not given.
    unless (← receive.lent slot) do return (none, { r with receive })
    let raw ← receive.reclaim slot written
    let packet := Vsock.Packet.decode? raw
    let receive ← receive.offerDirect slot raw
    return (packet, { r with receive })
  | .region =>
    let (arrived, receive) ← r.receive.takeTidy?
    let some (slot, written) := arrived | return (none, { r with receive })
    let (packet, scratch) ← Vsock.Packet.copyOut? (receive.bufferAddress slot) written
      (← Region.takeOut headerPlace)
    Region.putAway headerPlace scratch
    let receive ← receive.offerTidy slot packetBuffer true
    return (packet, { r with receive })

def filled (n : Nat) (b : UInt8) : ByteArray := ⟨Array.replicate n b⟩

/-- A header as a connection in use has them. -/
def header (payload : Nat) : Vsock.Header :=
  { srcCid := 18, dstCid := 3, srcPort := 5005, dstPort := 1027, len := payload.toUInt32,
    type := Vsock.typeStream, op := Vsock.opRw, flags := 0, bufAlloc := 65536, fwdCnt := 4096 }
