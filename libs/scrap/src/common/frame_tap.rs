//! A second consumer for the captured screen, next to the remote desktop one.
//!
//! The remote desktop path hands over a pointer and the first reader wins, so
//! it cannot be shared. This one keeps its own copy, made while the image is
//! still valid, and at most once per `min_interval`.

use std::time::{Duration, Instant};

#[derive(Default, Debug, PartialEq)]
pub struct TapFrame {
    pub data: Vec<u8>,
    pub width: usize,
    pub height: usize,
    /// Bytes per row, which can exceed `width * 4`.
    pub stride: usize,
}

#[derive(Default)]
pub struct FrameTap {
    /// `None` while nobody listens: offering a frame then costs nothing.
    min_interval: Option<Duration>,
    last_copy: Option<Instant>,
    frame: TapFrame,
    fresh: bool,
}

impl FrameTap {
    pub fn set_interval(&mut self, min_interval: Option<Duration>) {
        *self = Self {
            min_interval,
            ..Default::default()
        };
    }

    /// Returns false when the frame came too soon and is still owed. The caller
    /// must offer it again later: the screen may not change any more, and then
    /// this was its final content.
    pub fn offer(
        &mut self,
        data: &[u8],
        width: usize,
        height: usize,
        stride: usize,
        now: Instant,
    ) -> bool {
        let Some(min_interval) = self.min_interval else {
            return true;
        };
        if width == 0 || height == 0 || stride < width * 4 {
            return true;
        }
        // The last row may come without its padding.
        let needed = stride * (height - 1) + width * 4;
        if data.len() < needed {
            return true;
        }
        if let Some(last) = self.last_copy {
            if now.saturating_duration_since(last) < min_interval {
                return false;
            }
        }
        self.frame.data.clear();
        self.frame.data.extend_from_slice(&data[..needed]);
        self.frame.width = width;
        self.frame.height = height;
        self.frame.stride = stride;
        self.fresh = true;
        self.last_copy = Some(now);
        true
    }

    /// Swaps the newest frame into `out`, whose buffer is reused.
    pub fn take(&mut self, out: &mut TapFrame) -> bool {
        if !self.fresh {
            return false;
        }
        self.fresh = false;
        std::mem::swap(&mut self.frame, out);
        true
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const INTERVAL: Duration = Duration::from_millis(100);

    fn tap() -> FrameTap {
        let mut tap = FrameTap::default();
        tap.set_interval(Some(INTERVAL));
        tap
    }

    #[test]
    fn an_idle_tap_neither_copies_nor_asks_again() {
        let mut tap = FrameTap::default();
        assert!(tap.offer(&[1; 16], 2, 2, 8, Instant::now()));
        assert!(!tap.take(&mut TapFrame::default()));
    }

    #[test]
    fn a_frame_that_came_too_soon_stays_owed_until_it_is_offered_again() {
        let mut tap = tap();
        let start = Instant::now();
        let mut out = TapFrame::default();
        assert!(tap.offer(&[1; 16], 2, 2, 8, start));
        assert!(!tap.offer(&[2; 16], 2, 2, 8, start + INTERVAL / 2));
        assert!(tap.take(&mut out));
        assert_eq!(out.data, [1; 16]);
        assert!(tap.offer(&[2; 16], 2, 2, 8, start + INTERVAL));
        assert!(tap.take(&mut out));
        assert_eq!(out.data, [2; 16]);
        assert!(!tap.take(&mut out), "each frame is delivered once");
    }

    #[test]
    fn a_buffer_that_does_not_match_its_size_is_never_read() {
        let mut tap = tap();
        let now = Instant::now();
        assert!(tap.offer(&[1; 15], 2, 2, 8, now));
        assert!(tap.offer(&[1; 16], 2, 2, 7, now));
        assert!(tap.offer(&[], 0, 0, 0, now));
        assert!(!tap.take(&mut TapFrame::default()));
        // Without the padding of the last row it is complete.
        assert!(tap.offer(&[1; 20], 2, 2, 12, now));
        assert!(tap.take(&mut TapFrame::default()));
    }

    #[test]
    fn switching_off_drops_the_pending_frame() {
        let mut tap = tap();
        tap.offer(&[1; 16], 2, 2, 8, Instant::now());
        tap.set_interval(None);
        assert!(!tap.take(&mut TapFrame::default()));
    }
}
