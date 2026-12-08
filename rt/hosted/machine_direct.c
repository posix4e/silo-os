/*
The machine of machine.c, with what an experiment needs on top: is it worth handing a device the buffer
itself and not a copy of its bytes?

Nothing here is part of the machine silo-os runs on. rt/bare/hw.c is used as it is, and its rule stands:
bytes move in and out of device memory as copies. What is added is for measuring what that rule costs
(Kernel/Direct.lean, direct-test, direct-bench):

  - a device register's worth of device memory read or written as the number it is, with the same check as
    the copies;
  - buffers a device can be lent: the driver gives up the buffer itself, the device is told where its bytes
    are, and the driver gets the same buffer back when the device is done with it;
  - a device, so that its cost is the same whatever the driver does.

A lent buffer is an ordinary object of Lean's heap here. On a real machine it would have to lie in the
memory shared with devices, with its header outside it, and the allocator would have to know it. None of
that is built here: this answers whether it would be worth building. machine_region.c, which takes this
file in, builds it for this machine.

Used by direct-test and direct-bench only. Little-endian, as everything virtio is.
*/
#include "machine.c"

/* ---- Device memory as numbers ---- */

uint16_t silo_hw_load16(uint64_t address) {
    uint16_t value;
    memcpy(&value, device_memory(address, sizeof value), sizeof value);
    return value;
}

uint32_t silo_hw_load32(uint64_t address) {
    uint32_t value;
    memcpy(&value, device_memory(address, sizeof value), sizeof value);
    return value;
}

lean_obj_res silo_hw_store16(uint64_t address, uint16_t value) {
    memcpy(device_memory(address, sizeof value), &value, sizeof value);
    return lean_box(0);
}

lean_obj_res silo_hw_store32(uint64_t address, uint32_t value) {
    memcpy(device_memory(address, sizeof value), &value, sizeof value);
    return lean_box(0);
}

lean_obj_res silo_hw_store64(uint64_t address, uint64_t value) {
    memcpy(device_memory(address, sizeof value), &value, sizeof value);
    return lean_box(0);
}

/* ---- Buffers a device is lent ---- */

/* The buffers that are with a device, or resting between two uses, by the entry they belong to. While one
is here nothing in Lean holds it: `silo_hw_lend` took the only reference there was. */
#define DIRECT_KEYS 64
static lean_object * lent[DIRECT_KEYS];

lean_obj_res silo_hw_buffer_new(size_t capacity) {
    return lean_alloc_sarray(1, 0, capacity);
}

/* Takes `buffer` for entry `key` and says where its bytes are. The device will read or write `room` bytes
there, so the buffer must have that much room, and nobody else may hold it: a second holder could read what
the device is writing, or write what it is reading. */
uint64_t silo_hw_lend(uint64_t key, size_t room, lean_obj_arg buffer) {
    if (key >= DIRECT_KEYS) rt_stop("a buffer was lent for an entry no queue has");
    if (!lean_is_exclusive(buffer)) rt_stop("a buffer was lent to a device while something else still holds it");
    if (lean_sarray_capacity(buffer) < room) rt_stop("a buffer was lent to a device with less room than the device was told");
    if (lent[key] != NULL) rt_stop("a device was lent a second buffer for one entry");
    lent[key] = buffer;
    return (uint64_t)(uintptr_t)lean_sarray_cptr(buffer);
}

uint8_t silo_hw_is_lent(uint64_t key) {
    return key < DIRECT_KEYS && lent[key] != NULL;
}

/* Gives back the buffer of entry `key`, holding the first `written` bytes of what is in it, cut to its
room. Whatever the device said it wrote, the buffer is no longer than it was made. */
lean_obj_res silo_hw_reclaim(uint64_t key, size_t written) {
    if (key >= DIRECT_KEYS || lent[key] == NULL) rt_stop("a buffer was taken back for an entry that was lent none");
    lean_object * buffer = lent[key];
    lent[key] = NULL;
    size_t room = lean_sarray_capacity(buffer);
    lean_to_sarray(buffer)->m_size = written < room ? written : room;
    return buffer;
}

/* ---- A device ---- */

/* How far into each queue's available ring the device has read. */
#define DEVICE_QUEUES 8
static struct { uint64_t tables; uint16_t seen; } device_queues[DEVICE_QUEUES];

static uint16_t * device_seen(uint64_t tables) {
    for (size_t i = 0; i < DEVICE_QUEUES; i++) {
        if (device_queues[i].tables == tables) return &device_queues[i].seen;
        if (device_queues[i].tables == 0) {
            device_queues[i].tables = tables;
            return &device_queues[i].seen;
        }
    }
    rt_stop("the test's device has more queues than it can count");
}

static uint16_t rd16(uint8_t const * at) { uint16_t v; memcpy(&v, at, sizeof v); return v; }
static uint32_t rd32(uint8_t const * at) { uint32_t v; memcpy(&v, at, sizeof v); return v; }
static uint64_t rd64(uint8_t const * at) { uint64_t v; memcpy(&v, at, sizeof v); return v; }
static void wr16(uint8_t * at, uint16_t v) { memcpy(at, &v, sizeof v); }
static void wr32(uint8_t * at, uint32_t v) { memcpy(at, &v, sizeof v); }

/* Where the available and the used ring of a queue of `size` entries start (Kernel/Virtq.lean). */
static size_t ring_available(size_t size) { return 16 * size; }
static size_t ring_used(size_t size) { return (16 * size + 6 + 2 * size + 3) / 4 * 4; }

/* Marks entry `slot` as finished with `written` bytes written. */
static void device_finish(uint8_t * tables, size_t size, uint16_t slot, uint32_t written) {
    uint8_t * used = tables + ring_used(size);
    uint16_t index = rd16(used + 2);
    wr32(used + 4 + 8 * (index % size), slot);
    wr32(used + 4 + 8 * (index % size) + 4, written);
    wr16(used + 2, (uint16_t)(index + 1));
}

/* Takes everything the driver has offered on a queue the device reads, and returns a number made from it:
with `whole`, a hash of every byte (FNV-1a); without, of each buffer's length and its first and last byte,
so that a timing run does not spend its time in the device. */
uint64_t silo_device_transmit(uint64_t tables_at, size_t size, uint8_t whole) {
    uint8_t * tables = (uint8_t *)(uintptr_t)tables_at;
    uint16_t * seen = device_seen(tables_at);
    uint16_t offered = rd16(tables + ring_available(size) + 2);
    uint64_t hash = 0xcbf29ce484222325ull;
    while (*seen != offered) {
        uint16_t slot = rd16(tables + ring_available(size) + 4 + 2 * (*seen % size)) % size;
        uint8_t const * bytes = (uint8_t const *)(uintptr_t)rd64(tables + 16 * slot);
        uint32_t length = rd32(tables + 16 * slot + 8);
        if (whole) {
            for (uint32_t i = 0; i < length; i++) hash = (hash ^ bytes[i]) * 0x100000001b3ull;
        } else {
            hash = (hash ^ length) * 0x100000001b3ull;
            if (length > 0) hash = (hash ^ bytes[0] ^ ((uint64_t)bytes[length - 1] << 8)) * 0x100000001b3ull;
        }
        device_finish(tables, size, slot, 0);
        (*seen)++;
    }
    return hash;
}

/* Puts `packet` into the next buffer the driver has offered on a queue the device writes. With `fill`
unset the bytes are not written, for a timing run whose buffers hold them already. False if the driver has
offered nothing. */
uint8_t silo_device_receive(uint64_t tables_at, size_t size, b_lean_obj_arg packet, uint8_t fill) {
    uint8_t * tables = (uint8_t *)(uintptr_t)tables_at;
    uint16_t * seen = device_seen(tables_at);
    if (*seen == rd16(tables + ring_available(size) + 2)) return 0;
    uint16_t slot = rd16(tables + ring_available(size) + 4 + 2 * (*seen % size)) % size;
    uint8_t * bytes = (uint8_t *)(uintptr_t)rd64(tables + 16 * slot);
    uint32_t room = rd32(tables + 16 * slot + 8);
    size_t length = lean_sarray_size(packet);
    if (length > room) length = room;
    if (fill) memcpy(bytes, lean_sarray_cptr(packet), length);
    device_finish(tables, size, slot, (uint32_t)length);
    (*seen)++;
    return 1;
}

/* A new machine, with no buffer lent and a device that has seen nothing. */
lean_obj_res silo_machine_direct_reset(void) {
    for (size_t i = 0; i < DIRECT_KEYS; i++) {
        if (lent[i] != NULL) lean_dec_ref(lent[i]);
        lent[i] = NULL;
    }
    memset(device_queues, 0, sizeof device_queues);
    return silo_machine_reset();
}
