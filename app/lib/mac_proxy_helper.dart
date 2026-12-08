import 'dart:async';
import 'dart:convert';
import 'dart:io';

/// 一次管理员授权后，后台服务负责改系统代理，之后不再要密码。
class MacProxyHelper {
  static const version = '1';
  static const label = 'dev.rsq.tiaotiaohou.proxy';
  static const sockPath = '/var/run/tiaotiaohou-proxy.sock';
  static const toolPath = '/Library/PrivilegedHelperTools/dev.rsq.tiaotiaohou.proxy';
  static const plistPath = '/Library/LaunchDaemons/dev.rsq.tiaotiaohou.proxy.plist';

  static Future<InstallOutcome>? _pending;

  static Future<bool> ready({String? sockPath}) async {
    try {
      return await send('VERSION', sockPath: sockPath, timeout: const Duration(seconds: 1)) == version;
    } catch (_) {
      return false;
    }
  }

  /// 已经装好就直接返回。没装好时弹出一次管理员密码。
  static Future<InstallOutcome> ensureInstalled() {
    final pending = _pending;
    if (pending != null) return pending;
    final run = _ensure();
    _pending = run;
    return run.whenComplete(() {
      if (identical(_pending, run)) _pending = null;
    });
  }

  static Future<InstallOutcome> _ensure() async {
    if (await ready()) return const InstallOutcome.ready();
    final installed = await _install();
    if (!installed.ok) return installed;
    for (var i = 0; i < 25; i++) {
      if (await ready()) return const InstallOutcome.ready();
      await Future<void>.delayed(const Duration(milliseconds: 200));
    }
    return const InstallOutcome.failed('管理员授权后代理服务没有起来');
  }

  static Future<InstallOutcome> _install() async {
    if (!await File('/usr/bin/perl').exists()) {
      return const InstallOutcome.failed('这台 Mac 没有系统自带的 perl，没法安装代理服务');
    }
    final dir = await Directory.systemTemp.createTemp('ttm-proxy');
    try {
      final helper = File('${dir.path}/helper');
      final plist = File('${dir.path}/helper.plist');
      final script = File('${dir.path}/install.sh');
      await helper.writeAsString(helperSource);
      await plist.writeAsString(plistSource);
      await script.writeAsString(installShellScript(toolPath, plistPath));
      await Process.run('chmod', ['755', script.path, helper.path]);
      final result = await Process.run('osascript', ['-e', installAppleScript(script.path, helper.path, plist.path)]);
      if (result.exitCode == 0) return const InstallOutcome.ready();
      final err = '${result.stderr}'.trim();
      if (osascriptCancelled(result.exitCode, err)) return const InstallOutcome.cancelled();
      if (err.isEmpty) return const InstallOutcome.failed('设置系统代理失败');
      return InstallOutcome.failed('设置系统代理失败');
    } finally {
      try {
        await dir.delete(recursive: true);
      } catch (_) {}
    }
  }

  static Future<String> send(
    String command, {
    String? sockPath,
    Duration timeout = const Duration(seconds: 20),
  }) async {
    final path = sockPath ?? MacProxyHelper.sockPath;
    final socket = await Socket.connect(InternetAddress(path, type: InternetAddressType.unix), 0).timeout(timeout);
    try {
      socket.write('$command\n');
      await socket.flush().timeout(timeout);
      final text = await utf8.decoder.bind(socket).join().timeout(timeout);
      final reply = text.trim();
      if (reply.isEmpty) throw const SocketException('empty');
      return reply;
    } finally {
      await socket.close();
    }
  }

  static String? setCommand(int httpPort, int socksPort, List<String> domains) {
    if (httpPort < 1 || httpPort > 65535 || socksPort < 0 || socksPort > 65535) return null;
    if (domains.isEmpty || domains.length > 64) return null;
    final safe = RegExp(r'^[A-Za-z0-9.*:-]+$');
    for (final domain in domains) {
      if (domain.isEmpty || domain.length > 253 || !safe.hasMatch(domain)) return null;
    }
    return 'SET $httpPort $socksPort ${domains.join(',')}';
  }

  static String installAppleScript(String script, String helper, String plist) {
    return 'do shell script "/bin/sh " & quoted form of ${_appleText(script)} & " " & quoted form of ${_appleText(helper)} & " " & quoted form of ${_appleText(plist)} with administrator privileges';
  }

  static String _appleText(String value) {
    return '"${value.replaceAll('\\', r'\\').replaceAll('"', r'\"')}"';
  }

  static bool osascriptCancelled(int exitCode, String stderr) {
    if (exitCode == 0) return false;
    final text = stderr.toLowerCase();
    return text.contains('-128') || text.contains('user canceled') || text.contains('用户已取消');
  }
}

class InstallOutcome {
  const InstallOutcome.ready() : this._(false, null);
  const InstallOutcome.cancelled() : this._(true, null);
  const InstallOutcome.failed(String message) : this._(false, message);

  const InstallOutcome._(this.cancelled, this.message);

  final bool cancelled;
  final String? message;

  bool get ok => !cancelled && message == null;
  bool get failed => message != null;
}

String installShellScript(String toolPath, String plistPath) {
  return '''
#!/bin/sh
set -eu
cp "\$1" ${shellQuote(toolPath)}
cp "\$2" ${shellQuote(plistPath)}
chown root:wheel ${shellQuote(toolPath)} ${shellQuote(plistPath)}
chmod 755 ${shellQuote(toolPath)}
chmod 644 ${shellQuote(plistPath)}
launchctl bootout system/${MacProxyHelper.label} >/dev/null 2>&1 || true
launchctl bootout system ${shellQuote(plistPath)} >/dev/null 2>&1 || true
launchctl enable system/${MacProxyHelper.label} >/dev/null 2>&1 || true
launchctl bootstrap system ${shellQuote(plistPath)}
''';
}

String shellQuote(String value) {
  return "'${value.replaceAll("'", r"'\''")}'";
}

const helperSource = r'''#!/usr/bin/perl
use strict;
use warnings;
use IO::Socket::UNIX;
use Socket qw(SOCK_STREAM);

my $sock_path = $ENV{TTM_PROXY_SOCK} || "/var/run/tiaotiaohou-proxy.sock";
my $version = "1";

sub services {
  my @out;
  open my $fh, "-|", "networksetup", "-listallnetworkservices" or return @out;
  while (my $line = <$fh>) {
    chomp $line;
    $line =~ s/^\s+|\s+$//g;
    next if $line eq "" || $line =~ /^\*/ || $line =~ /asterisk/i;
    push @out, $line;
  }
  close $fh;
  return @out;
}

sub proxy_info {
  my ($flag, $service) = @_;
  my ($enabled, $server, $port) = (0, "", "");
  open my $fh, "-|", "networksetup", $flag, $service or return ($enabled, $server, $port);
  while (my $line = <$fh>) {
    chomp $line;
    if ($line =~ /^Enabled:\s*(.*)$/i) { $enabled = (lc($1) =~ /yes/) ? 1 : 0; }
    elsif ($line =~ /^Server:\s*(.*)$/) { $server = $1; $server =~ s/^\s+|\s+$//g; }
    elsif ($line =~ /^Port:\s*(.*)$/) { $port = $1; $port =~ s/^\s+|\s+$//g; }
  }
  close $fh;
  return ($enabled, $server, $port);
}

sub is_local {
  my ($server) = @_;
  my $host = lc($server);
  return $host eq "127.0.0.1" || $host eq "localhost";
}

sub turn_off {
  my ($service) = @_;
  system("networksetup", "-setwebproxystate", $service, "off");
  system("networksetup", "-setsecurewebproxystate", $service, "off");
  system("networksetup", "-setsocksfirewallproxystate", $service, "off");
}

sub handle {
  my ($line) = @_;
  $line =~ s/\r?\n\z//;
  return $version if $line eq "VERSION";
  return "ok" if $line eq "PING";
  if ($line =~ /^CLEAR (\d+)\z/) {
    my $want = $1;
    for my $service (services()) {
      my ($web_on, $web_server, $web_port) = proxy_info("-getwebproxy", $service);
      my ($socks_on, $socks_server, undef) = proxy_info("-getsocksfirewallproxy", $service);
      my $web_ours = $web_on && is_local($web_server) && ($want == 0 || $web_port eq $want);
      my $socks_ours = $socks_on && is_local($socks_server);
      turn_off($service) if $web_ours || $socks_ours;
    }
    return "ok";
  }
  if ($line =~ /^SET (\d+) (\d+) (\S+)\z/) {
    my ($http, $socks, $bypass) = ($1 + 0, $2 + 0, $3);
    return "err port" if $http < 1 || $http > 65535 || $socks < 0 || $socks > 65535;
    my @domains = split /,/, $bypass;
    return "err bypass" if @domains == 0 || @domains > 64;
    for my $domain (@domains) {
      return "err bypass" if length($domain) > 253 || $domain !~ /^[A-Za-z0-9.*:-]+\z/;
    }
    my $ok = 0;
    for my $service (services()) {
      system("networksetup", "-setwebproxy", $service, "127.0.0.1", "$http");
      my $web = $? >> 8;
      system("networksetup", "-setsecurewebproxy", $service, "127.0.0.1", "$http");
      my $secure = $? >> 8;
      next if $web || $secure;
      system("networksetup", "-setsocksfirewallproxy", $service, "127.0.0.1", "$socks") if $socks > 0;
      system("networksetup", "-setproxybypassdomains", $service, @domains);
      $ok++;
    }
    return $ok > 0 ? "ok" : "err proxy";
  }
  return "err command";
}

unlink $sock_path if -S $sock_path || -e $sock_path;
my $server = IO::Socket::UNIX->new(
  Type => SOCK_STREAM,
  Local => $sock_path,
  Listen => 16,
) or die "socket: $!";
chmod 0666, $sock_path;
$server->autoflush(1);
while (my $client = $server->accept()) {
  $client->autoflush(1);
  my $line = <$client>;
  my $reply = defined $line ? handle($line) : "err command";
  print $client "$reply\n";
  close $client;
}
''';

const plistSource = '''<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key>
  <string>${MacProxyHelper.label}</string>
  <key>ProgramArguments</key>
  <array>
    <string>/usr/bin/perl</string>
    <string>${MacProxyHelper.toolPath}</string>
  </array>
  <key>RunAtLoad</key>
  <true/>
  <key>KeepAlive</key>
  <true/>
</dict>
</plist>
''';
