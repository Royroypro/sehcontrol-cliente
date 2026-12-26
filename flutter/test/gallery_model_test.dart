import 'dart:async';
import 'dart:convert';

import 'package:flutter_hbb/models/gallery_model.dart';
import 'package:flutter_test/flutter_test.dart';

Map<String, dynamic> item(int id,
        {String? path, int? taken, bool video = false}) =>
    {
      'id': id,
      'path': path ?? '/storage/emulated/0/DCIM/$id.jpg',
      'size': 10,
      'modified_time': 1700000000,
      'taken_time': taken ?? 1700000000000 - id,
      'is_video': video,
      'duration': 0,
      'is_favorite': false,
    };

/// A phone with [count] photos.
class FakePhone implements GalleryTransport {
  late final GalleryModel model;
  int count;
  String error = '';
  bool silent = false;
  final itemRequests = <(String, int)>[];
  final thumbnailRequests = <(int, int)>[];

  FakePhone(this.count, {Duration timeout = const Duration(seconds: 5)}) {
    model = GalleryModel.withTransport(this, timeout: timeout);
  }

  void answer(int reqId, Map<String, dynamic> value) {
    if (silent) return;
    final res = json.encode({'id': reqId, 'error': error, ...value});
    scheduleMicrotask(() => model.onResponse({'value': res}));
  }

  @override
  void albums(int reqId) => answer(reqId, {
        'albums': [
          {
            'id': 'all',
            'name': '',
            'count': count,
            'cover_id': 0,
            'cover_is_video': false
          }
        ]
      });

  @override
  void items(int reqId, String albumId, int offset, int limit) {
    itemRequests.add((albumId, offset));
    final end = (offset + limit).clamp(0, count);
    answer(reqId, {
      'items': [for (var i = offset; i < end; i++) item(i)],
      'offset': offset,
      'total': count,
    });
  }

  @override
  void thumbnail(int reqId, int mediaId, bool isVideo, int size) =>
      thumbnailRequests.add((reqId, mediaId));
}

void main() {
  test('loads the photos in pages until the last one', () async {
    final phone = FakePhone(450);
    final model = phone.model;
    await model.refresh();
    expect(model.albums!.single.count, 450);
    expect(model.items.length, 200);
    await model.loadMore();
    await model.loadMore();
    await model.loadMore();
    expect(model.items.length, 450);
    expect(model.hasMore, isFalse);
    expect(phone.itemRequests, [('all', 0), ('all', 200), ('all', 400)]);
  });

  test('overlapping pages do not repeat photos', () async {
    final phone = FakePhone(300);
    final model = phone.model;
    await model.openAlbum('all');
    phone.silent = true;
    final more = model.loadMore();
    model.onResponse({
      'value': json.encode({
        'id': 2,
        'items': [item(199), item(200)],
        'total': 300
      })
    });
    await more;
    expect(model.items.length, 201);
  });

  test('late photos of another album are dropped', () async {
    final phone = FakePhone(3);
    final model = phone.model;
    phone.silent = true;
    final first = model.openAlbum('b:1');
    phone.silent = false;
    await model.openAlbum('b:2');
    model.onResponse({
      'value': json.encode({
        'id': 1,
        'items': [item(99)],
        'total': 1
      })
    });
    await first;
    expect(model.albumId, 'b:2');
    expect(model.items.map((i) => i.id), [0, 1, 2]);
  });

  test('reports errors and recovers with a retry', () async {
    final phone = FakePhone(3)..error = 'gallery-no-permission';
    await phone.model.refresh();
    expect(phone.model.albumsError, 'gallery-no-permission');
    expect(phone.model.loadingAlbums, isFalse);
    phone.error = '';
    await phone.model.refresh();
    expect(phone.model.albumsError, isNull);
    expect(phone.model.items.length, 3);
  });

  test('gives up if the phone does not answer', () async {
    final phone = FakePhone(3, timeout: const Duration(milliseconds: 20))
      ..silent = true;
    await phone.model.refresh();
    expect(phone.model.albumsError, 'Timeout');
  });

  test('select all includes the photos not loaded yet', () async {
    final phone = FakePhone(450);
    await phone.model.openAlbum('all');
    await phone.model.selectAll();
    expect(phone.model.selected.length, 450);
  });

  test('toggles and selects ranges', () async {
    final model = FakePhone(10).model;
    await model.openAlbum('all');
    model.toggle(model.items[6]);
    model.toggle(model.items[3], range: true);
    expect(model.selected.keys.toSet(), {3, 4, 5, 6});
    model.toggle(model.items[4]);
    expect(model.selected.keys.toSet(), {3, 5, 6});
    model.clearSelection();
    expect(model.selected, isEmpty);
  });

  test('thumbnails: few at once, latest first, unneeded ones skipped',
      () async {
    final phone = FakePhone(0);
    final model = phone.model;
    final futures = [for (var i = 0; i < 10; i++) model.thumbnail(i, false)];
    expect(phone.thumbnailRequests.map((r) => r.$2), [0, 1, 2, 3, 4, 5]);
    model.cancelThumbnail(9);
    expect(await futures[9], isNull);

    final data = [1, 2, 3];
    model.onResponse({
      'value': json.encode({
        'id': phone.thumbnailRequests.first.$1,
        'error': '',
        'thumbnail': base64Encode(data)
      })
    });
    expect(await futures[0], data);
    expect(model.cachedThumbnail(0), data);
    expect(phone.thumbnailRequests.last.$2, 8);
    // Already cached
    final sent = phone.thumbnailRequests.length;
    expect(await model.thumbnail(0, false), data);
    expect(phone.thumbnailRequests.length, sent);
  });

  test('closing answers what is pending', () async {
    final phone = FakePhone(3)..silent = true;
    final refresh = phone.model.refresh();
    final thumbnail = phone.model.thumbnail(1, false);
    phone.model.dispose();
    phone.model.dispose();
    await refresh;
    expect(await thumbnail, isNull);
  });

  test('names are unique and can not leave the destination', () {
    names(List<String> paths) => galleryEntries([
          for (final (i, path) in paths.indexed)
            GalleryItem.fromJson(item(i, path: path))
        ]).map((e) => e.name).toList();
    expect(names(['/a/IMG.jpg', '/b/img.JPG', '/c/IMG.jpg', '/d/IMG (1).jpg']),
        ['IMG.jpg', 'img (1).JPG', 'IMG (2).jpg', 'IMG (1) (1).jpg']);
    expect(names([r'/a/..\..\evil.exe', '/a/..', '/a/10:30.jpg']),
        ['.._.._evil.exe', '1', '10_30.jpg']);
  });
}
