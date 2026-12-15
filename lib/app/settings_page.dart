import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:share_plus/share_plus.dart';

import '../capture/capture_service.dart';
import '../probe/probe_controller.dart';
import '../probe/probe_page.dart';
import '../overlay/overlay_engine.dart';
import '../overlay/overlay_feature.dart';
import '../overlay/visible_camera.dart';
import '../t2s/t2s_frame.dart' show CameraFamily;
import 'overlay_calibration_page.dart';

class SettingsPage extends StatelessWidget {
  const SettingsPage({
    super.key,
    required this.controller,
    required this.capture,
    required this.overlay,
  });

  final ProbeController controller;
  final CaptureService capture;
  final OverlayEngine overlay;

  @override
  Widget build(BuildContext context) {
    final ProbeController c = controller;
    return ListenableBuilder(
      listenable: Listenable.merge(<Listenable>[
        c,
        capture,
        capture.csv,
        overlay.camera,
      ]),
      builder: (BuildContext context, _) => Scaffold(
        appBar: AppBar(title: const Text('Settings')),
        body: ListView(
          children: <Widget>[
            if (c.streaming)
              ListTile(
                leading: const Icon(Icons.videocam_outlined),
                title: Text(c.cameraName),
                subtitle: Text(
                  c.family == CameraFamily.tiny1c
                      ? 'Tiny1-C protocol: the camera calibrates itself'
                      : 'Xtherm protocol, hardware revision '
                            '${c.settings.revision.name.toUpperCase()}',
                ),
              ),
            const _Section('Display'),
            const ListTile(
              leading: Icon(Icons.edit_note),
              title: Text('Palette, rotation, mirroring, labels, layout'),
              subtitle: Text(
                'Tap the edit button at the top right of the main screen: '
                'all changes show live in the image.',
              ),
            ),
            _TemperatureSettings(c),
            const _Section('Shutter'),
            SwitchListTile(
              title: const Text('Automatic shutter'),
              subtitle: const Text(
                'Re-calibrates on its own as the camera warms up.',
              ),
              value: c.autoShutter,
              onChanged: c.setAutoShutter,
            ),
            SwitchListTile(
              title: const Text('Lens shading correction'),
              subtitle: Text(
                c.flatField == null
                    ? 'Not measured yet'
                    : 'Evens out warmer edges and a cooler centre',
              ),
              value: c.flatFieldEnabled && c.flatField != null,
              onChanged: c.flatField == null
                  ? null
                  : (bool v) => c.applySetting('flatField', v),
            ),
            ListTile(
              title: const Text('Measure lens shading'),
              subtitle: const Text(
                'Point the camera at an evenly warm surface first',
              ),
              trailing: const Icon(Icons.blur_circular),
              onTap: c.streaming && !c.busy
                  ? () => measureLensShading(context, c)
                  : null,
            ),
            if (c.flatField != null)
              ListTile(
                title: const Text('Remove lens shading correction'),
                leading: const Icon(Icons.restart_alt),
                onTap: c.resetFlatField,
              ),
            if (kCameraOverlayEnabled) ...<Widget>[
              const _Section('Camera overlay'),
              ListTile(
                title: const Text('Calibrate overlay'),
                subtitle: Text(
                  overlay.camera.calibrated == null
                      ? 'Not calibrated yet'
                      : 'Calibrated (match '
                            '${(overlay.camera.calibrated!.score * 100).round()} %)',
                ),
                trailing: const Icon(Icons.chevron_right),
                onTap: () => Navigator.of(context).push(
                  MaterialPageRoute<void>(
                    builder: (_) =>
                        OverlayCalibrationPage(controller: c, overlay: overlay),
                  ),
                ),
              ),
              ListTile(
                title: const Text('Overlay style'),
                subtitle: Padding(
                  padding: const EdgeInsets.only(top: 8),
                  child: SegmentedButton<OverlayMode>(
                    showSelectedIcon: false,
                    segments: const <ButtonSegment<OverlayMode>>[
                      ButtonSegment<OverlayMode>(
                        value: OverlayMode.edges,
                        label: Text('Edges'),
                      ),
                      ButtonSegment<OverlayMode>(
                        value: OverlayMode.blend,
                        label: Text('Blend'),
                      ),
                    ],
                    selected: <OverlayMode>{overlay.camera.mode},
                    onSelectionChanged: (Set<OverlayMode> v) =>
                        overlay.camera.setMode(v.first),
                  ),
                ),
              ),
              ListTile(
                title: Text(
                  overlay.camera.mode == OverlayMode.edges
                      ? 'Edge strength'
                      : 'Camera share',
                ),
                subtitle: Slider(
                  value: overlay.camera.strength,
                  onChanged: overlay.camera.setStrength,
                ),
              ),
              SwitchListTile(
                title: const Text('Follow distance (parallax)'),
                subtitle: const Text(
                  'Keeps re-aligning while you move, since the two cameras '
                  'are about 10 cm apart.',
                ),
                value: overlay.camera.liveAlign,
                onChanged: overlay.camera.setLiveAlign,
              ),
              if (overlay.camera.calibrated != null)
                ListTile(
                  title: const Text('Reset overlay calibration'),
                  leading: const Icon(Icons.restart_alt),
                  onTap: overlay.camera.resetCalibration,
                ),
            ],
            const _Section('Photos'),
            SwitchListTile(
              title: const Text('Radiometric photos'),
              subtitle: const Text(
                'Saves JPEGs carrying the measured temperatures in the FLIR '
                'format, readable by tools such as SousVision and ExifTool.',
              ),
              value: capture.radiometricJpeg,
              onChanged: capture.setRadiometricJpeg,
            ),
            const _Section('Video'),
            SwitchListTile(
              secondary: Icon(capture.recordAudio ? Icons.mic : Icons.mic_off),
              title: const Text('Record sound'),
              subtitle: const Text(
                'Adds the microphone to videos. Asks for the microphone '
                'permission when switched on. Also on the mic button next '
                'to VIDEO on the main screen.',
              ),
              value: capture.recordAudio,
              onChanged: (bool on) async {
                final String? error = await capture.setRecordAudio(on);
                if (error != null && context.mounted) {
                  ScaffoldMessenger.of(
                    context,
                  ).showSnackBar(SnackBar(content: Text(error)));
                }
              },
            ),
            if (capture.recordAudio) _MicrophoneChoice(capture: capture),
            const _Section('Temperature log'),
            SwitchListTile(
              title: const Text('CSV logging'),
              subtitle: const Text(
                'Adds a CSV record/pause button. Logs hottest, coldest, '
                'centre and measurement points over time.',
              ),
              value: capture.csv.enabled,
              onChanged: capture.csv.setEnabled,
            ),
            if (capture.csv.enabled)
              ListTile(
                title: const Text('Log interval'),
                subtitle: Padding(
                  padding: const EdgeInsets.only(top: 8),
                  child: SegmentedButton<double>(
                    showSelectedIcon: false,
                    segments: const <ButtonSegment<double>>[
                      ButtonSegment<double>(value: 0.5, label: Text('0.5 s')),
                      ButtonSegment<double>(value: 1, label: Text('1 s')),
                      ButtonSegment<double>(value: 5, label: Text('5 s')),
                      ButtonSegment<double>(value: 10, label: Text('10 s')),
                    ],
                    selected: <double>{capture.csv.interval},
                    onSelectionChanged: (Set<double> v) =>
                        capture.csv.setInterval(v.first),
                  ),
                ),
              ),
            const _Section('Live stream'),
            SwitchListTile(
              title: const Text('Stream to browsers'),
              subtitle: const Text(
                'Anyone in the same Wi-Fi can open the address. '
                'No password.',
              ),
              value: capture.streaming,
              onChanged: (bool on) async {
                final String? error = await capture.setStreaming(on);
                if (error != null && context.mounted) {
                  ScaffoldMessenger.of(
                    context,
                  ).showSnackBar(SnackBar(content: Text(error)));
                }
              },
            ),
            if (capture.streaming) ...<Widget>[
              SwitchListTile(
                title: const Text('Allow remote control'),
                subtitle: const Text(
                  'Viewers can set measurement points, trigger the shutter, '
                  'take photos, record videos and change display settings. '
                  'Files are saved on this phone.',
                ),
                value: capture.remoteControl,
                onChanged: capture.setRemoteControl,
              ),
              ListTile(
                title: const Text('Stream frame rate'),
                subtitle: Padding(
                  padding: const EdgeInsets.only(top: 8),
                  child: SegmentedButton<int>(
                    showSelectedIcon: false,
                    segments: const <ButtonSegment<int>>[
                      ButtonSegment<int>(value: 5, label: Text('5')),
                      ButtonSegment<int>(value: 10, label: Text('10')),
                      ButtonSegment<int>(value: 15, label: Text('15')),
                      ButtonSegment<int>(value: 25, label: Text('25 fps')),
                    ],
                    selected: <int>{capture.streamFps},
                    onSelectionChanged: (Set<int> v) =>
                        capture.setStreamFps(v.first),
                  ),
                ),
              ),
              ListTile(
                title: SelectableText(
                  capture.streamUrl ?? 'No Wi-Fi address found',
                  style: const TextStyle(fontFamily: 'monospace'),
                ),
                subtitle: Text(
                  '${capture.liveServer.viewerCount} viewer(s) connected',
                ),
                trailing: capture.streamUrl == null
                    ? null
                    : Row(
                        mainAxisSize: MainAxisSize.min,
                        children: <Widget>[
                          IconButton(
                            tooltip: 'Copy',
                            icon: const Icon(Icons.copy),
                            onPressed: () => Clipboard.setData(
                              ClipboardData(text: capture.streamUrl!),
                            ),
                          ),
                          IconButton(
                            tooltip: 'Share',
                            icon: const Icon(Icons.share),
                            onPressed: () => SharePlus.instance.share(
                              ShareParams(
                                uri: Uri.parse(capture.streamUrl!),
                                subject: 'Thermal camera live view',
                              ),
                            ),
                          ),
                        ],
                      ),
              ),
            ],
            const _Section('Advanced'),
            ListTile(
              title: const Text('Diagnostics'),
              subtitle: const Text(
                'Raw data, model options, manual calibration, log export',
              ),
              trailing: const Icon(Icons.chevron_right),
              onTap: () => Navigator.of(context).push(
                MaterialPageRoute<void>(
                  builder: (_) => ProbePage(controller: c),
                ),
              ),
            ),
            const AboutListTile(
              applicationName: 'thermaLab',
              applicationLegalese: 'GNU General Public License v3.0',
              child: Text('About'),
            ),
          ],
        ),
      ),
    );
  }
}

Future<void> measureLensShading(BuildContext context, ProbeController c) async {
  final bool? go = await showDialog<bool>(
    context: context,
    builder: (BuildContext context) => AlertDialog(
      title: const Text('Measure lens shading'),
      content: const Text(
        'Point the camera at a surface that has the same temperature '
        'everywhere: a plain wall, a closed door, or a sheet of paper held '
        'a few centimetres in front of the lens (blurry is fine). Keep it '
        'filling the whole picture and hold still for about three seconds.',
      ),
      actions: <Widget>[
        TextButton(
          onPressed: () => Navigator.pop(context, false),
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed: () => Navigator.pop(context, true),
          child: const Text('Start'),
        ),
      ],
    ),
  );
  if (go != true) return;
  final String message = await c.calibrateFlatField();
  if (context.mounted) {
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text(message)));
  }
}

/// Temperature unit, fixed scale and minimum colour span. The scale
/// settings are stored in °C and shown and set in the chosen unit.
class _TemperatureSettings extends StatelessWidget {
  const _TemperatureSettings(this.c);

  final ProbeController c;

  @override
  Widget build(BuildContext context) {
    final TemperatureUnit unit = c.temperatureUnit;
    // Slider ends of the fixed scale, -20..200 °C, in whole display units.
    final double scaleMin = unit.fromCelsius(-20).roundToDouble();
    final double scaleMax = unit.fromCelsius(200).roundToDouble();
    final double spanMax = unit.spanFromCelsius(20).roundToDouble();
    String whole(double celsius) =>
        '${unit.fromCelsius(celsius).toStringAsFixed(0)} ${unit.symbol}';
    return Column(
      children: <Widget>[
        ListTile(
          title: const Text('Temperature unit'),
          subtitle: Padding(
            padding: const EdgeInsets.only(top: 8),
            child: SegmentedButton<TemperatureUnit>(
              showSelectedIcon: false,
              segments: <ButtonSegment<TemperatureUnit>>[
                for (final TemperatureUnit u in TemperatureUnit.values)
                  ButtonSegment<TemperatureUnit>(
                    value: u,
                    label: Text(u.symbol),
                  ),
              ],
              selected: <TemperatureUnit>{unit},
              onSelectionChanged: (Set<TemperatureUnit> v) =>
                  c.applySetting('temperatureUnit', v.first.name),
            ),
          ),
        ),
        SwitchListTile(
          title: const Text('Fixed temperature scale'),
          subtitle: Text(
            c.fixedScale
                ? '${unit.fromCelsius(c.fixedMin).toStringAsFixed(0)} … '
                      '${whole(c.fixedMax)}'
                : 'Off: the scale follows the scene',
          ),
          value: c.fixedScale,
          onChanged: (bool v) => c.applySetting('fixedScale', v),
        ),
        if (c.fixedScale)
          RangeSlider(
            values: RangeValues(
              unit.fromCelsius(c.fixedMin).clamp(scaleMin, scaleMax),
              unit.fromCelsius(c.fixedMax).clamp(scaleMin, scaleMax),
            ),
            min: scaleMin,
            max: scaleMax,
            divisions: (scaleMax - scaleMin).round(),
            labels: RangeLabels(whole(c.fixedMin), whole(c.fixedMax)),
            onChanged: (RangeValues v) {
              if (v.end - v.start < 1) return;
              // Whole steps in the shown unit, stored in °C.
              c.applySetting(
                'fixedMin',
                unit.toCelsius(v.start.roundToDouble()),
              );
              c.applySetting(
                'fixedMax',
                unit.toCelsius(v.end.roundToDouble()),
              );
            },
          ),
        ListTile(
          enabled: !c.fixedScale,
          title: const Text('Minimum colour span'),
          subtitle: Text(
            'The scale never gets narrower than '
            '${unit.formatSpan(c.minSpan, digits: 0)}, so evenly warm scenes '
            'stay calm instead of showing sensor noise.',
          ),
        ),
        Slider(
          value: unit.spanFromCelsius(c.minSpan).clamp(0, spanMax),
          min: 0,
          max: spanMax,
          divisions: spanMax.round(),
          label: unit.formatSpan(c.minSpan, digits: 0),
          onChanged: c.fixedScale
              ? null
              : (double v) => c.setMinSpan(unit.spanToCelsius(v)),
        ),
      ],
    );
  }
}

class _Section extends StatelessWidget {
  const _Section(this.title);

  final String title;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 20, 16, 4),
      child: Text(
        title.toUpperCase(),
        style: TextStyle(
          color: Theme.of(context).colorScheme.primary,
          fontSize: 12,
          fontWeight: FontWeight.w600,
          letterSpacing: 0.8,
        ),
      ),
    );
  }
}

/// Dropdown of the connected microphones.
class _MicrophoneChoice extends StatefulWidget {
  const _MicrophoneChoice({required this.capture});

  final CaptureService capture;

  @override
  State<_MicrophoneChoice> createState() => _MicrophoneChoiceState();
}

class _MicrophoneChoiceState extends State<_MicrophoneChoice> {
  List<AudioInput>? _inputs;

  @override
  void initState() {
    super.initState();
    _reload();
  }

  Future<void> _reload() async {
    try {
      final List<AudioInput> inputs = await widget.capture.audioInputs();
      if (mounted) setState(() => _inputs = inputs);
    } catch (e) {
      debugPrint('[settings] microphone list failed: $e');
      if (mounted) setState(() => _inputs = const <AudioInput>[]);
    }
  }

  @override
  Widget build(BuildContext context) {
    final CaptureService capture = widget.capture;
    final List<AudioInput> inputs = _inputs ?? const <AudioInput>[];
    // A saved microphone that is not connected right now stays selected,
    // so a Bluetooth headset is used again once it is back.
    final bool savedMissing =
        capture.audioInput != null &&
        _inputs != null &&
        !inputs.any((AudioInput i) => i.key == capture.audioInput);
    return ListTile(
      title: const Text('Microphone'),
      subtitle: DropdownButton<String?>(
        isExpanded: true,
        value: capture.audioInput,
        items: <DropdownMenuItem<String?>>[
          const DropdownMenuItem<String?>(child: Text('Phone default')),
          for (final AudioInput i in inputs)
            DropdownMenuItem<String?>(
              value: i.key,
              child: Text(i.label, overflow: TextOverflow.ellipsis),
            ),
          if (savedMissing)
            DropdownMenuItem<String?>(
              value: capture.audioInput,
              child: Text(
                '${capture.audioInput!.split('|').last} (not connected)',
                overflow: TextOverflow.ellipsis,
              ),
            ),
        ],
        onChanged: capture.setAudioInput,
      ),
      trailing: IconButton(
        tooltip: 'Search again',
        icon: const Icon(Icons.refresh),
        onPressed: _reload,
      ),
    );
  }
}
