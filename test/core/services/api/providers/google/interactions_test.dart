import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

import 'package:Kelivo/core/providers/settings_provider.dart';
import 'package:Kelivo/core/services/api/providers/google_interactions.dart';
import 'package:Kelivo/core/services/api/stream/stream_chunk.dart';
import 'package:Kelivo/core/services/api/stream/stream_chunk_handler.dart';
import 'package:Kelivo/core/utils/provider_url.dart';
import 'package:Kelivo/features/home/services/assistant_tool_history.dart';

const _model = 'gemini-3-flash-preview';
final _provider = ProviderConfig(
  id: 'gemini-interactions-test',
  name: 'Gemini',
  enabled: true,
  apiKey: 'test-key',
  baseUrl: 'https://example.test/proxy/v1beta',
  providerType: ProviderKind.google,
  useInteractionsApi: true,
);

const _question = {'role': 'user', 'content': 'What is the temperature?'};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('provider protocol is opt-in and never overrides Vertex', () {
    expect(
      ProviderConfig.fromJson(_provider.toJson()).usesGoogleInteractions,
      isTrue,
    );
    final defaultConfig = _provider.copyWith(useInteractionsApi: false);
    expect(defaultConfig.toJson(), isNot(contains('useInteractionsApi')));
    expect(
      ProviderConfig.fromJson(defaultConfig.toJson()).usesGoogleInteractions,
      isFalse,
    );
    expect(
      resolveRequestUrl(defaultConfig, modelId: _model),
      endsWith(':streamGenerateContent'),
    );
    expect(
      resolveRequestUrl(_provider, modelId: _model, stream: false),
      'https://example.test/proxy/v1beta/interactions',
    );
    expect(
      resolveRequestUrl(_provider.copyWith(vertexAI: true), modelId: _model),
      endsWith(':streamGenerateContent'),
    );
    expect(
      normalizeBaseUrl(
        'example.test/v1beta/interactions',
        ProviderKind.google,
      ).value,
      'https://example.test/v1beta',
    );
  });

  test(
    'JSON chat uses stateless steps, image input, citations and usage',
    () async {
      final client = MockClient((request) async {
        expect(request.method, 'POST');
        expect(request.url.path, '/proxy/v1beta/interactions');
        expect(request.headers['Api-Revision'], '2026-05-20');
        expect(request.headers['x-goog-api-key'], 'test-key');
        final body = jsonDecode(request.body) as Map;
        expect(body, containsPair('model', _model));
        expect(body, containsPair('store', false));
        expect(body, containsPair('stream', false));
        expect(body, containsPair('system_instruction', 'Be concise.'));
        expect(
          body['generation_config'],
          containsPair('max_output_tokens', 32),
        );
        expect(body, isNot(contains('previous_interaction_id')));
        expect(body, isNot(contains('background')));
        expect(body['input'], [
          {
            'type': 'user_input',
            'content': [
              {'type': 'text', 'text': 'Describe the image.'},
              {'type': 'image', 'mime_type': 'image/png', 'data': 'aGVsbG8='},
            ],
          },
        ]);
        return http.Response(
          jsonEncode({
            'id': 'int-json',
            'status': 'completed',
            'steps': [
              {
                'type': 'model_output',
                'content': [
                  {
                    'type': 'text',
                    'text': 'A description.',
                    'annotations': [
                      {
                        'type': 'url_citation',
                        'url': 'https://example.test/source',
                      },
                    ],
                  },
                ],
              },
            ],
            'usage': {
              'total_input_tokens': 10,
              'total_output_tokens': 4,
              'total_thought_tokens': 3,
              'total_tokens': 17,
            },
          }),
          200,
        );
      });
      final chunks = await sendGoogleInteractionsStream(
        client,
        _provider,
        _model,
        const [
          {'role': 'system', 'content': 'Be concise.'},
          {'role': 'user', 'content': 'Describe the image.'},
        ],
        stream: false,
        maxTokens: 32,
        userImagePaths: const ['data:image/png;base64,aGVsbG8='],
        extraBody: const {
          'store': true,
          'previous_interaction_id': 'foreign',
          'background': true,
        },
      ).toList();
      expect(chunks.whereType<TextDelta>().single.text, 'A description.');
      expect(
        chunks.whereType<Annotations>().single.annotations.single,
        isA<UrlCitationAnnotation>().having(
          (item) => item.url,
          'url',
          'https://example.test/source',
        ),
      );
      expect(chunks.whereType<Usage>().single.usage.completionTokens, 7);
      expect(chunks.whereType<Finish>().single.responseId, 'int-json');
    },
  );

  test(
    'tool batches retain opaque signatures in live and reloaded history',
    () async {
      const toolSteps = [
        {
          'type': 'function_call',
          'id': 'fc-one',
          'name': 'weather',
          'arguments': {'city': 'Paris'},
          'signature': 'signature-one',
        },
        {
          'type': 'function_call',
          'id': 'fc-two',
          'name': 'weather',
          'arguments': {'city': 'Rome'},
        },
      ];
      const thought = {
        'type': 'thought',
        'signature': 'thought-one',
        'summary': [
          {'type': 'text', 'text': 'Check both cities.'},
        ],
      };
      final expected = [
        _userStep(_question['content']!),
        thought,
        ...toolSteps,
        _result('fc-one', 'Paris result'),
        _result('fc-two', 'Rome result'),
      ];
      var requests = 0;
      final client = MockClient((request) async {
        final body = jsonDecode(request.body) as Map;
        expect(body['store'], false);
        expect(body['stream'], true);
        requests++;
        if (requests == 1) {
          expect(body['input'], [_userStep(_question['content']!)]);
          expect(body['tools'], [containsPair('name', 'weather')]);
          return _sse([
            {
              'event_type': 'step.start',
              'index': 0,
              'step': {'type': 'thought'},
            },
            {
              'event_type': 'step.delta',
              'index': 0,
              'delta': {
                'type': 'thought_summary',
                'content': {'type': 'text', 'text': 'Check both cities.'},
              },
            },
            {
              'event_type': 'step.delta',
              'index': 0,
              'delta': {
                'type': 'thought_signature',
                'signature': 'thought-one',
              },
            },
            {'event_type': 'step.stop', 'index': 0},
            {
              'event_type': 'step.start',
              'index': 1,
              'step': {...toolSteps[0], 'arguments': {}},
            },
            {
              'event_type': 'step.delta',
              'index': 1,
              'delta': {'type': 'arguments_delta', 'arguments': '{"city":'},
            },
            {
              'event_type': 'step.delta',
              'index': 1,
              'delta': {'type': 'arguments_delta', 'arguments': '"Paris"}'},
            },
            {'event_type': 'step.stop', 'index': 1},
            {'event_type': 'step.start', 'index': 2, 'step': toolSteps[1]},
            {'event_type': 'step.stop', 'index': 2},
            _completed(status: 'requires_action'),
          ]);
        }
        if (requests == 2) {
          expect(body['input'], expected);
        } else {
          expect(body['input'], [
            ...expected,
            {
              'type': 'model_output',
              'content': [
                {'type': 'text', 'text': 'Paris and Rome.'},
              ],
            },
            _userStep('Thanks'),
          ]);
        }
        return _sse([
          {'event_type': 'unrecognized.event'},
          {
            'event_type': 'step.start',
            'index': 0,
            'step': {'type': 'model_output'},
          },
          {
            'event_type': 'step.delta',
            'index': 0,
            'delta': {'type': 'text', 'text': 'Paris and Rome.'},
          },
          {'event_type': 'step.stop', 'index': 0},
          _completed(),
        ]);
      });
      final handler = StreamChunkHandler();
      final handled = <String>[];
      await for (final chunk in sendGoogleInteractionsStream(
        client,
        _provider,
        _model,
        const [_question],
        tools: const [
          {
            'type': 'function',
            'function': {'name': 'weather'},
          },
        ],
        onToolCall: (name, arguments, {toolCallId}) async {
          expect(name, 'weather');
          handled.add(toolCallId!);
          return '${arguments['city']} result';
        },
      )) {
        handler.handle(chunk);
      }
      expect(handled, ['fc-one', 'fc-two']);
      final restored = buildAssistantToolHistory(handler.parts);
      await sendGoogleInteractionsStream(client, _provider, _model, [
        _question,
        ...restored.messages,
        {'role': 'assistant', 'content': restored.content},
        {'role': 'user', 'content': 'Thanks'},
      ]).drain<void>();
      expect(requests, 3);
    },
  );

  test(
    'provider errors and truncated SSE are not reported as complete',
    () async {
      final client = MockClient(
        (_) async => _sse(const [
          {
            'event_type': 'error',
            'error': {'message': 'quota exceeded', 'code': 429},
          },
        ]),
      );
      await expectLater(
        sendGoogleInteractionsStream(client, _provider, _model, const [
          _question,
        ]),
        emitsError(
          predicate((error) => error.toString().contains('quota exceeded')),
        ),
      );
      final truncated = MockClient(
        (_) async => _sse(const [
          {
            'event_type': 'step.start',
            'index': 0,
            'step': {'type': 'model_output'},
          },
        ]),
      );
      await expectLater(
        sendGoogleInteractionsStream(truncated, _provider, _model, const [
          _question,
        ]),
        emitsError(
          predicate((error) => error.toString().contains('before completion')),
        ),
      );
    },
  );
}

Map<String, Object> _userStep(String text) => {
  'type': 'user_input',
  'content': [
    {'type': 'text', 'text': text},
  ],
};

Map<String, Object> _result(String id, String text) => {
  'type': 'function_result',
  'call_id': id,
  'name': 'weather',
  'result': [
    {'type': 'text', 'text': text},
  ],
};

Map<String, Object> _completed({String status = 'completed'}) => {
  'event_type': 'interaction.completed',
  'interaction': {'status': status, 'id': 'int-stream'},
};

http.Response _sse(List<Map<String, dynamic>> frames) => http.Response(
  frames.map((frame) => 'data: ${jsonEncode(frame)}\n\n').join(),
  200,
  headers: {'Content-Type': 'text/event-stream'},
);
