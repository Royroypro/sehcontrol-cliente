import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:settings_ui/settings_ui.dart';

import '../../common.dart';
import '../../models/platform_model.dart';
import '../../models/screencam_policy.dart';

/// Read-only: the panel decides, and the phone only shows what happens. The one
/// thing done here is what only whoever holds the phone can: authorize.
class ScreenCamSettings extends StatefulWidget {
  const ScreenCamSettings({Key? key}) : super(key: key);

  @override
  State<ScreenCamSettings> createState() => _ScreenCamSettingsState();
}

class _ScreenCamSettingsState extends State<ScreenCamSettings> {
  Timer? _timer;
  late List<String> _status = _read();

  List<String> _read() => [
        'screencam-actual-state',
        'screencam-last-error',
        'screencam-local-ip',
        'screencam-rtsp-port',
        'screencam-rtsp-user',
      ].map((key) => bind.mainGetLocalOption(key: key)).toList();

  @override
  void initState() {
    super.initState();
    _timer = Timer.periodic(const Duration(seconds: 1), (_) {
      final status = _read();
      if (status.join('|') != _status.join('|')) {
        setState(() => _status = status);
      }
    });
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final [state, lastError, localIp, rtspPort, rtspUser] = _status;
    final view = screenCamPhoneStatus(state, lastError);
    final ordered = state.isNotEmpty && state != 'disabled';
    final url = screenCamRtspUrl(localIp, rtspPort);
    return SettingsSection(
      title: const Text('ScreenCam'),
      tiles: [
        SettingsTile(
          leading: Icon(Icons.videocam,
              color: view.isError
                  ? Colors.red
                  : state == 'running'
                      ? Colors.green
                      : null),
          title: Text(translate(view.text)),
          description: Text(translate('screencam_managed_from_panel_tip')),
          // Asks again even if the last time it was declined.
          onPressed: view.needsPermission
              ? (_) => gFFI.invokeMethod('screencam_ordered', true)
              : null,
        ),
        if (ordered && url == null)
          SettingsTile(
            leading: const Icon(Icons.wifi_off),
            title: Text(translate('screencam_no_local_network_tip')),
          ),
        if (ordered && url != null)
          SettingsTile(
            leading: const Icon(Icons.link),
            title: Text(url),
            description: rtspUser.isEmpty
                ? null
                : Text(
                    '${translate('screencam_auth_required_tip')} ($rtspUser)'),
            trailing: const Icon(Icons.copy),
            onPressed: (_) {
              Clipboard.setData(ClipboardData(text: url));
              showToast(translate('Copied'));
            },
          ),
      ],
    );
  }
}
