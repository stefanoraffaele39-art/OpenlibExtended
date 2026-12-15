// Paged EPUB reader: real pages, not a scrolling list.
//
// Each chapter is laid out by a WebView with CSS multi-column, so the text
// is cut into screen-sized pages that are shown one at a time. Tapping the
// left/right edge turns the page; at the edge of a chapter the previous or
// next chapter is loaded. The reading position is saved as
// "pg:<chapter>:<fraction>".

// Dart imports:
import 'dart:async';
import 'dart:convert';
import 'dart:io';

// Flutter imports:
import 'package:flutter/material.dart';

// Package imports:
import 'package:epubx/epubx.dart' as epub;
import 'package:flutter_inappwebview/flutter_inappwebview.dart';

// Project imports:
import 'package:openlib/services/database.dart' show MyLibraryDb;
import 'package:openlib/ui/components/reader_navigation.dart';

class _SpineEntry {
  _SpineEntry(this.href, this.html);
  final String href;
  final String html;
}

class _TocEntry {
  _TocEntry(this.title, this.spineIndex, this.depth);
  final String title;
  final int spineIndex;
  final int depth;
}

/// The saved position of the paged reader.
class _PagedPosition {
  const _PagedPosition(this.chapter, this.fraction);
  final int chapter;
  final double fraction;

  static _PagedPosition? parse(String? saved) {
    if (saved == null || !saved.startsWith('pg:')) return null;
    final parts = saved.split(':');
    if (parts.length != 3) return null;
    final chapter = int.tryParse(parts[1]);
    final fraction = double.tryParse(parts[2]);
    if (chapter == null || fraction == null || chapter < 0) return null;
    return _PagedPosition(chapter, fraction.clamp(0.0, 1.0).toDouble());
  }
}

class PagedEpubViewer extends StatefulWidget {
  const PagedEpubViewer({
    super.key,
    required this.filePath,
    required this.fileName,
    required this.nav,
    required this.onNavChanged,
  });

  final String filePath;
  final String fileName;
  final ReaderNavSettings nav;
  final ValueChanged<ReaderNavSettings> onNavChanged;

  @override
  State<PagedEpubViewer> createState() => _PagedEpubViewerState();
}

class _PagedEpubViewerState extends State<PagedEpubViewer>
    with WidgetsBindingObserver {
  static const _minFontSize = 10.0;
  static const _maxFontSize = 32.0;
  static const _fontSizeStep = 2.0;
  static const _darkBackground = '#262624';
  static const _darkText = '#F5F4EE';
  static const _lightBackground = '#FFFFFF';
  static const _lightText = '#1B1B1B';

  epub.EpubBook? _book;
  String? _error;
  List<_SpineEntry> _spine = [];
  List<_TocEntry> _toc = [];
  final Map<String, String> _dataUriCache = {};

  InAppWebViewController? _web;
  String? _initialHtml;

  int _chapter = 0;
  int _page = 0;
  int _total = 1;
  double _fontSize = 18;
  bool _busy = true;
  bool _isDark = false;

  Timer? _saveTimer;
  Timer? _busyGuard;

  late ReaderNavSettings _nav = widget.nav;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _init();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _saveTimer?.cancel();
    _busyGuard?.cancel();
    _savePositionNow();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.inactive) {
      _savePositionNow();
    }
  }

  // ------------------------------------------------------------------
  // Loading
  // ------------------------------------------------------------------

  Future<void> _init() async {
    try {
      final db = MyLibraryDb.instance;
      final saved = await db.getBookState(widget.fileName).catchError((_) {
        return null;
      });
      final savedSize = await db
          .getPreference('readerFontSize')
          .catchError((_) => null);
      final parsedSize = double.tryParse(savedSize?.toString() ?? '');
      if (parsedSize != null &&
          parsedSize >= _minFontSize &&
          parsedSize <= _maxFontSize) {
        _fontSize = parsedSize;
      }

      final bytes = await File(widget.filePath).readAsBytes();
      final book = await epub.EpubReader.readBook(bytes);
      final spine = _buildSpine(book);
      if (spine.isEmpty) {
        throw 'This EPUB has no readable chapters.';
      }

      final position = _PagedPosition.parse(saved);
      final chapter = (position?.chapter ?? 0).clamp(0, spine.length - 1).toInt();

      _book = book;
      _spine = spine;
      _toc = _buildToc(book, spine);
      _chapter = chapter;
      if (!mounted) return;
      _isDark = Theme.of(context).brightness == Brightness.dark;
      _initialHtml = _chapterHtml(chapter, position?.fraction ?? 0, false);
      setState(() {});
    } catch (e) {
      if (mounted) setState(() => _error = e.toString());
    }
  }

  List<_SpineEntry> _buildSpine(epub.EpubBook book) {
    final htmlMap = book.Content?.Html ?? <String, epub.EpubTextContentFile>{};
    final entries = <_SpineEntry>[];

    final manifest = <String, epub.EpubManifestItem>{};
    for (final item
        in book.Schema?.Package?.Manifest?.Items ?? <epub.EpubManifestItem>[]) {
      final id = item.Id;
      if (id != null) manifest[id] = item;
    }

    for (final ref
        in book.Schema?.Package?.Spine?.Items ?? <epub.EpubSpineItemRef>[]) {
      final href = manifest[ref.IdRef]?.Href;
      if (href == null) continue;
      final file = htmlMap[href] ?? htmlMap[Uri.decodeFull(href)];
      final content = file?.Content;
      if (content == null || content.trim().isEmpty) continue;
      entries.add(_SpineEntry(href, content));
    }

    // Broken or missing spine: fall back to every HTML file in the book.
    if (entries.isEmpty) {
      htmlMap.forEach((href, file) {
        final content = file.Content;
        if (content != null && content.trim().isNotEmpty) {
          entries.add(_SpineEntry(href, content));
        }
      });
    }
    return entries;
  }

  List<_TocEntry> _buildToc(epub.EpubBook book, List<_SpineEntry> spine) {
    final result = <_TocEntry>[];
    void walk(List<epub.EpubChapter>? chapters, int depth) {
      for (final chapter in chapters ?? <epub.EpubChapter>[]) {
        final file = chapter.ContentFileName;
        if (file != null) {
          final index = spine.indexWhere((e) =>
              e.href == file || Uri.decodeFull(e.href) == file);
          if (index >= 0) {
            result.add(_TocEntry(
                (chapter.Title ?? '').trim().isEmpty
                    ? 'Chapter ${result.length + 1}'
                    : chapter.Title!.trim(),
                index,
                depth));
          }
        }
        walk(chapter.SubChapters, depth + 1);
      }
    }

    walk(book.Chapters, 0);
    return result;
  }

  // ------------------------------------------------------------------
  // HTML for one chapter
  // ------------------------------------------------------------------

  String _bodyOf(String html) {
    final match = RegExp(r'<body[^>]*>([\s\S]*)</body>', caseSensitive: false)
        .firstMatch(html);
    var body = match != null ? match.group(1)! : html;
    body = body
        .replaceAll(RegExp(r'<\?xml[\s\S]*?\?>'), '')
        .replaceAll(
            RegExp(r'<script[\s\S]*?</script>', caseSensitive: false), '')
        .replaceAll(RegExp(r'<style[\s\S]*?</style>', caseSensitive: false), '')
        .replaceAll(RegExp(r'<link[^>]*>', caseSensitive: false), '');
    // XHTML self-closing tags are not valid HTML: `<div/>` would open a
    // div that never closes and swallow the rest of the chapter.
    body = body.replaceAllMapped(
        RegExp(r'<(a|div|span|p|b|i|em|strong|section|h[1-6])(\s[^>]*?)?/>',
            caseSensitive: false),
        (m) => '<${m.group(1)}${m.group(2) ?? ''}></${m.group(1)}>');
    return body;
  }

  epub.EpubByteContentFile? _findImage(String chapterHref, String value) {
    final images = _book?.Content?.Images;
    if (images == null) return null;
    try {
      var clean = value;
      final cut = clean.indexOf(RegExp(r'[#?]'));
      if (cut >= 0) clean = clean.substring(0, cut);
      if (clean.isEmpty) return null;
      final base = Uri(path: '/${Uri.decodeFull(chapterHref)}');
      final resolved = base.resolve(clean).path;
      final key = resolved.startsWith('/') ? resolved.substring(1) : resolved;
      return images[key] ??
          images[Uri.decodeFull(key)] ??
          images[Uri.encodeFull(key)];
    } catch (_) {
      return null;
    }
  }

  String _mimeFor(String name) {
    final lower = name.toLowerCase();
    if (lower.endsWith('.png')) return 'image/png';
    if (lower.endsWith('.gif')) return 'image/gif';
    if (lower.endsWith('.svg')) return 'image/svg+xml';
    if (lower.endsWith('.webp')) return 'image/webp';
    return 'image/jpeg';
  }

  /// Replaces image references with data URIs so the WebView needs no
  /// access to the EPUB archive.
  String _inlineImages(String body, String chapterHref) {
    final pattern = RegExp(r'''(src|xlink:href|href)\s*=\s*(["'])([^"']+)\2''',
        caseSensitive: false);
    return body.replaceAllMapped(pattern, (m) {
      final attr = m.group(1)!;
      final quote = m.group(2)!;
      final value = m.group(3)!;
      if (value.startsWith('data:') ||
          value.startsWith('http') ||
          value.startsWith('#')) {
        return m.group(0)!;
      }
      final file = _findImage(chapterHref, value);
      final bytes = file?.Content;
      if (file == null || bytes == null) return m.group(0)!;
      final cacheKey = '${file.FileName}';
      final uri = _dataUriCache.putIfAbsent(
          cacheKey,
          () =>
              'data:${file.ContentMimeType ?? _mimeFor(file.FileName ?? value)};base64,${base64Encode(bytes)}');
      return '$attr=$quote$uri$quote';
    });
  }

  String _chapterHtml(int index, double fraction, bool lastPage) {
    final entry = _spine[index];
    final body = _inlineImages(_bodyOf(entry.html), entry.href);
    final bg = _isDark ? _darkBackground : _lightBackground;
    final fg = _isDark ? _darkText : _lightText;
    final fontPx = _fontSize.round();

    return '''<!DOCTYPE html>
<html>
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1, maximum-scale=1, user-scalable=no">
<style>
html, body { margin: 0; padding: 0; width: 100%; height: 100%; overflow: hidden;
  background: $bg; color: $fg; -webkit-text-size-adjust: none; }
#content { box-sizing: border-box; height: 100vh; padding: 24px 20px 20px 20px;
  column-width: calc(100vw - 40px); column-gap: 40px; column-fill: auto;
  font-family: serif; font-size: ${fontPx}px; line-height: 1.5;
  text-align: justify; -webkit-hyphens: auto; hyphens: auto; }
#content * { max-width: 100%; box-sizing: border-box; }
img, svg, video { max-width: 100%; max-height: calc(100vh - 60px); height: auto;
  object-fit: contain; break-inside: avoid; }
p { margin: 0 0 0.8em 0; }
h1, h2, h3, h4, h5, h6 { line-height: 1.25; break-after: avoid; }
a { color: inherit; text-decoration: none; }
pre, table { max-width: 100%; overflow-wrap: anywhere; white-space: pre-wrap; }
::selection { background: rgba(251, 1, 1, 0.35); }
</style>
</head>
<body>
<div id="content">$body</div>
<script>
var INIT = { last: $lastPage, fraction: $fraction };
var P = 0, T = 1;
var c = document.getElementById('content');
function call(name, arg) {
  if (window.flutter_inappwebview && window.flutter_inappwebview.callHandler) {
    window.flutter_inappwebview.callHandler(name, arg);
  } else {
    window.addEventListener('flutterInAppWebViewPlatformReady', function () {
      window.flutter_inappwebview.callHandler(name, arg);
    });
  }
}
function total() {
  var w = window.innerWidth;
  return Math.max(1, Math.ceil((c.scrollWidth - 2) / w));
}
function report() { call('state', { page: P, total: T }); }
function show(p) {
  T = total();
  P = Math.min(Math.max(p, 0), T - 1);
  c.style.transform = 'translateX(' + (-P * window.innerWidth) + 'px)';
  report();
}
window.turnPage = function (d) {
  var t = total();
  if (d > 0) {
    if (P < t - 1) { show(P + 1); return 'ok'; }
    return 'next';
  }
  if (P > 0) { show(P - 1); return 'ok'; }
  return 'prev';
};
window.addEventListener('load', function () {
  T = total();
  show(INIT.last ? T - 1 : Math.floor(INIT.fraction * T));
});
window.addEventListener('resize', function () {
  var f = T > 0 ? P / T : 0;
  T = total();
  show(Math.floor(f * T));
});
// Text selection near an edge must not scroll the hidden overflow.
document.addEventListener('scroll', function () { window.scrollTo(0, 0); });
document.addEventListener('click', function (e) {
  var s = window.getSelection();
  if (s && s.toString().length > 0) { return; }
  e.preventDefault();
  call('tap', { x: e.clientX / window.innerWidth });
}, true);
</script>
</body>
</html>''';
  }

  // ------------------------------------------------------------------
  // Page turning
  // ------------------------------------------------------------------

  Future<void> _loadChapter(int index,
      {double fraction = 0, bool lastPage = false}) async {
    final web = _web;
    if (web == null || index < 0 || index >= _spine.length) return;
    setState(() {
      _busy = true;
      _chapter = index;
    });
    // Never leave the reader stuck if the page fails to report back.
    _busyGuard?.cancel();
    _busyGuard = Timer(const Duration(seconds: 4), () {
      if (mounted && _busy) setState(() => _busy = false);
    });
    await web.loadData(
      data: _chapterHtml(index, fraction, lastPage),
      baseUrl: WebUri('about:blank'),
    );
  }

  Future<void> _turn(int direction) async {
    final web = _web;
    if (_busy || web == null) return;
    final result = (await web.evaluateJavascript(
            source: 'window.turnPage($direction)'))
        ?.toString()
        .replaceAll('"', '');
    if (result == 'next') {
      if (_chapter + 1 < _spine.length) {
        await _loadChapter(_chapter + 1);
      }
    } else if (result == 'prev') {
      if (_chapter > 0) {
        await _loadChapter(_chapter - 1, lastPage: true);
      }
    }
  }

  void _onTap(double x) {
    const edge = 0.33;
    final inLeft = x < edge;
    final inRight = x > 1 - edge;
    if (!inLeft && !inRight) return;
    // Western: right edge = next. Eastern (RTL): left edge = next.
    final next = _nav.rtl ? inLeft : inRight;
    _turn(next ? 1 : -1);
  }

  void _onState(int page, int total) {
    _busyGuard?.cancel();
    if (!mounted) return;
    setState(() {
      _page = page;
      _total = total;
      _busy = false;
    });
    _saveTimer?.cancel();
    _saveTimer = Timer(const Duration(milliseconds: 800), _savePositionNow);
  }

  void _savePositionNow() {
    if (_spine.isEmpty || _web == null) return;
    final fraction = _total > 0 ? _page / _total : 0.0;
    final position = 'pg:$_chapter:${fraction.toStringAsFixed(4)}';
    MyLibraryDb.instance.saveBookState(widget.fileName, position).catchError(
        (_) {});
  }

  Future<void> _changeFontSize(double delta) async {
    final next = (_fontSize + delta).clamp(_minFontSize, _maxFontSize);
    if (next == _fontSize) return;
    final fraction = _total > 0 ? _page / _total : 0.0;
    setState(() => _fontSize = next.toDouble());
    await MyLibraryDb.instance
        .savePreference('readerFontSize', next.toString())
        .catchError((_) {});
    await _loadChapter(_chapter, fraction: fraction);
  }

  void _changeNav(ReaderNavSettings next) {
    setState(() => _nav = next);
    next.save();
    widget.onNavChanged(next);
  }

  // ------------------------------------------------------------------
  // UI
  // ------------------------------------------------------------------

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final iconColor = theme.colorScheme.tertiary;
    final isDark = theme.brightness == Brightness.dark;
    final background = isDark ? const Color(0xFF262624) : Colors.white;

    return Scaffold(
      backgroundColor: background,
      appBar: AppBar(
        backgroundColor: isDark ? theme.colorScheme.surface : Colors.white,
        title: const Text('Openlib'),
        titleTextStyle: theme.textTheme.displayLarge,
        leading: IconButton(
          icon: Icon(Icons.arrow_back, color: iconColor),
          onPressed: () => Navigator.of(context).pop(),
        ),
        actions: [
          ReaderNavMenuButton(settings: _nav, onChanged: _changeNav),
          IconButton(
            tooltip: 'Smaller text',
            icon: Icon(Icons.text_decrease, color: iconColor),
            onPressed: _book == null ? null : () => _changeFontSize(-_fontSizeStep),
          ),
          Center(
            child: Text(
              _fontSize.round().toString(),
              style: TextStyle(
                  fontSize: 13, fontWeight: FontWeight.w900, color: iconColor),
            ),
          ),
          IconButton(
            tooltip: 'Larger text',
            icon: Icon(Icons.text_increase, color: iconColor),
            onPressed: _book == null ? null : () => _changeFontSize(_fontSizeStep),
          ),
        ],
      ),
      endDrawer: Drawer(child: _buildToc_()),
      body: _error != null
          ? Center(child: Text(_error!))
          : _initialHtml == null
              ? Center(
                  child: CircularProgressIndicator(
                      color: theme.colorScheme.secondary))
              : Column(
                  children: [
                    Expanded(
                      child: ColoredBox(
                        color: background,
                        child: InAppWebView(
                          initialData: InAppWebViewInitialData(
                              data: _initialHtml!,
                              baseUrl: WebUri('about:blank')),
                          initialSettings: InAppWebViewSettings(
                            javaScriptEnabled: true,
                            supportZoom: false,
                            transparentBackground: true,
                            disableHorizontalScroll: true,
                            disableVerticalScroll: true,
                            verticalScrollBarEnabled: false,
                            horizontalScrollBarEnabled: false,
                          ),
                          onWebViewCreated: (controller) {
                            _web = controller;
                            controller.addJavaScriptHandler(
                              handlerName: 'state',
                              callback: (args) {
                                final data = args.isNotEmpty ? args[0] : null;
                                if (data is Map) {
                                  _onState(
                                      (data['page'] as num).toInt(),
                                      (data['total'] as num).toInt());
                                }
                                return null;
                              },
                            );
                            controller.addJavaScriptHandler(
                              handlerName: 'tap',
                              callback: (args) {
                                final data = args.isNotEmpty ? args[0] : null;
                                if (data is Map && data['x'] is num) {
                                  _onTap((data['x'] as num).toDouble());
                                }
                                return null;
                              },
                            );
                          },
                        ),
                      ),
                    ),
                    Container(
                      height: 24,
                      color: background,
                      alignment: Alignment.center,
                      child: Text(
                        '${_chapter + 1}/${_spine.length}  ·  ${_page + 1}/$_total',
                        style: TextStyle(
                            fontSize: 12,
                            color: iconColor.withValues(alpha: 0.6)),
                      ),
                    ),
                  ],
                ),
    );
  }

  Widget _buildToc_() {
    if (_toc.isEmpty) {
      return ListView.builder(
        itemCount: _spine.length,
        itemBuilder: (context, i) => ListTile(
          title: Text('Chapter ${i + 1}'),
          selected: i == _chapter,
          onTap: () {
            Navigator.of(context).pop();
            _loadChapter(i);
          },
        ),
      );
    }
    return ListView.builder(
      itemCount: _toc.length,
      itemBuilder: (context, i) {
        final entry = _toc[i];
        return ListTile(
          contentPadding: EdgeInsets.only(left: 16.0 + entry.depth * 16),
          title: Text(entry.title, maxLines: 2, overflow: TextOverflow.ellipsis),
          selected: entry.spineIndex == _chapter,
          onTap: () {
            Navigator.of(context).pop();
            _loadChapter(entry.spineIndex);
          },
        );
      },
    );
  }
}
