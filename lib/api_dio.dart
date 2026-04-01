import 'package:dio/dio.dart';

import 'api_config.dart';

/// Connect / send / receive window for local LLM and image generation.
const Duration kApiLongTimeout = Duration(minutes: 10);

/// Shared Dio client for the FastAPI backend (long timeouts for heavy local work).
final Dio kApiDio = Dio(
  BaseOptions(
    baseUrl: kApiBase,
    connectTimeout: kApiLongTimeout,
    receiveTimeout: kApiLongTimeout,
    sendTimeout: kApiLongTimeout,
    headers: {'Content-Type': 'application/json; charset=utf-8'},
    validateStatus: (code) => code != null && code < 600,
  ),
);
