import 'dart:async';

import 'package:flutter/material.dart';

import '../../common.dart';
import '../../common/hbbs/hbbs.dart';
import '../../common/widgets/dialog.dart';
import '../../common/widgets/login.dart';
import '../../models/platform_model.dart';
import '../../models/screencam_policy.dart';
import '../../models/user_model.dart';

/// What the phone knows of its ScreenCam, kept current while on screen.
mixin ScreenCamPhoneState<T extends StatefulWidget> on State<T> {
  Timer? _timer;
  late List<String> _status = _read();

  /// Whoever holds the phone switched it off: it obeys no order from the panel.
  bool stopped = false;

  /// Whether the sound of the phone goes along. Null where it cannot.
  bool? audio;

  String get actualState => _status[0];
  String get rtspUser => _status[4];
  bool get ordered =>
      !stopped && actualState.isNotEmpty && actualState != 'disabled';
  String? get url => screenCamRtspUrl(_status[2], _status[3]);
  ({String text, bool isError, bool needsPermission}) get view => stopped
      ? (text: 'Stopped', isError: false, needsPermission: false)
      : screenCamPhoneStatus(actualState, _status[1]);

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
    _loadStopped();
    _loadAudio();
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

  Future<void> _loadStopped() async {
    final value = await gFFI.invokeMethod('screencam_is_stopped');
    if (mounted) setState(() => stopped = value);
  }

  Future<void> _loadAudio() async {
    final value = await gFFI.invokeMethod('screencam_audio');
    if (mounted) setState(() => audio = value);
  }

  Future<void> setAudio(bool value) async {
    if (!await confirmAccountPassword()) return;
    await gFFI.invokeMethod('screencam_set_audio', value);
    await _loadAudio();
  }

  Future<void> setStopped(bool value) async {
    await gFFI.invokeMethod('screencam_set_stopped', value);
    await _loadStopped();
  }

  Future<void> toggle() async {
    if (await confirmAccountPassword()) await setStopped(!stopped);
  }
}

/// Whether whoever holds the phone knows the password of its account. Only the
/// panel can tell, so it needs a connection.
Future<bool> confirmAccountPassword() async {
  final username = (UserModel.getLocalUserInfo()?['name'] ?? '').toString();
  if (username.isEmpty || !gFFI.userModel.isLogin) {
    return await loginDialog() == true;
  }
  final password = TextEditingController();
  String? error;
  var inProgress = false;
  final confirmed =
      await gFFI.dialogManager.show<bool>((setState, close, context) {
    submit() async {
      if (inProgress) return;
      if (password.text.isEmpty) {
        setState(() => error = translate('Please enter your password'));
        return;
      }
      setState(() {
        error = null;
        inProgress = true;
      });
      try {
        final resp = await gFFI.userModel.login(LoginRequest(
            username: username,
            password: password.text,
            id: await bind.mainGetMyId(),
            uuid: await bind.mainGetUuid(),
            autoLogin: true,
            type: HttpType.kAuthReqTypeAccount));
        final token = resp.access_token;
        if (resp.type == HttpType.kAuthResTypeToken && token != null) {
          // The panel opened a session, which may have replaced the previous one.
          await bind.mainSetLocalOption(key: 'access_token', value: token);
          gFFI.userModel.refreshRealtimeChannel();
          close(true);
          return;
        }
        // It only asks for a code once the password is right.
        if (resp.type == HttpType.kAuthResTypeEmailCheck) {
          close(true);
          return;
        }
        error = translate('Wrong credentials');
      } on RequestException catch (e) {
        error = translate(e.cause);
      } catch (e) {
        error = translate('network_error_tip');
      }
      setState(() => inProgress = false);
    }

    return CustomAlertDialog(
      title: Text(translate('Enter your password')),
      contentBoxConstraints: const BoxConstraints(maxWidth: 300),
      content: Column(
        children: [
          Text(username),
          const SizedBox(height: 8),
          PasswordWidget(controller: password, errorText: error),
          if (inProgress) const LinearProgressIndicator(),
        ],
      ),
      onCancel: () => close(false),
      onSubmit: submit,
      actions: [
        dialogButton('Cancel', onPressed: () => close(false), isOutline: true),
        dialogButton('OK', onPressed: inProgress ? null : submit),
      ],
    );
  });
  return confirmed == true;
}
