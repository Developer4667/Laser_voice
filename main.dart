import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_tts/flutter_tts.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:skio_usb_serial/skio_usb_serial.dart';
import 'package:speech_to_text/speech_to_text.dart';

// ---- Settings -------------------------------------------------------------
const int kBaud = 100; // default; editable in the app
const int kExtraGapMs = 150; // pause after each character; raise if letters drop
const String kLineEnd = '\n'; // what your receiver expects after the text

// Model names change over time. If one provider keeps failing with 404/422,
// check that provider's docs for the current name.
const String kGroqModel = 'openai/gpt-oss-20b';
const String kMistralModel = 'mistral-small-latest';
const String kGeminiModel = 'gemini-3.8-flash';

// Wake phrase: "hey jerry" (and common mishearings)
final RegExp kWake =
    RegExp(r'\b(hey|hay)\s+(jerry|gerry|jerri|jari|jerr|jeri)\b');

List<int> ascii(String s, int max) =>
    s.codeUnits.where((c) => c >= 32 && c < 127).take(max).toList();

// ---- AI gateway ------------------------------------------------------------
class ApiError implements Exception {
  ApiError(this.code, this.body);
  final int code;
  final String body;
  @override
  String toString() => 'HTTP $code ${body.substring(0, min(80, body.length))}';
}

http.Response _ok(http.Response r) {
  if (r.statusCode != 200) throw ApiError(r.statusCode, r.body);
  return r;
}

// Groq and Mistral both use the OpenAI-style chat completions format.
Future<String> openAiStyle(
    String url, String key, String model, String prompt) async {
  final r = _ok(await http
      .post(
        Uri.parse(url),
        headers: {
          'Content-Type': 'application/json',
          'Authorization': 'Bearer $key',
        },
        body: jsonEncode({
          'model': model,
          'messages': [
            {'role': 'user', 'content': prompt}
          ],
        }),
      )
      .timeout(const Duration(seconds: 12)));
  return (jsonDecode(r.body)['choices'][0]['message']['content'] ?? '')
      .toString();
}

Future<String> geminiCall(String key, String prompt) async {
  final r = _ok(await http
      .post(
        Uri.parse('https://generativelanguage.googleapis.com/v1beta/models/'
            '$kGeminiModel:generateContent'),
        headers: {'Content-Type': 'application/json', 'x-goog-api-key': key},
        body: jsonEncode({
          'contents': [
            {
              'parts': [
                {'text': prompt}
              ]
            }
          ]
        }),
      )
      .timeout(const Duration(seconds: 15)));
  final parts = jsonDecode(r.body)['candidates'][0]['content']['parts'] as List;
  return parts.map((p) => p['text'] ?? '').join('');
}

class Provider {
  Provider(this.name, this.call);
  final String name;
  final Future<String> Function(String key, String prompt) call;
  final ctl = TextEditingController();
  DateTime cooldownUntil = DateTime.fromMillisecondsSinceEpoch(0);
}

void main() => runApp(const MaterialApp(home: Home()));

class Home extends StatefulWidget {
  const Home({super.key});
  @override
  State<Home> createState() => _HomeState();
}

class _HomeState extends State<Home> {
  final stt = SpeechToText();
  final tts = FlutterTts();
  dynamic port; // open serial connection from UsbSerialPort.open
  final log = <String>[];
  final baudCtl = TextEditingController(text: '$kBaud');
  final gapCtl = TextEditingController(text: '$kExtraGapMs');
  final textCtl = TextEditingController();
  bool always = false;
  bool busy = false;
  bool _sttReady = false;
  Completer<void>? _done;

  // Order = preference. Providers without a key, or on cooldown after a
  // failure or rate limit, are skipped automatically.
  late final List<Provider> providers = [
    Provider(
        'Groq',
        (k, p) => openAiStyle(
            'https://api.groq.com/openai/v1/chat/completions',
            k,
            kGroqModel,
            p)),
    Provider(
        'Mistral',
        (k, p) => openAiStyle(
            'https://api.mistral.ai/v1/chat/completions', k, kMistralModel, p)),
    Provider('Gemini', geminiCall),
  ];

  void say(String s) => setState(() => log.insert(0, s));

  @override
  void initState() {
    super.initState();
    tts.setLanguage('en-IN');
    tts.setPitch(0.62); // lower, synthetic/robotic tone
    tts.setSpeechRate(0.40); // slower delivery
    tts.setVolume(1.0);
    tts.awaitSpeakCompletion(true);
    _loadSaved();
  }

  // Keys and serial settings are saved on the phone as you type.
  Future<void> _loadSaved() async {
    final sp = await SharedPreferences.getInstance();
    for (final p in providers) {
      p.ctl.text = sp.getString('key_${p.name}') ?? '';
      p.ctl.addListener(() => sp.setString('key_${p.name}', p.ctl.text));
    }
    final savedBaud = sp.getString('baud');
    // Move the old default (50) to the requested 100 baud setting.
    baudCtl.text = (savedBaud == null || savedBaud == '50') ? '100' : savedBaud;
    gapCtl.text = sp.getString('gap') ?? gapCtl.text;
    baudCtl.addListener(() => sp.setString('baud', baudCtl.text));
    gapCtl.addListener(() => sp.setString('gap', gapCtl.text));
    if (mounted) setState(() {});
  }

  Future<(String, String)> gateway(String command) async {
    final prompt =
        'You are Jerry, a small voice assistant with a 32-character display. '
        'Do what the command asks and output ONLY the text to show, in at '
        'most 30 characters of plain ASCII (letters, digits, spaces, basic '
        'punctuation, no emojis, no quotes). For "greet", output a friendly '
        'hello.\nCommand: $command';
    final errors = <String>[];
    final tried = <String>{};
    for (final pass in [0, 1]) {
      for (final p in providers) {
        final key = p.ctl.text.trim();
        if (key.isEmpty || tried.contains(p.name)) continue;
        if (pass == 0 && DateTime.now().isBefore(p.cooldownUntil)) continue;
        tried.add(p.name);
        try {
          final text = await p.call(key, prompt);
          final cleaned =
              String.fromCharCodes(ascii(text.trim().replaceAll('"', ''), 32));
          if (cleaned.isEmpty) throw 'empty reply';
          return (p.name, cleaned);
        } catch (e) {
          errors.add('${p.name}: $e');
          final limited = e is ApiError && (e.code == 429 || e.code >= 500);
          p.cooldownUntil =
              DateTime.now().add(Duration(seconds: limited ? 60 : 20));
        }
      }
    }
    throw errors.isEmpty ? 'no API keys set' : errors.join(' | ');
  }

  Future<void> connect() async {
    try {
      final ports = await UsbSerialPort.list(
          filters: const [DeviceFilter(vendorId: 0x1a86)]); // CH340
      if (ports.isEmpty) return say('No CH340 found (check OTG cable)');
      final access = await UsbSerialPort.access.requestAccess(ports.first);
      if (!access.isUsable) return say('USB permission denied');
      await port?.close();
      port = await UsbSerialPort.open(
        ports.first,
        config: SerialConfig(baudRate: int.parse(baudCtl.text)),
      );
      say('Connected at ${baudCtl.text} baud');
    } catch (e) {
      say('Connect error: $e'); // "Unsupported" = driver rejects this baud
    }
  }

  // One character at a time with a gap, so the receiver can keep up.
  Future<void> send(String text) async {
    if (port == null) return say('Not connected: tap Connect first');
    final baud = int.tryParse(baudCtl.text) ?? kBaud;
    final extra = int.tryParse(gapCtl.text) ?? kExtraGapMs;
    final delayMs = 10000 ~/ baud + extra;
    try {
      for (final b in utf8.encode(text + kLineEnd)) {
        await port.write(Uint8List.fromList([b]));
        await Future.delayed(Duration(milliseconds: delayMs));
      }
      say('Sent to laser: $text');
    } catch (e) {
      say('Send failed: $e');
    }
  }

  Future<void> handle(String command) async {
    // Clear the receiver display as soon as a new instruction is accepted,
    // before waiting for any AI/network response.
    await send('clear');
    say('You: $command');
    var reply = String.fromCharCodes(ascii(command, 32));
    var via = '';
    if (providers.every((p) => p.ctl.text.trim().isEmpty)) {
      say('No API keys set, so I will just echo your words.');
    } else {
      try {
        final r = await gateway(command);
        via = ' (${r.$1})';
        reply = r.$2;
      } catch (e) {
        say('All AIs failed: $e');
        return;
      }
    }
    say('Jerry$via: $reply');
    await Future.wait([tts.speak(reply), send(reply)]); // speaker + LCD
  }

  Future<bool> initStt() async {
    if (_sttReady) return true;
    _sttReady = await stt.initialize(
      onStatus: (s) {
        if ((s == 'done' || s == 'notListening') &&
            _done != null &&
            !_done!.isCompleted) {
          _done!.complete();
        }
      },
      onError: (e) {
        if (_done != null && !_done!.isCompleted) _done!.complete();
      },
    );
    return _sttReady;
  }

  // Listen once and return whatever was heard.
  Future<String> listenOnce(int seconds) async {
    var words = '';
    _done = Completer<void>();
    await stt.listen(
      localeId: 'en_IN',
      listenFor: Duration(seconds: seconds),
      pauseFor: const Duration(seconds: 2),
      onResult: (r) => words = r.recognizedWords,
    );
    await _done!.future
        .timeout(Duration(seconds: seconds + 3), onTimeout: () {});
    await stt.stop();
    return words;
  }

  // Manual: one tap, one command (no wake phrase).
  Future<void> speakOnce() async {
    if (busy || always) return;
    if (!await initStt()) return say('Speech recognition unavailable');
    setState(() => busy = true);
    final t = (await listenOnce(8)).trim();
    if (t.isNotEmpty) await handle(t);
    setState(() => busy = false);
  }

  // Always-on: everything is ignored until you say "hey Jerry". You can say the
  // command in the same breath ("hey Jerry greet") or after it.
  Future<void> toggleAlways() async {
    if (always) {
      setState(() => always = false);
      stt.cancel();
      return;
    }
    if (!await initStt()) return say('Speech recognition unavailable');
    setState(() => always = true);
    say('Waiting for "hey Jerry"...');
    while (always) {
      final heard = (await listenOnce(8)).toLowerCase();
      if (!always) break;
      final m = kWake.firstMatch(heard);
      if (m == null) {
        await Future.delayed(const Duration(milliseconds: 300));
        continue;
      }
      // Audible electronic confirmation when the wake phrase is recognised.
      SystemSound.play(SystemSoundType.alert);
      say('Wake word detected.');
      var cmd = heard.substring(m.end).trim();
      if (cmd.isEmpty) {
        say('Listening for your command...');
        cmd = (await listenOnce(8)).trim();
      }
      if (cmd.isEmpty) {
        say('Did not catch a command.');
        continue;
      }
      await handle(cmd);
      await Future.delayed(const Duration(milliseconds: 500));
    }
  }

  @override
  void dispose() {
    always = false;
    port?.close();
    tts.stop();
    super.dispose();
  }

  Widget keyField(Provider p) => Padding(
        padding: const EdgeInsets.only(bottom: 8),
        child: TextField(
          controller: p.ctl,
          obscureText: true,
          decoration: InputDecoration(labelText: '${p.name} API key'),
        ),
      );

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Jerry laser assistant')),
      body: ListView(padding: const EdgeInsets.all(12), children: [
        ExpansionTile(
          title: const Text('API keys (Groq, Mistral, Gemini)'),
          children: [for (final p in providers) keyField(p)],
        ),
        Row(children: [
          SizedBox(
            width: 90,
            child: TextField(
              controller: baudCtl,
              keyboardType: TextInputType.number,
              decoration: const InputDecoration(labelText: 'Baud'),
            ),
          ),
          const SizedBox(width: 8),
          SizedBox(
            width: 110,
            child: TextField(
              controller: gapCtl,
              keyboardType: TextInputType.number,
              decoration: const InputDecoration(labelText: 'Gap (ms)'),
            ),
          ),
          const SizedBox(width: 8),
          FilledButton(onPressed: connect, child: const Text('Connect')),
        ]),
        const SizedBox(height: 8),
        OutlinedButton.icon(
          onPressed: () => send('clear'),
          icon: const Icon(Icons.clear_all),
          label: const Text('Clear LCD'),
        ),
        const SizedBox(height: 12),
        FilledButton.icon(
          onPressed: toggleAlways,
          icon: Icon(always ? Icons.stop : Icons.hearing),
          label: Text(
              always ? 'Stop (waiting for "hey Jerry")' : 'Start: wake with "hey Jerry"'),
        ),
        const SizedBox(height: 8),
        OutlinedButton.icon(
          onPressed: (busy || always) ? null : speakOnce,
          icon: const Icon(Icons.mic),
          label: Text(busy ? 'Working...' : 'Speak once (no wake phrase)'),
        ),
        Row(children: [
          Expanded(
            child: TextField(
              controller: textCtl,
              decoration: const InputDecoration(labelText: 'Or type a command'),
            ),
          ),
          IconButton(
            icon: const Icon(Icons.send),
            onPressed: () {
              if (textCtl.text.isNotEmpty) handle(textCtl.text);
              textCtl.clear();
            },
          ),
        ]),
        const Divider(),
        for (final l in log) Text(l),
      ]),
    );
  }
}
