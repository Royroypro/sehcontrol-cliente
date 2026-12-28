//! The sound track of ScreenCam: G.711 A-law, 8 kHz mono, which is what the
//! recorders of IP cameras expect (RFC 3551, static payload type 8).

use std::time::Duration;

/// Of the samples Android delivers.
const CAPTURE_RATE: usize = 48_000;
pub const SAMPLE_RATE: usize = 8_000;
const FACTOR: usize = CAPTURE_RATE / SAMPLE_RATE;
/// 20 ms, the customary size.
pub const PACKET_SAMPLES: usize = SAMPLE_RATE / 50;
const PAYLOAD_TYPE_PCMA: u8 = 8;
/// How far the clock of the samples may drift from the one of the picture.
const MAX_DRIFT: i64 = SAMPLE_RATE as i64 / 5;

const TAPS: usize = 96;
/// Under half of `SAMPLE_RATE`: anything above it would fold back as noise.
const CUTOFF: f32 = 3_600.0;

/// Brings the captured sound down to `SAMPLE_RATE`.
pub struct Downsampler {
    filter: Vec<f32>,
    pending: Vec<f32>,
}

impl Downsampler {
    pub fn new() -> Self {
        use std::f32::consts::PI;
        let mut filter: Vec<f32> = (0..TAPS)
            .map(|i| {
                let x = i as f32 - (TAPS - 1) as f32 / 2.0;
                let window = 0.54 - 0.46 * (2.0 * PI * i as f32 / (TAPS - 1) as f32).cos();
                // TAPS is even, so x is never zero.
                (2.0 * PI * CUTOFF / CAPTURE_RATE as f32 * x).sin() / x * window
            })
            .collect();
        let sum: f32 = filter.iter().sum();
        filter.iter_mut().for_each(|tap| *tap /= sum);
        Self {
            filter,
            pending: Vec::new(),
        }
    }

    pub fn push(&mut self, samples: &[i16], out: &mut Vec<i16>) {
        self.pending.extend(samples.iter().map(|&s| s as f32));
        let mut at = 0;
        while at + TAPS <= self.pending.len() {
            let value: f32 = self.pending[at..at + TAPS]
                .iter()
                .zip(&self.filter)
                .map(|(sample, tap)| sample * tap)
                .sum();
            // The cast saturates.
            out.push(value.round() as i16);
            at += FACTOR;
        }
        self.pending.drain(..at);
    }
}

fn alaw(sample: i16) -> u8 {
    let mut code = (if sample < 0 { !sample } else { sample }) >> 4;
    if code > 15 {
        let mut exponent = 1;
        while code > 31 {
            code >>= 1;
            exponent += 1;
        }
        code = code - 16 + (exponent << 4);
    }
    let sign = if sample < 0 { 0 } else { 0x80 };
    (code as u8 | sign) ^ 0x55
}

/// Counts samples, so that the sound plays evenly, and follows the clock of the
/// picture when some are missing or the two drift apart.
#[derive(Default)]
struct Clock {
    next: Option<i64>,
}

impl Clock {
    /// The timestamp of the next packet, and whether it follows a gap.
    fn tick(&mut self, elapsed: Duration) -> (u32, bool) {
        let now = (elapsed.as_secs_f64() * SAMPLE_RATE as f64) as i64;
        let (timestamp, gap) = match self.next {
            Some(next) if (next - now).abs() <= MAX_DRIFT => (next, false),
            _ => (now, true),
        };
        self.next = Some(timestamp + PACKET_SAMPLES as i64);
        (timestamp as u32, gap)
    }
}

pub struct AudioPayloader {
    seq: u16,
    ssrc: u32,
    clock: Clock,
}

impl AudioPayloader {
    pub fn new() -> Self {
        Self {
            seq: hbb_common::rand::random(),
            ssrc: hbb_common::rand::random(),
            clock: Clock::default(),
        }
    }

    pub fn ssrc(&self) -> u32 {
        self.ssrc
    }

    pub fn next_seq(&self) -> u16 {
        self.seq
    }

    /// One RTP packet and its timestamp. `elapsed` is the clock of the picture.
    pub fn packetize(&mut self, samples: &[i16], elapsed: Duration) -> (u32, Vec<u8>) {
        let (timestamp, gap) = self.clock.tick(elapsed);
        let mut packet = Vec::with_capacity(super::rtp::RTP_HEADER_LEN + samples.len());
        packet.push(0x80);
        packet.push(PAYLOAD_TYPE_PCMA | if gap { 0x80 } else { 0 });
        packet.extend_from_slice(&self.seq.to_be_bytes());
        packet.extend_from_slice(&timestamp.to_be_bytes());
        packet.extend_from_slice(&self.ssrc.to_be_bytes());
        packet.extend(samples.iter().map(|&sample| alaw(sample)));
        self.seq = self.seq.wrapping_add(1);
        (timestamp, packet)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn decode(code: u8) -> i32 {
        let code = code ^ 0x55;
        let exponent = (code >> 4) & 7;
        let mantissa = ((code & 15) as i32) << 4;
        let value = match exponent {
            0 => mantissa + 8,
            _ => (mantissa + 0x108) << (exponent - 1),
        };
        if code & 0x80 != 0 {
            value
        } else {
            -value
        }
    }

    #[test]
    fn alaw_matches_the_standard_and_decodes_to_nearly_the_same() {
        assert_eq!((alaw(0), alaw(-1)), (0xD5, 0x55));
        assert_eq!((alaw(i16::MAX), alaw(i16::MIN)), (0xAA, 0x2A));
        for sample in i16::MIN..=i16::MAX {
            let sample_i32 = sample as i32;
            let error = (decode(alaw(sample)) - sample_i32).abs();
            assert!(error <= 16 + sample_i32.abs() / 32, "{sample}: {error}");
        }
    }

    fn level_after(frequency: f32) -> f32 {
        let input: Vec<i16> = (0..CAPTURE_RATE)
            .map(|i| {
                let phase = i as f32 * frequency / CAPTURE_RATE as f32;
                ((phase * 2.0 * std::f32::consts::PI).sin() * 10_000.0) as i16
            })
            .collect();
        let mut out = Vec::new();
        let mut downsampler = Downsampler::new();
        // In the odd pieces it may come.
        input
            .chunks(701)
            .for_each(|part| downsampler.push(part, &mut out));
        assert!((SAMPLE_RATE - 20..=SAMPLE_RATE).contains(&out.len()));
        let energy: f32 = out.iter().map(|&s| (s as f32).powi(2)).sum();
        (energy / out.len() as f32).sqrt() / (10_000.0 / 2f32.sqrt())
    }

    #[test]
    fn voices_pass_and_what_does_not_fit_is_removed() {
        for frequency in [100.0, 1_000.0, 2_500.0] {
            let level = level_after(frequency);
            assert!((0.95..1.05).contains(&level), "{frequency}: {level}");
        }
        for frequency in [5_000.0, 7_000.0, 15_000.0] {
            let level = level_after(frequency);
            assert!(level < 0.01, "{frequency}: {level}");
        }
    }

    #[test]
    fn packets_follow_one_another_and_a_pause_is_skipped() {
        let mut payloader = AudioPayloader::new();
        let first_seq = payloader.next_seq();
        let silence = [0; PACKET_SAMPLES];
        let (first, packet) = payloader.packetize(&silence, Duration::from_secs(1));
        assert_eq!(first, 8_000);
        assert_eq!(packet.len(), 12 + PACKET_SAMPLES);
        assert_eq!(packet[..2], [0x80, 0x88]);
        // Two at once: the timestamps do not repeat.
        let (second, packet) = payloader.packetize(&silence, Duration::from_secs(1));
        assert_eq!(second, 8_160);
        assert_eq!(packet[1], 8);
        assert_eq!(payloader.next_seq(), first_seq.wrapping_add(2));
        let (later, packet) = payloader.packetize(&silence, Duration::from_secs(5));
        assert_eq!((later, packet[1]), (40_000, 0x88));
    }
}
