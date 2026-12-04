module

public import Unique

/-! # Frames between the parent instance and the enclave

A frame is a 4-byte big-endian payload length followed by that many payload bytes. A payload is never empty
and never longer than `maxPayload`, so a reader knows from the header alone how much it will be asked to hold.

Everything here is pure: bytes in, payloads out. The same code reads frames from a pipe in the simulator and
from the vsock driver on bare metal, where bytes arrive in whatever pieces the parent chooses to send.

`@* T` in a signature below is a value nobody else holds (the `lean-unique` checker, which proves it when
this file is compiled). The bytes waiting in a decoder are such a value: more are added to the same buffer,
and a frame that arrives in sixteen pieces is not copied sixteen times on the way. -/

@[expose] public section

namespace Demo.Wire

/-- The longest payload a frame may carry. -/
def maxPayload : Nat := 65536

/-- `n` as four big-endian bytes. Only called with `n ≤ maxPayload`. -/
def u32be (n : Nat) : @* ByteArray :=
  ByteArray.empty
    |>.push (n >>> 24).toUInt8 |>.push (n >>> 16).toUInt8 |>.push (n >>> 8).toUInt8 |>.push n.toUInt8

/-- The four bytes at `i` as a big-endian number. Only called with `i + 4 ≤ b.size`. -/
def readU32be (b : ByteArray) (i : Nat) : Nat :=
  (b[i]!.toNat <<< 24) ||| (b[i + 1]!.toNat <<< 16) ||| (b[i + 2]!.toNat <<< 8) ||| b[i + 3]!.toNat

/-- A payload as one frame. -/
def frame (payload : ByteArray) : @* ByteArray := u32be payload.size ++ payload

/-- The bytes of `b` from `start` to `stop`, in a buffer of their own. `ByteArray.extract` gives the same
bytes but makes no such promise: asked for a piece that starts past the end, it hands back the one empty
byte array every use of it shares. -/
def slice (b : @& ByteArray) (start stop : Nat) : @* ByteArray :=
  b.copySlice start (ByteArray.emptyWithCapacity (stop - start)) 0 (stop - start)

/-- Why a byte stream stopped being frames. The connection is dropped; nothing is resynchronised. -/
inductive Fault where
  /-- A header announced an empty payload. -/
  | empty
  /-- A header announced more than `maxPayload` bytes. -/
  | tooLarge (announced : Nat)
  deriving Repr, BEq, DecidableEq

/-- Bytes received and not yet returned as a payload: at most one incomplete frame. The buffer is the
decoder's alone. -/
structure Decoder where
  pending : @* ByteArray

/-- A decoder with nothing waiting. A function and not a value: a value would be made once and every
connection would start from the same buffer, which is then nobody's own. -/
@[never_extract, noinline] def Decoder.fresh (room : Nat := 0) : @* Decoder :=
  { pending := ByteArray.emptyWithCapacity room }

/-- Takes whole frames off `buf` from `pos`. Returns where the first incomplete frame starts and the payloads
before it. `fuel` bounds the number of frames; each takes at least five bytes. -/
def drain (buf : @& ByteArray) : (fuel : Nat) → (pos : Nat) → Array ByteArray → Except Fault (Nat × Array ByteArray)
  | 0, pos, out => .ok (pos, out)
  | fuel + 1, pos, out =>
    if buf.size < pos + 4 then .ok (pos, out) else
    let n := readU32be buf pos
    if n == 0 then .error .empty
    else if n > maxPayload then .error (.tooLarge n)
    else if buf.size < pos + 4 + n then .ok (pos, out)
    else drain buf fuel (pos + 4 + n) (out.push (slice buf (pos + 4) (pos + 4 + n)))

/-- What feeding a decoder gives: the fault that ended the stream, or the decoder to feed next and every
payload the bytes completed, in order. A type of its own so that it can say the decoder that comes back is
still nobody else's. -/
inductive Fed where
  | fault (why : Fault)
  | frames (decoder : @* Decoder) (payloads : Array ByteArray)

/-- Adds received bytes and returns every payload they complete, in order. A fault is decided from a header
alone, before any of its payload is buffered, so `pending` never exceeds one frame plus what one call adds.

The bytes are added to the decoder's own buffer. When they complete no frame, that buffer is what waits:
nothing is copied. When they complete some, what is left after the last one is copied to a new buffer. -/
def Decoder.feed (d : @* Decoder) (bytes : @& ByteArray) : Fed :=
  let buf := d.pending ++ bytes
  match drain buf (buf.size / 5 + 1) 0 #[] with
  | .error why => .fault why
  | .ok (pos, payloads) =>
    if pos == 0 then .frames { pending := buf } payloads
    else .frames { pending := slice buf pos buf.size } payloads

end Demo.Wire
