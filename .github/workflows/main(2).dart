
import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';
import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:wakelock_plus/wakelock_plus.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:http/http.dart' as http;
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';
import 'package:xml/xml.dart';

const storage = FlutterSecureStorage();
const accent = Color(0xFF00C9A7);

// Temporary EPG diagnostics. Never log URLs, credentials or response bodies.
const epgDiagnostics = bool.fromEnvironment('EPG_DIAGNOSTICS', defaultValue: true);

// Keep only a bounded, session-local diagnostic history.
final epgDiagnosticLog = ValueNotifier<List<String>>(const []);

void epgTrace(String message) {
  if (!epgDiagnostics) return;
  final line = '[EPG] ${DateTime.now().toUtc().toIso8601String()} $message';
  debugPrint(line);
  final updated = [...epgDiagnosticLog.value, line];
  if (updated.length > 250) {
    updated.removeRange(0, updated.length - 250);
  }
  epgDiagnosticLog.value = updated;
}

Future<void> showEpgDiagnosticDialog(BuildContext context) async {
  await showDialog<void>(
    context: context,
    builder: (dialogContext) => ValueListenableBuilder<List<String>>(
      valueListenable: epgDiagnosticLog,
      builder: (c, entries, _) => AlertDialog(
        title: const Text('אבחון EPG'),
        content: SizedBox(
          width: 560,
          height: MediaQuery.of(c).size.height * 0.44,
          child: SingleChildScrollView(
            child: SelectableText(
              entries.isEmpty
                  ? 'No EPG requests recorded yet.'
                  : entries.join('\n'),
              textDirection: TextDirection.ltr,
              style: const TextStyle(fontFamily: 'monospace', fontSize: 12),
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext),
            child: const Text('סגירה'),
          ),
          TextButton.icon(
            onPressed: entries.isEmpty ? null : () async {
              await Clipboard.setData(
                ClipboardData(text: epgDiagnosticLog.value.join('\n')),
              );
              if (dialogContext.mounted) Navigator.pop(dialogContext);
            },
            icon: const Icon(Icons.copy),
            label: const Text('העתקה וסגירה'),
          ),
        ],
      ),
    ),
  );
}

String epgErrorKind(Object error) {
  if (error is TimeoutException) return 'Timeout';
  if (error is FormatException) return 'FormatException';
  // Only report these exact, known messages; other exceptions can contain URLs.
  final match = RegExp(r'^Exception: ((?:XMLTV )?HTTP [0-9]{3}|XMLTV too large)$')
      .firstMatch(error.toString());
  return match?.group(1) ?? error.runtimeType.toString();
}
const appVersion = String.fromEnvironment('APP_VERSION', defaultValue: '5.0.0');

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  MediaKit.ensureInitialized();
  runApp(MaterialApp(
    debugShowCheckedModeBanner: false,
    title: 'IPTV IL Next',
    locale: const Locale('he'),
    supportedLocales: const [Locale('he'), Locale('en')],
    localizationsDelegates: GlobalMaterialLocalizations.delegates,
    theme: ThemeData(
      brightness: Brightness.dark,
      useMaterial3: true,
      scaffoldBackgroundColor: const Color(0xFF101318),
      focusColor: accent.withValues(alpha: 0.24),
      cardTheme: const CardThemeData(color: Color(0xFF1B2028)),
      listTileTheme: ListTileThemeData(
        selectedColor: accent,
      ),
      iconButtonTheme: IconButtonThemeData(
        style: ButtonStyle(
          backgroundColor: WidgetStateProperty.resolveWith((states) =>
              states.contains(WidgetState.focused)
                  ? accent.withValues(alpha: 0.32)
                  : null),
        ),
      ),
      colorScheme: ColorScheme.fromSeed(
        seedColor: accent,
        brightness: Brightness.dark,
      ),
    ),
    home: const Login(),
  ));
}

dynamic decodeApiJson(List<int> bytes) =>
    jsonDecode(utf8.decode(bytes, allowMalformed: true));

String itemId(dynamic x) =>
    '${x['stream_id'] ?? x['series_id'] ?? x['id']}';

String itemName(dynamic x) =>
    '${x['name'] ?? x['title'] ?? ''}';

String decodeText(dynamic value) {
  final s = '${value ?? ''}';
  if (s.isEmpty) return '';
  try {
    final decoded = utf8.decode(
      base64.decode(base64.normalize(s)),
    );
    if (decoded.runes.any((r) => r < 32 && r != 10 && r != 13 && r != 9)) {
      return s;
    }
    return decoded;
  } catch (_) {
    return s;
  }
}

String formatTime(Duration d) {
  final h = d.inHours;
  final m = d.inMinutes.remainder(60);
  final s = d.inSeconds.remainder(60);
  return '$h:${m.toString().padLeft(2, '0')}:'
      '${s.toString().padLeft(2, '0')}';
}

String normalizeName(String s) =>
    s.trim().toLowerCase().replaceAll(RegExp(r'\s+'), ' ');

int timestamp(dynamic value) {
  final s = '${value ?? ''}'.trim();
  final n = int.tryParse(s);

  if (n != null) {
    return n > 9999999999 ? n ~/ 1000 : n;
  }

  return (DateTime.tryParse(s)?.millisecondsSinceEpoch ?? 0) ~/ 1000;
}

int xmlTimestamp(String s) {
  final m = RegExp(
    r'^(\d{4})(\d{2})(\d{2})(\d{2})(\d{2})(\d{2})(?:\s*([+-])(\d{2})(\d{2}))?',
  ).firstMatch(s.trim());

  if (m == null) return 0;

  int part(int i) => int.parse(m.group(i)!);

  var date = DateTime.utc(
    part(1), part(2), part(3),
    part(4), part(5), part(6),
  );

  if (m.group(7) != null) {
    final offset = Duration(
      hours: part(8),
      minutes: part(9),
    );
    date = m.group(7) == '+'
        ? date.subtract(offset)
        : date.add(offset);
  }

  return date.millisecondsSinceEpoch ~/ 1000;
}

class Program {
  final String title;
  final String description;
  final int start;
  final int end;
  final bool? hasArchive;

  const Program(
    this.title,
    this.description,
    this.start,
    this.end, {
    this.hasArchive,
  });

  factory Program.fromApi(Map x) {
    int first(List<dynamic> values) {
      for (final value in values) {
        final t = timestamp(value);
        if (t > 0) return t;
      }
      return 0;
    }

    final flag = x['has_archive'];
    return Program(
      decodeText(x['title'] ?? x['name']),
      decodeText(x['description'] ?? x['desc']),
      first([x['start_timestamp'], x['start']]),
      first([
        x['stop_timestamp'],
        x['end_timestamp'],
        x['stop'],
        x['end'],
      ]),
      hasArchive: flag == null
          ? null
          : '$flag' == '1' || '$flag'.toLowerCase() == 'true',
    );
  }
}

// Parsing a large XMLTV document must not block TV remote input.
(Map<String, List<Program>>, Map<String, String>) parseXmlTv(List<int> bytes) {
  final doc = XmlDocument.parse(
    utf8.decode(bytes, allowMalformed: true),
  );

  final names = <String, String>{};
  final listings = <String, List<Program>>{};

  for (final channel in doc.findAllElements('channel')) {
    final id = channel.getAttribute('id') ?? '';
    if (id.isEmpty) continue;

    for (final n in channel.findElements('display-name')) {
      names.putIfAbsent(
        normalizeName(n.innerText),
        () => id,
      );
    }
  }

  final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;

  for (final x in doc.findAllElements('programme')) {
    final id = x.getAttribute('channel') ?? '';

    final start = xmlTimestamp(
      x.getAttribute('start') ?? '',
    );

    final end = xmlTimestamp(
      x.getAttribute('stop') ?? '',
    );

    if (id.isEmpty ||
        start <= 0 ||
        end <= start ||
        end < now - 30 * 86400 ||
        start > now + 172800) {
      continue;
    }

    final title =
        x.getElement('title')?.innerText ?? '';

    final desc =
        x.getElement('desc')?.innerText ?? '';

    listings.putIfAbsent(id, () => []).add(
      Program(title, desc, start, end),
    );
  }

  for (final list in listings.values) {
    list.sort((a, b) => a.start.compareTo(b.start));
  }

  return (listings, names);
}

int archiveDays(dynamic channel) {
  final enabled = '${channel['tv_archive'] ?? ''}'.toLowerCase();
  if (enabled != '1' && enabled != 'true') return 0;
  final days = int.tryParse('${channel['tv_archive_duration'] ?? ''}') ?? 0;
  return (days > 0 ? days : 1).clamp(1, 30).toInt();
}

bool canCatchup(dynamic channel, Program program, int now) {
  if (program.start <= 0 || program.end <= program.start ||
      program.start >= now) return false;
  if (program.end <= now && program.hasArchive == false) return false;
  if (program.hasArchive == true) return true;
  final days = archiveDays(channel);
  return days > 0 && program.start >= now - days * 86400;
}

String archiveStart(DateTime t) {
  String two(int x) => x.toString().padLeft(2, '0');
  return '${t.year}-${two(t.month)}-${two(t.day)}:${two(t.hour)}-${two(t.minute)}';
}

String epgDate(int seconds) {
  final t = DateTime.fromMillisecondsSinceEpoch(seconds * 1000);
  String two(int x) => x.toString().padLeft(2, '0');
  return '${two(t.day)}/${two(t.month)}';
}

// The server may provide its own wall time and epoch. Retain its offset for
// Xtream timeshift URLs instead of assuming the TV and provider are in one zone.
Duration? parseServerOffset(dynamic data) {
  try {
    final server = data['server_info'];
    final epoch = timestamp(server['timestamp_now']);
    final match = RegExp(r'^(\d{4}-\d{2}-\d{2})[ T](\d{2}:\d{2}:\d{2})')
        .firstMatch('${server['time_now'] ?? ''}');
    if (epoch <= 0 || match == null) return null;
    final wall = DateTime.parse('${match.group(1)}T${match.group(2)}Z');
    final minutes = ((wall.millisecondsSinceEpoch ~/ 1000 - epoch) / 60).round();
    return minutes.abs() <= 840 ? Duration(minutes: minutes) : null;
  } catch (_) {
    return null;
  }
}

class Api {
  final String host, user, pass;

  Api(this.host, this.user, this.pass, {
    http.Client? client,
    http.Client Function()? xmlClientFactory,
  }) : _client = client ?? http.Client(),
       _xmlClientFactory = xmlClientFactory ?? (() => http.Client());

  final http.Client _client;
  final http.Client Function() _xmlClientFactory;
  Duration? serverOffset;

  void configureServer(dynamic data) => serverOffset = parseServerOffset(data);
  final Map<String, (DateTime, List<dynamic>)> _catalogCache = {};
  final Map<String, Future<List<dynamic>>> _catalogPending = {};
  final Map<String, Future<List<Program>>> _epgPending = {};

  void dispose() => _client.close();

  Future<List<dynamic>> catalog(
    String action, {
    String? category,
    bool refresh = false,
  }) async {
    final cacheKey = '$action:${category ?? ""}';
    final old = _catalogCache[cacheKey];
    if (!refresh && old != null &&
        DateTime.now().difference(old.$1) < const Duration(minutes: 3)) {
      return List<dynamic>.of(old.$2);
    }
    final pending = _catalogPending[cacheKey];
    if (pending != null) return List<dynamic>.of(await pending);
    final work = () async {
      final raw = await get(action,
          category == null ? const <String, String>{} : {'category_id': category});
      if (raw is! List) throw const FormatException('Invalid catalog');
      final result = raw.whereType<Map>().toList();
      _catalogCache[cacheKey] = (DateTime.now(), result);
      if (_catalogCache.length > 32) {
        _catalogCache.remove(_catalogCache.keys.first);
      }
      return List<dynamic>.of(result);
    }();
    _catalogPending[cacheKey] = work;
    try {
      return List<dynamic>.of(await work);
    } finally {
      _catalogPending.remove(cacheKey);
    }
  }

  final Map<String, List<Program>> epgCache = {};
  final Map<String, DateTime> epgUpdated = {};
  final Map<String, List<Program>> xmlPrograms = {};
  final Map<String, String> xmlNames = {};

  DateTime? xmlUpdated;
  Future<void>? xmlLoading;

  String get key => '$host/$user';

  Future<dynamic> get(
    String action, [
    Map<String, String> extra = const {},
  ]) async {
    final uri = Uri.parse('$host/player_api.php').replace(
      queryParameters: {
        'username': user,
        'password': pass,
        if (action.isNotEmpty) 'action': action,
        ...extra,
      },
    );

    final r = await _client.get(uri).timeout(
      Duration(seconds: action.contains('epg') ||
          action == 'get_simple_data_table' ? 10 : 30),
    );

    if (action == 'get_short_epg' || action == 'get_simple_data_table') {
      epgTrace('$action HTTP ${r.statusCode}; bytes=${r.bodyBytes.length}');
    }
    if (r.statusCode != 200) {
      throw Exception('HTTP ${r.statusCode}');
    }

    final bytes = r.bodyBytes;
    return bytes.length > 150000
        ? await compute(decodeApiJson, bytes)
        : decodeApiJson(bytes);
  }

  String url(String type, String id, String ext) =>
      '$host/$type/${Uri.encodeComponent(user)}/'
      '${Uri.encodeComponent(pass)}/$id.$ext';

  List<String> catchupUrls(dynamic channel, Program program, {int? now}) {
    final clock = now ?? DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final end = program.end > clock ? clock : program.end;
    final duration = ((end - program.start + 59) ~/ 60).clamp(1, 1440);
    final utc = DateTime.fromMillisecondsSinceEpoch(program.start * 1000, isUtc: true);
    final dates = <DateTime>[
      if (serverOffset != null) utc.add(serverOffset!),
      utc.toLocal(),
      utc,
    ];
    final streamId = itemId(channel);
    final urls = <String>{};
    final u = Uri.encodeComponent(user);
    final pw = Uri.encodeComponent(pass);
    for (final date in dates) {
      final start = archiveStart(date);
      for (final ext in ['ts', 'm3u8']) {
        urls.add('$host/timeshift/$u/$pw/$duration/$start/${Uri.encodeComponent(streamId)}.$ext');
      }
      urls.add(Uri.parse('$host/streaming/timeshift.php').replace(
        queryParameters: {
          'username': user,
          'password': pass,
          'stream': streamId,
          'start': start,
          'duration': '$duration',
        },
      ).toString());
    }
    return urls.toList();
  }

  Future<List<dynamic>> channels({bool refresh = false}) async {
    final p = await SharedPreferences.getInstance();

    final hidden = p.getStringList(
      'hidden_${key}_live',
    ) ?? [];

    final hiddenItems = p.getStringList(
      'hiddenItems_${key}_live',
    ) ?? [];

    final data = await catalog('get_live_streams', refresh: refresh);

    return data.where((x) =>
        x is Map &&
        !hidden.contains('${x['category_id']}') &&
        !hiddenItems.contains(itemId(x))).toList();
  }

  Future<void> loadXml() async {
    if (xmlUpdated != null &&
        DateTime.now().difference(xmlUpdated!) <
            const Duration(hours: 2)) {
      epgTrace('XMLTV cache used; parsedChannels=${xmlPrograms.length}');
      return;
    }

    if (xmlLoading != null) {
      epgTrace('XMLTV waiting for pending request');
      await xmlLoading;
      return;
    }

    xmlLoading = downloadXml();

    try {
      await xmlLoading;
    } finally {
      xmlLoading = null;
    }
  }

  Future<void> downloadXml() async {
    final uri = Uri.parse('$host/xmltv.php').replace(
      queryParameters: {
        'username': user,
        'password': pass,
      },
    );

    final client = _xmlClientFactory();

    try {
      final response = await client.send(
        http.Request('GET', uri),
      ).timeout(const Duration(seconds: 45));

      epgTrace('XMLTV HTTP ${response.statusCode}; declaredBytes=${response.contentLength}');
      if (response.statusCode != 200) {
        throw Exception('XMLTV HTTP ${response.statusCode}');
      }

      const maxBytes = 50 * 1024 * 1024;
      final bytes = BytesBuilder(copy: false);

      await for (final chunk in response.stream.timeout(
        const Duration(seconds: 45),
      )) {
        if (bytes.length + chunk.length > maxBytes) {
          epgTrace('XMLTV rejected; downloadedBytes=${bytes.length}; limit=$maxBytes');
          throw Exception('XMLTV too large');
        }
        bytes.add(chunk);
      }

      final payload = bytes.takeBytes();
      final gzipMagic = payload.length >= 2 &&
          payload[0] == 0x1f && payload[1] == 0x8b;
      epgTrace('XMLTV downloadedBytes=${payload.length}; gzipMagic=$gzipMagic');
      final parsed = await compute(parseXmlTv, payload);
      final listings = parsed.$1;
      final names = parsed.$2;
      final total = listings.values.fold<int>(0, (sum, items) => sum + items.length);
      epgTrace('XMLTV parsedChannels=${listings.length}; names=${names.length}; programmes=$total');

      xmlPrograms
        ..clear()
        ..addAll(listings);

      xmlNames
        ..clear()
        ..addAll(names);

      xmlUpdated = DateTime.now();
    } finally {
      client.close();
    }
  }

  Future<List<Program>> epg(
    dynamic channel, {
    bool refresh = false,
    bool history = false,
  }) async {
    final id = itemId(channel);
    final cacheKey = '${id}_${history ? "history" : "live"}';
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;

    final cached = epgCache[cacheKey];
    final updated = epgUpdated[cacheKey];

    if (!refresh &&
        cached != null &&
        updated != null &&
        DateTime.now().difference(updated) <
            const Duration(minutes: 5)) {
      epgTrace('EPG cache used; history=$history; count=${cached.length}');
      return cached;
    }

    final pending = _epgPending[cacheKey];
    if (pending != null) {
      epgTrace('EPG waiting for pending request; history=$history');
      return pending;
    }
    final work = _loadEpg(channel, id, cacheKey, now, cached, history);
    _epgPending[cacheKey] = work;
    try {
      return await work;
    } finally {
      _epgPending.remove(cacheKey);
    }
  }

  Future<List<Program>> _loadEpg(
    dynamic channel, String id, String cacheKey, int now,
    List<Program>? cached, bool history,
  ) async {
    final result = <Program>[];
    final safeId = int.tryParse(id)?.toString() ?? 'non-numeric';
    epgTrace('Start stream=$safeId; history=$history; now=$now; serverOffsetMinutes=${serverOffset?.inMinutes}');

    bool hasCurrent(List<Program> list) =>
        list.any((p) => p.start <= now && p.end > now);

    bool hasNext(List<Program> list) =>
        list.any((p) => p.start > now);

    for (final action in [
      if (!history) 'get_short_epg',
      'get_simple_data_table',
      if (history) 'get_short_epg',
    ]) {
      try {
        final data = await get(action, {
          'stream_id': id,
          if (action == 'get_short_epg') 'limit': '50',
        });

        final raw = data is Map
            ? data['epg_listings'] ?? data['listings']
            : data;

        if (raw is List) {
          final parsedRows = raw.whereType<Map>().map(Program.fromApi).toList();
          final valid = parsedRows.where((p) =>
              p.start > 0 &&
              p.end > p.start &&
              p.end > now - 30 * 86400).toList();
          result.addAll(valid);
          epgTrace('$action raw=${raw.length}; parsed=${parsedRows.length}; valid=${valid.length}; current=${hasCurrent(result)}; next=${hasNext(result)}');
          if (parsedRows.isNotEmpty) {
            epgTrace('$action sampleStart=${parsedRows.first.start}; sampleEnd=${parsedRows.first.end}');
          }
        } else {
          epgTrace('$action unsupported response shape; type=${raw.runtimeType}');
        }
      } catch (error) {
        epgTrace('$action failed: ${epgErrorKind(error)}');
      }

      if (!history && hasCurrent(result) && hasNext(result)) {
        break;
      }
    }

    if (history || !hasCurrent(result) || !hasNext(result)) {
      try {
        await loadXml();

        final candidates = <String>[
          '${channel['epg_channel_id'] ?? ''}',
          '${channel['tvg_id'] ?? ''}',
          id,
          xmlNames[normalizeName(itemName(channel))] ?? '',
        ];

        var matched = false;
        for (var i = 0; i < candidates.length; i++) {
          final candidate = candidates[i];
          if (candidate.isEmpty) continue;

          final list = xmlPrograms[candidate];

          if (list != null && list.isNotEmpty) {
            result.addAll(list);
            matched = true;
            epgTrace('XMLTV matched candidateIndex=$i; programmes=${list.length}');
            break;
          }
        }
        if (!matched) {
          epgTrace('XMLTV no match; availableIds=${candidates.where((id) => id.isNotEmpty).length}; parsedChannels=${xmlPrograms.length}');
        }
      } catch (error) {
        epgTrace('XMLTV failed: ${epgErrorKind(error)}');
      }
    }

    final unique = <String, Program>{};

    for (final p in result) {
      final key = '${p.start}_${p.end}';
      final previous = unique[key];
      // Preserve explicit availability from a provider over XMLTV's unknown flag.
      if (previous == null ||
          (previous.hasArchive == null && p.hasArchive != null)) {
        unique[key] = p;
      }
    }

    final sorted = unique.values.toList()
      ..sort((a, b) => a.start.compareTo(b.start));

    epgTrace('Result stream=$safeId; history=$history; count=${sorted.length}; current=${hasCurrent(sorted)}; next=${hasNext(sorted)}');
    if (sorted.isEmpty && cached != null) {
      epgTrace('Returning cached EPG; count=${cached.length}');
    }
    if (sorted.isNotEmpty) {
      epgCache[cacheKey] = sorted;
      epgUpdated[cacheKey] = DateTime.now();
      if (epgCache.length > 120) {
        final oldest = epgCache.keys.first;
        epgCache.remove(oldest);
        epgUpdated.remove(oldest);
      }
      return sorted;
    }

    return cached ?? [];
  }
}

class Login extends StatefulWidget {
  const Login({super.key});

  @override
  State<Login> createState() => _Login();
}

class _Login extends State<Login> {
  final host = TextEditingController();
  final user = TextEditingController();
  final pass = TextEditingController();

  bool busy = true;
  bool obscure = true;
  String error = '';

  @override
  void initState() {
    super.initState();
    restore();
  }

  Future<void> restore() async {
    try {
      final s = await storage.read(key: 'account');

      if (s != null && mounted) {
        final d = jsonDecode(s);

        host.text = '${d['server']}';
        user.text = '${d['username']}';
        pass.text = '${d['password']}';

        await login();
        return;
      }
    } catch (_) {}

    if (mounted) setState(() => busy = false);
  }

  Future<void> login() async {
    if (!mounted) return;

    setState(() {
      busy = true;
      error = '';
    });

    Api? candidate;
    try {
      var h = host.text.trim()
          .replaceAll(RegExp(r'/+$'), '');

      if (!h.startsWith('http://') &&
          !h.startsWith('https://')) {
        h = 'http://$h';
      }

      final address = Uri.tryParse(h);
      if (address == null || address.host.isEmpty ||
          address.hasQuery || address.hasFragment || address.userInfo.isNotEmpty ||
          user.text.trim().isEmpty || pass.text.isEmpty) {
        throw const FormatException('Invalid account');
      }
      final a = candidate = Api(h, user.text.trim(), pass.text);
      final d = await a.get('');
      a.configureServer(d);

      if (d is! Map || d['user_info'] is! Map ||
          d['user_info']['auth'].toString() != '1') {
        throw Exception('Authentication failed');
      }

      await storage.write(
        key: 'account',
        value: jsonEncode({
          'server': h,
          'username': a.user,
          'password': a.pass,
        }),
      );

      if (mounted) {
        Navigator.pushReplacement(
          context,
          MaterialPageRoute(builder: (_) => Home(a)),
        );
      } else {
        a.dispose();
      }
    } catch (_) {
      candidate?.dispose();
      if (mounted) {
        setState(() {
          busy = false;
          error = 'החיבור נכשל. הפרטים השמורים לא נמחקו.';
        });
      }
    }
  }

  @override
  void dispose() {
    host.dispose();
    user.dispose();
    pass.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext c) => Scaffold(
    body: SafeArea(
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 480),
          child: busy
              ? const CircularProgressIndicator()
              : ListView(
                  shrinkWrap: true,
                  padding: const EdgeInsets.all(28),
                  children: [
                    const Icon(
                      Icons.live_tv,
                      size: 90,
                      color: accent,
                    ),
                    const SizedBox(height: 16),
                    const Text(
                      'IPTV IL',
                      textAlign: TextAlign.center,
                      style: TextStyle(
                        fontSize: 42,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                    const Text(
                      'NEXT $appVersion',
                      textAlign: TextAlign.center,
                      style: TextStyle(
                        color: accent,
                        letterSpacing: 5,
                      ),
                    ),
                    const SizedBox(height: 32),
                    TextField(
                      controller: host,
                      textDirection: TextDirection.ltr,
                      keyboardType: TextInputType.url,
                      decoration: const InputDecoration(
                        labelText: 'כתובת השרת',
                        prefixIcon: Icon(Icons.dns),
                        border: OutlineInputBorder(),
                      ),
                    ),
                    const Padding(
                      padding: EdgeInsets.only(top: 6),
                      child: Text('מומלץ להשתמש בכתובת HTTPS כשהשרת תומך בכך.',
                          style: TextStyle(fontSize: 12, color: Colors.white70)),
                    ),
                    const SizedBox(height: 12),
                    TextField(
                      controller: user,
                      textDirection: TextDirection.ltr,
                      decoration: const InputDecoration(
                        labelText: 'שם משתמש',
                        prefixIcon: Icon(Icons.person),
                        border: OutlineInputBorder(),
                      ),
                    ),
                    const SizedBox(height: 12),
                    TextField(
                      controller: pass,
                      textDirection: TextDirection.ltr,
                      obscureText: obscure,
                      decoration: InputDecoration(
                        labelText: 'סיסמה',
                        prefixIcon: const Icon(Icons.lock),
                        border: const OutlineInputBorder(),
                        suffixIcon: IconButton(
                          onPressed: () => setState(
                            () => obscure = !obscure,
                          ),
                          icon: Icon(obscure
                              ? Icons.visibility
                              : Icons.visibility_off),
                        ),
                      ),
                    ),
                    const SizedBox(height: 24),
                    FilledButton(
                      onPressed: login,
                      child: const Padding(
                        padding: EdgeInsets.all(14),
                        child: Text('התחברות'),
                      ),
                    ),
                    Text(
                      error,
                      textAlign: TextAlign.center,
                      style: const TextStyle(
                        color: Colors.redAccent,
                      ),
                    ),
                  ],
                ),
        ),
      ),
    ),
  );
}

Widget itemLogo(dynamic item, {double size = 48}) {
  final image =
      '${item['stream_icon'] ?? item['cover'] ?? ''}';

  return image.startsWith('http')
      ? Image.network(
          image,
          width: size,
          height: size,
          fit: BoxFit.contain,
          cacheWidth: (size * 3).round(),
          errorBuilder: (_, __, ___) =>
              const Icon(Icons.tv, color: accent),
        )
      : const Icon(Icons.play_circle, color: accent);
}

class Home extends StatelessWidget {
  final Api api;

  const Home(this.api, {super.key});

  Future<void> lastChannel(BuildContext c) async {
    try {
      final p = await SharedPreferences.getInstance();
      final last = p.getString('last_${api.key}_live');

      if (last == null) {
        if (c.mounted) {
          ScaffoldMessenger.of(c).showSnackBar(
            const SnackBar(content: Text('אין ערוץ אחרון')),
          );
        }
        return;
      }

      final items = await api.channels();
      final index = items.indexWhere((x) => itemId(x) == last);

      if (!c.mounted) return;

      if (index >= 0) {
        Navigator.push(
          c,
          MaterialPageRoute(
            builder: (_) => Watch(api, 'live', items, index),
          ),
        );
      } else {
        ScaffoldMessenger.of(c).showSnackBar(
          const SnackBar(content: Text('הערוץ אינו זמין')),
        );
      }
    } catch (_) {
      if (c.mounted) {
        ScaffoldMessenger.of(c).showSnackBar(
          const SnackBar(content: Text('טעינת הערוץ נכשלה')),
        );
      }
    }
  }

  Widget tile(
    String title,
    IconData icon,
    VoidCallback action,
  ) => SizedBox(
    width: 160,
    height: 140,
    child: Card(
      child: InkWell(
        onTap: action,
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(icon, size: 42, color: accent),
            const SizedBox(height: 12),
            Text(title, style: const TextStyle(fontSize: 20)),
          ],
        ),
      ),
    ),
  );

  @override
  Widget build(BuildContext c) => Scaffold(
    appBar: AppBar(
      title: const Text('IPTV IL NEXT $appVersion'),
      actions: [
        IconButton(
          tooltip: 'התנתקות',
          icon: const Icon(Icons.logout),
          onPressed: () async {
            await storage.delete(key: 'account');
            api.dispose();

            if (c.mounted) {
              Navigator.pushReplacement(
                c,
                MaterialPageRoute(builder: (_) => const Login()),
              );
            }
          },
        ),
      ],
    ),
    body: Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(20),
        child: Wrap(
          spacing: 16,
          runSpacing: 16,
          alignment: WrapAlignment.center,
          children: [
            for (final entry in [
              ('ערוצים חיים', Icons.live_tv, 'live'),
              ('סרטים', Icons.movie, 'vod'),
              ('סדרות', Icons.video_library, 'series'),
            ])
              tile(entry.$1, entry.$2, () {
                Navigator.push(
                  c,
                  MaterialPageRoute(
                    builder: (_) => Library(api, entry.$3, entry.$1),
                  ),
                );
              }),
            tile(
              'מועדפים',
              Icons.favorite,
              () => Navigator.push(c, MaterialPageRoute(
                builder: (_) => Library(api, 'live', 'ערוצים מועדפים',
                    initialFavorites: true),
              )),
            ),
            tile(
              'ערוץ אחרון',
              Icons.history,
              () => lastChannel(c),
            ),
          ],
        ),
      ),
    ),
  );
}

class Library extends StatefulWidget {
  final Api api;
  final String type, title;
  final bool initialFavorites;

  const Library(
    this.api,
    this.type,
    this.title, {
    this.initialFavorites = false,
    super.key,
  });

  @override
  State<Library> createState() => _Library();
}

class _Library extends State<Library> {
  List cats = [];
  List items = [];

  Set<String> hidden = {};
  Set<String> fav = {};
  Set<String> hiddenItems = {};

  String? selected;
  String query = '';
  String error = '';

  bool busy = true;
  bool onlyFav = false;
  int generation = 0;
  bool categoriesFailed = false;

  String get key => '${widget.api.key}_${widget.type}';

  @override
  void initState() {
    super.initState();
    onlyFav = widget.initialFavorites;
    init();
  }

  Future<void> init() async {
    if (!mounted) return;
    setState(() { busy = true; error = ''; });
    try {
      final p = await SharedPreferences.getInstance();

      hidden = (p.getStringList('hidden_$key') ?? []).toSet();
      fav = (p.getStringList('fav_$key') ?? []).toSet();
      hiddenItems =
          (p.getStringList('hiddenItems_$key') ?? []).toSet();

      cats = await widget.api.catalog('get_${widget.type}_categories');
      categoriesFailed = false;

      final order = p.getStringList('order_$key') ?? [];

      int rank(dynamic x) {
        final i = order.indexOf('${x['category_id']}');
        return i < 0 ? order.length : i;
      }

      if (order.isNotEmpty) {
        cats.sort((a, b) => rank(a).compareTo(rank(b)));
      }

      await load();
    } catch (_) {
      if (mounted) {
        setState(() {
          busy = false;
          categoriesFailed = true;
          error = 'טעינת קטגוריות נכשלה';
        });
      }
    }
  }

  Future<void> load({bool refresh = false}) async {
    final g = ++generation;

    if (!mounted) return;

    setState(() {
      busy = true;
      error = '';
    });

    try {
      final r = await widget.api.catalog(
        widget.type == 'series'
            ? 'get_series'
            : 'get_${widget.type}_streams',
        category: selected,
        refresh: refresh,
      );

      if (mounted && g == generation) {
        setState(() {
          items = List.from(r);
          busy = false;
        });
      }
    } catch (_) {
      if (mounted && g == generation) {
        setState(() {
          busy = false;
          error = 'טעינת תוכן נכשלה';
        });
      }
    }
  }

  Future<void> manage() async {
    final copy = Set<String>.from(hidden);
    final ordered = List.from(cats);

    final ok = await showDialog<bool>(
      context: context,
      builder: (c) => StatefulBuilder(
        builder: (c, update) => AlertDialog(
          title: const Text('ניהול קטגוריות'),
          content: SizedBox(
            width: 450,
            height: 400,
            child: ReorderableListView.builder(
              itemCount: ordered.length,
              onReorder: (oldIndex, newIndex) {
                update(() {
                  if (newIndex > oldIndex) newIndex--;
                  final x = ordered.removeAt(oldIndex);
                  ordered.insert(newIndex, x);
                });
              },
              itemBuilder: (c, i) {
                final x = ordered[i];
                final id = '${x['category_id']}';

                return CheckboxListTile(
                  key: ValueKey(id),
                  title: Text('${x['category_name']}'),
                  value: !copy.contains(id),
                  onChanged: (v) => update(() {
                    if (v == true) {
                      copy.remove(id);
                    } else {
                      copy.add(id);
                    }
                  }),
                );
              },
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(c, false),
              child: const Text('ביטול'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(c, true),
              child: const Text('שמירה'),
            ),
          ],
        ),
      ),
    );

    if (ok != true || !mounted) return;

    setState(() {
      hidden = copy;
      cats = ordered;
      selected = null;
    });

    final p = await SharedPreferences.getInstance();

    await p.setStringList('hidden_$key', hidden.toList());

    await p.setStringList(
      'order_$key',
      cats.map((x) => '${x['category_id']}').toList(),
    );

    await load();
  }

  Future<void> toggle(dynamic x) async {
    setState(() {
      if (!fav.add(itemId(x))) fav.remove(itemId(x));
    });

    final p = await SharedPreferences.getInstance();
    await p.setStringList('fav_$key', fav.toList());
  }

  Future<void> hideItem(dynamic x) async {
    setState(() => hiddenItems.add(itemId(x)));

    final p = await SharedPreferences.getInstance();

    await p.setStringList(
      'hiddenItems_$key',
      hiddenItems.toList(),
    );
  }

  Future<void> restoreHidden() async {
    setState(() => hiddenItems.clear());

    final p = await SharedPreferences.getInstance();
    await p.remove('hiddenItems_$key');
  }

  Widget categoryChip(String name, String? id) =>
      Padding(
        padding: const EdgeInsets.symmetric(horizontal: 4),
        child: ChoiceChip(
          label: Text(name),
          selected: selected == id,
          onSelected: (_) {
            selected = id;
            load();
          },
        ),
      );

  @override
  Widget build(BuildContext c) {
    final visible = items.where((x) =>
        !hidden.contains('${x['category_id']}') &&
        !hiddenItems.contains(itemId(x)) &&
        (!onlyFav || fav.contains(itemId(x))) &&
        itemName(x).toLowerCase()
            .contains(query.toLowerCase())).toList();

    final wide = MediaQuery.of(c).size.width > 700;

    return Scaffold(
      appBar: AppBar(
        title: Text(widget.title),
        actions: [
          IconButton(
            tooltip: 'מועדפים',
            onPressed: () {
              setState(() {
                onlyFav = !onlyFav;
                if (onlyFav) selected = null;
              });
              if (onlyFav) load();
            },
            icon: Icon(
              onlyFav ? Icons.favorite : Icons.favorite_border,
            ),
          ),
          PopupMenuButton<String>(
            onSelected: (v) {
              if (v == 'categories') manage();
              if (v == 'restore') restoreHidden();
              if (v == 'refresh') load(refresh: true);
            },
            itemBuilder: (_) => const [
              PopupMenuItem(
                value: 'categories',
                child: Text('ניהול קטגוריות'),
              ),
              PopupMenuItem(
                value: 'restore',
                child: Text('שחזור תוכן מוסתר'),
              ),
              PopupMenuItem(
                value: 'refresh',
                child: Text('רענון'),
              ),
            ],
          ),
        ],
      ),
      body: Column(
        children: [
          Padding(
            padding: const EdgeInsets.all(10),
            child: TextField(
              onChanged: (s) => setState(() => query = s),
              decoration: const InputDecoration(
                prefixIcon: Icon(Icons.search),
                hintText: 'חיפוש',
                border: OutlineInputBorder(),
              ),
            ),
          ),
          if (!wide)
            SizedBox(
              height: 55,
              child: ListView(
                scrollDirection: Axis.horizontal,
                padding: const EdgeInsets.all(6),
                children: [
                  categoryChip('הכל', null),
                  for (final x in cats.where((x) =>
                      !hidden.contains('${x['category_id']}')))
                    categoryChip(
                      '${x['category_name']}',
                      '${x['category_id']}',
                    ),
                ],
              ),
            ),
          Expanded(
            child: Row(
              children: [
                if (wide)
                  SizedBox(
                    width: 210,
                    child: ListView(
                      children: [
                        ListTile(
                          title: const Text('הכל'),
                          selected: selected == null,
                          onTap: () {
                            selected = null;
                            load();
                          },
                        ),
                        for (final x in cats.where((x) =>
                            !hidden.contains('${x['category_id']}')))
                          ListTile(
                            title: Text('${x['category_name']}'),
                            selected:
                                selected == '${x['category_id']}',
                            onTap: () {
                              selected = '${x['category_id']}';
                              load();
                            },
                          ),
                      ],
                    ),
                  ),
                Expanded(
                  child: busy
                      ? const Center(
                          child: CircularProgressIndicator(),
                        )
                      : error.isNotEmpty
                          ? Center(
                              child: TextButton(
                                onPressed: () => categoriesFailed ? init() : load(refresh: true),
                                child: Text(error),
                              ),
                            )
                          : visible.isEmpty
                              ? const Center(child: Text('אין תוכן'))
                              : ListView.builder(
                                  itemCount: visible.length,
                                  itemBuilder: (c, i) {
                                    final x = visible[i];

                                    return Card(
                                      key: ValueKey(itemId(x)),
                                      margin: const EdgeInsets.symmetric(
                                        horizontal: 8,
                                        vertical: 3,
                                      ),
                                      child: ListTile(
                                        leading: itemLogo(x),
                                        title: Text(itemName(x)),
                                        subtitle: widget.type == 'live' && archiveDays(x) > 0
                                            ? Text('Catch-up · ${archiveDays(x)} ימים')
                                            : null,
                                        trailing: IconButton(
                                          onPressed: () => toggle(x),
                                          icon: Icon(
                                            fav.contains(itemId(x))
                                                ? Icons.favorite
                                                : Icons.favorite_border,
                                            color: fav.contains(itemId(x))
                                                ? accent
                                                : null,
                                          ),
                                        ),
                                        onLongPress: () async {
                                          final ok = await showDialog<bool>(
                                            context: c,
                                            builder: (d) => AlertDialog(
                                              title: Text(itemName(x)),
                                              content: const Text(
                                                'להסתיר את הפריט?',
                                              ),
                                              actions: [
                                                TextButton(
                                                  onPressed: () =>
                                                      Navigator.pop(d),
                                                  child: const Text('ביטול'),
                                                ),
                                                TextButton(
                                                  onPressed: () =>
                                                      Navigator.pop(d, true),
                                                  child: const Text('הסתרה'),
                                                ),
                                              ],
                                            ),
                                          );

                                          if (ok == true && mounted) {
                                            hideItem(x);
                                          }
                                        },
                                        onTap: () async {
                                          await Navigator.push(
                                            c,
                                            MaterialPageRoute(
                                              builder: (_) =>
                                                  widget.type == 'series'
                                                      ? Episodes(widget.api, x)
                                                      : Watch(widget.api,
                                                          widget.type, visible, i),
                                            ),
                                          );
                                          if (!mounted) return;
                                          final prefs = await SharedPreferences.getInstance();
                                          if (mounted) setState(() {
                                            fav = (prefs.getStringList('fav_$key') ?? []).toSet();
                                          });
                                        },
                                      ),
                                    );
                                  },
                                ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class Episodes extends StatefulWidget {
  final Api api;
  final dynamic item;

  const Episodes(this.api, this.item, {super.key});

  @override
  State<Episodes> createState() => _Episodes();
}

class _Episodes extends State<Episodes> {
  late final Future<dynamic> data;

  @override
  void initState() {
    super.initState();

    data = widget.api.get('get_series_info', {
      'series_id': '${widget.item['series_id']}',
    });
  }

  @override
  Widget build(BuildContext c) => Scaffold(
    appBar: AppBar(title: Text(itemName(widget.item))),
    body: FutureBuilder<dynamic>(
      future: data,
      builder: (c, s) {
        if (s.hasError) {
          return const Center(
            child: Text('טעינת פרקים נכשלה'),
          );
        }

        if (!s.hasData) {
          return const Center(
            child: CircularProgressIndicator(),
          );
        }

        final e = s.data['episodes'];

        if (e is! Map) {
          return const Center(child: Text('אין פרקים'));
        }

        final info = s.data['info'];
        final seasons = e.keys.toList();

        seasons.sort((a, b) =>
            (int.tryParse('$a') ?? 0)
                .compareTo(int.tryParse('$b') ?? 0));

        final all = <dynamic>[];
        final offsets = <dynamic, int>{};

        for (final season in seasons) {
          offsets[season] = all.length;

          if (e[season] is List) {
            all.addAll(e[season]);
          }
        }

        return ListView(
          children: [
            if (info is Map &&
                '${info['plot'] ?? ''}'.isNotEmpty)
              Padding(
                padding: const EdgeInsets.all(18),
                child: Text('${info['plot']}'),
              ),
            for (final season in seasons)
              if (e[season] is List)
                ExpansionTile(
                  title: Text('עונה $season'),
                  initiallyExpanded: season == seasons.first,
                  children: [
                    for (int i = 0; i < e[season].length; i++)
                      ListTile(
                        leading: const Icon(
                          Icons.play_circle,
                          color: accent,
                        ),
                        title: Text(itemName(e[season][i])),
                        onTap: () => Navigator.push(
                          c,
                          MaterialPageRoute(
                            builder: (_) => Watch(
                              widget.api,
                              'series',
                              all,
                              offsets[season]! + i,
                            ),
                          ),
                        ),
                      ),
                  ],
                ),
          ],
        );
      },
    ),
  );
}

class ChannelPicker extends StatefulWidget {
  final Api api;
  final List<dynamic> initial;
  final String currentId;

  const ChannelPicker(
    this.api,
    this.initial,
    this.currentId, {
    super.key,
  });

  @override
  State<ChannelPicker> createState() => _ChannelPicker();
}

class _ChannelPicker extends State<ChannelPicker> {
  List<dynamic> channels = [];
  String query = '';
  bool loading = true;
  bool failed = false;
  bool favoriteOnly = false;
  Set<String> favorites = {};
  late final ScrollController channelScroll;

  @override
  void initState() {
    super.initState();
    channels = List.from(widget.initial);
    final current = channels.indexWhere((x) => itemId(x) == widget.currentId);
    channelScroll = ScrollController(initialScrollOffset:
        current < 0 ? 0 : current * 64.0);
    load();
  }

  void resetChannelScroll() {
    if (channelScroll.hasClients) channelScroll.jumpTo(0);
  }

  @override
  void dispose() {
    channelScroll.dispose();
    super.dispose();
  }

  Future<void> load() async {
    try {
      final p = await SharedPreferences.getInstance();
      final savedFavorites =
          (p.getStringList('fav_${widget.api.key}_live') ?? []).toSet();
      if (mounted) setState(() => favorites = savedFavorites);
      final result = await widget.api.channels();
      if (!mounted) return;

      setState(() {
        if (result.isNotEmpty) channels = result;
        loading = false;
      });
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || !channelScroll.hasClients ||
            query.isNotEmpty || favoriteOnly) return;
        final current = channels.indexWhere((x) => itemId(x) == widget.currentId);
        if (current >= 0) {
          channelScroll.jumpTo((current * 64.0).clamp(
              0.0, channelScroll.position.maxScrollExtent).toDouble());
        }
      });
    } catch (_) {
      if (mounted) {
        setState(() {
          loading = false;
          failed = true;
        });
      }
    }
  }

  @override
  Widget build(BuildContext c) {
    final filtered = channels.where((x) =>
        (!favoriteOnly || favorites.contains(itemId(x))) &&
        itemName(x).toLowerCase()
            .contains(query.toLowerCase())).toList();

    return SafeArea(
      child: Column(
        children: [
          ListTile(
            title: const Text(
              'רשימת ערוצים',
              style: TextStyle(fontSize: 22),
            ),
            subtitle: Text('${filtered.length} ערוצים'),
            trailing: IconButton(
              onPressed: () => Navigator.pop(c),
              icon: const Icon(Icons.close),
            ),
          ),
          Padding(
            padding: const EdgeInsets.all(10),
            child: TextField(
              onChanged: (v) { setState(() => query = v); resetChannelScroll(); },
              decoration: const InputDecoration(
                hintText: 'חיפוש ערוץ',
                prefixIcon: Icon(Icons.search),
                border: OutlineInputBorder(),
              ),
            ),
          ),
          FilterChip(
            label: const Text('מועדפים בלבד'),
            avatar: const Icon(Icons.favorite_border),
            selected: favoriteOnly,
            onSelected: (v) { setState(() => favoriteOnly = v); resetChannelScroll(); },
          ),
          if (loading) const LinearProgressIndicator(),
          if (failed)
            const Text('מוצגת הרשימה המקומית'),
          Expanded(
            child: filtered.isEmpty
                ? const Center(child: Text('לא נמצאו ערוצים'))
                : ListView.builder(
                    controller: channelScroll,
                    itemExtent: 64,
                    itemCount: filtered.length,
                    itemBuilder: (c, i) {
                      final x = filtered[i];
                      final active = itemId(x) == widget.currentId;

                      return ListTile(
                        autofocus: active,
                        selected: active,
                        selectedTileColor: accent.withValues(alpha: 0.15),
                        leading: itemLogo(x),
                        title: Text(itemName(x)),
                        trailing: Icon(
                          active ? Icons.play_arrow
                              : archiveDays(x) > 0 ? Icons.history : Icons.tv,
                          color: active ? accent : null,
                        ),
                        onTap: () => Navigator.pop(c, x),
                      );
                    },
                  ),
          ),
        ],
      ),
    );
  }
}

class Watch extends StatefulWidget {
  final Api api;
  final String type;
  final List items;
  final int start;

  const Watch(
    this.api,
    this.type,
    this.items,
    this.start, {
    super.key,
  });

  @override
  State<Watch> createState() => _Watch();
}

class _Watch extends State<Watch> {
  late final Player player;
  late final VideoController video;
  late final List<dynamic> playlist;
  late int index;

  bool busy = true;
  bool overlay = true;
  bool switching = false;
  bool changing = false;
  bool autoNext = true;
  bool fullscreen = false;
  bool epgBusy = false;
  bool waitingForBuffer = false;
  bool reconnectUsed = false;
  bool favorite = false;
  Program? archive;
  int? queuedIndex;
  String preferredLiveExtension = 'ts';
  final FocusNode videoFocus = FocusNode(debugLabel: 'Playback surface');
  final FocusNode firstControl = FocusNode(debugLabel: 'Video controls');

  String error = '';
  List<Program> programs = [];

  BoxFit fit = BoxFit.contain;

  Timer? timer, saveTimer, clock, epgTimer, reconnectTimer;

  StreamSubscription<String>? errors;
  StreamSubscription<bool>? completed, buffering;

  int generation = 0;
  double swipe = 0;

  bool get live => widget.type == 'live';
  bool get liveEdge => live && archive == null;
  dynamic get item => playlist[index];

  String get id => itemId(item);
  String get name => itemName(item);

  String get resumeKey =>
      'resume_${widget.api.key}_${widget.type}_$id';

  int get now =>
      DateTime.now().millisecondsSinceEpoch ~/ 1000;

  Program? get currentProgram {
    for (final p in programs) {
      if (p.start <= now && p.end > now) return p;
    }
    return null;
  }

  Program? get nextProgram {
    final current = currentProgram;

    for (final p in programs) {
      if (p.start >= (current?.end ?? now + 1)) return p;
    }

    return null;
  }

  @override
  void initState() {
    super.initState();

    playlist = List<dynamic>.from(widget.items);
    index = widget.start;

    player = Player();
    video = VideoController(player);
    unawaited(WakelockPlus.enable().catchError((_) {}));

    buffering = player.stream.buffering.listen((value) {
      if (mounted && waitingForBuffer != value) {
        setState(() => waitingForBuffer = value);
      }
    });
    errors = player.stream.error.listen((e) {
      if (mounted && !busy && !switching && !changing) {
        playbackFailed();
      }
    });

    completed = player.stream.completed.listen((v) {
      if (v && mounted && !busy && !switching && archive != null) {
        showInfo();
        return;
      }
      if (v && mounted && !busy && !switching && !changing && liveEdge) {
        playbackFailed();
        return;
      }
      if (v &&
          mounted &&
          !busy &&
          !switching &&
          widget.type == 'series' &&
          autoNext &&
          index < playlist.length - 1) {
        change(index + 1);
      }
    });

    saveTimer = Timer.periodic(
      const Duration(seconds: 10),
      (_) => save(),
    );

    clock = Timer.periodic(
      const Duration(seconds: 15),
      (_) {
        if (mounted && live) setState(() {});
      },
    );

    if (live) {
      epgTimer = Timer.periodic(
        const Duration(minutes: 5),
        (_) => loadEpg(generation, refresh: true),
      );
    }

    open();
  }

  void playbackFailed() {
    if (!mounted || reconnectTimer?.isActive == true) return;
    setState(() => error = 'שגיאת ניגון');
    showInfo();
    if (liveEdge && !reconnectUsed) {
      reconnectUsed = true;
      final g = generation;
      reconnectTimer = Timer(const Duration(seconds: 2), () {
        if (mounted && g == generation && !switching && !changing) {
          open();
        }
      });
    }
  }

  Future<void> refreshFavorite() async {
    if (!live) return;
    final channelId = id;
    final prefs = await SharedPreferences.getInstance();
    if (mounted && id == channelId) {
      setState(() => favorite =
          (prefs.getStringList('fav_${widget.api.key}_live') ?? []).contains(id));
    }
  }

  Future<void> toggleFavorite() async {
    final channelId = id;
    final prefs = await SharedPreferences.getInstance();
    final key = 'fav_${widget.api.key}_live';
    final values = (prefs.getStringList(key) ?? []).toSet();
    if (!values.add(channelId)) values.remove(channelId);
    await prefs.setStringList(key, values.toList());
    if (mounted && id == channelId) setState(() => favorite = values.contains(id));
    showInfo();
  }

  Future<void> save() async {
    if (!live && !busy && error.isEmpty) {
      final k = resumeKey;
      final pos = player.state.position.inSeconds;
      final total = player.state.duration.inSeconds;

      final p = await SharedPreferences.getInstance();

      await p.setInt(
        k,
        total > 0 && pos >= total - 10 ? 0 : pos,
      );
    }
  }

  void showInfo() {
    if (!mounted) return;

    setState(() => overlay = true);
    timer?.cancel();

    timer = Timer(
      const Duration(seconds: 12),
      () {
        if (mounted && !busy && error.isEmpty && videoFocus.hasPrimaryFocus) {
          setState(() => overlay = false);
        }
      },
    );
  }

  Future<void> loadEpg(
    int g, {
    bool refresh = false,
  }) async {
    if (!mounted || !live) return;

    final channel = item;

    setState(() => epgBusy = true);

    try {
      final result = await widget.api.epg(
        channel,
        refresh: refresh,
      );

      if (mounted && g == generation) {
        setState(() {
          programs = result;
          epgBusy = false;
        });
      }
    } catch (_) {
      if (mounted && g == generation) {
        setState(() => epgBusy = false);
      }
    }
  }

  Future<void> open() async {
    if (!mounted || switching) return;

    reconnectTimer?.cancel();
    switching = true;
    final g = ++generation;

    setState(() {
      busy = true;
      error = '';
      if (archive == null) programs = [];
      waitingForBuffer = false;
    });

    unawaited(refreshFavorite().catchError((_) {}));
    showInfo();

    final type = widget.type == 'vod'
        ? 'movie'
        : widget.type;

    final urls = archive != null
        ? widget.api.catchupUrls(item, archive!)
        : <String>[
            if ('${item['direct_source'] ?? ''}'.startsWith('http'))
              '${item['direct_source']}',
            if (live) ...[
              widget.api.url(type, id, preferredLiveExtension),
              widget.api.url(type, id,
                  preferredLiveExtension == 'ts' ? 'm3u8' : 'ts'),
            ] else
              widget.api.url(type, id,
                  '${item['container_extension'] ?? 'mp4'}'),
          ];

    if (live) loadEpg(g);

    try {
      for (final url in urls.toSet()) {
        if (!mounted || g != generation) return;

        if (queuedIndex != null && queuedIndex != index) return;
        StreamSubscription<bool>? readySubscription;
        try {
          await player.stop().timeout(const Duration(seconds: 4));
          if (!mounted || g != generation) return;

          final ready = Completer<void>();
          readySubscription = player.stream.playing.listen((playing) {
            if (playing && !ready.isCompleted) ready.complete();
          });
          // Keep a single playback open at a time, and cancel the listener on failure.
          final timeout = Duration(seconds: liveEdge ? 10 : archive != null ? 12 : 22);
          await Future.wait<void>([
            ready.future,
            player.open(Media(url), play: true),
          ], eagerError: true).timeout(timeout);

          if (!mounted || g != generation) return;
          if (queuedIndex != null && queuedIndex != index) return;
          if (liveEdge) {
            if (url.endsWith('.m3u8')) preferredLiveExtension = 'm3u8';
            if (url.endsWith('.ts')) preferredLiveExtension = 'ts';
          }

          final p = await SharedPreferences.getInstance();

          if (!live) {
            final pos = p.getInt(resumeKey) ?? 0;

            if (pos > 0 && mounted && g == generation) {
              await player.seek(Duration(seconds: pos));
            }
          }

          if (!mounted || g != generation) return;

          await p.setString(
            'last_${widget.api.key}_${widget.type}',
            id,
          );

          if (mounted && g == generation) {
            setState(() => busy = false);
            showInfo();
          }

          return;
        } catch (_) {
          // Try the next supported stream format, without exposing stream credentials.
        } finally {
          await readySubscription?.cancel();
        }
      }

      if (mounted && g == generation && queuedIndex == null) {
        setState(() {
          busy = false;
          error = archive != null
              ? 'ההקלטה אינה זמינה או שהשרת אינו תומך בפורמט'
              : 'לא ניתן לנגן. נסה שוב.';
        });
      }
    } finally {
      switching = false;
      if (!changing) drainQueue();
    }
  }

  void drainQueue() {
    final pending = queuedIndex;
    queuedIndex = null;
    if (mounted && pending != null && pending != index) {
      unawaited(change(pending));
    }
  }

  Future<void> change(int next) async {
    if (!mounted || next < 0 || next >= playlist.length) return;
    if (switching || changing) {
      queuedIndex = next == index ? null : next;
      return;
    }
    if (next == index) return;

    changing = true;

    try {
      await save();

      if (!mounted) return;

      reconnectTimer?.cancel();
      reconnectUsed = false;
      setState(() {
        index = next;
        archive = null;
      });
      await open();
    } finally {
      changing = false;
      drainQueue();
    }
  }

  void zap(int n) {
    if (!live || playlist.isEmpty) return;
    change(((queuedIndex ?? index) + n + playlist.length) % playlist.length);
  }

  Future<void> startCatchup(Program program) async {
    if (!live || switching || changing) return;
    if (!canCatchup(item, program, now)) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('ההקלטה אינה זמינה בערוץ זה')));
      return;
    }
    reconnectTimer?.cancel();
    setState(() => archive = program);
    await open();
  }

  Future<void> returnLive() async {
    if (archive == null || switching || changing) return;
    setState(() => archive = null);
    reconnectUsed = false;
    await open();
  }

  void seek(int seconds) {
    if (liveEdge || busy) return;

    final max = player.state.duration.inSeconds;

    if (max <= 0) return;

    final pos = (
      player.state.position.inSeconds + seconds
    ).clamp(0, max).toInt();

    player.seek(Duration(seconds: pos));
    showInfo();
  }

  void resize() {
    setState(() {
      fit = fit == BoxFit.contain
          ? BoxFit.cover
          : fit == BoxFit.cover
              ? BoxFit.fill
              : BoxFit.contain;
    });

    showInfo();
  }

  Future<void> toggleFullscreen() async {
    fullscreen = !fullscreen;

    if (fullscreen) {
      await SystemChrome.setEnabledSystemUIMode(
        SystemUiMode.immersiveSticky,
      );

      await SystemChrome.setPreferredOrientations([
        DeviceOrientation.landscapeLeft,
        DeviceOrientation.landscapeRight,
      ]);
    } else {
      await SystemChrome.setEnabledSystemUIMode(
        SystemUiMode.edgeToEdge,
      );

      await SystemChrome.setPreferredOrientations([]);
    }

    if (mounted) {
      setState(() {});
      showInfo();
    }
  }

  Future<void> channelList() async {
    timer?.cancel();

    final selected = await showDialog<dynamic>(
      context: context,
      builder: (c) => Dialog(
        insetPadding: const EdgeInsets.all(12),
        child: SizedBox(
          width: 600,
          height: MediaQuery.of(c).size.height * 0.85,
          child: ChannelPicker(
            widget.api,
            List<dynamic>.from(playlist),
            id,
          ),
        ),
      ),
    );

    if (!mounted) return;

    if (selected != null) {
      var target = playlist.indexWhere(
        (x) => itemId(x) == itemId(selected),
      );

      if (target < 0) {
        playlist.add(selected);
        target = playlist.length - 1;
      }

      if (target == index && archive != null) {
        await returnLive();
      } else {
        await change(target);
      }
    }

    showInfo();
  }

  Future<void> audioMenu() async {
    timer?.cancel();

    await showModalBottomSheet<void>(
      context: context,
      builder: (c) => SafeArea(
        child: ListView(
          shrinkWrap: true,
          children: [
            const ListTile(title: Text('בחירת שמע')),
            ListTile(
              title: const Text('אוטומטי'),
              onTap: () {
                player.setAudioTrack(AudioTrack.auto());
                Navigator.pop(c);
              },
            ),
            for (final track in player.state.tracks.audio)
              ListTile(
                title: Text(
                  track.title ?? track.language ?? track.id,
                ),
                onTap: () {
                  player.setAudioTrack(track);
                  Navigator.pop(c);
                },
              ),
          ],
        ),
      ),
    );

    showInfo();
  }

  Future<void> subtitleMenu() async {
    timer?.cancel();

    await showModalBottomSheet<void>(
      context: context,
      builder: (c) => SafeArea(
        child: ListView(
          shrinkWrap: true,
          children: [
            const ListTile(title: Text('כתוביות')),
            ListTile(
              title: const Text('ללא כתוביות'),
              onTap: () {
                player.setSubtitleTrack(SubtitleTrack.no());
                Navigator.pop(c);
              },
            ),
            for (final track in player.state.tracks.subtitle)
              ListTile(
                title: Text(
                  track.title ?? track.language ?? track.id,
                ),
                onTap: () {
                  player.setSubtitleTrack(track);
                  Navigator.pop(c);
                },
              ),
          ],
        ),
      ),
    );

    showInfo();
  }

  String epgTime(int value) {
    final d = DateTime.fromMillisecondsSinceEpoch(
      value * 1000,
    );

    return '${d.hour.toString().padLeft(2, '0')}:'
        '${d.minute.toString().padLeft(2, '0')}';
  }

  Future<void> epgMenu() async {
    timer?.cancel();

    final channel = item;
    final selectedChannel = id;
    final days = archiveDays(channel);

    Future<List<Program>> future =
        widget.api.epg(channel, history: true);

    String filter = 'all';

    final selected = await showDialog<Program>(
      context: context,
      builder: (c) => StatefulBuilder(
        builder: (c, update) => Dialog(
          insetPadding: const EdgeInsets.all(12),
          child: SizedBox(
            width: 650,
            height: MediaQuery.of(c).size.height * 0.85,
            child: Column(
              children: [
                ListTile(
                  title: const Text('לוח שידורים ו-Catch-up'),
                  subtitle: Text(
                    '${itemName(channel)}\n'
                    '${days > 0 ? "ארכיון עד $days ימים" : "ללא ארכיון מדווח"}',
                  ),
                  trailing: IconButton(
                    icon: const Icon(Icons.refresh),
                    onPressed: () => update(() {
                      future = widget.api.epg(
                        channel,
                        history: true,
                        refresh: true,
                      );
                    }),
                  ),
                ),
                SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  child: Row(
                    children: [
                      for (final e in [
                        ('all', 'הכל'),
                        ('today', 'היום'),
                        ('archive', 'הקלטות'),
                        ('future', 'בהמשך'),
                      ])
                        Padding(
                          padding: const EdgeInsets.all(4),
                          child: ChoiceChip(
                            label: Text(e.$2),
                            selected: filter == e.$1,
                            onSelected: (_) => update(
                              () => filter = e.$1,
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
                Expanded(
                  child: FutureBuilder<List<Program>>(
                    future: future,
                    builder: (c, s) {
                      if (s.connectionState ==
                          ConnectionState.waiting) {
                        return const Center(
                          child: CircularProgressIndicator(),
                        );
                      }

                      if (s.hasError) {
                        return const Center(child: Text('טעינת לוח השידורים נכשלה'));
                      }
                      final list = (s.data ?? []).where((p) {
                        final d =
                            DateTime.fromMillisecondsSinceEpoch(
                              p.start * 1000,
                            );

                        final today = DateTime.now();

                        if (filter == 'archive') {
                          return canCatchup(channel, p, now);
                        }

                        if (filter == 'future') {
                          return p.start > now;
                        }

                        if (filter == 'today') {
                          return d.year == today.year &&
                              d.month == today.month &&
                              d.day == today.day;
                        }

                        return p.end >= now ||
                            canCatchup(channel, p, now);
                      }).toList();

                      if (list.isEmpty) {
                        return const Center(
                          child: Text('לא נמצאו תוכניות זמינות'),
                        );
                      }

                      return ListView.builder(
                        itemCount: list.length,
                        itemBuilder: (c, i) {
                          final p = list[i];

                          final active =
                              p.start <= now && p.end > now;

                          final available =
                              canCatchup(channel, p, now);

                          return ListTile(
                            selected: active,
                            selectedTileColor:
                                accent.withValues(alpha: 0.15),
                            leading: Icon(
                              available
                                ? Icons.replay_circle_filled
                                : Icons.schedule,
                              color: available ? accent : null,
                            ),
                            title: Text(p.title),
                            subtitle: Text(
                              '${epgDate(p.start)} | '
                              '${epgTime(p.start)} - ${epgTime(p.end)}'
                              '${active ? " • משודר עכשיו" : ""}'
                              '\n${p.description}',
                              maxLines: 3,
                              overflow: TextOverflow.ellipsis,
                            ),
                            trailing: available
                              ? const Icon(
                                  Icons.play_arrow,
                                  color: accent,
                                )
                              : null,
                            onTap: () {
                              if (available) {
                                Navigator.pop(c, p);
                              } else {
                                showDialog<void>(
                                  context: c,
                                  builder: (dialogContext) => AlertDialog(
                                    title: Text(p.title),
                                    content: SingleChildScrollView(
                                      child: Text('${epgDate(p.start)} · '
                                          '${epgTime(p.start)} - ${epgTime(p.end)}\n'
                                          '${p.description.isEmpty ? "אין תיאור זמין" : p.description}'),
                                    ),
                                    actions: [
                                      TextButton(
                                        onPressed: () => Navigator.pop(dialogContext),
                                        child: const Text('סגירה'),
                                      ),
                                    ],
                                  ),
                                );
                              }
                            },
                          );
                        },
                      );
                    },
                  ),
                ),
                Wrap(
                  alignment: WrapAlignment.center,
                  spacing: 8,
                  children: [
                    if (epgDiagnostics)
                      TextButton.icon(
                        onPressed: () => showEpgDiagnosticDialog(c),
                        icon: const Icon(Icons.bug_report),
                        label: const Text('אבחון EPG'),
                      ),
                    TextButton(
                      onPressed: () => Navigator.pop(c),
                      child: const Text('סגירה'),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );

    if (!mounted || id != selectedChannel) return;

    if (selected != null) {
      await startCatchup(selected);
    } else {
      loadEpg(generation);
    }

    showInfo();
  }

  Widget epgInfo() {
    final current = currentProgram;
    final next = nextProgram;

    if (current == null) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (epgBusy)
            const LinearProgressIndicator(),
          Text(
            epgBusy
                ? 'טוען נתוני EPG...'
                : 'אין מידע על התוכנית הנוכחית',
            style: const TextStyle(color: Colors.white54),
          ),
          if (next != null)
            Text(
              'הבא: ${next.title} | ${epgTime(next.start)}',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
        ],
      );
    }

    final total = current.end - current.start;

    final progress = total > 0
        ? ((now - current.start) / total)
            .clamp(0.0, 1.0).toDouble()
        : 0.0;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const Text(
          'משודר עכשיו',
          style: TextStyle(color: accent, fontSize: 12),
        ),
        Text(
          current.title,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: const TextStyle(
            fontWeight: FontWeight.bold,
            fontSize: 16,
          ),
        ),
        const SizedBox(height: 6),
        LinearProgressIndicator(
          value: progress,
          color: accent,
        ),
        const SizedBox(height: 4),
        Text(
          '${epgTime(current.start)} - ${epgTime(current.end)}'
          ' | נותרו ${(current.end - now + 59) ~/ 60} דקות',
        ),
        if (next != null)
          Text(
            'הבא: ${next.title} | '
            '${epgTime(next.start)} - ${epgTime(next.end)}',
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
        if (canCatchup(item, current, now))
          Padding(
            padding: const EdgeInsets.only(top: 6),
            child: FilledButton.icon(
              onPressed: busy || switching ? null : () => startCatchup(current),
              icon: const Icon(Icons.restart_alt),
              label: const Text('צפייה מההתחלה'),
            ),
          ),
      ],
    );
  }

  Future<void> programDetails() async {
    timer?.cancel();

    final p = archive ?? currentProgram;

    await showDialog<void>(
      context: context,
      builder: (c) => AlertDialog(
        title: Text(name),
        content: SingleChildScrollView(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Center(child: itemLogo(item, size: 80)),
              const SizedBox(height: 16),
              if (p != null) ...[
                Text(
                  p.title,
                  style: const TextStyle(
                    fontSize: 20,
                    fontWeight: FontWeight.bold,
                  ),
                ),
                Text(
                  '${epgTime(p.start)} - ${epgTime(p.end)}',
                ),
                const SizedBox(height: 12),
                Text(
                  p.description.isEmpty
                      ? 'אין תיאור זמין'
                      : p.description,
                ),
              ] else
                const Text('אין נתוני תוכנית זמינים'),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(c),
            child: const Text('סגירה'),
          ),
        ],
      ),
    );

    showInfo();
  }

  Widget vodControls() => StreamBuilder<Duration>(
    stream: player.stream.position,
    builder: (c, s) {
      final pos = s.data ?? player.state.position;
      final total = player.state.duration;
      final max = total.inSeconds.toDouble();

      return Column(
        children: [
          Slider(
            value: max > 0
                ? pos.inSeconds.toDouble()
                    .clamp(0.0, max).toDouble()
                : 0,
            max: max > 0 ? max : 1,
            onChanged: max > 0 && !busy
                ? (v) {
                    player.seek(Duration(seconds: v.toInt()));
                    showInfo();
                  }
                : null,
          ),
          Text('${formatTime(pos)} / ${formatTime(total)}'),
          Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              IconButton(
                onPressed: () => seek(-15),
                icon: const Icon(Icons.replay_10),
              ),
              StreamBuilder<bool>(
                stream: player.stream.playing,
                builder: (_, s) => IconButton(
                  onPressed: busy
                      ? null
                      : () {
                          player.playOrPause();
                          showInfo();
                        },
                  iconSize: 36,
                  icon: Icon(
                    (s.data ?? player.state.playing)
                        ? Icons.pause_circle
                        : Icons.play_circle,
                  ),
                ),
              ),
              IconButton(
                onPressed: () => seek(15),
                icon: const Icon(Icons.forward_10),
              ),
              if (widget.type == 'series' &&
                  index < playlist.length - 1)
                IconButton(
                  tooltip: 'הפרק הבא',
                  onPressed: () => change(index + 1),
                  icon: const Icon(Icons.skip_next),
                ),
            ],
          ),
        ],
      );
    },
  );

  @override
  void dispose() {
    generation++;

    timer?.cancel();
    saveTimer?.cancel();
    clock?.cancel();
    epgTimer?.cancel();
    reconnectTimer?.cancel();

    errors?.cancel();
    completed?.cancel();
    buffering?.cancel();
    videoFocus.dispose();
    firstControl.dispose();
    unawaited(WakelockPlus.disable().catchError((_) {}));

    save();
    player.dispose();

    SystemChrome.setEnabledSystemUIMode(
      SystemUiMode.edgeToEdge,
    );

    SystemChrome.setPreferredOrientations([]);

    super.dispose();
  }

  @override
  Widget build(BuildContext c) => Scaffold(
    backgroundColor: Colors.black,
    body: Focus(
      focusNode: videoFocus,
      autofocus: true,
      onKeyEvent: (_, e) {
        if (e is! KeyDownEvent && e is! KeyRepeatEvent) {
          return KeyEventResult.ignored;
        }

        final k = e.logicalKey;

        if (k == LogicalKeyboardKey.channelUp ||
            k == LogicalKeyboardKey.channelDown) {
          if (live) zap(k == LogicalKeyboardKey.channelUp ? 1 : -1);
          showInfo();
          return KeyEventResult.handled;
        }
        if (!videoFocus.hasPrimaryFocus) return KeyEventResult.ignored;
        if (k == LogicalKeyboardKey.arrowRight ||
            k == LogicalKeyboardKey.arrowLeft) {
          final n = k == LogicalKeyboardKey.arrowRight ? 1 : -1;
          if (liveEdge) {
            zap(n);
          } else {
            seek(n * 15);
          }

          showInfo();
          return KeyEventResult.handled;
        }

        if (e is KeyRepeatEvent) return KeyEventResult.handled;

        if (k == LogicalKeyboardKey.enter ||
            k == LogicalKeyboardKey.select) {
          if (error.isNotEmpty) {
            reconnectUsed = false;
            open();
          } else {
            showInfo();
            WidgetsBinding.instance.addPostFrameCallback((_) {
              if (mounted && overlay) firstControl.requestFocus();
            });
          }
          return KeyEventResult.handled;
        }

        if (k == LogicalKeyboardKey.arrowUp) {
          if (live && !busy) {
            channelList();
          } else {
            showInfo();
          }
          return KeyEventResult.handled;
        }

        if (k == LogicalKeyboardKey.arrowDown) {
          showInfo();
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (mounted && overlay) firstControl.requestFocus();
          });
          return KeyEventResult.handled;
        }

        return KeyEventResult.ignored;
      },
      child: Stack(
        children: [
          Positioned.fill(
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: () {
                if (overlay && !busy && error.isEmpty) {
                  setState(() => overlay = false);
                  videoFocus.requestFocus();
                } else {
                  showInfo();
                }
              },
              onDoubleTap: resize,
              onHorizontalDragStart: (_) => swipe = 0,
              onHorizontalDragUpdate: (d) {
                swipe += d.delta.dx;
              },
              onHorizontalDragEnd: (_) {
                if (swipe.abs() < 50) return;

                final n = swipe > 0 ? 1 : -1;

                if (liveEdge) {
                  zap(n);
                } else {
                  seek(n * 15);
                }

                showInfo();
              },
              child: Video(
                controller: video,
                controls: NoVideoControls,
                fit: fit,
              ),
            ),
          ),
          if (busy || (waitingForBuffer && error.isEmpty))
            const Center(
              child: CircularProgressIndicator(color: accent),
            ),
          if (error.isNotEmpty)
            Center(
              child: Card(
                child: Padding(
                  padding: const EdgeInsets.all(20),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(error),
                      FilledButton(
                        onPressed: () { reconnectUsed = false; open(); },
                        child: const Text('נסה שוב'),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          if (overlay)
            Positioned(
              top: 0,
              left: 0,
              right: 0,
              child: SafeArea(
                child: Container(
                  color: Colors.black54,
                  child: Row(
                    children: [
                      IconButton(
                        onPressed: () => Navigator.pop(c),
                        icon: const Icon(Icons.arrow_back),
                      ),
                      Expanded(
                        child: Text(
                          name,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      IconButton(
                        tooltip: 'מסך מלא',
                        onPressed: toggleFullscreen,
                        icon: Icon(
                          fullscreen
                              ? Icons.fullscreen_exit
                              : Icons.fullscreen,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          if (overlay)
            Positioned(
              bottom: 0,
              left: 0,
              right: 0,
              child: SafeArea(
                top: false,
                child: Container(
                  color: Colors.black87,
                  padding: const EdgeInsets.all(10),
                  child: ConstrainedBox(
                    constraints: BoxConstraints(
                      maxHeight: MediaQuery.sizeOf(c).height * 0.67,
                    ),
                    child: SingleChildScrollView(
                      child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      if (liveEdge) ...[
                        Row(
                          children: [
                            IconButton(
                              onPressed: () => zap(-1),
                              icon: const Icon(Icons.chevron_left),
                            ),
                            itemLogo(item, size: 36),
                            const SizedBox(width: 8),
                            Expanded(
                              child: Text(
                                name,
                                textAlign: TextAlign.center,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(fontSize: 18),
                              ),
                            ),
                            IconButton(
                              onPressed: () => zap(1),
                              icon: const Icon(Icons.chevron_right),
                            ),
                          ],
                        ),
                        epgInfo(),
                      ] else ...[
                        if (archive != null) ...[
                          Text('צפייה מהארכיון: ${archive!.title}'),
                          Text('${epgTime(archive!.start)} - ${epgTime(archive!.end)}'),
                          FilledButton.icon(
                            onPressed: switching ? null : returnLive,
                            icon: const Icon(Icons.live_tv),
                            label: const Text('חזרה לשידור חי'),
                          ),
                        ],
                        vodControls(),
                      ],
                      SingleChildScrollView(
                        scrollDirection: Axis.horizontal,
                        child: Row(
                          mainAxisAlignment: MainAxisAlignment.center,
                          children: [
                            if (live)
                              IconButton(
                                focusNode: firstControl,
                                tooltip: 'ערוצים',
                                onPressed: channelList,
                                icon: const Icon(Icons.list),
                              ),
                            if (live)
                              IconButton(
                                tooltip: 'לוח שידורים והקלטות',
                                onPressed: epgMenu,
                                icon: const Icon(Icons.calendar_month),
                              ),
                            if (live)
                              IconButton(
                                tooltip: 'פרטי תוכנית',
                                onPressed: programDetails,
                                icon: const Icon(Icons.info_outline),
                              ),
                            if (liveEdge && currentProgram != null &&
                                canCatchup(item, currentProgram!, now))
                              IconButton(
                                tooltip: 'צפייה מההתחלה',
                                onPressed: busy ? null : () {
                                  final program = currentProgram;
                                  if (program != null) startCatchup(program);
                                },
                                icon: const Icon(Icons.restart_alt, color: accent),
                              ),
                            if (live)
                              IconButton(
                                tooltip: favorite ? 'הסרה ממועדפים' : 'הוספה למועדפים',
                                onPressed: toggleFavorite,
                                icon: Icon(favorite ? Icons.favorite : Icons.favorite_border,
                                    color: favorite ? accent : null),
                              ),
                            if (archive != null)
                              IconButton(
                                tooltip: 'חזרה לשידור חי',
                                onPressed: returnLive,
                                icon: const Icon(Icons.live_tv, color: accent),
                              ),
                            IconButton(
                              focusNode: live ? null : firstControl,
                              tooltip: 'שמע',
                              onPressed: audioMenu,
                              icon: const Icon(Icons.audiotrack),
                            ),
                            IconButton(
                              tooltip: 'כתוביות',
                              onPressed: subtitleMenu,
                              icon: const Icon(Icons.subtitles),
                            ),
                            IconButton(
                              tooltip: 'גודל תמונה',
                              onPressed: resize,
                              icon: const Icon(Icons.aspect_ratio),
                            ),
                            IconButton(
                              tooltip: 'חיבור מחדש',
                              onPressed: open,
                              icon: const Icon(Icons.refresh),
                            ),
                            if (widget.type == 'series')
                              IconButton(
                                tooltip: 'פרק הבא אוטומטי',
                                onPressed: () {
                                  setState(() => autoNext = !autoNext);
                                  showInfo();
                                },
                                icon: Icon(
                                  Icons.playlist_play,
                                  color: autoNext
                                      ? accent
                                      : Colors.grey,
                                ),
                              ),
                            IconButton(
                              tooltip: 'הסתרת פקדים',
                              onPressed: () {
                                setState(() => overlay = false);
                                videoFocus.requestFocus();
                              },
                              icon: const Icon(Icons.keyboard_hide),
                            ),
                          ],
                        ),
                      ),
                    ],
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
