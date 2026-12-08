import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';

import 'task_config.dart';

/// 取路径的父目录（POSIX 语义），无父目录时返回 null。
String? parentRemoteDir(String path) {
  final p = path.trim().replaceAll('\\', '/').replaceAll(RegExp(r'/+$'), '');
  final i = p.lastIndexOf('/');
  if (i <= 0) return null;
  return p.substring(0, i);
}

/// 从后端二进制目录（如 `/xp/www/api.flutter.gold/bin`）推导站点根 `/xp/www`。
String? sshRootHintFromBinDir(String? binDir) {
  if (binDir == null) return null;
  return parentRemoteDir(parentRemoteDir(binDir) ?? '');
}

/// 把 FTP 根相对路径解析成 SSH 可访问的绝对路径。
///
/// [rootHint] 通常是站点根（如 `/xp/www`），由后端启动命令推导。
/// 无法解析时返回 null，调用方回退全量上传。
String? resolveRemoteDirForSsh(String remoteDir, {String? rootHint}) {
  final d = remoteDir.trim().replaceAll('\\', '/');
  if (d.isEmpty) return null;
  if (d.startsWith('/')) return d.replaceAll(RegExp(r'/+$'), '');
  final root =
      rootHint?.trim().replaceAll('\\', '/').replaceAll(RegExp(r'/+$'), '');
  if (root == null || !root.startsWith('/')) return null;
  final tail = d.replaceAll(RegExp(r'^/+'), '').replaceAll(RegExp(r'/+$'), '');
  return '$root/$tail';
}

/// 生成远端哈希清单命令。
///
/// 路径用单引号包裹并转义内部单引号，避免配置目录含空格/引号时命令被拆开。
/// sha256sum 对含反斜杠/换行的文件名会在行首加 `\`，[parseRemoteHashOutput]
/// 会跳过这种行（退化为重新上传，不会误跳过）。
String buildRemoteHashCommand(String remoteDir) {
  final dir = remoteDir.trim().replaceAll('\\', '/');
  if (dir.isEmpty) return '';
  final quoted = "'${dir.replaceAll("'", r"'\''")}'";
  return 'find $quoted -type f -exec sha256sum {} + 2>/dev/null';
}

/// 解析 `find ... -exec sha256sum` 的输出，键为相对 [remoteDir] 的 POSIX 路径。
Map<String, String> parseRemoteHashOutput(String stdout, String remoteDir) {
  final result = <String, String>{};
  final base =
      remoteDir.trim().replaceAll('\\', '/').replaceAll(RegExp(r'/+$'), '');
  final prefix = base.isEmpty ? '' : '$base/';
  final re = RegExp(r'^([0-9a-fA-F]{64})\s+(.+)$');
  for (final line in const LineSplitter().convert(stdout)) {
    final trimmed = line.trimRight();
    if (trimmed.isEmpty || trimmed.startsWith('\\')) continue;
    final m = re.firstMatch(trimmed);
    if (m == null) continue;
    var path = m.group(2)!.replaceAll('\\', '/');
    if (prefix.isNotEmpty && path.startsWith(prefix)) {
      path = path.substring(prefix.length);
    }
    result[path] = m.group(1)!.toLowerCase();
  }
  return result;
}

/// 计算本地文件 SHA256（逐文件读入，避免一次性占用过多内存）。
Future<String> fileSha256(File file) async {
  return sha256.convert(await file.readAsBytes()).toString();
}

/// 远端文件与本地哈希一致时返回 false（可跳过上传）。
///
/// [remoteHashes] 为 null 表示没有可用清单，必须上传。
bool needsUpload(
  Map<String, String>? remoteHashes,
  String relativePath,
  String localSha256,
) {
  if (remoteHashes == null) return true;
  final remote = remoteHashes[relativePath.replaceAll('\\', '/')];
  return remote == null || remote != localSha256.toLowerCase();
}

/// 通过 SSH 拉取远端目录下所有文件的 SHA256 清单。
///
/// 任一步失败返回 null，调用方应回退为全量上传以保证正确性。
Future<Map<String, String>?> fetchRemoteHashes(
  TaskConfig cfg,
  String remoteDir,
  void Function(String) addLog,
) async {
  final normalized = remoteDir.trim().replaceAll('\\', '/');
  final sshUser = cfg.sshUser.isNotEmpty ? cfg.sshUser : cfg.ftpUser;
  if (normalized.isEmpty || cfg.ftpHost.isEmpty || sshUser.isEmpty) {
    addLog('未配置 SSH 用户/主机，无法获取远端哈希清单，将全量上传。\n');
    return null;
  }
  final cmd = buildRemoteHashCommand(normalized);
  try {
    final result = await Process.run('ssh', [
      '-o',
      'StrictHostKeyChecking=no',
      '-o',
      'BatchMode=yes',
      '-o',
      'ConnectTimeout=10',
      '$sshUser@${cfg.ftpHost}',
      cmd,
    ]);
    if (result.exitCode != 0) {
      final err = result.stderr.toString().trim();
      addLog('获取远端哈希清单失败（退出码 ${result.exitCode}），将全量上传。'
          '${err.isEmpty ? '' : ' 错误: $err'}\n');
      return null;
    }
    final hashes = parseRemoteHashOutput(result.stdout.toString(), normalized);
    addLog('远端哈希清单: ${hashes.length} 个文件，内容相同的将跳过上传。\n');
    return hashes;
  } catch (e) {
    addLog('获取远端哈希清单异常: $e，将全量上传。\n');
    return null;
  }
}
