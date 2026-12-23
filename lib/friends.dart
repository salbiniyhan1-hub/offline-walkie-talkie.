import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';
import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_pcm_sound/flutter_pcm_sound.dart';
import 'package:record/record.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'call.dart';

FirebaseFirestore get db => FirebaseFirestore.instance;
String get uid => FirebaseAuth.instance.currentUser!.uid;
CollectionReference<Map<String, dynamic>> friendsOf(String id) =>
    db.collection('users').doc(id).collection('friends');

class FriendsGate extends StatelessWidget {
  const FriendsGate({super.key, required this.child});
  final Widget child;
  @override
  Widget build(BuildContext context) => Scaffold(
        body: child,
        bottomNavigationBar: SafeArea(
          child: TextButton.icon(
            icon: const Icon(Icons.people),
            label: const Text('Friends'),
            onPressed: () => Navigator.push(context,
                MaterialPageRoute(builder: (_) => const FriendsPage())),
          ),
        ),
      );
}

class FriendsPage extends StatefulWidget {
  const FriendsPage({super.key});
  @override
  State<FriendsPage> createState() => _FriendsState();
}

class _FriendsState extends State<FriendsPage> {
  final box = TextEditingController();
  String code = '', name = '', note = 'Connecting…';
  Stream<QuerySnapshot<Map<String, dynamic>>>? list;

  @override
  void initState() {
    super.initState();
    start();
  }

  void say(String text) {
    if (mounted) setState(() => note = text);
  }

  Future<void> start() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      name = prefs.getString('name') ?? '';
      if (name.isEmpty) return say('First enter your name and tap Join once.');
      await Firebase.initializeApp();
      if (FirebaseAuth.instance.currentUser == null) {
        await FirebaseAuth.instance.signInAnonymously();
      }
      final me = db.collection('users').doc(uid);
      final doc = await me.get();
      if (doc.exists) {
        code = doc['code'];
        await me.update({'name': name});
      } else {
        const chars = 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789';
        final r = Random.secure();
        code = List.generate(6, (_) => chars[r.nextInt(chars.length)]).join();
        final batch = db.batch();
        batch.set(db.collection('codes').doc(code), {'uid': uid});
        batch.set(me, {'name': name, 'code': code});
        await batch.commit();
      }
      list = friendsOf(uid).snapshots();
      say('');
    } catch (e) {
      say('Error: $e');
    }
  }

  Future<void> add() async {
    final other = box.text.trim().toUpperCase();
    if (other.isEmpty || other == code) return;
    try {
      final found = await db.collection('codes').doc(other).get();
      if (!found.exists) return say('No user with that code');
      final id = found['uid'] as String;
      if ((await friendsOf(uid).doc(id).get()).exists) {
        return say('Already in your list');
      }
      final batch = db.batch();
      batch.set(friendsOf(uid).doc(id), {'name': other, 'status': 'out'});
      batch.set(friendsOf(id).doc(uid), {'name': name, 'status': 'in'});
      await batch.commit();
      box.clear();
      say('Request sent');
    } catch (e) {
      say('Error: $e');
    }
  }

  Future<void> accept(String id) async {
    try {
      final batch = db.batch();
      batch.update(friendsOf(uid).doc(id), {'status': 'ok'});
      batch.update(friendsOf(id).doc(uid), {'name': name, 'status': 'ok'});
      await batch.commit();
    } catch (e) {
      say('Error: $e');
    }
  }

  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: AppBar(title: const Text('Friends')),
        body: Column(children: [
          SelectableText('Your code: $code',
              style: const TextStyle(fontSize: 24)),
          Padding(
            padding: const EdgeInsets.all(12),
            child: TextField(
              controller: box,
              decoration: InputDecoration(
                labelText: "Friend's code",
                suffixIcon: IconButton(
                    onPressed: list == null ? null : add,
                    icon: const Icon(Icons.person_add)),
              ),
            ),
          ),
          Text(note),
          Expanded(
            child: StreamBuilder(
              stream: list,
              builder: (_, snap) => ListView(children: [
                for (final f in snap.data?.docs ?? [])
                  ListTile(
                    leading: const Icon(Icons.person),
                    title: Text(f['name']),
                    subtitle: Text(switch (f['status']) {
                      'ok' => 'Tap to chat',
                      'in' => 'Wants to be your friend',
                      _ => 'Waiting for them',
                    }),
                    trailing: f['status'] == 'in'
                        ? FilledButton(
                            onPressed: () => accept(f.id),
                            child: const Text('Accept'))
                        : null,
                    onTap: f['status'] != 'ok'
                        ? null
                        : () => Navigator.push(
                            context,
                            MaterialPageRoute(
                                builder: (_) => ChatPage(f.id, f['name']))),
                  ),
              ]),
            ),
          ),
        ]),
      );
}

class ChatPage extends StatefulWidget {
  const ChatPage(this.id, this.name, {super.key});
  final String id, name;
  @override
  State<ChatPage> createState() => _ChatState();
}

class _ChatState extends State<ChatPage> {
  final box = TextEditingController();
  final mic = AudioRecorder();
  final voice = BytesBuilder();
  bool recording = false;
  late final messages = db
      .collection('chats')
      .doc(([uid, widget.id]..sort()).join('_'))
      .collection('messages');
  late final stream =
      messages.orderBy('at', descending: true).limit(30).snapshots();

  Future<void> post(String text, [Map<String, dynamic> extra = const {}]) =>
      messages.add({
        'from': uid,
        'text': text,
        'at': FieldValue.serverTimestamp(),
        ...extra,
      });

  void send() {
    final text = box.text.trim();
    if (text.isEmpty) return;
    post(text);
    box.clear();
  }

  void tell(String text) {
    if (mounted) {
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(text)));
    }
  }

  Future<void> invite() async {
    final prefs = await SharedPreferences.getInstance();
    final room = prefs.getString('room') ?? '';
    if (room.length < 4) return tell('First join an Online room once.');
    await post('Join my room: $room', {'room': room});
  }

  void call() {
    if (recording) return tell('Send your voice message first.');
    post('📹 Video call: tap the camera button');
    Navigator.push(
        context, MaterialPageRoute(builder: (_) => CallPage(widget.id)));
  }

  // Tap once to record, tap again to send (15 seconds max).
  Future<void> record() async {
    if (recording) return finish();
    if (!await mic.hasPermission()) return tell('Allow the microphone');
    voice.clear();
    final input = await mic.startStream(const RecordConfig(
        encoder: AudioEncoder.pcm16bits, sampleRate: 16000, numChannels: 1));
    setState(() => recording = true);
    input.listen((data) {
      voice.add(data);
      if (voice.length >= 480000) finish();
    });
  }

  Future<void> finish() async {
    if (!recording) return;
    recording = false;
    await mic.stop();
    final bytes = voice.takeBytes();
    if (mounted) setState(() {});
    if (bytes.length > 8000) {
      await post('Voice message', {'audio': base64Encode(bytes)});
    }
  }

  Future<void> play(String audio) async {
    await FlutterPcmSound.setup(sampleRate: 16000, channelCount: 1);
    await FlutterPcmSound.feed(PcmArrayInt16(
        bytes: ByteData.sublistView(base64Decode(audio))));
  }

  @override
  void dispose() {
    mic.dispose();
    super.dispose();
  }

  Widget bubble(Map<String, dynamic> m) => Align(
        alignment:
            m['from'] == uid ? Alignment.centerRight : Alignment.centerLeft,
        child: Card(
          child: Padding(
            padding: const EdgeInsets.all(12),
            child: m['audio'] != null
                ? TextButton.icon(
                    onPressed: () => play(m['audio']),
                    icon: const Icon(Icons.play_arrow),
                    label: const Text('Voice message'))
                : Row(mainAxisSize: MainAxisSize.min, children: [
                    Flexible(child: Text(m['text'])),
                    if (m['room'] != null)
                      IconButton(
                          icon: const Icon(Icons.copy),
                          onPressed: () {
                            Clipboard.setData(ClipboardData(text: m['room']));
                            tell('Room code copied. Join it in Online mode.');
                          }),
                  ]),
          ),
        ),
      );

  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: AppBar(title: Text(widget.name), actions: [
          IconButton(icon: const Icon(Icons.videocam), onPressed: call),
          IconButton(icon: const Icon(Icons.group_add), onPressed: invite),
        ]),
        body: SafeArea(
          child: Column(children: [
            Expanded(
              child: StreamBuilder(
                stream: stream,
                builder: (_, snap) => ListView(reverse: true, children: [
                  for (final m in snap.data?.docs ?? []) bubble(m.data()),
                ]),
              ),
            ),
            Row(children: [
              IconButton(
                  onPressed: record,
                  icon: Icon(recording ? Icons.stop_circle : Icons.mic,
                      color: recording ? Colors.red : null)),
              Expanded(
                child: TextField(
                  controller: box,
                  maxLength: 500,
                  onSubmitted: (_) => send(),
                  decoration: const InputDecoration(
                      hintText: 'Message', counterText: ''),
                ),
              ),
              IconButton(onPressed: send, icon: const Icon(Icons.send)),
            ]),
          ]),
        ),
      );
}
