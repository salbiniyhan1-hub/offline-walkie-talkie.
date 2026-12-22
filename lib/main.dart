import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';
import 'package:flutter/material.dart';
import 'package:flutter_pcm_sound/flutter_pcm_sound.dart';
import 'package:mqtt_client/mqtt_client.dart';
import 'package:mqtt_client/mqtt_server_client.dart';
import 'package:record/record.dart';
import 'package:typed_data/typed_buffers.dart';

const port = 45678;
const rate = 16000;
const accent = Color(0xFF00E5A8);
const card = Color(0xFF161D2B);

void main() => runApp(MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        brightness: Brightness.dark,
        colorSchemeSeed: accent,
        scaffoldBackgroundColor: const Color(0xFF0B0F19),
      ),
      home: const Home(),
    ));

class Peer {
  Peer(this.name);
  String name;
  DateTime seen = DateTime.now();
  DateTime voice = DateTime(2000);
}

class Home extends StatefulWidget {
  const Home({super.key});
  @override
  State<Home> createState() => _HomeState();
}

class _HomeState extends State<Home> {
  final mic = AudioRecorder();
  final nameBox = TextEditingController();
  final roomBox = TextEditingController();
  final id = (10000000 + Random().nextInt(89999999)).toString();
  final peers = <String, Peer>{};
  RawDatagramSocket? socket;
  MqttServerClient? mqtt;
  List<InternetAddress> targets = [];
  StreamSubscription<Uint8List>? micSub;
  Timer? timer;
  bool online = false, joined = false, busy = false;
  bool held = false, talking = false;
  String error = '';

  String get topic => 'walkie-salbin/${roomBox.text.trim().toLowerCase()}';

  Future<void> join() async {
    if (nameBox.text.trim().isEmpty ||
        (online && roomBox.text.trim().length < 4)) {
      setState(() => error = 'Enter your name (online: room code, 4+ letters)');
      return;
    }
    setState(() {
      busy = true;
      error = '';
    });
    try {
      if (!await mic.hasPermission()) throw 'Allow the microphone';
      await FlutterPcmSound.setup(sampleRate: rate, channelCount: 1);
      if (online) {
        final c = MqttServerClient.withPort('broker.hivemq.com', 'wt$id', 8883);
        c.secure = true;
        c.autoReconnect = true;
        c.keepAlivePeriod = 20;
        c.logging(on: false);
        await c.connect();
        c.subscribe(topic, MqttQos.atMostOnce);
        c.updates!.listen((list) {
          for (final m in list) {
            final p = m.payload as MqttPublishMessage;
            receive(Uint8List.fromList(p.payload.message.toList()));
          }
        });
        mqtt = c;
      } else {
        final s = await RawDatagramSocket.bind(InternetAddress.anyIPv4, port);
        s.broadcastEnabled = true;
        s.listen((e) {
          if (e != RawSocketEvent.read) return;
          final d = s.receive();
          if (d != null) receive(d.data);
        });
        socket = s;
        final nets =
            await NetworkInterface.list(type: InternetAddressType.IPv4);
        targets = {
          for (final n in nets)
            for (final a in n.addresses)
              '${a.address.substring(0, a.address.lastIndexOf('.'))}.255'
        }.map(InternetAddress.new).toList();
      }
      timer = Timer.periodic(const Duration(seconds: 1), (_) {
        send(0, utf8.encode(nameBox.text.trim()));
        final now = DateTime.now();
        peers.removeWhere((_, p) => now.difference(p.seen).inSeconds > 6);
        if (mounted) setState(() {});
      });
      joined = true;
    } catch (e) {
      close();
      error = 'Could not join: $e';
    }
    if (mounted) setState(() => busy = false);
  }

  // Packet: 1 byte type, 8 bytes sender id, then name or voice.
  void send(int type, List<int> data) {
    final packet = Uint8List.fromList([type, ...ascii.encode(id), ...data]);
    try {
      if (mqtt?.connectionStatus?.state == MqttConnectionState.connected) {
        final buffer = Uint8Buffer()..addAll(packet);
        mqtt!.publishMessage(topic, MqttQos.atMostOnce, buffer);
      }
      for (final t in targets) {
        socket?.send(packet, t, port);
      }
    } catch (_) {}
  }

  void receive(Uint8List d) {
    if (d.length < 9) return;
    final from = String.fromCharCodes(d.sublist(1, 9));
    if (from == id) return;
    final body = d.sublist(9);
    if (d[0] == 0) {
      final name = utf8.decode(body, allowMalformed: true);
      final p = peers.putIfAbsent(from, () => Peer(name));
      p.name = name;
      p.seen = DateTime.now();
    } else if (d[0] == 1) {
      peers[from]?.voice = DateTime.now();
      if (!talking) {
        FlutterPcmSound.feed(
            PcmArrayInt16(bytes: ByteData.sublistView(body)));
      }
    } else {
      peers.remove(from);
    }
    if (d[0] != 1 && mounted) setState(() {});
  }

  Future<void> press() async {
    if (held) return;
    held = true;
    setState(() => talking = true);
    final stream = await mic.startStream(const RecordConfig(
      encoder: AudioEncoder.pcm16bits,
      sampleRate: rate,
      numChannels: 1,
      echoCancel: true,
      noiseSuppress: true,
      autoGain: true,
    ));
    micSub = stream.listen((data) {
      for (var i = 0; i < data.length; i += 1024) {
        send(1, data.sublist(i, min(i + 1024, data.length)));
      }
    });
    if (!held) await stop();
  }

  Future<void> release() async {
    held = false;
    if (micSub != null) await stop();
  }

  Future<void> stop() async {
    await micSub?.cancel();
    micSub = null;
    await mic.stop();
    if (mounted) setState(() => talking = false);
  }

  void close() {
    timer?.cancel();
    socket?.close();
    mqtt?.autoReconnect = false;
    mqtt?.disconnect();
    socket = null;
    mqtt = null;
    targets = [];
    peers.clear();
  }

  Future<void> leave() async {
    await release();
    send(2, []);
    close();
    setState(() => joined = false);
  }

  @override
  void dispose() {
    close();
    mic.dispose();
    super.dispose();
  }

  InputDecoration box(String label, IconData icon) => InputDecoration(
        labelText: label,
        prefixIcon: Icon(icon),
        filled: true,
        fillColor: card,
        border: OutlineInputBorder(borderRadius: BorderRadius.circular(16)),
      );

  Widget setup() => ListView(padding: const EdgeInsets.all(24), children: [
        const SizedBox(height: 40),
        const Icon(Icons.settings_voice, size: 80, color: accent),
        const SizedBox(height: 12),
        const Text('Walkie Talkie',
            textAlign: TextAlign.center,
            style: TextStyle(fontSize: 32, fontWeight: FontWeight.bold)),
        const SizedBox(height: 32),
        SegmentedButton<bool>(
          segments: const [
            ButtonSegment(value: false, label: Text('Offline'), icon: Icon(Icons.wifi_tethering)),
            ButtonSegment(value: true, label: Text('Online'), icon: Icon(Icons.public)),
          ],
          selected: {online},
          onSelectionChanged: (v) => setState(() => online = v.first),
        ),
        const SizedBox(height: 20),
        TextField(controller: nameBox, maxLength: 16, decoration: box('Your name', Icons.person)),
        if (online)
          TextField(controller: roomBox, maxLength: 20, decoration: box('Room code', Icons.key)),
        Text(
            online
                ? 'Friends type the same room code. Public test server: do not share private things.'
                : 'Everyone joins the same hotspot.',
            textAlign: TextAlign.center),
        const SizedBox(height: 20),
        FilledButton(
          onPressed: busy ? null : join,
          style: FilledButton.styleFrom(padding: const EdgeInsets.all(18)),
          child: Text(busy ? 'Joining…' : 'Join'),
        ),
        if (error.isNotEmpty)
          Padding(padding: const EdgeInsets.all(12), child: Text(error, textAlign: TextAlign.center)),
      ]);

  Widget person(String name, bool speaking) => Card(
        color: card,
        child: ListTile(
          leading: CircleAvatar(
              backgroundColor: speaking ? accent : Colors.blueGrey,
              child: Text(name.isEmpty ? '?' : name.characters.first.toUpperCase())),
          title: Text(name),
          trailing: speaking ? const Icon(Icons.graphic_eq, color: accent) : null,
        ),
      );

  Widget room() => Column(children: [
        ListTile(
          title: Text(online ? 'Room: ${roomBox.text.trim()}' : 'Offline room'),
          subtitle: Text('${peers.length + 1} joined'),
          trailing: IconButton(onPressed: leave, icon: const Icon(Icons.logout)),
        ),
        Expanded(
          child: ListView(padding: const EdgeInsets.symmetric(horizontal: 16), children: [
            person('${nameBox.text.trim()} (you)', talking),
            for (final p in peers.values)
              person(p.name, DateTime.now().difference(p.voice).inSeconds < 1),
          ]),
        ),
        Listener(
          onPointerDown: (_) => press(),
          onPointerUp: (_) => release(),
          onPointerCancel: (_) => release(),
          child: Container(
            width: 180,
            height: 180,
            margin: const EdgeInsets.all(24),
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              color: talking ? Colors.redAccent : accent,
              boxShadow: [
                BoxShadow(color: talking ? Colors.redAccent : accent, blurRadius: 40)
              ],
            ),
            child: Icon(talking ? Icons.graphic_eq : Icons.mic, size: 80, color: Colors.black),
          ),
        ),
        Text(talking ? 'Talking…' : 'Hold to talk'),
        const SizedBox(height: 16),
      ]);

  @override
  Widget build(BuildContext context) =>
      Scaffold(body: SafeArea(child: joined ? room() : setup()));
}
