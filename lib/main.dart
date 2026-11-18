import 'dart:async';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:yaml/yaml.dart';
import 'config.dart';
import 'actions/task_config.dart';
import 'actions/frontend_action.dart';
import 'actions/backend_action.dart';
import 'actions/mobile_action.dart';
import 'actions/mobile_rename_action.dart';
import 'actions/local_server_action.dart';
import 'settings_page.dart';
import 'floor_page.dart';
import 'actions/floor_action.dart';

void main(List<String> args) {
  for (int i = 0; i < args.length; i++) {
    final arg = args[i];
    if (arg.startsWith('--config=')) {
      AppConfig.ftpConfigPath = arg.substring('--config='.length);
      break;
    } else if (arg == '--config' && i + 1 < args.length) {
      AppConfig.ftpConfigPath = args[i + 1];
      break;
    }
  }
  runApp(const MyApp());
}

class MyApp extends StatelessWidget {
  const MyApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Flutter 打包上传助手',
      theme: ThemeData(
        colorScheme: ColorScheme.fromSeed(seedColor: Colors.blue),
        useMaterial3: true,
      ),
      home: const UploadHomePage(),
    );
  }
}

class UploadHomePage extends StatefulWidget {
  const UploadHomePage({super.key});

  @override
  State<UploadHomePage> createState() => _UploadHomePageState();
}

/// 日志按用途分通道，避免本地后端的持续输出混进各操作日志。
enum _LogChannel {
  system('系统'),
  frontend('上传前端'),
  backend('上传后端'),
  mobile('部署移动'),
  android('打包安卓端'),
  serverCtl('后端控制'),
  server('后端输出');

  const _LogChannel(this.label);
  final String label;
}

class _UploadHomePageState extends State<UploadHomePage> {
  bool _isConnected = false;
  bool _isProcessing = false;
  final Map<_LogChannel, String> _logs = {
    for (final channel in _LogChannel.values) channel: '',
  };
  _LogChannel _currentChannel = _LogChannel.system;
  Timer? _timer;
  Process? _serverProcess; // 本地后端进程（启动后端/停止后端）
  bool _isServerRunning = false; // 后端服务是否正在运行
  late final TextEditingController _ftpHostController;
  late final TextEditingController _ftpPortController;
  late final TextEditingController _ftpUserController;
  late final TextEditingController _ftpPassController;
  late final TextEditingController _ftpFrontendDirController;
  late final TextEditingController _ftpBackendDirController;
  late final TextEditingController _frontendPathController;
  late final TextEditingController _backendPathController;
  late final TextEditingController _sshUserController;
  late final TextEditingController _serverStartCmdController;
  late final TextEditingController _serverPortController;
  late final TextEditingController _mobilePathController;
  late final TextEditingController _floorOutputDirController;

  String get _ftpHost => _ftpHostController.text.trim();
  int get _ftpPort => int.tryParse(_ftpPortController.text.trim()) ?? 21;
  String get _ftpUser => _ftpUserController.text.trim();
  String get _ftpPass => _ftpPassController.text;
  String get _ftpFrontendDir =>
      _ftpFrontendDirController.text.trim().replaceAll('\\', '/');
  String get _ftpBackendDir =>
      _ftpBackendDirController.text.trim().replaceAll('\\', '/');
  String get _frontendPath => _expandHome(_frontendPathController.text.trim());
  String get _backendPath => _expandHome(_backendPathController.text.trim());
  String get _sshUser => _sshUserController.text.trim();
  String get _serverStartCmd => _serverStartCmdController.text.trim();
  int get _serverPort =>
      int.tryParse(_serverPortController.text.trim()) ?? 18080;
  String get _mobilePath => _expandHome(_mobilePathController.text.trim());
  String get _floorOutputDir =>
      _expandHome(_floorOutputDirController.text.trim());

  String _expandHome(String path) {
    if (path.startsWith('~/')) {
      return '${Platform.environment['HOME'] ?? ''}${path.substring(1)}';
    }
    return path;
  }

  @override
  void initState() {
    super.initState();
    _ftpHostController = TextEditingController();
    _ftpPortController = TextEditingController();
    _ftpUserController = TextEditingController();
    _ftpPassController = TextEditingController();
    _ftpFrontendDirController = TextEditingController();
    _ftpBackendDirController = TextEditingController();
    _frontendPathController = TextEditingController();
    _backendPathController = TextEditingController();
    _sshUserController = TextEditingController();
    _serverStartCmdController = TextEditingController();
    _serverPortController = TextEditingController();
    _mobilePathController = TextEditingController();
    _floorOutputDirController =
        TextEditingController(text: defaultFloorOutputDir());
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      await _loadFtpConfig();
      if (!mounted) return;
      if (_ftpHost.isNotEmpty) _checkConnectivity();
      _timer = Timer.periodic(const Duration(seconds: 5), (_) {
        if (_ftpHost.isNotEmpty) _checkConnectivity();
      });
    });
  }

  @override
  void dispose() {
    _timer?.cancel();
    _ftpHostController.dispose();
    _ftpPortController.dispose();
    _ftpUserController.dispose();
    _ftpPassController.dispose();
    _ftpFrontendDirController.dispose();
    _ftpBackendDirController.dispose();
    _frontendPathController.dispose();
    _backendPathController.dispose();
    _sshUserController.dispose();
    _serverStartCmdController.dispose();
    _serverPortController.dispose();
    _mobilePathController.dispose();
    _floorOutputDirController.dispose();
    super.dispose();
  }

  Future<void> _checkConnectivity() async {
    try {
      final result =
          await Process.run('ping', ['-c', '1', '-W', '1', _ftpHost]);
      if (mounted) {
        setState(() {
          _isConnected = (result.exitCode == 0);
        });
      }
    } catch (e) {
      if (mounted) setState(() => _isConnected = false);
    }
  }

  void _addLog(String message, {_LogChannel channel = _LogChannel.system}) {
    if (!mounted) return;
    final stamp = DateTime.now().toString().split('.').first;
    setState(() {
      _logs[channel] = '$stamp: $message\n${_logs[channel] ?? ''}';
    });
  }

  void _clearAllLogs() {
    setState(() {
      for (final channel in _LogChannel.values) {
        _logs[channel] = '';
      }
      _logs[_LogChannel.system] = '日志已清空';
    });
  }

  TaskConfig _buildConfig() => TaskConfig(
        ftpHost: _ftpHost,
        ftpPort: _ftpPort,
        ftpUser: _ftpUser,
        ftpPass: _ftpPass,
        ftpFrontendDir: _ftpFrontendDir,
        ftpBackendDir: _ftpBackendDir,
        frontendPath: _frontendPath,
        backendPath: _backendPath,
        sshUser: _sshUser,
        serverStartCmd: _serverStartCmd,
        serverPort: _serverPort,
        mobilePath: _mobilePath,
      );

  Future<void> _loadFtpConfig() async {
    final file = File(AppConfig.ftpConfigPath);
    if (!await file.exists()) {
      _addLog("未找到配置文件: ${file.path}\n");
      return;
    }
    try {
      final raw = await file.readAsString();
      final decoded = loadYaml(raw);
      if (decoded is! YamlMap) {
        _addLog("配置文件格式错误：必须是 YAML 键值对对象\n");
        return;
      }
      final host = (decoded['host'] ?? '').toString().trim();
      final port = int.tryParse((decoded['port'] ?? '').toString().trim());
      final user = (decoded['user'] ?? '').toString();
      final pass = (decoded['pass'] ?? '').toString();
      final frontendDir = (decoded['frontendDir'] ?? '').toString();
      final backendDir = (decoded['backendDir'] ?? '').toString();
      final frontendPath = (decoded['frontendPath'] ?? '').toString();
      final backendPath = (decoded['backendPath'] ?? '').toString();
      if (host.isNotEmpty) _ftpHostController.text = host;
      if (port != null) _ftpPortController.text = port.toString();
      if (user.isNotEmpty) _ftpUserController.text = user;
      if (pass.isNotEmpty) _ftpPassController.text = pass;
      if (frontendDir.isNotEmpty) _ftpFrontendDirController.text = frontendDir;
      if (backendDir.isNotEmpty) _ftpBackendDirController.text = backendDir;
      if (frontendPath.isNotEmpty) _frontendPathController.text = frontendPath;
      if (backendPath.isNotEmpty) _backendPathController.text = backendPath;
      final sshUser = (decoded['sshUser'] ?? '').toString();
      final serverStartCmd = (decoded['serverStartCmd'] ?? '').toString();
      final mobilePath = (decoded['mobilePath'] ?? '').toString();
      if (sshUser.isNotEmpty) _sshUserController.text = sshUser;
      if (serverStartCmd.isNotEmpty) {
        _serverStartCmdController.text = serverStartCmd;
      }
      final serverPort = (decoded['serverPort'] ?? '').toString();
      if (serverPort.isNotEmpty) _serverPortController.text = serverPort;
      if (mobilePath.isNotEmpty) _mobilePathController.text = mobilePath;
      final floorOutputDir = (decoded['floorOutputDir'] ?? '').toString();
      if (floorOutputDir.isNotEmpty) {
        _floorOutputDirController.text = floorOutputDir;
      }
      _addLog(
        "已加载配置文件: ${file.path}\n"
        "FTP: ${_ftpHostController.text.trim()}:${_ftpPortController.text.trim()}\n"
        "前端路径: ${_frontendPathController.text.trim()}\n"
        "前端目录: ${_ftpFrontendDirController.text.trim()}\n"
        "后端路径: ${_backendPathController.text.trim()}\n"
        "后端目录: ${_ftpBackendDirController.text.trim()}\n",
      );
    } catch (e) {
      _addLog("读取配置文件失败: $e\n");
    }
  }

  Future<void> _saveFtpConfig() async {
    final file = File(AppConfig.ftpConfigPath);
    final config = <String, dynamic>{
      'host': _ftpHostController.text.trim(),
      'port': _ftpPort,
      'user': _ftpUserController.text.trim(),
      'pass': _ftpPassController.text,
      'frontendPath': _frontendPathController.text.trim(),
      'frontendDir': _ftpFrontendDirController.text.trim(),
      'backendPath': _backendPathController.text.trim(),
      'backendDir': _ftpBackendDirController.text.trim(),
      'sshUser': _sshUserController.text.trim(),
      'serverStartCmd': _serverStartCmdController.text.trim(),
      'serverPort': _serverPort,
      'mobilePath': _mobilePathController.text.trim(),
      'floorOutputDir': _floorOutputDirController.text.trim(),
    };
    try {
      await file.writeAsString(_yamlEncode(config));
      _addLog("配置已保存: ${file.path}\n");
    } catch (e) {
      _addLog("保存配置失败: $e\n");
    }
  }

  /// 将扁平的字符串键值对序列化为 YAML 文本（yaml 包仅提供解析，不含序列化）。
  /// 除 port 外的字段均以单引号包裹，避免密码等值被解析为数字/布尔。
  String _yamlEncode(Map<String, dynamic> config) {
    final lines = <String>[];
    config.forEach((key, value) {
      if (value is int) {
        lines.add('$key: $value');
      } else {
        lines.add("$key: '${value.toString().replaceAll("'", "''")}'");
      }
    });
    return '${lines.join('\n')}\n';
  }

  // ── 按钮 handler ──

  Future<void> _handleFrontend() async {
    setState(() {
      _isProcessing = true;
      _currentChannel = _LogChannel.frontend;
    });
    await runFrontend(
      _buildConfig(),
      (message) => _addLog(message, channel: _LogChannel.frontend),
    );
    setState(() => _isProcessing = false);
  }

  Future<void> _handleBackend() async {
    setState(() {
      _isProcessing = true;
      _currentChannel = _LogChannel.backend;
    });
    await runBackend(
      _buildConfig(),
      (message) => _addLog(message, channel: _LogChannel.backend),
    );
    setState(() => _isProcessing = false);
  }

  Future<void> _handleMobile() async {
    setState(() {
      _isProcessing = true;
      _currentChannel = _LogChannel.mobile;
    });
    await runMobile(
      _buildConfig(),
      (message) => _addLog(message, channel: _LogChannel.mobile),
    );
    setState(() => _isProcessing = false);
  }

  Future<void> _handleAndroidPackage() async {
    setState(() {
      _isProcessing = true;
      _currentChannel = _LogChannel.android;
    });
    await runMobileRename(
      _buildConfig(),
      (message) => _addLog(message, channel: _LogChannel.android),
    );
    setState(() => _isProcessing = false);
  }

  Future<void> _handleStartServer() async {
    setState(() {
      _isProcessing = true;
      _currentChannel = _LogChannel.serverCtl;
    });
    final p = await startLocalServer(
      _buildConfig(),
      _serverProcess,
      (message) => _addLog(message, channel: _LogChannel.serverCtl),
      serverLog: (line) => _addLog(line, channel: _LogChannel.server),
    );
    if (mounted) {
      setState(() {
        _serverProcess = p;
        _isServerRunning = true;
        _isProcessing = false;
      });
    }
  }

  Future<void> _handleStopServer() async {
    setState(() {
      _isProcessing = true;
      _currentChannel = _LogChannel.serverCtl;
    });
    final p = await stopLocalServer(
      _serverProcess,
      (message) => _addLog(message, channel: _LogChannel.serverCtl),
    );
    if (mounted) {
      setState(() {
        _serverProcess = p;
        _isServerRunning = false;
        _isProcessing = false;
      });
    }
  }

  /// 楼层管理页回写输出目录：更新内存并保存配置。
  Future<void> _handleFloorOutputSaved(String outputDir) async {
    _floorOutputDirController.text = outputDir;
    await _saveFtpConfig();
  }

  void _openFloorManager() {
    Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => FloorPage(
          initialOutputDir: _floorOutputDir,
          onOutputDirSaved: _handleFloorOutputSaved,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('打包上传助手'),
        actions: [
          IconButton(
            onPressed: _openFloorManager,
            icon: const Icon(Icons.apartment),
            tooltip: "楼层管理",
          ),
          IconButton(
            onPressed: () => Navigator.push(
              context,
              MaterialPageRoute(
                builder: (_) => SettingsPage(
                  ftpHostController: _ftpHostController,
                  ftpPortController: _ftpPortController,
                  ftpUserController: _ftpUserController,
                  ftpPassController: _ftpPassController,
                  ftpFrontendDirController: _ftpFrontendDirController,
                  ftpBackendDirController: _ftpBackendDirController,
                  frontendPathController: _frontendPathController,
                  backendPathController: _backendPathController,
                  sshUserController: _sshUserController,
                  serverStartCmdController: _serverStartCmdController,
                  serverPortController: _serverPortController,
                  mobilePathController: _mobilePathController,
                  floorOutputDirController: _floorOutputDirController,
                  onSave: _saveFtpConfig,
                  onHostChanged: _checkConnectivity,
                ),
              ),
            ),
            icon: const Icon(Icons.settings),
            tooltip: "设置",
          ),
          IconButton(
            onPressed: _clearAllLogs,
            icon: const Icon(Icons.delete_sweep),
            tooltip: "清空全部日志",
          ),
          Row(
            children: [
              Container(
                width: 12,
                height: 12,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: _isConnected ? Colors.green : Colors.red,
                  boxShadow: [
                    if (_isConnected)
                      BoxShadow(
                          color: Colors.green.withValues(alpha: 0.4),
                          blurRadius: 4,
                          spreadRadius: 2)
                  ],
                ),
              ),
              const SizedBox(width: 8),
              Text(_isConnected ? "$_ftpHost 在线" : "服务器离线",
                  style: TextStyle(
                      color: _isConnected ? Colors.green : Colors.red,
                      fontSize: 13)),
              const SizedBox(width: 16),
            ],
          )
        ],
      ),
      body: Padding(
        padding: const EdgeInsets.all(20.0),
        child: Column(
          children: [
            Row(
              children: [
                Expanded(
                  child: ElevatedButton.icon(
                    onPressed: (_isConnected && !_isProcessing)
                        ? _handleFrontend
                        : null,
                    icon: const Icon(Icons.cloud_upload),
                    label: const Text("上传前端"),
                    style: ElevatedButton.styleFrom(
                        padding: const EdgeInsets.symmetric(vertical: 20)),
                  ),
                ),
                const SizedBox(width: 20),
                Expanded(
                  child: ElevatedButton.icon(
                    onPressed: (_isConnected && !_isProcessing)
                        ? _handleBackend
                        : null,
                    icon: const Icon(Icons.storage),
                    label: const Text("上传后端并赋权"),
                    style: ElevatedButton.styleFrom(
                        padding: const EdgeInsets.symmetric(vertical: 20)),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 12),
            Row(
              children: [
                Expanded(
                  child: ElevatedButton.icon(
                    onPressed: !_isProcessing ? _handleMobile : null,
                    icon: const Icon(Icons.phone_android),
                    label: const Text("部署到移动设备"),
                    style: ElevatedButton.styleFrom(
                        padding: const EdgeInsets.symmetric(vertical: 20),
                        backgroundColor: Colors.green.shade700,
                        foregroundColor: Colors.white),
                  ),
                ),
                const SizedBox(width: 20),
                Expanded(
                  child: ElevatedButton.icon(
                    onPressed: (_isConnected && !_isProcessing)
                        ? _handleAndroidPackage
                        : null,
                    icon: const Icon(Icons.android),
                    label: const Text("打包安卓端部署服务器"),
                    style: ElevatedButton.styleFrom(
                        padding: const EdgeInsets.symmetric(vertical: 20),
                        backgroundColor: Colors.orange.shade700,
                        foregroundColor: Colors.white),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 12),
            Row(
              children: [
                Expanded(
                  child: OutlinedButton.icon(
                    onPressed: _openFloorManager,
                    icon: const Icon(Icons.apartment),
                    label: const Text("楼层管理（Chrome MCP / 户型图）"),
                    style: OutlinedButton.styleFrom(
                        padding: const EdgeInsets.symmetric(vertical: 18)),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 12),
            Row(
              children: [
                Expanded(
                  child: ElevatedButton.icon(
                    onPressed: (!_isProcessing && !_isServerRunning)
                        ? _handleStartServer
                        : null,
                    icon: const Icon(Icons.play_arrow),
                    label: const Text("启动后端"),
                    style: ElevatedButton.styleFrom(
                        padding: const EdgeInsets.symmetric(vertical: 20),
                        backgroundColor: Colors.green.shade800,
                        foregroundColor: Colors.white),
                  ),
                ),
                const SizedBox(width: 20),
                Expanded(
                  child: ElevatedButton.icon(
                    onPressed: (!_isProcessing && _isServerRunning)
                        ? _handleStopServer
                        : null,
                    icon: const Icon(Icons.stop),
                    label: const Text("停止后端"),
                    style: ElevatedButton.styleFrom(
                        padding: const EdgeInsets.symmetric(vertical: 20),
                        backgroundColor: Colors.red.shade700,
                        foregroundColor: Colors.white),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 20),
            if (_isProcessing) const LinearProgressIndicator(),
            const SizedBox(height: 20),
            Row(
              children: [
                const Text(
                  "运行日志:",
                  style: TextStyle(fontWeight: FontWeight.bold),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: SingleChildScrollView(
                    scrollDirection: Axis.horizontal,
                    child: Row(
                      children: [
                        for (final channel in _LogChannel.values)
                          Padding(
                            padding: const EdgeInsets.only(right: 6),
                            child: ChoiceChip(
                              label: Text(channel.label),
                              selected: _currentChannel == channel,
                              onSelected: (_) => setState(
                                () => _currentChannel = channel,
                              ),
                              visualDensity: VisualDensity.compact,
                              materialTapTargetSize:
                                  MaterialTapTargetSize.shrinkWrap,
                            ),
                          ),
                      ],
                    ),
                  ),
                ),
                IconButton(
                  onPressed: () async {
                    await Clipboard.setData(
                      ClipboardData(text: _logs[_currentChannel] ?? ''),
                    );
                    if (!context.mounted) return;
                    ScaffoldMessenger.of(context).showSnackBar(
                      SnackBar(
                        content: Text('已复制「${_currentChannel.label}」日志'),
                      ),
                    );
                  },
                  icon: const Icon(Icons.copy),
                  tooltip: "复制当前通道日志",
                ),
                IconButton(
                  onPressed: () => setState(() => _logs[_currentChannel] = ''),
                  icon: const Icon(Icons.delete_outline),
                  tooltip: "清空当前通道日志",
                ),
              ],
            ),
            const SizedBox(height: 10),
            Expanded(
              child: Container(
                width: double.infinity,
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: Colors.black87,
                  borderRadius: BorderRadius.circular(8),
                ),
                child: SelectionArea(
                  child: SingleChildScrollView(
                    child: SelectableText(
                      _logs[_currentChannel]!.isEmpty
                          ? '（暂无日志）'
                          : _logs[_currentChannel]!,
                      style: const TextStyle(
                        color: Colors.greenAccent,
                        fontFamily: 'monospace',
                        fontSize: 12,
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
