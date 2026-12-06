import DirectRig

/-! # What a copy to the device costs

Times one packet out and one packet in through a queue, driven the four ways of `DirectRig.lean`, on a
machine of ordinary memory whose device is a few lines of C (`rt/hosted/machine_direct.c`).

    direct-bench [rounds]                               every case, microseconds per packet
    direct-bench <way> <send|receive> <payload> <rounds>   one case, for counting

What it measures is the driver's own work for a packet: writing it, telling the device, hearing back. The
device here takes no time worth the name and is reached by a call, where a real one is reached by leaving
the machine, so these numbers say what the copies cost and not how much faster a connection would be.
The row `packet-only` is the packet written out as bytes, or read back, with no queue at all: what every
way pays before the device comes into it.

`scripts/direct-count` prints the same table in instructions and in cycles, which is what to quote: the
times vary by a fifth from run to run on a machine doing anything else.

Printed, not checked, like `bench`. What is checked is that every packet arrived.

## What it found

Cycles per packet in user mode, 200,000 rounds, least of five runs; a second set agreed to 1%.

    send, by payload in bytes       0        48      1024      8148
                   today         4026      4049      4094      4562
                    tidy         2248      2227      2360      2656
             direct-send         2080      2126      2108      2301
                  direct         2082      2070      2074      2268
             packet-only         1729      1722      1816      1910

    receive, by payload in bytes    0        48      1024      8148
                   today         3959      3961      4055      4605
                    tidy         2152      2155      2264      2741
             direct-send         2148      2168      2275      2741
                  direct         2205      2196      2300      2573
             packet-only         1740      1755      1789      1944

Instructions per packet, the same on every run:

    send, by payload in bytes       0        48      1024      8148
                   today        15619     15623     16006     15907
                    tidy         9168      9169      9386      9349
             direct-send         9086      9082      9144      9100
                  direct         9086      9082      9144      9100
             packet-only         7669      7667      7826      7779

    receive, by payload in bytes    0        48      1024      8148
                   today        15661     15674     16011     15966
                    tidy         9432      9444      9769      9736
             direct-send         9432      9444      9769      9736
                  direct         9369      9380      9537      9560
             packet-only         7920      7930      8090      8056

  - `today` to `tidy` is 42 to 46% of the cycles, both ways, and needs nothing new: the tables' fields
    read and written as numbers, and one copy fewer in `give`.
  - Lending the buffer on the way out is a further 5 to 13%, most where the packet is largest. What it
    saves is a buffer made and freed for every packet as much as the copy.
  - Taking the buffer back on the way in is nothing below a kilobyte (2% more, for the table of what is
    lent) and 6% at a full buffer.
  - Three quarters of what is left is `packet-only`: the 44 bytes of a header written and read a byte at
    a time through a list. Against the queue's share alone, a row less `packet-only`, lending takes 20 to
    48% off a send, and a receive is between 13% dearer and 21% cheaper.

So on this path the order to do things in is: the tables, then the header, and only then the buffers.

## What it does not show

  - Throughput. A real device is reached by leaving the machine, which may cost more than everything
    here.
  - A buffer in memory the device shares. These are ordinary objects, which is all the stock runtime can
    free. On bare metal the bytes must be where the device can reach them and the object's own size and
    capacity must not be.
  - That taking the buffer back is safe as it stands. The copy `Hw.load` makes is also what stops a
    device changing a packet while it is read; `direct` reads the shared bytes in place. -/

open Kernel Kernel.Virtio

/-- Sends `rounds` packets with a payload of `payload` bytes. Nanoseconds taken, and whether the device
took every one and saw the same thing each time. -/
def runSend (variant : Variant) (payload rounds : Nat) : IO (Nat × Bool) := do
  let some rig ← Rig.start variant | return (0, false)
  let packet : Vsock.Packet := { header := header payload, payload := filled payload 0x5A }
  let size := rig.transmit.layout.size.toUSize
  let mut rig := rig
  let mut ok := true
  let mut first := 0
  let start ← IO.monoNanosNow
  for round in [0:rounds] do
    rig ← rig.send packet
    let seen ← deviceTransmit rig.transmit.tables size false
    if round == 0 then first := seen
    let (taken, next) ← rig.sent
    rig := next
    unless taken && seen == first do ok := false
  let stop ← IO.monoNanosNow
  return (stop - start, ok)

/-- Takes `rounds` packets with a payload of `payload` bytes from the device. Once every buffer has held
the packet the device stops writing it, so that what is timed is the driver. -/
def runReceive (variant : Variant) (payload rounds : Nat) : IO (Nat × Bool) := do
  let some rig ← Rig.start variant | return (0, false)
  let bytes := (({ header := header payload, payload := filled payload 0x5A } : Vsock.Packet)).encode
  let size := rig.receive.layout.size
  let mut rig := rig
  let mut ok := true
  let start ← IO.monoNanosNow
  for round in [0:rounds] do
    unless (← deviceReceive rig.receive.tables size.toUSize bytes (round < 2 * size)) do ok := false
    let (arrived, next) ← rig.take
    rig := next
    match arrived with
    | some packet => unless packet.payload.size == payload do ok := false
    | none => ok := false
  let stop ← IO.monoNanosNow
  return (stop - start, ok)

def run (variant : Variant) (direction : String) (payload rounds : Nat) : IO (Nat × Bool) :=
  if direction == "send" then runSend variant payload rounds else runReceive variant payload rounds

/-- The packet alone, no queue: written out as bytes `rounds` times, or read back from them. What every
way of driving the queue pays before the device comes into it. -/
def runPacket (direction : String) (payload rounds : Nat) : IO (Nat × Bool) := do
  let packet : Vsock.Packet := { header := header payload, payload := filled payload 0x5A }
  let bytes := packet.encode
  let mut ok := true
  let start ← IO.monoNanosNow
  for _ in [0:rounds] do
    if direction == "send" then
      unless packet.encode.size == bytes.size do ok := false
    else
      match Vsock.Packet.decode? bytes with
      | some got => unless got.payload.size == payload do ok := false
      | none => ok := false
  let stop ← IO.monoNanosNow
  return (stop - start, ok)

/-- The name of the row that is `runPacket`. -/
def packetOnly : String := "packet-only"

def payloads : List Nat := [0, 48, 1024, maxPayload]

def pad (s : String) (width : Nat) : String :=
  "".pushn ' ' (width - s.length) ++ s

def micros (nanos rounds : Nat) : String :=
  let hundredths := nanos / rounds / 10
  s!"{hundredths / 100}.{pad (toString (hundredths % 100)) 2 |>.replace " " "0"}"

def main (args : List String) : IO UInt32 := do
  if let [way, direction, payload, rounds] := args then
    let result ←
      if way == packetOnly then some <$> runPacket direction payload.toNat! rounds.toNat!
      else match Variant.named? way with
        | some variant => some <$> run variant direction payload.toNat! rounds.toNat!
        | none => pure none
    let some (_, ok) := result
      | do IO.eprintln s!"no such way of driving a queue: {way}"; return 2
    unless ok do
      IO.eprintln "direct-bench: a packet did not arrive as it was sent"
      return 1
    return 0
  let rounds := (args.head?.bind String.toNat?).getD 200000
  let mut failed := false
  IO.println s!"one packet through a queue, {rounds} rounds each, microseconds per packet"
  for direction in ["send", "receive"] do
    IO.println s!"{direction}, by payload in bytes"
    IO.println s!"  {pad "" 12}{String.join (payloads.map fun p => pad (toString p) 10)}"
    for variant in Variant.all do
      let mut line := s!"  {pad variant.name 12}"
      for payload in payloads do
        let (nanos, ok) ← run variant direction payload rounds
        if !ok then failed := true
        line := line ++ pad (micros nanos rounds) 10
      IO.println line
    let mut line := s!"  {pad packetOnly 12}"
    for payload in payloads do
      let (nanos, ok) ← runPacket direction payload rounds
      if !ok then failed := true
      line := line ++ pad (micros nanos rounds) 10
    IO.println line
  if failed then
    IO.eprintln "direct-bench: a packet did not arrive as it was sent"
    return 1
  return 0
