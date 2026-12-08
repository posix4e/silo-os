/*
The machine of machine_direct.c, with memory that is not in Lean's heap.

machine_direct.c lends a device an object of Lean's heap and says what that leaves out: on a real machine
the bytes have to lie in the memory shared with devices, with nothing of Lean's beside them, and the
allocator has to know it. This file is that allocator, and what Lean reaches the bytes with
(Kernel/Region.lean).

A region is bytes outside Lean's heap. Lean holds a handle to it and never a pointer: a cell with the
region's size and, behind an object only this file opens, where the bytes are. Every read and write goes
through a function here and is checked against the handle's own bounds, so a wrong index stops the machine
as a wrong address does in rt/bare/hw.c.

A byte array may be written in place when its reference count says nobody else holds it, and is copied
first when it does not. A region cannot be copied from under a second holder: what that holder would see
change is the memory itself. So there is one handle to a region's bytes, made by this file. Lean's
compiler refuses a program that uses a handle it has given away (`@*`, DirectCheck.lean), and every
function here that changes a region stops the machine if the handle arrives held by something else as
well, the way silo_hw_lend does.

There are two pools of buffers, all of one size:

  - the machine's own, in memory no device is told of. Nothing outside the machine changes it, so it may
    be read in place.
  - the memory devices reach, taken from the arena of rt/bare/hw.c. A region of it can be lent to a
    device. It is never read in place: a device can change it while it is read, lent or not. What a
    device wrote is copied out, once, into a region of the machine's own.

A buffer goes back to its pool, wiped, when the last handle into it is gone. Lean's runtime calls a
handle's finalizer for that, and so does the minimal one (Mini/Free.lean).

What is still not built: rt/bare has no pools, and nothing here turns a page of the machine's own into
one a device reaches or back. On this machine both pools are ordinary memory, and which is which is only
what these checks say.

Used by direct-test and direct-bench only.
*/
#include "machine_direct.c"

/* ---- Two pools of buffers ---- */

/* The bytes of one buffer: `Region.most` in Kernel/Region.lean. */
#define REGION_SIZE 8192
/* How many buffers a pool has, and how many handles there can be at once. */
#define REGION_BUFFERS 32
#define REGION_PIECES 128

struct pool {
    uint8_t * buffers[REGION_BUFFERS];  /* where each buffer is, once it has been made */
    uint16_t pieces[REGION_BUFFERS];    /* how many handles reach into each */
    uint16_t idle[REGION_BUFFERS];      /* the buffers no handle reaches into, last freed on top */
    uint16_t idle_count;
    uint16_t made;                      /* how many have been made so far */
};

static uint8_t own_memory[REGION_BUFFERS * REGION_SIZE];
static struct pool own_pool, device_pool;

/* A buffer of a pool that no handle reaches into, all zero. */
static uint16_t pool_take(struct pool * pool) {
    if (pool->idle_count > 0) return pool->idle[--pool->idle_count];
    if (pool->made == REGION_BUFFERS)
        rt_stop(pool == &device_pool ? "every buffer shared with devices is held"
                                     : "every buffer of the machine's own is held");
    uint8_t * buffer = pool == &device_pool ? (uint8_t *)(uintptr_t)silo_hw_alloc(REGION_SIZE)
                                            : own_memory + (size_t)pool->made * REGION_SIZE;
    if (buffer == NULL) rt_stop("no memory is left to share with devices");
    pool->buffers[pool->made] = buffer;
    return pool->made++;
}

/* ---- Handles ---- */

/* What a handle stands for: some of the bytes of one buffer. */
struct piece {
    uint8_t * base;
    size_t size;
    uint16_t buffer;
    uint8_t device;     /* in the memory devices reach, not the machine's own */
};

static struct piece pieces[REGION_PIECES];
static uint16_t piece_idle[REGION_PIECES];
static uint16_t piece_idle_count, piece_made;

/* How many handles there are: held in Lean, lent, or put away. And how many were ever made. */
static size_t regions_out, regions_made;

static struct pool * pool_of(struct piece const * piece) {
    return piece->device ? &device_pool : &own_pool;
}

/* A handle is gone. If it was the last into its buffer, the buffer goes back to its pool, wiped. */
static void piece_finish(void * data) {
    struct piece * piece = data;
    struct pool * pool = pool_of(piece);
    if (--pool->pieces[piece->buffer] == 0) {
        memset(pool->buffers[piece->buffer], 0, REGION_SIZE);
        pool->idle[pool->idle_count++] = piece->buffer;
    }
    piece_idle[piece_idle_count++] = (uint16_t)(piece - pieces);
    regions_out--;
}

static void piece_each(void * data, b_lean_obj_arg f) { (void)data; (void)f; }

static lean_external_class piece_class = { piece_finish, piece_each };

/* A handle to `size` bytes at `base`, in buffer `buffer` of a pool. It is what `structure Region` is in
Kernel/Region.lean: a cell holding the object only this file opens, and the size. */
static lean_object * handle_new(uint8_t device, uint16_t buffer, uint8_t * base, size_t size) {
    uint16_t index;
    if (piece_idle_count > 0) index = piece_idle[--piece_idle_count];
    else if (piece_made < REGION_PIECES) index = piece_made++;
    else rt_stop("more regions are held than the machine keeps count of");
    struct piece * piece = &pieces[index];
    piece->base = base;
    piece->size = size;
    piece->buffer = buffer;
    piece->device = device;
    pool_of(piece)->pieces[buffer]++;
    regions_out++;
    regions_made++;
    lean_object * handle = lean_alloc_ctor(0, 1, sizeof(size_t));
    lean_ctor_set(handle, 0, lean_alloc_external(&piece_class, piece));
    lean_ctor_set_usize(handle, 1, size);
    return handle;
}

static struct piece * piece_of(b_lean_obj_arg handle) {
    return lean_get_external_data(lean_ctor_get(handle, 0));
}

static lean_object * region_new(struct pool * pool, size_t size) {
    if (size > REGION_SIZE) rt_stop("a region was asked for that is larger than a buffer");
    uint16_t buffer = pool_take(pool);
    return handle_new(pool == &device_pool, buffer, pool->buffers[buffer], size);
}

lean_obj_res silo_region_new(size_t size) {
    return region_new(&own_pool, size);
}

lean_obj_res silo_device_region_new(size_t size) {
    return region_new(&device_pool, size);
}

size_t silo_regions_out(void) {
    return regions_out;
}

size_t silo_regions_made(void) {
    return regions_made;
}

/* ---- Reading and writing ---- */

/* Where `width` bytes at `i` of a piece are, with the check and the mask device_memory has. */
static uint8_t * piece_bytes(struct piece const * piece, size_t i, size_t width, char const * past) {
    if (i > piece->size || width > piece->size - i) rt_stop(past);
    return piece->base + in_bounds(i, piece->size - width + 1);
}

/* For reading in place, which only the machine's own memory allows. */
static uint8_t const * region_read(b_lean_obj_arg handle, size_t i, size_t width) {
    struct piece const * piece = piece_of(handle);
    if (piece->device) rt_stop("memory a device can change was read in place");
    return piece_bytes(piece, i, width, "a region was read past its end");
}

/* For writing, which needs the handle to be the only one: another holder would see the bytes change. */
static uint8_t * region_write(b_lean_obj_arg handle, size_t i, size_t width) {
    if (!lean_is_exclusive(handle)) rt_stop("a region was written while something else holds it");
    return piece_bytes(piece_of(handle), i, width, "a region was written past its end");
}

/* A number of 8, 16, 32 or 64 bits at `i`, read and written. A write gives the same handle back. */
#define REGION_NUMBER(bits)                                                                        \
    uint##bits##_t silo_region_get##bits(b_lean_obj_arg region, size_t i) {                        \
        uint##bits##_t value;                                                                      \
        memcpy(&value, region_read(region, i, sizeof value), sizeof value);                        \
        return value;                                                                              \
    }                                                                                              \
    lean_obj_res silo_region_set##bits(lean_obj_arg region, size_t i, uint##bits##_t value) {      \
        memcpy(region_write(region, i, sizeof value), &value, sizeof value);                       \
        return region;                                                                             \
    }

REGION_NUMBER(8)
REGION_NUMBER(16)
REGION_NUMBER(32)
REGION_NUMBER(64)

/* The first `count` bytes of `bytes`, written at `i`. */
lean_obj_res silo_region_fill(lean_obj_arg region, size_t i, b_lean_obj_arg bytes, size_t count) {
    if (count > lean_sarray_size(bytes)) rt_stop("a region was filled with more bytes than it was given");
    memcpy(region_write(region, i, count), lean_sarray_cptr(bytes), count);
    return region;
}

/* A copy of `count` bytes at `i`, as a byte array. */
lean_obj_res silo_region_extract(b_lean_obj_arg region, size_t i, size_t count) {
    uint8_t const * from = region_read(region, i, count);
    lean_object * bytes = lean_alloc_sarray(1, count, count);
    memcpy(lean_sarray_cptr(bytes), from, count);
    return bytes;
}

/* `size` bytes of device memory, copied to `i` of a region of the machine's own. The one way bytes a
device wrote are read: once, and after this where the device cannot reach them. */
lean_obj_res silo_hw_copy_out(uint64_t address, size_t size, lean_obj_arg into, size_t i) {
    uint8_t const * from = device_memory(address, size);
    if (piece_of(into)->device) rt_stop("what a device wrote was copied to where it can still change it");
    memcpy(region_write(into, i, size), from, size);
    return into;
}

/* ---- One region as two, and two as one ---- */

/* The first `n` bytes of a region and the rest of it, as two that are held apart. */
lean_obj_res silo_region_split(lean_obj_arg region, size_t n) {
    if (!lean_is_exclusive(region)) rt_stop("a region was split while something else holds it");
    struct piece * piece = piece_of(region);
    if (n > piece->size) rt_stop("a region was split past its end");
    lean_object * rest = handle_new(piece->device, piece->buffer, piece->base + n, piece->size - n);
    piece->size = n;
    lean_ctor_set_usize(region, 1, n);
    lean_object * both = lean_alloc_ctor(0, 2, 0);
    lean_ctor_set(both, 0, region);
    lean_ctor_set(both, 1, rest);
    return both;
}

/* Two regions that lie end to end in one buffer, as one. */
lean_obj_res silo_region_join(lean_obj_arg first, lean_obj_arg second) {
    if (!lean_is_exclusive(first) || !lean_is_exclusive(second))
        rt_stop("a region was joined to another while something else holds it");
    struct piece * a = piece_of(first);
    struct piece const * b = piece_of(second);
    if (a->device != b->device || a->buffer != b->buffer || a->base + a->size != b->base)
        rt_stop("two regions were joined that do not lie end to end");
    a->size += b->size;
    lean_ctor_set_usize(first, 1, a->size);
    lean_dec_ref(second);
    return first;
}

/* Gives a region back now. Dropping the handle does the same when Lean gets round to it; this is for
when it matters that nothing else holds it. */
lean_obj_res silo_region_release(lean_obj_arg region) {
    if (!lean_is_exclusive(region)) rt_stop("a region was given back while something else holds it");
    lean_dec_ref(region);
    return lean_box(0);
}

/* ---- Regions a device is lent ---- */

/* The regions that are with a device, or resting between two uses, by the entry they belong to. While
one is here nothing in Lean holds it. */
static lean_object * region_lent[DIRECT_KEYS];

/* Takes `region` for entry `key` and says where its bytes are, which is inside the arena. The device
will read or write `room` bytes there. */
uint64_t silo_region_lend(uint64_t key, size_t room, lean_obj_arg region) {
    if (key >= DIRECT_KEYS) rt_stop("a region was lent for an entry no queue has");
    if (!lean_is_exclusive(region)) rt_stop("a region was lent to a device while something else still holds it");
    struct piece const * piece = piece_of(region);
    if (!piece->device) rt_stop("a device was lent memory it cannot reach");
    if (piece->size < room) rt_stop("a region was lent to a device with less room than the device was told");
    if (region_lent[key] != NULL) rt_stop("a device was lent a second region for one entry");
    region_lent[key] = region;
    return (uint64_t)(uintptr_t)piece->base;
}

uint8_t silo_region_is_lent(uint64_t key) {
    return key < DIRECT_KEYS && region_lent[key] != NULL;
}

/* Gives back the region of entry `key`, as it was lent. Whatever the device says it wrote, the region is
no longer than it was. */
lean_obj_res silo_region_reclaim(uint64_t key) {
    if (key >= DIRECT_KEYS || region_lent[key] == NULL)
        rt_stop("a region was taken back for an entry that was lent none");
    lean_object * region = region_lent[key];
    region_lent[key] = NULL;
    return region;
}

/* ---- Regions put away ---- */

/* Regions of the machine's own that nothing in Lean holds for now, by a number their owner chose. */
#define REGION_PLACES 8
static lean_object * region_away[REGION_PLACES];

lean_obj_res silo_region_put_away(uint64_t place, lean_obj_arg region) {
    if (place >= REGION_PLACES) rt_stop("a region was put away where there is no place");
    if (!lean_is_exclusive(region)) rt_stop("a region was put away while something else holds it");
    if (region_away[place] != NULL) rt_stop("a region was put away where one already is");
    region_away[place] = region;
    return lean_box(0);
}

lean_obj_res silo_region_take_out(uint64_t place) {
    if (place >= REGION_PLACES || region_away[place] == NULL)
        rt_stop("a region was taken out that was not put away");
    lean_object * region = region_away[place];
    region_away[place] = NULL;
    return region;
}

/* ---- A new machine ---- */

/* A new machine: no region lent or put away, and none held. One that Lean still holds would reach into
an arena that has been handed out again, so that stops the machine. */
lean_obj_res silo_machine_region_reset(void) {
    for (size_t i = 0; i < DIRECT_KEYS; i++) {
        if (region_lent[i] != NULL) lean_dec_ref(region_lent[i]);
        region_lent[i] = NULL;
    }
    for (size_t i = 0; i < REGION_PLACES; i++) {
        if (region_away[i] != NULL) lean_dec_ref(region_away[i]);
        region_away[i] = NULL;
    }
    if (regions_out != 0) rt_stop("the machine was started again while a region was still held");
    memset(&device_pool, 0, sizeof device_pool);
    return silo_machine_direct_reset();
}
