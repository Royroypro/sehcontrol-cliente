import 'dart:async';
import 'dart:collection';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:uuid/uuid.dart';

import 'file_model.dart';
import 'platform_model.dart';

// Album ids, also known by GalleryProvider.kt
const kGalleryAlbumAll = 'all';
const kGalleryAlbumFavorites = 'favorites';
const kGalleryAlbumVideos = 'videos';

class GalleryAlbum {
  final String id;
  final String name;
  final int count;
  final int coverId;
  final bool coverIsVideo;

  GalleryAlbum.fromJson(Map<String, dynamic> json)
      : id = json['id'],
        name = json['name'],
        count = json['count'],
        coverId = json['cover_id'],
        coverIsVideo = json['cover_is_video'];
}

class GalleryItem {
  final int id;
  final String path;
  final int size;
  final int modifiedTime;
  final DateTime taken;
  final bool isVideo;
  final Duration duration;
  final bool isFavorite;

  GalleryItem.fromJson(Map<String, dynamic> json)
      : id = json['id'],
        path = json['path'],
        size = json['size'],
        modifiedTime = json['modified_time'],
        taken = DateTime.fromMillisecondsSinceEpoch(json['taken_time']),
        isVideo = json['is_video'],
        duration = Duration(milliseconds: json['duration']),
        isFavorite = json['is_favorite'];

  String get name => p.posix.basename(path);

  Entry toEntry({String? name}) => Entry()
    ..entryType = 4
    ..name = name ?? this.name
    ..path = path
    ..size = size
    ..modifiedTime = modifiedTime;
}

/// Entries to copy [items] into one folder. Photos of different albums may share
/// a name, and must not overwrite each other. The names come from the peer, so
/// they are also cleaned of anything that could point outside of that folder.
List<Entry> galleryEntries(Iterable<GalleryItem> items) {
  final used = <String>{};
  return items.map((item) {
    var name = item.name.replaceAll(RegExp(r'[<>:"/\\|?*\x00-\x1f]'), '_');
    if (name.isEmpty || name == '.' || name == '..') name = '${item.id}';
    final ext = p.posix.extension(name);
    final stem = name.substring(0, name.length - ext.length);
    for (var i = 1; !used.add(name.toLowerCase()); i++) {
      name = '$stem ($i)$ext';
    }
    return item.toEntry(name: name);
  }).toList();
}

/// Sends the requests, whose answers arrive through [GalleryModel.onResponse].
abstract class GalleryTransport {
  void albums(int reqId);
  void items(int reqId, String albumId, int offset, int limit);
  void thumbnail(int reqId, int mediaId, bool isVideo, int size);
}

class _SessionTransport implements GalleryTransport {
  final UuidValue Function() sessionId;
  _SessionTransport(this.sessionId);

  @override
  void albums(int reqId) =>
      bind.sessionGalleryAlbums(sessionId: sessionId(), reqId: reqId);

  @override
  void items(int reqId, String albumId, int offset, int limit) =>
      bind.sessionGalleryItems(
          sessionId: sessionId(),
          reqId: reqId,
          albumId: albumId,
          offset: offset,
          limit: limit);

  @override
  void thumbnail(int reqId, int mediaId, bool isVideo, int size) =>
      bind.sessionGalleryThumbnail(
          sessionId: sessionId(),
          reqId: reqId,
          mediaId: mediaId,
          isVideo: isVideo,
          size: size);
}

class _ThumbnailRequest {
  final int mediaId;
  final bool isVideo;
  final completer = Completer<Uint8List?>();
  int waiting = 0;
  _ThumbnailRequest(this.mediaId, this.isVideo);
}

/// Photo gallery of the peer (a phone), in a file transfer session.
class GalleryModel extends ChangeNotifier {
  static const pageSize = 200;
  static const thumbnailSize = 256;
  static const _maxThumbnailRequests = 6;
  static const _maxCachedThumbnailBytes = 48 * 1024 * 1024;

  final GalleryTransport _transport;
  final Duration timeout;

  GalleryModel(UuidValue Function() sessionId)
      : this.withTransport(_SessionTransport(sessionId));

  @visibleForTesting
  GalleryModel.withTransport(this._transport,
      {this.timeout = const Duration(seconds: 60)});

  int _lastReqId = 0;
  bool _disposed = false;
  final _pending = <int, Completer<Map<String, dynamic>>>{};

  List<GalleryAlbum>? albums;
  bool loadingAlbums = false;
  String? albumsError;

  /// The open album.
  String albumId = kGalleryAlbumAll;
  final List<GalleryItem> items = [];
  final _itemIds = <int>{};
  int _offset = 0;
  bool _hasMore = true;
  bool loadingItems = false;
  String? itemsError;
  // Bumped when another album is opened, to drop late answers of the previous one.
  int _generation = 0;

  /// By id, in the order they were selected.
  final LinkedHashMap<int, GalleryItem> selected = LinkedHashMap();
  int? _anchorId;

  bool get hasMore => _hasMore;

  // May be called twice: a session can be closed by both sides.
  // ignore: must_call_super
  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    for (final c in _pending.values.toList()) {
      if (!c.isCompleted) c.completeError('closed');
    }
    _pending.clear();
    super.dispose();
  }

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  void onResponse(Map<String, dynamic> evt) {
    try {
      final Map<String, dynamic> res = json.decode(evt['value']);
      _pending.remove(res['id'])?.complete(res);
    } catch (e) {
      debugPrint('Failed to decode gallery response: $e');
    }
  }

  Future<Map<String, dynamic>> _request(void Function(int reqId) send) async {
    if (_disposed) throw 'closed';
    final id = ++_lastReqId;
    final completer = Completer<Map<String, dynamic>>();
    _pending[id] = completer;
    try {
      send(id);
      final res = await completer.future
          .timeout(timeout, onTimeout: () => throw 'Timeout');
      final String error = res['error'] ?? '';
      if (error.isNotEmpty) throw error;
      return res;
    } finally {
      _pending.remove(id);
    }
  }

  /// Reads the gallery again, photos taken meanwhile included.
  Future<void> refresh() async {
    if (loadingAlbums) return;
    loadingAlbums = true;
    albumsError = null;
    _notify();
    try {
      final res = await _request(_transport.albums);
      albums = [for (final a in res['albums'] ?? []) GalleryAlbum.fromJson(a)];
    } catch (e) {
      albumsError = '$e';
    }
    loadingAlbums = false;
    if (_disposed) return;
    if (albumsError == null) {
      await openAlbum(albumId);
    } else {
      _notify();
    }
  }

  Future<void> openAlbum(String id) async {
    _generation++;
    albumId = id;
    items.clear();
    _itemIds.clear();
    _offset = 0;
    _hasMore = true;
    loadingItems = false;
    selected.clear();
    _anchorId = null;
    await loadMore();
  }

  Future<void> loadMore() async {
    if (loadingItems || !_hasMore || _disposed) return;
    final generation = _generation;
    loadingItems = true;
    itemsError = null;
    _notify();
    String? error;
    List<GalleryItem> page = [];
    int total = 0;
    try {
      final res = await _request(
          (id) => _transport.items(id, albumId, _offset, pageSize));
      page = [for (final i in res['items'] ?? []) GalleryItem.fromJson(i)];
      total = res['total'] ?? 0;
    } catch (e) {
      error = '$e';
    }
    if (generation != _generation || _disposed) return;
    loadingItems = false;
    itemsError = error;
    if (error == null) {
      _offset += page.length;
      _hasMore = page.isNotEmpty && _offset < total;
      // A photo taken while browsing shifts the pages, which then overlap.
      items.addAll(page.where((i) => _itemIds.add(i.id)));
    }
    _notify();
  }

  /// Selects the whole open album, not only what has been shown so far.
  Future<void> selectAll() async {
    final generation = _generation;
    while (_hasMore) {
      if (loadingItems) {
        await Future.delayed(const Duration(milliseconds: 100));
      } else {
        await loadMore();
        if (itemsError != null) return;
      }
      if (generation != _generation || _disposed) return;
    }
    setSelected(items, true);
  }

  bool isSelected(GalleryItem item) => selected.containsKey(item.id);

  /// Toggles [item], or with [range] selects from the last toggled one to it.
  void toggle(GalleryItem item, {bool range = false}) {
    final anchor =
        range ? items.indexWhere((i) => i.id == _anchorId) : -1;
    final index = items.indexWhere((i) => i.id == item.id);
    if (anchor >= 0 && index >= 0) {
      final from = anchor < index ? anchor : index;
      final to = anchor < index ? index : anchor;
      for (final i in items.getRange(from, to + 1)) {
        selected[i.id] = i;
      }
    } else if (selected.remove(item.id) == null) {
      selected[item.id] = item;
    }
    _anchorId = item.id;
    _notify();
  }

  void setSelected(Iterable<GalleryItem> list, bool value) {
    for (final i in list) {
      value ? selected[i.id] = i : selected.remove(i.id);
    }
    _notify();
  }

  void clearSelection() {
    selected.clear();
    _anchorId = null;
    _notify();
  }

  // Thumbnails. The latest requested go first, as those are on screen, and the
  // ones scrolled away before their turn are skipped.
  final LinkedHashMap<int, Uint8List> _thumbnails = LinkedHashMap();
  int _thumbnailBytes = 0;
  final _noThumbnail = <int>{};
  final LinkedHashMap<int, _ThumbnailRequest> _queue = LinkedHashMap();
  final _running = <int, _ThumbnailRequest>{};

  Uint8List? cachedThumbnail(int mediaId) {
    final data = _thumbnails.remove(mediaId);
    if (data != null) _thumbnails[mediaId] = data; // now the most recent
    return data;
  }

  /// Null if there is none. Call [cancelThumbnail] once if it is not needed
  /// anymore before this completes.
  Future<Uint8List?> thumbnail(int mediaId, bool isVideo) {
    final cached = cachedThumbnail(mediaId);
    if (cached != null || _noThumbnail.contains(mediaId) || _disposed) {
      return Future.value(cached);
    }
    var request = _running[mediaId];
    if (request == null) {
      request = _queue.remove(mediaId) ?? _ThumbnailRequest(mediaId, isVideo);
      _queue[mediaId] = request;
    }
    request.waiting++;
    _runThumbnails();
    return request.completer.future;
  }

  void cancelThumbnail(int mediaId) {
    final request = _queue[mediaId];
    if (request != null && --request.waiting <= 0) {
      _queue.remove(mediaId);
      request.completer.complete(null);
    }
  }

  void _runThumbnails() {
    while (_running.length < _maxThumbnailRequests && _queue.isNotEmpty) {
      final request = _queue.remove(_queue.keys.last)!;
      _running[request.mediaId] = request;
      _fetchThumbnail(request);
    }
  }

  Future<void> _fetchThumbnail(_ThumbnailRequest request) async {
    final id = request.mediaId;
    Uint8List? data;
    try {
      final res = await _request((reqId) => _transport.thumbnail(
          reqId, id, request.isVideo, thumbnailSize));
      data = base64Decode(res['thumbnail']);
      _thumbnails[id] = data;
      _thumbnailBytes += data.length;
      while (_thumbnailBytes > _maxCachedThumbnailBytes) {
        _thumbnailBytes -= _thumbnails.remove(_thumbnails.keys.first)!.length;
      }
    } catch (e) {
      if (e == 'gallery-no-thumbnail') _noThumbnail.add(id);
      debugPrint('Thumbnail of $id: $e');
    }
    _running.remove(id);
    request.completer.complete(data);
    if (!_disposed) _runThumbnails();
  }
}
