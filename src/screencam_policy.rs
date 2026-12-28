//! The ScreenCam policy the panel issues, as the values this client stores.
//!
//! Three paths write the same `LocalConfig` keys — the UI through IPC, the
//! service's own channel to the panel, and the service's policy fetch — so what
//! counts as a valid value is decided here once. Kept free of Windows and
//! capture code on purpose: that is what lets it be tested on any platform.

use serde_json::Value;

pub const LICENSED: &str = "screencam-licensed";
pub const DESIRED_STATE: &str = "screencam-desired-state";
pub const MODE: &str = "screencam-mode";
pub const RTSP_USER: &str = "screencam-rtsp-user";
pub const RTSP_PASS: &str = "screencam-rtsp-pass";
pub const RTSP_PORT: &str = "screencam-policy-rtsp-port";
pub const ONVIF_PORT: &str = "screencam-policy-onvif-port";
pub const TRANSMISSION_MODE: &str = "screencam-transmission-mode";
pub const FPS: &str = "screencam-fps";
pub const QUALITY: &str = "screencam-quality";

const KEYS: &[&str] = &[
    LICENSED,
    DESIRED_STATE,
    MODE,
    RTSP_USER,
    RTSP_PASS,
    RTSP_PORT,
    ONVIF_PORT,
    TRANSMISSION_MODE,
    FPS,
    QUALITY,
];

pub fn is_policy_key(key: &str) -> bool {
    KEYS.contains(&key)
}

/// Whether `value` may be stored under `key`. An empty value clears a setting
/// back to its default, and is only accepted where that is meaningful.
pub fn is_valid(key: &str, value: &str) -> bool {
    match key {
        LICENSED => matches!(value, "Y" | "N"),
        DESIRED_STATE => matches!(value, "running" | "stopped"),
        MODE => matches!(value, "local" | "managed" | "supervised"),
        RTSP_USER => {
            value.is_empty()
                || (value.len() == 10
                    && value.starts_with("seh_")
                    && value[4..].bytes().all(|b| b.is_ascii_hexdigit()))
        }
        RTSP_PASS => {
            value.is_empty()
                || (value.len() == 12 && value.bytes().all(|b| b.is_ascii_alphanumeric()))
        }
        RTSP_PORT | ONVIF_PORT => {
            value.is_empty() || value.parse::<u16>().map_or(false, |port| port > 0)
        }
        TRANSMISSION_MODE => matches!(value, "" | "continuous" | "motion"),
        FPS => value.is_empty() || parse_fps(value).is_some(),
        QUALITY => value.is_empty() || quality_ratio(value).is_some(),
        _ => false,
    }
}

pub fn parse_fps(value: &str) -> Option<u32> {
    match value {
        "5" => Some(5),
        "10" => Some(10),
        "15" => Some(15),
        "20" => Some(20),
        "25" => Some(25),
        _ => None,
    }
}

/// Position on the encoder's quality -> bitrate curve.
pub fn quality_ratio(value: &str) -> Option<f32> {
    match value {
        "low" => Some(0.3),
        "medium" => Some(0.5),
        "high" => Some(0.8),
        _ => None,
    }
}

/// The settings present in a panel `screen_cam` block, ready to store.
///
/// An absent field means "unchanged" and yields nothing. So does an invalid
/// one: a malformed value must not disturb a working device. An explicit null
/// clears the fields that have a "none" state.
pub fn values_from_panel(data: &Value) -> Vec<(&'static str, String)> {
    const FIELDS: &[(&str, &str)] = &[
        ("licensed", LICENSED),
        ("desired_state", DESIRED_STATE),
        ("mode", MODE),
        ("rtsp_user", RTSP_USER),
        ("rtsp_password", RTSP_PASS),
        ("rtsp_port_override", RTSP_PORT),
        ("onvif_port_override", ONVIF_PORT),
        ("transmission_mode", TRANSMISSION_MODE),
        ("fps", FPS),
        ("quality", QUALITY),
    ];
    FIELDS
        .iter()
        .filter_map(|(field, key)| {
            let value = match data.get(*field)? {
                Value::Null => String::new(),
                Value::Bool(true) => "Y".to_owned(),
                Value::Bool(false) => "N".to_owned(),
                Value::Number(n) => n.to_string(),
                Value::String(s) => s.clone(),
                _ => return None,
            };
            is_valid(key, &value).then_some((*key, value))
        })
        .collect()
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum UpdateTarget {
    ThisDevice,
    OtherDevice,
    /// An account-wide notice. Its block describes no device in particular
    /// (`licensed` is always false in it), so it must never be applied: the
    /// right reaction is to ask the panel for this device's own policy.
    Account,
}

/// The panel pushes every update to every connection of the account, so each
/// device has to decide whether one is about itself.
pub fn update_target(data: &Value, own_id: &str) -> UpdateTarget {
    match data.get("rustdesk_id").and_then(Value::as_str) {
        Some(id) if !id.is_empty() => {
            if id == own_id {
                UpdateTarget::ThisDevice
            } else {
                UpdateTarget::OtherDevice
            }
        }
        _ => UpdateTarget::Account,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn a_full_block_is_translated() {
        let values = values_from_panel(&json!({
            "licensed": true, "desired_state": "running", "mode": "managed",
            "rtsp_user": "seh_a1b2c3", "rtsp_password": "AbCd1234EfGh",
            "transmission_mode": "motion", "fps": 15, "quality": "high",
            "rtsp_port_override": 8554, "onvif_port_override": null,
            "max_streams": 3,
        }));
        assert_eq!(
            values,
            vec![
                (LICENSED, "Y".to_owned()),
                (DESIRED_STATE, "running".to_owned()),
                (MODE, "managed".to_owned()),
                (RTSP_USER, "seh_a1b2c3".to_owned()),
                (RTSP_PASS, "AbCd1234EfGh".to_owned()),
                (RTSP_PORT, "8554".to_owned()),
                (ONVIF_PORT, String::new()),
                (TRANSMISSION_MODE, "motion".to_owned()),
                (FPS, "15".to_owned()),
                (QUALITY, "high".to_owned()),
            ]
        );
    }

    #[test]
    fn absent_and_invalid_fields_write_nothing() {
        assert!(values_from_panel(&json!({})).is_empty());
        assert!(values_from_panel(&json!({
            "licensed": null, "desired_state": "paused", "mode": 1,
            "rtsp_user": "admin", "rtsp_password": "corta",
            "transmission_mode": "x", "fps": 60, "quality": "ultra",
            "rtsp_port_override": 0, "onvif_port_override": 70000,
        }))
        .is_empty());
    }

    #[test]
    fn unknown_keys_are_never_valid() {
        assert!(!is_policy_key("screencam-actual-state"));
        assert!(!is_valid("access_token", "x"));
        assert!(KEYS.iter().all(|key| is_policy_key(key)));
    }

    #[test]
    fn only_updates_for_this_device_are_its_own() {
        let target = |data| update_target(&data, "111");
        assert_eq!(target(json!({"rustdesk_id": "111"})), UpdateTarget::ThisDevice);
        assert_eq!(target(json!({"rustdesk_id": "222"})), UpdateTarget::OtherDevice);
        assert_eq!(target(json!({"rustdesk_id": null})), UpdateTarget::Account);
        assert_eq!(target(json!({"licensed": false})), UpdateTarget::Account);
    }
}
