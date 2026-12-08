import Lake
open Lake DSL

/-! silo-os: a Lean unikernel for AWS Nitro Enclaves (see README.md). -/

/-- `lake build -R -Kmarkers=1 <target>` keeps the run-time marker of every `@*` contract, so that a
contract the check accepted and the compiled code breaks prints `shared RC uniq:…` when it runs. `-R`
again without it goes back. -/
package «silo-os» where
  leanOptions := if (get_config? markers).isSome then #[⟨`compiler.unique.debug, true⟩] else #[]

/-- Byte arrays that are their holder's alone: making one, and taking a piece of one. -/
@[default_target]
lean_lib Bytes

/-- The demo service: pure framing and commands, no I/O. -/
@[default_target]
lean_lib Demo

/-- The parts of the minimal runtime that are written in Lean: arithmetic on numbers too large for a machine
word and the rules of UTF-8 (`Mini/Number.lean` and `Mini/String.lean` are the rest of each). Linked into everything that runs on the minimal runtime. -/
@[default_target]
lean_lib Runtime

/-- What is proved about `Runtime`: that its arithmetic returns the limbs of the numbers it should. -/
@[default_target]
lean_lib Proofs

/-- A small language for the code under Lean, written as data in Lean, and its printer to C. -/
@[default_target]
lean_lib Mini

/-- Prints the C that the programs in `Mini/` stand for. Runs where the runtime is built, not in it. -/
@[default_target]
lean_exe «mini-print» where
  root := `MiniPrint

/-- The string program run as its language defines it, against Lean's own strings. -/
lean_lib MiniStringTest

/-- The real mapping run as its language defines it, and every entry it writes checked. -/
lean_lib MiniMapTest

/-- The allocator, the byte hash and strings run as the language defines them, with no C involved. -/
@[default_target]
lean_exe «mini-test» where
  root := `MiniTest

/-- Sets the allocator as its language defines it against the allocator as printed and compiled
(`scripts/fuzz-alloc`). -/
@[default_target]
lean_exe «mini-fuzz» where
  root := `MiniFuzz

/-- What the service asks of the platform underneath it: three functions, implemented in C per platform. -/
@[default_target]
lean_lib Platform

/-- The platform as an ordinary process (a pipe and the operating system's random source). -/
target platformHosted pkg : System.FilePath := do
  let src ← inputTextFile (pkg.dir / "rt" / "hosted" / "platform.c")
  buildO (pkg.buildDir / "rt" / "platform_hosted.o") src
    #["-I", (← getLeanIncludeDir).toString] #["-O2", "-fPIC"] "cc"

/-- A machine made of ordinary memory, for running the drivers as a process: one device window and some
shared memory, with the bare-metal device layer itself on top (rt/hosted/machine.c). -/
target machineHosted pkg : System.FilePath := do
  let src ← inputTextFile (pkg.dir / "rt" / "hosted" / "machine.c")
  buildO (pkg.buildDir / "rt" / "hosted" / "machine.o") src
    #["-I", (← getLeanIncludeDir).toString] #["-O2", "-fPIC"] "cc"

/-- Comparing and choosing in time that does not depend on secrets: `Secret.lean`, over a program in the small
language (`Mini/Secret.lean`). -/
@[default_target]
lean_lib Secret

/-- That program printed as C and compiled, for what runs on Lean's own runtime. (The minimal runtime prints
and compiles it with the rest, `scripts/print-runtime`.) -/
target secretHosted pkg : System.FilePath := do
  let some printer ← findLeanExe? `«mini-print» | error "no mini-print"
  let printed ← (← printer.fetch).mapM fun exe => do
    let c := pkg.buildDir / "printed" / "secret.c"
    IO.FS.createDirAll (pkg.buildDir / "printed")
    IO.FS.writeFile c (← captureProc { cmd := exe.toString, args := #["secret"] })
    return c
  buildO (pkg.buildDir / "printed" / "secret.o") printed
    #["-I", (← getLeanIncludeDir).toString] #["-O2", "-fPIC"] "cc"

/-- The runtime self-test: one pure function whose transcript must be the same on every runtime. -/
@[default_target]
lean_lib SelfTest

/-- Prints the self-test's transcript. Linked against each runtime in turn and the outputs compared. -/
@[default_target]
lean_exe «rt-test» where
  root := `RtTest
  moreLinkObjs := #[platformHosted, secretHosted]

/-- The big-number test's arithmetic and what it writes down, for the program of that name and for the probe. -/
@[default_target]
lean_lib BigTest

/-- The big-number test: arithmetic on numbers of 2^63 and above, written down as hashes. Linked against each
runtime in turn and the outputs compared. -/
@[default_target]
lean_exe «big-test» where
  root := `BigTestMain
  moreLinkObjs := #[platformHosted]

/-- The demo service over stdin/stdout on Lean's own runtime: the reference every other way of running it is
held to. -/
@[default_target]
lean_exe «demo-sim» where
  root := `DemoSim
  moreLinkObjs := #[platformHosted]

/-- The kernel's logic in Lean: for now the vsock protocol and the attestation device's messages, both as pure
functions of the bytes they are given. -/
@[default_target]
lean_lib Kernel

/-- The command line's words and a virtqueue's layout. Pure: no device. -/
@[default_target]
lean_exe «kernel-test» where
  root := `KernelTest

/-- The socket driver against a device that lies: a process in which the test is the device and writes what
it likes into the driver's queues. -/
@[default_target]
lean_exe «driver-test» where
  root := `DriverTest
  moreLinkObjs := #[machineHosted]

/-- The machine's handling of connections, as a process: that a connection's state reaches its service held
by nobody else. Linked against each runtime; the minimal one stops the machine if it is not so. -/
@[default_target]
lean_exe «serve-test» where
  root := `ServeTest
  moreLinkObjs := #[platformHosted]

/-- Scenario tests and a fuzzer for the vsock protocol. Pure: no device. -/
@[default_target]
lean_exe «vsock-test» where
  root := `VsockTest

/-- Reports what the machine looks like and drives the devices it can without a parent. Only does anything on
bare metal (`scripts/build-bare virtio-probe`); as a process it finds no devices. -/
@[default_target]
lean_exe «virtio-probe» where
  root := `ProbeMain
  moreLinkObjs := #[platformHosted]

/-- The demo service as a whole machine: the socket device driver, the vsock protocol and the service. Only
does anything on bare metal (`scripts/build-bare silo-os`); as a process it finds no socket device. -/
@[default_target]
lean_exe «silo-os» where
  root := `OsMain
  moreLinkObjs := #[platformHosted]

/-- Turns a linked image into the kernel image a Linux boot protocol loader is given. Runs where the image is
built, not in it. -/
@[default_target]
lean_exe mkimage where
  root := `MkImage

/-- The attestation device's requests and responses, byte for byte, and noise. Pure: no device. -/
@[default_target]
lean_exe «nsm-test» where
  root := `NsmTest

/-- The pure tests of the framing and the commands. Run from the repo root. -/
@[default_target]
lean_exe «demo-test» where
  root := `DemoTest

/-- What the request path costs: the frame decoder timed on the shapes a connection sees. Prints numbers
for comparing builds on one machine and fails only if a run decoded the wrong thing. -/
@[default_target]
lean_exe «bench» where
  root := `Bench

/-- Reaching a demo service through a command's pipes: shared by the service's test and the parent's client. -/
@[default_target]
lean_lib Relay

/-- The parent's client: one request of a running service, through a relay such as socat. -/
@[default_target]
lean_exe ask where
  root := `Ask

/-- Drives a running demo service over its pipes and checks the replies: `sim-test <path to the service>`. -/
@[default_target]
lean_exe «sim-test» where
  root := `SimTest

/-- The hosted machine with what the direct-memory experiment adds: device memory as numbers, buffers a
device can be lent, a device (rt/hosted/machine_direct.c), and memory outside Lean's heap
(rt/hosted/machine_region.c, which is the one file compiled: it takes the others in). -/
target machineDirectHosted pkg : System.FilePath := do
  let src ← inputTextFile (pkg.dir / "rt" / "hosted" / "machine_region.c")
  buildO (pkg.buildDir / "rt" / "hosted" / "machine_region.o") src
    #["-I", (← getLeanIncludeDir).toString] #["-O2", "-fPIC"] "cc"

/-- One packet out and one in, written four ways, for the two programs below. -/
lean_lib DirectRig

/-- Uses of a lent buffer that must not compile. -/
@[default_target]
lean_lib DirectCheck where
  leanOptions := #[⟨`compiler.postponeCompile, false⟩]

/-- A buffer lent to a device and not copied to it: that the four ways of driving a queue carry the same
bytes, and that a device which lies cannot take the driver past a buffer. -/
@[default_target]
lean_exe «direct-test» where
  root := `DirectTest
  moreLinkObjs := #[machineDirectHosted]

/-- What each of the four ways costs per packet. Prints numbers and fails only if a packet arrived wrong. -/
@[default_target]
lean_exe «direct-bench» where
  root := `DirectBench
  moreLinkObjs := #[machineDirectHosted]
