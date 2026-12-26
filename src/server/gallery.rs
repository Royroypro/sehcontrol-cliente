//! Photo gallery of this device, browsed by the peer in a file transfer session.
//!
//! Only Android has one: the lists and thumbnails come from `GalleryProvider.kt`.
use super::*;
use hbb_common::tokio::{sync::mpsc::UnboundedSender, time::Instant};

type Sender = UnboundedSender<(Instant, Arc<Message>)>;

pub fn new_error(id: i32, error: &str) -> Message {
    new_response(GalleryResponse {
        id,
        error: error.to_owned(),
        ..Default::default()
    })
}

fn new_response(res: GalleryResponse) -> Message {
    let mut file_response = FileResponse::new();
    file_response.set_gallery(res);
    let mut msg = Message::new();
    msg.set_file_response(file_response);
    msg
}

#[cfg(not(target_os = "android"))]
pub fn handle_request(req: GalleryRequest, tx: Sender) {
    tx.send((
        Instant::now(),
        Arc::new(new_error(req.id, "gallery-not-supported")),
    ))
    .ok();
}

/// Answers `req` through `tx` without blocking the connection.
#[cfg(target_os = "android")]
pub fn handle_request(req: GalleryRequest, tx: Sender) {
    use hbb_common::tokio::{self, sync::Semaphore};
    use std::sync::atomic::{AtomicUsize, Ordering};

    // Decoding images is heavy for a phone, so just a few at once.
    const MAX_RUNNING: usize = 3;
    const MAX_PENDING: usize = 256;
    static RUNNING: Semaphore = Semaphore::const_new(MAX_RUNNING);
    static PENDING: AtomicUsize = AtomicUsize::new(0);

    let id = req.id;
    if PENDING.fetch_add(1, Ordering::SeqCst) >= MAX_PENDING {
        PENDING.fetch_sub(1, Ordering::SeqCst);
        tx.send((Instant::now(), Arc::new(new_error(id, "gallery-busy"))))
            .ok();
        return;
    }
    tokio::spawn(async move {
        let permit = RUNNING.acquire().await;
        // The peer may have left while this was waiting.
        if !tx.is_closed() {
            let msg = match tokio::task::spawn_blocking(move || android::process(req)).await {
                Ok(Ok(res)) => new_response(res),
                Ok(Err(e)) => new_error(id, &e.to_string()),
                Err(e) => new_error(id, &e.to_string()),
            };
            tx.send((Instant::now(), Arc::new(msg))).ok();
        }
        drop(permit);
        PENDING.fetch_sub(1, Ordering::SeqCst);
    });
}

#[cfg(target_os = "android")]
mod android {
    use super::*;
    use scrap::android::{
        call_main_service_gallery_albums, call_main_service_gallery_items,
        call_main_service_gallery_thumbnail,
    };

    const MAX_PAGE: u32 = 500;
    const MIN_THUMBNAIL: u32 = 64;
    const MAX_THUMBNAIL: u32 = 1024;

    pub fn process(req: GalleryRequest) -> ResultType<GalleryResponse> {
        let mut res = GalleryResponse {
            id: req.id,
            ..Default::default()
        };
        match req.union {
            Some(gallery_request::Union::Albums(_)) => {
                res.set_albums(parse_albums(&call_main_service_gallery_albums()?)?);
            }
            Some(gallery_request::Union::Items(r)) => {
                let json = call_main_service_gallery_items(
                    &r.album_id,
                    r.offset.min(i32::MAX as u32) as i32,
                    r.limit.clamp(1, MAX_PAGE) as i32,
                )?;
                res.set_items(parse_items(&json, r.offset)?);
            }
            Some(gallery_request::Union::Thumbnail(r)) => {
                let data = call_main_service_gallery_thumbnail(
                    r.media_id,
                    r.is_video,
                    r.size.clamp(MIN_THUMBNAIL, MAX_THUMBNAIL) as i32,
                )?;
                if data.is_empty() {
                    bail!("gallery-no-thumbnail");
                }
                res.set_thumbnail(data.into());
            }
            _ => bail!("gallery-not-supported"),
        }
        Ok(res)
    }
}

#[cfg(any(target_os = "android", test))]
#[derive(Default, serde_derive::Deserialize)]
#[serde(default)]
struct Album {
    id: String,
    name: String,
    count: u32,
    cover_id: i64,
    cover_is_video: bool,
}

#[cfg(any(target_os = "android", test))]
#[derive(Default, serde_derive::Deserialize)]
#[serde(default)]
struct Item {
    id: i64,
    path: String,
    size: u64,
    modified_time: u64,
    taken_time: i64,
    is_video: bool,
    duration: u64,
    is_favorite: bool,
}

/// What `GalleryProvider.kt` returns.
#[cfg(any(target_os = "android", test))]
#[derive(Default, serde_derive::Deserialize)]
#[serde(default)]
struct Listing {
    error: String,
    albums: Vec<Album>,
    items: Vec<Item>,
    total: u32,
}

#[cfg(any(target_os = "android", test))]
fn parse_listing(json: &str) -> ResultType<Listing> {
    let listing: Listing = serde_json::from_str(json)?;
    if !listing.error.is_empty() {
        bail!(listing.error);
    }
    Ok(listing)
}

#[cfg(any(target_os = "android", test))]
fn parse_albums(json: &str) -> ResultType<GalleryAlbums> {
    let albums = parse_listing(json)?
        .albums
        .into_iter()
        .map(|a| GalleryAlbum {
            id: a.id,
            name: a.name,
            count: a.count,
            cover_id: a.cover_id,
            cover_is_video: a.cover_is_video,
            ..Default::default()
        })
        .collect();
    Ok(GalleryAlbums {
        albums,
        ..Default::default()
    })
}

#[cfg(any(target_os = "android", test))]
fn parse_items(json: &str, offset: u32) -> ResultType<GalleryItems> {
    let listing = parse_listing(json)?;
    let items = listing
        .items
        .into_iter()
        .map(|i| GalleryItem {
            id: i.id,
            path: i.path,
            size: i.size,
            modified_time: i.modified_time,
            taken_time: i.taken_time,
            is_video: i.is_video,
            duration: i.duration,
            is_favorite: i.is_favorite,
            ..Default::default()
        })
        .collect();
    Ok(GalleryItems {
        items,
        offset,
        total: listing.total,
        ..Default::default()
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use hbb_common::protobuf::Message as _;

    fn round_trip(msg: Message) -> GalleryResponse {
        let msg = Message::parse_from_bytes(&msg.write_to_bytes().unwrap()).unwrap();
        msg.file_response().gallery().clone()
    }

    #[test]
    fn albums_reach_the_ui() {
        let albums = parse_albums(
            r#"{"albums":[{"id":"b:12","name":"Cámara","count":3,"cover_id":9,"cover_is_video":true}]}"#,
        )
        .unwrap();
        let mut res = GalleryResponse {
            id: 7,
            ..Default::default()
        };
        res.set_albums(albums);
        let json = crate::common::make_gallery_response_to_json(&round_trip(new_response(res)));
        let v: serde_json::Value = serde_json::from_str(&json).unwrap();
        assert_eq!(v["id"], 7);
        assert_eq!(v["error"], "");
        assert_eq!(v["albums"][0]["name"], "Cámara");
        assert_eq!(v["albums"][0]["cover_is_video"], true);
    }

    #[test]
    fn items_reach_the_ui() {
        let items = parse_items(
            r#"{"total":900,"items":[{"id":5000000000,"path":"/storage/emulated/0/DCIM/a.jpg","size":5000000000,"modified_time":1700000000,"taken_time":-1}]}"#,
            200,
        )
        .unwrap();
        let mut res = GalleryResponse::new();
        res.set_items(items);
        let json = crate::common::make_gallery_response_to_json(&round_trip(new_response(res)));
        let v: serde_json::Value = serde_json::from_str(&json).unwrap();
        assert_eq!(v["total"], 900);
        assert_eq!(v["offset"], 200);
        assert_eq!(v["items"][0]["id"], 5000000000i64);
        assert_eq!(v["items"][0]["is_video"], false);
    }

    #[test]
    fn provider_errors_are_reported() {
        let err = parse_albums(r#"{"error":"gallery-no-permission"}"#).unwrap_err();
        assert_eq!(err.to_string(), "gallery-no-permission");
        let res = round_trip(new_error(3, "gallery-no-permission"));
        assert_eq!((res.id, res.error.as_str()), (3, "gallery-no-permission"));
        assert!(res.union.is_none());
    }
}
