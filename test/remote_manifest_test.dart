import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_upload/actions/remote_manifest.dart';

void main() {
  group('SSH 路径解析', () {
    test('从后端二进制目录推导站点根', () {
      expect(
        sshRootHintFromBinDir('/xp/www/api.flutter.gold/bin'),
        '/xp/www',
      );
      expect(sshRootHintFromBinDir(null), isNull);
    });

    test('FTP 根相对路径按站点根转成绝对路径', () {
      expect(
        resolveRemoteDirForSsh('api.flutter.gold/bin', rootHint: '/xp/www'),
        '/xp/www/api.flutter.gold/bin',
      );
      expect(
        resolveRemoteDirForSsh('flutter.gold/', rootHint: '/xp/www'),
        '/xp/www/flutter.gold',
      );
      expect(resolveRemoteDirForSsh('relative/path'), isNull);
      expect(resolveRemoteDirForSsh('/already/absolute'), '/already/absolute');
    });
  });

  group('buildRemoteHashCommand', () {
    test('路径含空格时用单引号包裹', () {
      expect(
        buildRemoteHashCommand('/srv/a b/bin'),
        "find '/srv/a b/bin' -type f -exec sha256sum {} + 2>/dev/null",
      );
    });

    test('路径含单引号时转义，避免命令注入/截断', () {
      final cmd = buildRemoteHashCommand("/srv/o'brien/bin");
      expect(cmd, contains(r"o'\''brien"));
    });

    test('空路径返回空命令', () {
      expect(buildRemoteHashCommand('  '), '');
    });
  });

  group('parseRemoteHashOutput', () {
    const hash =
        'ABCDEF0123456789ABCDEF0123456789ABCDEF0123456789ABCDEF0123456789';

    test('按相对路径解析，忽略前缀与大小写差异', () {
      final out = '$hash  /srv/api/bin/data/floor_maps/a b.json\n'
          '$hash  /srv/api/bin/server\n';
      final parsed = parseRemoteHashOutput(out, '/srv/api/bin/');
      expect(parsed.length, 2);
      expect(parsed['data/floor_maps/a b.json'], hash.toLowerCase());
      expect(parsed['server'], hash.toLowerCase());
    });

    test('忽略非法行与 sha256sum 转义行', () {
      final out = 'not a hash  /srv/api/bin/x\n'
          r"\\123  /srv/api/bin/weird\name"
          '\n';
      final parsed = parseRemoteHashOutput(out, '/srv/api/bin');
      expect(parsed, isEmpty);
    });
  });

  group('needsUpload', () {
    const h =
        'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';

    test('无清单时必须上传', () {
      expect(needsUpload(null, 'a.json', h), isTrue);
    });

    test('哈希一致时跳过', () {
      expect(needsUpload({'a.json': h}, 'a.json', h.toUpperCase()), isFalse);
    });

    test('缺失或哈希变化时上传，Windows 路径按 POSIX 匹配', () {
      expect(needsUpload({'a.json': h}, 'b.json', h), isTrue);
      expect(needsUpload({'dir/a.json': h}, r'dir\a.json', 'bbbb'), isTrue);
    });
  });

  test('fileSha256 返回文件内容的 SHA256', () async {
    final dir = await Directory.systemTemp.createTemp('flutter_upload_hash_');
    try {
      final file = File('${dir.path}/hello.txt');
      await file.writeAsString('hello');
      final expected = sha256.convert(utf8.encode('hello')).toString();
      expect(await fileSha256(file), expected);
    } finally {
      await dir.delete(recursive: true);
    }
  });
}
