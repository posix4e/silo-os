module

public import Kernel.Server
public import Unique

/-! # A connection's state reaches its service unshared

The machine keeps each connection's state in a table and hands it to the service through a function kept in
a structure, which the uniqueness checker does not follow. A service that adds to its state in place
therefore claims, by name, that it holds the only reference (`claim%`), and the claim is tested when it runs:
the minimal runtime stops the machine if it is false, Lean's own prints a line.

This runs that path as an ordinary process: connections open, bytes arrive on them in turn, one closes, and
the service makes the claim every time. With no arguments every claim must hold. With `shared` the test
keeps a second reference to a state before the service gets it, to show a false claim is caught.

Nothing here sends anything, so the socket is never touched and need not exist. -/

@[expose] public section

open Kernel

def key (port : UInt32) : Vsock.Key := { peerCid := 3, peerPort := port, localPort := 5005 }

/-- Keeps every byte a connection has sent, added to one buffer the connection owns. -/
def gather : Service Nat (Option ByteArray) where
  fresh := none
  receive total connection bytes := do
    let sofar := match connection with
      | none => ByteArray.emptyWithCapacity bytes.size
      | some sofar => claim% "a connection's bytes" sofar
    return (total + bytes.size, some (some (sofar ++ bytes)), ByteArray.empty)

def piece (n : Nat) (b : UInt8) : ByteArray := ⟨Array.replicate n b⟩

def main (arguments : List String) : IO UInt32 := do
  if arguments == ["shared"] then
    let held := (ByteArray.emptyWithCapacity arguments.length).push 7
    let (_, state, _) ← gather.receive 0 (some held) (piece 3 1)
    Platform.write s!"serve-test: a state held twice was accepted ({held.size}, {state.isSome})\n".toUTF8
    return 1
  let machine : Machine Nat (Option ByteArray) := { socket := default, state := 0 }
  let events : List Vsock.Event := [
    .opened (key 1), .opened (key 2), .data (key 1) (piece 5 1), .data (key 2) (piece 3 2),
    .data (key 1) (piece 4000 3), .opened (key 3), .data (key 3) (piece 1 4), .data (key 1) (piece 9000 5),
    .closed (key 2), .data (key 2) (piece 8 6), .data (key 3) (piece 2 7), .data (key 1) (piece 1 8)]
  let machine ← settle gather machine events
  let sizes := machine.clients.map fun (k, state) => (k.peerPort, state.map (·.size))
  let wanted := #[((1 : UInt32), some 13006), (3, some 3)]
  if machine.state == 13012 && sizes == wanted then
    Platform.write "serve-test: every connection's state reached the service unshared\n".toUTF8
    return 0
  Platform.write s!"serve-test: FAIL total {machine.state}, connections {sizes}\n".toUTF8
  return 1
