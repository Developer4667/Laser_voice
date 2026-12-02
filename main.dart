import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_tts/flutter_tts.dart';
import 'package:http/http.dart' as http;
import 'package:skio_usb_serial/skio_usb_serial.dart';
import 'package:speech_to_text/speech_to_text.dart';

// ---- Settings -------------------------------------------------------------
const int kBaud = 50; // default; you can change it in the app
const String kModel = 'gemini-3.8-flash'; // check Google AI Studio for current name
const String kLineEnd = '\n'; // what your receiver expects after the text

List<int> ascii(String s, int max) =>
    s.codeUnits.where((c) => c >= 32 && c < 127).take(max).toList();

// Returns (spoken reply, short LCD text)
Future<(String, String)> askAi(String key, String text) async {
  final prompt =
      'You are a friendly voice assistant. Answer in at most 2 short '
      'sentences. Then write || and, after it, a summary of your answer in at '
      'most 16 plain ASCII capital letters, digits and spaces for a small LCD '
      '(no emojis).\nUser: $text';
  final res = await http
      .post(
        Uri.parse('https://generativelanguage.googleapis.com/v1beta/models/'
            '$kModel:generateContent'),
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
      .timeout(const Duration(seconds: 20));
  if (res.statusCode != 200) {
    throw 'HTTP ${res.statusCode}: ${res.body.substring(0, res.body.length.clamp(0, 120))}';
  }
  final out = jsonDecode(res.body)['candidates'][0]['content']['parts'][0]
      ['text'] as String;
  final parts = out.split('||');
  final reply = parts[0].trim();
  final lcd = String.fromCharCodes(
      ascii((parts.length > 1 ? parts[1] : reply).trim().toUpperCase(), 32));
  return (reply, lcd);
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
  final keyCtl = TextEditingController();
  final textCtl = TextEditingController();
  bool listening = false;

  void say(String s) => setState(() => log.insert(0, s));

  @override
  void initState() {
    super.initState();
    tts.setLanguage('en-IN');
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

  Future<void> send(String text) async {
    if (port == null) return say('Not connected: tap Connect first');
    try {
      await port.write(Uint8List.fromList(utf8.encode(text + kLineEnd)));
      say('Sent to laser: $text');
    } catch (e) {
      say('Send failed: $e');
    }
  }

  Future<void> handle(String heard) async {
    say('You: $heard');
    var reply = 'You said: $heard';
    var lcd = String.fromCharCodes(ascii(heard.toUpperCase(), 32));
    final key = keyCtl.text.trim();
    if (key.isEmpty) {
      say('No API key set, so I will just echo your words.');
    } else {
      try {
        (reply, lcd) = await askAi(key, heard);
      } catch (e) {
        say('AI failed: $e');
      }
    }
    say('AI: $reply');
    tts.speak(reply); // phone speaker
    await send(lcd); // USB TTL -> laser
  }

  Future<void> listen() async {
    if (!await stt.initialize()) return say('Speech recognition unavailable');
    setState(() => listening = true);
    await stt.listen(
      localeId: 'en_IN',
      listenFor: const Duration(seconds: 10),
      pauseFor: const Duration(seconds: 2),
      onResult: (r) {
        if (r.finalResult) {
          setState(() => listening = false);
          handle(r.recognizedWords);
        }
      },
    );
  }

  @override
  void dispose() {
    port?.close();
    tts.stop();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Laser voice assistant')),
      body: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(children: [
          TextField(
            controller: keyCtl,
            obscureText: true,
            decoration: const InputDecoration(labelText: 'Gemini API key'),
          ),
          Row(children: [
            SizedBox(
              width: 100,
              child: TextField(
                controller: baudCtl,
                keyboardType: TextInputType.number,
                decoration: const InputDecoration(labelText: 'Baud'),
              ),
            ),
            const SizedBox(width: 12),
            FilledButton(onPressed: connect, child: const Text('Connect')),
          ]),
          const SizedBox(height: 12),
          FilledButton.icon(
            onPressed: listening ? null : listen,
            icon: const Icon(Icons.mic),
            label: Text(listening ? 'Listening...' : 'Speak'),
          ),
          Row(children: [
            Expanded(
              child: TextField(
                controller: textCtl,
                decoration: const InputDecoration(labelText: 'Or type'),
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
          Expanded(
            child: ListView(children: [for (final l in log) Text(l)]),
          ),
        ]),
      ),
    );
  }
}
