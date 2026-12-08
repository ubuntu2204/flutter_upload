import 'dart:io';
import 'package:ftpconnect/ftpconnect.dart';
import 'remote_manifest.dart';
import 'task_config.dart';

class _UploadEntry {
  final File file;
  final String relative;
  final String parent;
  final String name;
  final int size;

  const _UploadEntry({
    required this.file,
    required this.relative,
    required this.parent,
    required this.name,
    required this.size,
  });
}

String _joinRemoteDir(String base, String parent) {
  final b = base.trim().replaceAll('\\', '/').replaceAll(RegExp(r'/+$'), '');
  if (parent.isEmpty) return b.isEmpty ? '/' : b;
  return '$b/${parent.replaceAll('\\', '/')}';
}

/// 按父目录分组后，用 LPT（大组优先）分配到各连接，
/// 让同一连接尽量连续处理同一目录下的文件，减少 CWD 次数。
List<List<_UploadEntry>> _groupByParent(
  List<_UploadEntry> entries,
  int concurrency,
) {
  final byParent = <String, List<_UploadEntry>>{};
  for (final e in entries) {
    (byParent[e.parent] ??= <_UploadEntry>[]).add(e);
  }
  final groups = List.generate(concurrency, (_) => <_UploadEntry>[]);
  final loads = List<int>.filled(concurrency, 0);
  final dirs = byParent.entries.toList()
    ..sort((a, b) => b.value
        .fold<int>(0, (s, e) => s + e.size)
        .compareTo(a.value.fold<int>(0, (s, e) => s + e.size)));
  for (final dir in dirs) {
    int min = 0;
    for (int i = 1; i < concurrency; i++) {
      if (loads[i] < loads[min]) min = i;
    }
    groups[min].addAll(dir.value);
    loads[min] += dir.value.fold<int>(0, (s, e) => s + e.size);
  }
  return groups;
}

/// 建立 FTP 连接并打印日志，失败返回 null。
Future<FTPConnect?> connectFtp(
    TaskConfig cfg, void Function(String) addLog) async {
  if (cfg.ftpUser.isEmpty || cfg.ftpPass.isEmpty) {
    addLog('FTP 用户名或密码为空，请先在 FTP 设置中填写。\n');
    return null;
  }
  final startTime = DateTime.now().toString().split('.').first;
  addLog('----------------------------------------\n'
      '开始: $startTime\n'
      '任务: FTP 连接\n'
      '主机: ${cfg.ftpHost}:${cfg.ftpPort}\n'
      '用户: ${cfg.ftpUser}\n');
  final ftp = FTPConnect(cfg.ftpHost,
      port: cfg.ftpPort, user: cfg.ftpUser, pass: cfg.ftpPass, timeout: 30);
  try {
    final ok = await ftp.connect();
    addLog('结果: ${ok ? '成功' : '失败'}\n');
    if (!ok) return null;
    await ftp.setTransferType(TransferType.binary);
    return ftp;
  } catch (e) {
    addLog('异常发生: $e\n');
    return null;
  }
}

/// 静默建立 FTP 连接（供并行上传使用）。
Future<FTPConnect?> connectFtpQuiet(TaskConfig cfg) async {
  if (cfg.ftpUser.isEmpty || cfg.ftpPass.isEmpty) return null;
  final ftp = FTPConnect(cfg.ftpHost,
      port: cfg.ftpPort, user: cfg.ftpUser, pass: cfg.ftpPass, timeout: 30);
  try {
    final ok = await ftp.connect();
    if (!ok) return null;
    await ftp.setTransferType(TransferType.binary);
    return ftp;
  } catch (_) {
    return null;
  }
}

/// 逐级进入/创建远程目录 [remoteDir]。
Future<bool> ftpCwdCreate(
  FTPConnect ftp,
  String remoteDir, {
  bool silent = false,
  void Function(String)? addLog,
}) async {
  final normalized = remoteDir.trim().replaceAll('\\', '/');
  final segments = normalized.split('/').where((s) => s.isNotEmpty).toList();
  if (segments.isEmpty) return true;
  for (final seg in segments) {
    try {
      bool changed = await ftp.changeDirectory(seg);
      if (!changed) {
        try {
          await ftp.makeDirectory(seg);
        } catch (_) {}
        changed = await ftp.changeDirectory(seg);
        if (!changed) {
          if (!silent) addLog?.call('FTP 进入目录失败: $seg\n');
          return false;
        }
      }
      if (!silent) addLog?.call('FTP 进入目录: $seg\n');
    } catch (e) {
      if (!silent) addLog?.call('FTP 处理目录失败 ($seg): $e\n');
      return false;
    }
  }
  return true;
}

/// 并行上传 [localDir] 下所有文件到远程 [remoteBaseDir]。
///
/// [remoteHashes] 是相对 [remoteBaseDir] 的远端 SHA256 清单（由 SSH 获取）。
/// 内容相同的文件直接跳过，避免重复部署时全量重传。清单为 null 时退化为全量上传。
Future<bool> ftpUploadDirectoryParallel(
  TaskConfig cfg,
  Directory localDir,
  String remoteBaseDir,
  void Function(String) addLog, {
  int concurrency = 4,
  Map<String, String>? remoteHashes,
  String remoteHashPrefix = '',
}) async {
  if (!await localDir.exists()) {
    addLog('本地目录不存在: ${localDir.path}\n');
    return false;
  }
  final startTime = DateTime.now().toString().split('.').first;
  addLog('----------------------------------------\n'
      '开始: $startTime\n'
      '任务: FTP 并行上传目录 (并发数: $concurrency)\n'
      '本地: ${localDir.path}\n'
      '远程: $remoteBaseDir\n');

  final basePath = localDir.path;
  final allFiles = <File>[];
  await for (final entity
      in localDir.list(recursive: true, followLinks: false)) {
    if (entity is File) allFiles.add(entity);
  }

  final entries = <_UploadEntry>[];
  int skipped = 0;
  for (final file in allFiles) {
    final absolute = file.path;
    String relative = absolute.startsWith(basePath)
        ? absolute.substring(basePath.length)
        : absolute;
    while (relative.startsWith(Platform.pathSeparator) ||
        relative.startsWith('/')) {
      relative = relative.substring(1);
    }
    final relNormalized = relative.replaceAll('\\', '/');
    final lastSlash = relNormalized.lastIndexOf('/');
    final parentRel =
        lastSlash == -1 ? '' : relNormalized.substring(0, lastSlash);
    final fileName = lastSlash == -1
        ? relNormalized
        : relNormalized.substring(lastSlash + 1);

    if (remoteHashes != null) {
      final localHash = await fileSha256(file);
      final manifestKey = remoteHashPrefix.isEmpty
          ? relNormalized
          : '$remoteHashPrefix/$relNormalized';
      if (!needsUpload(remoteHashes, manifestKey, localHash)) {
        skipped++;
        continue;
      }
    }
    entries.add(_UploadEntry(
      file: file,
      relative: relNormalized,
      parent: parentRel,
      name: fileName,
      size: file.statSync().size,
    ));
  }
  addLog('共 ${allFiles.length} 个文件，跳过未变化 $skipped 个，'
      '待上传 ${entries.length} 个\n');
  if (entries.isEmpty) {
    addLog('目录上传完成: 全部文件已是最新版本\n');
    return true;
  }

  final groups = _groupByParent(entries, concurrency);
  final futures = groups.where((g) => g.isNotEmpty).map((group) async {
    final ftp = await connectFtpQuiet(cfg);
    if (ftp == null) {
      addLog('并行连接失败，${group.length} 个文件跳过\n');
      return (ok: 0, fail: group.length);
    }
    int ok = 0;
    int fail = 0;
    String? currentDir;
    try {
      for (final entry in group) {
        final targetDir = _joinRemoteDir(remoteBaseDir, entry.parent);
        // 只在父目录变化时导航一次，不再为每个文件重走根目录 + 逐级 CWD。
        if (currentDir != targetDir) {
          try {
            await ftp.changeDirectory('/');
          } catch (_) {}
          bool navOk = await ftpCwdCreate(ftp, remoteBaseDir, silent: true);
          if (navOk && entry.parent.isNotEmpty) {
            navOk = await ftpCwdCreate(ftp, entry.parent, silent: true);
          }
          if (!navOk) {
            addLog('导航失败: ${entry.relative}\n');
            fail++;
            continue;
          }
          currentDir = targetDir;
        }
        try {
          await ftp.deleteFile(entry.name);
        } catch (_) {}
        bool uploaded = false;
        try {
          uploaded = await ftp.uploadFileWithRetry(entry.file,
              pRemoteName: entry.name, pRetryCount: 2);
        } catch (e) {
          addLog('上传异常: ${entry.relative} - $e\n');
        }
        if (uploaded) {
          ok++;
        } else {
          fail++;
          addLog('上传失败: ${entry.relative}\n');
        }
      }
    } finally {
      try {
        await ftp.disconnect();
      } catch (_) {}
    }
    return (ok: ok, fail: fail);
  }).toList();

  final results = await Future.wait(futures);
  final totalOk = results.fold(0, (s, r) => s + r.ok);
  final totalFail = results.fold(0, (s, r) => s + r.fail);
  addLog('目录上传完成: 成功 $totalOk, 失败 $totalFail, 跳过 $skipped\n');
  return totalFail == 0;
}

/// 上传单个文件 [localFile] 到远程 [remoteDir]/[remoteName]。
///
/// [remoteHashes] 为相对 [remoteDir] 的远端 SHA256 清单，内容相同时跳过。
Future<bool> ftpUploadSingleFile(
  TaskConfig cfg,
  FTPConnect ftp,
  File localFile,
  String remoteDir,
  String remoteName,
  void Function(String) addLog, {
  Map<String, String>? remoteHashes,
}) async {
  if (!await localFile.exists()) {
    addLog('本地文件不存在: ${localFile.path}\n');
    return false;
  }
  final startTime = DateTime.now().toString().split('.').first;
  addLog('----------------------------------------\n'
      '开始: $startTime\n'
      '任务: FTP 上传文件\n'
      '本地: ${localFile.path}\n'
      '远程目录: $remoteDir\n'
      '远程文件名: $remoteName\n');
  if (remoteHashes != null) {
    final localHash = await fileSha256(localFile);
    if (!needsUpload(remoteHashes, remoteName, localHash)) {
      addLog('结果: 跳过（远端文件未变化）\n');
      return true;
    }
  }
  try {
    await ftp.changeDirectory('/');
  } catch (_) {}
  final entered = await ftpCwdCreate(ftp, remoteDir, addLog: addLog);
  if (!entered) return false;
  try {
    try {
      await ftp.deleteFile(remoteName);
    } catch (_) {}
    final ok = await ftp.uploadFileWithRetry(localFile,
        pRemoteName: remoteName, pRetryCount: 2);
    addLog('结果: ${ok ? '成功' : '失败'}\n');
    return ok;
  } catch (e) {
    addLog('异常发生: $e\n');
    return false;
  }
}
