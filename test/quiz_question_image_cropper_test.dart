import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';
import 'package:box/features/quiz_plugin/presentation/quiz_question_image_cropper.dart';

/// ⚠️ 2026-12-03：AI 读屏补图的**自动裁剪**能力。
///
/// ## 背景
///
/// 题库 3461 条 published 里 **946 条看图题没有图**（「这个标志是何含义？」
/// 「图中指示灯亮起表示」这类）。没图 ⇒ 引擎只能拒绝作答 ⇒ 全部走 AI 读屏
/// （单次约 7 秒），命中率上限被卡死。
///
/// 根因不是"没人补图"，而是**补图入口依赖手动框选的题图区域**：
/// `captureImageRegionScreenshot` 在没框选时直接返回 null，补图静默失败。
/// 绝大多数用户不会去设「题图区域」，所以 946 条长期上不去。
///
/// 用户方案（2026-12-03 确认）：
///   · 时机 = **只在「确认上传」时带上题图**（不静默写库，图必须被人看过）；
///   · 来源 = **在识别区域内智能裁剪自动找图片块**（不要求先框选题图区域）。
///
/// ## 本文件测什么
///
/// 裁剪算法的**离线可测部分**：给定一张构造好的「模拟卷面」PNG，
/// 能不能把其中那块图（而不是文字行）切出来。
void main() {
  /// 造一张模拟卷面：白底 + 若干文字行（细横条）+ 一块彩色图形。
  ///
  /// [blockTop]/[blockHeight] 用**比例**给定，便于断言切出来的位置。
  Future<Uint8List> buildMockPage({
    required double blockTop,
    required double blockHeight,
    int width = 540,
    int height = 960,
  }) async {
    final recorder = ui.PictureRecorder();
    final canvas = ui.Canvas(recorder);
    final w = width.toDouble(), h = height.toDouble();

    // 白底
    canvas.drawRect(
      ui.Rect.fromLTWH(0, 0, w, h),
      ui.Paint()..color = const ui.Color(0xFFFFFFFF),
    );

    // 文字行：每行 8px 高、间隔 22px，宽度只占 70%（模拟断续文字）
    final textPaint = ui.Paint()..color = const ui.Color(0xFF222222);
    var y = 40.0;
    while (y < h * blockTop - 20) {
      canvas.drawRect(
        ui.Rect.fromLTWH(30, y, w * 0.70, 8),
        textPaint,
      );
      y += 22;
    }
    // 图块下面的文字
    y = h * (blockTop + blockHeight) + 20;
    while (y < h - 20) {
      canvas.drawRect(
        ui.Rect.fromLTWH(30, y, w * 0.70, 8),
        textPaint,
      );
      y += 22;
    }

    // 图形块：中间一块实心彩色矩形（模拟交通标志）
    final blockRect = ui.Rect.fromLTWH(
      w * 0.25,
      h * blockTop,
      w * 0.50,
      h * blockHeight,
    );
    canvas.drawRect(
      blockRect,
      ui.Paint()..color = const ui.Color(0xFFDD3322),
    );
    // 里面再画个十字，让它不是纯色（更像标志）
    canvas.drawRect(
      ui.Rect.fromLTWH(
        blockRect.left + blockRect.width * 0.42,
        blockRect.top + blockRect.height * 0.15,
        blockRect.width * 0.16,
        blockRect.height * 0.70,
      ),
      ui.Paint()..color = const ui.Color(0xFFFFFFFF),
    );

    final pic = recorder.endRecording();
    final img = await pic.toImage(width, height);
    final png = await img.toByteData(format: ui.ImageByteFormat.png);
    img.dispose();
    pic.dispose();
    return png!.buffer.asUint8List();
  }

  group('★ 能切出图块（卷面中间有图）', () {
    test('图块在中间：裁出来的图高度接近图块，且不含上下文字行', () async {
      final png = await buildMockPage(blockTop: 0.35, blockHeight: 0.22);
      final cropped = await QuizQuestionImageCropper.cropLargestBlock(png);
      expect(cropped, isNotNull, reason: '有明显图块时必须能裁出来');
      expect(cropped!.length, greaterThan(0));

      // 解码裁出来的图，检查尺寸
      final codec = await ui.instantiateImageCodec(cropped);
      final frame = await codec.getNextFrame();
      final cw = frame.image.width, ch = frame.image.height;
      frame.image.dispose();
      codec.dispose();

      // 原图 540x960，图块高 0.22*960≈211。裁出来应在这个量级（允许留边）
      expect(ch, greaterThan(120), reason: '不能只剩一条文字行的高度');
      expect(ch, lessThan(400), reason: '不能把整屏都裁进去');
      expect(cw, greaterThan(150), reason: '宽度应接近图块宽（0.5*540=270）');
    });

    test('图块偏上/偏下都能切出来', () async {
      for (final top in [0.15, 0.30, 0.55]) {
        final png = await buildMockPage(blockTop: top, blockHeight: 0.18);
        final cropped = await QuizQuestionImageCropper.cropLargestBlock(png);
        expect(cropped, isNotNull, reason: '图块在 $top 位置时应能裁出');
      }
    });
  });

  group('★ 没图时不瞎切（宁可返回 null 也不能存错图）', () {
    test('整页只有文字行（模拟纯文字题）→ 返回 null', () async {
      final png = await buildMockPage(blockTop: 0.999, blockHeight: 0.0001);
      final cropped = await QuizQuestionImageCropper.cropLargestBlock(png);
      expect(
        cropped,
        isNull,
        reason: '纯文字题没有图块。若这里切出一块文字当"题图"存库，'
            '日后 dHash 会把它当区分依据，比没图更糟',
      );
    });

    test('空白图 → 返回 null', () async {
      final recorder = ui.PictureRecorder();
      final canvas = ui.Canvas(recorder);
      canvas.drawRect(
        ui.Rect.fromLTWH(0, 0, 300, 400),
        ui.Paint()..color = const ui.Color(0xFFFFFFFF),
      );
      final pic = recorder.endRecording();
      final img = await pic.toImage(300, 400);
      final png = await img.toByteData(format: ui.ImageByteFormat.png);
      img.dispose();
      pic.dispose();

      final cropped = await QuizQuestionImageCropper.cropLargestBlock(
        png!.buffer.asUint8List(),
      );
      expect(cropped, isNull);
    });

    test('坏数据不崩（返回 null 而不是抛异常）', () async {
      final junk = Uint8List.fromList(List.generate(64, (i) => i));
      final cropped = await QuizQuestionImageCropper.cropLargestBlock(junk);
      expect(cropped, isNull);
    });

    test('超小图不崩', () async {
      final recorder = ui.PictureRecorder();
      final canvas = ui.Canvas(recorder);
      canvas.drawRect(
        ui.Rect.fromLTWH(0, 0, 16, 16),
        ui.Paint()..color = const ui.Color(0xFF000000),
      );
      final pic = recorder.endRecording();
      final img = await pic.toImage(16, 16);
      final png = await img.toByteData(format: ui.ImageByteFormat.png);
      img.dispose();
      pic.dispose();
      final cropped = await QuizQuestionImageCropper.cropLargestBlock(
        png!.buffer.asUint8List(),
      );
      // 16x16 < 32 → 直接 null
      expect(cropped, isNull);
    });
  });

  group('★ 裁出来的图必须是合法 PNG（否则 persistBytes 会炸）', () {
    test('能再次解码', () async {
      final png = await buildMockPage(blockTop: 0.35, blockHeight: 0.20);
      final cropped = await QuizQuestionImageCropper.cropLargestBlock(png);
      expect(cropped, isNotNull);
      final codec = await ui.instantiateImageCodec(cropped!);
      final frame = await codec.getNextFrame();
      expect(frame.image.width, greaterThan(0));
      expect(frame.image.height, greaterThan(0));
      frame.image.dispose();
      codec.dispose();
    });
  });
}
