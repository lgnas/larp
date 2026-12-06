//! The title's 16-bit-indexed range allocator (node array at +0x908f020,
//! build 1.0.2.1): two load-time corrections for a race in the title's own
//! code that ends long sessions with a hang (the list becomes a cycle; with
//! the title's watchdog on, its null write at `+0x2215c35` follows) or with
//! an access violation at `+0xad533c` or `+0x2626911` (a dangling -1 link,
//! seen as `0x4fffffffb` in a register).
//!
//! Ported from VIctory-xmem (lobomfz/VIctory-xmem#466, vMohammad24,
//! `crates/victory-loader/src/range_allocator.rs`), on this loader's
//! detour and patch (`larp_loader::detour`, `larp_loader::patch`).
//!
//! - `+0xbc0380` (slot ensure) reads a slot's sizes without the allocator's
//!   recursive lock (`+0x76b8e70`, taken by `+0x4b40`, released by
//!   `+0x4d9dab0`), then calls the free and allocate helpers (`+0xbc04d0`,
//!   `+0xbc0530`, `+0xbc05b0`, `+0xbc0670`), each of which takes and
//!   releases that lock around itself, and ends in a jump to `+0xbc0750`.
//!   Two workers on the same slot can both pass the size check and write
//!   over a live node. The detour holds the lock across the whole function;
//!   the lock is recursive, so the helpers' own locking is unchanged.
//! - `+0xad52d0` (`is_free_node`) answers true for index 0xffff (-1): it
//!   compares for equality with the list heads at `+0x908f030` and
//!   `+0x908f032` only. `je` to `jbe` at `+0xad52e2` makes every index at or
//!   past the first head read as not free.
//!
//! `LARP_RANGE_ALLOCATOR_FIX=0` leaves the title's code as it is.

use std::sync::atomic::{AtomicUsize, Ordering};

/// The one build these offsets are for (1.0.2.1).
const BUILD: &str = "b99f876b74d4a77f03af5f878223b27bd647b5c35a79d5decd9f716504239e93";

/// `sub_140BC0380(this, size, slot)`: slot ensure/resize.
const SLOT_ENSURE: usize = 0xbc_0380;
/// Its first instructions, displaced by the detour's jump: no relative
/// branch, no RIP-relative operand, no branch target.
const SLOT_ENSURE_ENTRY: &[u8] = &[
    0x56, // push rsi
    0x57, // push rdi
    0x55, // push rbp
    0x53, // push rbx
    0x48, 0x83, 0xec, 0x28, // sub rsp, 0x28
];

/// The allocator's recursive lock and the title's lock and unlock of it.
const LOCK: usize = 0x76b_8e70;
const LOCK_TAKE: usize = 0x4b40;
const LOCK_RELEASE: usize = 0x4d9_dab0;
/// What the title's lock and unlock begin with, compared before the detour
/// is placed: another build is left alone.
const LOCK_TAKE_ENTRY: &[u8] = &[0x41, 0x57, 0x41, 0x56, 0x56, 0x57, 0x55, 0x53, 0x48, 0x83, 0xec, 0x28];
const LOCK_RELEASE_ENTRY: &[u8] = &[0x48, 0x8b, 0x01, 0xff, 0x49, 0x10, 0x75, 0x2a];

/// `cmp word ptr [rip+0x85b9d4e], cx; je +0xa` in `is_free_node`
/// (`+0xad52d0`), and the same with `jbe`.
const FREE_NODE_CHECK: usize = 0xad_52db;
const FREE_NODE_CHECK_OLD: &[u8] = &[0x66, 0x39, 0x0d, 0x4e, 0x9d, 0x5b, 0x08, 0x74, 0x0a];
const FREE_NODE_CHECK_NEW: &[u8] = &[0x66, 0x39, 0x0d, 0x4e, 0x9d, 0x5b, 0x08, 0x76, 0x0a];

type SlotEnsure = unsafe extern "system" fn(usize, u32, usize) -> usize;
type LockCall = unsafe extern "system" fn(usize);

/// The image's base and slot ensure as it was.
static BASE: AtomicUsize = AtomicUsize::new(0);
static ORIGINAL: AtomicUsize = AtomicUsize::new(0);

/// In place of slot ensure: the function as it was, under the allocator's
/// lock. Runs on title threads only (the lock reads the title's TLS).
unsafe extern "system" fn slot_ensure_locked(this: usize, size: u32, slot: usize) -> usize {
    let base = BASE.load(Ordering::Acquire);
    // SAFETY: `BASE` and `ORIGINAL` are stored before the first call can
    // reach the hook (`larp_loader::detour` stores the original before it
    // writes the jump), and the three functions were compared with the image.
    unsafe {
        let take: LockCall = std::mem::transmute(base + LOCK_TAKE);
        let release: LockCall = std::mem::transmute(base + LOCK_RELEASE);
        let original: SlotEnsure = std::mem::transmute(ORIGINAL.load(Ordering::Acquire));
        take(base + LOCK);
        let ret = original(this, size, slot);
        release(base + LOCK);
        ret
    }
}

/// Applies both corrections to the image at `base`, if it is the build they
/// are for. Call before the title runs.
pub fn apply(blake3_hex: &str, base: usize) {
    if std::env::var("LARP_RANGE_ALLOCATOR_FIX").is_ok_and(|v| v.trim() == "0") {
        tracing::info!("range allocator: LARP_RANGE_ALLOCATOR_FIX=0, the title's code is left as it is");
        return;
    }
    if !blake3_hex.eq_ignore_ascii_case(BUILD) {
        tracing::warn!("range allocator: none for this build; the title's allocator race is left as it is");
        return;
    }
    // SAFETY: the offsets are for this exact image (its hash), mapped at
    // `base`, and no title code runs yet.
    unsafe {
        match larp_loader::patch(base + FREE_NODE_CHECK, FREE_NODE_CHECK_OLD, FREE_NODE_CHECK_NEW) {
            Ok(()) => tracing::info!("range allocator: is_free_node rejects indices past the heads (title+{FREE_NODE_CHECK:#x})"),
            Err(e) => tracing::warn!("range allocator: is_free_node at title+{FREE_NODE_CHECK:#x} not patched: {e}"),
        }
        let same = |rva: usize, bytes: &[u8]| std::slice::from_raw_parts((base + rva) as *const u8, bytes.len()) == bytes;
        if !same(LOCK_TAKE, LOCK_TAKE_ENTRY) || !same(LOCK_RELEASE, LOCK_RELEASE_ENTRY) {
            tracing::warn!("range allocator: the title's lock is not where it is in 1.0.2.1; slot ensure is left unlocked");
            return;
        }
        BASE.store(base, Ordering::Release);
        let hook = slot_ensure_locked as *const () as usize;
        match larp_loader::detour(base + SLOT_ENSURE, SLOT_ENSURE_ENTRY, &[], hook, &ORIGINAL) {
            Ok(()) => tracing::info!("range allocator: slot ensure runs under the allocator's lock (title+{SLOT_ENSURE:#x})"),
            Err(e) => tracing::warn!("range allocator: slot ensure at title+{SLOT_ENSURE:#x} not placed: {e}"),
        }
    }
}
