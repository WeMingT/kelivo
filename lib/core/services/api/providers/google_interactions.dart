import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;

import '../../../models/model_spec.dart';
import '../../../providers/settings_provider.dart';
import '../../../utils/provider_url.dart';
import '../../custom_request_merger.dart';
import '../../model_spec/model_spec_resolver.dart';
import '../../network/provider_http_exception.dart';
import '../builtin_tools.dart';
import '../chat_api_helpers.dart';
import '../generation/tool_loop_runner.dart';
import '../google_service_account_auth.dart';
import '../native_input_attachments.dart';
import '../reasoning/reasoning_dialects.dart';
import '../request_history_context.dart';
import '../request_image_context.dart';
import '../stream/sse_framing.dart';
import '../stream/stream_chunk.dart';
import '../stream/stream_chunk_emit.dart';
import 'google/interactions_decoder.dart';
import 'google/interactions_history.dart';

Stream<StreamChunk> sendGoogleInteractionsStream(
  http.Client client,
  ProviderConfig config,
  String modelId,
  List<Map<String, dynamic>> messages, {
  List<String>? userImagePaths,
  ReasoningRequest reasoning = ReasoningRequest.auto,
  double? temperature,
  double? topP,
  int? maxTokens,
  List<Map<String, dynamic>>? tools,
  ToolCallHandler? onToolCall,
  Map<String, String>? extraHeaders,
  Map<String, dynamic>? extraBody,
  bool stream = true,
  bool builtInSearchOnly = false,
  bool skipImageParsing = false,
  StreamRoundRunner? retryRound,
}) async* {
  final spec = ModelSpecResolver.instance.spec(config, modelId);
  final model = googleRequestModelId(config, apiModelId(config, modelId));
  final url = Uri.parse(resolveRequestUrl(config));
  final scope = jsonEncode([config.id, '${url.origin}${url.path}', model]);
  final history = InteractionsHistory(
    scope: scope,
    spec: spec,
    attachments: NativeInputAttachments(
      config: config,
      spec: spec,
      protocol: NativeInputProtocol.gemini,
    ),
    skipImageParsing: skipImageParsing,
  );
  RequestHistoryContext.current?.format = HistoryWireFormat.interactions;
  final input = await history.build(
    RequestHistoryContext.identify(messages),
    userImagePaths,
  );
  final system = messages
      .where((message) => message['role'] == 'system')
      .map((message) => textFromContentParts(message['content']))
      .where((text) => text.isNotEmpty)
      .join('\n\n');
  final outputsImage = spec.output.contains(Modality.image);
  final builtIns = builtInTools(config, modelId);
  final wireTools = <Map<String, dynamic>>[
    if (!builtInSearchOnly && onToolCall != null)
      for (final tool in tools ?? const <Map<String, dynamic>>[])
        if (tool['function'] case final Map function)
          {
            'type': 'function',
            'name': function['name'],
            if (function['description'] != null)
              'description': function['description'],
            if (function['parameters'] != null)
              'parameters': function['parameters'],
          },
    if (builtInSearchOnly || builtIns.contains(BuiltInToolNames.search))
      {'type': 'google_search'},
    if (!builtInSearchOnly && builtIns.contains(BuiltInToolNames.urlContext))
      {'type': 'url_context'},
    if (!builtInSearchOnly && builtIns.contains(BuiltInToolNames.codeExecution))
      {'type': 'code_execution'},
  ];
  final level = resolveReasoning(spec, reasoning).effective;
  final thinking = switch (level) {
    ReasoningLevel.auto || ReasoningLevel.on => null,
    ReasoningLevel.off || ReasoningLevel.minimal => 'minimal',
    ReasoningLevel.low => 'low',
    ReasoningLevel.medium => 'medium',
    _ => 'high',
  };
  final generation = <String, dynamic>{
    if (temperature != null) 'temperature': temperature,
    if (topP != null) 'top_p': topP,
    if (maxTokens != null) 'max_output_tokens': maxTokens,
    if (spec.supportsReasoning) ...{
      'thinking_summaries': 'auto',
      if (thinking != null &&
          (model.startsWith('gemini-3') || model.startsWith('gemini-4')))
        'thinking_level': thinking,
    },
  };
  var round = 0;
  var decoder = InteractionsDecoder(scope, 'interactions-0');
  var calls = <EmitToolCall>[];
  yield* runProviderToolRounds(
    retryRound: retryRound,
    onToolCall: onToolCall,
    usageOf: () => decoder.usage,
    reasoningDetailsOf: () => decoder.reasoningDetails,
    sendRound: () async* {
      decoder = InteractionsDecoder(scope, 'interactions-${++round}');
      calls = [];
      final isVertex = config.vertexAI == true;
      final key = isVertex ? '' : apiKeyForRequest(config, modelId);
      final headers = customHeaders(
        config,
        modelId,
        baseHeaders: {
          'Content-Type': 'application/json',
          'Api-Revision': '2026-05-20',
          if (stream) 'Accept': 'text/event-stream',
          if (key.isNotEmpty) 'x-goog-api-key': key,
        },
        assistantHeaders: extraHeaders,
      );
      if (isVertex) {
        final token = await GoogleServiceAccountAuth.getAccessTokenFromJson(
          config.serviceAccountJson!.trim(),
        );
        headers.removeWhere((name, _) {
          final lower = name.toLowerCase();
          return lower == 'authorization' || lower == 'x-goog-api-key';
        });
        headers['Authorization'] = 'Bearer $token';
      }
      final body = <String, dynamic>{
        'model': model,
        if (system.isNotEmpty && !outputsImage) 'system_instruction': system,
        if (generation.isNotEmpty) 'generation_config': generation,
        if (wireTools.isNotEmpty) 'tools': wireTools,
        if (outputsImage)
          'response_format': [
            {'type': 'text'},
            {'type': 'image'},
          ],
      };
      CustomRequestMerger.applyBody(
        body,
        customBody(config, modelId, assistantBody: extraBody),
      );
      body
        ..remove('background')
        ..remove('previous_interaction_id')
        ..remove('agent')
        ..addAll({'input': input, 'stream': stream, 'store': false});
      final request = http.Request('POST', url)
        ..followRedirects = !isVertex
        ..headers.addAll(headers)
        ..body = await RequestImageContext.encodeBody(body);
      final response = await client.send(request);
      if (response.statusCode < 200 || response.statusCode >= 300) {
        throw ProviderHttpException(
          response,
          await decodeUtf8Stream(response.stream),
        );
      }
      if (stream) {
        await for (final event in parseSseEvents(response.stream)) {
          for (final chunk in decoder.accept(event)) {
            yield chunk;
          }
          if (decoder.completed) break;
        }
        if (!decoder.completed) {
          throw const HttpException(
            'Interactions stream ended before completion',
          );
        }
      } else {
        final result = jsonDecode(await decodeUtf8Stream(response.stream));
        if (result is! Map<String, dynamic>) {
          throw const FormatException('Invalid Interactions response');
        }
        for (final chunk in decoder.read(result)) {
          yield chunk;
        }
      }
      calls = decoder.calls;
      if (decoder.status == 'requires_action' &&
          (calls.isEmpty || onToolCall == null)) {
        throw const HttpException(
          'Interactions requires a client tool that is not available',
        );
      }
      if (calls.isNotEmpty && onToolCall != null) {
        yield* emitToolCalls(calls);
      } else {
        calls = [];
      }
    },
    takeCalls: () => calls,
    continueWithoutCalls: () => false,
    append: (executed) async {
      input.addAll(decoder.steps);
      for (final result in executed) {
        input.add(
          await history.functionResult(
            id: result.call.id,
            name: result.call.name,
            text: result.content,
            metadata: result.metadata,
          ),
        );
      }
    },
    finish: () async* {
      yield Finish(
        finishReason: decoder.status,
        responseId: decoder.id,
        model: model,
      );
    },
  );
}
