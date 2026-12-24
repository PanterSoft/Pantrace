import 'dart:convert';
import 'dart:ffi' show Abi;
import 'dart:io';

import 'package:flutter/foundation.dart' show visibleForTesting;

/// Injected at build time: `--dart-define=APP_VERSION=1.2.3` (see Makefile / CI).
const appVersion = String.fromEnvironment('APP_VERSION', defaultValue: '0.0.0');

const _repo = 'PanterSoft/Pantrace';
const releasesUrl = 'https://github.com/$_repo/releases/latest';

/// Where GitHub lives; a test points these at a local server.
@visibleForTesting
var apiBase = 'https://api.github.com';
@visibleForTesting
var downloadBase = 'https://github.com';

/// Tag of a newer GitHub release, or null when up to date.
/// Throws when the check could not run (offline, rate-limited, private repo),
/// so a user-triggered check can say so instead of claiming "up to date".
Future<String?> checkForUpdate({String repo = _repo}) async {
  final client = HttpClient()
    ..connectionTimeout = const Duration(seconds: 5)
    ..userAgent = 'Pantrace/$appVersion'; // GitHub 403s an empty User-Agent
  try {
    final url = '$apiBase/repos/$repo/releases/latest';
    final res = await (await client.getUrl(Uri.parse(url))).close();
    if (res.statusCode != 200) {
      await res.drain<void>();
      throw HttpException('GitHub returned ${res.statusCode}', uri: Uri.parse(url));
    }
    final tag = jsonDecode(await res.transform(utf8.decoder).join())['tag_name'] as String;
    return isNewer(tag, appVersion) ? tag : null;
  } finally {
    client.close();
  }
}

/// True if [a] is a higher `[v]MAJOR.MINOR.PATCH` than [b].
bool isNewer(String a, String b) {
  List<int> parse(String v) =>
      v.replaceFirst('v', '').split('.').map((s) => int.tryParse(s) ?? 0).toList();
  final x = parse(a), y = parse(b);
  for (var i = 0; i < 3; i++) {
    final d = (i < x.length ? x[i] : 0) - (i < y.length ? y[i] : 0);
    if (d != 0) return d > 0;
  }
  return false;
}

/// The OS we are installing on; a test sets it to exercise the other branches.
@visibleForTesting
var os = Platform.operatingSystem;

/// How a detached command is started; a test records the call instead.
@visibleForTesting
Future<ProcessResult> Function(String, List<String>) launch =
    (cmd, args) => Process.run(cmd, args);

/// Open the releases page in the system browser.
void openReleasePage() => launch(
      os == 'windows' ? 'cmd' : os == 'macos' ? 'open' : 'xdg-open',
      [if (os == 'windows') ...['/c', 'start', ''], releasesUrl],
    );

// --- installing ---------------------------------------------------------

/// CPU architecture as the release assets name it; a test sets it.
@visibleForTesting
var arch = archOf(Abi.current());

@visibleForTesting
String archOf(Abi abi) => switch (abi) {
      Abi.windowsArm64 || Abi.linuxArm64 || Abi.macosArm64 => 'arm64',
      _ => 'x64',
    };

/// Release asset this platform can install unattended, or null when it has no
/// such path (Linux: the .deb needs root, so the browser takes over). The
/// macOS build is universal, so it has no architecture in its name.
String? get _assetName => os == 'windows'
    ? 'Pantrace-windows-$arch-setup.exe'
    : os == 'macos'
        ? 'Pantrace-macos.dmg'
        : null;

bool get canSelfInstall => _assetName != null;

String assetUrl(String tag, {String repo = _repo}) =>
    '$downloadBase/$repo/releases/download/$tag/$_assetName';

/// Download the [tag] release and hand it to the OS installer, then quit so the
/// files being replaced are not in use. Never returns on success. Throws
/// otherwise, leaving the running install untouched. [beforeExit] runs once the
/// download is complete and verified, to finish what must not be cut off.
Future<Never> downloadAndInstall(String tag,
    {void Function(double)? onProgress,
    Future<void> Function()? beforeExit,
    String repo = _repo}) async {
  final file = File('${Directory.systemTemp.path}/$_assetName');
  await download(assetUrl(tag, repo: repo), file, onProgress);
  await verify(file, tag, repo: repo);
  // coverage:ignore-start replaces the running app and exits the process
  await beforeExit?.call();
  if (Platform.isWindows) {
    // Inno Setup: silent; /RESTARTAPPLICATIONS makes installer.iss start the
    // new version when it is done.
    await Process.start(file.path,
        ['/SILENT', '/CLOSEAPPLICATIONS', '/RESTARTAPPLICATIONS', '/NORESTART'],
        mode: ProcessStartMode.detached);
  } else {
    // ponytail: a detached shell swaps the bundle once we are gone — the
    // signed-and-notarised route is Sparkle, which needs signing infra we lack.
    final app = File(Platform.resolvedExecutable).parent.parent.parent.path;
    await Process.start(
        '/bin/sh',
        [
          '-c',
          'sleep 2; ${swapScript(file.path, app)}'
        ],
        mode: ProcessStartMode.detached);
  }
  exit(0);
  // coverage:ignore-end
}

/// Throws unless [file] is what the SHA256SUMS of the [tag] release lists for
/// this platform's asset; a file that is not is deleted.
@visibleForTesting
Future<void> verify(File file, String tag, {String repo = _repo}) async {
  final sums = File('${file.path}.sha256');
  await download('$downloadBase/$repo/releases/download/$tag/SHA256SUMS', sums, null);
  final listed = RegExp('^([0-9a-f]{64}) [ *]${RegExp.escape(_assetName!)}\$', multiLine: true)
      .firstMatch(sums.readAsStringSync())
      ?.group(1);
  sums.deleteSync();
  if (listed == null || listed != await sha256Of(file)) {
    file.deleteSync();
    throw const FormatException('the download does not match its published checksum');
  }
}

/// SHA-256 of [file] in lower-case hex, from the tool the OS comes with.
@visibleForTesting
Future<String> sha256Of(File file) async {
  final res = Platform.isWindows
      ? await Process.run('certutil', ['-hashfile', file.path, 'SHA256'])
      : await Process.run('shasum', ['-a', '256', file.path]);
  // certutil puts a (translated) line of text before and after the hash.
  final hash = RegExp(r'^\\?([0-9a-fA-F]{64})\b', multiLine: true).firstMatch('${res.stdout}');
  if (res.exitCode != 0 || hash == null) {
    throw ProcessException(Platform.isWindows ? 'certutil' : 'shasum', [file.path],
        'no checksum: ${res.stderr}', res.exitCode);
  }
  return hash.group(1)!.toLowerCase();
}

/// Shell commands that replace [app] with the one in [dmg] and start it. The
/// new bundle is copied next to the old one first: when that fails (disk full,
/// damaged image) the installed app is still there.
@visibleForTesting
String swapScript(String dmg, String app) {
  final old = shellQuote(app), copy = shellQuote('$app.new');
  return 'm=\$(mktemp -d); rm -rf $copy; '
      'hdiutil attach -nobrowse -quiet ${shellQuote(dmg)} -mountpoint "\$m" && '
      'cp -R "\$m/Pantrace.app" $copy && rm -rf $old && mv $copy $old; '
      'rm -rf $copy; hdiutil detach -quiet "\$m"; open $old';
}

/// Single-quote a path for /bin/sh.
@visibleForTesting
String shellQuote(String s) => "'${s.replaceAll("'", r"'\''")}'";

@visibleForTesting
Future<void> download(String url, File out, void Function(double)? onProgress) async {
  final client = HttpClient()..userAgent = 'Pantrace/$appVersion';
  try {
    final res = await (await client.getUrl(Uri.parse(url))).close();
    if (res.statusCode != 200) {
      await res.drain<void>();
      throw HttpException('download failed (${res.statusCode})', uri: Uri.parse(url));
    }
    final total = res.contentLength; // -1 when the server does not say
    var got = 0;
    await res.map((chunk) {
      got += chunk.length;
      if (total > 0) onProgress?.call(got / total);
      return chunk;
    }).pipe(out.openWrite());
  } finally {
    client.close();
  }
}
