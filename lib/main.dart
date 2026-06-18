import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:open_filex/open_filex.dart';
import 'package:path_provider/path_provider.dart';
import 'package:path/path.dart' as p;
import 'package:permission_handler/permission_handler.dart';
import 'package:receive_sharing_intent/receive_sharing_intent.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite/sqflite.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:uuid/uuid.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  if (Platform.isWindows) {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  }
  runApp(const MyApp());
}

class MyApp extends StatelessWidget {
  const MyApp({super.key});
  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'YT DWLD',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(colorScheme: ColorScheme.fromSeed(seedColor: Colors.indigo)),
      home: const DownloaderHomePage(),
    );
  }
}

enum DownloadFormat { video, mp3 }
enum DownloadStatus { queued, downloading, completed, failed, cancelled }

class DownloadTask {
  DownloadTask({
    required this.id,
    required this.sourceUrl,
    required this.format,
    required this.createdAt,
    required this.status,
    this.title,
    this.filePath,
    this.folderUri,
    this.fileSizeBytes,
    this.error,
  });

  final String id;
  final String sourceUrl;
  final DownloadFormat format;
  final DateTime createdAt;
  final DownloadStatus status;
  final String? title;
  final String? filePath;
  final String? folderUri;
  final int? fileSizeBytes;
  final String? error;

  DownloadTask copyWith({
    DownloadStatus? status,
    String? title,
    String? filePath,
    String? folderUri,
    int? fileSizeBytes,
    String? error,
  }) => DownloadTask(
        id: id,
        sourceUrl: sourceUrl,
        format: format,
        createdAt: createdAt,
        status: status ?? this.status,
        title: title ?? this.title,
        filePath: filePath ?? this.filePath,
        folderUri: folderUri ?? this.folderUri,
        fileSizeBytes: fileSizeBytes ?? this.fileSizeBytes,
        error: error ?? this.error,
      );

  Map<String, Object?> toDbMap() => {
        'id': id,
        'source_url': sourceUrl,
        'format': format.name,
        'created_at': createdAt.toIso8601String(),
        'status': status.name,
        'title': title,
        'file_path': filePath,
        'folder_uri': folderUri,
        'file_size_bytes': fileSizeBytes,
        'error': error,
      };

  static DownloadTask fromDbMap(Map<String, Object?> map) => DownloadTask(
        id: map['id'] as String,
        sourceUrl: map['source_url'] as String,
        format: _safeFormat(map['format'] as String?),
        createdAt: DateTime.parse(map['created_at'] as String),
        status: _safeStatus(map['status'] as String?),
        title: map['title'] as String?,
        filePath: map['file_path'] as String?,
        folderUri: map['folder_uri'] as String?,
        fileSizeBytes: map['file_size_bytes'] as int?,
        error: map['error'] as String?,
      );

  static DownloadFormat _safeFormat(String? raw) {
    if (raw == null || raw.isEmpty) return DownloadFormat.video;
    try {
      return DownloadFormat.values.byName(raw);
    } catch (_) {
      return DownloadFormat.video;
    }
  }

  static DownloadStatus _safeStatus(String? raw) {
    if (raw == null || raw.isEmpty) return DownloadStatus.failed;
    try {
      return DownloadStatus.values.byName(raw);
    } catch (_) {
      return DownloadStatus.failed;
    }
  }
}

class HistoryDatabase {
  static const _dbName = 'download_history.db';
  static const _table = 'history';
  static const _schemaVersion = 4;
  Database? _db;

  Future<Database> get db async {
    if (_db != null) return _db!;
    final dbPath = await getDatabasesPath();
    _db = await openDatabase(
      p.join(dbPath, _dbName),
      version: _schemaVersion,
      onCreate: (db, _) async {
        await db.execute('''
          CREATE TABLE $_table(
            id TEXT PRIMARY KEY,
            source_url TEXT NOT NULL,
            format TEXT NOT NULL,
            created_at TEXT NOT NULL,
            status TEXT NOT NULL,
            title TEXT,
            file_path TEXT,
            folder_uri TEXT,
            file_size_bytes INTEGER,
            error TEXT
          )
        ''');
      },
      onUpgrade: (db, oldVersion, newVersion) async {
        final columns = await db.rawQuery("PRAGMA table_info($_table)");
        final existing = columns.map((e) => e['name']?.toString() ?? '').toSet();
        if (!existing.contains('file_size_bytes')) {
          await db.execute('ALTER TABLE $_table ADD COLUMN file_size_bytes INTEGER');
        }
        if (!existing.contains('error')) {
          await db.execute('ALTER TABLE $_table ADD COLUMN error TEXT');
        }
        if (!existing.contains('folder_uri')) {
          await db.execute('ALTER TABLE $_table ADD COLUMN folder_uri TEXT');
        }
      },
    );
    return _db!;
  }

  Future<List<DownloadTask>> loadAll() async {
    final rows = await (await db).query(_table, orderBy: 'created_at DESC');
    return rows.map(DownloadTask.fromDbMap).toList();
  }

  Future<void> save(DownloadTask task) async {
    await (await db).insert(_table, task.toDbMap(), conflictAlgorithm: ConflictAlgorithm.replace);
  }

  Future<void> clearAll() async {
    await (await db).delete(_table);
  }

  Future<void> deleteById(String id) async {
    await (await db).delete(_table, where: 'id = ?', whereArgs: [id]);
  }
}

class AppPrefs {
  static const _downloadDirKey = 'download_dir';
  static const _downloadDirUriKey = 'download_dir_uri';
  static const _permissionsDialogShown = 'permissions_dialog_shown';

  Future<String?> getDownloadDir() async => (await SharedPreferences.getInstance()).getString(_downloadDirKey);
  Future<String?> getDownloadDirUri() async => (await SharedPreferences.getInstance()).getString(_downloadDirUriKey);

  Future<void> setDownloadLocation({String? path, String? uri}) async {
    final prefs = await SharedPreferences.getInstance();
    if (path == null || path.isEmpty) {
      await prefs.remove(_downloadDirKey);
    } else {
      await prefs.setString(_downloadDirKey, path);
    }
    if (uri == null || uri.isEmpty) {
      await prefs.remove(_downloadDirUriKey);
    } else {
      await prefs.setString(_downloadDirUriKey, uri);
    }
  }

  Future<void> setDownloadDir(String? path) async => setDownloadLocation(path: path);

  Future<bool> isPermissionDialogShown() async =>
      (await SharedPreferences.getInstance()).getBool(_permissionsDialogShown) ?? false;
  Future<void> markPermissionDialogShown() async =>
      (await SharedPreferences.getInstance()).setBool(_permissionsDialogShown, true);
}

class LocalPythonService {
  static const _ch = MethodChannel('yt_share_downloader/local_python');
  final Map<String, Process> _activeDesktopProcesses = {};

  Future<Map<String, dynamic>?> pickDownloadFolder() async {
    if (!Platform.isAndroid) return null;
    final raw = await _ch.invokeMethod<Object?>('pickDownloadFolder');
    if (raw is! Map) return null;
    return Map<String, dynamic>.from(raw);
  }

  Future<bool> validateDownloadFolder({String? destinationDirectory, String? destinationUri}) async {
    if (!Platform.isAndroid) return false;
    final raw = await _ch.invokeMethod<Object?>('validateDownloadFolder', {
      'destinationDirectory': destinationDirectory,
      'destinationUri': destinationUri,
    });
    if (raw is! Map) return false;
    return raw['ok'] == true;
  }

  Future<String?> getDefaultAndroidDownloadDir() async {
    if (!Platform.isAndroid) return null;
    final raw = await _ch.invokeMethod<Object?>('getDefaultDownloadDir');
    if (raw is! Map) return null;
    return raw['path']?.toString();
  }

  Future<bool> openFileFolder({String? filePath, String? treeUri}) async {
    if (!Platform.isAndroid) return false;
    final raw = await _ch.invokeMethod<bool>('openFileFolder', {
      'filePath': filePath,
      'treeUri': treeUri,
    });
    return raw == true;
  }

  Future<Map<String, dynamic>> start({
    required String taskId,
    required String url,
    required DownloadFormat format,
    String? destinationDirectory,
    String? destinationUri,
  }) async {
    if (Platform.isAndroid) {
      final raw = await _ch.invokeMethod<String>('downloadWithYtDlp', {
        'taskId': taskId,
        'url': url,
        'format': format.name,
        'destinationDirectory': destinationDirectory,
        'destinationUri': destinationUri,
      });
      if (raw == null || raw.isEmpty) throw Exception('Пустой ответ от движка');
      return jsonDecode(raw) as Map<String, dynamic>;
    }
    if (Platform.isWindows) {
      return _startDesktop(
        taskId: taskId,
        url: url,
        format: format,
        destinationDirectory: destinationDirectory,
      );
    }
    throw UnsupportedError('Платформа не поддерживается');
  }

  Future<void> cancel(String taskId) async {
    if (Platform.isAndroid) {
      await _ch.invokeMethod('cancelDownload', {'taskId': taskId});
      return;
    }
    if (Platform.isWindows) {
      final process = _activeDesktopProcesses.remove(taskId);
      process?.kill(ProcessSignal.sigterm);
      return;
    }
    throw UnsupportedError('Платформа не поддерживается');
  }

  Future<Map<String, dynamic>> _startDesktop({
    required String taskId,
    required String url,
    required DownloadFormat format,
    String? destinationDirectory,
  }) async {
    final targetDir = _resolveDesktopTargetDir(destinationDirectory);
    await Directory(targetDir).create(recursive: true);
    final outTemplate = p.join(targetDir, '%(title).180B.%(ext)s');
    final isMp3 = format == DownloadFormat.mp3;
    final formatArg = isMp3 ? 'bestaudio/best' : 'best[ext=mp4]/best';
    final baseArgs = <String>[
      '--no-playlist',
      '--socket-timeout',
      '20',
      '--retries',
      '2',
      '--extractor-retries',
      '2',
      '--no-check-certificate',
      '-f',
      formatArg,
      if (isMp3) ...[
        '-x',
        '--audio-format',
        'mp3',
        '--audio-quality',
        '0',
      ],
      '-o',
      outTemplate,
      '--print-json',
      '--no-progress',
      url,
    ];

    Process? process;
    Object? firstError;
    try {
      process = await Process.start('yt-dlp', baseArgs);
    } catch (e) {
      firstError = e;
    }
    if (process == null) {
      try {
        process = await Process.start('python', ['-m', 'yt_dlp', ...baseArgs]);
      } catch (_) {}
    }
    if (process == null) {
      throw Exception('yt-dlp не найден в PATH. Установите yt-dlp или Python+yt_dlp. $firstError');
    }

    _activeDesktopProcesses[taskId] = process;
    final out = await utf8.decoder.bind(process.stdout).join();
    final err = await utf8.decoder.bind(process.stderr).join();
    final code = await process.exitCode;
    _activeDesktopProcesses.remove(taskId);

    if (code != 0) {
      final message = err.trim().isNotEmpty ? err.trim() : 'yt-dlp завершился с кодом $code';
      return {'ok': false, 'error': message};
    }
    final payload = _extractDesktopPayload(out);
    if (payload == null) {
      return {'ok': false, 'error': 'Не удалось разобрать ответ yt-dlp'};
    }
    return payload;
  }

  String _resolveDesktopTargetDir(String? preferred) {
    if (preferred != null && preferred.trim().isNotEmpty) return preferred.trim();
    final userProfile = Platform.environment['USERPROFILE'];
    if (userProfile != null && userProfile.isNotEmpty) {
      return p.join(userProfile, 'Downloads', 'YtShareDownloader');
    }
    return p.join(Directory.current.path, 'downloads');
  }

  Map<String, dynamic>? _extractDesktopPayload(String stdoutText) {
    final jsonLines = stdoutText
        .split(RegExp(r'[\r\n]+'))
        .map((e) => e.trim())
        .where((e) => e.startsWith('{') && e.endsWith('}'))
        .toList();
    if (jsonLines.isEmpty) return null;
    try {
      final info = jsonDecode(jsonLines.last) as Map<String, dynamic>;
      final requested = info['requested_downloads'];
      String? filePath;
      int? sizeBytes;
      if (requested is List && requested.isNotEmpty && requested.first is Map) {
        final first = requested.first as Map;
        filePath = first['filepath']?.toString();
        final size = first['filesize'];
        if (size is int) sizeBytes = size;
      }
      filePath ??= info['_filename']?.toString();
      final fallbackSize = info['filesize'];
      if (sizeBytes == null && fallbackSize is int) sizeBytes = fallbackSize;
      return {
        'ok': true,
        'title': info['title']?.toString(),
        'filePath': filePath,
        'sizeBytes': sizeBytes,
      };
    } catch (_) {
      return null;
    }
  }
}

class DownloaderHomePage extends StatefulWidget {
  const DownloaderHomePage({super.key});
  @override
  State<DownloaderHomePage> createState() => _DownloaderHomePageState();
}

class _DownloaderHomePageState extends State<DownloaderHomePage> {
  final _db = HistoryDatabase();
  final _prefs = AppPrefs();
  final _python = LocalPythonService();
  final _uuid = const Uuid();
  final _linkController = TextEditingController();

  StreamSubscription? _shareSub;
  Timer? _previewDebounce;
  final _historyTasks = <DownloadTask>[];
  final _sessionTasks = <DownloadTask>[];
  DownloadFormat _format = DownloadFormat.video;
  String? _downloadDir;
  String? _downloadDirUri;
  String? _activeTaskId;
  bool _isReady = false;
  String? _clipboardUrl;
  String? _previewTitle;
  String? _previewImageUrl;
  bool _isPreviewLoading = false;

  @override
  void initState() {
    super.initState();
    _init();
  }

  Future<void> _init() async {
    try {
      _historyTasks.addAll(await _db.loadAll().timeout(const Duration(seconds: 5)));
      if (Platform.isAndroid) {
        final savedPath = await _prefs.getDownloadDir();
        final savedUri = await _prefs.getDownloadDirUri();
        if (await _python.validateDownloadFolder(
          destinationDirectory: savedPath,
          destinationUri: savedUri,
        )) {
          _downloadDir = savedPath;
          _downloadDirUri = savedUri;
        } else {
          _downloadDir = await _python.getDefaultAndroidDownloadDir() ?? await _resolveDefaultDownloadDir();
          _downloadDirUri = null;
        }
      } else {
        final saved = await _prefs.getDownloadDir();
        if (saved != null && saved.isNotEmpty && await _ensureWritableDirectory(saved)) {
          _downloadDir = saved;
        } else {
          _downloadDir = await _resolveDefaultDownloadDir();
          await _ensureWritableDirectory(_downloadDir!);
        }
      }
      await _readClipboardPreview();
      _listenShareIntent();
      await _askPermissionsFirstLaunch();
    } catch (_) {
      // do not block UI
    } finally {
      if (mounted) setState(() => _isReady = true);
    }
  }

  Future<void> _askPermissionsFirstLaunch() async {
    if (!Platform.isAndroid) return;
    if (await _prefs.isPermissionDialogShown()) return;
    if (!mounted) return;
    await showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (_) => AlertDialog(
        title: const Text('Разрешения'),
        content: const Text(
          'Для фоновой загрузки и уведомлений приложению нужно разрешение на уведомления.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: const Text('Продолжить'),
          )
        ],
      ),
    );
    await Permission.notification.request();
    await _prefs.markPermissionDialogShown();
  }

  Future<void> _readClipboardPreview() async {
    final data = await Clipboard.getData('text/plain');
    final text = data?.text?.trim();
    if (text != null && (text.contains('youtube.com') || text.contains('youtu.be'))) {
      _clipboardUrl = text;
      unawaited(_fetchYoutubePreview(text));
    }
  }

  void _listenShareIntent() {
    if (!Platform.isAndroid) return;
    _shareSub = ReceiveSharingIntent.instance.getMediaStream().listen((items) {
      final link = _extractYoutube(items);
      if (link != null) {
        _linkController.text = link;
        unawaited(_fetchYoutubePreview(link));
        if (mounted) setState(() {});
      }
    });
    ReceiveSharingIntent.instance.getInitialMedia().then((items) async {
      final link = _extractYoutube(items);
      if (link != null && _linkController.text.isEmpty) {
        _linkController.text = link;
        unawaited(_fetchYoutubePreview(link));
        await ReceiveSharingIntent.instance.reset();
        if (mounted) setState(() {});
      }
    });
  }

  String? _extractYoutube(List<SharedMediaFile> items) {
    for (final item in items) {
      final c = item.path.trim();
      if (c.contains('youtube.com') || c.contains('youtu.be')) return c;
    }
    return null;
  }

  Future<void> _pickDirectory() async {
    try {
      if (Platform.isAndroid) {
        final result = await _python.pickDownloadFolder();
        if (result == null) return;
        if (result['ok'] != true) {
          _snack(result['error']?.toString() ?? 'Нет доступа к папке');
          return;
        }
        final uri = result['uri']?.toString();
        if (uri == null || uri.isEmpty) {
          _snack('Не удалось получить доступ к папке');
          return;
        }
        final label = result['pathHint']?.toString() ?? result['label']?.toString() ?? uri;
        await _prefs.setDownloadLocation(path: label, uri: uri);
        if (!mounted) return;
        setState(() {
          _downloadDir = label;
          _downloadDirUri = uri;
        });
        _snack('Папка загрузки: $label');
        return;
      }

      final initial = _downloadDir ?? await _resolveDefaultDownloadDir();
      final selected = await FilePicker.platform.getDirectoryPath(
        dialogTitle: 'Папка для загрузки',
        initialDirectory: initial,
      );
      if (selected == null) return;

      if (!await _ensureWritableDirectory(selected)) {
        _snack('Нет доступа к папке: $selected');
        return;
      }

      await _prefs.setDownloadLocation(path: selected);
      if (!mounted) return;
      setState(() {
        _downloadDir = selected;
        _downloadDirUri = null;
      });
      _snack('Папка загрузки сохранена');
    } catch (e) {
      _snack('Не удалось открыть выбор папки: $e');
    }
  }

  Future<String> _resolveDefaultDownloadDir() async {
    if (Platform.isWindows) {
      final downloads = await getDownloadsDirectory();
      if (downloads != null) {
        return p.join(downloads.path, 'YtShareDownloader');
      }
      final userProfile = Platform.environment['USERPROFILE'] ?? Directory.current.path;
      return p.join(userProfile, 'Downloads', 'YtShareDownloader');
    }
    if (Platform.isAndroid) {
      final downloads = await getDownloadsDirectory();
      if (downloads != null) {
        return p.join(downloads.path, 'YtShareDownloader');
      }
      final external = await getExternalStorageDirectory();
      if (external != null) {
        return p.join(external.path, 'downloads');
      }
      return '/storage/emulated/0/Download/YtShareDownloader';
    }
    return p.join(Directory.current.path, 'downloads');
  }

  Future<bool> _ensureWritableDirectory(String path) async {
    try {
      final dir = Directory(path);
      if (!await dir.exists()) {
        await dir.create(recursive: true);
      }
      final testFile = File(p.join(path, '.write_test_${DateTime.now().millisecondsSinceEpoch}'));
      await testFile.writeAsString('ok');
      await testFile.delete();
      return true;
    } catch (_) {
      return false;
    }
  }

  void _onLinkChanged(String value) {
    final url = value.trim();
    _previewDebounce?.cancel();
    if (url.isEmpty || (!url.contains('youtube.com') && !url.contains('youtu.be'))) {
      if (mounted) {
        setState(() {
          _previewTitle = null;
          _previewImageUrl = null;
          _isPreviewLoading = false;
        });
      }
      return;
    }
    _previewDebounce = Timer(const Duration(milliseconds: 500), () {
      unawaited(_fetchYoutubePreview(url));
    });
  }

  Future<void> _fetchYoutubePreview(String url) async {
    if (!mounted) return;
    setState(() => _isPreviewLoading = true);
    try {
      final client = HttpClient();
      client.connectionTimeout = const Duration(seconds: 10);
      final endpoints = <Uri>[
        Uri.parse('https://www.youtube.com/oembed?url=${Uri.encodeComponent(url)}&format=json'),
        Uri.parse('https://noembed.com/embed?url=${Uri.encodeComponent(url)}'),
      ];

      Map<String, dynamic>? data;
      for (final uri in endpoints) {
        final req = await client.getUrl(uri);
        req.headers.set(HttpHeaders.userAgentHeader, 'Mozilla/5.0 (Android) AppleWebKit/537.36');
        final resp = await req.close();
        final body = await utf8.decoder.bind(resp).join();
        if (resp.statusCode < 200 || resp.statusCode >= 300) {
          continue;
        }
        final parsed = jsonDecode(body);
        if (parsed is Map<String, dynamic>) {
          data = parsed;
          break;
        }
      }
      client.close();
      if (data == null) {
        if (mounted) {
          setState(() => _isPreviewLoading = false);
        }
        return;
      }
      final safeData = data;
      if (!mounted) return;
      setState(() {
        _previewTitle = safeData['title']?.toString();
        _previewImageUrl = safeData['thumbnail_url']?.toString();
        _isPreviewLoading = false;
      });
    } catch (_) {
      if (mounted) setState(() => _isPreviewLoading = false);
    }
  }

  Future<void> _startDownload() async {
    if (_activeTaskId != null) {
      _snack('Сначала завершите текущую загрузку.');
      return;
    }
    final url = _linkController.text.trim();
    if (url.isEmpty) {
      _snack('Ссылка еще не введена.');
      return;
    }
    if (!url.contains('youtube.com') && !url.contains('youtu.be')) {
      _snack('Нужна ссылка YouTube.');
      return;
    }

    final destination = _downloadDir ?? await _resolveDefaultDownloadDir();
    if (Platform.isAndroid) {
      if (_downloadDirUri == null &&
          !await _python.validateDownloadFolder(destinationDirectory: destination)) {
        _snack('Нет доступа к папке загрузки. Выберите папку через «Выбрать».');
        return;
      }
    } else if (!await _ensureWritableDirectory(destination)) {
      _snack('Нет доступа к папке загрузки: $destination');
      return;
    }

    final task = DownloadTask(
      id: _uuid.v4(),
      sourceUrl: url,
      format: _format,
      createdAt: DateTime.now(),
      status: DownloadStatus.downloading,
    );
    setState(() {
      _activeTaskId = task.id;
      _sessionTasks.insert(0, task);
      if (_sessionTasks.length > 3) {
        _sessionTasks.removeRange(3, _sessionTasks.length);
      }
    });

    try {
      final payload = await _python
          .start(
            taskId: task.id,
            url: url,
            format: _format,
            destinationDirectory: destination,
            destinationUri: _downloadDirUri,
          )
          .timeout(const Duration(minutes: 10));
      final ok = payload['ok'] as bool? ?? false;
      if (_activeTaskId != task.id) return;
      if (!ok) {
        final err = payload['error']?.toString() ?? 'Ошибка загрузки';
        if (err.contains('cancelled_by_user')) {
          await _setTask(task.id, DownloadStatus.cancelled, error: 'Остановлено пользователем');
        } else {
          await _setTask(task.id, DownloadStatus.failed, error: err);
        }
      } else {
        final filePath = payload['filePath'] as String?;
        final displayPath = payload['displayPath'] as String?;
        final folderUri = payload['folderUri'] as String? ?? _downloadDirUri;
        final size = (payload['sizeBytes'] as num?)?.toInt();
        await _setTask(
          task.id,
          DownloadStatus.completed,
          title: payload['title'] as String?,
          filePath: filePath ?? displayPath,
          folderUri: folderUri,
          fileSizeBytes: size,
        );
        if (displayPath != null) {
          _snack('Сохранено: $displayPath');
        }
      }
    } on TimeoutException {
      await _setTask(task.id, DownloadStatus.failed, error: 'Таймаут загрузки');
    } catch (e) {
      await _setTask(task.id, DownloadStatus.failed, error: e.toString());
    } finally {
      if (mounted && _activeTaskId == task.id) setState(() => _activeTaskId = null);
    }
  }

  Future<void> _clearHistory() async {
    await _db.clearAll();
    if (!mounted) return;
    setState(() => _historyTasks.clear());
  }

  Future<void> _removeHistoryItem(String id) async {
    await _db.deleteById(id);
    if (!mounted) return;
    setState(() {
      _historyTasks.removeWhere((e) => e.id == id);
      _sessionTasks.removeWhere((e) => e.id == id);
      if (_activeTaskId == id) _activeTaskId = null;
    });
  }

  Future<void> _openDownloadFolder(DownloadTask task) async {
    final originalPath = task.filePath?.trim();
    if (originalPath == null || originalPath.isEmpty) {
      if (_downloadDir != null && _downloadDir!.isNotEmpty) {
        await _openFolderPath(_downloadDir!);
        return;
      }
      _snack('Папка не найдена');
      return;
    }

    if (Platform.isAndroid) {
      final ok = await _python.openFileFolder(
        filePath: originalPath,
        treeUri: task.folderUri ?? _downloadDirUri,
      );
      if (!ok) {
        _snack('Не удалось открыть папку');
      }
      return;
    }

    if (Platform.isWindows) {
      final expectedExtension = task.format == DownloadFormat.mp3 ? '.mp3' : '.mp4';
      final resolvedPath = await _resolvePathForTask(originalPath, expectedExtension);
      if (resolvedPath != null && await File(resolvedPath).exists()) {
        await Process.run('explorer', ['/select,', resolvedPath]);
        return;
      }
      final folder = p.dirname(resolvedPath ?? originalPath);
      if (folder.isNotEmpty && await Directory(folder).exists()) {
        await Process.run('explorer', [folder]);
        return;
      }
      if (_downloadDir != null && await Directory(_downloadDir!).exists()) {
        await Process.run('explorer', [_downloadDir!]);
        return;
      }
      _snack('Папка не найдена');
    }
  }

  Future<void> _openFolderPath(String folderPath) async {
    if (Platform.isWindows) {
      await Process.run('explorer', [folderPath]);
      return;
    }
    if (Platform.isAndroid) {
      final ok = await _python.openFileFolder(filePath: folderPath, treeUri: _downloadDirUri);
      if (!ok) _snack('Не удалось открыть папку');
    }
  }

  Future<void> _openDownloadedFile(DownloadTask task) async {
    final originalPath = task.filePath?.trim();
    if (originalPath == null || originalPath.isEmpty) {
      _snack('Файл не найден');
      return;
    }

    if (originalPath.startsWith('content://')) {
      final result = await OpenFilex.open(originalPath);
      if (result.type != ResultType.done) {
        _snack('Не удалось открыть файл: ${result.message}');
      }
      return;
    }

    final expectedExtension = task.format == DownloadFormat.mp3 ? '.mp3' : '.mp4';
    final resolvedPath = await _resolvePathForTask(originalPath, expectedExtension);
    if (resolvedPath == null || resolvedPath.trim().isEmpty) {
      _snack('Файл не найден');
      return;
    }
    final file = File(resolvedPath);
    if (!await file.exists()) {
      _snack('Файл не существует: $resolvedPath');
      return;
    }
    final result = await OpenFilex.open(resolvedPath);
    if (result.type != ResultType.done) {
      _snack('Не удалось открыть файл: ${result.message}');
    }
  }

  Future<String?> _resolvePathForTask(String? originalPath, String expectedExt) async {
    if (originalPath == null || originalPath.trim().isEmpty) return null;
    final trimmed = originalPath.trim();
    final direct = File(trimmed);
    if (await direct.exists()) {
      if (p.extension(trimmed).toLowerCase() == expectedExt) return trimmed;
      final swapped = p.setExtension(trimmed, expectedExt);
      if (await File(swapped).exists()) return swapped;
      return trimmed;
    }

    final swapped = p.setExtension(trimmed, expectedExt);
    if (await File(swapped).exists()) return swapped;

    final dirPath = p.dirname(trimmed);
    final baseName = p.basenameWithoutExtension(trimmed).toLowerCase();
    try {
      final dir = Directory(dirPath);
      if (await dir.exists()) {
        await for (final entity in dir.list(followLinks: false)) {
          if (entity is! File) continue;
          final ext = p.extension(entity.path).toLowerCase();
          final name = p.basenameWithoutExtension(entity.path).toLowerCase();
          if (ext == expectedExt && name == baseName) {
            return entity.path;
          }
        }
      }
    } catch (_) {}
    return null;
  }

  Future<void> _stopActiveDownload() async {
    final id = _activeTaskId;
    if (id == null) return;
    try {
      await _python.cancel(id);
      await _setTask(id, DownloadStatus.cancelled, error: 'Остановлено пользователем');
    } finally {
      if (mounted) setState(() => _activeTaskId = null);
    }
  }

  Future<void> _setTask(
    String id,
    DownloadStatus status, {
    String? title,
    String? filePath,
    String? folderUri,
    int? fileSizeBytes,
    String? error,
  }) async {
    final idx = _sessionTasks.indexWhere((e) => e.id == id);
    if (idx < 0) return;
    final updated = _sessionTasks[idx].copyWith(
      status: status,
      title: title,
      filePath: filePath,
      folderUri: folderUri,
      fileSizeBytes: fileSizeBytes,
      error: error,
    );
    if (mounted) {
      setState(() {
        _sessionTasks[idx] = updated;
        if (_sessionTasks.length > 3) {
          _sessionTasks.removeRange(3, _sessionTasks.length);
        }
      });
    }
    final hIdx = _historyTasks.indexWhere((e) => e.id == id);
    if (hIdx >= 0) {
      _historyTasks[hIdx] = updated;
    } else {
      _historyTasks.insert(0, updated);
    }
    await _db.save(updated);
  }

  void _snack(String msg) => ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(msg)));

  String _status(DownloadStatus s) {
    switch (s) {
      case DownloadStatus.queued:
        return 'в очереди';
      case DownloadStatus.downloading:
        return 'загружается';
      case DownloadStatus.completed:
        return 'готово';
      case DownloadStatus.failed:
        return 'ошибка';
      case DownloadStatus.cancelled:
        return 'остановлено';
    }
  }

  String _bytes(int? b) {
    if (b == null || b <= 0) return 'неизвестно';
    const kb = 1024, mb = kb * 1024;
    if (b >= mb) return '${(b / mb).toStringAsFixed(2)} MB';
    if (b >= kb) return '${(b / kb).toStringAsFixed(1)} KB';
    return '$b B';
  }

  String _dt(DateTime d) =>
      '${d.day.toString().padLeft(2, '0')}.${d.month.toString().padLeft(2, '0')}.${d.year} ${d.hour.toString().padLeft(2, '0')}:${d.minute.toString().padLeft(2, '0')}';

  @override
  void dispose() {
    _shareSub?.cancel();
    _previewDebounce?.cancel();
    _linkController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (!_isReady) return const Scaffold(body: Center(child: CircularProgressIndicator()));

    final isDownloading = _activeTaskId != null;
    return Scaffold(
      appBar: AppBar(
        title: const Text('YT DWLD'),
        centerTitle: true,
        actions: [
          Builder(
            builder: (ctx) => IconButton(
              icon: const Icon(Icons.history),
              onPressed: () => Scaffold.of(ctx).openEndDrawer(),
            ),
          )
        ],
      ),
      endDrawer: Drawer(
        child: SafeArea(
          child: ListView(
            padding: const EdgeInsets.all(12),
            children: [
              Row(
                children: [
                  const Expanded(
                    child: Text('История загрузок', style: TextStyle(fontSize: 18, fontWeight: FontWeight.w700)),
                  ),
                  TextButton.icon(
                    onPressed: _historyTasks.isEmpty ? null : _clearHistory,
                    icon: const Icon(Icons.delete_sweep_outlined),
                    label: const Text('Очистить'),
                  ),
                ],
              ),
              const SizedBox(height: 6),
              if (_historyTasks.isEmpty) const Text('Пока пусто'),
              ..._historyTasks.map((t) => Card(
                    child: ListTile(
                      title: Text(t.title ?? t.sourceUrl, maxLines: 1, overflow: TextOverflow.ellipsis),
                      subtitle: Text('${_dt(t.createdAt)}\n${_status(t.status)} • ${_bytes(t.fileSizeBytes)}'
                          '${t.error == null ? '' : '\n${t.error}'}'),
                      isThreeLine: true,
                      onTap: t.status == DownloadStatus.completed ? () => _openDownloadFolder(t) : null,
                      trailing: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          IconButton(
                            tooltip: 'Открыть файл',
                            onPressed: t.status == DownloadStatus.completed ? () => _openDownloadedFile(t) : null,
                            icon: const Icon(Icons.play_circle_outline),
                          ),
                          IconButton(
                            tooltip: 'Удалить',
                            onPressed: () => _removeHistoryItem(t.id),
                            icon: const Icon(Icons.close),
                          ),
                        ],
                      ),
                    ),
                  )),
            ],
          ),
        ),
      ),
      body: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          children: [
            InkWell(
              onTap: _pickDirectory,
              borderRadius: BorderRadius.circular(8),
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 4),
                child: Row(
                  children: [
                    const Icon(Icons.folder_open),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            'Папка: ${_downloadDir ?? ''}',
                            overflow: TextOverflow.ellipsis,
                          ),
                          if (Platform.isAndroid)
                            Text(
                              'Выберите подпапку (Download, Movies и т.д.). Корень памяти недоступен.',
                              style: Theme.of(context).textTheme.bodySmall,
                            ),
                        ],
                      ),
                    ),
                    TextButton.icon(
                      onPressed: _pickDirectory,
                      icon: const Icon(Icons.edit_outlined, size: 18),
                      label: const Text('Выбрать'),
                    ),
                  ],
                ),
              ),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: _linkController,
              autocorrect: false,
              enableSuggestions: false,
              onChanged: _onLinkChanged,
              decoration: InputDecoration(
                labelText: 'Ссылка на YouTube',
                hintText: 'Ссылка еще не введена',
                border: const OutlineInputBorder(),
                suffixIcon: _linkController.text.trim().isEmpty
                    ? null
                    : IconButton(
                        icon: const Icon(Icons.clear),
                        onPressed: () {
                          setState(() => _linkController.clear());
                          _onLinkChanged('');
                        },
                      ),
              ),
            ),
            if (_isPreviewLoading) const LinearProgressIndicator(),
            if (_previewTitle != null || _previewImageUrl != null)
              Card(
                margin: const EdgeInsets.only(top: 8),
                child: Padding(
                  padding: const EdgeInsets.all(8),
                  child: Row(
                    children: [
                      Container(
                        width: 96,
                        height: 54,
                        color: Colors.black12,
                        child: _previewImageUrl == null
                            ? const Icon(Icons.ondemand_video)
                            : Image.network(
                                _previewImageUrl!,
                                fit: BoxFit.cover,
                                errorBuilder: (_, __, ___) => const Icon(Icons.ondemand_video),
                              ),
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              _previewTitle ?? 'Название недоступно',
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(fontWeight: FontWeight.w600),
                            ),
                            const SizedBox(height: 4),
                            Text(
                              _linkController.text.trim(),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: Theme.of(context).textTheme.bodySmall,
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            if (_linkController.text.trim().isEmpty && _clipboardUrl != null)
              Align(
                alignment: Alignment.centerLeft,
                child: TextButton.icon(
                  onPressed: () {
                    setState(() => _linkController.text = _clipboardUrl!);
                    _onLinkChanged(_clipboardUrl!);
                  },
                  icon: const Icon(Icons.paste),
                  label: const Text('Вставить ссылку из буфера'),
                ),
              ),
            const SizedBox(height: 8),
            SegmentedButton<DownloadFormat>(
              segments: const [
                ButtonSegment(value: DownloadFormat.video, label: Text('Скачать ВИДЕО')),
                ButtonSegment(value: DownloadFormat.mp3, label: Text('Скачать MP3')),
              ],
              selected: {_format},
              onSelectionChanged: (v) => setState(() => _format = v.first),
            ),
            const SizedBox(height: 12),
            Row(
              children: [
                Expanded(
                  child: FilledButton.icon(
                    onPressed: isDownloading ? null : _startDownload,
                    icon: const Icon(Icons.download),
                    label: Text(isDownloading ? 'Загрузка...' : 'Начать загрузку'),
                  ),
                ),
                const SizedBox(width: 8),
                OutlinedButton.icon(
                  onPressed: isDownloading ? _stopActiveDownload : null,
                  icon: const Icon(Icons.stop_circle_outlined),
                  label: const Text('Стоп'),
                ),
              ],
            ),
            const SizedBox(height: 12),
            Align(
              alignment: Alignment.centerLeft,
              child: Text(
                'Активная и последние загрузки',
                style: Theme.of(context).textTheme.titleMedium,
              ),
            ),
            const SizedBox(height: 8),
            ..._sessionTasks.take(3).map(
              (t) {
                final isActive = t.id == _activeTaskId && t.status == DownloadStatus.downloading;
                final isCompleted = t.status == DownloadStatus.completed;
                final mbText = t.fileSizeBytes == null ? '? mb' : '${(t.fileSizeBytes! / (1024 * 1024)).toStringAsFixed(2)} mb';
                return Card(
                child: ListTile(
                  title: Text(t.title ?? t.sourceUrl, maxLines: 1, overflow: TextOverflow.ellipsis),
                  subtitle: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text('${_status(t.status)} • $mbText'),
                      if (isActive) ...[
                        const SizedBox(height: 6),
                        const LinearProgressIndicator(),
                      ],
                    ],
                  ),
                  onTap: isCompleted ? () => _openDownloadFolder(t) : null,
                  trailing: isCompleted
                      ? IconButton(
                          tooltip: 'Открыть файл',
                          onPressed: () => _openDownloadedFile(t),
                          icon: const Icon(Icons.play_circle_outline),
                        )
                      : null,
                ),
              );
              },
            ),
          ],
        ),
      ),
    );
  }
}
