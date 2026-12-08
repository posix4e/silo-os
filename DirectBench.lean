import DirectRig

/-! # What a copy to the device costs

Times one packet out and one packet in through a queue, driven the five ways of `DirectRig.lean`, on a
machine of ordinary memory whose device is a few lines of C (`rt/hosted/machine_direct.c`).

    direct-bench [rounds]                               every case, microseconds per packet
    direct-bench <way> <send|receive> <payload> <rounds>   one case, for counting

What it measures is the driver's own work for a packet: writing it, telling the device, hearing back. The
device here takes no time worth the name and is reached by a call, where a real one is reached by leaving
the machine, so these numbers say what the copies cost and not how much faster a connection would be.
The row `packet-only` is the packet written out as bytes, or read back, with no queue at all: what every
way but `region` pays before the device comes into it. The row `region-only` is what `region` pays: the
packet written into a region, its header a field at a time, or read back from one.

`scripts/direct-count` prints the same table in instructions and in cycles, which is what to quote: the
times vary by a fifth from run to run on a machine doing anything else.

Printed, not checked, like `bench`. What is checked is that every packet arrived.

## What it found

The first four ways, on an x86-64 machine under Linux, counted by `perf`. `region` has not been counted
there yet. Cycles per packet in user mode, 200,000 rounds, least of five runs; a second set agreed to 1%.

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

## What a region adds

All seven rows on another machine, an Apple M5 Max under macOS, counted by `/usr/bin/time -l`. Only rows
of one table compare: the two machines do not run the same instructions. Cycles per packet, 200,000
rounds, least of five runs; a second set agreed to 3%, and to 12 cycles on `region-only`.

    send, by payload in bytes       0        48      1024      8148
                   today         2469      2433      2580      3434
                    tidy         1413      1414      1512      2035
             direct-send         1380      1389      1432      1722
                  direct         1398      1413      1433      1702
                  region          278       287       304       588
             packet-only         1245      1227      1249      1539
             region-only           80        86       109       398

    receive, by payload in bytes    0        48      1024      8148
                   today         2464      2482      2614      3256
                    tidy         1466      1450      1545      2204
             direct-send         1455      1476      1553      2215
                  direct         1431      1442      1512      1861
                  region          373       384       446       769
             packet-only         1281      1285      1327      1595
             region-only          110       116       179       481

Instructions per packet, the same on every run to a third of a percent:

    send, by payload in bytes       0        48      1024      8148
                   today        15844     15849     16509     20578
                    tidy         9314      9329      9742     12481
             direct-send         9233      9258      9430     10763
                  direct         9233      9257      9430     10763
                  region         2154      2177      2350      3688
             packet-only         7852      7876      8115      9447
             region-only          633       658       830      2169

    receive, by payload in bytes    0        48      1024      8148
                   today        15603     15630     16127     18863
                    tidy         9254      9281      9767     12519
             direct-send         9253      9282      9769     12520
                  direct         9206      9242      9480     10897
                  region         2615      2640      2878      4284
             packet-only         7896      7934      8174      9521
             region-only          803       832      1131      2473

  - `region` sends a packet of up to a kilobyte in a fifth of the cycles `tidy` and `direct` take, and a
    full buffer in 29 and 35% of them. It receives one in 25 to 30%, and a full buffer in 35 and 41%.
  - Nearly all of that is the header, and not where the bytes are. The 44 bytes cost 1245 cycles pushed
    one at a time through a list and 80 written as ten numbers; read back, 1281 and 110. That is
    `packet-only` against `region-only`.
  - Lending a region costs what lending a byte array costs, and a little more. Less its packet row, a
    send is 190 to 205 cycles with a region lent, 145 to 185 with a byte array lent, and 165 to 500 with
    the copy `tidy` makes. The 10 to 50 more are the handle: it is opened and checked for every field
    written.
  - A receive, less its packet row, is 255 to 290 cycles with a region against 165 to 220 for `tidy`
    below a kilobyte and 600 at a full buffer. Small packets pay 50 to 100 cycles for the region the
    header is read in being taken out and put away, and for two copies out where `tidy` makes one. A
    full buffer saves about 320, a copy of the payload and a byte array.
  - Sending and receiving make no handle: the two regions a machine starts with carry every packet
    (`direct-test`).

So the order held: the tables, then the header, then the buffers. What a region is for is not the cycles.
It is what `direct` could not do: what is lent lies in the memory devices reach, with nothing of Lean's
beside it (`direct-test` reads a lent region back through `Hw.load`, which stops the machine for a lent
byte array), and what a device wrote is read where the device cannot change it. It does both for about
what a lent byte array costs.

## What it does not show

  - Throughput. A real device is reached by leaving the machine, which may cost more than everything
    here.
  - That the header's saving is the region's. A byte array could be written a field at a time as well,
    with functions that store 16, 32 and 64 bits in one. Lean's library has none; a region has them
    because there was no other way to write it.
  - Bare metal. A region's bytes are in the arena this machine shares with its device, and that is
    ordinary memory. `rt/bare` has no pools, and nothing turns a page of the machine's own into one a
    device reaches, or back.
  - That taking a byte array back is safe as it stands. The copy `Hw.load` makes is also what stops a
    device changing a packet while it is read; `direct` reads the shared bytes in place. `region` copies
    out, and has no function that reads such bytes in place.
  - A driver that holds its regions. A `Rig` is passed about and kept, so it cannot hold what must have
    one holder, and the regions rest in two tables of the machine between packets. A structure that is
    itself passed `@*` can hold one (`Scribe`, `DirectCheck.lean`). -/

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

/-- The packet alone, the way `region` has it: written into a region `rounds` times, its header a field
at a time, or read back from one. What `region` pays before the device comes into it. In `BaseIO`, where
a region is made by a call (`DirectTest.lean`). -/
def runRegionPacketOnce (direction : String) (payload rounds : Nat) : BaseIO Bool := do
  let packet : Vsock.Packet := { header := header payload, payload := filled payload 0x5A }
  let mut ok := true
  if direction == "send" then
    let mut region ← DeviceRegion.new packetBuffer.toUSize
    for _ in [0:rounds] do
      region := (packet.header.store region).fill Vsock.headerSize.toUSize packet.payload payload.toUSize
    unless region.size == packetBuffer.toUSize do ok := false
    region.release
  else
    let bytes := packet.encode
    let region := (← Region.new packetBuffer.toUSize).fill 0 bytes bytes.size.toUSize
    for _ in [0:rounds] do
      let got := Vsock.Header.load region
      unless (region.extract Vsock.headerSize.toUSize got.len.toUSize).size == payload do ok := false
    region.release
  return ok

def runRegionPacket (direction : String) (payload rounds : Nat) : IO (Nat × Bool) := do
  let start ← IO.monoNanosNow
  let ok ← runRegionPacketOnce direction payload rounds
  let stop ← IO.monoNanosNow
  return (stop - start, ok)

/-- The name of the row that is `runRegionPacket`. -/
def regionOnly : String := "region-only"

/-- The rows that are a packet with no queue. -/
def packetRows : List (String × (String → Nat → Nat → IO (Nat × Bool))) :=
  [(packetOnly, runPacket), (regionOnly, runRegionPacket)]

def payloads : List Nat := [0, 48, 1024, maxPayload]

def pad (s : String) (width : Nat) : String :=
  "".pushn ' ' (width - s.length) ++ s

def micros (nanos rounds : Nat) : String :=
  let hundredths := nanos / rounds / 10
  s!"{hundredths / 100}.{pad (toString (hundredths % 100)) 2 |>.replace " " "0"}"

def main (args : List String) : IO UInt32 := do
  if let [way, direction, payload, rounds] := args then
    let result ←
      match packetRows.lookup way, Variant.named? way with
      | some alone, _ => some <$> alone direction payload.toNat! rounds.toNat!
      | none, some variant => some <$> run variant direction payload.toNat! rounds.toNat!
      | none, none => pure none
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
    for (name, alone) in packetRows do
      let mut line := s!"  {pad name 12}"
      for payload in payloads do
        let (nanos, ok) ← alone direction payload rounds
        if !ok then failed := true
        line := line ++ pad (micros nanos rounds) 10
      IO.println line
  if failed then
    IO.eprintln "direct-bench: a packet did not arrive as it was sent"
    return 1
  return 0
