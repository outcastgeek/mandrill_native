#![doc = "Reusable C-ABI ownership and slice contracts for native artifacts."]

use std::slice;

/// C-compatible immutable view into storage owned by the caller.
///
/// This descriptor carries no Rust lifetime or ownership; copying it does not
/// extend the allocation lifetime. Validate it with `as_slice` at the boundary.
#[repr(C)]
#[derive(Clone, Copy)]
pub struct BorrowedSlice<T> {
    /// Address of the first element, or null for an empty view.
    pub data: *const T,
    /// Number of initialized elements exposed by the view.
    pub length: usize,
}

impl<T> BorrowedSlice<T> {
    #[must_use]
    /// Describe a slice without retaining its allocation or encoding its lifetime.
    pub const fn from_slice(value: &[T]) -> Self {
        Self {
            data: if value.is_empty() {
                std::ptr::null()
            } else {
                value.as_ptr()
            },
            length: value.len(),
        }
    }

    /// Borrows the referenced values without copying or taking ownership.
    ///
    /// # Safety
    /// For a non-zero length, `data` must point to `length` initialized values
    /// which remain immutable for the returned lifetime.
    ///
    /// # Errors
    /// Returns an error if `data` is null and `length` is non-zero.
    pub const unsafe fn as_slice<'a>(self) -> Result<&'a [T], &'static str> {
        if self.length == 0 {
            return Ok(&[]);
        }
        if self.data.is_null() {
            return Err("null C view with non-zero length");
        }
        Ok(unsafe { slice::from_raw_parts(self.data, self.length) })
    }
}

/// C-compatible descriptor for caller-owned mutable storage.
///
/// Copies describe the same buffer and must not be used to create overlapping
/// mutable borrows. The initialized prefix is `length`; `capacity` bounds it.
#[repr(C)]
#[derive(Clone, Copy)]
pub struct MutableSlice<T> {
    /// Address of the caller's buffer; never freed by this descriptor.
    pub data: *mut T,
    /// Number of initialized elements exposed by the view.
    pub length: usize,
    /// Number of element slots the caller makes available.
    pub capacity: usize,
}

impl<T> MutableSlice<T> {
    /// Borrows the initialized portion of a caller-owned output buffer.
    ///
    /// # Safety
    /// `data` must identify `capacity` writable, properly aligned values and
    /// the caller must grant exclusive access for the returned lifetime.
    ///
    /// # Errors
    /// Returns an error if `length` exceeds `capacity`, or if `data` is null
    /// while `capacity` is non-zero.
    pub const unsafe fn as_mut_slice<'a>(self) -> Result<&'a mut [T], &'static str> {
        if self.length > self.capacity {
            return Err("length exceeds capacity");
        }
        if self.capacity == 0 {
            return Ok(&mut []);
        }
        if self.data.is_null() {
            return Err("null C buffer with non-zero capacity");
        }
        Ok(unsafe { slice::from_raw_parts_mut(self.data, self.length) })
    }
}

/// Run a fallible Rust body while containing unwinding at a native boundary.
///
/// Errors and caught panics become `None`. Panic payloads are retired under
/// repeated unwind guards because their destructors may themselves panic.
pub fn catch_ffi<T>(body: impl FnOnce() -> Result<T, &'static str>) -> Option<T> {
    match std::panic::catch_unwind(std::panic::AssertUnwindSafe(body)) {
        Ok(result) => result.ok(),
        Err(mut payload) => {
            while let Err(next) =
                std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| drop(payload)))
            {
                payload = next;
            }
            None
        }
    }
}

#[cfg(test)]
/// C-layout slice validation, shared backing mutation, and guarded panic payload retirement contracts.
mod tests {
    use super::{BorrowedSlice, MutableSlice, catch_ffi};

    #[test]
    /// Check that descriptors preserve structured element layout and mutation reaches caller storage.
    fn arbitrary_struct_views_are_borrowed_and_mutated() {
        #[repr(C)]
        #[derive(Clone, Copy, Debug, PartialEq)]
        /// C-layout fixture confirming slice descriptors preserve multi-field element layout.
        struct Item {
            /// First fixture field used to confirm caller-visible mutation.
            id: u32,
            /// Aligned floating-point fixture field exercising non-byte element layout.
            weight: f64,
        }
        let mut values = [Item { id: 1, weight: 2.0 }, Item { id: 2, weight: 3.0 }];
        let borrowed = BorrowedSlice::from_slice(&values);
        assert_eq!(unsafe { borrowed.as_slice() }.ok(), Some(values.as_slice()));
        let output = MutableSlice {
            data: values.as_mut_ptr(),
            length: values.len(),
            capacity: values.len(),
        };
        let view = unsafe { output.as_mut_slice() };
        assert!(view.is_ok());
        if let Ok(items) = view
            && let Some(first) = items.first_mut()
        {
            first.id = 7;
        }
        assert_eq!(values[0].id, 7);
    }

    #[test]
    /// Check that successful values cross the boundary and explicit failures do not.
    fn ffi_boundary_contains_errors() {
        assert_eq!(catch_ffi(|| Ok::<_, &'static str>(3)), Some(3));
        assert_eq!(catch_ffi(|| Err::<u32, _>("error")), None);
    }

    #[test]
    /// Exercise panic payload destructors that replace the active panic during retirement.
    fn ffi_boundary_retires_nested_panicking_payloads() {
        use std::sync::Arc;
        use std::sync::atomic::{AtomicUsize, Ordering};

        /// Panic payload whose destructor starts another unwind to test guarded retirement.
        struct Payload {
            /// Shared destructor counter retained across nested panic payloads.
            drops: Arc<AtomicUsize>,
            /// Select whether this destructor first spawns another counted payload panic.
            nested: bool,
        }
        impl Drop for Payload {
            fn drop(&mut self) {
                self.drops.fetch_add(1, Ordering::SeqCst);
                if self.nested {
                    std::panic::resume_unwind(Box::new(Self {
                        drops: Arc::clone(&self.drops),
                        nested: false,
                    }));
                }
                std::panic::resume_unwind(Box::new("secondary payload destructor"));
            }
        }

        let drops = Arc::new(AtomicUsize::new(0));
        let payload = Payload {
            drops: Arc::clone(&drops),
            nested: true,
        };
        assert_eq!(
            catch_ffi::<u32>(|| std::panic::resume_unwind(Box::new(payload))),
            None
        );
        assert_eq!(drops.load(Ordering::SeqCst), 2);
        assert_eq!(catch_ffi(|| Ok::<_, &'static str>(7_u32)), Some(7));
        assert_eq!(catch_ffi(|| Err::<u32, _>("error")), None);
    }
}
