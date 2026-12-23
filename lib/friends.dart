import 'dart:math';
import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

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
      if (name.isEmpty) {
        return say('First enter your name and tap Join once.');
      }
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
  late final messages = db
      .collection('chats')
      .doc(([uid, widget.id]..sort()).join('_'))
      .collection('messages');
  late final stream =
      messages.orderBy('at', descending: true).limit(50).snapshots();

  void send() {
    final text = box.text.trim();
    if (text.isEmpty) return;
    messages.add(
        {'from': uid, 'text': text, 'at': FieldValue.serverTimestamp()});
    box.clear();
  }

  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: AppBar(title: Text(widget.name)),
        body: SafeArea(
          child: Column(children: [
            Expanded(
              child: StreamBuilder(
                stream: stream,
                builder: (_, snap) => ListView(reverse: true, children: [
                  for (final m in snap.data?.docs ?? [])
                    Align(
                      alignment: m['from'] == uid
                          ? Alignment.centerRight
                          : Alignment.centerLeft,
                      child: Card(
                          child: Padding(
                              padding: const EdgeInsets.all(12),
                              child: Text(m['text']))),
                    ),
                ]),
              ),
            ),
            TextField(
              controller: box,
              maxLength: 500,
              onSubmitted: (_) => send(),
              decoration: InputDecoration(
                hintText: 'Message',
                counterText: '',
                suffixIcon: IconButton(
                    onPressed: send, icon: const Icon(Icons.send)),
              ),
            ),
          ]),
        ),
      );
}
