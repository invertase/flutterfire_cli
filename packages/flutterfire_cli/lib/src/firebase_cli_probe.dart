/*
 * Copyright (c) 2016-present Invertase Limited & Contributors
 *
 * Licensed under the Apache License, Version 2.0 (the "License");
 * you may not use this library except in compliance with the License.
 * You may obtain a copy of the License at
 *
 *   http://www.apache.org/licenses/LICENSE-2.0
 *
 * Unless required by applicable law or agreed to in writing, software
 * distributed under the License is distributed on an "AS IS" BASIS,
 * WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
 * See the License for the specific language governing permissions and
 * limitations under the License.
 *
 */

import 'dart:io';

import 'package:path/path.dart' as path;

import 'common/strings.dart';

/// Runs a process. Tests pass their own so they can see the exact invocation
/// without depending on a Firebase install.
typedef FirebaseProcessRunner = Future<ProcessResult> Function(
  String executable,
  List<String> arguments, {
  String? workingDirectory,
  Map<String, String>? environment,
  bool runInShell,
});

/// Shared by `flutterfire configure` and `flutterfire reconfigure`.
FirebaseCliProbe firebaseCliProbe = FirebaseCliProbe();

void resetFirebaseCliProbe() {
  firebaseCliProbe = FirebaseCliProbe();
}

/// npm on Windows writes three shims next to each other: an extensionless
/// `firebase` file that is a `#!/bin/sh` script, `firebase.cmd`, and
/// `firebase.ps1`. `Process.run` with `runInShell` goes through `cmd.exe`,
/// and cmd executes that extensionless file before it tries `firebase.cmd`.
/// The shell script is not a Windows program, so cmd exits non-zero and
/// FlutterFire reports that the CLI is not installed. PowerShell runs
/// `firebase.ps1`, so the same `firebase --version` succeeds there.
///
/// Walk PATH ourselves and take `.exe`, `.bat`, `.cmd`, or `.ps1`. Leave
/// the extensionless file for Unix, where it is the real script.
String? resolveFirebaseExecutable({
  required String pathVariable,
  required bool windows,
  bool Function(String candidate)? fileExists,
}) {
  final context = path.Context(
    style: windows ? path.Style.windows : path.Style.posix,
  );
  final exists = fileExists ??
      (String candidate) => _canExecute(candidate, windows: windows);
  final separator = windows ? ';' : ':';
  // PATHEXT order, then the PowerShell shim npm writes, which cmd does not
  // search for on its own.
  final extensions =
      windows ? const ['.exe', '.bat', '.cmd', '.ps1'] : const [''];

  for (final entry in pathVariable.split(separator)) {
    final directory = _unwrapPathEntry(entry);
    if (directory.isEmpty) continue;

    for (final extension in extensions) {
      final candidate = context.join(directory, 'firebase$extension');
      if (exists(candidate)) return candidate;
    }
  }

  return null;
}

String _unwrapPathEntry(String entry) {
  final trimmed = entry.trim();
  if (trimmed.length >= 2 && trimmed.startsWith('"') && trimmed.endsWith('"')) {
    return trimmed.substring(1, trimmed.length - 1);
  }
  return trimmed;
}

bool _canExecute(String candidate, {required bool windows}) {
  try {
    final type = FileSystemEntity.typeSync(candidate);
    if (type != FileSystemEntityType.file) return false;
    if (windows) return true;

    final mode = File(candidate).statSync().mode;
    // Any execute bit. A non-executable file named `firebase` on PATH should
    // not count as the CLI.
    return mode & 0x49 != 0;
  } on FileSystemException {
    return false;
  }
}

String _platformPath() {
  final env = Platform.environment;
  if (Platform.isWindows) {
    return env['Path'] ?? env['PATH'] ?? '';
  }
  return env['PATH'] ?? '';
}

class FirebaseCliProbe {
  FirebaseCliProbe({
    FirebaseProcessRunner? runProcess,
    this.pathVariable,
    this.windows,
    this.fileExists,
  }) : _runProcess = runProcess;

  final FirebaseProcessRunner? _runProcess;
  final String? pathVariable;
  final bool? windows;
  final bool Function(String candidate)? fileExists;

  Future<bool>? _pending;
  String? executable;
  String? failure;

  bool get _windows => windows ?? Platform.isWindows;

  Future<bool> exists() => _pending ??= _detect();

  Future<ProcessResult> runFirebase(
    List<String> arguments, {
    String? workingDirectory,
    Map<String, String>? environment,
  }) {
    final cli = executable;
    if (cli == null) {
      throw StateError('Firebase CLI has not been detected.');
    }
    return runProcess(
      _launchExecutable(cli),
      _launchArguments(cli, arguments),
      workingDirectory: workingDirectory,
      environment: environment,
      runInShell: true,
    );
  }

  Future<ProcessResult> runProcess(
    String executable,
    List<String> arguments, {
    String? workingDirectory,
    Map<String, String>? environment,
    bool runInShell = false,
  }) {
    final runner = _runProcess ?? Process.run;
    return runner(
      executable,
      arguments,
      workingDirectory: workingDirectory,
      environment: environment,
      runInShell: runInShell,
    );
  }

  Future<bool> _detect() async {
    final resolved = resolveFirebaseExecutable(
      pathVariable: pathVariable ?? _platformPath(),
      windows: _windows,
      fileExists: fileExists,
    );
    final command = resolved ?? 'firebase';

    ProcessResult result;
    try {
      result = await runProcess(
        _launchExecutable(command),
        _launchArguments(command, const ['--version']),
        // cmd.exe searches the working directory before PATH. A project
        // file named `firebase` would hide the CLI, and `--version` does
        // not need the project.
        workingDirectory: Directory.systemTemp.path,
        runInShell: true,
      );
    } on ProcessException {
      failure = logMissingFirebaseCli;
      return false;
    }

    if (result.exitCode == 0) {
      executable = command;
      return true;
    }

    failure = resolved == null ? logMissingFirebaseCli : _failureText(result);
    return false;
  }

  String _launchExecutable(String cli) {
    if (_windows && cli.toLowerCase().endsWith('.ps1')) {
      return 'powershell.exe';
    }
    return cli;
  }

  List<String> _launchArguments(String cli, List<String> arguments) {
    if (_windows && cli.toLowerCase().endsWith('.ps1')) {
      return [
        '-NoProfile',
        '-NonInteractive',
        '-ExecutionPolicy',
        'Bypass',
        '-File',
        cli,
        ...arguments,
      ];
    }
    return arguments;
  }

  String _failureText(ProcessResult result) {
    final stderrText = result.stderr.toString().trim();
    if (stderrText.isNotEmpty) return stderrText;
    final stdoutText = result.stdout.toString().trim();
    if (stdoutText.isNotEmpty) return stdoutText;
    return 'firebase --version exited with code ${result.exitCode}.';
  }
}
