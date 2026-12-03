import 'dart:typed_data';
import 'dart:ui' as ui;

/// 从整屏截图里**自动找出题图区域**并裁出来。
///
/// ## 为什么需要它（2026-12-03）
///
/// 题库 3461 条 published 里 **946 条看图题没有图**（「这个标志是何含义？」
/// 「图中指示灯亮起表示」这类）。这些题没有图，引擎只能拒绝作答、全部走 AI
/// 读屏 —— 单次 7 秒，命中率上限被卡死。
///
/// 用户方案：**AI 读屏时顺手把卷面上的题图裁下来，随「确认上传」一起写库**。
/// 但让用户每次手动框选「题图区域」太麻烦（且框选后忘了还会串题），
/// 所以这里做**自动裁剪**：给一张整屏截图，自己找出那块图形。
///
/// ## 算法（不依赖 ml，纯像素统计）
///
/// 卷面结构：文字行是「细碎、水平方向断续、行高小」的黑块；
/// 题图是「成片、连续、明显比行高大」的色块。所以：
///
///  1. 缩小到宽 ~360 灰度图（快，且行高判断用相对比例不受分辨率影响）；
///  2. 逐行统计「非背景像素占比」→ 得到行剖面；
///  3. 找**连续的高占比行段**（行高 ≥ 阈值）→ 候选图块；
///  4. 在该行段内再逐列统计，切掉左右空白 → 得到列范围；
///  5. 按比例映射回原图坐标，用 `dart:ui` 裁切并重新编码 PNG。
///
/// ## 局限（必须承认）
///
/// - 题干本身若有**大片底色**（圆角卡片、斑马纹），会被误当图块；
/// - 纯白背景的标志图（白底黑线）与文字对比度接近，可能切得过窄；
/// - 一张卷面有多个图块时只取**面积最大的一个**（绝大多数题只有一个图）。
///
/// 因此调用方必须把它当作**候选**：只有在用户点「确认上传」时才写入题库，
/// 图必须被人看过。绝不静默入库。
class QuizQuestionImageCropper {
  QuizQuestionImageCropper._();

  /// 缩略图目标宽度（行高/行距的相对判断都在这个尺度上做）。
  static const int _targetWidth = 360;

  /// 「非背景」判据：与背景色的亮度差超过这个值。
  static const int _fgDelta = 42;

  /// 一行里非背景像素占比超过它，才算「有内容」。
  static const double _rowContentRatio = 0.10;

  /// 图块最小高度（占缩略图高度的比例）。文字行高约 1.5%~2.5%，
  /// 取 6% 可把单行文字排除，又不至于把小的标志图漏掉。
  static const double _minBlockHeight = 0.06;

  /// 图块最大高度（超过这个比例基本是整屏卡片/背景，不是题图）。
  static const double _maxBlockHeight = 0.62;

  /// 裁剪失败（找不到像图块的东西）返回 null，调用方静默跳过。
  static Future<Uint8List?> cropLargestBlock(Uint8List screenshotPng) async {
    final decoded = await _decode(screenshotPng);
    if (decoded == null) return null;
    final ui.Image full = decoded.$1;
    try {
      final w = full.width, h = full.height;
      if (w < 32 || h < 32) return null;

      // ── 1) 缩到 _targetWidth 宽的灰度图 ──
      final sw = w > _targetWidth ? _targetWidth : w;
      final sh = (h * sw / w).round().clamp(1, 4096);
      final thumb = await _render(full, sw, sh);
      if (thumb == null) return null;
      final gray = thumb.$1, tw = thumb.$2, th = thumb.$3;

      // ── 2) 估背景色（取四边像素的中位亮度：卷面边缘通常是背景） ──
      final bg = _estimateBackground(gray, tw, th);

      // ── 3) 行剖面 → 连续高占比行段 ──
      final rows = Int32List(th);
      for (var y = 0; y < th; y++) {
        var cnt = 0;
        for (var x = 0; x < tw; x++) {
          if ((gray[y * tw + x] - bg).abs() > _fgDelta) cnt++;
        }
        rows[y] = cnt;
      }
      final block = _findBestBlock(rows, tw, th);
      if (block == null) return null;
      final (y0, y1) = block;

      // ── 4) 在行段内找左右边界 ──
      var x0 = tw, x1 = -1;
      for (var x = 0; x < tw; x++) {
        var cnt = 0;
        for (var y = y0; y <= y1; y++) {
          if ((gray[y * tw + x] - bg).abs() > _fgDelta) cnt++;
        }
        final span = y1 - y0 + 1;
        if (span > 0 && cnt / span > _rowContentRatio) {
          if (x < x0) x0 = x;
          if (x > x1) x1 = x;
        }
      }
      if (x1 - x0 < tw * 0.08) return null; // 太窄，不是图

      // 留 2% 边距，避免切掉图形描边
      final padX = (tw * 0.02).round();
      final padY = (th * 0.01).round();
      x0 = (x0 - padX).clamp(0, tw - 1);
      x1 = (x1 + padX).clamp(0, tw - 1);
      final sy0 = (y0 - padY).clamp(0, th - 1);
      final sy1 = (y1 + padY).clamp(0, th - 1);

      // ── 5) 映射回原图坐标并裁切 ──
      final left = (x0 * w / tw).floor().clamp(0, w - 1);
      final top = (sy0 * h / th).floor().clamp(0, h - 1);
      final right = (x1 * w / tw).ceil().clamp(left + 1, w);
      final bottom = (sy1 * h / th).ceil().clamp(top + 1, h);

      final cropped = await _cropAndEncode(full, left, top, right, bottom);
      return cropped;
    } catch (_) {
      return null;
    } finally {
      full.dispose();
    }
  }

  /// 取四边像素的中位亮度作为背景基准。
  static int _estimateBackground(Uint8List gray, int w, int h) {
    final samples = <int>[];
    for (var x = 0; x < w; x += 4) {
      samples.add(gray[x]);
      samples.add(gray[(h - 1) * w + x]);
    }
    for (var y = 0; y < h; y += 4) {
      samples.add(gray[y * w]);
      samples.add(gray[y * w + w - 1]);
    }
    samples.sort();
    return samples.isEmpty ? 255 : samples[samples.length ~/ 2];
  }

  /// 在行剖面里找**最高的连续有内容行段**，返回 (y0, y1) 闭区间。
  static (int, int)? _findBestBlock(Int32List rows, int tw, int th) {
    final minRows = (th * _minBlockHeight).round().clamp(2, th);
    final maxRows = (th * _maxBlockHeight).round().clamp(minRows, th);
    final threshold = tw * _rowContentRatio;

    var bestSpan = 0;
    var bestStart = -1;
    var start = -1;

    for (var y = 0; y <= th; y++) {
      final hasContent = y < th && rows[y] >= threshold;
      if (hasContent) {
        if (start < 0) start = y;
      } else if (start >= 0) {
        final span = y - start;
        // 只收「高度在合理区间」的块；太高的是整屏卡片，太矮的是文字行
        if (span >= minRows && span <= maxRows && span > bestSpan) {
          bestSpan = span;
          bestStart = start;
        }
        start = -1;
      }
    }
    if (bestStart < 0 || bestSpan <= 0) return null;
    return (bestStart, bestStart + bestSpan - 1);
  }

  static Future<(ui.Image, int, int)?> _decode(Uint8List bytes) async {
    try {
      final codec = await ui.instantiateImageCodec(bytes);
      final frame = await codec.getNextFrame();
      codec.dispose();
      return (frame.image, frame.image.width, frame.image.height);
    } catch (_) {
      return null;
    }
  }

  /// 渲染成指定尺寸的灰度图（返回 灰度字节 + 宽 + 高）。
  static Future<(Uint8List, int, int)?> _render(
    ui.Image src,
    int w,
    int h,
  ) async {
    final recorder = ui.PictureRecorder();
    final canvas = ui.Canvas(recorder);
    final paint = ui.Paint()..filterQuality = ui.FilterQuality.medium;
    canvas.drawImageRect(
      src,
      ui.Rect.fromLTWH(0, 0, src.width.toDouble(), src.height.toDouble()),
      ui.Rect.fromLTWH(0, 0, w.toDouble(), h.toDouble()),
      paint,
    );
    final pic = recorder.endRecording();
    ui.Image? small;
    try {
      small = await pic.toImage(w, h);
      final data = await small.toByteData(format: ui.ImageByteFormat.rawRgba);
      if (data == null) return null;
      final rgba = data.buffer.asUint8List();
      final gray = Uint8List(w * h);
      for (var i = 0; i < w * h; i++) {
        final o = i * 4;
        gray[i] = (rgba[o] * 299 + rgba[o + 1] * 587 + rgba[o + 2] * 114) ~/
            1000;
      }
      return (gray, w, h);
    } finally {
      small?.dispose();
      pic.dispose();
    }
  }

  /// 按矩形裁切并编码为 PNG。
  static Future<Uint8List?> _cropAndEncode(
    ui.Image src,
    int left,
    int top,
    int right,
    int bottom,
  ) async {
    final cw = right - left, ch = bottom - top;
    if (cw <= 0 || ch <= 0) return null;
    final recorder = ui.PictureRecorder();
    final canvas = ui.Canvas(recorder);
    canvas.drawImageRect(
      src,
      ui.Rect.fromLTWH(
        left.toDouble(),
        top.toDouble(),
        cw.toDouble(),
        ch.toDouble(),
      ),
      ui.Rect.fromLTWH(0, 0, cw.toDouble(), ch.toDouble()),
      ui.Paint()..filterQuality = ui.FilterQuality.high,
    );
    final pic = recorder.endRecording();
    ui.Image? out;
    try {
      out = await pic.toImage(cw, ch);
      final png = await out.toByteData(format: ui.ImageByteFormat.png);
      return png?.buffer.asUint8List();
    } finally {
      out?.dispose();
      pic.dispose();
    }
  }
}
