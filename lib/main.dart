import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';
import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/material.dart';
import 'package:flutter_pcm_sound/flutter_pcm_sound.dart';
import 'package:image_picker/image_picker.dart';
import 'package:mqtt_client/mqtt_client.dart';
import 'package:mqtt_client/mqtt_server_client.dart';
import 'package:record/record.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:typed_data/typed_buffers.dart';
import 'extras.dart';
import 'friends.dart';

const port = 45678;
const rate = 16000;
const card = Color(0xFF161D2B);

void main() => runApp(const ThemedApp(home: FriendsGate(child: Home())));

class Peer {
  String name = '';
  Uint8List? photo;
  DateTime seen = DateTime.now();
  DateTime voice = DateTime(2000);
}

class Msg {
  Msg(this.who, this.text, this.mine);
  final String who, text;
  final bool mine;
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
  final chatBox = TextEditingController();
  final id = (10000000 + Random().nextInt(89999999)).toString();
  final peers = <String, Peer>{};
  final messages = <Msg>[];
  final got = <String>{};
  final waiting = <int>[];
  Uint8List? photo;
  RawDatagramSocket? socket;
  MqttServerClient? mqtt;
  List<InternetAddress> targets = [];
  StreamSubscription<Uint8List>? micSub;
  Timer? timer;
  Timer? quiet;
  bool online = false, joined = false, busy = false;
  bool held = false, talking = false, flowing = false;
  int count = 0, ticks = 0;
  String error = '';

  String get myName => nameBox.text.trim();
  String get topic => 'walkie-salbin/${roomBox.text.trim().toLowerCase()}';

  @override
  void initState() {
    super.initState();
    load();
  }

  Future<void> load() async {
    final prefs = await SharedPreferences.getInstance();
    nameBox.text = prefs.getString('name') ?? '';
    roomBox.text = prefs.getString('room') ?? '';
    final saved = prefs.getString('photo');
    if (saved != null) photo = base64Decode(saved);
    if (mounted) setState(() {});
  }

  Future<void> save() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('name', myName);
    await prefs.setString('room', roomBox.text.trim());
    if (photo != null) await prefs.setString('photo', base64Encode(photo!));
  }

  Future<void> pickPhoto() async {
    final file = await ImagePicker().pickImage(
        source: ImageSource.gallery,
        maxWidth: 128,
        maxHeight: 128,
        imageQuality: 60);
    if (file == null) return;
    final bytes = await file.readAsBytes();
    if (bytes.length > 40000) {
      setState(() => error = 'Pick a normal photo (JPG)');
      return;
    }
    setState(() => photo = bytes);
    await save();
  }

  Future<void> join() async {
    if (myName.isEmpty || (online && roomBox.text.trim().length < 4)) {
      setState(() => error = 'Enter your name (online: room code, 4+ letters)');
      return;
    }
    setState(() {
      busy = true;
      error = '';
    });
    try {
      await save();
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
        send(0, utf8.encode(myName));
        if (ticks++ % 5 == 0 && photo != null) send(3, photo!);
        final now = DateTime.now();
        peers.removeWhere((_, p) => now.difference(p.seen).inSeconds > 6);
        if (mounted) setState(() {});
      });
      ticks = 0;
      joined = true;
    } catch (e) {
      close();
      error = 'Could not join: $e';
    }
    if (mounted) setState(() => busy = false);
  }

  // Packet: 1 byte type, 8 bytes sender id, then data.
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

  void sendChat() {
    final text = chatBox.text.trim();
    if (text.isEmpty) return;
    final data = utf8.encode('${count++}|$text');
    // Offline packets can get lost, so send three times.
    for (var i = 0; i < (online ? 1 : 3); i++) {
      send(4, data);
    }
    setState(() => messages.add(Msg(myName, text, true)));
    chatBox.clear();
  }

  void flushAudio() {
    if (waiting.isEmpty) return;
    final bytes = Uint8List.fromList(waiting);
    waiting.clear();
    FlutterPcmSound.feed(PcmArrayInt16(bytes: ByteData.sublistView(bytes)));
  }

  // Hold about 0.3 s of voice first, so small delays don't break it.
  void play(Uint8List body) {
    waiting.addAll(body);
    if (flowing || waiting.length >= 9600) {
      flowing = true;
      flushAudio();
    }
    quiet?.cancel();
    quiet = Timer(const Duration(milliseconds: 400), () {
      flushAudio();
      flowing = false;
    });
  }

  void receive(Uint8List d) {
    if (d.length < 9) return;
    final from = String.fromCharCodes(d.sublist(1, 9));
    if (from == id) return;
    final type = d[0];
    final body = d.sublist(9);
    if (type == 2) {
      peers.remove(from);
    } else {
      final p = peers.putIfAbsent(from, Peer.new);
      p.seen = DateTime.now();
      if (type == 0) {
        p.name = utf8.decode(body, allowMalformed: true);
      } else if (type == 1) {
        p.voice = DateTime.now();
        if (!talking) play(body);
        return;
      } else if (type == 3) {
        if (!listEquals(p.photo, body)) p.photo = body;
      } else if (type == 4) {
        final raw = utf8.decode(body, allowMalformed: true);
        final cut = raw.indexOf('|');
        if (cut < 0 || !got.add('$from:${raw.substring(0, cut)}')) return;
        messages.add(Msg(p.name.isEmpty ? 'Friend' : p.name,
            raw.substring(cut + 1), false));
      }
    }
    if (mounted) setState(() {});
  }

  Future<void> press() async {
    if (held) return;
    held = true;
    setState(() => talking = true);
    send(1, beep(900));
    final stream = await mic.startStream(const RecordConfig(
      encoder: AudioEncoder.pcm16bits,
      sampleRate: rate,
      numChannels: 1,
      echoCancel: true,
      noiseSuppress: true,
      autoGain: true,
    ));
    micSub = stream.listen((raw) {
      final data = voiceFx.process(raw);
      for (var i = 0; i < data.length; i += 1024) {
        send(1, data.sublist(i, min(i + 1024, data.length)));
      }
    });
    if (!held) await stop();
  }

  Future<void> release() async {
    held = false;
    if (micSub != null) {
      await stop();
      send(1, beep(500));
    }
  }

  Future<void> stop() async {
    await micSub?.cancel();
    micSub = null;
    await mic.stop();
    if (mounted) setState(() => talking = false);
  }

  void close() {
    timer?.cancel();
    quiet?.cancel();
    socket?.close();
    mqtt?.autoReconnect = false;
    mqtt?.disconnect();
    socket = null;
    mqtt = null;
    targets = [];
    waiting.clear();
    flowing = false;
    peers.clear();
    messages.clear();
    got.clear();
  }

  // Also used by the edit button: back to the profile screen.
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

  Widget avatar(String name, Uint8List? image, double radius) => CircleAvatar(
        radius: radius,
        backgroundColor: Colors.blueGrey,
        backgroundImage: image == null ? null : MemoryImage(image),
        child: image != null
            ? null
            : Text(name.isEmpty ? '?' : name.characters.first.toUpperCase()),
      );

  Widget setup() => ListView(padding: const EdgeInsets.all(24), children: [
        const Text('Walkie Talkie',
            textAlign: TextAlign.center,
            style: TextStyle(fontSize: 32, fontWeight: FontWeight.bold)),
        const SizedBox(height: 24),
        Center(
          child: GestureDetector(
              onTap: pickPhoto, child: avatar(myName, photo, 52)),
        ),
        TextButton.icon(
            onPressed: pickPhoto,
            icon: const Icon(Icons.edit),
            label: const Text('Change photo')),
        const SizedBox(height: 12),
        SegmentedButton<bool>(
          segments: const [
            ButtonSegment(value: false, label: Text('Offline')),
            ButtonSegment(value: true, label: Text('Online')),
          ],
          selected: {online},
          onSelectionChanged: (v) => setState(() => online = v.first),
        ),
        const SizedBox(height: 20),
        TextField(
            controller: nameBox,
            maxLength: 16,
            decoration: box('Your name', Icons.person)),
        if (online)
          TextField(
              controller: roomBox,
              maxLength: 20,
              decoration: box('Room code', Icons.key)),
        Text(
            online
                ? 'Public test server: do not share private things.'
                : 'Everyone joins the same hotspot.',
            textAlign: TextAlign.center),
        const SizedBox(height: 20),
        FilledButton(
          onPressed: busy ? null : join,
          style: FilledButton.styleFrom(padding: const EdgeInsets.all(18)),
          child: Text(busy ? 'Joining…' : 'Join'),
        ),
        if (error.isNotEmpty)
          Padding(
              padding: const EdgeInsets.all(12),
              child: Text(error, textAlign: TextAlign.center)),
      ]);

  Widget person(String name, Uint8List? image, bool speaking) => Card(
        color: card,
        child: ListTile(
          leading: avatar(name, image, 22),
          title: Text(name),
          trailing: speaking
              ? Icon(Icons.graphic_eq,
                  color: Theme.of(context).colorScheme.primary)
              : null,
        ),
      );

  Widget talkTab() => Column(children: [
        Expanded(
          child: ListView(padding: const EdgeInsets.all(16), children: [
            person('$myName (you)', photo, talking),
            for (final p in peers.values)
              person(p.name, p.photo,
                  DateTime.now().difference(p.voice).inSeconds < 1),
          ]),
        ),
        const FxPanel(),
        MicButton(talking: talking, onDown: press, onUp: release),
        Text(talking
            ? 'You are talking'
            : peers.values
                    .where((p) =>
                        DateTime.now().difference(p.voice).inSeconds < 1)
                    .map((p) => '${p.name} is talking')
                    .firstOrNull ??
                'Nobody is talking'),
        const SizedBox(height: 16),
      ]);

  Widget chatTab() => Column(children: [
        Expanded(
          child: ListView(
              reverse: true,
              padding: const EdgeInsets.all(12),
              children: [
                for (final m in messages.reversed)
                  Align(
                    alignment:
                        m.mine ? Alignment.centerRight : Alignment.centerLeft,
                    child: Container(
                      margin: const EdgeInsets.symmetric(vertical: 4),
                      padding: const EdgeInsets.all(12),
                      constraints: const BoxConstraints(maxWidth: 260),
                      decoration: BoxDecoration(
                          color: m.mine ? const Color(0xFF00684B) : card,
                          borderRadius: BorderRadius.circular(16)),
                      child: Text(m.mine ? m.text : '${m.who}\n${m.text}'),
                    ),
                  ),
              ]),
        ),
        Padding(
          padding: const EdgeInsets.all(8),
          child: Row(children: [
            Expanded(
              child: TextField(
                  controller: chatBox,
                  maxLength: 200,
                  onSubmitted: (_) => sendChat(),
                  decoration: box('Message', Icons.chat)
                      .copyWith(counterText: '')),
            ),
            IconButton.filled(
                onPressed: sendChat, icon: const Icon(Icons.send)),
          ]),
        ),
      ]);

  Widget room() => DefaultTabController(
        length: 2,
        child: Column(children: [
          ListTile(
            title: Text(
                online ? 'Room: ${roomBox.text.trim()}' : 'Offline room'),
            subtitle: Text('${peers.length + 1} joined'),
            trailing: Row(mainAxisSize: MainAxisSize.min, children: [
              IconButton(onPressed: leave, icon: const Icon(Icons.edit)),
              IconButton(onPressed: leave, icon: const Icon(Icons.logout)),
            ]),
          ),
          const TabBar(tabs: [Tab(text: 'Talk'), Tab(text: 'Chat')]),
          Expanded(child: TabBarView(children: [talkTab(), chatTab()])),
        ]),
      );

  @override
  Widget build(BuildContext context) =>
      Scaffold(body: SafeArea(child: joined ? room() : setup()));
}
