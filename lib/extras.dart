import 'dart:math';
import 'dart:typed_data';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

const themes = {
  'Premium Mint': Color(0xFF00E5A8),
  'AMOLED Black': Color(0xFFBDBDBD),
  'Military Green': Color(0xFF7A9A3A),
  'Cyberpunk Purple': Color(0xFFB04CFF),
  'Crimson Red': Color(0xFFFF3B5C),
  'Ocean Blue': Color(0xFF2EA8FF),
};
final theme = ValueNotifier('Premium Mint');
final voiceFx = VoiceFx();

class ThemedApp extends StatefulWidget {
  const ThemedApp({super.key, required this.home});
  final Widget home;
  @override
  State<ThemedApp> createState() => _ThemedAppState();
}

class _ThemedAppState extends State<ThemedApp> {
  @override
  void initState() {
    super.initState();
    SharedPreferences.getInstance().then((p) {
      final saved = p.getString('theme');
      if (themes.containsKey(saved)) theme.value = saved!;
    });
  }

  @override
  Widget build(BuildContext context) => ValueListenableBuilder(
        valueListenable: theme,
        builder: (_, name, __) => MaterialApp(
          debugShowCheckedModeBanner: false,
          theme: ThemeData(
            brightness: Brightness.dark,
            colorSchemeSeed: themes[name],
            scaffoldBackgroundColor: Colors.black,
          ),
          home: widget.home,
        ),
      );
}

class VoiceFx {
  String effect = 'Original';
  double amount = 0.7;
  final buf = Float64List(4096);
  int w = 0;
  double phase = 0, time = 0, low = 0, base = 0;

  double read(double delay) {
    final pos = w - delay - 1;
    final i = pos.floor();
    final a = buf[i & 4095], b = buf[(i + 1) & 4095];
    return a + (b - a) * (pos - i);
  }

  Uint8List process(Uint8List input) {
    if (effect == 'Original') return input;
    try {
      final src = ByteData.sublistView(input);
      final out = ByteData(input.length & ~1);
      final a = amount;
      final ratio = switch (effect) {
        'Chipmunk' => 1 + 0.6 * a,
        'Deep' => 1 - 0.25 * a,
        'Monster' => 1 - 0.4 * a,
        'Alien' => 1 + 0.3 * a,
        _ => 1.0,
      };
      for (var i = 0; i < out.lengthInBytes; i += 2) {
        final x = src.getInt16(i, Endian.little).toDouble();
        buf[w & 4095] = x;
        var y = x;
        if (ratio != 1) {
          phase = (phase + (1 - ratio) / 1024) % 1;
          final g = pow(sin(pi * phase), 2);
          y = read(phase * 1024) * g +
              read(((phase + 0.5) % 1) * 1024) * (1 - g);
        }
        time += 1 / 16000;
        if (effect == 'Robot' || effect == 'Alien') {
          final f = effect == 'Robot' ? 55 : 220;
          y *= 1 - a + a * sin(2 * pi * f * time) * 1.4;
        }
        if (effect == 'Monster') y *= 1 + a;
        if (effect == 'Radio') {
          low += 0.6 * (y - low);
          base += 0.12 * (low - base);
          y = (low - base) * (1 + 2 * a);
        }
        out.setInt16(i, y.clamp(-32000, 32000).toInt(), Endian.little);
        w++;
      }
      return out.buffer.asUint8List();
    } catch (_) {
      return input; // fall back to the original voice
    }
  }
}

Uint8List beep(int hz) {
  final out = ByteData(2240);
  for (var i = 0; i < 1120; i++) {
    out.setInt16(i * 2, (sin(2 * pi * hz * i / 16000) * 6000).toInt(),
        Endian.little);
  }
  return out.buffer.asUint8List();
}

class FxPanel extends StatelessWidget {
  const FxPanel({super.key});

  void open(BuildContext context, bool voice) {
    showModalBottomSheet(
      context: context,
      builder: (_) => StatefulBuilder(
        builder: (_, refresh) => SingleChildScrollView(
          padding: const EdgeInsets.all(20),
          child: Column(children: [
            Wrap(spacing: 8, runSpacing: 8, children: [
              for (final n in voice
                  ? ['Original', 'Robot', 'Monster', 'Chipmunk', 'Alien', 'Radio', 'Deep']
                  : themes.keys)
                ChoiceChip(
                  label: Text(n),
                  selected: n == (voice ? voiceFx.effect : theme.value),
                  onSelected: (_) {
                    refresh(() {
                      if (voice) {
                        voiceFx.effect = n;
                      } else {
                        theme.value = n;
                      }
                    });
                    if (!voice) {
                      SharedPreferences.getInstance()
                          .then((p) => p.setString('theme', n));
                    }
                  },
                ),
            ]),
            if (voice)
              Slider(
                  value: voiceFx.amount,
                  onChanged: (v) => refresh(() => voiceFx.amount = v)),
          ]),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) =>
      Row(mainAxisAlignment: MainAxisAlignment.center, children: [
        TextButton.icon(
            onPressed: () => open(context, true),
            icon: const Icon(Icons.record_voice_over),
            label: const Text('Voice')),
        TextButton.icon(
            onPressed: () => open(context, false),
            icon: const Icon(Icons.palette),
            label: const Text('Theme')),
      ]);
}

class MicButton extends StatefulWidget {
  const MicButton(
      {super.key, required this.talking, required this.onDown, required this.onUp});
  final bool talking;
  final VoidCallback onDown, onUp;
  @override
  State<MicButton> createState() => _MicButtonState();
}

class _MicButtonState extends State<MicButton>
    with SingleTickerProviderStateMixin {
  late final anim = AnimationController(
      vsync: this, duration: const Duration(milliseconds: 900))
    ..repeat();

  @override
  void dispose() {
    anim.dispose();
    super.dispose();
  }

  void up() {
    HapticFeedback.lightImpact();
    widget.onUp();
  }

  @override
  Widget build(BuildContext context) {
    final color = Theme.of(context).colorScheme.primary;
    return Listener(
      onPointerDown: (_) {
        HapticFeedback.mediumImpact();
        widget.onDown();
      },
      onPointerUp: (_) => up(),
      onPointerCancel: (_) => up(),
      child: SizedBox(
        width: 190,
        height: 190,
        child: AnimatedBuilder(
          animation: anim,
          builder: (_, __) => Stack(alignment: Alignment.center, children: [
            if (widget.talking)
              Container(
                width: 130 + 60 * anim.value,
                height: 130 + 60 * anim.value,
                decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: color.withAlpha((120 * (1 - anim.value)).toInt())),
              ),
            CircleAvatar(
              radius: widget.talking ? 70 : 65,
              backgroundColor: color,
              child: Icon(widget.talking ? Icons.graphic_eq : Icons.mic,
                  size: 64, color: Colors.black),
            ),
          ]),
        ),
      ),
    );
  }
}
