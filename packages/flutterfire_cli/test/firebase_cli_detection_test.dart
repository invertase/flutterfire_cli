import 'dart:io';

import 'package:flutterfire_cli/src/common/strings.dart';
import 'package:flutterfire_cli/src/firebase.dart';
import 'package:flutterfire_cli/src/firebase_cli_probe.dart';
import 'package:path/path.dart' as path;
import 'package:test/test.dart';

void main() {
  late Directory root;

  setUp(() {
    resetFirebaseCliProbe();
    root = Directory.systemTemp.createTempSync('flutterfire_cli_firebase');
  });

  tearDown(() {
    resetFirebaseCliProbe();
    if (root.existsSync()) {
      root.deleteSync(recursive: true);
    }
  });

  test('uses an executable named firebase on PATH', () async {
    final bin = await _installCli(root, versionExit: 0);
    final probe = _recordingProbe(bin);

    expect(await _install(probe).exists(), isTrue);

    final version = probe.invocations.single;
    expect(version.arguments, ['--version']);
    expect(version.runInShell, isTrue);
    expect(version.executable, path.join(bin.path, _resolvedCliName));
    expect(version.workingDirectory, Directory.systemTemp.path);
  });

  test('reports a missing executable as the CLI not being installed', () async {
    final probe = FirebaseCliProbe(
      pathVariable: '',
      runProcess: (
        executable,
        arguments, {
        workingDirectory,
        environment,
        runInShell = false,
      }) async {
        return ProcessResult(0, 1, '', "'firebase' is not recognized");
      },
    );
    firebaseCliProbe = probe;

    expect(await exists(), isFalse);
    expect(
      runFirebaseCommand(['projects:list']),
      throwsA(
        isA<FirebaseCommandException>()
            .having((error) => error.command, 'command', '--version')
            .having((error) => error.error, 'error', logMissingFirebaseCli),
      ),
    );
  });

  test('prefers a Windows shim over the extensionless npm script', () {
    const npmBin = r'C:\Users\A User\AppData\Roaming\npm';
    final asked = <String>[];

    final resolved = resolveFirebaseExecutable(
      pathVariable: npmBin,
      windows: true,
      fileExists: (candidate) {
        asked.add(candidate);
        return candidate.endsWith(r'\firebase') ||
            candidate.endsWith(r'\firebase.cmd');
      },
    );

    expect(resolved, r'C:\Users\A User\AppData\Roaming\npm\firebase.cmd');
    expect(
      asked.where((candidate) => candidate.endsWith(r'\firebase')),
      isEmpty,
    );
  });

  test('keeps the extensionless executable on Unix', () {
    final resolved = resolveFirebaseExecutable(
      pathVariable: '/usr/local/bin:/opt/homebrew/bin',
      windows: false,
      fileExists: (candidate) => candidate == '/opt/homebrew/bin/firebase',
    );

    expect(resolved, '/opt/homebrew/bin/firebase');
  });

  test('runs a CLI whose directory name contains spaces', () async {
    final bin = Directory(path.join(root.path, 'dir with spaces'))
      ..createSync();
    await _writeCli(bin, versionExit: 0);
    firebaseCliProbe = FirebaseCliProbe(pathVariable: bin.path);

    expect(await exists(), isTrue);
    final result = await runFirebaseCommand(['projects:list']);
    expect(result['status'], 'success');
  });

  test('surfaces a nonzero firebase --version instead of "not installed"',
      () async {
    final bin = await _installCli(
      root,
      versionExit: 1,
      versionStderr: 'node: not found',
    );
    firebaseCliProbe = FirebaseCliProbe(pathVariable: bin.path);

    expect(await exists(), isFalse);
    expect(
      runFirebaseCommand(['apps:sdkconfig', 'WEB', '1:app']),
      throwsA(
        isA<FirebaseCommandException>().having(
          (error) => error.error,
          'error',
          contains('node: not found'),
        ),
      ),
    );
  });

  test('treats a process exception as a missing CLI', () async {
    final bin = await _installCli(root, versionExit: 0);
    firebaseCliProbe = FirebaseCliProbe(
      pathVariable: bin.path,
      runProcess: (
        executable,
        arguments, {
        workingDirectory,
        environment,
        runInShell = false,
      }) {
        throw ProcessException(executable, arguments, 'failed to start');
      },
    );

    expect(await exists(), isFalse);
    expect(
      runFirebaseCommand(['projects:list']),
      throwsA(
        isA<FirebaseCommandException>().having(
          (error) => error.error,
          'error',
          logMissingFirebaseCli,
        ),
      ),
    );
  });

  test('probes once and then reuses the result', () async {
    final bin = await _installCli(root, versionExit: 0);
    final probe = _recordingProbe(bin);
    firebaseCliProbe = probe;

    expect(await exists(), isTrue);
    expect(await exists(), isTrue);
    await runFirebaseCommand(['projects:list']);
    await runFirebaseCommand(['apps:list']);

    final versionProbes = probe.invocations
        .where((call) => call.arguments.contains('--version'))
        .toList();
    expect(versionProbes, hasLength(1));
    expect(
      probe.invocations.map((call) => call.executable).toSet(),
      {path.join(bin.path, _resolvedCliName)},
    );
  });

  test('quoted PATH entries with spaces still resolve', () {
    final resolved = resolveFirebaseExecutable(
      pathVariable: r';"C:\Program Files\nodejs";;',
      windows: true,
      fileExists: (candidate) =>
          candidate == r'C:\Program Files\nodejs\firebase.cmd',
    );

    expect(resolved, r'C:\Program Files\nodejs\firebase.cmd');
  });

  test('launches a PowerShell shim through powershell.exe', () async {
    String? executable;
    List<String>? arguments;
    firebaseCliProbe = FirebaseCliProbe(
      pathVariable: r'C:\npm',
      windows: true,
      fileExists: (candidate) => candidate.endsWith(r'\firebase.ps1'),
      runProcess: (
        exe,
        args, {
        workingDirectory,
        environment,
        runInShell = false,
      }) async {
        executable = exe;
        arguments = args;
        return ProcessResult(0, 0, '15.36.0', '');
      },
    );

    expect(await exists(), isTrue);
    expect(executable, 'powershell.exe');
    expect(arguments, [
      '-NoProfile',
      '-NonInteractive',
      '-ExecutionPolicy',
      'Bypass',
      '-File',
      r'C:\npm\firebase.ps1',
      '--version',
    ]);
    expect(firebaseCliProbe.executable, r'C:\npm\firebase.ps1');
  });

  test(
    'a failing extensionless shim does not hide firebase.cmd',
    () async {
      final bin = Directory(path.join(root.path, 'npm'))..createSync();
      await File(path.join(bin.path, 'firebase')).writeAsString('''
#!/bin/sh
echo "posix shim" >&2
exit 9
''');
      await File(path.join(bin.path, 'firebase.cmd')).writeAsString('''
@echo off
echo 15.36.0
exit /b 0
''');
      firebaseCliProbe = FirebaseCliProbe(
        pathVariable: bin.path,
        windows: true,
      );

      expect(await exists(), isTrue);
      expect(
        firebaseCliProbe.executable,
        path.Context(style: path.Style.windows).join(bin.path, 'firebase.cmd'),
      );
    },
    skip: Platform.isWindows
        ? null
        : 'cmd.exe is what runs the extensionless npm shim',
  );

  test('configure and reconfigure share the detected CLI', () async {
    // Both commands reach the CLI through runFirebaseCommand().
    final bin = await _installCli(root, versionExit: 0);
    firebaseCliProbe = FirebaseCliProbe(pathVariable: bin.path);

    final listed = await runFirebaseCommand(['projects:list']);
    final apps = await runFirebaseCommand(['apps:list', 'WEB']);

    expect(listed['status'], 'success');
    expect(apps['result'], isEmpty);
  });
}

FirebaseCliProbe _install(FirebaseCliProbe probe) {
  firebaseCliProbe = probe;
  return probe;
}

_RecordingProbe _recordingProbe(Directory bin) {
  return _RecordingProbe(pathVariable: bin.path);
}

class _Invocation {
  _Invocation(
    this.executable,
    this.arguments,
    this.workingDirectory,
    this.runInShell,
  );

  final String executable;
  final List<String> arguments;
  final String? workingDirectory;
  final bool runInShell;
}

class _RecordingProbe extends FirebaseCliProbe {
  _RecordingProbe({required super.pathVariable});

  final invocations = <_Invocation>[];

  @override
  Future<ProcessResult> runProcess(
    String executable,
    List<String> arguments, {
    String? workingDirectory,
    Map<String, String>? environment,
    bool runInShell = false,
  }) async {
    invocations.add(
      _Invocation(executable, arguments, workingDirectory, runInShell),
    );
    if (arguments.contains('--version')) {
      return ProcessResult(0, 0, '15.36.0', '');
    }
    return ProcessResult(0, 0, '{"status":"success","result":[]}', '');
  }
}

Future<Directory> _installCli(
  Directory root, {
  required int versionExit,
  String versionStderr = '',
}) async {
  final bin = Directory(path.join(root.path, 'bin'))..createSync();
  await _writeCli(bin, versionExit: versionExit, versionStderr: versionStderr);
  return bin;
}

const _cliFileName = 'firebase';

String get _resolvedCliName =>
    Platform.isWindows ? 'firebase.cmd' : _cliFileName;

Future<void> _writeCli(
  Directory bin, {
  required int versionExit,
  String versionStderr = '',
}) async {
  if (Platform.isWindows) {
    final file = File(path.join(bin.path, 'firebase.cmd'));
    if (versionExit == 0) {
      await file.writeAsString('''
@echo off
if "%~1"=="--version" (
  echo 15.36.0
  exit /b 0
)
echo {"status":"success","result":[]}
exit /b 0
''');
      return;
    }
    final message = versionStderr.isEmpty ? 'firebase failed' : versionStderr;
    await file.writeAsString('''
@echo off
echo $message 1>&2
exit /b $versionExit
''');
    return;
  }

  final file = File(path.join(bin.path, _cliFileName));
  final stderrLine = versionStderr.isEmpty
      ? ''
      : "echo '${versionStderr.replaceAll("'", r"'\''")}' >&2\n";
  await file.writeAsString('''
#!/bin/sh
if [ "\$1" = "--version" ]; then
  $stderrLine  exit $versionExit
fi
printf '%s\\n' '{"status":"success","result":[]}'
exit 0
''');
  await Process.run('chmod', ['+x', file.path]);
}
