import 'dart:io';

import 'package:flutter/services.dart';

import 'ai/api.dart';

String sizeText(int bytes) => bytes > 1 << 20 ? '${(bytes / (1 << 20)).toStringAsFixed(1)} MB' : '${(bytes / 1024).ceil()} KB';

/// What can be sent, by file extension: photos, PDFs and text.
String? mimeFor(String name) => switch (name.split('.').last.toLowerCase()) {
      'png' => 'image/png',
      'jpg' || 'jpeg' => 'image/jpeg',
      'webp' => 'image/webp',
      'gif' => 'image/gif',
      'pdf' => 'application/pdf',
      'txt' || 'md' || 'csv' => 'text/plain',
      _ => null,
    };

/// A file ready to send, or an error a person can act on. Photos over 5 MB are past what Claude takes.
Picked fileFrom(String name, String mime, Uint8List bytes) {
  final photo = mime.startsWith('image/');
  if (bytes.length > (photo ? 5 : 10) << 20) throw FileSystemException('$name is too big to send (over ${photo ? 5 : 10} MB)');
  final kind = photo ? 'Photo' : mime == 'application/pdf' ? 'PDF' : 'Text';
  return Picked(name, '$kind, ${sizeText(bytes.length)}', mime, bytes, photo: photo);
}

/// A photo the keyboard put in (Gboard's clipboard, stickers), if it's one that can be sent.
Picked? insertedFile(KeyboardInsertedContent c) {
  final data = c.data;
  if (data == null || !c.mimeType.startsWith('image/') || mimeFor('x.${c.mimeType.split('/').last}') == null) return null;
  return fileFrom('pasted.${c.mimeType.split('/').last}', c.mimeType, data);
}

/// Photos or files copied on this PC (a screenshot, files copied in the file manager); empty when it's text.
/// Flutter's clipboard only does text, so this asks wl-paste (Wayland) or xclip (X11).
Future<List<Picked>> clipboardFiles() async {
  if (!Platform.isLinux) return const [];
  final wayland = Platform.environment['WAYLAND_DISPLAY'] != null;
  Future<ProcessResult?> get(String type, {bool text = true}) async {
    try {
      final r = await Process.run(
        wayland ? 'wl-paste' : 'xclip',
        wayland ? [if (type == 'TARGETS') '--list-types' else ...['--no-newline', '--type', type]] : ['-selection', 'clipboard', '-t', type, '-o'],
        stdoutEncoding: text ? systemEncoding : null,
      );
      return r.exitCode == 0 ? r : null;
    } on ProcessException {
      return null; // not installed: plain text paste still works
    }
  }

  final types = '${(await get('TARGETS'))?.stdout ?? ''}'.split('\n').map((t) => t.trim()).toSet();
  if (types.contains('text/uri-list')) {
    final uris = '${(await get('text/uri-list'))?.stdout ?? ''}'.split(RegExp(r'\r?\n')).where((l) => l.startsWith('file://'));
    return [
      for (final u in uris)
        if (mimeFor(u) case final mime?) fileFrom(Uri.parse(u).pathSegments.last, mime, await File.fromUri(Uri.parse(u)).readAsBytes()),
    ];
  }
  for (final mime in ['image/png', 'image/jpeg', 'image/webp', 'image/gif']) {
    if (!types.contains(mime)) continue;
    final out = (await get(mime, text: false))?.stdout;
    if (out is List<int> && out.isNotEmpty) return [fileFrom('pasted.${mime.split('/').last}', mime, Uint8List.fromList(out))];
  }
  return const [];
}
