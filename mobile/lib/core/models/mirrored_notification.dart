class MirroredNotificationItem {
  const MirroredNotificationItem({
    required this.id,
    this.eventId = '',
    this.originDeviceId = '',
    required this.direction,
    required this.sourceDeviceId,
    required this.sourceDeviceName,
    this.targetSummary = '',
    required this.appName,
    this.appIconDataUri = '',
    required this.title,
    required this.body,
    this.kind = 'notification',
    this.extraJson = '',
    this.otpCode = '',
    this.transportLabel = '',
    required this.timestampMs,
    this.isRead = false,
  });

  final String id;
  final String eventId;
  final String originDeviceId;

  /// `'incoming'` or `'outgoing'`
  final String direction;
  final String sourceDeviceId;
  final String sourceDeviceName;
  final String targetSummary;
  final String appName;
  final String appIconDataUri;
  final String title;
  final String body;
  final String kind;
  final String extraJson;
  final String otpCode;
  final String transportLabel;
  final int timestampMs;
  final bool isRead;

  bool get isOutgoing => direction == 'outgoing';
  bool get hasOtp => otpCode.isNotEmpty;

  MirroredNotificationItem copyWith({bool? isRead}) => MirroredNotificationItem(
    id: id,
    eventId: eventId,
    originDeviceId: originDeviceId,
    direction: direction,
    sourceDeviceId: sourceDeviceId,
    sourceDeviceName: sourceDeviceName,
    targetSummary: targetSummary,
    appName: appName,
    appIconDataUri: appIconDataUri,
    title: title,
    body: body,
    kind: kind,
    extraJson: extraJson,
    otpCode: otpCode,
    transportLabel: transportLabel,
    timestampMs: timestampMs,
    isRead: isRead ?? this.isRead,
  );

  Map<String, dynamic> toJson() => {
    'id': id,
    'eventId': eventId,
    'originDeviceId': originDeviceId,
    'direction': direction,
    'sourceDeviceId': sourceDeviceId,
    'sourceDeviceName': sourceDeviceName,
    'targetSummary': targetSummary,
    'appName': appName,
    'appIconDataUri': appIconDataUri,
    'title': title,
    'body': body,
    'kind': kind,
    'extraJson': extraJson,
    'otpCode': otpCode,
    'transportLabel': transportLabel,
    'timestampMs': timestampMs,
    'isRead': isRead,
  };

  factory MirroredNotificationItem.fromJson(Map<String, dynamic> json) {
    return MirroredNotificationItem(
      id: (json['id'] ?? '').toString(),
      eventId: (json['eventId'] ?? '').toString(),
      originDeviceId: (json['originDeviceId'] ?? '').toString(),
      direction: (json['direction'] ?? 'incoming').toString(),
      sourceDeviceId: (json['sourceDeviceId'] ?? '').toString(),
      sourceDeviceName: (json['sourceDeviceName'] ?? '').toString(),
      targetSummary: (json['targetSummary'] ?? '').toString(),
      appName: (json['appName'] ?? '').toString(),
      appIconDataUri: (json['appIconDataUri'] ?? '').toString(),
      title: (json['title'] ?? '').toString(),
      body: (json['body'] ?? '').toString(),
      kind: (json['kind'] ?? 'notification').toString(),
      extraJson: (json['extraJson'] ?? '').toString(),
      otpCode: (json['otpCode'] ?? '').toString(),
      transportLabel: (json['transportLabel'] ?? '').toString(),
      timestampMs: (json['timestampMs'] as num?)?.toInt() ?? 0,
      isRead: json['isRead'] == true,
    );
  }

  static final RegExp _otpHintRegex = RegExp(
    r'(验证码|校验码|动态码|安全码|确认码|登录码|取件码|code|otp|passcode|pin|verification|verify)',
    caseSensitive: false,
  );
  static final RegExp _otpNearKeywordRegex = RegExp(
    r'(?:验证码|校验码|动态码|安全码|确认码|登录码|取件码|code|otp|passcode|pin)\s*(?:为|是|:|：|is)?\s*[【\[]?(\d{4,8})[】\]]?',
    caseSensitive: false,
  );
  static final RegExp _otpDigitsRegex = RegExp(r'(?<!\d)(\d{4,8})(?!\d)');

  static String extractOtpCode(String title, String body) {
    final text = '$title $body'.trim();
    if (text.isEmpty || !_otpHintRegex.hasMatch(text)) return '';
    final near = _otpNearKeywordRegex.firstMatch(text);
    if (near != null) return near.group(1) ?? '';
    final fallback = _otpDigitsRegex.firstMatch(text);
    return fallback?.group(1) ?? '';
  }
}
