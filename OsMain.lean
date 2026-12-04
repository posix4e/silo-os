module

public import Demo
public import Platform
public import SelfTest
public import Kernel.Server

/-! # The demo service on bare metal

The whole machine: find the socket device and the Secure Module, listen, and answer the demo protocol on every
connection the parent opens. The same `Demo.decide` and the same framing as the simulator; what differs is that the bytes
come through the vsock driver in this repository and not through an operating system.

Progress is printed on the serial port. Nothing the parent sends is ever printed. -/

@[expose] public section

open Kernel Demo

/-- Where the parent connects. -/
def servicePort : UInt32 := 5005

/-- Carries out one action the way this machine can. An attestation document can only come from the Secure
Module. So do random bytes on a machine that has one: if it then fails, the request is refused, and nothing
quietly falls back to the processor's generator, which is what a machine without the module uses. -/
def perform (module : Option SecureModule) : Action → IO (ByteArray × Option SecureModule)
  | .reply payload => pure (payload, module)
  | .selfTest => pure (ok cmdSelfTest SelfTest.digest, module)
  | .attest nonce =>
    match module with
    | none => pure (refusal .unavailable, none)
    | some m => do
      let (document, m) ← m.attest nonce
      return (document.elim (refusal .unavailable) (ok cmdAttest), some m)
  | .random count => do
    let (bytes, module) ← randomBytes module count
    return (bytes.elim (refusal .unavailable) (ok cmdRandom), module)

/-- The demo service: what it keeps is the Secure Module, and each connection has the frames it has sent
part of, once it has sent anything. A connection that stops sending frames is hung up on.

The machine hands a connection's state to `receive` through a function kept in a structure, which is further
than the uniqueness checker follows. So that the decoder is the connection's alone is claimed here by name,
and tested every time this runs: the machine takes the state out of its table before it calls
(`Kernel.settle`), and stops if it ever arrives held twice. -/
def demo : Service (Option SecureModule) (Option Wire.Decoder) where
  fresh := none
  receive module connection bytes := do
    let decoder := match connection with
      | none => Wire.Decoder.fresh
      | some decoder => claim% "a connection's decoder" decoder
    match decoder.feed bytes with
    | .fault _ => return (module, none, ByteArray.empty)
    | .frames decoder payloads =>
      let mut module := module
      let mut replies := ByteArray.empty
      for payload in payloads do
        let (reply, module') ← perform module (decide payload)
        module := module'
        replies := replies ++ Wire.frame reply
      return (module, some (some decoder), replies)

def main : IO UInt32 := run servicePort demo fun module => pure (.ok module)
