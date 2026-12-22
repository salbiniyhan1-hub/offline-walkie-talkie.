import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';
import 'package:flutter/material.dart';
import 'package:flutter_pcm_sound/flutter_pcm_sound.dart';
import 'package:record/record.dart';

const port = 45678;
const rate = 16000;

void main() => runApp(MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: ThemeData(brightness: Brightness.dark, colorSchemeSeed: Colors.amber),
      home: const Radio(),
    ));

class Radio extends StatefulWidget {
  const Radio({super.key});
  @override
  State<Radio> createState() => _RadioState();
}

class _RadioState extends State<Radio> {
  final mic = AudioRecorder();
  RawDatagramSocket? socket;
  StreamSubscription<Uint8List>? micSub;
  Set<String> myIps = {};
  List<InternetAddress> targets = [];
  String status = 'Starting…';
  bool talking = false;
  bool held = false;

  @override
  void initState() {
    super.initState();
    start();
  }

  Future<void> start() async {
    try {
      if (!await mic.hasPermission()) {
        setState(() => status = 'Allow the microphone, then reopen the app');
        return;
      }
      await FlutterPcmSound.setup(sampleRate: rate, channelCount: 1);
      socket = await RawDatagramSocket.bind(InternetAddress.anyIPv4, port);
      socket!.broadcastEnabled = true;
      socket!.listen(onPacket);
      await findNetwork();
      setState(() => status = 'Ready. Hold to talk');
    } catch (e) {
      setState(() => status = 'Could not start: $e');
    }
  }

  // Broadcast to each local network (assumes the usual x.y.z.255).
  Future<void> findNetwork() async {
    final nets = await NetworkInterface.list(type: InternetAddressType.IPv4);
    final ips = nets.expand((n) => n.addresses).map((a) => a.address);
    myIps = ips.toSet();
    targets = {
      '255.255.255.255',
      for (final ip in myIps) '${ip.substring(0, ip.lastIndexOf('.'))}.255',
    }.map(InternetAddress.new).toList();
  }

  void onPacket(RawSocketEvent event) {
    if (event != RawSocketEvent.read) return;
    final packet = socket?.receive();
    if (packet == null || talking || myIps.contains(packet.address.address)) return;
    final bytes = Uint8List.fromList(packet.data);
    FlutterPcmSound.feed(PcmArrayInt16(bytes: ByteData.sublistView(bytes)));
  }

  void send(Uint8List data) {
    // Small pieces so each fits in one network packet.
    for (var i = 0; i < data.length; i += 1024) {
      final part = data.sublist(i, min(i + 1024, data.length));
      for (final t in targets) {
        try {
          socket?.send(part, t, port);
        } catch (_) {
          // Some networks reject one of the addresses.
        }
      }
    }
  }

  Future<void> press() async {
    if (socket == null || held) return;
    held = true;
    setState(() => talking = true);
    await findNetwork();
    final stream = await mic.startStream(const RecordConfig(
      encoder: AudioEncoder.pcm16bits,
      sampleRate: rate,
      numChannels: 1,
      echoCancel: true,
      noiseSuppress: true,
    ));
    micSub = stream.listen(send);
    if (!held) await stop(); // released while the mic was starting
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

  @override
  void dispose() {
    micSub?.cancel();
    mic.dispose();
    socket?.close();
    FlutterPcmSound.release();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Offline walkie-talkie')),
      body: Center(
        child: Column(mainAxisAlignment: MainAxisAlignment.center, children: [
          Listener(
            onPointerDown: (_) => press(),
            onPointerUp: (_) => release(),
            onPointerCancel: (_) => release(),
            child: CircleAvatar(
              radius: 120,
              backgroundColor: talking ? Colors.redAccent : Colors.amber,
              child: Icon(talking ? Icons.graphic_eq : Icons.mic,
                  size: 96, color: Colors.black),
            ),
          ),
          const SizedBox(height: 32),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 24),
            child: Text(talking ? 'Talking…' : status, textAlign: TextAlign.center),
          ),
        ]),
      ),
    );
  }
}
