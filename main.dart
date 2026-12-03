import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:file_picker/file_picker.dart';
import 'package:path_provider/path_provider.dart';
import 'package:flutter_tts/flutter_tts.dart';
import 'package:just_audio/just_audio.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:skio_usb_serial/skio_usb_serial.dart';
import 'package:speech_to_text/speech_to_text.dart';
import 'package:wake_word_flutter/wake_word_flutter.dart';

// ---- Settings -------------------------------------------------------------
const int kBaud = 75; // default; editable in the app
const int kExtraGapMs = 150; // pause after each character; raise if letters drop
const String kLineEnd = '\n'; // what your receiver expects after the text

// Model names change over time. If one provider keeps failing with 404/422,
// check that provider's docs for the current name.
const String kGroqModel = 'openai/gpt-oss-20b';
const String kMistralModel = 'mistral-small-latest';
const String kGeminiModel = 'gemini-3.8-flash';

// Wake phrase: "hey jarvis" (and common speech-recognition variants)
final RegExp kWake =
    RegExp(r'\b(hey|hay)\s+(jarvis|jarvus|jarviss)\b');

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

class LyricCue {
  LyricCue(this.time, this.text);
  final Duration time;
  final String text;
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
  final AudioPlayer musicPlayer = AudioPlayer();
  final TextEditingController lyricsCtl = TextEditingController();
  StreamSubscription<Duration>? _musicPositionSub;
  String? _songPath;
  String? _songName;
  List<LyricCue> _lyricCues = [];
  int _nextLyricCue = 0;
  Future<void> _lyricsSendChain = Future<void>.value();
  bool _songBusy = false;
  dynamic port; // open serial connection from UsbSerialPort.open
  final log = <String>[];
  final baudCtl = TextEditingController(text: '$kBaud');
  final gapCtl = TextEditingController(text: '$kExtraGapMs');
  final textCtl = TextEditingController();
  bool always = false;
  bool busy = false;
  bool _sttReady = false;
  Completer<void>? _done;
  WakeWordDetector? _wakeDetector;
  StreamSubscription? _wakeSubscription;
  StreamSubscription<double>? _wakeScoreSubscription;
  StreamSubscription<double>? _wakeLevelSubscription;
  double _wakeScore = 0.0;
  double _wakeMicLevel = 0.0;
  double _wakeThreshold = 0.55;
  double _wakeGain = 1.0;
  String? _wakeModelPath;
  bool _wakeHandling = false;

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
    _wakeModelPath = sp.getString('wake_model_path');
    final savedBaud = sp.getString('baud');
    // Use 75 baud by default and migrate previous default rates to 75.
    baudCtl.text = (savedBaud == null || savedBaud == '50' || savedBaud == '100' || savedBaud == '150') ? '75' : savedBaud;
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

  // Parse standard .LRC timestamps, e.g. [00:12.50] lyric text.
  List<LyricCue> _parseLrc(String source) {
    final cues = <LyricCue>[];
    final stamp = RegExp(r'\\[(\\d{1,2}):(\\d{2})(?:\\.(\\d{1,3}))?\\]');
    for (final rawLine in source.split(RegExp(r'\\r?\\n'))) {
      final matches = stamp.allMatches(rawLine).toList();
      if (matches.isEmpty) continue;
      final lyric = rawLine.replaceAll(stamp, '').trim();
      if (lyric.isEmpty) continue;
      for (final m in matches) {
        final minutes = int.parse(m.group(1)!);
        final seconds = int.parse(m.group(2)!);
        final fraction = (m.group(3) ?? '0').padRight(3, '0').substring(0, 3);
        final millis = int.parse(fraction);
        cues.add(LyricCue(
          Duration(minutes: minutes, seconds: seconds, milliseconds: millis),
          lyric,
        ));
      }
    }
    cues.sort((a, b) => a.time.compareTo(b.time));
    return cues;
  }

  Future<void> chooseSong() async {
    final result = await FilePicker.pickFiles(
      type: FileType.audio,
      allowMultiple: false,
    );
    if (result == null || result.files.isEmpty || result.files.single.path == null) return;
    try {
      final path = result.files.single.path!;
      await musicPlayer.setFilePath(path);
      if (!mounted) return;
      setState(() {
        _songPath = path;
        _songName = result.files.single.name;
      });
      say('Song loaded: $_songName');
    } catch (e) {
      say('Could not load song: $e');
    }
  }

  Future<void> startSongWithLyrics() async {
    if (_songPath == null) return say('Choose a song first.');
    if (port == null) return say('Connect the CH340 before starting lyrics.');
    final cues = _parseLrc(lyricsCtl.text);
    if (cues.isEmpty) {
      return say('Paste timed LRC lyrics first (example: [00:12.50]Hello).');
    }
    try {
      await musicPlayer.stop();
      await _musicPositionSub?.cancel();
      _lyricCues = cues;
      _nextLyricCue = 0;
      _lyricsSendChain = Future<void>.value();
      await send('clear');
      await musicPlayer.seek(Duration.zero);
      _musicPositionSub = musicPlayer.positionStream.listen((position) {
        while (_nextLyricCue < _lyricCues.length &&
            position >= _lyricCues[_nextLyricCue].time) {
          final lyric = _lyricCues[_nextLyricCue++].text;
          // Keep serial writes ordered if two lyric cues are close together.
          _lyricsSendChain = _lyricsSendChain.then((_) => send(lyric));
        }
      });
      if (mounted) setState(() => _songBusy = true);
      await musicPlayer.play();
      say('Playing song with synchronized laser lyrics.');
    } catch (e) {
      say('Song playback error: $e');
    } finally {
      if (mounted) setState(() => _songBusy = false);
    }
  }

  Future<void> stopSongWithLyrics() async {
    await musicPlayer.stop();
    await _musicPositionSub?.cancel();
    _musicPositionSub = null;
    if (mounted) setState(() => _songBusy = false);
    say('Song and lyric transmission stopped.');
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
      // End command capture quickly after the speaker stops, instead of
      // waiting five seconds of silence before sending it to Jerry.
      pauseFor: const Duration(milliseconds: 1000),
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

  // Select a custom openWakeWord classifier trained specifically for "Hey Jerry".
  // The detector then owns one continuous microphone stream while waiting.
  Future<void> chooseWakeModel() async {
    final files = await FilePicker.pickFiles(
      type: FileType.custom,
      allowedExtensions: ['tflite'],
    );
    if (files == null || files.isEmpty || files.single.path == null) return;
    final selectedPath = files.single.path!;
    final appDir = await getApplicationDocumentsDirectory();
    final modelFile = await File(selectedPath).copy('${appDir.path}/hey_jarvis.tflite');
    final path = modelFile.path;
    final sp = await SharedPreferences.getInstance();
    await sp.setString('wake_model_path', path);
    if (!mounted) return;
    setState(() => _wakeModelPath = path);
    say('Wake model selected: ${files.single.name}');
  }

  Future<void> _stopWakeDetector() async {
    await _wakeSubscription?.cancel();
    await _wakeScoreSubscription?.cancel();
    await _wakeLevelSubscription?.cancel();
    _wakeSubscription = null;
    _wakeScoreSubscription = null;
    _wakeLevelSubscription = null;
    final detector = _wakeDetector;
    _wakeDetector = null;
    if (detector != null) {
      await detector.stop();
      await detector.dispose();
    }
  }

  Future<void> toggleAlways() async {
    if (always) {
      setState(() => always = false);
      await _stopWakeDetector();
      say('Wake listening stopped.');
      return;
    }
    final path = _wakeModelPath;
    if (path == null || !File(path).existsSync()) {
      say('Choose the Hey Jarvis .tflite wake model first.');
      return;
    }
    try {
      final detector = await WakeWordDetector.loadFromFile(
        File(path),
        threshold: _wakeThreshold,
      );
      _wakeDetector = detector;
      detector.gain = _wakeGain;
      _wakeScore = 0.0;
      _wakeMicLevel = 0.0;
      _wakeScoreSubscription = detector.rawScores.listen((score) {
        if (mounted) setState(() => _wakeScore = score);
      });
      _wakeLevelSubscription = detector.audioLevel.listen((level) {
        if (mounted) setState(() => _wakeMicLevel = level);
      });
      setState(() => always = true);
      _wakeSubscription = detector.detections.listen((d) {
        if (always && !_wakeHandling) {
          _handleWakeDetection();
        }
      });
      final started = await detector.start();
      if (!started) {
        await _stopWakeDetector();
        return say('Microphone permission denied for wake listening.');
      }
      if (!mounted) {
        await _stopWakeDetector();
        return;
      }
      say('Listening continuously for "Hey Jarvis" on this device.');
    } catch (e) {
      await _stopWakeDetector();
      say('Wake detector error: $e');
    }
  }

  Future<void> _handleWakeDetection() async {
    if (_wakeHandling || !always) return;
    _wakeHandling = true;
    try {
      say('Hey Jarvis detected.');
      // Release the wake detector mic before Android speech recognition takes over.
      await _wakeDetector?.stop();
      await tts.speak('Yes?');
      if (!await initStt()) {
        say('Speech recognition unavailable');
        return;
      }
      say('Listening for your command...');
      final command = (await listenOnce(15)).trim();
      if (command.isEmpty) {
        say('Did not catch a command.');
      } else if (always) {
        await handle(command);
      }
    } catch (e) {
      say('Wake command error: $e');
    } finally {
      _wakeHandling = false;
      if (always && _wakeDetector != null) {
        try {
          _wakeDetector!.reset();
          await _wakeDetector!.start();
        } catch (e) {
          say('Could not resume wake listening: $e');
          if (mounted) setState(() => always = false);
          await _stopWakeDetector();
        }
      }
    }
  }

  @override
  void dispose() {
    always = false;
    _wakeSubscription?.cancel();
    _wakeDetector?.stop();
    _wakeDetector?.dispose();
    port?.close();
    _musicPositionSub?.cancel();
    musicPlayer.dispose();
    lyricsCtl.dispose();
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
        const Divider(),
        const Text('Song player + synchronized laser lyrics',
            style: TextStyle(fontWeight: FontWeight.bold)),
        OutlinedButton.icon(
          onPressed: chooseSong,
          icon: const Icon(Icons.music_note),
          label: Text(_songName == null ? 'Choose song from phone' : 'Song: $_songName'),
        ),
        TextField(
          controller: lyricsCtl,
          minLines: 3,
          maxLines: 7,
          decoration: const InputDecoration(
            labelText: 'Timed lyrics (LRC format)',
            hintText: '[00:05.00]First lyric line\\n[00:09.50]Next lyric line',
            border: OutlineInputBorder(),
          ),
        ),
        const SizedBox(height: 8),
        Row(children: [
          Expanded(
            child: FilledButton.icon(
              onPressed: _songBusy ? null : startSongWithLyrics,
              icon: const Icon(Icons.play_arrow),
              label: const Text('Play + send lyrics'),
            ),
          ),
          const SizedBox(width: 8),
          OutlinedButton.icon(
            onPressed: stopSongWithLyrics,
            icon: const Icon(Icons.stop),
            label: const Text('Stop'),
          ),
        ]),
        const Divider(),
        OutlinedButton.icon(
          onPressed: () => send('clear'),
          icon: const Icon(Icons.clear_all),
          label: const Text('Clear LCD'),
        ),
        const SizedBox(height: 12),
        if (_wakeModelPath != null)
          Card(
            child: Padding(
              padding: const EdgeInsets.all(12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text('Wake detector diagnostics'),
                  Text('Mic level: ${_wakeMicLevel.toStringAsFixed(3)}'),
                  LinearProgressIndicator(
                      value: _wakeMicLevel.clamp(0.0, 1.0)),
                  const SizedBox(height: 8),
                  Text('Hey Jarvis score: ${_wakeScore.toStringAsFixed(3)}'),
                  LinearProgressIndicator(
                      value: _wakeScore.clamp(0.0, 1.0)),
                  Text('Trigger threshold: ${_wakeThreshold.toStringAsFixed(2)}'),
                  Slider(
                    min: 0.10,
                    max: 0.90,
                    divisions: 16,
                    value: _wakeThreshold,
                    onChanged: (value) {
                      setState(() => _wakeThreshold = value);
                      if (_wakeDetector != null) {
                        _wakeDetector!.threshold = value;
                      }
                    },
                  ),
                  const SizedBox(height: 8),
                  Text('Microphone gain: ${_wakeGain.toStringAsFixed(1)}×'),
                  Slider(
                    min: 1.0,
                    max: 4.0,
                    divisions: 30,
                    value: _wakeGain,
                    onChanged: (value) {
                      setState(() => _wakeGain = value);
                      if (_wakeDetector != null) {
                        _wakeDetector!.gain = value;
                      }
                    },
                  ),
                  const Text('Increase gain if your mic level is low. If the sound becomes distorted or the score gets worse, reduce it.'),
                ],
              ),
            ),
          ),
        OutlinedButton.icon(
          onPressed: always ? null : chooseWakeModel,
          icon: const Icon(Icons.model_training),
          label: Text(_wakeModelPath == null
              ? 'Choose Hey Jarvis wake model (.tflite)'
              : 'Change wake model (${_wakeModelPath!.split(Platform.pathSeparator).last})'),
        ),
        FilledButton.icon(
          onPressed: toggleAlways,
          icon: Icon(always ? Icons.stop : Icons.hearing),
          label: Text(
              always ? 'Stop (waiting for "hey Jarvis")' : 'Start: wake with "hey Jarvis"'),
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
