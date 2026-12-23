import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'friends.dart';

class CallPage extends StatefulWidget {
  const CallPage(this.id, {super.key});
  final String id;
  @override
  State<CallPage> createState() => _CallState();
}

class _CallState extends State<CallPage> {
  final mine = RTCVideoRenderer(), theirs = RTCVideoRenderer();
  late final ref =
      db.collection('calls').doc(([uid, widget.id]..sort()).join('_'));
  RTCPeerConnection? pc;
  MediaStream? local;
  StreamSubscription? sub;
  String note = 'Starting…';
  bool video = false, muted = false, speaker = false;

  @override
  void initState() {
    super.initState();
    start();
  }

  void say(String text) {
    if (mounted) setState(() => note = text);
  }

  Future<bool?> ask() => showDialog<bool>(
        context: context,
        builder: (c) => SimpleDialog(title: const Text('Start a call'), children: [
          SimpleDialogOption(
              onPressed: () => Navigator.pop(c, false),
              child: const Text('📞 Voice call')),
          SimpleDialogOption(
              onPressed: () => Navigator.pop(c, true),
              child: const Text('📹 Video call')),
        ]),
      );

  Future<void> start() async {
    try {
      await mine.initialize();
      await theirs.initialize();
      final old = (await ref.get()).data();
      final answering = old != null &&
          old['from'] != uid &&
          old['answer'] == null &&
          (DateTime.now().millisecondsSinceEpoch - old['at']).abs() < 90000;
      if (!mounted) return;
      final choice = answering ? old['video'] == true : await ask();
      if (!mounted) return;
      if (choice == null) return Navigator.pop(context);
      video = speaker = choice;

      final media = local = await navigator.mediaDevices.getUserMedia({
        'audio': true,
        'video': video
            ? {'facingMode': 'user', 'width': 640, 'height': 480}
            : false,
      });
      mine.srcObject = media;
      await Helper.setSpeakerphoneOn(speaker);
      final c = pc = await createPeerConnection({
        'sdpSemantics': 'unified-plan',
        'iceServers': [
          {'urls': 'stun:stun.l.google.com:19302'}
        ],
      });
      final gathered = Completer<void>();
      c.onIceGatheringState = (s) {
        if (s == RTCIceGatheringState.RTCIceGatheringStateComplete &&
            !gathered.isCompleted) {
          gathered.complete();
        }
      };
      c.onTrack = (e) {
        if (e.streams.isNotEmpty) theirs.srcObject = e.streams.first;
        say(video ? '' : 'Voice call connected');
      };
      for (final track in media.getTracks()) {
        await c.addTrack(track, media);
      }

      Future<String> ready(RTCSessionDescription d) async {
        await c.setLocalDescription(d);
        await gathered.future
            .timeout(const Duration(seconds: 5), onTimeout: () {});
        return (await c.getLocalDescription())!.sdp!;
      }

      if (answering) {
        await c.setRemoteDescription(
            RTCSessionDescription(old['offer'], 'offer'));
        await ref.update({'answer': await ready(await c.createAnswer())});
        say('Connecting…');
      } else {
        final offer = await ready(await c.createOffer());
        await ref.set({
          'from': uid,
          'offer': offer,
          'video': video,
          'at': DateTime.now().millisecondsSinceEpoch,
        });
        say('Calling… friend must tap the camera button');
      }
      if (!mounted) return;
      var answered = answering;
      sub = ref.snapshots().listen((snap) async {
        final data = snap.data();
        if (data == null) {
          if (mounted) Navigator.pop(context);
        } else if (!answered && data['answer'] != null) {
          answered = true;
          await c.setRemoteDescription(
              RTCSessionDescription(data['answer'], 'answer'));
        }
      });
    } catch (e) {
      say('Call error: $e');
    }
  }

  @override
  void dispose() {
    sub?.cancel();
    ref.delete().catchError((_) {});
    local?.getTracks().forEach((t) => t.stop());
    local?.dispose();
    pc?.close();
    mine.dispose();
    theirs.dispose();
    super.dispose();
  }

  Widget button(IconData icon, VoidCallback tap, [Color? color]) => Padding(
        padding: const EdgeInsets.all(8),
        child: IconButton.filled(
            iconSize: 30, color: color, onPressed: tap, icon: Icon(icon)),
      );

  @override
  Widget build(BuildContext context) => Scaffold(
        body: SafeArea(
          child: Stack(children: [
            if (video) ...[
              RTCVideoView(theirs,
                  objectFit:
                      RTCVideoViewObjectFit.RTCVideoViewObjectFitCover),
              Positioned(
                  right: 12,
                  top: 12,
                  width: 110,
                  height: 150,
                  child: RTCVideoView(mine, mirror: true)),
            ] else
              const Align(
                  alignment: Alignment(0, -0.4),
                  child: Icon(Icons.account_circle, size: 140)),
            Center(child: Text(note)),
            Align(
              alignment: Alignment.bottomCenter,
              child: Row(mainAxisAlignment: MainAxisAlignment.center, children: [
                button(muted ? Icons.mic_off : Icons.mic, () {
                  setState(() => muted = !muted);
                  local?.getAudioTracks().forEach((t) => t.enabled = !muted);
                }),
                button(speaker ? Icons.volume_up : Icons.hearing, () {
                  setState(() => speaker = !speaker);
                  Helper.setSpeakerphoneOn(speaker);
                }),
                if (video)
                  button(Icons.cameraswitch, () {
                    final tracks = local?.getVideoTracks();
                    if (tracks != null) Helper.switchCamera(tracks.first);
                  }),
                button(Icons.call_end, () => Navigator.pop(context), Colors.red),
              ]),
            ),
          ]),
        ),
      );
}
