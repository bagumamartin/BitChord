//! In-place radix-2 FFT of 4096 points, for the stem separator and the cut.
//! Port of upstream `KaraokeFft.kt`: the inverse is scaled by 1/N, the tables
//! are shared and read-only, and the caller owns the arrays.

use std::sync::OnceLock;

pub const SIZE: usize = 4096;

struct Tables {
    cos: [f32; SIZE / 2],
    sin: [f32; SIZE / 2],
    reversed: [u16; SIZE],
}

fn tables() -> &'static Tables {
    static TABLES: OnceLock<Tables> = OnceLock::new();
    TABLES.get_or_init(|| {
        let mut cos = [0.0f32; SIZE / 2];
        let mut sin = [0.0f32; SIZE / 2];
        for (i, (c, s)) in cos.iter_mut().zip(sin.iter_mut()).enumerate() {
            // f64 trigonometry narrowed to f32, as upstream's Double cos/sin
            // .toFloat() does, so both sides produce the same twiddles.
            let angle = 2.0 * std::f64::consts::PI * i as f64 / SIZE as f64;
            *c = angle.cos() as f32;
            *s = angle.sin() as f32;
        }
        let mut reversed = [0u16; SIZE];
        let mut j: u32 = 0;
        for i in 1..SIZE {
            let mut bit = (SIZE >> 1) as u32;
            while j & bit != 0 {
                j ^= bit;
                bit >>= 1;
            }
            j ^= bit;
            reversed[i] = j as u16;
        }
        Tables { cos, sin, reversed }
    })
}

/// In-place transform of `re`/`im` (both [`SIZE`] long). `inverse` scales the
/// output by 1/N.
pub fn transform(re: &mut [f32], im: &mut [f32], inverse: bool) {
    debug_assert_eq!(re.len(), SIZE);
    debug_assert_eq!(im.len(), SIZE);
    let tables = tables();
    for i in 0..SIZE {
        let j = tables.reversed[i] as usize;
        if i < j {
            re.swap(i, j);
            im.swap(i, j);
        }
    }
    let sign = if inverse { 1.0f32 } else { -1.0f32 };
    let mut length = 2usize;
    while length <= SIZE {
        let half = length / 2;
        let stride = SIZE / length;
        let mut start = 0usize;
        while start < SIZE {
            for k in 0..half {
                let wr = tables.cos[k * stride];
                let wi = sign * tables.sin[k * stride];
                let a = start + k;
                let b = a + half;
                let tr = re[b] * wr - im[b] * wi;
                let ti = re[b] * wi + im[b] * wr;
                re[b] = re[a] - tr;
                im[b] = im[a] - ti;
                re[a] += tr;
                im[a] += ti;
            }
            start += length;
        }
        length <<= 1;
    }
    if inverse {
        for i in 0..SIZE {
            re[i] /= SIZE as f32;
            im[i] /= SIZE as f32;
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn round_trip_restores_the_input() {
        let mut re: Vec<f32> = (0..SIZE).map(|i| (i as f32 * 0.01).sin()).collect();
        let mut im = vec![0.0f32; SIZE];
        let original = re.clone();
        transform(&mut re, &mut im, false);
        transform(&mut re, &mut im, true);
        for (a, b) in re.iter().zip(original.iter()) {
            assert!((a - b).abs() < 1e-4, "round trip drifted: {a} vs {b}");
        }
    }

    #[test]
    fn forward_matches_a_naive_dft() {
        let mut re = vec![0.0f32; SIZE];
        let mut im = vec![0.0f32; SIZE];
        for i in 0..SIZE {
            re[i] = (i as f32 * 0.037).cos() * 0.5;
        }
        let input = re.clone();
        transform(&mut re, &mut im, false);
        // Bin 64 of a naive DFT over a handful of points, compared loosely:
        // the radix-2 result must agree with the definition.
        for &bin in &[0usize, 1, 64, 1000, 2048] {
            let mut expected_re = 0.0f64;
            let mut expected_im = 0.0f64;
            for (n, &x) in input.iter().enumerate() {
                let angle = -2.0 * std::f64::consts::PI * bin as f64 * n as f64 / SIZE as f64;
                expected_re += x as f64 * angle.cos();
                expected_im += x as f64 * angle.sin();
            }
            assert!(
                (re[bin] as f64 - expected_re).abs() < 1e-1,
                "bin {bin}: {} vs {expected_re}",
                re[bin]
            );
            assert!(
                (im[bin] as f64 - expected_im).abs() < 1e-1,
                "bin {bin}: {} vs {expected_im}",
                im[bin]
            );
        }
    }
}
