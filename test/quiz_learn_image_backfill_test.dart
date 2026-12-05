// 补图功能接入测试（2026-12-01 用户：「顺便看一下有图的题如何帮我自动存取补图」）
//
// 关键调研结论（锁进测试防回归）：
//   原生 `MainActivity.kt:381` 一直是
//     result.success(mapOf("bytes" to bytes, "dHash" to dHash))
//   但 Dart 侧 `captureImageRegionHash()` 只取了 `dHash`，**把 bytes 丢了**。
//   所以补图不需要改原生，只要把 bytes 取回来落盘即可。
//
// 而且**不该新建图片存储类**：`presentation/quiz_question_image_store.dart`
// 已有 `QuizQuestionImageStore.persistBytes`（sha256 + dHash + 内容寻址），
// 且与「手动上传题图」共用同一套指纹口径 —— 两条来源因此能互相消歧。
// 我第一版误建了同名类，已删除。
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

const _entry = 'lib/features/quiz_plugin/presentation/quiz_plugin_entry.dart';
const _recorder = 'lib/features/quiz_plugin/domain/quiz_learn_recorder.dart';
const _imageStore =
    'lib/features/quiz_plugin/presentation/quiz_question_image_store.dart';

String _read(String p) => File(p).readAsStringSync();

void main() {
  group('① 原生 bytes 必须被取回（调研结论固化）', () {
    test('原生同时返回 bytes 和 dHash', () {
      final kt =
          File('android/app/src/main/kotlin/top/hpa888/box/MainActivity.kt')
              .readAsStringSync();
      final idx = kt.indexOf('"captureImageRegionScreenshot"');
      expect(idx, greaterThan(0));
      final block = kt.substring(idx, (idx + 700).clamp(0, kt.length));
      expect(block.contains('"bytes" to bytes'), isTrue,
          reason: '原生一直在返回像素，别再以为要改原生');
      expect(block.contains('"dHash" to dHash'), isTrue);
    });

    test('Dart 侧抽出了能同时拿 bytes 的入口', () {
      final src = _read(_entry);
      expect(src.contains('({String? dHash, List<int>? bytes})'), isTrue,
          reason: '必须两个都给，否则补图要重截一次');
    });

    test('旧的 captureImageRegionHash 仍是薄包装（行为不变）', () {
      final src = _read(_entry);
      final idx = src.indexOf('static Future<String?> captureImageRegionHash()');
      expect(idx, greaterThan(0));
      final block = src.substring(idx, (idx + 300).clamp(0, src.length));
      expect(block.contains('shot?.dHash'), isTrue);
    });
  });

  group('② 复用既有图片存储，不另造一套', () {
    test('用的是 QuizQuestionImageStore.persistBytes', () {
      final src = _read(_entry);
      expect(src.contains('QuizQuestionImageStore.persistBytes'), isTrue,
          reason: '与手动上传题图共用 sha256+dHash 口径，两条来源才能互相消歧');
    });

    test('没有另建 domain 层的重复 store', () {
      expect(
        File('lib/features/quiz_plugin/domain/quiz_question_image_store.dart')
            .existsSync(),
        isFalse,
        reason: '同名类会造成两套指纹口径，第一版误建的就是这个',
      );
    });

    test('既有 store 确实提供 persistBytes 与 computeDHash', () {
      final src = _read(_imageStore);
      expect(src.contains('static Future<QuizQuestionImage> persistBytes'),
          isTrue);
      expect(src.contains('static Future<String> computeDHash'), isTrue);
      expect(src.contains('sha256.convert(bytes)'), isTrue);
    });
  });

  group('③ 补图接入学习链路', () {
    test('学习入口会截图并落盘', () {
      final src = _read(_entry);
      // ⚠️ 2026-12-04（459）：**不要用"函数起点 + 固定窗口"定位**。
      // 函数体随每次修复变长（457/458/459 各加了大段注释），
      // 实测偏移已到 6269 字符，6000 窗口截不到 ⇒ 误报失败。
      //
      // 按 skill 的规矩：锚点用"要断言的那条语句"本身，向后取小窗口。
      final callIdx = src.indexOf('captureQuestionImageForLearning()');
      expect(callIdx, greaterThan(0),
          reason: '★ 这才是当前真实的补图入口；'
              'captureImageRegionScreenshot 依赖手动框选，早就不用了');
      // 确认它确实在学习链路里（而不是别处调用）
      final fnIdx = src.indexOf('static Future<void> _maybeLearnFromCapture');
      expect(fnIdx, greaterThan(0));
      expect(callIdx, greaterThan(fnIdx),
          reason: '补图调用必须位于学习链路内');

      // 落盘：同样锚定语句本身，但**必须从 callIdx 之后开始找** ——
      // 文件里 `QuizQuestionImageStore.persistBytes` 有不止一处
      // （手动上传题图那条路径也有），裸 indexOf 会命中更早的那处。
      final persistIdx = src.indexOf(
        'QuizQuestionImageStore.persistBytes',
        callIdx,
      );
      expect(persistIdx, greaterThan(callIdx),
          reason: '先截图再落盘（从截图处往后找，别命中别处的同名调用）');
    });

    test('截图前先做轻量判断，不给每道题都截', () {
      final src = _read(_entry);
      expect(src.contains('worthCapturingImage'), isTrue,
          reason: '每道题都截图会让捕获明显变慢；'
              '只在"有答案+有选项"（即可能入库）时才截');
    });

    test('补图失败不影响文字入库（try/catch 包住）', () {
      final src = _read(_entry);
      // ⚠️ 找**真实调用**，不是注释里提到的：注释里也会出现
      // `QuizQuestionImageStore.persistBytes` 字样，indexOf 会先命中注释。
      final callIdx = src.indexOf('savedImage = await QuizQuestionImageStore');
      expect(callIdx, greaterThan(0), reason: '找不到真实落盘调用');
      final blockStart = src.indexOf('if (worthCapturingImage)');
      expect(blockStart, greaterThan(0));
      expect(blockStart, lessThan(callIdx));
      final block = src.substring(blockStart, callIdx);
      expect(block.contains('try'), isTrue,
          reason: '补图失败（截图超时/无权限）不能让整条学习链路崩掉');
      // catch 在调用点之后
      final after = src.substring(callIdx, (callIdx + 400).clamp(0, src.length));
      expect(after.contains('catch'), isTrue);
    });

    test('图片三个字段一路传到记录器', () {
      final src = _read(_entry);
      final idx = src.indexOf('QuizLearnRecorder.record(');
      final block = src.substring(idx, (idx + 1000).clamp(0, src.length));
      for (final f in [
        'imagePath',
        'imageSha256',
        'imagePerceptualHash',
      ]) {
        expect(block.contains(f), isTrue, reason: '$f 没传下去等于白截');
      }
    });
  });

  group('④ 改答案时顺手补图，但不覆盖已有图', () {
    test('原记录没图才补（源码契约）', () {
      final src = _read(_recorder);
      final idx = src.indexOf('final hasImage =');
      expect(idx, greaterThan(0));
      final block = src.substring(idx, (idx + 800).clamp(0, src.length));
      expect(block.contains('hasImage ? null : imagePath'), isTrue,
          reason: '题库「带题图 42」说明绝大多数没图，改答案时顺手补上；'
              '但已有图不能被覆盖');
    });

    test('新题时直接带图', () {
      final src = _read(_recorder);
      final idx = src.indexOf('// ---------- 新题');
      expect(idx, greaterThan(0));
      final block = src.substring(idx, (idx + 900).clamp(0, src.length));
      expect(block.contains('imageUrl: imagePath'), isTrue);
      expect(block.contains('imageSha256: imageSha256'), isTrue);
    });
  });

  group('⑤ 指纹口径必须一致（否则两条来源无法互相消歧）', () {
    test('截图路径与手动上传都用同一个 computeDHash', () {
      final src = _read(_imageStore);
      // persistBytes 内部就调 computeDHash
      final idx = src.indexOf('static Future<QuizQuestionImage> persistBytes');
      final block = src.substring(idx, (idx + 700).clamp(0, src.length));
      expect(block.contains('computeDHash(bytes)'), isTrue,
          reason: '两条来源若用不同算法，dHash 就没法比对');
    });

    test('dHash 是 16 位小写 hex（与原生约定一致）', () {
      final src = _read(_imageStore);
      expect(src.contains('16 lowercase hex'), isTrue);
      expect(src.contains('targetWidth: 9'), isTrue);
      expect(src.contains('targetHeight: 8'), isTrue);
    });
  });
}
