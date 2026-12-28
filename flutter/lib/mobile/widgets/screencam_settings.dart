import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:settings_ui/settings_ui.dart';

import '../../common.dart';
import 'screencam_control.dart';

/// The panel decides, and the phone shows what happens. Done here is only what
/// belongs to whoever holds the phone: authorizing, and stopping it altogether.
class ScreenCamSettings extends StatefulWidget {
  const ScreenCamSettings({Key? key}) : super(key: key);

  @override
  State<ScreenCamSettings> createState() => _ScreenCamSettingsState();
}

class _ScreenCamSettingsState extends State<ScreenCamSettings>
    with ScreenCamPhoneState {
  @override
  Widget build(BuildContext context) {
    final view = this.view;
    final url = this.url;
    return SettingsSection(
      title: const Text('ScreenCam'),
      tiles: [
        SettingsTile(
          leading: Icon(Icons.videocam,
              color: view.isError
                  ? Colors.red
                  : ordered && actualState == 'running'
                      ? Colors.green
                      : null),
          title: Text(translate(view.text)),
          description: Text(translate('screencam_managed_from_panel_tip')),
          // Asks again even if the last time it was declined.
          onPressed: view.needsPermission
              ? (_) => gFFI.invokeMethod('screencam_authorize')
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
        SettingsTile(
          leading: Icon(stopped ? Icons.play_arrow : Icons.stop),
          title: Text('${translate(stopped ? 'Enable' : 'Disable')} ScreenCam'),
          onPressed: (_) => toggle(),
        ),
      ],
    );
  }
}
