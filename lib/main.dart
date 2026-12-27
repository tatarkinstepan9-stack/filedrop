import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:qr_flutter/qr_flutter.dart';

void main() => runApp(const MyApp());

class MyApp extends StatelessWidget {
  const MyApp({super.key});
  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'FileDrop',
      debugShowCheckedModeBanner: false,
      theme: ThemeData.dark(useMaterial3: true).copyWith(
        colorScheme: ColorScheme.fromSeed(
          seedColor: const Color(0xFF5B8CFF),
          brightness: Brightness.dark,
        ),
      ),
      home: const HomePage(),
    );
  }
}

class HomePage extends StatefulWidget {
  const HomePage({super.key});
  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> with SingleTickerProviderStateMixin {
  late final TabController _tab;
  @override
  void initState() {
    super.initState();
    _tab = TabController(length: 2, vsync: this);
  }
  @override
  void dispose() { _tab.dispose(); super.dispose(); }
  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('FileDrop'),
        bottom: TabBar(
          controller: _tab,
          tabs: const [
            Tab(icon: Icon(Icons.download), text: 'Принять'),
            Tab(icon: Icon(Icons.upload), text: 'Отправить'),
          ],
        ),
      ),
      body: TabBarView(
        controller: _tab,
        children: const [ReceiverTab(), SenderTab()],
      ),
    );
  }
}

// ========================================================================
//  ПРИЁМНИК — запускает HTTP-сервер на порту 8080
// ========================================================================
class ReceiverTab extends StatefulWidget {
  const ReceiverTab({super.key});
  @override
  State<ReceiverTab> createState() => _ReceiverTabState();
}

class _ReceiverTabState extends State<ReceiverTab> {
  HttpServer? _server;
  bool _running = false;
  List<String> _ips = [];
  List<File> _files = [];
  String _clip = '';
  String _savePath = '';

  @override
  void initState() {
    super.initState();
    _loadIps();
    _initPath();
  }

  @override
  void dispose() { _server?.close(force: true); super.dispose(); }

  Future<Directory> _saveDir() async {
    if (Platform.isAndroid || Platform.isIOS) {
      final d = await getApplicationDocumentsDirectory();
      final sub = Directory(p.join(d.path, 'FileDrop'));
      if (!await sub.exists()) await sub.create(recursive: true);
      return sub;
    }
    return (await getDownloadsDirectory()) ??
        await getApplicationDocumentsDirectory();
  }

  Future<void> _loadIps() async {
    try {
      final ifaces = await NetworkInterface.list(
        type: InternetAddressType.IPv4, includeLoopback: false);
      final ips = <String>[];
      for (final i in ifaces) {
        for (final a in i.addresses) ips.add(a.address);
      }
      if (mounted) setState(() => _ips = ips);
    } catch (_) {}
  }

  Future<void> _initPath() async {
    final d = await _saveDir();
    if (mounted) setState(() => _savePath = d.path);
    _refresh();
  }

  Future<void> _start() async {
    if (_running) return;
    try {
      _server = await HttpServer.bind(InternetAddress.anyIPv4, 8080);
      if (mounted) setState(() => _running = true);
      _server!.listen(_handle);
    } catch (e) {
      _snack('Не удалось запустить: $e');
    }
  }

  Future<void> _stop() async {
    await _server?.close(force: true);
    _server = null;
    if (mounted) setState(() => _running = false);
  }

  Future<void> _handle(HttpRequest req) async {
    final path = req.uri.path;
    try {
      if (req.method == 'GET' && path == '/api/ping') {
        req.response.write('pong');
      } else if (req.method == 'GET' && path == '/api/files') {
        final dir = await _saveDir();
        final list = (await _list(dir))
            .map((f) => {'name': p.basename(f.path), 'size': f.lengthSync()})
            .toList();
        req.response.headers.contentType = ContentType.json;
        req.response.write(jsonEncode(list));
      } else if (req.method == 'POST' && path == '/api/upload') {
        final b64 = req.headers.value('x-filename') ?? '';
        String name = 'file.bin';
        if (b64.isNotEmpty) {
          try { name = p.basename(utf8.decode(base64Decode(b64))); } catch (_) {}
        }
        final dir = await _saveDir();
        final target = _unique(dir, name);
        final sink = target.openWrite();
        await for (final chunk in req) sink.add(chunk);
        await sink.close();
        req.response.write('OK');
        _refresh();
      } else if (req.method == 'GET' && path.startsWith('/api/download/')) {
        final name = Uri.decodeComponent(path.substring('/api/download/'.length));
        final dir = await _saveDir();
        final f = File(p.join(dir.path, name));
        if (!await f.exists()) {
          req.response.statusCode = 404;
          req.response.write('not found');
        } else {
          await req.response.addStream(f.openRead());
        }
      } else if (req.method == 'POST' && path == '/api/delete') {
        final body = await utf8.decoder.bind(req).join();
        final data = jsonDecode(body);
        final dir = await _saveDir();
        final f = File(p.join(dir.path, data['name'] as String));
        if (await f.exists()) await f.delete();
        req.response.write('OK');
        _refresh();
      } else if (req.method == 'POST' && path == '/api/clip') {
        final body = await utf8.decoder.bind(req).join();
        if (mounted) setState(() => _clip = body);
        try { await Clipboard.setData(ClipboardData(text: body)); } catch (_) {}
        req.response.write('OK');
      } else if (req.method == 'GET' && path == '/api/clip') {
        req.response.write(_clip);
      } else {
        req.response.statusCode = 404;
        req.response.write('not found');
      }
    } catch (e) {
      req.response.statusCode = 500;
      req.response.write('error: $e');
    } finally {
      try { await req.response.close(); } catch (_) {}
    }
  }

  Future<List<File>> _list(Directory dir) async {
    if (!await dir.exists()) return [];
    return dir.list().where((e) => e is File).cast<File>().toList();
  }

  File _unique(Directory dir, String name) {
    var f = File(p.join(dir.path, name));
    if (!f.existsSync()) return f;
    final stem = p.basenameWithoutExtension(name);
    final ext = p.extension(name);
    var i = 1;
    while (f.existsSync()) {
      f = File(p.join(dir.path, '${stem}_$i$ext'));
      i++;
    }
    return f;
  }

  Future<void> _refresh() async {
    final files = await _list(await _saveDir());
    files.sort((a, b) =>
        b.statSync().modified.compareTo(a.statSync().modified));
    if (mounted) setState(() => _files = files);
  }

  void _snack(String s) {
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(s)));
    }
  }

  String _fmtSize(int n) {
    if (n < 1024) return '$n Б';
    if (n < 1024 * 1024) return '${(n / 1024).toStringAsFixed(1)} КБ';
    if (n < 1024 * 1024 * 1024) return '${(n / 1024 / 1024).toStringAsFixed(1)} МБ';
    return '${(n / 1024 / 1024 / 1024).toStringAsFixed(2)} ГБ';
  }

  @override
  Widget build(BuildContext context) {
    final url = _ips.isEmpty ? null : 'http://${_ips.first}:8080';
    return ListView(
      padding: const EdgeInsets.all(12),
      children: [
        Card(
          child: Padding(
            padding: const EdgeInsets.all(12),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    const Expanded(
                      child: Text('Сервер приёма',
                          style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold)),
                    ),
                    Switch(value: _running, onChanged: (v) => v ? _start() : _stop()),
                  ],
                ),
                if (_running && url != null) ...[
                  const SizedBox(height: 8),
                  Center(
                    child: Container(
                      color: Colors.white,
                      padding: const EdgeInsets.all(8),
                      child: QrImageView(data: url, size: 180),
                    ),
                  ),
                  const SizedBox(height: 8),
                  Center(
                    child: SelectableText(url,
                        style: const TextStyle(
                            fontFamily: 'monospace', color: Color(0xFF9BB8FF))),
                  ),
                  const SizedBox(height: 8),
                  const Text(
                    'На другом устройстве открой вкладку «Отправить», введи этот адрес',
                    style: TextStyle(fontSize: 12, color: Colors.grey),
                  ),
                ] else
                  const Text('Включи сервер, чтобы принимать файлы и текст',
                      style: TextStyle(color: Colors.grey)),
                if (_savePath.isNotEmpty) ...[
                  const SizedBox(height: 8),
                  Text('Файлы сохраняются: $_savePath',
                      style: const TextStyle(fontSize: 11, color: Colors.grey)),
                ],
              ],
            ),
          ),
        ),
        Card(
          child: Padding(
            padding: const EdgeInsets.all(12),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    const Expanded(
                      child: Text('Текст с другого устройства',
                          style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold)),
                    ),
                    IconButton(
                      onPressed: () {
                        if (_clip.isNotEmpty) {
                          Clipboard.setData(ClipboardData(text: _clip));
                          _snack('Скопировано в буфер');
                        }
                      },
                      icon: const Icon(Icons.copy),
                    ),
                  ],
                ),
                SelectableText(
                  _clip.isEmpty ? 'Пока ничего не получено' : _clip,
                  style: TextStyle(color: _clip.isEmpty ? Colors.grey : null),
                ),
              ],
            ),
          ),
        ),
        Card(
          child: Padding(
            padding: const EdgeInsets.all(12),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    const Expanded(
                      child: Text('Файлы',
                          style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold)),
                    ),
                    IconButton(onPressed: _refresh, icon: const Icon(Icons.refresh)),
                  ],
                ),
                if (_files.isEmpty)
                  const Padding(
                    padding: EdgeInsets.symmetric(vertical: 12),
                    child: Text('Файлов пока нет', style: TextStyle(color: Colors.grey)),
                  )
                else
                  ..._files.map((f) => ListTile(
                        dense: true,
                        contentPadding: EdgeInsets.zero,
                        title: Text(p.basename(f.path),
                            overflow: TextOverflow.ellipsis),
                        subtitle: Text(_fmtSize(f.lengthSync()),
                            style: const TextStyle(fontSize: 11)),
                        trailing: IconButton(
                          icon: const Icon(Icons.delete_outline,
                              color: Colors.redAccent),
                          onPressed: () async {
                            try { await f.delete(); _refresh(); }
                            catch (e) { _snack('$e'); }
                          },
                        ),
                      )),
              ],
            ),
          ),
        ),
      ],
    );
  }
}

// ========================================================================
//  ОТПРАВИТЕЛЬ — подключается к серверу
// ========================================================================
class SenderTab extends StatefulWidget {
  const SenderTab({super.key});
  @override
  State<SenderTab> createState() => _SenderTabState();
}

class _SenderTabState extends State<SenderTab> {
  final _urlCtrl = TextEditingController();
  final _clipCtrl = TextEditingController();
  bool _busy = false;
  String _status = '';
  double _progress = 0;
  bool _showProgress = false;

  @override
  void dispose() { _urlCtrl.dispose(); _clipCtrl.dispose(); super.dispose(); }

  String _base() {
    var u = _urlCtrl.text.trim();
    if (u.isEmpty) throw 'Введи адрес сервера';
    if (!u.startsWith('http')) u = 'http://$u';
    while (u.endsWith('/')) u = u.substring(0, u.length - 1);
    return u;
  }

  Future<void> _ping() async {
    setState(() { _busy = true; _status = 'Проверка...'; });
    try {
      final r = await http.get(Uri.parse('${_base()}/api/ping'))
          .timeout(const Duration(seconds: 3));
      setState(() => _status =
          r.statusCode == 200 ? '✓ Сервер доступен' : 'Ошибка ${r.statusCode}');
    } catch (e) {
      setState(() => _status = 'Ошибка: $e');
    } finally {
      setState(() => _busy = false);
    }
  }

  Future<void> _sendClip() async {
    if (_busy) return;
    setState(() { _busy = true; _status = 'Отправка текста...'; });
    try {
      final r = await http.post(Uri.parse('${_base()}/api/clip'),
          body: _clipCtrl.text);
      setState(() => _status =
          r.statusCode == 200 ? '✓ Текст отправлен' : 'Ошибка ${r.statusCode}');
    } catch (e) {
      setState(() => _status = 'Ошибка: $e');
    } finally {
      setState(() => _busy = false);
    }
  }

  Future<void> _fetchClip() async {
    if (_busy) return;
    setState(() { _busy = true; _status = 'Получение...'; });
    try {
      final r = await http.get(Uri.parse('${_base()}/api/clip'));
      setState(() { _clipCtrl.text = r.body; _status = '✓ Текст получен'; });
      await Clipboard.setData(ClipboardData(text: r.body));
    } catch (e) {
      setState(() => _status = 'Ошибка: $e');
    } finally {
      setState(() => _busy = false);
    }
  }

  Future<void> _pasteFromSystem() async {
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    if (data?.text != null) {
      setState(() => _clipCtrl.text = data!.text!);
    }
  }

  Future<void> _pickAndSend() async {
    if (_busy) return;
    final result = await FilePicker.platform
        .pickFiles(allowMultiple: true, withData: false);
    if (result == null || result.files.isEmpty) return;
    setState(() {
      _busy = true; _status = 'Отправка...'; _progress = 0; _showProgress = true;
    });
    try {
      final client = HttpClient();
      int sent = 0;
      for (final f in result.files) {
        if (f.path == null) continue;
        final file = File(f.path!);
        final b64 = base64Encode(utf8.encode(f.name));
        final req = await client.postUrl(Uri.parse('${_base()}/api/upload'));
        req.headers.set('X-Filename', b64);
        req.contentLength = await file.length();
        await req.addStream(file.openRead());
        final resp = await req.close();
        await resp.drain();
        if (resp.statusCode != 200) throw 'HTTP ${resp.statusCode}';
        sent++;
        setState(() {
          _progress = sent / result.files.length;
          _status = 'Отправлено $sent / ${result.files.length}';
        });
      }
      client.close();
      setState(() => _status = '✓ Отправлено ${result.files.length}');
    } catch (e) {
      setState(() => _status = 'Ошибка: $e');
    } finally {
      setState(() { _busy = false; _showProgress = false; _progress = 0; });
    }
  }

  @override
  Widget build(BuildContext context) {
    return ListView(
      padding: const EdgeInsets.all(12),
      children: [
        Card(
          child: Padding(
            padding: const EdgeInsets.all(12),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text('Адрес принимающего устройства',
                    style: TextStyle(fontWeight: FontWeight.bold)),
                const SizedBox(height: 8),
                TextField(
                  controller: _urlCtrl,
                  decoration: const InputDecoration(
                    hintText: 'http://192.168.1.10:8080',
                    border: OutlineInputBorder(),
                  ),
                  keyboardType: TextInputType.url,
                ),
                const SizedBox(height: 8),
                ElevatedButton.icon(
                  onPressed: _busy ? null : _ping,
                  icon: const Icon(Icons.wifi_find),
                  label: const Text('Проверить соединение'),
                ),
              ],
            ),
          ),
        ),
        Card(
          child: Padding(
            padding: const EdgeInsets.all(12),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text('Отправить файлы',
                    style: TextStyle(fontWeight: FontWeight.bold)),
                const SizedBox(height: 8),
                ElevatedButton.icon(
                  onPressed: _busy ? null : _pickAndSend,
                  icon: const Icon(Icons.upload_file),
                  label: const Text('Выбрать файлы и отправить'),
                ),
                if (_showProgress) ...[
                  const SizedBox(height: 8),
                  LinearProgressIndicator(value: _progress),
                ],
              ],
            ),
          ),
        ),
        Card(
          child: Padding(
            padding: const EdgeInsets.all(12),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    const Expanded(
                      child: Text('Текст / буфер обмена',
                          style: TextStyle(fontWeight: FontWeight.bold)),
                    ),
                    IconButton(
                      onPressed: _pasteFromSystem,
                      icon: const Icon(Icons.paste),
                      tooltip: 'Вставить из буфера',
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                TextField(
                  controller: _clipCtrl,
                  maxLines: 5,
                  decoration: const InputDecoration(
                    hintText: 'Введи или вставь текст...',
                    border: OutlineInputBorder(),
                  ),
                ),
                const SizedBox(height: 8),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    ElevatedButton(
                        onPressed: _busy ? null : _sendClip,
                        child: const Text('Отправить текст')),
                    OutlinedButton(
                        onPressed: _busy ? null : _fetchClip,
                        child: const Text('Получить текст')),
                  ],
                ),
              ],
            ),
          ),
        ),
        if (_status.isNotEmpty)
          Padding(
            padding: const EdgeInsets.all(12),
            child: Text(_status, style: const TextStyle(fontSize: 13)),
          ),
      ],
    );
  }
}
