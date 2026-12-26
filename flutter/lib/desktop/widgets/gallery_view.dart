import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/models/file_model.dart';
import 'package:flutter_hbb/models/gallery_model.dart';
import 'package:get/get.dart';

/// The remote side of the file manager when the peer is a phone that shares its
/// gallery: [files] and the gallery as two tabs. Just [files] otherwise.
class RemoteFilesOrGallery extends StatefulWidget {
  final bool Function() isGallerySupported;
  final FileModel model;

  /// [active] is false while the gallery is shown.
  final Widget Function(bool active) files;

  const RemoteFilesOrGallery(
      {Key? key,
      required this.isGallerySupported,
      required this.model,
      required this.files})
      : super(key: key);

  @override
  State<RemoteFilesOrGallery> createState() => _RemoteFilesOrGalleryState();
}

class _RemoteFilesOrGalleryState extends State<RemoteFilesOrGallery> {
  bool _showGallery = false;

  void _show(bool gallery) {
    if (_showGallery == gallery) return;
    final model = widget.model;
    if (model.previewTarget.value?.isLocal == false) {
      model.previewTarget.value = null;
    }
    setState(() => _showGallery = gallery);
    if (gallery && model.gallery.albums == null) model.gallery.refresh();
  }

  @override
  Widget build(BuildContext context) {
    return Obx(() {
      final supported = widget.isGallerySupported();
      final gallery = supported && _showGallery;
      // `files` always has the same place in the tree, to keep its state.
      return Column(
        children: [
          if (supported)
            Row(
              children: [
                _tab(Icons.folder_outlined, 'Files', !gallery,
                    () => _show(false)),
                const SizedBox(width: 8),
                _tab(Icons.photo_library_outlined, 'Gallery', gallery,
                    () => _show(true)),
              ],
            ).paddingOnly(left: 24, right: 24, top: 12),
          Expanded(
            key: const ValueKey('content'),
            child: Stack(
              children: [
                Offstage(offstage: gallery, child: widget.files(!gallery)),
                if (gallery) GalleryView(model: widget.model),
              ],
            ),
          ),
        ],
      );
    });
  }

  Widget _tab(IconData icon, String label, bool selected, VoidCallback onTap) {
    final color =
        selected ? Colors.white : Theme.of(context).tabBarTheme.labelColor;
    return Expanded(
      child: Material(
        color: selected ? MyTheme.accent : Theme.of(context).cardColor,
        borderRadius: BorderRadius.circular(8),
        child: InkWell(
          borderRadius: BorderRadius.circular(8),
          onTap: onTap,
          child: Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(icon, size: 16, color: color),
              const SizedBox(width: 6),
              Flexible(
                child: Text(translate(label),
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 13, color: color)),
              ),
            ],
          ).paddingSymmetric(vertical: 8, horizontal: 8),
        ),
      ),
    );
  }
}

String _albumName(GalleryAlbum album) {
  switch (album.id) {
    case kGalleryAlbumAll:
      return translate('All photos');
    case kGalleryAlbumFavorites:
      return translate('Favorites');
    case kGalleryAlbumVideos:
      return translate('Videos');
    default:
      return album.name;
  }
}

String _errorText(String error) {
  switch (error) {
    case 'gallery-no-permission':
      return translate('gallery_no_permission_tip');
    case 'one-way-file-transfer-tip':
      return translate('one-way-file-transfer-tip');
    case 'Timeout':
      return translate('Timeout');
    default:
      return translate('gallery_error_tip');
  }
}

String formatGalleryDuration(Duration d) {
  String two(int n) => n.toString().padLeft(2, '0');
  final minutes = d.inMinutes.remainder(60);
  final seconds = two(d.inSeconds.remainder(60));
  return d.inHours > 0
      ? '${d.inHours}:${two(minutes)}:$seconds'
      : '$minutes:$seconds';
}

/// Photos by date and albums of the phone, to select what to copy to the
/// folder open on the local side.
class GalleryView extends StatefulWidget {
  final FileModel model;
  const GalleryView({Key? key, required this.model}) : super(key: key);

  @override
  State<GalleryView> createState() => _GalleryViewState();
}

/// One line of the photo list: the header of a day, or some of its photos.
class _Row {
  final List<GalleryItem> day;
  final List<GalleryItem>? tiles;
  _Row.header(this.day) : tiles = null;
  _Row.tiles(this.day, this.tiles);
}

class _GalleryViewState extends State<GalleryView> {
  static const _tileExtent = 112.0;
  static const _spacing = 4.0;
  static const _headerHeight = 38.0;

  final _scrollController = ScrollController(keepScrollOffset: false);
  bool _showAlbums = false;

  GalleryModel get gallery => widget.model.gallery;

  @override
  void initState() {
    super.initState();
    _scrollController.addListener(_loadMoreIfNeeded);
  }

  @override
  void dispose() {
    _scrollController.dispose();
    super.dispose();
  }

  void _loadMoreIfNeeded() {
    if (!_scrollController.hasClients || gallery.itemsError != null) return;
    if (_scrollController.position.extentAfter < 1500) gallery.loadMore();
  }

  void _openAlbum(String id) {
    setState(() => _showAlbums = false);
    if (_scrollController.hasClients) _scrollController.jumpTo(0);
    gallery.openAlbum(id);
  }

  void _copy() {
    final model = widget.model;
    final items = SelectedItems(isLocal: false);
    // Not one by one with `add`, which searches the list every time.
    items.selectAll(galleryEntries(gallery.selected.values));
    model.remoteController
        .sendFiles(items, model.localController.directoryData());
    // The side panel shows the transfers when there is no preview.
    model.previewTarget.value = null;
    gallery.clearSelection();
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: gallery,
      builder: (context, _) => Container(
        margin: const EdgeInsets.all(16),
        padding: const EdgeInsets.all(8),
        child: Column(
          children: [
            _buildToolbar(),
            const SizedBox(height: 8),
            Expanded(child: _buildBody()),
            _buildFooter(),
          ],
        ),
      ),
    );
  }

  Widget _buildToolbar() {
    final album = gallery.albums
        ?.firstWhereOrNull((album) => album.id == gallery.albumId);
    final inAlbum = !_showAlbums && gallery.albumId != kGalleryAlbumAll;
    Widget tab(String label, bool selected, VoidCallback onTap) => TextButton(
          onPressed: onTap,
          child: Text(translate(label),
              style: TextStyle(
                  fontWeight: selected ? FontWeight.w600 : FontWeight.normal,
                  color: selected ? MyTheme.accent : MyTheme.darkGray)),
        );
    return Row(
      children: [
        if (inAlbum) ...[
          IconButton(
            tooltip: translate('Back'),
            iconSize: 18,
            icon: const Icon(Icons.arrow_back),
            onPressed: () => setState(() => _showAlbums = true),
          ),
          Expanded(
            child: Text(album == null ? '' : _albumName(album),
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontWeight: FontWeight.w600)),
          ),
        ] else ...[
          tab('Photos', !_showAlbums, () {
            if (_showAlbums) _openAlbum(kGalleryAlbumAll);
          }),
          tab('Albums', _showAlbums, () => setState(() => _showAlbums = true)),
          const Spacer(),
        ],
        if (!_showAlbums && gallery.items.isNotEmpty)
          IconButton(
            tooltip: translate('Select All'),
            iconSize: 18,
            icon: const Icon(Icons.select_all),
            onPressed: gallery.selectAll,
          ),
        IconButton(
          tooltip: translate('Refresh'),
          iconSize: 18,
          icon: const Icon(Icons.refresh),
          onPressed: gallery.loadingAlbums ? null : gallery.refresh,
        ),
      ],
    );
  }

  Widget _buildBody() {
    if (gallery.albumsError != null) {
      return _buildError(gallery.albumsError!, gallery.refresh);
    }
    final albums = gallery.albums;
    if (albums == null) {
      return const Center(child: CircularProgressIndicator());
    }
    if (albums.isEmpty) return _buildEmpty();
    return _showAlbums ? _buildAlbums(albums) : _buildPhotos();
  }

  Widget _buildEmpty() => Center(
      child: Text(translate('No photos'),
          style: TextStyle(color: MyTheme.darkGray)));

  Widget _buildError(String error, VoidCallback retry) {
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(_errorText(error), textAlign: TextAlign.center),
          TextButton(onPressed: retry, child: Text(translate('Retry'))),
        ],
      ),
    );
  }

  Widget _buildAlbums(List<GalleryAlbum> albums) {
    return GridView.builder(
      gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(
        maxCrossAxisExtent: 160,
        mainAxisExtent: 186,
        crossAxisSpacing: 10,
        mainAxisSpacing: 10,
      ),
      itemCount: albums.length,
      itemBuilder: (context, index) {
        final album = albums[index];
        return InkWell(
          borderRadius: BorderRadius.circular(8),
          onTap: () => _openAlbum(album.id),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(8),
                  child: _Thumbnail(
                      key: ValueKey(album.coverId),
                      gallery: gallery,
                      mediaId: album.coverId,
                      isVideo: album.coverIsVideo),
                ),
              ),
              const SizedBox(height: 4),
              Text(_albumName(album),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontSize: 13)),
              Text('${album.count}',
                  style: TextStyle(fontSize: 11, color: MyTheme.darkGray)),
            ],
          ),
        );
      },
    );
  }

  Widget _buildPhotos() {
    if (gallery.items.isEmpty) {
      if (gallery.itemsError != null) {
        return _buildError(gallery.itemsError!, gallery.loadMore);
      }
      return gallery.loadingItems
          ? const Center(child: CircularProgressIndicator())
          : _buildEmpty();
    }
    return LayoutBuilder(builder: (context, constraints) {
      final columns = (constraints.maxWidth / _tileExtent).ceil().clamp(2, 50);
      final tile =
          (constraints.maxWidth - _spacing * (columns - 1)) / columns;
      final rows = _rows(columns);
      // The first page may not fill a tall window, which then can't scroll.
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _loadMoreIfNeeded();
      });
      return ListView.builder(
        controller: _scrollController,
        itemCount: rows.length + 1,
        itemExtentBuilder: (index, _) {
          if (index > rows.length) return null;
          return index == rows.length || rows[index].tiles == null
              ? _headerHeight
              : tile + _spacing;
        },
        itemBuilder: (context, index) {
          if (index == rows.length) return _buildListEnd();
          final row = rows[index];
          final tiles = row.tiles;
          if (tiles == null) return _buildDayHeader(row.day);
          return Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              for (var i = 0; i < tiles.length; i++)
                Padding(
                  padding: EdgeInsets.only(left: i == 0 ? 0 : _spacing),
                  child: SizedBox.square(
                      dimension: tile, child: _buildTile(tiles[i])),
                ),
            ],
          );
        },
      );
    });
  }

  List<_Row> _rows(int columns) {
    final rows = <_Row>[];
    final items = gallery.items;
    var start = 0;
    while (start < items.length) {
      final date = DateUtils.dateOnly(items[start].taken);
      var end = start + 1;
      while (end < items.length &&
          DateUtils.isSameDay(items[end].taken, date)) {
        end++;
      }
      final day = items.sublist(start, end);
      rows.add(_Row.header(day));
      for (var i = 0; i < day.length; i += columns) {
        rows.add(_Row.tiles(
            day, day.sublist(i, (i + columns).clamp(0, day.length))));
      }
      start = end;
    }
    return rows;
  }

  Widget _buildListEnd() {
    if (gallery.itemsError != null) {
      return Center(
        child: TextButton(
            onPressed: gallery.loadMore,
            child: Text(
                '${_errorText(gallery.itemsError!)} · ${translate('Retry')}',
                overflow: TextOverflow.ellipsis)),
      );
    }
    if (!gallery.loadingItems) return const SizedBox.shrink();
    return const Center(
        child: SizedBox.square(
            dimension: 18, child: CircularProgressIndicator(strokeWidth: 2)));
  }

  String _dayLabel(DateTime day) {
    final today = DateUtils.dateOnly(DateTime.now());
    if (DateUtils.isSameDay(day, today)) return translate('Today');
    if (DateUtils.isSameDay(day, DateUtils.addDaysToDate(today, -1))) {
      return translate('Yesterday');
    }
    String two(int n) => n.toString().padLeft(2, '0');
    return '${two(day.day)}/${two(day.month)}/${day.year}';
  }

  Widget _buildDayHeader(List<GalleryItem> day) {
    final all = day.every(gallery.isSelected);
    return Row(
      children: [
        Text(_dayLabel(day.first.taken),
            style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 13)),
        const Spacer(),
        IconButton(
          tooltip: translate(all ? 'Unselect All' : 'Select All'),
          iconSize: 18,
          color: all ? MyTheme.accent : MyTheme.darkGray,
          icon: Icon(all ? Icons.check_circle : Icons.check_circle_outline),
          onPressed: () => gallery.setSelected(day, !all),
        ),
      ],
    );
  }

  Widget _buildTile(GalleryItem item) {
    return _GalleryTile(
      key: ValueKey(item.id),
      gallery: gallery,
      item: item,
      selected: gallery.isSelected(item),
      onTap: () => gallery.toggle(item,
          range: HardwareKeyboard.instance.isShiftPressed),
      onPreview: () => widget.model.previewTarget.value =
          PreviewTarget(false, item.toEntry()),
    );
  }

  Widget _buildFooter() {
    final selected = gallery.selected.values;
    if (selected.isEmpty) return const SizedBox.shrink();
    final size = selected.fold<int>(0, (sum, item) => sum + item.size);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      margin: const EdgeInsets.only(top: 8),
      decoration: BoxDecoration(
        color: Theme.of(context).cardColor,
        borderRadius: BorderRadius.circular(8),
      ),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                    '${selected.length} ${translate('selected')} · '
                    '${readableFileSize(size.toDouble())}',
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontSize: 12)),
                Obx(() => Text(
                    '→ ${widget.model.localController.directory.value.path}',
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 11, color: MyTheme.darkGray))),
              ],
            ),
          ),
          IconButton(
            tooltip: translate('Unselect All'),
            iconSize: 18,
            icon: const Icon(Icons.close),
            onPressed: gallery.clearSelection,
          ),
          ElevatedButton.icon(
            onPressed: _copy,
            icon: const Icon(Icons.download, size: 16),
            label: Text(translate('Copy to PC')),
          ),
        ],
      ),
    );
  }
}

class _GalleryTile extends StatefulWidget {
  final GalleryModel gallery;
  final GalleryItem item;
  final bool selected;
  final VoidCallback onTap;
  final VoidCallback onPreview;

  const _GalleryTile(
      {Key? key,
      required this.gallery,
      required this.item,
      required this.selected,
      required this.onTap,
      required this.onPreview})
      : super(key: key);

  @override
  State<_GalleryTile> createState() => _GalleryTileState();
}

class _GalleryTileState extends State<_GalleryTile> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    final item = widget.item;
    const shadow = [Shadow(blurRadius: 4, color: Colors.black)];
    return Tooltip(
      message: '${item.name}\n${readableFileSize(item.size.toDouble())}',
      waitDuration: const Duration(milliseconds: 800),
      child: MouseRegion(
        onEnter: (_) => setState(() => _hover = true),
        onExit: (_) => setState(() => _hover = false),
        child: GestureDetector(
          onTap: widget.onTap,
          child: Stack(
            fit: StackFit.expand,
            children: [
              ClipRRect(
                borderRadius: BorderRadius.circular(4),
                child: _Thumbnail(
                    gallery: widget.gallery,
                    mediaId: item.id,
                    isVideo: item.isVideo),
              ),
              if (widget.selected)
                Container(
                  decoration: BoxDecoration(
                    color: MyTheme.accent.withOpacity(0.25),
                    border: Border.all(color: MyTheme.accent, width: 3),
                    borderRadius: BorderRadius.circular(4),
                  ),
                ),
              if (widget.selected || _hover)
                Positioned(
                  top: 5,
                  left: 5,
                  child: Icon(
                      widget.selected
                          ? Icons.check_circle
                          : Icons.circle_outlined,
                      size: 20,
                      color: widget.selected ? MyTheme.accent : Colors.white,
                      shadows: widget.selected ? null : shadow),
                ),
              if (item.isVideo)
                Positioned(
                  left: 6,
                  bottom: 5,
                  child: Row(
                    children: [
                      const Icon(Icons.play_arrow,
                          size: 15, color: Colors.white, shadows: shadow),
                      Text(formatGalleryDuration(item.duration),
                          style: const TextStyle(
                              fontSize: 11,
                              color: Colors.white,
                              shadows: shadow)),
                    ],
                  ),
                ),
              if (item.isFavorite)
                const Positioned(
                  right: 6,
                  bottom: 5,
                  child: Icon(Icons.favorite,
                      size: 14, color: Colors.white, shadows: shadow),
                ),
              if (_hover)
                Positioned(
                  top: 0,
                  right: 0,
                  child: IconButton(
                    tooltip: translate('Preview'),
                    iconSize: 18,
                    visualDensity: VisualDensity.compact,
                    icon: const Icon(Icons.open_in_full,
                        color: Colors.white, shadows: shadow),
                    onPressed: widget.onPreview,
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

class _Thumbnail extends StatefulWidget {
  final GalleryModel gallery;
  final int mediaId;
  final bool isVideo;

  const _Thumbnail(
      {Key? key,
      required this.gallery,
      required this.mediaId,
      required this.isVideo})
      : super(key: key);

  @override
  State<_Thumbnail> createState() => _ThumbnailState();
}

class _ThumbnailState extends State<_Thumbnail> {
  Uint8List? _data;
  bool _loading = false;

  @override
  void initState() {
    super.initState();
    _data = widget.gallery.cachedThumbnail(widget.mediaId);
    if (_data == null) _load();
  }

  Future<void> _load() async {
    _loading = true;
    final data =
        await widget.gallery.thumbnail(widget.mediaId, widget.isVideo);
    _loading = false;
    if (mounted) setState(() => _data = data);
  }

  @override
  void dispose() {
    if (_loading) widget.gallery.cancelThumbnail(widget.mediaId);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final data = _data;
    final placeholder = Container(
      color: Theme.of(context).hoverColor,
      child: Icon(
          widget.isVideo ? Icons.movie_outlined : Icons.image_outlined,
          color: MyTheme.darkGray.withOpacity(0.5)),
    );
    if (data == null) return placeholder;
    return Image.memory(data,
        width: double.infinity,
        height: double.infinity,
        fit: BoxFit.cover,
        gaplessPlayback: true,
        errorBuilder: (_, __, ___) => placeholder);
  }
}
