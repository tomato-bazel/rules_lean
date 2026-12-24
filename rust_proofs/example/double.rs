//! Twice a number, or the largest number if that does not fit.
pub fn double(n: u32) -> u32 {
    if n > u32::MAX / 2 {
        u32::MAX
    } else {
        n * 2
    }
}
