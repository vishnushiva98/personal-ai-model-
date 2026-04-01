import 'dart:convert';

/// Avoids [FormatException] ("The document is empty") when the server returns
/// 200 with an empty body or stray whitespace-only payloads.
Map<String, dynamic>? tryDecodeJsonObject(String? body) {
  if (body == null || body.trim().isEmpty) {
    return null;
  }
  try {
    final v = jsonDecode(body);
    return v is Map<String, dynamic> ? v : null;
  } on FormatException {
    return null;
  }
}

List<dynamic>? tryDecodeJsonList(String? body) {
  if (body == null || body.trim().isEmpty) {
    return null;
  }
  try {
    final v = jsonDecode(body);
    return v is List<dynamic> ? v : null;
  } on FormatException {
    return null;
  }
}
