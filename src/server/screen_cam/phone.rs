//! ScreenCam on a phone: the capture side.
//!
//! Everything after the encoder (RTP, RTSP, ONVIF, credentials) is the same as
//! on a PC. What changes is where the picture comes from: Android captures it
//! in ScreenCamService, apart from remote control, and the phone turns
//! while a recorder expects a camera of constant size.
//!
//! Nothing is sent unless the panel ordered it and issued credentials: a phone
//! joins networks nobody here controls. See [`block_reason`].

use super::*;
use scrap::letterbox::Letterbox;

/// Ports below 1024 are not available to an Android app.
pub(super) const DEFAULT_RTSP_PORT: u16 = 8554;
pub(super) const DEFAULT_ONVIF_PORT: u16 = 8000;
pub(super) const FIRST_ALLOWED_PORT: u16 = 1024;

const PERMISSION_REQUIRED: &str = "permission_required";
/// Checks, one per `POLICY_CACHE_TTL`, before an authorized capture that does
/// not start is reported.
const REFUSALS_BEFORE_ERROR: u32 = 5;
const STATUS_INTERVAL: Duration = Duration::from_secs(5);
const SOURCE_CHECK_INTERVAL: Duration = Duration::from_millis(500);
/// While the screen is off: enough for a recorder not to report the camera as
/// lost, and little to send or store.
const IDLE_IMAGE_INTERVAL: Duration = Duration::from_secs(1);
const AUDIO_POLL_INTERVAL: Duration = Duration::from_millis(20);

/// Why the phone must not transmit, or `None` when it may.
///
/// The opposite default of a PC, where a missing policy means "go on".
pub(super) fn block_reason(
    licensed: &str,
    desired_state: &str,
    user: &str,
    password: &str,
) -> Option<&'static str> {
    if licensed != "Y" || desired_state != "running" {
        Some("")
    } else if user.is_empty() || password.is_empty() {
        Some("missing_credentials")
    } else {
        None
    }
}

/// Reads the stored policy. `Some("")` is an ordinary "off".
pub(super) fn current_block_reason() -> Option<&'static str> {
    use hbb_common::config::LocalConfig;
    let read = LocalConfig::get_option_from_file;
    block_reason(
        &read(LICENSED_OPTION_KEY),
        &read(DESIRED_STATE_OPTION_KEY),
        &read(auth::USER_OPTION_KEY),
        &read(auth::PASS_OPTION_KEY),
    )
}

/// Returns with the first order to transmit. Until then a phone that only
/// listens to the panel opens no port and does nothing else.
#[cfg(target_os = "android")]
pub(super) fn wait_for_order() {
    while !is_enabled() {
        set_status("disabled");
        set_last_error(current_block_reason().unwrap_or_default());
        std::thread::sleep(POLICY_CACHE_TTL);
    }
}

#[derive(Debug, Default, Deserialize)]
#[serde(default)]
struct SourceState {
    permission: bool,
    capturing: bool,
    /// The sound of the phone is being recorded too.
    audio: bool,
    screen_off: bool,
}

#[derive(Clone, Debug, Deserialize, PartialEq)]
struct PhoneEncoder {
    name: String,
    width: usize,
    height: usize,
}

/// The few calls that reach Android.
#[cfg(target_os = "android")]
mod android {
    use super::*;
    pub use scrap::android::ffi::{
        set_screencam_audio as set_audio, take_screencam_audio as take_audio,
        take_screencam_frame as take_frame,
    };
    pub use scrap::frame_tap::TapFrame;
    use scrap::android::{call_screencam_service_get, call_screencam_service_set};

    pub fn state() -> SourceState {
        call_screencam_service_get("state")
            .ok()
            .and_then(|json| serde_json::from_str(&json).ok())
            .unwrap_or_default()
    }

    pub fn encoder() -> Option<PhoneEncoder> {
        let json = call_screencam_service_get("encoder").ok()?;
        serde_json::from_str(&json).ok()
    }

    /// `None` while the service is not there to answer.
    pub fn local_ip() -> Option<String> {
        call_screencam_service_get("local_ip").ok()
    }

    /// Drawn by Android, which has the fonts.
    pub fn idle_image() -> Option<TapFrame> {
        call_screencam_service_set("idle_image").ok()?;
        scrap::android::ffi::take_screencam_idle_image()
    }

    /// Safe to repeat: it does nothing while already capturing.
    pub fn start() {
        if let Err(e) = call_screencam_service_set("start") {
            log::debug!("[screencam] could not start the phone capture: {e}");
        }
    }

    pub fn stop() {
        scrap::android::ffi::set_screencam_interval(None);
        if let Err(e) = call_screencam_service_set("stop") {
            log::debug!("[screencam] could not stop the phone capture: {e}");
        }
    }

    pub fn set_interval(interval: Duration) {
        scrap::android::ffi::set_screencam_interval(Some(interval));
    }
}

/// Lets the rest of this file be compiled and tested away from a phone.
#[cfg(not(target_os = "android"))]
mod android {
    use super::*;

    #[derive(Default)]
    pub struct TapFrame {
        pub data: Vec<u8>,
        pub width: usize,
        pub height: usize,
        pub stride: usize,
    }
    pub fn take_frame(_: &mut TapFrame) -> bool {
        false
    }
    pub fn set_audio(_: bool) {}
    pub fn take_audio(_: &mut Vec<i16>) {}
    pub fn state() -> SourceState {
        SourceState::default()
    }
    pub fn encoder() -> Option<PhoneEncoder> {
        None
    }
    pub fn local_ip() -> Option<String> {
        None
    }
    pub fn idle_image() -> Option<TapFrame> {
        None
    }
    pub fn start() {}
    pub fn stop() {}
    pub fn set_interval(_: Duration) {}
}

/// Keeps the address reported to the panel true, transmitting or not: a phone
/// changes network, and gets another address on the same one.
#[cfg_attr(not(target_os = "android"), allow(dead_code))]
pub(super) fn keep_address_current(rtsp_port: u16) {
    set_rtsp_port(rtsp_port);
    std::thread::spawn(|| loop {
        if let Some(ip) = android::local_ip() {
            set_local_ip(&ip);
        }
        std::thread::sleep(STATUS_INTERVAL);
    });
}

/// Releases the capture however the loop ends.
struct CaptureLease;

impl Drop for CaptureLease {
    fn drop(&mut self) {
        android::stop();
    }
}

/// Sends the sound of one stream epoch until dropped.
struct AudioTrack {
    stop: Arc<AtomicBool>,
    paused: Arc<AtomicBool>,
    thread: Option<std::thread::JoinHandle<()>>,
}

impl AudioTrack {
    /// `start` is the zero of the clock of the picture.
    fn start(state: Arc<SharedState>, epoch: u64, start: Instant) -> std::io::Result<Self> {
        let mut payloader = audio::AudioPayloader::new();
        state
            .audio_stats
            .begin_epoch(epoch, payloader.ssrc(), payloader.next_seq());
        let stop = Arc::new(AtomicBool::new(false));
        let stopped = stop.clone();
        let paused = Arc::new(AtomicBool::new(false));
        let is_paused = paused.clone();
        android::set_audio(true);
        let thread = std::thread::Builder::new()
            .name("screencam-audio".to_owned())
            .spawn(move || {
                let mut downsampler = audio::Downsampler::new();
                let mut captured = Vec::new();
                let mut samples = Vec::new();
                while !stopped.load(Ordering::Acquire) {
                    std::thread::sleep(AUDIO_POLL_INTERVAL);
                    captured.clear();
                    android::take_audio(&mut captured);
                    if is_paused.load(Ordering::Acquire) {
                        // The clock of the payloader skips the gap.
                        samples.clear();
                        continue;
                    }
                    downsampler.push(&captured, &mut samples);
                    let whole = samples.len() - samples.len() % audio::PACKET_SAMPLES;
                    for part in samples[..whole].chunks(audio::PACKET_SAMPLES) {
                        let (timestamp, packet) = payloader.packetize(part, start.elapsed());
                        send_audio(&state, epoch, &payloader, timestamp, packet);
                    }
                    samples.drain(..whole);
                }
            })?;
        Ok(Self {
            stop,
            paused,
            thread: Some(thread),
        })
    }

    fn pause(&self, paused: bool) {
        self.paused.store(paused, Ordering::Release);
    }
}

impl Drop for AudioTrack {
    fn drop(&mut self) {
        android::set_audio(false);
        self.stop.store(true, Ordering::Release);
        if let Some(thread) = self.thread.take() {
            thread.join().ok();
        }
    }
}

fn send_audio(
    state: &SharedState,
    epoch: u64,
    payloader: &audio::AudioPayloader,
    timestamp: u32,
    packet: Vec<u8>,
) {
    let sessions = snapshot_matching(&state.sessions, |session| session.epoch() == epoch);
    let packets = vec![packet];
    state.audio_stats.record_access_unit(
        epoch,
        payloader.ssrc(),
        payloader.next_seq(),
        timestamp,
        &packets,
    );
    let packet = Arc::new(rtsp::RtpAccessUnit::new(packets));
    for session in sessions {
        session.dispatch_audio(epoch, packet.clone());
    }
}

fn idle_image_due(motion_only: bool, since_last: Option<Duration>) -> bool {
    since_last.map_or(true, |since| !motion_only && since >= IDLE_IMAGE_INTERVAL)
}

fn open_encoder(best: &PhoneEncoder, cfg: &ScreenCamConfig) -> ResultType<(Encoder, usize, usize)> {
    let mut sizes = vec![(best.width, best.height)];
    if best.width > 1280 {
        // Some encoders advertise a size they then refuse.
        sizes.push((1280, 720));
    }
    let mut last_error = anyhow!("no image size to try");
    for (width, height) in sizes {
        let encoder_cfg = EncoderCfg::HWRAM(HwRamEncoderConfig {
            name: "h264_mediacodec".to_owned(),
            mc_name: Some(best.name.clone()),
            width,
            height,
            quality: cfg.quality,
            keyframe_interval: Some((cfg.fps as usize * 2).max(1)),
        });
        match Encoder::new(encoder_cfg, false) {
            Ok(encoder) => return Ok((encoder, width, height)),
            Err(e) => {
                log::warn!("[screencam] {} refused {width}x{height}: {e}", best.name);
                last_error = e;
            }
        }
    }
    Err(last_error)
}

pub(super) fn capture_loop(
    mut cfg: ScreenCamConfig,
    state: Arc<SharedState>,
) -> ResultType<CaptureExit> {
    set_status("starting");
    let Some(best) = android::encoder() else {
        return Err(anyhow!(
            "no_h264_encoder: the phone reports no hardware H.264 encoder"
        ));
    };

    let running_transmission = transmission_policy();
    running_transmission.apply_to(&mut cfg);
    let spf = Duration::from_secs_f64(1.0 / cfg.fps.max(1) as f64);

    // Slightly under one frame, so that timer jitter does not halve the rate.
    android::set_interval(spf * 9 / 10);
    let _lease = CaptureLease;
    let mut permission_reported = false;
    let mut refusals = 0;
    let has_audio = loop {
        if !is_enabled() {
            return Ok(CaptureExit::Disabled);
        }
        android::start();
        let source = android::state();
        if source.capturing {
            break source.audio;
        }
        if !source.permission && !permission_reported {
            permission_reported = true;
            log::warn!("[screencam] waiting for the screen capture permission");
            set_status(PERMISSION_REQUIRED);
            set_last_error("screen_permission_required");
        }
        if source.permission {
            refusals += 1;
            if refusals == 1 {
                // Whatever was wrong before is not what is wrong now.
                set_last_error("");
            } else if refusals == REFUSALS_BEFORE_ERROR {
                log::error!("[screencam] allowed to capture, but the capture does not start");
                set_status("error");
                set_last_error("screen_capture_not_started");
            }
        }
        std::thread::sleep(POLICY_CACHE_TTL);
    };
    state.has_audio.store(has_audio, Ordering::SeqCst);

    let (mut encoder, width, height) = open_encoder(&best, &cfg)?;
    let format = encoder.yuvfmt();
    let mut image = Letterbox::new(width, height);

    let displays = display::phone_screen(width, height)?;
    let (update, generation) = state.apply_display_inventory(&displays);
    let stream_epoch = state.stream_epoch();
    if !state.set_stream_dimensions(stream_epoch, width, height)
        || !state.activate_display_for_generation(generation, &update.resolution)
    {
        return Ok(CaptureExit::Reconfigure);
    }

    set_encoder_status(&best.name);
    set_applied_encoding(&cfg);
    set_rtsp_port(cfg.rtsp_port);
    set_status("running");
    set_last_error("");
    log::info!(
        "[screencam] phone screen at {width}x{height}, {} fps, quality {}, encoder {}, sound: {has_audio}",
        cfg.fps,
        cfg.quality,
        best.name
    );

    let mut payloader = rtp::H264Payloader::new();
    state
        .rtp_stats
        .begin_epoch(stream_epoch, payloader.ssrc(), payloader.next_seq());
    let start = Instant::now();
    let audio = if has_audio {
        Some(AudioTrack::start(state.clone(), stream_epoch, start)?)
    } else {
        None
    };
    let mut frame = android::TapFrame::default();
    let mut yuv = Vec::new();
    let mut has_last_yuv = false;
    let mut idle_image = Letterbox::new(width, height);
    if let Some(drawn) = android::idle_image() {
        idle_image.draw(&drawn.data, drawn.width, drawn.height, drawn.stride)?;
    }
    let mut idle_yuv = Vec::new();
    idle_image.to_yuv(&format, &mut idle_yuv)?;
    drop(idle_image);
    let mut screen_off = false;
    let mut last_idle_image: Option<Instant> = None;
    let mut last_status: Option<Instant> = None;
    let mut last_source_check: Option<Instant> = None;

    loop {
        let loop_start = Instant::now();
        if !is_enabled() {
            log::info!("[screencam] switched off, stopping capture");
            return Ok(CaptureExit::Disabled);
        }
        if state.reconfigure_generation.load(Ordering::SeqCst) != generation {
            return Ok(CaptureExit::Reconfigure);
        }
        let transmission = transmission_policy();
        if transmission.needs_new_encoder(&running_transmission) {
            log::info!("[screencam] fps or quality changed, rebuilding the encoder");
            return Ok(CaptureExit::Reconfigure);
        }
        let mut woke_up = false;
        if last_source_check.map_or(true, |at| at.elapsed() >= SOURCE_CHECK_INTERVAL) {
            last_source_check = Some(Instant::now());
            let source = android::state();
            if !source.capturing {
                // Never go on repeating the last picture: the recording would
                // look fine while showing nothing real.
                log::warn!("[screencam] Android stopped the screen capture");
                return Ok(CaptureExit::Reconfigure);
            }
            if source.audio != has_audio {
                // A client learns which tracks there are when it connects.
                log::info!("[screencam] sound switched, starting a new stream");
                return Ok(CaptureExit::Reconfigure);
            }
            if source.screen_off != screen_off {
                screen_off = source.screen_off;
                woke_up = !screen_off;
                last_idle_image = None;
                if let Some(audio) = &audio {
                    audio.pause(screen_off);
                }
            }
        }
        if last_status.map_or(true, |at| at.elapsed() >= STATUS_INTERVAL) {
            last_status = Some(Instant::now());
            let clients = state.sessions.lock().unwrap().len();
            set_rtsp_clients(clients);
        }

        let changed = android::take_frame(&mut frame);
        if changed {
            image.draw(&frame.data, frame.width, frame.height, frame.stride)?;
            image.to_yuv(&format, &mut yuv)?;
            has_last_yuv = true;
        }
        let picture = if screen_off {
            idle_image_due(transmission.motion_only, last_idle_image.map(|at| at.elapsed())).then(
                || {
                    last_idle_image = Some(Instant::now());
                    &idle_yuv
                },
            )
        } else {
            (changed
                || (woke_up && has_last_yuv)
                || should_repeat_last_frame(transmission.motion_only, false, has_last_yuv))
            .then_some(&yuv)
        };
        if let Some(picture) = picture {
            encode_screen_cam_input(
                &mut encoder,
                EncodeInput::YUV(picture),
                &state,
                &mut payloader,
                stream_epoch,
                start.elapsed(),
                RTP_MTU,
            );
        }
        let pace = if screen_off { SOURCE_CHECK_INTERVAL } else { spf };
        let elapsed = loop_start.elapsed();
        if elapsed < pace {
            std::thread::sleep(pace - elapsed);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_phone_is_silent_until_the_panel_orders_it_with_credentials() {
        assert_eq!(block_reason("Y", "running", "seh_1", "secret"), None);
        for (licensed, desired) in [("", ""), ("Y", ""), ("", "running"), ("N", "running"), ("Y", "stopped")] {
            assert_eq!(block_reason(licensed, desired, "seh_1", "secret"), Some(""));
        }
        assert_eq!(block_reason("Y", "running", "", ""), Some("missing_credentials"));
        assert_eq!(block_reason("Y", "running", "seh_1", ""), Some("missing_credentials"));
    }

    #[test]
    fn the_answers_from_android_are_understood() {
        let state: SourceState =
            serde_json::from_str(r#"{"permission":true,"capturing":false}"#).unwrap();
        assert!(state.permission && !state.capturing && !state.audio && !state.screen_off);
        let encoder: PhoneEncoder =
            serde_json::from_str(r#"{"name":"c2.mtk.avc.encoder","width":1920,"height":1080}"#)
                .unwrap();
        assert_eq!((encoder.width, encoder.height), (1920, 1080));
        assert!(serde_json::from_str::<PhoneEncoder>("").is_err());
    }

    #[test]
    fn a_dark_screen_sends_one_image_a_second() {
        let half = Duration::from_millis(500);
        assert!(idle_image_due(false, None));
        assert!(!idle_image_due(false, Some(half)));
        assert!(idle_image_due(false, Some(half * 2)));
        // Only changes were asked for: going dark is one.
        assert!(idle_image_due(true, None));
        assert!(!idle_image_due(true, Some(half * 100)));
    }

    #[test]
    fn the_phone_counts_as_one_primary_display() {
        let inventory = display::phone_screen(1920, 1080).unwrap();
        let resolution = inventory.resolve(None, true);
        assert_eq!(resolution.position, Some(0));
        assert!(!resolution.fallback_active);
    }

    #[test]
    fn a_missing_encoder_fails_instead_of_waiting() {
        let state = Arc::new(SharedState::new());
        let error = capture_loop(ScreenCamConfig::default(), state).unwrap_err();
        assert!(error.to_string().starts_with("no_h264_encoder"));
    }
}
