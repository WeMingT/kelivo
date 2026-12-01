import 'dart:collection';
import 'dart:convert';
import 'dart:io';

import '../../../../models/token_usage.dart';
import '../../chat_api_helpers.dart';
import '../../stream/sse_event.dart';
import '../../stream/stream_chunk.dart';
import '../../stream/stream_chunk_emit.dart';
import '../../stream/stream_chunk_ids.dart';

const interactionsMetadataKey = 'google_interactions';

class InteractionsDecoder {
  InteractionsDecoder(this.scope, String sourceId)
    : _ids = StreamChunkIds(sourceId);

  final String scope;
  final StreamChunkIds _ids;
  final _steps = SplayTreeMap<int, _Step>();
  final _citations = <String>{};
  String? id;
  String? status;
  TokenUsage? usage;
  bool completed = false;

  List<Map<String, dynamic>> get steps => [
    for (final step in _steps.values) step.wire,
  ];

  List<Map<String, dynamic>>? get reasoningDetails {
    final signed = [
      for (final step in steps)
        if (step['type'] == 'thought' && step['signature'] is String) step,
    ];
    return signed.isEmpty
        ? null
        : [
            {'type': interactionsMetadataKey, 'scope': scope, 'steps': signed},
          ];
  }

  List<EmitToolCall> get calls => [
    for (final step in steps)
      if (step['type'] == 'function_call')
        emitToolCall(
          id: _requiredString(step, 'id'),
          name: _requiredString(step, 'name'),
          arguments: _object(step['arguments']),
          metadata: {
            interactionsMetadataKey: {'scope': scope, 'step': step},
          },
        ),
  ];

  Iterable<StreamChunk> accept(SseEvent event) sync* {
    if (event.data.trim().isEmpty || event.data.trim() == '[DONE]') return;
    final payload = _object(jsonDecode(event.data));
    final type = payload['event_type'] ?? event.event;
    _checkError(payload, eventType: type);
    switch (type) {
      case 'interaction.created':
        id = _object(payload['interaction'])['id'] as String?;
      case 'step.start':
        if (payload['index'] case final int index) {
          yield* _start(index, _object(payload['step']));
        }
      case 'step.delta':
        if (payload['index'] case final int index) {
          final step = _steps[index];
          if (step != null) yield* _delta(step, _object(payload['delta']));
        }
      case 'step.stop':
        if (payload['index'] case final int index) {
          final step = _steps[index];
          if (step != null) yield* _end(step);
        }
      case 'interaction.completed':
        final interaction = _object(payload['interaction']);
        if (_steps.isEmpty && interaction['steps'] is List) {
          yield* read(interaction);
        } else {
          yield* _complete(interaction);
        }
    }
  }

  Iterable<StreamChunk> read(Map<String, dynamic> interaction) sync* {
    _checkError(interaction);
    final output = interaction['steps'];
    if (output is! List) {
      throw const FormatException('Interactions response has no steps');
    }
    for (final (index, value) in output.indexed) {
      yield* _start(index, _object(value));
      yield* _end(_steps[index]!);
    }
    yield* _complete(interaction);
  }

  Iterable<StreamChunk> _complete(Map<String, dynamic> interaction) sync* {
    _checkError(interaction);
    id = interaction['id'] as String? ?? id;
    status = interaction['status'] as String?;
    if (status != 'completed' && status != 'requires_action') {
      throw HttpException('Interactions request did not complete ($status)');
    }
    for (final step in _steps.values) {
      yield* _end(step);
    }
    usage = _usage(interaction['usage']);
    completed = true;
    if (reasoningDetails case final details?) {
      yield ReasoningDelta(id: _ids.reasoning(), text: '', details: details);
    }
  }

  Iterable<StreamChunk> _start(int index, Map<String, dynamic> wire) sync* {
    final step = _Step(index, wire);
    _steps[index] = step;
    if (wire['type'] == 'thought') {
      final id = _ids.indexed('thought', index);
      yield ReasoningStart(id: id, reasoningType: ReasoningType.summaryText);
      if (wire['summary'] case final List summary) {
        for (final part in summary.whereType<Map>()) {
          if (part['text'] case final String text) {
            yield ReasoningDelta(
              id: id,
              text: text,
              reasoningType: ReasoningType.summaryText,
            );
          }
        }
      }
    } else if (wire['type'] == 'model_output' && wire['content'] is List) {
      final content = (wire['content'] as List).toList();
      step.wire['content'] = <Map<String, dynamic>>[];
      for (final part in content) {
        yield* _content(step, _object(part));
      }
    }
  }

  Iterable<StreamChunk> _delta(_Step step, Map<String, dynamic> delta) sync* {
    switch (delta['type']) {
      case 'text':
      case 'image':
        yield* _content(step, delta);
      case 'text_annotation_delta':
        final content = step.wire['content'];
        if (content is List &&
            content.isNotEmpty &&
            content.last['type'] == 'text') {
          final part = content.last as Map;
          part['annotations'] = [
            ...?(part['annotations'] as List?),
            ...?(delta['annotations'] as List?),
          ];
        }
        yield* _annotations(delta['annotations']);
      case 'thought_summary':
        final content = _object(delta['content']);
        if (content['text'] case final String text) {
          final summary = <dynamic>[...?(step.wire['summary'] as List?)];
          if (summary.isNotEmpty && summary.last['type'] == 'text') {
            summary.last = {
              'type': 'text',
              'text': '${summary.last['text']}$text',
            };
          } else {
            summary.add(content);
          }
          step.wire['summary'] = summary;
          yield ReasoningDelta(
            id: _ids.indexed('thought', step.index),
            text: text,
            reasoningType: ReasoningType.summaryText,
          );
        }
      case 'thought_signature':
        if (delta['signature'] case final String signature) {
          step.wire['signature'] = signature;
        }
      case 'arguments_delta':
        if (delta['arguments'] case final String fragment) {
          step.arguments.write(fragment);
        }
      default:
        if (delta['type'] == step.wire['type']) step.wire.addAll(delta);
    }
  }

  Iterable<StreamChunk> _content(_Step step, Map<String, dynamic> part) sync* {
    final content =
        step.wire.putIfAbsent('content', () => <Map<String, dynamic>>[])
            as List;
    if (part['type'] == 'text' && part['text'] is String) {
      final text = part['text'] as String;
      if (content.isNotEmpty && content.last['type'] == 'text') {
        final previous = content.last as Map;
        previous['text'] = '${previous['text']}$text';
        if (part['annotations'] case final List annotations) {
          previous['annotations'] = [
            ...?(previous['annotations'] as List?),
            ...annotations,
          ];
        }
      } else {
        content.add(part);
        step.textId = _ids.next('text');
        yield TextStart(step.textId!);
      }
      if (text.isNotEmpty) yield TextDelta(id: step.textId!, text: text);
      yield* _annotations(part['annotations']);
    } else if (part['type'] == 'image') {
      if (step.textId case final id?) yield TextEnd(id);
      step.textId = null;
      content.add(part);
      final mime = part['mime_type'] as String? ?? 'image/png';
      final data = part['data'] as String?;
      final uri = part['uri'] as String?;
      final renderable = data != null && data.isNotEmpty
          ? 'data:$mime;base64,$data'
          : (Uri.tryParse(uri ?? '')?.scheme == 'https' ? uri : null);
      if (renderable != null) {
        final id = _ids.next('image');
        yield ImageStart(id: id, mimeType: mime);
        yield ImageSnapshot(id: id, data: renderable);
        yield ImageEnd(id);
      }
    } else {
      if (step.textId case final id?) yield TextEnd(id);
      step.textId = null;
      content.add(part);
    }
  }

  Iterable<StreamChunk> _end(_Step step) sync* {
    if (step.ended) return;
    step.ended = true;
    if (step.arguments.isNotEmpty) {
      step.wire['arguments'] = _object(jsonDecode(step.arguments.toString()));
    }
    if (step.textId case final id?) yield TextEnd(id);
    if (step.wire['type'] == 'thought') {
      yield ReasoningEnd(id: _ids.indexed('thought', step.index));
    }
  }

  Iterable<StreamChunk> _annotations(Object? values) sync* {
    if (values is! List) return;
    final annotations = <StreamAnnotation>[
      for (final item in values.whereType<Map>())
        if (item['type'] == 'url_citation' && item['url'] is String)
          if (_citations.add(item['url'] as String))
            UrlCitationAnnotation(
              url: item['url'] as String,
              title: item['title'] as String? ?? '',
            ),
    ];
    if (annotations.isNotEmpty) {
      yield Annotations(annotations, id: _ids.search());
    }
  }
}

class _Step {
  _Step(this.index, this.wire);

  final int index;
  final Map<String, dynamic> wire;
  final arguments = StringBuffer();
  String? textId;
  bool ended = false;
}

Map<String, dynamic> _object(Object? value) {
  if (value is Map) return Map<String, dynamic>.from(value);
  throw const FormatException('Expected an Interactions JSON object');
}

String _requiredString(Map<String, dynamic> object, String key) {
  final value = object[key];
  if (value is String && value.isNotEmpty) return value;
  throw FormatException('Missing Interactions field: $key');
}

void _checkError(Map<String, dynamic> payload, {Object? eventType}) {
  if (payload['error'] != null) throwIfInBandStreamError(jsonEncode(payload));
  if (eventType == 'error') {
    throw HttpException(
      'Interactions error: ${payload['message'] ?? payload['error']}',
    );
  }
}

TokenUsage? _usage(Object? value) {
  if (value is! Map) return null;
  int? count(String key) => (value[key] as num?)?.toInt();
  final output = count('total_output_tokens');
  final thinking = count('total_thought_tokens');
  return TokenUsage(
    promptTokens: count('total_input_tokens'),
    completionTokens: output == null && thinking == null
        ? null
        : (output ?? 0) + (thinking ?? 0),
    cachedTokens: count('total_cached_tokens'),
    reasoningTokens: thinking,
    totalTokens: count('total_tokens'),
  );
}
