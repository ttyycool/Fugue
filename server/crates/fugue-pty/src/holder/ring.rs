//! A holder's recent output: the last `cap` bytes, each numbered by its position in everything the
//! terminal has written since it started (`start()..end()`).

use std::collections::VecDeque;

pub struct Ring {
    buf: VecDeque<u8>,
    cap: usize,
    start: u64,
}

impl Ring {
    /// Grows as output comes, up to `cap` bytes (an idle terminal keeps little).
    pub fn new(cap: usize) -> Self {
        Self { buf: VecDeque::new(), cap: cap.max(1), start: 0 }
    }

    /// A ring handed over by an earlier holder: `data` starting at sequence number `start`.
    pub fn restore(cap: usize, start: u64, data: &[u8]) -> Self {
        let mut ring = Self { buf: VecDeque::new(), cap: cap.max(1), start };
        let skip = data.len().saturating_sub(ring.cap);
        ring.start += skip as u64;
        ring.buf.extend(&data[skip..]);
        ring
    }

    /// The bytes kept, oldest first.
    pub fn contents(&self) -> Vec<u8> {
        let (a, b) = self.buf.as_slices();
        let mut out = Vec::with_capacity(self.buf.len());
        out.extend_from_slice(a);
        out.extend_from_slice(b);
        out
    }

    pub fn capacity(&self) -> usize {
        self.cap
    }

    /// The sequence number of the oldest byte kept.
    pub fn start(&self) -> u64 {
        self.start
    }

    /// The sequence number the next byte will have.
    pub fn end(&self) -> u64 {
        self.start + self.buf.len() as u64
    }

    pub fn push(&mut self, data: &[u8]) {
        if data.len() >= self.cap {
            let skip = data.len() - self.cap;
            self.start = self.end() + skip as u64;
            self.buf.clear();
            self.buf.extend(&data[skip..]);
            return;
        }
        let over = (self.buf.len() + data.len()).saturating_sub(self.cap);
        if over > 0 {
            self.buf.drain(..over);
            self.start += over as u64;
        }
        self.buf.extend(data);
    }

    /// Up to `max` bytes from sequence number `seq` (or from the oldest kept, when `seq` is older),
    /// appended to `out`. Returns the sequence number of the first byte appended.
    pub fn copy_from(&self, seq: u64, max: usize, out: &mut Vec<u8>) -> u64 {
        let from = seq.clamp(self.start, self.end());
        let offset = (from - self.start) as usize;
        let len = (self.buf.len() - offset).min(max);
        let (a, b) = self.buf.as_slices();
        if offset < a.len() {
            let take = len.min(a.len() - offset);
            out.extend_from_slice(&a[offset..offset + take]);
            out.extend_from_slice(&b[..len - take]);
        } else {
            let o = offset - a.len();
            out.extend_from_slice(&b[o..o + len]);
        }
        from
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn read(ring: &Ring, seq: u64, max: usize) -> (u64, Vec<u8>) {
        let mut out = Vec::new();
        let from = ring.copy_from(seq, max, &mut out);
        (from, out)
    }

    #[test]
    fn keeps_the_last_bytes_with_their_sequence_numbers() {
        let mut ring = Ring::new(8);
        ring.push(b"abcde");
        assert_eq!((ring.start(), ring.end()), (0, 5));
        assert_eq!(read(&ring, 2, 100), (2, b"cde".to_vec()));
        ring.push(b"fghij");
        // 10 bytes written, 8 kept: "cdefghij".
        assert_eq!((ring.start(), ring.end()), (2, 10));
        assert_eq!(read(&ring, 0, 100), (2, b"cdefghij".to_vec()));
        assert_eq!(read(&ring, 4, 3), (4, b"efg".to_vec()));
        assert_eq!(read(&ring, 10, 3), (10, Vec::new()));
        assert_eq!(read(&ring, 99, 3), (10, Vec::new()));
    }

    #[test]
    fn a_write_longer_than_the_ring_keeps_its_end() {
        let mut ring = Ring::new(4);
        ring.push(b"xy");
        ring.push(b"0123456789");
        assert_eq!((ring.start(), ring.end()), (8, 12));
        assert_eq!(read(&ring, 0, 100), (8, b"6789".to_vec()));
    }

    #[test]
    fn reads_across_the_wrap() {
        let mut ring = Ring::new(6);
        for chunk in [&b"abcd"[..], b"ef", b"gh", b"ij"] {
            ring.push(chunk);
        }
        assert_eq!(read(&ring, 0, 100), (4, b"efghij".to_vec()));
        assert_eq!(read(&ring, 5, 4), (5, b"fghi".to_vec()));
    }
}
