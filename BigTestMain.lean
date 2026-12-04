module

public import BigTest

/-! The big-number test as a program of its own (`big-test`). The probe can run it too, in a real enclave,
after the heartbeat the enclave's parent waits for. -/

@[expose] public section

def main : IO UInt32 := BigTest.report
