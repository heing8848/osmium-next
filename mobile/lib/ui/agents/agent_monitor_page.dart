import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_miuix/miuix.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/theme/osmium_motion.dart';
import '../../core/theme/osmium_theme.dart';
import '../../state/app_controller.dart';
import '../shared/home_widgets.dart';

class AgentMonitorPage extends ConsumerStatefulWidget {
  const AgentMonitorPage({
    super.key,
    required this.deviceId,
    required this.deviceName,
  });

  final String deviceId;
  final String deviceName;

  @override
  ConsumerState<AgentMonitorPage> createState() => _AgentMonitorPageState();
}

class _AgentMonitorPageState extends ConsumerState<AgentMonitorPage> {
  final TextEditingController _promptCtrl = TextEditingController();
  final Map<String, TextEditingController> _answerCtrls = {};

  Timer? _pollTimer;
  bool _loading = true;
  bool _polling = false;
  bool _sending = false;
  bool _installingHooks = false;
  String? _error;
  String? _bannerMessage;
  Timer? _bannerTimer;

  bool _claudeHooksInstalled = false;
  int _bridgePort = 0;
  List<Map<String, dynamic>> _harnesses = const [];
  List<Map<String, dynamic>> _pendingApprovals = const [];
  List<Map<String, dynamic>> _sessions = const [];

  String _filterHarness = 'all';
  String _composeHarness = 'claude';

  // Active detail session (null => list view)
  Map<String, dynamic>? _selectedSession;
  Map<String, dynamic>? _selectedDetail;
  bool _detailLoading = false;

  @override
  void initState() {
    super.initState();
    unawaited(_refreshAll(initial: true));
    _pollTimer = Timer.periodic(const Duration(milliseconds: 2800), (_) {
      if (mounted) unawaited(_refreshAll());
    });
  }

  @override
  void dispose() {
    _pollTimer?.cancel();
    _bannerTimer?.cancel();
    _promptCtrl.dispose();
    for (final c in _answerCtrls.values) {
      c.dispose();
    }
    super.dispose();
  }

  void _showBanner(String msg) {
    _bannerTimer?.cancel();
    if (!mounted) return;
    setState(() => _bannerMessage = msg);
    _bannerTimer = Timer(const Duration(seconds: 4), () {
      if (mounted) setState(() => _bannerMessage = null);
    });
  }

  Future<void> _refreshAll({bool initial = false}) async {
    if (_polling) return;
    _polling = true;
    if (initial && mounted) {
      setState(() {
        _loading = true;
        _error = null;
      });
    }
    try {
      final app = ref.read(appControllerProvider);
      final res = await app.queryRemoteAgent(widget.deviceId, const {
        'op': 'list',
      });
      if (!mounted) return;
      if (res['ok'] == true) {
        final harnesses = _asMapList(res['harnesses']);
        final installed = harnesses
            .where((h) => h['installed'] == true)
            .map((h) => (h['id'] ?? '').toString())
            .where((id) => id.isNotEmpty)
            .toList();
        setState(() {
          _loading = false;
          _error = null;
          _claudeHooksInstalled = res['claudeHooksInstalled'] == true;
          _bridgePort = (res['bridgePort'] as num?)?.toInt() ?? 0;
          _harnesses = harnesses;
          _pendingApprovals = _asMapList(res['pendingApprovals']);
          _sessions = _asMapList(res['sessions']);
          if (installed.isNotEmpty && !installed.contains(_composeHarness)) {
            _composeHarness = installed.first;
          }
        });
      } else {
        setState(() {
          _loading = false;
          _error = (res['error'] ?? '读取远程 Agent 状态失败').toString();
        });
      }

      if (_selectedSession != null && mounted) {
        await _fetchDetail(
          (_selectedSession!['harness'] ?? '').toString(),
          (_selectedSession!['sessionId'] ?? '').toString(),
          silent: true,
        );
      }
    } finally {
      _polling = false;
    }
  }

  Future<void> _fetchDetail(
    String harness,
    String sessionId, {
    bool silent = false,
  }) async {
    if (!silent && mounted) {
      setState(() => _detailLoading = true);
    }
    final app = ref.read(appControllerProvider);
    final res = await app.queryRemoteAgent(widget.deviceId, {
      'op': 'detail',
      'harness': harness,
      'sessionId': sessionId,
    });
    if (!mounted) return;
    setState(() {
      _detailLoading = false;
      if (res['ok'] == true) {
        _selectedDetail = res;
      }
    });
  }

  Future<void> _installHooks() async {
    if (_installingHooks) return;
    OsmiumHaptics.selection();
    setState(() => _installingHooks = true);
    try {
      final app = ref.read(appControllerProvider);
      final res = await app.queryRemoteAgent(widget.deviceId, const {
        'op': 'install_hooks',
      });
      if (!mounted) return;
      final msg = (res['message'] ?? res['error'] ?? '操作完成').toString();
      _showBanner(msg);
      await _refreshAll();
    } finally {
      if (mounted) setState(() => _installingHooks = false);
    }
  }

  Future<void> _resolveApproval(
    String requestId,
    String decision, {
    String answer = '',
  }) async {
    OsmiumHaptics.confirm();
    final app = ref.read(appControllerProvider);
    final res = await app.queryRemoteAgent(widget.deviceId, {
      'op': 'approve',
      'requestId': requestId,
      'decision': decision,
      'answer': answer,
    });
    if (!mounted) return;
    _answerCtrls.remove(requestId)?.dispose();
    _showBanner((res['message'] ?? res['error'] ?? '已提交').toString());
    await _refreshAll();
  }

  Future<void> _sendPrompt() async {
    final text = _promptCtrl.text.trim();
    if (text.isEmpty || _sending) return;
    OsmiumHaptics.confirm();
    setState(() => _sending = true);
    try {
      final sel = _selectedSession;
      final harness = sel != null
          ? (sel['harness'] ?? _composeHarness).toString()
          : _composeHarness;
      final sessionId = sel != null ? (sel['sessionId'] ?? '').toString() : '';
      final cwd = sel != null ? (sel['cwd'] ?? '').toString() : '';

      final app = ref.read(appControllerProvider);
      final res = await app.queryRemoteAgent(widget.deviceId, {
        'op': 'send',
        'harness': harness,
        'sessionId': sessionId,
        'cwd': cwd,
        'prompt': text,
      });
      if (!mounted) return;
      if (res['ok'] == true) {
        _promptCtrl.clear();
        _showBanner((res['message'] ?? '已派发任务到 $harness').toString());
        await _refreshAll();
      } else {
        _showBanner((res['error'] ?? '派发失败').toString());
      }
    } finally {
      if (mounted) setState(() => _sending = false);
    }
  }

  static List<Map<String, dynamic>> _asMapList(dynamic raw) {
    if (raw is! List) return const [];
    return raw
        .whereType<Map>()
        .map((m) => Map<String, dynamic>.from(m))
        .toList(growable: false);
  }

  static (String, Color) _statusBadge(String status) {
    switch (status.toLowerCase()) {
      case 'waiting_approval':
        return ('等待审批', const Color(0xFFEF4444));
      case 'waiting_question':
        return ('等待回答', const Color(0xFFA855F7));
      case 'tool_call':
        return ('调用工具', const Color(0xFF3B82F6));
      case 'reasoning':
        return ('深度思考', const Color(0xFF06B6D4));
      case 'running':
        return ('运行中', const Color(0xFF10B981));
      default:
        return ('空闲', const Color(0xFF6B7280));
    }
  }

  static String _harnessDisplayName(String id) {
    switch (id.toLowerCase()) {
      case 'antigravity':
        return 'Antigravity';
      case 'claude':
        return 'Claude';
      case 'codex':
        return 'Codex';
      case 'opencode':
        return 'OpenCode';
      case 'hermes':
        return 'Hermes';
      default:
        return id.toUpperCase();
    }
  }

  static String _relativeTime(int ms) {
    if (ms <= 0) return '';
    final diff = DateTime.now().millisecondsSinceEpoch - ms;
    if (diff < 60000) return '刚刚';
    if (diff < 3600000) return '${diff ~/ 60000}分钟前';
    if (diff < 86400000) return '${diff ~/ 3600000}小时前';
    return '${diff ~/ 86400000}天前';
  }

  @override
  Widget build(BuildContext context) {
    final theme = MiuixTheme.of(context);
    final colors = theme.colors;
    final isDark = theme.brightness == Brightness.dark;
    final bottomPad = MediaQuery.paddingOf(context).bottom;

    final filteredSessions = _filterHarness == 'all'
        ? _sessions
        : _sessions
            .where(
              (s) =>
                  (s['harness'] ?? '').toString().toLowerCase() ==
                  _filterHarness,
            )
            .toList(growable: false);

    return Scaffold(
      backgroundColor: colors.background,
      appBar: AppBar(
        backgroundColor: colors.background,
        elevation: 0,
        scrolledUnderElevation: 0,
        leading: IconButton(
          icon: Icon(Icons.arrow_back_ios_new_rounded, color: colors.onSurface, size: 20),
          onPressed: () {
            if (_selectedSession != null) {
              setState(() {
                _selectedSession = null;
                _selectedDetail = null;
              });
            } else {
              Navigator.of(context).pop();
            }
          },
        ),
        titleSpacing: 0,
        title: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              _selectedSession != null
                  ? (_selectedSession!['title'] ?? '会话详情').toString()
                  : 'AI Agent · ${widget.deviceName}',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontFamily: OsmiumTheme.fontFamily,
                fontSize: 16.5,
                fontWeight: FontWeight.w600,
                color: colors.onSurface,
              ),
            ),
            Text(
              _selectedSession != null
                  ? '${_harnessDisplayName((_selectedSession!['harness'] ?? '').toString())} · ${(_selectedSession!['cwd'] ?? '').toString()}'
                  : (_bridgePort > 0
                        ? '审批桥接 :$_bridgePort · 每 3 秒自动同步'
                        : '实时监控 Antigravity / Claude / Codex / OpenCode / Hermes'),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontFamily: OsmiumTheme.fontFamily,
                fontSize: 11.5,
                color: colors.onSurfaceVariantSummary,
              ),
            ),
          ],
        ),
        actions: [
          IconButton(
            tooltip: '立即刷新',
            icon: Icon(Icons.refresh_rounded, color: colors.onSurface, size: 22),
            onPressed: () => _refreshAll(),
          ),
        ],
      ),
      body: Column(
        children: [
          if (_bannerMessage != null)
            Container(
              width: double.infinity,
              margin: const EdgeInsets.fromLTRB(16, 0, 16, 8),
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
              decoration: BoxDecoration(
                color: colors.primary.withValues(alpha: isDark ? 0.22 : 0.12),
                borderRadius: BorderRadius.circular(12),
              ),
              child: Text(
                _bannerMessage!,
                style: TextStyle(
                  fontFamily: OsmiumTheme.fontFamily,
                  fontSize: 12.5,
                  color: colors.primary,
                  fontWeight: FontWeight.w500,
                ),
              ),
            ),
          Expanded(
            child: _loading
                ? Center(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        CircularProgressIndicator(
                          strokeWidth: 2.5,
                          color: colors.primary,
                        ),
                        const SizedBox(height: 12),
                        Text(
                          '正在连接 ${widget.deviceName} 读取 AI Agent 状态…',
                          style: TextStyle(
                            fontFamily: OsmiumTheme.fontFamily,
                            fontSize: 13,
                            color: colors.onSurfaceVariantSummary,
                          ),
                        ),
                      ],
                    ),
                  )
                : (_error != null && _sessions.isEmpty && _harnesses.isEmpty)
                ? Center(
                    child: Padding(
                      padding: const EdgeInsets.all(24),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            Icons.smart_toy_outlined,
                            size: 44,
                            color: colors.onSurfaceVariantSummary,
                          ),
                          const SizedBox(height: 12),
                          Text(
                            _error!,
                            textAlign: TextAlign.center,
                            style: TextStyle(
                              fontFamily: OsmiumTheme.fontFamily,
                              fontSize: 14,
                              color: colors.onSurface,
                            ),
                          ),
                          const SizedBox(height: 16),
                          MiuixTextButton(
                            '重试',
                            onPressed: () => _refreshAll(initial: true),
                            colors: MiuixButtonDefaults.buttonColorsPrimary(context),
                          ),
                        ],
                      ),
                    ),
                  )
                : _selectedSession != null
                ? _buildDetailView(context, colors, isDark)
                : _buildOverviewList(context, colors, isDark, filteredSessions),
          ),
          _buildComposer(context, colors, isDark, bottomPad),
        ],
      ),
    );
  }

  Widget _buildOverviewList(
    BuildContext context,
    MiuixColors colors,
    bool isDark,
    List<Map<String, dynamic>> sessions,
  ) {
    return RefreshIndicator(
      onRefresh: () => _refreshAll(),
      child: ListView(
        padding: const EdgeInsets.fromLTRB(16, 4, 16, 16),
        children: [
          // Top toolbar: Harness filter chips + Claude Hook one-click setup
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: Row(
              children: [
                _buildFilterChip('all', '全部', true, colors, isDark),
                const SizedBox(width: 8),
                for (final h in _harnesses) ...[
                  _buildFilterChip(
                    (h['id'] ?? '').toString(),
                    '${h['name'] ?? h['id']}${h['running'] == true ? ' · 运行中' : (h['installed'] == true ? '' : ' (未装)')}',
                    h['installed'] == true || h['running'] == true,
                    colors,
                    isDark,
                    running: h['running'] == true,
                  ),
                  const SizedBox(width: 8),
                ],
                GestureDetector(
                  onTap: _installingHooks ? null : _installHooks,
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 11,
                      vertical: 7,
                    ),
                    decoration: BoxDecoration(
                      color: _claudeHooksInstalled
                          ? const Color(0xFF10B981).withValues(alpha: 0.16)
                          : colors.primary.withValues(alpha: 0.15),
                      borderRadius: BorderRadius.circular(999),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          _claudeHooksInstalled
                              ? Icons.verified_rounded
                              : Icons.bolt_rounded,
                          size: 14,
                          color: _claudeHooksInstalled
                              ? const Color(0xFF10B981)
                              : colors.primary,
                        ),
                        const SizedBox(width: 4),
                        Text(
                          _installingHooks
                              ? '配置中…'
                              : (_claudeHooksInstalled
                                    ? 'Claude Hook 已接入'
                                    : '接入 Claude 审批 Hook'),
                          style: TextStyle(
                            fontFamily: OsmiumTheme.fontFamily,
                            fontSize: 12,
                            fontWeight: FontWeight.w600,
                            color: _claudeHooksInstalled
                                ? const Color(0xFF10B981)
                                : colors.primary,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ],
            ),
          ),
          if (_pendingApprovals.isNotEmpty) ...[
            const SizedBox(height: 14),
            Text(
              '待您审批或回答（${_pendingApprovals.length}）',
              style: TextStyle(
                fontFamily: OsmiumTheme.fontFamily,
                fontSize: 13,
                fontWeight: FontWeight.w700,
                color: const Color(0xFFEF4444),
              ),
            ),
            const SizedBox(height: 8),
            for (final p in _pendingApprovals) ...[
              _buildApprovalCard(p, colors, isDark),
              const SizedBox(height: 10),
            ],
          ],
          const SizedBox(height: 14),
          Text(
            '活跃与近期会话（${sessions.length}）',
            style: TextStyle(
              fontFamily: OsmiumTheme.fontFamily,
              fontSize: 13,
              fontWeight: FontWeight.w600,
              color: colors.onSurfaceVariantSummary,
            ),
          ),
          const SizedBox(height: 8),
          if (sessions.isEmpty)
            OsmiumSurfaceCard(
              child: Padding(
                padding: const EdgeInsets.all(20),
                child: Column(
                  children: [
                    Icon(
                      Icons.terminal_rounded,
                      size: 32,
                      color: colors.onSurfaceVariantSummary,
                    ),
                    const SizedBox(height: 8),
                    Text(
                      '暂未发现该工具的历史或活跃会话',
                      style: TextStyle(
                        fontFamily: OsmiumTheme.fontFamily,
                        fontSize: 13.5,
                        color: colors.onSurfaceVariantSummary,
                      ),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      '可直接在下方输入框向电脑上的 Agent 发送新任务',
                      style: TextStyle(
                        fontFamily: OsmiumTheme.fontFamily,
                        fontSize: 12,
                        color: colors.onSurfaceVariantSummary,
                      ),
                    ),
                  ],
                ),
              ),
            )
          else
            for (final s in sessions) ...[
              _buildSessionCard(s, colors, isDark),
              const SizedBox(height: 10),
            ],
        ],
      ),
    );
  }

  Widget _buildFilterChip(
    String id,
    String label,
    bool installed,
    MiuixColors colors,
    bool isDark, {
    bool running = false,
  }) {
    final active = _filterHarness == id;
    return GestureDetector(
      onTap: () {
        OsmiumHaptics.selection();
        setState(() {
          _filterHarness = id;
          if (id != 'all' && installed) _composeHarness = id;
        });
      },
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
        decoration: BoxDecoration(
          color: active
              ? colors.primary
              : (isDark
                    ? Colors.white.withValues(alpha: 0.08)
                    : Colors.black.withValues(alpha: 0.06)),
          borderRadius: BorderRadius.circular(999),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (running) ...[
              Container(
                width: 7,
                height: 7,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: active ? Colors.white : const Color(0xFF10B981),
                ),
              ),
              const SizedBox(width: 5),
            ],
            Text(
              label,
              style: TextStyle(
                fontFamily: OsmiumTheme.fontFamily,
                fontSize: 12.5,
                fontWeight: FontWeight.w600,
                color: active
                    ? Colors.white
                    : (installed
                          ? colors.onSurface
                          : colors.onSurfaceVariantSummary),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildApprovalCard(
    Map<String, dynamic> p,
    MiuixColors colors,
    bool isDark,
  ) {
    final reqId = (p['requestId'] ?? '').toString();
    final harness = _harnessDisplayName((p['harness'] ?? '').toString());
    final toolName = (p['toolName'] ?? '').toString();
    final title = (p['title'] ?? 'Agent 请求审批').toString();
    final detail = (p['detail'] ?? '').toString();
    final kind = (p['kind'] ?? 'permission').toString();
    final options = (p['options'] is List)
        ? (p['options'] as List).map((e) => e.toString()).where((s) => s.isNotEmpty).toList()
        : const <String>[];
    final answerCtrl = _answerCtrls.putIfAbsent(reqId, TextEditingController.new);

    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: const Color(0xFFEF4444).withValues(alpha: isDark ? 0.16 : 0.08),
        borderRadius: BorderRadius.circular(16),
        border: Border.all(
          color: const Color(0xFFEF4444).withValues(alpha: 0.45),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                decoration: BoxDecoration(
                  color: const Color(0xFFEF4444),
                  borderRadius: BorderRadius.circular(6),
                ),
                child: Text(
                  kind == 'question' ? '$harness 提问' : '$harness 权限请求',
                  style: const TextStyle(
                    fontSize: 10.5,
                    fontWeight: FontWeight.w700,
                    color: Colors.white,
                  ),
                ),
              ),
              if (toolName.isNotEmpty) ...[
                const SizedBox(width: 8),
                Text(
                  toolName,
                  style: OsmiumTheme.monoStyle(
                    fontSize: 12,
                    color: colors.onSurface,
                  ),
                ),
              ],
            ],
          ),
          const SizedBox(height: 8),
          Text(
            title,
            style: TextStyle(
              fontFamily: OsmiumTheme.fontFamily,
              fontSize: 14,
              fontWeight: FontWeight.w600,
              color: colors.onSurface,
            ),
          ),
          if (detail.isNotEmpty) ...[
            const SizedBox(height: 6),
            Container(
              width: double.infinity,
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: isDark
                    ? Colors.black.withValues(alpha: 0.35)
                    : Colors.white.withValues(alpha: 0.72),
                borderRadius: BorderRadius.circular(10),
              ),
              child: Text(
                detail,
                maxLines: 6,
                overflow: TextOverflow.ellipsis,
                style: OsmiumTheme.monoStyle(
                  fontSize: 11.5,
                  color: colors.onSurface,
                ),
              ),
            ),
          ],
          if (options.isNotEmpty) ...[
            const SizedBox(height: 10),
            Wrap(
              spacing: 8,
              runSpacing: 6,
              children: [
                for (final opt in options)
                  GestureDetector(
                    onTap: () => _resolveApproval(reqId, 'answer', answer: opt),
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 11,
                        vertical: 7,
                      ),
                      decoration: BoxDecoration(
                        color: colors.primary.withValues(alpha: 0.18),
                        borderRadius: BorderRadius.circular(10),
                      ),
                      child: Text(
                        opt,
                        style: TextStyle(
                          fontFamily: OsmiumTheme.fontFamily,
                          fontSize: 12.5,
                          fontWeight: FontWeight.w600,
                          color: colors.primary,
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          ],
          const SizedBox(height: 10),
          MiuixTextField(
            controller: answerCtrl,
            label: kind == 'question' ? '输入回复内容…' : '可选附言 / 拒绝原因…',
            useLabelAsPlaceholder: true,
            singleLine: true,
            cornerRadius: 10,
            insideMargin: OsmiumFieldDefaults.compactMargin,
          ),
          const SizedBox(height: 10),
          Row(
            children: [
              Expanded(
                child: MiuixTextButton(
                  '拒绝',
                  minHeight: 38,
                  onPressed: () => _resolveApproval(
                    reqId,
                    'deny',
                    answer: answerCtrl.text.trim(),
                  ),
                  colors: MiuixButtonColors(
                    color: OsmiumColors.dangerBg(isDark),
                    disabledColor: colors.disabledSecondaryVariant,
                    contentColor: OsmiumColors.dangerFg(isDark),
                    disabledContentColor: colors.disabledOnSecondaryVariant,
                  ),
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: MiuixTextButton(
                  kind == 'question' ? '发送回答' : '同意并允许',
                  minHeight: 38,
                  onPressed: () => _resolveApproval(
                    reqId,
                    kind == 'question' ? 'answer' : 'allow',
                    answer: answerCtrl.text.trim(),
                  ),
                  colors: MiuixButtonDefaults.buttonColorsPrimary(context),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildSessionCard(
    Map<String, dynamic> s,
    MiuixColors colors,
    bool isDark,
  ) {
    final harness = (s['harness'] ?? '').toString();
    final sessionId = (s['sessionId'] ?? '').toString();
    final title = (s['title'] ?? sessionId).toString();
    final cwd = (s['cwd'] ?? '').toString();
    final status = (s['status'] ?? 'idle').toString();
    final activity = (s['currentActivity'] ?? '').toString();
    final updatedMs = (s['updatedAtMs'] as num?)?.toInt() ?? 0;
    final (statusLabel, statusColor) = _statusBadge(status);

    return OsmiumSurfaceCard(
      onPressed: () {
        OsmiumHaptics.selection();
        setState(() {
          _selectedSession = s;
          _selectedDetail = null;
          _composeHarness = harness;
        });
        unawaited(_fetchDetail(harness, sessionId));
      },
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 7,
                    vertical: 2.5,
                  ),
                  decoration: BoxDecoration(
                    color: colors.primary.withValues(alpha: 0.14),
                    borderRadius: BorderRadius.circular(6),
                  ),
                  child: Text(
                    _harnessDisplayName(harness),
                    style: TextStyle(
                      fontFamily: OsmiumTheme.fontFamily,
                      fontSize: 11,
                      fontWeight: FontWeight.w700,
                      color: colors.primary,
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                Container(
                  width: 7,
                  height: 7,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: statusColor,
                  ),
                ),
                const SizedBox(width: 4),
                Text(
                  statusLabel,
                  style: TextStyle(
                    fontFamily: OsmiumTheme.fontFamily,
                    fontSize: 11.5,
                    fontWeight: FontWeight.w600,
                    color: statusColor,
                  ),
                ),
                const Spacer(),
                Text(
                  _relativeTime(updatedMs),
                  style: TextStyle(
                    fontFamily: OsmiumTheme.fontFamily,
                    fontSize: 11,
                    color: colors.onSurfaceVariantSummary,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),
            Text(
              title,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontFamily: OsmiumTheme.fontFamily,
                fontSize: 14.5,
                fontWeight: FontWeight.w600,
                color: colors.onSurface,
              ),
            ),
            if (activity.isNotEmpty) ...[
              const SizedBox(height: 5),
              Text(
                activity,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontFamily: OsmiumTheme.fontFamily,
                  fontSize: 12.5,
                  color: colors.onSurfaceVariantSummary,
                ),
              ),
            ],
            if (cwd.isNotEmpty) ...[
              const SizedBox(height: 6),
              Text(
                cwd,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: OsmiumTheme.monoStyle(
                  fontSize: 11,
                  color: colors.onSurfaceVariantSummary.withValues(alpha: 0.8),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildDetailView(
    BuildContext context,
    MiuixColors colors,
    bool isDark,
  ) {
    if (_detailLoading && _selectedDetail == null) {
      return Center(
        child: CircularProgressIndicator(strokeWidth: 2.5, color: colors.primary),
      );
    }

    final detail = _selectedDetail ?? const <String, dynamic>{};
    final status = (detail['status'] ?? _selectedSession?['status'] ?? 'idle')
        .toString();
    final activity = (detail['currentActivity'] ?? '').toString();
    final approvals = _asMapList(detail['pendingApprovals']);
    final events = _asMapList(detail['events']);
    final (statusLabel, statusColor) = _statusBadge(status);

    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 16),
      children: [
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
          decoration: BoxDecoration(
            color: statusColor.withValues(alpha: isDark ? 0.16 : 0.10),
            borderRadius: BorderRadius.circular(14),
          ),
          child: Row(
            children: [
              Container(
                width: 8,
                height: 8,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: statusColor,
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  activity.isNotEmpty ? '$statusLabel · $activity' : statusLabel,
                  style: TextStyle(
                    fontFamily: OsmiumTheme.fontFamily,
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                    color: statusColor,
                  ),
                ),
              ),
            ],
          ),
        ),
        if (approvals.isNotEmpty) ...[
          const SizedBox(height: 12),
          for (final p in approvals) ...[
            _buildApprovalCard(p, colors, isDark),
            const SizedBox(height: 10),
          ],
        ],
        const SizedBox(height: 12),
        if (events.isEmpty)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 28),
            child: Center(
              child: Text(
                '暂无时间线事件',
                style: TextStyle(
                  fontFamily: OsmiumTheme.fontFamily,
                  fontSize: 13,
                  color: colors.onSurfaceVariantSummary,
                ),
              ),
            ),
          )
        else
          for (final ev in events) ...[
            _buildTimelineItem(ev, colors, isDark),
            const SizedBox(height: 8),
          ],
      ],
    );
  }

  Widget _buildTimelineItem(
    Map<String, dynamic> ev,
    MiuixColors colors,
    bool isDark,
  ) {
    final role = (ev['role'] ?? 'assistant').toString().toLowerCase();
    final title = (ev['title'] ?? '').toString();
    final content = (ev['content'] ?? '').toString();
    final toolName = (ev['toolName'] ?? '').toString();

    final (IconData icon, Color accent, String badge) = switch (role) {
      'user' => (Icons.person_rounded, colors.primary, '用户'),
      'thinking' || 'reasoning' => (
        Icons.psychology_rounded,
        const Color(0xFF06B6D4),
        '推理思考',
      ),
      'tool_use' || 'tool_call' => (
        Icons.build_circle_outlined,
        const Color(0xFF3B82F6),
        toolName.isNotEmpty ? '调用 $toolName' : '调用工具',
      ),
      'tool_result' => (
        Icons.check_circle_outline_rounded,
        const Color(0xFF10B981),
        '工具结果',
      ),
      _ => (Icons.auto_awesome_rounded, const Color(0xFF8B5CF6), '模型回复'),
    };

    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: isDark
            ? Colors.white.withValues(alpha: 0.05)
            : Colors.black.withValues(alpha: 0.035),
        borderRadius: BorderRadius.circular(14),
        border: Border.all(
          color: accent.withValues(alpha: isDark ? 0.25 : 0.18),
          width: 0.8,
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(icon, size: 15, color: accent),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  title.isNotEmpty ? '$badge · $title' : badge,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontFamily: OsmiumTheme.fontFamily,
                    fontSize: 12,
                    fontWeight: FontWeight.w700,
                    color: accent,
                  ),
                ),
              ),
            ],
          ),
          if (content.isNotEmpty) ...[
            const SizedBox(height: 6),
            Text(
              content,
              style: TextStyle(
                fontFamily: role.startsWith('tool')
                    ? 'monospace'
                    : OsmiumTheme.fontFamily,
                fontSize: role.startsWith('tool') ? 11.5 : 13,
                height: 1.4,
                color: colors.onSurface,
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildComposer(
    BuildContext context,
    MiuixColors colors,
    bool isDark,
    double bottomPad,
  ) {
    final targetLabel = _selectedSession != null
        ? '续接 ${_harnessDisplayName((_selectedSession!['harness'] ?? _composeHarness).toString())}'
        : _harnessDisplayName(_composeHarness);

    return Container(
      padding: EdgeInsets.fromLTRB(12, 8, 12, 10 + bottomPad),
      decoration: BoxDecoration(
        color: colors.surfaceContainer,
        border: Border(
          top: BorderSide(
            color: colors.onSurface.withValues(alpha: isDark ? 0.08 : 0.06),
          ),
        ),
      ),
      child: Row(
        children: [
          GestureDetector(
            onTap: _selectedSession != null
                ? null
                : () {
                    OsmiumHaptics.selection();
                    const order = [
                      'antigravity',
                      'claude',
                      'codex',
                      'opencode',
                      'hermes',
                    ];
                    final idx = order.indexOf(_composeHarness);
                    setState(() {
                      _composeHarness = order[(idx + 1) % order.length];
                    });
                  },
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 8),
              decoration: BoxDecoration(
                color: colors.primary.withValues(alpha: 0.14),
                borderRadius: BorderRadius.circular(10),
              ),
              child: Text(
                targetLabel,
                style: TextStyle(
                  fontFamily: OsmiumTheme.fontFamily,
                  fontSize: 11.5,
                  fontWeight: FontWeight.w700,
                  color: colors.primary,
                ),
              ),
            ),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: MiuixTextField(
              controller: _promptCtrl,
              label: _selectedSession != null
                  ? '向该会话发送后续指令…'
                  : '向电脑 Agent 发送新任务…',
              useLabelAsPlaceholder: true,
              singleLine: true,
              cornerRadius: 12,
              insideMargin: OsmiumFieldDefaults.compactMargin,
              onSubmitted: (_) => _sendPrompt(),
            ),
          ),
          const SizedBox(width: 8),
          MiuixIconButton(
            onPressed: _sending ? null : _sendPrompt,
            minWidth: 40,
            minHeight: 40,
            child: _sending
                ? SizedBox(
                    width: 18,
                    height: 18,
                    child: CircularProgressIndicator(
                      strokeWidth: 2,
                      color: colors.primary,
                    ),
                  )
                : Icon(
                    Icons.send_rounded,
                    size: 20,
                    color: colors.primary,
                  ),
          ),
        ],
      ),
    );
  }
}
