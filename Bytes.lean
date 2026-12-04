module

public import Unique

/-! # Byte arrays that are their holder's alone

`@* ByteArray` in a signature is a byte array with exactly one reference (the `lean-unique` checker proves it
when the file is compiled), which is what lets it be added to in place. Two things Lean's library offers
cannot make that promise, and their replacements are here. -/

@[expose] public section

namespace Bytes

/-- A new, empty byte array with room for `capacity` bytes. A function the compiler is told not to work out
ahead of time: `ByteArray.emptyWithCapacity 44`, or any other expression made only of constants, is built
once when the program starts and shared by every use, so the first byte added to it copies it. -/
@[never_extract, noinline] def fresh (capacity : Nat) : @* ByteArray := ByteArray.emptyWithCapacity capacity

/-- The bytes of `b` from `start` to `stop`, in a buffer of their own. `ByteArray.extract` gives the same
bytes but makes no such promise: asked for a piece that starts past the end, it hands back the one empty
byte array every use of it shares. -/
def slice (b : @& ByteArray) (start stop : Nat) : @* ByteArray :=
  b.copySlice start (ByteArray.emptyWithCapacity (stop - start)) 0 (stop - start)

end Bytes
