module

public import Kernel.Hw

/-! # Memory that is not in Lean's heap

An experiment, used by `direct-test` and `direct-bench` only. The drivers do not use it.

`Kernel/Direct.lean` lends a device a byte array. A byte array is an object of Lean's heap: its bytes
follow a header, wherever the allocator put them. A device can only be given memory that is shared with
it, so on a real machine that cannot be done. A *region* is the other way round. The bytes are somewhere
else, with nothing of Lean's beside them, and what Lean holds is a handle that says how many there are.
Lean is never given the address.

A byte array may be written in place when its reference count says nobody else holds it, and is copied
first when it does not. A region cannot be copied from under a second holder: what that holder would see
change is the memory itself. So there is one handle to a region's bytes, made by the machine
(`rt/hosted/machine_region.c`), and every function that writes through it takes it `@*` and gives it
back. A caller that keeps using a handle it gave away does not compile (`DirectCheck.lean`), and the
machine stops if a handle arrives held by something else as well. A broken contract is here not a slower
program but a stopped one.

There are two kinds, by who else can write the bytes.

  - A `Region` is the machine's own. Nothing outside changes it, so reading it is a pure function.
  - A `DeviceRegion` is in the memory devices reach. It can be lent to a device and taken back. It is
    never read in place: a device can change those bytes while they are read, whether it was lent them or
    not. What a device wrote is copied out once, into a `Region` (`Hw.copyOut`), and read there.

A handle that is dropped gives its bytes back, wiped.

## Why a handle is a structure

The obvious handle is an opaque type whose values the machine makes. When this was written the
uniqueness check dropped a mark on an opaque type without a word, so `@*` on such a handle was not
checked at all, and the handle became a structure with a private constructor: a type the check could
open and nobody else can build. The check honours a mark on an opaque type now, and a handle could be
one. The structure is kept: its second field lets the size be read without a call, and makes the handle
a cell of its own and not the object inside it.

Every index and size is checked by the machine against the handle's own bounds, and one that is out of
range stops the machine. -/

@[expose] public section

namespace Kernel

/-- What the machine keeps for a region. Nothing in Lean makes one or looks inside. -/
opaque RegionMarkPointed : NonemptyType

def RegionMark : Type := RegionMarkPointed.type

instance : Nonempty RegionMark := RegionMarkPointed.property

/-- Bytes of the machine's own, outside Lean's heap. Only the machine makes one. -/
structure Region where
  private mk ::
  private mark : RegionMark
  /-- How many bytes it has. -/
  size : USize

/-- Bytes in the memory devices reach, outside Lean's heap. Only the machine makes one. -/
structure DeviceRegion where
  private mk ::
  private mark : RegionMark
  /-- How many bytes it has. -/
  size : USize

instance : Nonempty Region := ⟨⟨Classical.choice inferInstance, 0⟩⟩

instance : Nonempty DeviceRegion := ⟨⟨Classical.choice inferInstance, 0⟩⟩

/-- The most bytes a region has: one buffer of the machine's pools. -/
def Region.most : Nat := 8192

/-- How many regions there are: held, lent to a device, or put away. -/
@[extern "silo_regions_out"]
opaque regionsOut : BaseIO USize

/-- How many handles the machine has made so far. Writing through one makes none. -/
@[extern "silo_regions_made"]
opaque regionsMade : BaseIO USize

namespace Region

/-- `size` bytes of the machine's own, all zero. Stops the machine if that is more than `Region.most`
or if every buffer is held. -/
@[extern "silo_region_new"]
opaque new (size : USize) : BaseIO (@* Region)

/-- The byte at `i`. -/
@[extern "silo_region_get8"]
opaque get8 (r : @& Region) (i : USize) : UInt8

/-- The two bytes at `i`, little-endian; and so on. -/
@[extern "silo_region_get16"]
opaque get16 (r : @& Region) (i : USize) : UInt16

@[extern "silo_region_get32"]
opaque get32 (r : @& Region) (i : USize) : UInt32

@[extern "silo_region_get64"]
opaque get64 (r : @& Region) (i : USize) : UInt64

/-- Writes the byte at `i`. The handle that comes back is the one that went in: nothing is allocated. -/
@[extern "silo_region_set8"]
opaque set8 (r : @* Region) (i : USize) (value : UInt8) : @* Region

@[extern "silo_region_set16"]
opaque set16 (r : @* Region) (i : USize) (value : UInt16) : @* Region

@[extern "silo_region_set32"]
opaque set32 (r : @* Region) (i : USize) (value : UInt32) : @* Region

@[extern "silo_region_set64"]
opaque set64 (r : @* Region) (i : USize) (value : UInt64) : @* Region

/-- Writes the first `count` bytes of `bytes` at `i`. -/
@[extern "silo_region_fill", unique_prim]
opaque fill (r : @* Region) (i : USize) (bytes : @& ByteArray) (count : USize) : @* Region

/-- A copy of `count` bytes at `i`, as a byte array. -/
@[extern "silo_region_extract", unique_prim]
opaque extract (r : @& Region) (i count : USize) : @* ByteArray

/-- The first `n` bytes and the rest, as two regions that can be held and written apart. -/
@[extern "silo_region_split"]
opaque split (r : @* Region) (n : USize) : @* Region × @* Region

/-- Two regions that came from one by `split` and lie end to end, as one again. Stops the machine if
they do not. -/
@[extern "silo_region_join"]
opaque join (first second : @* Region) : @* Region

/-- Gives the bytes back now. Dropping the handle does the same; this is for when it matters that it has
happened. -/
@[extern "silo_region_release"]
opaque release (r : @* Region) : BaseIO Unit

/-- Puts a region away at `place`, so that nothing in Lean holds it until it is taken out. For a region
kept from one call to the next by something that cannot hold it itself. -/
@[extern "silo_region_put_away"]
opaque putAway (place : UInt64) (r : @* Region) : BaseIO Unit

/-- The region put away at `place`. Stops the machine if there is none. -/
@[extern "silo_region_take_out"]
opaque takeOut (place : UInt64) : BaseIO (@* Region)

end Region

namespace DeviceRegion

/-- `size` bytes of the memory devices reach, all zero. Stops the machine if that is more than
`Region.most` or if every buffer is held. -/
@[extern "silo_device_region_new"]
opaque new (size : USize) : BaseIO (@* DeviceRegion)

@[extern "silo_region_set8"]
opaque set8 (r : @* DeviceRegion) (i : USize) (value : UInt8) : @* DeviceRegion

@[extern "silo_region_set16"]
opaque set16 (r : @* DeviceRegion) (i : USize) (value : UInt16) : @* DeviceRegion

@[extern "silo_region_set32"]
opaque set32 (r : @* DeviceRegion) (i : USize) (value : UInt32) : @* DeviceRegion

@[extern "silo_region_set64"]
opaque set64 (r : @* DeviceRegion) (i : USize) (value : UInt64) : @* DeviceRegion

/-- Writes the first `count` bytes of `bytes` at `i`. -/
@[extern "silo_region_fill", unique_prim]
opaque fill (r : @* DeviceRegion) (i : USize) (bytes : @& ByteArray) (count : USize) : @* DeviceRegion

@[extern "silo_region_release"]
opaque release (r : @* DeviceRegion) : BaseIO Unit

/-- Gives `r` up for entry `key` and returns where its bytes are, for a descriptor. The device may touch
`room` bytes there. Stops the machine if the region is shorter than that, if the entry has a region
already, or if anything else still holds `r`. -/
@[extern "silo_region_lend"]
opaque lend (key : UInt64) (room : USize) (r : @* DeviceRegion) : BaseIO UInt64

/-- Whether entry `key` has a region that was lent and not taken back. -/
@[extern "silo_region_is_lent"]
opaque isLent (key : UInt64) : BaseIO Bool

/-- The region of entry `key`, back. Stops the machine if the entry was lent none. -/
@[extern "silo_region_reclaim"]
opaque reclaim (key : UInt64) : BaseIO (@* DeviceRegion)

end DeviceRegion

namespace Hw

/-- Copies `size` bytes of device memory to `i` of a region of the machine's own. This is how bytes a
device wrote are read: once, and from then on where the device cannot change them. Stops the machine if
the bytes are not all inside the arena or do not fit. -/
@[extern "silo_hw_copy_out"]
opaque copyOut (address : UInt64) (size : USize) (into : @* Region) (i : USize) : BaseIO (@* Region)

end Hw

end Kernel
