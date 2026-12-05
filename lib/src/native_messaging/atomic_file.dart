import 'dart:io';

Future<void> writeFileAtomically(File file, String contents) async {
  final scratch = await file.parent.createTemp('.native-host-write-');
  try {
    final pending = File('${scratch.path}${Platform.pathSeparator}pending');
    await pending.writeAsString(contents, flush: true);
    await pending.rename(file.path);
  } finally {
    await scratch.delete(recursive: true);
  }
}
