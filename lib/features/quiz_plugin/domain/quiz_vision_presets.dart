// 常用 AI 服务商预设（答题助手 · 自定义 API 通道）。
//
// ⚠️ 为什么需要这张表（用户 2026-12-01 反馈）：
//
// 现状是三个空输入框（API 地址 / API Key / 模型名），全靠用户自己填。
// 用户原话：「我想填入自定义模型，这里功能和页面进行优化，里面列几个
// 比较常用的 api 接口，比如 deepseek，我只需要填入密钥，然后增加一个
// 获取模型名称，我选择就能直接使用」。
//
// 三个空框对非技术用户等于不可用 —— 他得先知道：
//   ① 这家服务商的 OpenAI 兼容地址是什么（各家长得都不一样，
//      deepseek 是 api.deepseek.com，智谱是 open.bigmodel.cn/api/paas/v4）；
//   ② 模型名怎么拼（qodercn/qfmodel 这类带前缀的更是猜不出来）；
//   ③ 哪个模型**能看图**（答题助手要发截图，纯文本模型直接白跑）。
//
// 所以给预置服务商 → 用户只填 Key → 点「获取模型」→ 下拉选一个。
//
// ⚠️ **识图能力必须如实标注，不能默认都能看**：
// 答题助手把截图以 `image_url`（data:image/png;base64）发给模型，
// 不支持图片输入的模型会直接报 400 / 或返回一段"我看不到图片"的废话。
// 这类模型即便列出来，也只在用户明确选了才用。
import 'package:flutter/foundation.dart';

/// 一个预置服务商。
@immutable
class QuizVisionPreset {
  const QuizVisionPreset({
    required this.id,
    required this.label,
    required this.baseUrl,
    this.hint = '',
    this.docsUrl = '',
    this.keyHint = 'sk-...',
    this.knownModels = const [],
  });

  /// 稳定标识（持久化用，改文案不能改它）。
  final String id;

  /// 展示名。
  final String label;

  /// OpenAI 兼容地址（**不含** `/chat/completions`）。
  final String baseUrl;

  /// 选择后显示的一行说明。
  final String hint;

  /// 拿 Key 的页面（可选，给用户指路）。
  final String docsUrl;

  /// Key 输入框的占位样例。
  final String keyHint;

  /// 拉不到 `/models` 时的兜底模型（**该项必须真的支持识图**）。
  final List<QuizVisionPresetModel> knownModels;
}

/// 预置服务商下的一个模型。
@immutable
class QuizVisionPresetModel {
  const QuizVisionPresetModel(this.id, {this.supportsImage = false});

  final String id;

  /// 是否支持图片输入。false 时选择它会让答题助手失效（会弹提示）。
  final bool supportsImage;
}

/// 内置服务商表。
///
/// ⚠️ 顺序即展示顺序：把**确定支持识图**的放前面。
const List<QuizVisionPreset> quizVisionPresets = [
  QuizVisionPreset(
    id: 'platform',
    label: '平台通道（推荐）',
    baseUrl: '',
    hint: '不用填 Key，密钥在服务端；未登录也能用，有每日额度',
  ),
  QuizVisionPreset(
    id: 'zhipu',
    label: '智谱 GLM',
    baseUrl: 'https://open.bigmodel.cn/api/paas/v4',
    hint: 'glm-4v 系列支持识图；国内直连快',
    docsUrl: 'https://open.bigmodel.cn/usercenter/apikeys',
    keyHint: 'xxxxxxxx.xxxxxxxx',
    knownModels: [
      QuizVisionPresetModel('glm-4v-flash', supportsImage: true),
      QuizVisionPresetModel('glm-4v-plus', supportsImage: true),
      QuizVisionPresetModel('glm-4.5v', supportsImage: true),
    ],
  ),
  QuizVisionPreset(
    id: 'dashscope',
    label: '阿里云百炼 (通义)',
    baseUrl: 'https://dashscope.aliyuncs.com/compatible-mode/v1',
    hint: 'qwen-vl 系列支持识图',
    docsUrl: 'https://bailian.console.aliyun.com/',
    keyHint: 'sk-...',
    knownModels: [
      QuizVisionPresetModel('qwen-vl-max', supportsImage: true),
      QuizVisionPresetModel('qwen-vl-plus', supportsImage: true),
      QuizVisionPresetModel('qwen2.5-vl-72b-instruct', supportsImage: true),
    ],
  ),
  QuizVisionPreset(
    id: 'moonshot',
    label: '月之暗面 Kimi',
    baseUrl: 'https://api.moonshot.cn/v1',
    hint: 'moonshot-v1-vision 支持识图；kimi-latest 也支持',
    docsUrl: 'https://platform.moonshot.cn/console/api-keys',
    keyHint: 'sk-...',
    knownModels: [
      QuizVisionPresetModel('moonshot-v1-8k-vision-preview',
          supportsImage: true),
      QuizVisionPresetModel('kimi-latest', supportsImage: true),
      QuizVisionPresetModel('moonshot-v1-8k'),
    ],
  ),
  QuizVisionPreset(
    id: 'siliconflow',
    label: '硅基流动 SiliconFlow',
    baseUrl: 'https://api.siliconflow.cn/v1',
    hint: '聚合多家开源模型，有免费额度；VL 系列支持识图',
    docsUrl: 'https://cloud.siliconflow.cn/account/ak',
    keyHint: 'sk-...',
    knownModels: [
      QuizVisionPresetModel('Qwen/Qwen2.5-VL-72B-Instruct', supportsImage: true),
      QuizVisionPresetModel('Qwen/Qwen2-VL-72B-Instruct', supportsImage: true),
    ],
  ),
  QuizVisionPreset(
    id: 'deepseek',
    label: 'DeepSeek',
    baseUrl: 'https://api.deepseek.com/v1',
    hint: '⚠️ 官方接口暂不支持识图，只能做纯文字问答；'
        '本助手要发截图，选它答不了题',
    docsUrl: 'https://platform.deepseek.com/api_keys',
    keyHint: 'sk-...',
    knownModels: [
      // 官方 deepseek-chat / deepseek-reasoner 均为纯文本。
      QuizVisionPresetModel('deepseek-chat'),
      QuizVisionPresetModel('deepseek-reasoner'),
    ],
  ),
  QuizVisionPreset(
    id: 'custom',
    label: '自定义（手动填写）',
    baseUrl: '',
    hint: '任意 OpenAI 兼容服务；需自己确认模型支持识图',
  ),
];

/// 按地址反查预设（用户手填地址后回显对应服务商名）。
QuizVisionPreset? quizVisionPresetByBaseUrl(String baseUrl) {
  final norm = _norm(baseUrl);
  if (norm.isEmpty) return quizVisionPresets.first;
  for (final p in quizVisionPresets) {
    if (p.id == 'custom') continue;
    if (_norm(p.baseUrl) == norm) return p;
  }
  return null;
}

/// 按 id 取预设。
QuizVisionPreset quizVisionPresetById(String id) {
  for (final p in quizVisionPresets) {
    if (p.id == id) return p;
  }
  return quizVisionPresets.last;
}

String _norm(String url) =>
    url.trim().replaceAll(RegExp(r'/+$'), '').toLowerCase();

/// 从模型 id 粗判是否可能是视觉模型（用于给「未知」模型打提示）。
///
/// ⚠️ 这是**启发式**，不是权威判定：`/models` 接口不返回能力信息，
/// 各家命名也没有统一约定。所以只用于 UI 上给一个「可能不支持识图」
/// 的轻提示，**绝不能据此禁用** —— 猜错会误伤可用的模型。
bool looksLikeVisionModel(String modelId) {
  final m = modelId.toLowerCase();
  const markers = [
    'vl', // qwen-vl / Qwen2.5-VL
    'vision', // moonshot-v1-8k-vision-preview
    '4v', // glm-4v
    'glm-4.5v',
    'gpt-4o', // gpt-4o / gpt-4o-mini 均支持图
    'gpt-4.1',
    'gpt-5',
    'claude', // claude 全系支持图
    'gemini', // gemini 全系支持图
    'o3',
    'o4',
    'internvl',
    'minicpm-v',
    'llava',
    'pixtral',
    'qwen2.5-omni',
  ];
  for (final k in markers) {
    if (m.contains(k)) return true;
  }
  return false;
}

/// 明确的**纯文本**特征（用于给用户更稳的提示）。
bool looksLikeTextOnlyModel(String modelId) {
  final m = modelId.toLowerCase();
  const markers = ['deepseek-chat', 'deepseek-reasoner', 'deepseek-coder'];
  for (final k in markers) {
    if (m.contains(k)) return true;
  }
  return false;
}
