import 'dart:convert';
import 'dart:io';

import 'cmd_utils.dart';
import 'ftp_utils.dart';
import 'remote_manifest.dart';
import 'task_config.dart';

/// 远程后端进程的标准输出/错误落盘位置（健康检查失败时用于定位启动问题）。
const String remoteServerLog = '/tmp/maintenance_backend.log';

/// 从 [serverStartCmd] 解析出后端二进制所在目录，用于备份旧版本。
///
/// 配置约定启动命令形如 `cd /srv/api/bin && ./server`，这里取第一个 `cd`
/// 的目标目录；解析不到时返回 null（跳过备份，不阻断部署）。
String? parseBackendBinDir(String serverStartCmd) {
  final m = RegExp("cd\\s+['\"]?([^'\"&;]+)").firstMatch(serverStartCmd);
  final dir = m?.group(1)?.trim();
  if (dir == null || dir.isEmpty) return null;
  return dir;
}

/// 生产后端 systemd 单元名。存在该 unit 时禁止再用 nohup 自管进程，
/// 否则两套管理机制会争抢端口（2026-12-08 生产 18080 被 nohup 孤儿进程
/// 占用、systemd 无限重启 218 次的事故根因）。
const String systemdUnit = 'dart-backend.service';

/// 探测远程是否存在 systemd 单元；退出码 0 表示存在。
String buildSystemdDetectScript() =>
    'systemctl show -p LoadState --value $systemdUnit 2>/dev/null | grep -q "^loaded\$"';

/// systemd 模式下的「停止」脚本。
///
/// 不调用 systemctl stop（flutter 用户无免密权限），也不要求端口持续释放：
/// unit 配置了 Restart=always，杀掉当前进程后 systemd 会在 RestartSec 后
/// 自动拉起新二进制。只负责清掉当前进程，避免 nohup 再起第二个实例。
String buildSystemdStopScript() => <String>[
      "pat='(^\\./server\$)|(^/[^ ]*/server\$)'",
      r"pkill -f 'setsid nohup ./[s]erver' 2>/dev/null || true",
      r'pkill -f "$pat" 2>/dev/null || true',
      'sleep 2',
      r'pkill -9 -f "$pat" 2>/dev/null || true',
      r'echo "已终止当前后端进程，等待 systemd 自动拉起新二进制"',
      'exit 0',
    ].join('; ');

/// systemd 模式下的「启动 + 健康检查」脚本。
///
/// 不执行 serverStartCmd；只等待 systemd 自己把新二进制拉起来。健康检查
/// 同时要求：unit active、端口监听、进程命令行是绝对路径（systemd 的
/// ExecStart），避免把残留的 nohup `./server` 误判成部署成功。
String buildSystemdStartScript(int port) => <String>[
      "pat='^/[^ ]*/server\$'",
      'for i in \$(seq 1 30); do '
          'if systemctl is-active --quiet $systemdUnit 2>/dev/null '
          '&& ss -ltn 2>/dev/null | grep -q ":$port " '
          '&& pgrep -f "\$pat" >/dev/null 2>&1; then '
          'echo "systemd 已拉起新后端（第 \${i} 次检查）"; '
          'exit 0; fi; '
          'sleep 1; '
          'done',
      'echo "systemd 未在 30 秒内拉起新后端"',
      'systemctl status $systemdUnit --no-pager -l 2>&1 | head -20',
      'echo "--- 启动日志尾部 ($remoteServerLog) ---"',
      'tail -20 $remoteServerLog 2>/dev/null || true',
      'exit 1',
    ].join('; ');

/// 构造「停止旧后端进程」的远程脚本，并确认其真正退出。
///
/// 必须放在上传之前：Linux 下覆盖正在执行的二进制会报 Text file busy，
/// 且旧进程不重启就永远跑旧代码。
/// 必须确认死透：否则新进程报 Address in use，表面上"启动了"、实际服务的
/// 仍是旧进程——2026-10-14 技防列表搜索失效事故的根因。
///
/// 【进程匹配的两个坑，都已处理】
/// 1. **不能用 `pgrep -x server`**：Dart AOT 二进制的 comm 是 `dart:server`
///    （实测生产进程如此），按进程名精确匹配必然失配——脚本会误判"已停止"
///    却什么也没杀。改为按完整命令行匹配：整行等于 `./server`（相对路径启动）
///    或以 `/server` 结尾（绝对路径启动）。
/// 2. **pkill -f 模式不能匹配到脚本自身**：执行脚本的 bash 命令行里包含
///    模式文本，`pkill -f 'setsid nohup ./server'` 会把执行者自己杀掉。
///    清理包装进程处用 `./[s]erver` 的经典自排除写法。
/// 另外"是否死透"以端口是否释放为最终判据，比进程名更可靠。
String buildStopScript(int port) => <String>[
      "pat='(^\\./server\$)|(^/[^ ]*/server\$)'",
      // 清理历史遗留的 ssh 包装进程（手工部署留下的 bash -c ... ./server）
      r"pkill -f 'setsid nohup ./[s]erver' 2>/dev/null || true",
      r'pkill -f "$pat" 2>/dev/null || true',
      'sleep 2',
      'if pgrep -f "\$pat" >/dev/null 2>&1 || ss -ltn 2>/dev/null | grep -q ":$port "; '
          'then pkill -9 -f "\$pat" 2>/dev/null || true; sleep 1; fi',
      'if pgrep -f "\$pat" >/dev/null 2>&1 || ss -ltn 2>/dev/null | grep -q ":$port "; '
          'then echo "旧进程未停止（端口 $port 仍被占用），中止部署"; exit 1; fi',
      'echo "旧后端进程已停止（端口 $port 已释放）"',
      'exit 0',
    ].join('; ');

/// 构造「备份旧二进制」的远程脚本，供启动失败时回滚。
String buildBackupScript(String binDir) => <String>[
      'cd $binDir',
      r'if [ -f server ]; then cp -f server server.bak.$(date +%Y%m%d-%H%M%S) && echo "已备份旧版本: $(ls -t server.bak.* 2>/dev/null | head -1)"; else echo "未找到旧 server，跳过备份"; fi',
      'exit 0',
    ].join('; ');

/// 构造「启动后端 + 健康检查」的远程脚本。
///
/// 启动命令经 base64 编码传递，避开多层 shell 引号嵌套问题；
/// setsid + nohup + 重定向让进程脱离 ssh 会话，否则 ssh 会一直挂住不返回。
/// 健康检查先等 2 秒，再最多 20 次每秒探测端口（ss 为主，curl 兜底）。
String buildStartScript(String startCmd, int port) {
  final encoded = base64Encode(utf8.encode(startCmd.trim()));
  return <String>[
    'setsid nohup bash -c "\$(echo \'$encoded\' | base64 -d)" '
        '>>$remoteServerLog 2>&1 </dev/null & sleep 2',
    'for i in \$(seq 1 20); do '
        'if ss -ltn 2>/dev/null | grep -q ":$port " '
        '|| curl -s -o /dev/null --max-time 2 http://127.0.0.1:$port/; then '
        'echo "健康检查通过: 端口 $port 已监听（第 \${i} 次检查）"; '
        'echo "进程 PID: \$(pgrep -f \'(^\\./server\$)|(^/[^ ]*/server\$)\' | tr \'\\n\' \' \')"; '
        'exit 0; fi; sleep 1; done',
    'echo "健康检查失败: 端口 $port 在 22 秒内未监听"',
    'echo "--- 启动日志尾部 ($remoteServerLog) ---"',
    'tail -20 $remoteServerLog 2>/dev/null || true',
    'exit 1',
  ].join('; ');
}

Future<bool> _detectSystemd(
  TaskConfig cfg,
  String sshUser,
  void Function(String) addLog,
) {
  return sshRunCmd(
    cfg.ftpHost,
    sshUser,
    buildSystemdDetectScript(),
    '探测远程 systemd 单元 $systemdUnit',
    addLog,
  );
}

Future<bool> _stopRemoteServer(
  TaskConfig cfg,
  String sshUser,
  bool systemd,
  void Function(String) addLog,
) {
  return sshRunCmd(
    cfg.ftpHost,
    sshUser,
    systemd ? buildSystemdStopScript() : buildStopScript(cfg.serverPort),
    systemd ? 'SSH 终止当前后端进程（systemd 自动拉起）' : 'SSH 停止旧后端进程',
    addLog,
  );
}

Future<bool> _backupRemoteBinary(
  TaskConfig cfg,
  String sshUser,
  void Function(String) addLog,
) {
  final binDir = parseBackendBinDir(cfg.serverStartCmd);
  if (binDir == null) {
    addLog('无法从启动命令解析后端目录，跳过旧版本备份\n');
    return Future.value(true);
  }
  return sshRunCmd(
      cfg.ftpHost, sshUser, buildBackupScript(binDir), 'SSH 备份旧后端二进制', addLog);
}

Future<bool> _startRemoteServer(
  TaskConfig cfg,
  String sshUser,
  bool systemd,
  void Function(String) addLog,
) {
  return sshRunCmd(
    cfg.ftpHost,
    sshUser,
    systemd
        ? buildSystemdStartScript(cfg.serverPort)
        : buildStartScript(cfg.serverStartCmd, cfg.serverPort),
    systemd ? 'SSH 等待 systemd 拉起新后端并健康检查' : 'SSH 启动新后端并健康检查',
    addLog,
  );
}

/// 功能 2：dart compile exe 并通过 FTP 上传到远程后端目录，再 SSH 重启服务。
///
/// 流程：编译 → 探测 systemd → 停止旧进程 → 备份 → 上传 → 赋权 → 启动 → 健康检查。
/// 优先复用远程已有的 systemd unit（$systemdUnit）：只清进程、不再 nohup，
/// 由 Restart=always 自动拉起新二进制；没有该 unit 时才回退旧 nohup 流程。
/// 只有配置了 [TaskConfig.serverStartCmd] 才会执行远程启停；未配置时退化为
/// 仅上传文件（并在日志中提示服务不会被重启）。
Future<void> runBackend(TaskConfig cfg, void Function(String) addLog) async {
  addLog('--- 开始后端流程 ---');
  final built = await runCmd(
    'dart',
    [
      'compile',
      'exe',
      'bin/server.dart',
      '-o',
      'build/cli/linux_x64/bundle/bin/server',
    ],
    cfg.backendPath,
    'Dart 后端构建',
    addLog,
  );
  if (!built) return;

  final sshUser = cfg.sshUser.isNotEmpty ? cfg.sshUser : cfg.ftpUser;
  final startCmd = cfg.serverStartCmd.trim();
  final canRestart = startCmd.isNotEmpty;
  final systemd = canRestart ? await _detectSystemd(cfg, sshUser, addLog) : false;
  if (!canRestart) {
    addLog(
      '未配置后端启动命令（serverStartCmd），将只上传文件、不重启服务。\n'
      '注意：远程进程会继续运行旧代码，新功能不会生效。\n',
    );
  } else {
    addLog(systemd
        ? '检测到 systemd 单元 $systemdUnit：复用 systemd 自动拉起，不再启动 nohup 进程。\n'
        : '未检测到 systemd 单元，使用传统 nohup 启停方式。\n');
  }

  // ── 1. 停止旧进程并备份（上传前，避免覆盖正在执行的文件）──────────────
  if (canRestart) {
    if (!await _stopRemoteServer(cfg, sshUser, systemd, addLog)) {
      addLog(
        '后端部署中止：旧进程未能停止，未上传新文件（服务仍在运行旧版本）。\n'
        '请登录服务器手动排查残留进程后重试。\n',
      );
      return;
    }
    await _backupRemoteBinary(cfg, sshUser, addLog);
  }

  // 远端哈希清单覆盖后端目录（server、config.json、data/...）。
  // 配置里的 backendDir 是 FTP 根相对路径，SSH 需用启动命令里的绝对路径。
  final binDir = parseBackendBinDir(startCmd);
  final hashDir = resolveRemoteDirForSsh(
        binDir ?? cfg.ftpBackendDir,
        rootHint: sshRootHintFromBinDir(binDir),
      ) ??
      cfg.ftpBackendDir;
  final remoteHashes = await fetchRemoteHashes(cfg, hashDir, addLog);

  // ── 2. 上传二进制与配置 ────────────────────────────────────────────────
  final ftp = await connectFtp(cfg, addLog);
  if (ftp == null) return;
  try {
    final ok = await ftpUploadSingleFile(
      cfg,
      ftp,
      File('${cfg.backendPath}/build/cli/linux_x64/bundle/bin/server'),
      cfg.ftpBackendDir,
      'server',
      addLog,
      remoteHashes: remoteHashes,
    );
    if (!ok) {
      addLog('二进制上传失败，服务当前处于停止状态，请检查后重新部署！\n');
      return;
    }

    // 上传 config.json 到 server 同目录
    final configFile = File('${cfg.backendPath}/config.json');
    if (await configFile.exists()) {
      await ftpUploadSingleFile(
        cfg,
        ftp,
        configFile,
        cfg.ftpBackendDir,
        'config.json',
        addLog,
        remoteHashes: remoteHashes,
      );
    } else {
      addLog('未找到 config.json，跳过配置文件上传\n');
    }

    // 上传楼层矢量地图数据（backend/data/floor_maps），供 /floor-maps 接口读取。
    // 数据量通常 2~4MB，失败时中止启动，避免新后端起来后地图接口 503。
    final dataDir = Directory('${cfg.backendPath}/data');
    if (await dataDir.exists()) {
      final dataOk = await ftpUploadDirectoryParallel(
        cfg,
        dataDir,
        '${cfg.ftpBackendDir}/data',
        addLog,
        remoteHashes: remoteHashes,
        remoteHashPrefix: 'data',
      );
      if (!dataOk) {
        addLog('楼层矢量地图数据上传失败，已中止部署（服务当前仍停止）。\n');
        return;
      }
    } else {
      addLog('未找到 backend/data 目录，跳过楼层矢量地图数据上传\n');
    }

    // 赋可执行权限
    try {
      await ftp.changeDirectory('/');
      await ftpCwdCreate(ftp, cfg.ftpBackendDir, addLog: addLog);
      final reply = await ftp.sendCustomCommand('SITE CHMOD 755 server');
      addLog('设置可执行权限: ${reply.message}\n');
    } catch (e) {
      addLog('设置可执行权限失败: $e\n');
    }
  } finally {
    try {
      await ftp.disconnect();
    } catch (_) {}
  }

  // ── 3. 启动并健康检查 ──────────────────────────────────────────────────
  if (canRestart) {
    if (!await _startRemoteServer(cfg, sshUser, systemd, addLog)) {
      final binDir = parseBackendBinDir(startCmd) ?? '<后端目录>';
      addLog(
        '新后端启动失败！服务当前不可用，请立即处理：\n'
        '  1) 查看启动日志：ssh $sshUser@${cfg.ftpHost} "tail -50 $remoteServerLog"\n'
        '  2) 回滚到备份版本：cd $binDir && cp -f server.bak.<时间戳> server，再手动启动\n'
        '  常用备份：ssh $sshUser@${cfg.ftpHost} "ls -t $binDir/server.bak.* | head -3"\n',
      );
      return;
    }
    addLog(
      '后端部署完成！（重启会使已登录用户的会话失效，需重新登录一次）\n',
    );
    return;
  }

  addLog('后端部署完成！\n');
}
