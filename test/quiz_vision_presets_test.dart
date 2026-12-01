// 2026-12-01 用户要求：
//   「我想填入自定义模型，这里功能和页面进行优化，里面列几个比较常用的
//     api 接口，比如 deepseek，我只需要填入密匙，然后增加一个获取模型名称，
//     我选择就能直接使用，进行优化先不构建」
//
// 改造前：三个空输入框（API 地址 / Key / 模型名），用户必须自己知道：
//   ① 各家的 OpenAI 兼容地址（deepseek 是 api.deepseek.com，
//      智谱是 open.bigmodel.cn/api/paas/v4 —— 长得完全不同）；
//   ② 模型 id 怎么拼（qwen2.5-vl-72b-instruct / Qwen/Qwen2.5-VL-72B-Instruct）；
//   ③ 哪个模型**能看图**（答题助手要发截图）。
//
// 改造后：选服务商 → 只填 Key → 点「获取模型」→ 下拉选。
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:box/features/quiz_plugin/domain/quiz_vision_presets.dart';
import 'package:box/features/quiz_plugin/data/quiz_model_list_client.dart';

/// 可编排响应的假 http client。
class _FakeHttp extends http.BaseClient {
  _FakeHttp(this.status, this.body, {this.throwTimeout = false});

  final int status;
  final String body;
  final bool throwTimeout;
  final List<String> requestedUrls = [];
  final List<Map<String, String>> sentHeaders = [];

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    requestedUrls.add(request.url.toString());
    sentHeaders.add(Map<String, String>.from(request.headers));
    if (throwTimeout) throw TimeoutException('simulated');
    final bytes = utf8.encode(body);
    return http.StreamedResponse(
      Stream.value(bytes),
      status,
      headers: {'content-type': 'application/json'},
    );
  }
}

void main() {
  group('① 预置服务商表', () {
    test('至少 5 家常用服务商，且第一家是平台通道（免 Key）', () {
      // ignore: avoid_print
      print('[预设] ${quizVisionPresets.map((p) => p.label).join(' / ')}');
      expect(quizVisionPresets.length, greaterThanOrEqualTo(5));
      expect(quizVisionPresets.first.id, 'platform');
      expect(quizVisionPresets.first.baseUrl, isEmpty,
          reason: '平台通道不填地址，留空即走服务端密钥');
    });

    test('每家非自定义的都有 OpenAI 兼容地址且形如 http(s)://host', () {
      for (final p in quizVisionPresets) {
        if (p.id == 'platform' || p.id == 'custom') continue;
        expect(p.baseUrl, isNotEmpty, reason: '${p.label} 缺 baseUrl');
        final uri = Uri.parse(p.baseUrl);
        expect(uri.isScheme('http') || uri.isScheme('https'), isTrue,
            reason: '${p.label} 地址协议不对：${p.baseUrl}');
        expect(uri.host, isNotEmpty, reason: '${p.label} 地址缺 host');
        expect(p.baseUrl.endsWith('/chat/completions'), isFalse,
            reason: '${p.label} 的 baseUrl 不应含 /chat/completions（引擎自己拼）');
      }
    });

    test('id 唯一（持久化用，不能撞）', () {
      final ids = quizVisionPresets.map((p) => p.id).toList();
      expect(ids.toSet().length, ids.length, reason: '预设 id 有重复');
    });

    test('deepseek 必须如实标注不支持识图', () {
      final ds = quizVisionPresetById('deepseek');
      expect(ds.hint.contains('识图') || ds.hint.contains('不支持'), isTrue,
          reason: '答题助手要发截图，DeepSeek 官方接口是纯文本 —— '
              '不能假装能用，否则用户配好了一发图就失败');
      // 它的兜底模型里不该有任何一个被标成 supportsImage
      expect(ds.knownModels.any((m) => m.supportsImage), isFalse,
          reason: 'deepseek-chat / deepseek-reasoner 都是纯文本');
    });

    test('识图服务商必须至少有一个 knownModels 标了 supportsImage', () {
      for (final id in ['zhipu', 'dashscope', 'moonshot', 'siliconflow']) {
        final p = quizVisionPresetById(id);
        expect(p.knownModels.any((m) => m.supportsImage), isTrue,
            reason: '${p.label} 需要至少一个可用的识图模型做兜底，'
                '否则 /models 拉不到时用户没得选');
      }
    });
  });

  group('② 按地址反查服务商', () {
    test('完全匹配（含尾部斜杠差异）', () {
      expect(quizVisionPresetByBaseUrl('https://api.deepseek.com/v1')?.id,
          'deepseek');
      expect(quizVisionPresetByBaseUrl('https://api.deepseek.com/v1/')?.id,
          'deepseek');
      expect(quizVisionPresetByBaseUrl('  https://API.DEEPSEEK.COM/v1  ')?.id,
          'deepseek');
    });

    test('空地址 → 平台通道', () {
      expect(quizVisionPresetByBaseUrl('')?.id, 'platform');
      expect(quizVisionPresetByBaseUrl('   ')?.id, 'platform');
    });

    test('认不出的地址 → null（调用方落「自定义」）', () {
      expect(quizVisionPresetByBaseUrl('https://my-proxy.example.com/v1'),
          isNull);
    });

    test('按 id 取，未知 id 落最后一个（自定义）', () {
      expect(quizVisionPresetById('zhipu').id, 'zhipu');
      expect(quizVisionPresetById('nope').id, 'custom');
    });
  });

  group('③ 识图能力启发式判定', () {
    test('已知视觉模型被认出', () {
      for (final m in [
        'qwen-vl-max',
        'Qwen/Qwen2.5-VL-72B-Instruct',
        'glm-4v-flash',
        'glm-4.5v',
        'moonshot-v1-8k-vision-preview',
        'gpt-4o',
        'claude-3-5-sonnet',
        'gemini-2.0-flash',
      ]) {
        expect(looksLikeVisionModel(m), isTrue, reason: '$m 应被认作视觉模型');
      }
    });

    test('已知纯文本模型被标出', () {
      for (final m in ['deepseek-chat', 'deepseek-reasoner', 'deepseek-coder']) {
        expect(looksLikeTextOnlyModel(m), isTrue, reason: '$m 是纯文本');
        expect(looksLikeVisionModel(m), isFalse);
      }
    });

    test('猜不出来时两个都 false —— 不能乱禁用用户能用的模型', () {
      // 名字里没有 VL/vision 但可能支持图，或确实不支持 —— 无法判断。
      for (final m in ['qodercn/qfmodel', 'some-random-model']) {
        expect(looksLikeVisionModel(m), isFalse);
        expect(looksLikeTextOnlyModel(m), isFalse,
            reason: '这是"未知"，不是"纯文本"；据 false 禁用会误伤');
      }
    });
  });

  group('④ 获取模型：/models 三种响应形态都要兼容', () {
    test('OpenAI 标准 {"data":[{"id":...}]}', () async {
      final fake = _FakeHttp(
        200,
        '{"object":"list","data":[{"id":"glm-4v-flash"},{"id":"glm-4v-plus"}]}',
      );
      final r = await QuizModelListClient(httpClient: fake).fetch(
        baseUrl: 'https://open.bigmodel.cn/api/paas/v4',
        apiKey: 'k',
      );
      // ignore: avoid_print
      print('[获取模型] ${r.models}');
      expect(r.isSuccess, isTrue);
      expect(r.models, ['glm-4v-flash', 'glm-4v-plus']);
      expect(fake.requestedUrls.single,
          'https://open.bigmodel.cn/api/paas/v4/models');
    });

    test('裸字符串数组 ["model-a"]', () async {
      final fake = _FakeHttp(200, '["model-a","model-b"]');
      final r = await QuizModelListClient(httpClient: fake)
          .fetch(baseUrl: 'https://x.example.com/v1', apiKey: 'k');
      expect(r.models, ['model-a', 'model-b']);
    });

    test('Ollama 风格 {"models":[{"name":...}]}', () async {
      final fake = _FakeHttp(200, '{"models":[{"name":"llava:13b"}]}');
      final r = await QuizModelListClient(httpClient: fake)
          .fetch(baseUrl: 'https://x.example.com/v1', apiKey: '');
      expect(r.models, ['llava:13b']);
    });

    test('结果去重并排序（下拉稳定，便于查找）', () async {
      final fake = _FakeHttp(
        200,
        '{"data":[{"id":"b"},{"id":"a"},{"id":"b"}]}',
      );
      final r = await QuizModelListClient(httpClient: fake)
          .fetch(baseUrl: 'https://x.example.com/v1', apiKey: '');
      expect(r.models, ['a', 'b']);
    });

    test('trailing slash 不会拼出 //models', () async {
      final fake = _FakeHttp(200, '{"data":[{"id":"m"}]}');
      await QuizModelListClient(httpClient: fake)
          .fetch(baseUrl: 'https://x.example.com/v1///', apiKey: 'k');
      expect(fake.requestedUrls.single.endsWith('//models'), isFalse);
      expect(fake.requestedUrls.single, 'https://x.example.com/v1/models');
    });
  });

  group('⑤ 获取模型：错误必须可读、Key 不能泄漏', () {
    test('401 且没填 Key → 提示先填 Key', () async {
      final fake = _FakeHttp(401, '{"error":"no key"}');
      final r = await QuizModelListClient(httpClient: fake)
          .fetch(baseUrl: 'https://api.deepseek.com/v1', apiKey: '');
      // ignore: avoid_print
      print('[401 无 Key] ${r.error}');
      expect(r.isSuccess, isFalse);
      expect(r.error, contains('API Key'));
      expect(r.error, contains('先填'));
    });

    test('401 且填了 Key → 提示 Key 被拒，且**不回显 Key**', () async {
      const secret = 'sk-abcdefghijklmnopqrstuvwxyz0123456789';
      final fake = _FakeHttp(401, '{"error":"bad key"}');
      final r = await QuizModelListClient(httpClient: fake)
          .fetch(baseUrl: 'https://api.deepseek.com/v1', apiKey: secret);
      // ignore: avoid_print
      print('[401 有 Key] ${r.error}');
      expect(r.error, contains('被拒绝'));
      expect(r.error.contains(secret), isFalse, reason: '错误文案绝不能回显密钥');
    });

    test('404 → 指出没有 /models，并给出路（手动填）', () async {
      final fake = _FakeHttp(404, 'Not Found');
      final r = await QuizModelListClient(httpClient: fake)
          .fetch(baseUrl: 'https://x.example.com/v1', apiKey: 'k');
      expect(r.error, contains('404'));
      expect(r.error, contains('手动填写'));
    });

    test('空地址 → 提示先填地址或选平台通道', () async {
      final r = await QuizModelListClient()
          .fetch(baseUrl: '', apiKey: 'k');
      expect(r.isSuccess, isFalse);
      expect(r.error, contains('地址'));
    });

    test('非 http(s) 地址 → 拦下', () async {
      final r = await QuizModelListClient()
          .fetch(baseUrl: 'ftp://x.com/v1', apiKey: 'k');
      expect(r.isSuccess, isFalse);
      expect(r.error, contains('http'));
    });

    test('超时 → 中文可读原因，不是英文异常', () async {
      final fake = _FakeHttp(200, '', throwTimeout: true);
      final r = await QuizModelListClient(httpClient: fake)
          .fetch(baseUrl: 'https://x.example.com/v1', apiKey: 'k');
      expect(r.isSuccess, isFalse);
      expect(r.error, contains('超时'));
    });

    test('返回了内容但解析不出模型 → 给出路而不是抛异常', () async {
      final fake = _FakeHttp(200, '{"unexpected":true}');
      final r = await QuizModelListClient(httpClient: fake)
          .fetch(baseUrl: 'https://x.example.com/v1', apiKey: 'k');
      expect(r.isSuccess, isFalse);
      expect(r.error, contains('手动填写'));
    });

    test('Authorization 头只在填了 Key 时才带', () async {
      final withKey = _FakeHttp(200, '{"data":[{"id":"m"}]}');
      await QuizModelListClient(httpClient: withKey)
          .fetch(baseUrl: 'https://x.example.com/v1', apiKey: 'sk-1');
      expect(withKey.sentHeaders.single['Authorization'], 'Bearer sk-1');

      final noKey = _FakeHttp(200, '{"data":[{"id":"m"}]}');
      await QuizModelListClient(httpClient: noKey)
          .fetch(baseUrl: 'https://x.example.com/v1', apiKey: '');
      expect(noKey.sentHeaders.single.containsKey('Authorization'), isFalse,
          reason: '空 Key 不该发出 "Bearer " 这种空鉴权头');
    });
  });

  group('⑥ 设置页源码契约', () {
    test('页面存在服务商选择 / 获取模型按钮 / 模型下拉', () {
      final src = File(
        'lib/features/quiz_plugin/presentation/quiz_plugin_config_widgets.part.dart',
      ).readAsStringSync();
      expect(src.contains('quizVisionPresets'), isTrue,
          reason: '必须把预置服务商渲染成可选项');
      expect(src.contains('ChoiceChip'), isTrue);
      expect(src.contains('_fetchModels'), isTrue, reason: '缺「获取模型」');
      expect(src.contains('DropdownButtonFormField'), isTrue,
          reason: '拉到的模型必须能"选择就能直接使用"');
      // 手填兜底必须保留（不是所有服务都给 /models）
      expect(src.contains('或手动填写模型名'), isTrue);
    });

    test('选择平台通道时不渲染 Key 输入框（避免用户以为需要填）', () {
      final src = File(
        'lib/features/quiz_plugin/presentation/quiz_plugin_config_widgets.part.dart',
      ).readAsStringSync();
      expect(
        RegExp(r"if \(_presetId != 'platform'\)\s*Text\(").hasMatch(src) ||
            src.contains("_presetId != 'platform'"),
        isTrue,
        reason: '平台通道免 Key，渲染一个空 Key 框会让用户以为必须填',
      );
    });

    test('选中模型后要同步写回 _apiModelController（否则保存丢配置）', () {
      final src = File(
        'lib/features/quiz_plugin/presentation/quiz_plugin_config_widgets.part.dart',
      ).readAsStringSync();
      // 在 Dropdown 的 onChanged 里必须有这句
      final idx = src.indexOf('DropdownButtonFormField');
      expect(idx, greaterThan(0));
      final block = src.substring(idx, idx + 4000);
      expect(block.contains('_apiModelController.text'), isTrue,
          reason: '下拉只是 UI 状态，不同步写回 controller 会导致保存后模型丢失');
      expect(block.contains('apiModel'), isTrue);
    });
  });
}
