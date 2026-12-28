//! Fits a screen of any shape into an image of constant size.
//!
//! A recorder expects a camera whose resolution never changes, while a phone
//! turns. The screen is scaled to fit and the rest stays black.

use crate::{
    convert::{ABGRToNV12, ARGBScale, FilterMode},
    EncodeYuvFormat, Pixfmt,
};
use hbb_common::{bail, ResultType};

#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Placement {
    pub x: usize,
    pub y: usize,
    pub width: usize,
    pub height: usize,
}

/// Even numbers throughout: the video format halves the colour resolution.
pub fn fit(src: (usize, usize), canvas: (usize, usize)) -> Option<Placement> {
    let ((sw, sh), (cw, ch)) = (src, canvas);
    if sw == 0 || sh == 0 || cw < 2 || ch < 2 {
        return None;
    }
    let even = |v: usize| (v / 2 * 2).max(2);
    let (width, height) = if sw * ch >= sh * cw {
        (even(cw), even(sh * cw / sw))
    } else {
        (even(sw * ch / sh), even(ch))
    };
    Some(Placement {
        x: (cw - width) / 4 * 2,
        y: (ch - height) / 4 * 2,
        width,
        height,
    })
}

pub struct Letterbox {
    width: usize,
    height: usize,
    canvas: Vec<u8>,
    placement: Option<Placement>,
}

impl Letterbox {
    pub fn new(width: usize, height: usize) -> Self {
        Self {
            width,
            height,
            canvas: Self::black(width, height),
            placement: None,
        }
    }

    fn black(width: usize, height: usize) -> Vec<u8> {
        [0, 0, 0, 255].repeat(width * height)
    }

    /// Draws an RGBA screen and returns the whole RGBA image.
    pub fn draw(&mut self, src: &[u8], w: usize, h: usize, stride: usize) -> ResultType<&[u8]> {
        let Some(placement) = fit((w, h), (self.width, self.height)) else {
            bail!("invalid screen size {w}x{h}");
        };
        if stride < w * 4 || src.len() < stride * (h - 1) + w * 4 {
            bail!("screen buffer too small: {} for {w}x{h}", src.len());
        }
        if self.placement != Some(placement) {
            // The phone turned: wipe what the previous position left behind.
            self.canvas = Self::black(self.width, self.height);
            self.placement = Some(placement);
        }
        let canvas_stride = self.width * 4;
        let offset = placement.y * canvas_stride + placement.x * 4;
        // The channel order does not matter for scaling.
        let result = unsafe {
            ARGBScale(
                src.as_ptr(),
                stride as _,
                w as _,
                h as _,
                self.canvas[offset..].as_mut_ptr(),
                canvas_stride as _,
                placement.width as _,
                placement.height as _,
                FilterMode::kFilterBox,
            )
        };
        if result != 0 {
            bail!("scaling {w}x{h} failed: {result}");
        }
        Ok(&self.canvas)
    }

    /// Converts the image into the encoder's format.
    pub fn to_yuv(&self, fmt: &EncodeYuvFormat, dst: &mut Vec<u8>) -> ResultType<()> {
        if fmt.pixfmt != Pixfmt::NV12 || fmt.stride.len() < 2 {
            bail!("unsupported encoder format: {:?}", fmt.pixfmt);
        }
        if fmt.w < self.width || fmt.h < self.height || fmt.stride[0] < self.width {
            bail!("encoder is smaller than {}x{}", self.width, self.height);
        }
        // Same generous size as convert_to_yuv.
        let align = |x: usize| (x + 63) / 64 * 64;
        let size = align(fmt.h) * (align(fmt.stride[0]) + align(fmt.stride[1] / 2));
        dst.resize(size.max(fmt.u + fmt.stride[1] * align(fmt.h) / 2), 0);
        let result = unsafe {
            ABGRToNV12(
                self.canvas.as_ptr(),
                (self.width * 4) as _,
                dst.as_mut_ptr(),
                fmt.stride[0] as _,
                dst[fmt.u..].as_mut_ptr(),
                fmt.stride[1] as _,
                self.width as _,
                self.height as _,
            )
        };
        if result != 0 {
            bail!("colour conversion failed: {result}");
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;


    /// The scaler rounds, so white comes out as 253.
    fn is_white(image: &[u8], x: usize, y: usize) -> bool {
        let at = (y * 1920 + x) * 4;
        match &image[at..at + 3] {
            [0, 0, 0] => false,
            rgb if rgb.iter().all(|c| *c > 250) => true,
            other => panic!("neither black nor white: {other:?}"),
        }
    }

    #[test]
    fn every_orientation_fits_centred_and_even() {
        for src in [(1080, 2408), (2408, 1080), (720, 1600), (1920, 1080), (3, 5000)] {
            for canvas in [(1920, 1080), (1280, 720)] {
                let p = fit(src, canvas).unwrap();
                assert!(p.x + p.width <= canvas.0 && p.y + p.height <= canvas.1);
                assert!([p.x, p.y, p.width, p.height].iter().all(|v| v % 2 == 0));
                assert!(p.width == canvas.0 || p.height == canvas.1);
            }
        }
        assert_eq!(
            fit((1080, 2408), (1920, 1080)).unwrap(),
            Placement { x: 718, y: 0, width: 484, height: 1080 }
        );
        assert!(fit((0, 10), (1920, 1080)).is_none());
    }

    #[test]
    fn turning_the_phone_leaves_no_trace_of_the_previous_position() {
        let mut image = Letterbox::new(1920, 1080);
        let screen = vec![255; 1080 * 2408 * 4];
        let drawn = image.draw(&screen, 1080, 2408, 1080 * 4).unwrap();
        assert!(is_white(drawn, 960, 540));
        assert!(is_white(drawn, 960, 10));
        assert!(!is_white(drawn, 100, 540));

        let drawn = image.draw(&screen, 2408, 1080, 2408 * 4).unwrap();
        assert_eq!(drawn.len(), 1920 * 1080 * 4);
        assert!(is_white(drawn, 100, 540));
        assert!(!is_white(drawn, 960, 10));
    }

    #[test]
    fn short_buffers_are_rejected() {
        let mut image = Letterbox::new(1920, 1080);
        assert!(image.draw(&[0; 100], 1080, 2408, 1080 * 4).is_err());
        assert!(image.draw(&[0; 100], 10, 0, 40).is_err());
    }

    #[test]
    fn the_encoder_receives_brightness_and_colour_planes() {
        let mut image = Letterbox::new(1920, 1080);
        let screen = vec![255; 1920 * 1080 * 4];
        image.draw(&screen, 1920, 1080, 1920 * 4).unwrap();
        let fmt = EncodeYuvFormat {
            pixfmt: Pixfmt::NV12,
            w: 1920,
            h: 1080,
            stride: vec![1920, 1920],
            u: 1920 * 1080,
            v: 0,
        };
        let mut yuv = Vec::new();
        image.to_yuv(&fmt, &mut yuv).unwrap();
        assert!(yuv.len() >= 1920 * 1080 * 3 / 2);
        assert!(yuv[0] > 230, "white is bright");
        assert!((126..=130).contains(&yuv[1920 * 1080]), "white has no colour");
    }
}
