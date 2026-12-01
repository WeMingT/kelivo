import '../../../../models/model_spec.dart';
import '../../../../utils/multimodal_input_utils.dart';
import '../../../../../utils/sandbox_path_resolver.dart';
import '../../chat_api_helpers.dart';
import '../../native_input_attachments.dart';
import '../../request_history_context.dart';
import '../../request_image_context.dart';
import '../../tool_result_content.dart';
import '../google_gemini.dart';
import 'interactions_decoder.dart';

class InteractionsHistory {
  const InteractionsHistory({
    required this.scope,
    required this.spec,
    required this.attachments,
    required this.skipImageParsing,
  });

  final String scope;
  final ModelSpec spec;
  final NativeInputAttachments attachments;
  final bool skipImageParsing;

  Future<List<Map<String, dynamic>>> build(
    List<Map<String, dynamic>> messages,
    List<String>? userImagePaths,
  ) async {
    final steps = <Map<String, dynamic>>[];
    final lastUser = messages.lastIndexWhere(
      (message) => message['role'] == 'user',
    );
    final calls = <String, Map>{};
    final resultIds = messages
        .where((message) => message['role'] == 'tool')
        .map((message) => message['tool_call_id'])
        .toSet();

    for (final (index, message) in messages.indexed) {
      final start = steps.length;
      final role = message['role'];
      if (role == 'system') continue;
      if (role == 'tool') {
        final id = message['tool_call_id'];
        final call = calls.remove(id);
        if (id is String && call != null) {
          steps.add(
            await functionResult(
              id: id,
              name: call['name'] as String,
              text: textFromContentParts(message['content']),
              metadata: (message['metadata'] as Map?)?.cast<String, dynamic>(),
            ),
          );
        }
      } else {
        if (role == 'assistant' && message['reasoning_details'] is List) {
          for (final details
              in (message['reasoning_details'] as List).whereType<Map>()) {
            if (details['type'] != interactionsMetadataKey ||
                details['scope'] != scope ||
                details['steps'] is! List) {
              continue;
            }
            steps.addAll(
              (details['steps'] as List).whereType<Map>().map(
                Map<String, dynamic>.from,
              ),
            );
          }
        }
        final content = await _content(
          message,
          index == lastUser ? userImagePaths : null,
        );
        if (content.isNotEmpty) {
          steps.add({
            'type': role == 'assistant' ? 'model_output' : 'user_input',
            'content': content,
          });
        }
        if (role == 'assistant' && message['tool_calls'] is List) {
          for (final call in (message['tool_calls'] as List).whereType<Map>()) {
            final metadata = call['metadata'];
            final native = metadata is Map
                ? metadata[interactionsMetadataKey]
                : null;
            if (native is! Map || native['scope'] != scope) continue;
            final step = native['step'];
            if (step is! Map ||
                step['type'] != 'function_call' ||
                step['id'] is! String ||
                step['name'] is! String ||
                !resultIds.contains(call['id'])) {
              continue;
            }
            calls[call['id'] as String] = step;
            steps.add(Map<String, dynamic>.from(step));
          }
        }
      }
      RequestHistoryContext.mark(message, steps.skip(start));
    }
    return steps;
  }

  Future<Map<String, dynamic>> functionResult({
    required String id,
    required String name,
    required String text,
    Map<String, dynamic>? metadata,
  }) async {
    final result = await ToolResultContent.read(
      name,
      text,
      metadata: metadata,
      canImageInput: spec.supportsImageInput,
      toolCallId: id,
    );
    return {
      'type': 'function_result',
      'call_id': id,
      'name': name,
      'result': [
        if (result.text.isNotEmpty || result.imageUrls.isEmpty)
          {'type': 'text', 'text': result.text.isEmpty ? ' ' : result.text},
        for (final url in result.imageUrls)
          if (_image(url) case final image?) image,
      ],
    };
  }

  Future<List<Map<String, dynamic>>> _content(
    Map<String, dynamic> message,
    List<String>? userPaths,
  ) async {
    final text = extractGeminiThoughtMeta(
      textFromContentParts(message['content']),
    ).cleanedText;
    final content = <Map<String, dynamic>>[];
    if (!spec.supportsImageInput) {
      if (text.isNotEmpty) content.add({'type': 'text', 'text': text});
    } else {
      final parsed = await parseTextAndImages(
        text,
        literalText: internalLiteralText(message),
        imageReferences: internalImageReferences(message),
        allowRemoteImages: false,
        allowLocalImages: true,
        keepRemoteMarkdownText: true,
        skipImageParsing: skipImageParsing,
      );
      if (parsed.text.isNotEmpty) {
        content.add({'type': 'text', 'text': parsed.text});
      }
      final seen = <String>{};
      Future<void> addImage(String source, {String? mime}) async {
        if (!seen.add(SandboxPathResolver.dedupeKey(source))) return;
        if (RequestImageContext.isRemoteHttpUrl(source) &&
            RequestImageContext.referenceHandle(source) == null) {
          content.add({'type': 'text', 'text': '(image) $source'});
          return;
        }
        final url =
            source.startsWith('data:') ||
                RequestImageContext.referenceHandle(source) != null
            ? source
            : await tryEncodeBase64DataUrl(source, explicitMime: mime);
        if (url == null) return;
        if (_image(url) case final image?) content.add(image);
      }

      for (final image in parsed.images) {
        await addImage(image.src);
      }
      for (final ref in supplementalMediaRefs(
        internalRaw: message[multimodalInternalMediaPathsKey],
        userPaths: userPaths,
        includeUserPaths: userPaths != null,
      )) {
        final mime = mimeForInternalMediaRef(ref);
        if (mime.startsWith('image/') ||
            RequestImageContext.referenceHandle(ref.uri) != null) {
          await addImage(ref.uri, mime: mime);
        }
      }
    }
    for (final item in await attachments.build(message, userPaths: userPaths)) {
      final data = (item['inlineData'] ?? item['fileData']) as Map;
      final mime = data['mimeType'] as String;
      content.add({
        'type': isPdfMime(mime) ? 'document' : mime.split('/').first,
        'mime_type': mime,
        if (data['data'] case final String bytes) 'data': bytes,
        if (data['fileUri'] case final String uri) 'uri': uri,
      });
    }
    return content;
  }
}

Map<String, dynamic>? _image(String url) {
  if (RequestImageContext.referenceHandle(url) != null) {
    return {'type': 'image', 'uri': url};
  }
  final comma = url.indexOf(',');
  if (!url.startsWith('data:image/') || comma < 0) return null;
  return {
    'type': 'image',
    'mime_type': mimeFromDataUrl(url),
    'data': url.substring(comma + 1),
  };
}
