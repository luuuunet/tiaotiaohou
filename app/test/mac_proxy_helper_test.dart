import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:rsq/mac_proxy_helper.dart';

void main() {
  test('set command only allows a proxy address and plain domains', () {
    expect(
      MacProxyHelper.setCommand(8080, 1080, ['localhost', '127.0.0.1', '*.local']),
      'SET 8080 1080 localhost,127.0.0.1,*.local',
    );
    expect(MacProxyHelper.setCommand(8080, 1080, ['localhost;rm']), isNull);
    expect(MacProxyHelper.setCommand(0, 1080, ['localhost']), isNull);
  });

  test('install script asks for an administrator once', () {
    final script = MacProxyHelper.installAppleScript('/tmp/install.sh', '/tmp/helper', '/tmp/helper.plist');
    expect(script, contains('with administrator privileges'));
    expect(script, contains('quoted form of "/tmp/install.sh"'));
    expect(osascriptCancelled(1, 'execution error: User canceled. (-128)'), isTrue);
    expect(osascriptCancelled(0, ''), isFalse);
  });

  test('helper sets the local proxy and ignores injected commands', () async {
    final root = await Directory.systemTemp.createTemp('ttm-proxy-test');
    final bin = Directory('${root.path}/bin')..createSync();
    final log = File('${root.path}/networksetup.log');
    final state = File('${root.path}/state');
    await state.writeAsString('off');
    await File('${bin.path}/networksetup').writeAsString('''
#!/bin/sh
printf '%s\\n' "\$*" >> "${log.path}"
if [ "\$1" = "-listallnetworkservices" ]; then
  printf '%s\\n' "An asterisk (*) denotes that a network service is disabled." "Wi-Fi"
  exit 0
fi
if [ "\$1" = "-getwebproxy" ] || [ "\$1" = "-getsocksfirewallproxy" ]; then
  mode=\$(cat "${state.path}")
  if [ "\$mode" = "on" ]; then
    printf '%s\\n' "Enabled: Yes" "Server: 127.0.0.1" "Port: 8080"
  else
    printf '%s\\n' "Enabled: No" "Server:" "Port: 0"
  fi
  exit 0
fi
if [ "\$1" = "-setwebproxy" ]; then
  printf '%s' on > "${state.path}"
fi
exit 0
''');
    await Process.run('chmod', ['755', '${bin.path}/networksetup']);
    final helper = File('${root.path}/helper.pl');
    await helper.writeAsString(helperSource);
    final sock = '${root.path}/proxy.sock';
    final child = await Process.start(
      '/usr/bin/perl',
      [helper.path],
      environment: {
        'PATH': '${bin.path}:/usr/bin:/bin',
        'TTM_PROXY_SOCK': sock,
      },
    );
    try {
      String? version;
      for (var i = 0; i < 30 && version == null; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 50));
        try {
          version = await MacProxyHelper.send('VERSION', sockPath: sock, timeout: const Duration(milliseconds: 200));
        } catch (_) {}
      }
      expect(version, MacProxyHelper.version);
      expect(
        await MacProxyHelper.send('SET 8080 1080 localhost;rm', sockPath: sock),
        'err bypass',
      );
      expect(
        await MacProxyHelper.send('SET 8080 1080 localhost,127.0.0.1,*.local', sockPath: sock),
        'ok',
      );
      expect(await MacProxyHelper.send('CLEAR 8080', sockPath: sock), 'ok');
      final text = await log.readAsString();
      expect(text, contains('-setwebproxy Wi-Fi 127.0.0.1 8080'));
      expect(text, contains('-setsecurewebproxy Wi-Fi 127.0.0.1 8080'));
      expect(text, contains('-setsocksfirewallproxy Wi-Fi 127.0.0.1 1080'));
      expect(text, isNot(contains('localhost;rm')));
      expect(text, contains('-setwebproxystate Wi-Fi off'));
    } finally {
      child.kill();
      await child.exitCode.catchError((_) => -1);
      await root.delete(recursive: true);
    }
  });
}

bool osascriptCancelled(int exitCode, String stderr) {
  return MacProxyHelper.osascriptCancelled(exitCode, stderr);
}
