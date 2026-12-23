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
      await mine.initialize();
      await theirs.initialize();
      local = await navigator.mediaDevices.getUserMedia({
        'audio': true,
        'video': {'facingMode': 'user', 'width': 640, 'height': 480},
      });
      mine.srcObject = local;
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
        say('');
      };
      for (final track in local!.getTracks()) {
        await c.addTrack(track, local!);
      }

      // Save our side once the network addresses are collected.
      Future<String> ready(RTCSessionDescription d) async {
        await c.setLocalDescription(d);
        await gathered.future
            .timeout(const Duration(seconds: 5), onTimeout: () {});
        return (await c.getLocalDescription())!.sdp!;
      }

      final now = DateTime.now().millisecondsSinceEpoch;
      final old = (await ref.get()).data();
      final answering = old != null &&
          old['from'] != uid &&
          old['answer'] == null &&
          (now - old['at']).abs() < 90000;
      if (answering) {
        await c.setRemoteDescription(
            RTCSessionDescription(old['offer'], 'offer'));
        await ref.update({'answer': await ready(await c.createAnswer())});
        say('Connecting…');
      } else {
        final offer = await ready(await c.createOffer());
        await ref.set({'from': uid, 'offer': offer, 'at': now});
        say('Calling… your friend must tap the video button');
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

  @override
  Widget build(BuildContext context) => Scaffold(
        body: SafeArea(
          child: Stack(children: [
            RTCVideoView(theirs,
                objectFit:
                    RTCVideoViewObjectFit.RTCVideoViewObjectFitCover),
            Positioned(
                right: 12,
                top: 12,
                width: 110,
                height: 150,
                child: RTCVideoView(mine, mirror: true)),
            Center(child: Text(note)),
            Align(
              alignment: Alignment.bottomCenter,
              child: Row(mainAxisAlignment: MainAxisAlignment.center, children: [
                IconButton.filled(
                    onPressed: () {
                      final video = local?.getVideoTracks();
                      if (video != null) Helper.switchCamera(video.first);
                    },
                    icon: const Icon(Icons.cameraswitch)),
                const SizedBox(width: 32),
                IconButton.filled(
                    color: Colors.red,
                    onPressed: () => Navigator.pop(context),
                    icon: const Icon(Icons.call_end)),
              ]),
            ),
          ]),
        ),
      );
}
