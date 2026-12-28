import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:get/get.dart';

import '../../common.dart';
import '../../common/widgets/login.dart';
import '../widgets/screencam_control.dart';

/// The only page of the ScreenCam app.
class ScreenCamPage extends StatefulWidget {
  const ScreenCamPage({Key? key}) : super(key: key);

  @override
  State<ScreenCamPage> createState() => _ScreenCamPageState();
}

class _ScreenCamPageState extends State<ScreenCamPage>
    with ScreenCamPhoneState {
  Future<void> _logOut() async {
    if (!await confirmAccountPassword()) return;
    // Without an account nobody could switch it off afterwards.
    await setStopped(true);
    await gFFI.userModel.logOut();
  }

  @override
  Widget build(BuildContext context) {
    final view = this.view;
    final url = this.url;
    final color = view.isError
        ? Colors.red
        : ordered && actualState == 'running'
            ? Colors.green
            : Colors.grey;
    return Scaffold(
      appBar: AppBar(centerTitle: true, title: const Text('ScreenCam')),
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsets.all(24),
          children: [
            const SizedBox(height: 24),
            Icon(stopped ? Icons.videocam_off : Icons.videocam,
                size: 96, color: color),
            const SizedBox(height: 16),
            Text(translate(view.text),
                textAlign: TextAlign.center,
                style:
                    const TextStyle(fontSize: 22, fontWeight: FontWeight.w600)),
            const SizedBox(height: 8),
            Text(translate('screencam_managed_from_panel_tip'),
                textAlign: TextAlign.center),
            const SizedBox(height: 24),
            if (view.needsPermission)
              Padding(
                padding: const EdgeInsets.only(bottom: 12),
                child: OutlinedButton(
                  onPressed: () => gFFI.invokeMethod('screencam_authorize'),
                  child: Text(translate('screencam_authorize_tip')),
                ),
              ),
            SizedBox(
              height: 52,
              child: ElevatedButton.icon(
                style: ElevatedButton.styleFrom(
                    backgroundColor: stopped ? MyTheme.accent : Colors.red,
                    foregroundColor: Colors.white),
                onPressed: toggle,
                icon: Icon(stopped ? Icons.play_arrow : Icons.stop),
                label: Text(
                    '${translate(stopped ? 'Enable' : 'Disable')} ScreenCam'),
              ),
            ),
            const SizedBox(height: 24),
            if (ordered && url == null)
              ListTile(
                leading: const Icon(Icons.wifi_off),
                title: Text(translate('screencam_no_local_network_tip')),
              ),
            if (ordered && url != null)
              ListTile(
                leading: const Icon(Icons.link),
                title: Text(url),
                subtitle: rtspUser.isEmpty
                    ? null
                    : Text(
                        '${translate('screencam_auth_required_tip')} ($rtspUser)'),
                trailing: const Icon(Icons.copy),
                onTap: () {
                  Clipboard.setData(ClipboardData(text: url));
                  showToast(translate('Copied'));
                },
              ),
            if (audio != null)
              SwitchListTile(
                secondary: Icon(audio! ? Icons.volume_up : Icons.volume_off),
                title: Text(translate('screencam_audio')),
                subtitle: Text(translate('screencam_audio_tip')),
                value: audio!,
                onChanged: setAudio,
              ),
            Obx(() {
              final name = gFFI.userModel.userName.value;
              return ListTile(
                leading: const Icon(Icons.account_circle_outlined),
                title: Text(name.isEmpty ? translate('Account') : name),
                trailing: TextButton(
                  onPressed: name.isEmpty ? () => loginDialog() : _logOut,
                  child: Text(translate(name.isEmpty ? 'Login' : 'Logout')),
                ),
              );
            }),
          ],
        ),
      ),
    );
  }
}
