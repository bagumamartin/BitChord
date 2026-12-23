//! Large blocks straight from the system, and straight back to it.
//!
//! A track change decodes whole songs and builds spectra worth tens of
//! megabytes each, all freed seconds later. The system allocator keeps freed
//! large blocks for reuse, still counted against the app — close to 200 MB
//! measured on macOS 27 — and `malloc_zone_pressure_relief` returns none of
//! them. Mapped directly, they are gone the moment they are dropped.

use std::alloc::{GlobalAlloc, Layout, System};
use std::ptr;

/// Below this the system allocator is faster and wastes less of the last page.
const LARGE: usize = 512 * 1024;

pub struct BigBlocks;

#[inline]
fn is_large(layout: &Layout) -> bool {
    // A mapping is page aligned; nothing here asks for more.
    layout.size() >= LARGE && layout.align() <= 4096
}

unsafe fn map(size: usize) -> *mut u8 {
    let block = unsafe {
        libc::mmap(
            ptr::null_mut(),
            size,
            libc::PROT_READ | libc::PROT_WRITE,
            libc::MAP_PRIVATE | libc::MAP_ANON,
            -1,
            0,
        )
    };
    if block == libc::MAP_FAILED { ptr::null_mut() } else { block.cast() }
}

unsafe impl GlobalAlloc for BigBlocks {
    unsafe fn alloc(&self, layout: Layout) -> *mut u8 {
        if is_large(&layout) {
            unsafe { map(layout.size()) }
        } else {
            unsafe { System.alloc(layout) }
        }
    }

    unsafe fn alloc_zeroed(&self, layout: Layout) -> *mut u8 {
        if is_large(&layout) {
            // Fresh pages are already zero.
            unsafe { map(layout.size()) }
        } else {
            unsafe { System.alloc_zeroed(layout) }
        }
    }

    unsafe fn dealloc(&self, block: *mut u8, layout: Layout) {
        if is_large(&layout) {
            unsafe { libc::munmap(block.cast(), layout.size()) };
        } else {
            unsafe { System.dealloc(block, layout) }
        }
    }

    unsafe fn realloc(&self, block: *mut u8, layout: Layout, size: usize) -> *mut u8 {
        // Which side a block is on follows from its size, so a small block that
        // stays small is the only one the system allocator may resize.
        let grown = unsafe { Layout::from_size_align_unchecked(size, layout.align()) };
        if !is_large(&layout) && !is_large(&grown) {
            return unsafe { System.realloc(block, layout, size) };
        }
        let moved = unsafe { self.alloc(grown) };
        if !moved.is_null() {
            unsafe {
                ptr::copy_nonoverlapping(block, moved, layout.size().min(size));
                self.dealloc(block, layout);
            }
        }
        moved
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn contents_survive_crossing_the_threshold_both_ways() {
        let mut bytes: Vec<u8> = (0..1000u32).map(|n| n as u8).collect();
        for _ in 0..12 {
            bytes.reserve_exact(bytes.len());
            bytes.extend_from_within(..);
        }
        assert!(bytes.len() > LARGE * 4);
        assert!(bytes.iter().enumerate().all(|(i, b)| *b == ((i % 1000) as u32) as u8));
        bytes.truncate(1000);
        bytes.shrink_to_fit();
        assert_eq!(bytes, (0..1000u32).map(|n| n as u8).collect::<Vec<_>>());
    }

    #[test]
    fn zeroed_blocks_are_zero_after_reuse() {
        for _ in 0..4 {
            let mut block = vec![0u8; LARGE * 3];
            assert!(block.iter().all(|b| *b == 0));
            block.fill(7);
        }
    }

    #[test]
    fn blocks_are_shared_between_threads() {
        let block = vec![3u32; LARGE];
        let sum = std::thread::spawn(move || block.iter().map(|v| *v as u64).sum::<u64>()).join().unwrap();
        assert_eq!(sum, 3 * LARGE as u64);
    }
}
