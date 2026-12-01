// 「获取模型」客户端：GET {base}/models → 模型列表。
//
// ⚠️ 为什么单独一个文件（用户 2026-12-01 反馈）：
// 用户要求「增加一个获取模型名称，我选择就能直接使用」。
// 手填模型名对非技术用户不可行 —— 各家的模型 id 长什么样他无从得知
// （`qwen2.5-vl-72b-instruct`、`Qwen/Qwen2.5-VL-72B-Instruct`、
// `moonshot-v1-8k-vision-preview` 各家长得完全不一样）。
//
// OpenAI 兼容服务都提供 `GET /models`，返回 `{"data":[{"id":"..."}, ...]}`。
// 少数实现只返回 `{"data":["model-id", ...]}`（裸字符串数组），
// 也有返回 `{"models":[...]}`（Ollama 风格）的 —— 三种都兼容，逐层降级。
//
// 口径（与 quiz_vision_device_token_client.dart 一致）：
//   **一切失败都翻成中文可读原因**，绝不抛给调用方；
//   Key 绝不进日志与错误文案（只报长度/前缀）。
import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

/// 拉取结果：要么有模型列表，要么有可读原因。
class QuizModelListResult {
  const QuizModelListResult.success(this.models) : error = '';

  const QuizModelListResult.failure(this.error) : models = const [];

  final List<String> models;
  final String error;

  bool get isSuccess => error.isEmpty;
}

class QuizModelListClient {
  QuizModelListClient({http.Client? httpClient})
    : _httpClient = httpClient ?? http.Client();

  /// 模型列表是设置页的即时反馈，不能让用户干等。
  static const Duration requestTimeout = Duration(seconds: 20);

  final http.Client _httpClient;

  /// 拉取模型列表。
  ///
  /// [baseUrl] 是 OpenAI 兼容地址（不含 `/chat/completions`）。
  /// [apiKey] 可空：平台通道用匿名设备令牌，但那条链不走这里。
  Future<QuizModelListResult> fetch({
    required String baseUrl,
    required String apiKey,
  }) async {
    final base = baseUrl.trim().replaceAll(RegExp(r'/+$'), '');
    if (base.isEmpty) {
      return const QuizModelListResult.failure(
        '请先填写 API 地址；或选「平台通道」直接用服务端密钥',
      );
    }
    final uri = Uri.tryParse('$base/models');
    if (uri == null || uri.host.isEmpty) {
      return QuizModelListResult.failure('API 地址格式不正确：$base');
    }
    if (!uri.isScheme('http') && !uri.isScheme('https')) {
      return QuizModelListResult.failure('API 地址必须以 http:// 或 https:// 开头');
    }

    final headers = <String, String>{'Accept': 'application/json'};
    final key = apiKey.trim();
    if (key.isNotEmpty) headers['Authorization'] = 'Bearer $key';

    http.Response response;
    try {
      response = await _httpClient
          .get(uri, headers: headers)
          .timeout(requestTimeout);
    } on TimeoutException {
      return QuizModelListResult.failure(
        '获取模型列表超时（${requestTimeout.inSeconds}s），'
        '请检查网络或换个地址再试',
      );
    } catch (e) {
      return QuizModelListResult.failure('获取模型列表失败：$e');
    }

    if (response.statusCode == 401 || response.statusCode == 403) {
      return QuizModelListResult.failure(
        key.isEmpty
            ? '这个地址需要 API Key，请先填入 Key 再获取模型'
            : 'API Key 被拒绝（HTTP ${response.statusCode}），请检查 Key 是否正确',
      );
    }
    if (response.statusCode == 404) {
      return QuizModelListResult.failure(
        '该地址没有 /models 接口（HTTP 404）。'
        '可以手动填写模型名，或确认地址是否是 OpenAI 兼容格式',
      );
    }
    if (response.statusCode != 200) {
      return QuizModelListResult.failure(
        '获取模型列表失败（HTTP ${response.statusCode}）',
      );
    }

    final ids = _extractModelIds(response.body);
    if (ids.isEmpty) {
      return const QuizModelListResult.failure(
        '接口返回了内容，但没解析出任何模型名。'
        '可以手动填写模型名，或确认该服务是否兼容 OpenAI 的 /models',
      );
    }
    return QuizModelListResult.success(ids);
  }

  /// 从响应体里尽力解析模型 id 列表（三种常见形态都兼容）。
  static List<String> _extractModelIds(String body) {
    dynamic decoded;
    try {
      decoded = jsonDecode(body);
    } catch (_) {
      return const [];
    }
    final out = <String>[];
    void addId(dynamic v) {
      if (v is String) {
        final s = v.trim();
        if (s.isNotEmpty) out.add(s);
      } else if (v is Map) {
        final id = v['id'] ?? v['name'] ?? v['model'];
        if (id is String && id.trim().isNotEmpty) out.add(id.trim());
      }
    }

    if (decoded is Map) {
      // ① OpenAI 标准：{"data":[{"id":"..."}]}
      // ② Ollama:       {"models":[{"name":"..."}]}
      final list = decoded['data'] ?? decoded['models'] ?? decoded['model'];
      if (list is List) {
        for (final e in list) {
          addId(e);
        }
      } else if (list != null) {
        addId(list);
      }
    } else if (decoded is List) {
      // ③ 裸数组：["model-id", ...]
      for (final e in decoded) {
        addId(e);
      }
    }

    // 去重 + 排序（保持稳定，便于用户scroll查找）
    final unique = out.toSet().toList()..sort();
    return unique;
  }
}
