import 'dart:ffi';
import 'dart:io';

Future<void> main(List<String> args) async {
  String? appId;
  String? outputPath;
  String? arch;
  String? macosAppGroupKey;
  String? macosSandboxKey;

  for (var i = 0; i < args.length; i++) {
    final arg = args[i];
    if (arg.startsWith('--app-id=')) {
      appId = arg.substring('--app-id='.length);
    } else if (arg == '--app-id' && i + 1 < args.length) {
      appId = args[++i];
    } else if (arg.startsWith('--output=')) {
      outputPath = arg.substring('--output='.length);
    } else if (arg == '--output' && i + 1 < args.length) {
      outputPath = args[++i];
    } else if (arg.startsWith('--arch=')) {
      arch = arg.substring('--arch='.length);
    } else if (arg == '--arch' && i + 1 < args.length) {
      arch = args[++i];
    } else if (arg.startsWith('--macos-app-group-key=')) {
      macosAppGroupKey = arg.substring('--macos-app-group-key='.length);
    } else if (arg == '--macos-app-group-key' && i + 1 < args.length) {
      macosAppGroupKey = args[++i];
    } else if (arg.startsWith('--macos-sandbox-key=')) {
      macosSandboxKey = arg.substring('--macos-sandbox-key='.length);
    } else if (arg == '--macos-sandbox-key' && i + 1 < args.length) {
      macosSandboxKey = args[++i];
    } else {
      stderr.writeln('Unknown argument: $arg');
      exitCode = 64;
      return;
    }
  }

  if (appId == null || appId.trim().isEmpty || outputPath == null || outputPath.trim().isEmpty) {
    stderr.writeln(
      'Usage: dart tool/build_native_host.dart --app-id=<id> --output=<path> '
      '[--arch=arm64|x64|universal] [--macos-app-group-key=<key>] [--macos-sandbox-key=<key>]',
    );
    exitCode = 64;
    return;
  }

  final normalizedAppId = appId.trim();
  if (!RegExp(r'^[a-zA-Z0-9._-]+$').hasMatch(normalizedAppId)) {
    stderr.writeln('Invalid --app-id: $normalizedAppId');
    exitCode = 64;
    return;
  }

  final keyPattern = RegExp(r'^[a-zA-Z0-9._-]+$');
  final normalizedGroupKey = macosAppGroupKey?.trim();
  if (normalizedGroupKey != null &&
      normalizedGroupKey.isNotEmpty &&
      !keyPattern.hasMatch(normalizedGroupKey)) {
    stderr.writeln('Invalid --macos-app-group-key: $normalizedGroupKey');
    exitCode = 64;
    return;
  }
  final normalizedSandboxKey = macosSandboxKey?.trim();
  if (normalizedSandboxKey != null &&
      normalizedSandboxKey.isNotEmpty &&
      !keyPattern.hasMatch(normalizedSandboxKey)) {
    stderr.writeln('Invalid --macos-sandbox-key: $normalizedSandboxKey');
    exitCode = 64;
    return;
  }

  final packageRoot = Directory.fromUri(Platform.script.resolve('..')).absolute.path;
  final sourceFile = File('$packageRoot/native/native_host.cpp');
  if (!sourceFile.existsSync()) {
    stderr.writeln('Missing native source: ${sourceFile.path}');
    exitCode = 1;
    return;
  }

  final outputFile = File(outputPath.trim()).absolute;
  await outputFile.parent.create(recursive: true);

  final resolvedArch = arch?.trim().isNotEmpty == true ? arch!.trim() : _currentArch();

  if (Platform.isMacOS) {
    await _buildMacOS(
      sourceFile: sourceFile,
      outputFile: outputFile,
      appId: normalizedAppId,
      arch: resolvedArch,
      macosAppGroupKey: normalizedGroupKey,
      macosSandboxKey: normalizedSandboxKey,
    );
    return;
  }

  if (Platform.isWindows) {
    await _buildWindows(
      packageRoot: packageRoot,
      sourceFile: sourceFile,
      outputFile: outputFile,
      appId: normalizedAppId,
      arch: resolvedArch,
    );
    return;
  }

  await _buildLinux(
    sourceFile: sourceFile,
    outputFile: outputFile,
    appId: normalizedAppId,
  );
}

String _currentArch() {
  return switch (Abi.current()) {
    Abi.macosArm64 || Abi.windowsArm64 || Abi.linuxArm64 => 'arm64',
    Abi.macosX64 || Abi.windowsX64 || Abi.linuxX64 => 'x64',
    _ => 'x64',
  };
}

String _macArchFlag(String arch) {
  return switch (arch.toLowerCase()) {
    'arm64' => 'arm64',
    'x64' || 'x86_64' => 'x86_64',
    _ => throw ArgumentError.value(arch, 'arch', 'Unsupported macOS architecture'),
  };
}

Future<void> _buildMacOS({
  required File sourceFile,
  required File outputFile,
  required String appId,
  required String arch,
  String? macosAppGroupKey,
  String? macosSandboxKey,
}) async {
  final tempDir = await outputFile.parent.createTemp('.native-host-build-');
  try {
    final stagedOutput = File('${tempDir.path}/native-host');
    final defines = <String>[
      '-DLOCAL_APP_BRIDGE_APP_ID="$appId"',
      if (macosAppGroupKey != null && macosAppGroupKey.isNotEmpty)
        '-DLOCAL_APP_BRIDGE_MACOS_APP_GROUP_INFO_KEY="$macosAppGroupKey"',
      if (macosSandboxKey != null && macosSandboxKey.isNotEmpty)
        '-DLOCAL_APP_BRIDGE_MACOS_SANDBOX_INFO_KEY="$macosSandboxKey"',
    ];
    List<String> clangArgs(String macArch, String out) => [
          '-x',
          'objective-c++',
          '-std=c++17',
          '-O2',
          '-Wall',
          '-Wextra',
          '-arch',
          macArch,
          '-pthread',
          '-framework',
          'Foundation',
          ...defines,
          sourceFile.path,
          '-o',
          out,
        ];

    if (arch == 'universal') {
      final armOut = '${tempDir.path}/native-host-arm64';
      final x64Out = '${tempDir.path}/native-host-x86_64';
      await _runOrThrow('clang++', clangArgs('arm64', armOut));
      await _runOrThrow('clang++', clangArgs('x86_64', x64Out));
      await _runOrThrow('lipo', ['-create', armOut, x64Out, '-output', stagedOutput.path]);
    } else {
      await _runOrThrow('clang++', clangArgs(_macArchFlag(arch), stagedOutput.path));
    }

    await _runOrThrow('strip', ['-x', stagedOutput.path]);
    await _runOrThrow('chmod', ['755', stagedOutput.path]);
    await stagedOutput.rename(outputFile.path);
  } finally {
    if (await tempDir.exists()) {
      await tempDir.delete(recursive: true);
    }
  }
}

Future<void> _buildWindows({
  required String packageRoot,
  required File sourceFile,
  required File outputFile,
  required String appId,
  required String arch,
}) async {
  final tempDir = await outputFile.parent.createTemp('.native-host-win-');
  try {
    final buildDir = '${tempDir.path}\\build';
    final cmakeArch = arch == 'arm64' ? 'ARM64' : 'x64';
    final cmakeResult = await Process.run('cmake', [
      '-S',
      '$packageRoot\\native',
      '-B',
      buildDir,
      '-A',
      cmakeArch,
      '-DLOCAL_APP_BRIDGE_APP_ID=$appId',
      '-DLOCAL_APP_BRIDGE_NATIVE_HOST_NAME=native-host',
    ]);
    if (cmakeResult.exitCode == 0) {
      await _runOrThrow('cmake', [
        '--build',
        buildDir,
        '--config',
        'Release',
        '--target',
        'native-host',
      ]);
      final built = File('$buildDir\\Release\\native-host.exe');
      if (!built.existsSync()) {
        throw StateError('CMake build succeeded without producing ${built.path}');
      }
      if (outputFile.existsSync()) {
        await outputFile.delete();
      }
      await built.copy(outputFile.path);
      return;
    }

    // Fallback to clang++ when MSVC/CMake generator is unavailable.
    await _runOrThrow('clang++', [
      '-std=c++17',
      '-O2',
      '-DUNICODE',
      '-D_UNICODE',
      '-DLOCAL_APP_BRIDGE_APP_ID="$appId"',
      sourceFile.path,
      '-lws2_32',
      '-ladvapi32',
      '-o',
      outputFile.path,
    ]);
  } finally {
    if (await tempDir.exists()) {
      await tempDir.delete(recursive: true);
    }
  }
}

Future<void> _buildLinux({
  required File sourceFile,
  required File outputFile,
  required String appId,
}) async {
  await _runOrThrow('c++', [
    '-std=c++17',
    '-O2',
    '-Wall',
    '-Wextra',
    '-pthread',
    '-DLOCAL_APP_BRIDGE_APP_ID="$appId"',
    sourceFile.path,
    '-o',
    outputFile.path,
  ]);
  await _runOrThrow('chmod', ['755', outputFile.path]);
}

Future<void> _runOrThrow(String executable, List<String> arguments) async {
  final result = await Process.run(executable, arguments);
  if (result.exitCode != 0) {
    throw ProcessException(
      executable,
      arguments,
      '${result.stdout}\n${result.stderr}'.trim(),
      result.exitCode,
    );
  }
}
