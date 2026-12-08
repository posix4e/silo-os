module

public import Kernel.Region
public import Kernel.Virtio
public import Kernel.Vsock

/-! # A buffer handed to a device, not copied to it

An experiment, used by `direct-test` and `direct-bench` only. The drivers do not use it.

`Kernel/Hw.lean` moves bytes in and out of device memory as copies, and hands Lean no pointer. That is
what keeps a driver's mistake away from the heap, and it costs a copy of every packet in each direction.
This file is the other way of doing it, so that the two can be measured side by side:

  - the fields of a queue's tables are read and written as the numbers they are (`Hw.load16`,
    `Hw.store32`, …), not as byte arrays built for the purpose. This needs nothing new: the checks are the
    ones the copies have.
  - a packet is written once, into a buffer that is then lent to the device: `Hw.lend` takes the buffer
    itself, and `Hw.reclaim` gives the same one back when the device is done. No byte is copied.

The second is safe only if nobody else holds the buffer while the device has it, and that is what `@*`
says. `Hw.lend` takes a `@* ByteArray`, so a caller that still holds the buffer, or uses it afterwards,
does not compile (`DirectCheck.lean`). The machine checks it again when the buffer arrives.

A byte array is an object of Lean's heap, which a real device cannot be given. The last part of this
file does the same with a region (`Kernel/Region.lean`): bytes in the memory devices reach, with a handle
that `@*` keeps from being held twice.

What is not built is in `rt/hosted/machine_direct.c` and `rt/hosted/machine_region.c`. -/

@[expose] public section

namespace Kernel.Hw

/-- Two bytes of device memory, little-endian. Stops the machine if they are not inside the arena. -/
@[extern "silo_hw_load16"]
opaque load16 (address : UInt64) : BaseIO UInt16

@[extern "silo_hw_load32"]
opaque load32 (address : UInt64) : BaseIO UInt32

@[extern "silo_hw_store16"]
opaque store16 (address : UInt64) (value : UInt16) : BaseIO Unit

@[extern "silo_hw_store32"]
opaque store32 (address : UInt64) (value : UInt32) : BaseIO Unit

@[extern "silo_hw_store64"]
opaque store64 (address : UInt64) (value : UInt64) : BaseIO Unit

/-- An empty buffer with room for `capacity` bytes, of the kind a device can be lent. -/
@[extern "silo_hw_buffer_new"]
opaque buffer (capacity : USize) : BaseIO (@* ByteArray)

/-- Gives `buffer` up for entry `key` and returns where its bytes are, for a descriptor. The device may
touch `room` bytes there. Stops the machine if the buffer has less room than that, if the entry has a
buffer already, or if anything else still holds the buffer. -/
@[extern "silo_hw_lend"]
opaque lend (key : UInt64) (room : USize) (buffer : @* ByteArray) : BaseIO UInt64

/-- Whether entry `key` has a buffer that was lent and not taken back. -/
@[extern "silo_hw_is_lent"]
opaque isLent (key : UInt64) : BaseIO Bool

/-- The buffer of entry `key`, back, holding its first `written` bytes, or as many as it has room for.
Stops the machine if the entry was lent none. -/
@[extern "silo_hw_reclaim"]
opaque reclaim (key : UInt64) (written : USize) : BaseIO (@* ByteArray)

end Kernel.Hw

namespace Kernel.Vsock

/-- A packet's bytes, added to `out`. With room in `out`, nothing is allocated. -/
def Packet.encodeInto (out : @* ByteArray) (p : Packet) : @* ByteArray :=
  p.header.put out ++ p.payload

/-- The header's 44 bytes, written at the start of `out` a field at a time. -/
def Header.store (out : @* DeviceRegion) (h : Header) : @* DeviceRegion :=
  out
    |>.set64 0 h.srcCid |>.set64 8 h.dstCid
    |>.set32 16 h.srcPort |>.set32 20 h.dstPort
    |>.set32 24 h.len |>.set16 28 h.type |>.set16 30 h.op
    |>.set32 32 h.flags |>.set32 36 h.bufAlloc |>.set32 40 h.fwdCnt

/-- The header at the start of `r`, read a field at a time. Only called with `headerSize ≤ r.size`. -/
def Header.load (r : @& Region) : Header where
  srcCid := r.get64 0
  dstCid := r.get64 8
  srcPort := r.get32 16
  dstPort := r.get32 20
  len := r.get32 24
  type := r.get16 28
  op := r.get16 30
  flags := r.get32 32
  bufAlloc := r.get32 36
  fwdCnt := r.get32 40

/-- What a device wrote at `address`, `written` bytes of it, as a packet. The header is copied into
`scratch` and read there; the payload is copied once, into the bytes that are handed up. So no byte is
read twice, and none is read where the device can still change it. `scratch` needs room for a header. -/
def Packet.copyOut? (address : UInt64) (written : Nat) (scratch : @* Region) :
    BaseIO (Option Packet × @* Region) := do
  if written < headerSize then return (none, scratch)
  let scratch ← Hw.copyOut address headerSize.toUSize scratch 0
  let header := Header.load scratch
  if written - headerSize != header.len.toNat then return (none, scratch)
  let payload ← Hw.load (address + headerSize.toUInt64) (written - headerSize).toUSize
  return (some { header, payload }, scratch)

end Kernel.Vsock

namespace Kernel.Virtio

open Kernel

/-! ## The tables, as numbers -/

/-- `Queue.post`, with the place the device is sent to given: `address`, not the entry's fixed buffer. -/
def Queue.postAt (q : Queue) (slot : Nat) (address : UInt64) (length : Nat) (deviceWrites : Bool) :
    BaseIO Queue := do
  let slot := slot % q.layout.size
  let descriptor := q.tables + (q.layout.descriptors + Virtq.descriptorSize * slot).toUInt64
  Hw.store64 descriptor address
  Hw.store32 (descriptor + 8) length.toUInt32
  Hw.store16 (descriptor + 12) (if deviceWrites then Virtq.flagWrite.toUInt16 else 0)
  Hw.store16 (descriptor + 14) 0
  Hw.store16 (q.tables + (q.layout.availableSlot q.offered).toUInt64) slot.toUInt16
  let offered := (q.offered + 1) % 65536
  Hw.store16 (q.tables + q.layout.availableIndex.toUInt64) offered.toUInt16
  return { q with offered }

/-- `Queue.offer` without a byte array made for each field. -/
def Queue.offerTidy (q : Queue) (slot length : Nat) (deviceWrites : Bool) : BaseIO Queue := do
  let q ← q.postAt slot (q.bufferAddress slot) (min length q.bufferSize) deviceWrites
  q.notify
  return q

/-- `Queue.take?` without a byte array made for each field. -/
def Queue.takeTidy? (q : Queue) : BaseIO (Option (Nat × Nat) × Queue) := do
  let index := (← Hw.load16 (q.tables + q.layout.usedIndex.toUInt64)).toNat
  if index == q.taken then return (none, q)
  let entry := q.tables + (q.layout.usedSlot q.taken).toUInt64
  let slot := (← Hw.load32 entry).toNat % q.layout.size
  let written := min (← Hw.load32 (entry + 4)).toNat q.bufferSize
  return (some (slot, written), { q with taken := (q.taken + 1) % 65536 })

/-- `Queue.give` with one copy, the one into the entry's buffer. A packet longer than the buffer is cut,
as `give` cuts it. -/
def Queue.giveTidy (q : Queue) (slot : Nat) (bytes : @& ByteArray) : BaseIO Queue := do
  if bytes.size ≤ q.bufferSize then
    Hw.store (q.bufferAddress slot) bytes
    q.offerTidy slot bytes.size false
  else
    Hw.store (q.bufferAddress slot) (bytes.extract 0 q.bufferSize)
    q.offerTidy slot q.bufferSize false

/-! ## Buffers that are lent -/

/-- What an entry's buffer is lent under: no two entries of a device's queues share it. -/
def Queue.key (q : Queue) (slot : Nat) : UInt64 :=
  q.index.toUInt64 * maxQueueSize.toUInt64 + (slot % q.layout.size).toUInt64

/-- Lends `buffer` to the device as entry `slot`, for it to read: what is in it, up to a buffer's size. -/
def Queue.giveDirect (q : Queue) (slot : Nat) (buffer : @* ByteArray) : BaseIO Queue := do
  let length := min buffer.size q.bufferSize
  let address ← Hw.lend (q.key slot) length.toUSize buffer
  let q ← q.postAt slot address length false
  q.notify
  return q

/-- Lends `buffer` to the device as entry `slot`, for it to fill. It needs a whole buffer's room. -/
def Queue.offerDirect (q : Queue) (slot : Nat) (buffer : @* ByteArray) : BaseIO Queue := do
  let address ← Hw.lend (q.key slot) q.bufferSize.toUSize buffer
  let q ← q.postAt slot address q.bufferSize true
  q.notify
  return q

/-- Whether entry `slot` has a buffer with the device. A device may name an entry it was never given. -/
def Queue.lent (q : Queue) (slot : Nat) : BaseIO Bool :=
  Hw.isLent (q.key slot)

/-- The buffer of entry `slot`, back from the device, holding the first `written` bytes of it. -/
def Queue.reclaim (q : Queue) (slot written : Nat) : BaseIO (@* ByteArray) :=
  Hw.reclaim (q.key slot) (min written q.bufferSize).toUSize

/-! ## Regions that are lent

The same as a lent buffer, with the bytes in the memory devices reach. A region does not say how much of
it is in use, as a byte array's size does, so the length goes with it. -/

/-- Lends `region` to the device as entry `slot`, for it to read the first `length` bytes, up to a
buffer's size. -/
def Queue.giveRegion (q : Queue) (slot : Nat) (region : @* DeviceRegion) (length : Nat) : BaseIO Queue := do
  let length := min length q.bufferSize
  let address ← region.lend (q.key slot) length.toUSize
  let q ← q.postAt slot address length false
  q.notify
  return q

/-- Whether entry `slot` has a region with the device, or resting with it. -/
def Queue.lentRegion (q : Queue) (slot : Nat) : BaseIO Bool :=
  DeviceRegion.isLent (q.key slot)

/-- The region of entry `slot`, back from the device. -/
def Queue.reclaimRegion (q : Queue) (slot : Nat) : BaseIO (@* DeviceRegion) :=
  DeviceRegion.reclaim (q.key slot)

end Kernel.Virtio
