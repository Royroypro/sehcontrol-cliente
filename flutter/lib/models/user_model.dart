import 'dart:async';
import 'dart:convert';

import 'package:bot_toast/bot_toast.dart';
import 'package:flutter/material.dart';
import 'package:flutter_hbb/common/hbbs/hbbs.dart';
import 'package:flutter_hbb/models/ab_model.dart';
import 'package:get/get.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

import '../common.dart';
import '../common/realtime_channel.dart';
import '../common/screen_cam_preview_lifecycle.dart';
import '../common/screen_cam_preview_protocol.dart';
import '../utils/http_service.dart' as http;
import 'model.dart';
import 'platform_model.dart';
import 'screencam_policy.dart';

/// Bridges `web_socket_channel` to the transport-agnostic interface the
/// realtime controller drives. `WebSocketChannel.connect` returns before the
/// handshake completes, so `ready` is what the controller waits on.
class _WebSocketChannelAdapter implements RealtimeSocket {
  _WebSocketChannelAdapter(Uri url) : _channel = WebSocketChannel.connect(url);

  final WebSocketChannel _channel;

  @override
  Future<void> get ready => _channel.ready;

  @override
  Stream<dynamic> get stream => _channel.stream;

  @override
  void send(String data) => _channel.sink.add(data);

  @override
  Future<void> close() => _channel.sink.close();
}

/// Event name the Rust poller pushes on, and the handler key under it. Constants
/// so registration and removal cannot drift apart.
const _previewLifecycleEvent = 'screencam_preview_lifecycle';
const _previewLifecycleHandler = 'user_model_preview_lifecycle';

bool refreshingUser = false;
const _trustedServerKeyOption = 'trusted-server-key';
const _trustedServerKeyFingerprintOption = 'trusted-server-key-fingerprint';
DateTime? _lastUnresolvedScreenCamPolicyWarning;
DateTime? _lastEmptyScreenCamUuidWarning;
DateTime? _lastScreenCamPolicyIpcWarning;
DateTime? _lastScreenCamV2ErrorWarning;

class ServerNotification {
  final String id;
  final String title;
  final String message;
  final DateTime receivedAt;

  const ServerNotification({
    required this.id,
    required this.title,
    required this.message,
    required this.receivedAt,
  });
}

class UserModel {
  final RxString userName = ''.obs;
  final RxString displayName = ''.obs;
  final RxString avatar = ''.obs;
  final RxBool isAdmin = false.obs;
  final RxString networkError = ''.obs;
  // Membership/license gating (Sehcontrol membership panel integration).
  // Cosmetic only: the real enforcement lives server-side in hbbs.
  final RxBool membershipBlocked = false.obs;
  final RxString membershipMessage = ''.obs;
  final RxnInt membershipDaysLeft = RxnInt();
  final RxString membershipPlanName = ''.obs;
  final Rx<DateTime?> membershipExpiresAt = Rx<DateTime?>(null);
  final RxnInt membershipDeviceCount = RxnInt();
  final RxnInt membershipMaxDevices = RxnInt();

  /// Support contact number (no leading "+", e.g. "51948793154"), from
  /// `/api/client-policy`'s `whatsapp_number`. Server-configured on purpose —
  /// used both by the "Soporte" sidebar link and the expiry-warning banner's
  /// "Contactar por WhatsApp" button, so changing the number is an admin-side
  /// change, not a client release. Empty when not configured; both call
  /// sites hide the WhatsApp option entirely rather than show a wrong number.
  final RxString whatsappNumber = ''.obs;
  // Messages received during this session. The server notification is acked
  // immediately, so retain its content locally for the notification bell.
  final RxInt unreadNotificationCount = 0.obs;
  final RxList<ServerNotification> notifications = <ServerNotification>[].obs;
  final Set<String> _seenNotificationIds = {};
  Timer? _membershipTimer;
  Timer? _heartbeatTimer;
  bool _heartbeatInFlight = false;
  bool _heartbeatConfirmed = false;
  RealtimeChannelController? _realtimeController;
  ScreenCamPreviewLifecycleDispatcher? _previewLifecycle;

  // True when networkError carries a server-reported error rather than a
  // connectivity failure; netWorkErrorWidget hides the network tip then.
  final RxBool networkErrorFromServer = false.obs;
  bool get isLogin => userName.isNotEmpty;
  String get displayNameOrUserName =>
      displayName.value.trim().isEmpty ? userName.value : displayName.value;
  String get accountLabelWithHandle {
    final username = userName.value.trim();
    if (username.isEmpty) {
      return '';
    }
    final preferred = displayName.value.trim();
    if (preferred.isEmpty || preferred == username) {
      return username;
    }
    return '$preferred (@$username)';
  }

  WeakReference<FFI> parent;

  UserModel(this.parent) {
    userName.listen((p0) {
      // When user name becomes empty, show login button
      // When user name becomes non-empty:
      //  For _updateLocalUserInfo, network error will be set later
      //  For login success, should clear network error
      networkError.value = '';
    });
  }

  void refreshCurrentUser() async {
    if (bind.isDisableAccount()) return;
    networkError.value = '';
    networkErrorFromServer.value = false;
    final token = bind.mainGetLocalOption(key: 'access_token');
    if (token == '') {
      await updateOtherModels();
      return;
    }
    _updateLocalUserInfo();
    final url = await bind.mainGetApiServer();
    final body = {
      'id': await bind.mainGetMyId(),
      'uuid': await bind.mainGetUuid()
    };
    if (refreshingUser) return;
    try {
      refreshingUser = true;
      final http.Response response;
      try {
        response = await http.post(Uri.parse('$url/api/currentUser'),
            headers: {
              'Content-Type': 'application/json',
              'Authorization': 'Bearer $token'
            },
            body: json.encode(body));
      } catch (e) {
        networkError.value = e.toString();
        rethrow;
      }
      refreshingUser = false;
      final status = response.statusCode;
      if (status == 401 || status == 400) {
        reset(resetOther: status == 401);
        return;
      }
      final data = json.decode(decode_http_response(response));
      final error = data['error'];
      if (error != null) {
        // The only failure known to come from the server itself, so the
        // check-your-network tip does not apply. Flag before the message is
        // set in the catch below so rebuilds read a consistent pair.
        networkErrorFromServer.value = true;
        throw error;
      }

      final user = UserPayload.fromJson(data);
      _parseAndUpdateUser(user);
      startMembershipPolling();
    } catch (e) {
      debugPrint('Failed to refreshCurrentUser: $e');
      // A stored token plus an unreachable panel is exactly the startup this
      // has to survive: without this the session machinery never started, so
      // the realtime channel had nothing to reconnect from and stayed down for
      // the whole run of the app even after the panel came back. A 401/400 is
      // handled above and returns before reaching here, so this only covers
      // transport failures.
      if (bind.mainGetLocalOption(key: 'access_token').isNotEmpty) {
        startMembershipPolling();
      }
      // Surface failures in the address book / group tabs, which offer a
      // retry. Anything not flagged above -- transport errors, non-JSON or
      // unexpected-schema bodies (e.g. a filter's block page) -- keeps the
      // check-your-network tip.
      if (networkError.value.isEmpty) {
        networkError.value = e.toString();
      }
    } finally {
      refreshingUser = false;
      await updateOtherModels();
    }
  }

  /// Starts (or restarts) the realtime WebSocket channel plus a low-frequency
  /// HTTP poll of `/api/membership/status` and `/api/messages` as a fallback
  /// for when the socket is down and hasn't reconnected yet. No-op if the
  /// client has no `api_server` configured, matching the "no membership
  /// panel deployed" behavior of the rest of this feature.
  void startMembershipPolling() {
    _membershipTimer?.cancel();
    _membershipTimer =
        periodic_immediate(const Duration(minutes: 15), () async {
      await checkMembershipStatus();
      await checkMessages();
    });
    _startHeartbeat();
    connectRealtimeChannel();
    // The publisher's lifecycle is forwarded by the `--server` process now,
    // over its own channel, for the same reason it receives the commands
    // there: those transitions are what move the session to `ready` and get
    // the browser a playback URL, and they cannot depend on this window being
    // open. Forwarding from here too would duplicate every transition.
  }

  /// Bridges the daemon's preview publisher to the panel.
  ///
  /// Registered here rather than in the FFI constructor on purpose: this runs
  /// for the one logged-in session that owns the authenticated WebSocket, while
  /// the constructor runs for every remote session too and would forward each
  /// transition once per session.
  void _startPreviewLifecycleForwarding() {
    _previewLifecycle ??=
        ScreenCamPreviewLifecycleDispatcher(_sendRealtimeApplicationEvent);
    // replace: true keeps a second startMembershipPolling() (a re-login,
    // say) from stacking handlers.
    platformFFI.registerEventHandler(
      _previewLifecycleEvent,
      _previewLifecycleHandler,
      (evt) async {
        _previewLifecycle?.handle(evt);
      },
      replace: true,
    );
  }

  void _stopPreviewLifecycleForwarding() {
    platformFFI.unregisterEventHandler(
        _previewLifecycleEvent, _previewLifecycleHandler);
    _previewLifecycle?.reset();
    _previewLifecycle = null;
  }

  void stopMembershipPolling() {
    _membershipTimer?.cancel();
    _membershipTimer = null;
    _heartbeatTimer?.cancel();
    _heartbeatTimer = null;
    _heartbeatInFlight = false;
    _heartbeatConfirmed = false;
    membershipBlocked.value = false;
    membershipMessage.value = '';
    membershipDaysLeft.value = null;
    membershipPlanName.value = '';
    membershipExpiresAt.value = null;
    membershipDeviceCount.value = null;
    membershipMaxDevices.value = null;
    clearNotifications();
    disconnectRealtimeChannel();
    _stopPreviewLifecycleForwarding();
  }

  void _startHeartbeat() {
    _heartbeatTimer?.cancel();
    _heartbeatTimer = null;
    if (!isAndroid) return;
    _heartbeatTimer =
        periodic_immediate(const Duration(seconds: 15), _sendHeartbeat);
  }

  Future<void> _sendHeartbeat() async {
    if (!isLogin || _heartbeatInFlight) return;
    _heartbeatInFlight = true;
    try {
      final url = (await bind.mainGetApiServer()).trim();
      if (url.isEmpty) return;
      final body = <String, dynamic>{
        'id': await bind.mainGetMyId(),
        'uuid': await bind.mainGetUuid(),
      };
      final screenCam = _readScreenCamStatus();
      if (screenCam != null) body['screen_cam'] = screenCam;
      final resp = await http
          .post(
            Uri.parse('$url/api/heartbeat'),
            headers: const {'Content-Type': 'application/json'},
            body: jsonEncode(body),
          )
          .timeout(const Duration(seconds: 10));
      if (resp.statusCode < 200 || resp.statusCode >= 300) {
        debugPrint('Heartbeat failed: HTTP ${resp.statusCode}');
      } else if (!_heartbeatConfirmed) {
        _heartbeatConfirmed = true;
        debugPrint('Android heartbeat confirmed');
      }
    } catch (e) {
      debugPrint('Heartbeat failed: $e');
    } finally {
      _heartbeatInFlight = false;
    }
  }

  /// Reads the status Rust's screen_cam watchdog writes into LocalConfig
  /// (`screencam-actual-state`/`-encoder`/`-last-error`/`-rtsp-clients`/
  /// `-local-ip`/`-rtsp-port`) so the heartbeat above can forward it, per
  /// docs/SCREENCAM_PLAN.md sections 11.2 and 12.3 (`local_ip`/`rtsp_port`
  /// as separate raw fields — server dev's confirmed field names, so the
  /// panel builds the rtsp:// URL itself rather than us pre-building it).
  /// Returns null when `screencam-actual-state` was never set — e.g.
  /// non-Windows builds, or the `screencam` Cargo feature wasn't compiled
  /// in — so heartbeats don't carry a meaningless empty `screen_cam` object
  /// on platforms where it doesn't apply.
  Map<String, dynamic>? _readScreenCamStatus() {
    final rawState = bind.mainGetLocalOption(key: 'screencam-actual-state');
    if (rawState.isEmpty) return null;
    // Left from when Sehcontrol had ScreenCam. Said so that the panel does
    // not keep showing it as transmitting.
    if (isAndroid && !isScreenCamApp) {
      return {'actual_state': 'stopped', 'last_error': null};
    }
    // The server's documented contract only has two values for actual_state
    // ("running"/"stopped" — docs/SCREENCAM_PLAN.md section 12, point 2).
    // Rust tracks finer-grained states locally ("starting"/"disabled"/"error"
    // — used for the read-only status card in Settings), but only "running"
    // should ever cross the wire as-is; everything else collapses to
    // "stopped" here so the heartbeat matches what was actually agreed,
    // regardless of how much local detail we keep for the UI. `last_error`
    // still carries the diagnostic detail for the "error" case.
    final actualState = rawState == 'running' ? 'running' : 'stopped';
    final status = <String, dynamic>{'actual_state': actualState};
    final encoder = bind.mainGetLocalOption(key: 'screencam-encoder');
    if (encoder.isNotEmpty) status['encoder'] = encoder;
    final lastError = bind.mainGetLocalOption(key: 'screencam-last-error');
    status['last_error'] = lastError.isEmpty ? null : lastError;
    final rtspClients =
        int.tryParse(bind.mainGetLocalOption(key: 'screencam-rtsp-clients'));
    if (rtspClients != null) status['rtsp_clients'] = rtspClients;
    final localIp = bind.mainGetLocalOption(key: 'screencam-local-ip');
    if (localIp.isNotEmpty) status['local_ip'] = localIp;
    final rtspPort =
        int.tryParse(bind.mainGetLocalOption(key: 'screencam-rtsp-port'));
    if (rtspPort != null) status['rtsp_port'] = rtspPort;
    // Confirms back to the panel that the credentials it issued landed on this
    // device. Username only — the password is never echoed back to the server
    // that sent it. Kept in sync with the native heartbeat's equivalent block
    // in src/hbbs_http/sync.rs (`screen_cam_status`).
    final rtspUser = bind.mainGetLocalOption(key: 'screencam-rtsp-user');
    status['auth_enabled'] = rtspUser.isNotEmpty;
    if (rtspUser.isNotEmpty) status['rtsp_user'] = rtspUser;
    return status;
  }

  void clearUnreadNotifications() {
    unreadNotificationCount.value = 0;
  }

  void clearNotifications() {
    notifications.clear();
    _seenNotificationIds.clear();
    clearUnreadNotifications();
  }

  /// throw nothing: failures (no server, offline, non-200, bad json) are
  /// swallowed so a flaky/absent membership panel never disrupts the app.
  Future<void> checkMembershipStatus() async {
    if (!isLogin) return;
    try {
      final url = await bind.mainGetApiServer();
      if (url.trim().isEmpty) return;
      final resp = await http.get(Uri.parse('$url/api/membership/status'),
          headers: getHttpHeaders());
      if (resp.statusCode != 200) return;
      _applyMembershipStatus(jsonDecode(decode_http_response(resp)));
    } catch (e) {
      debugPrint('Failed to checkMembershipStatus: $e');
    }
  }

  void _applyMembershipStatus(Map data, {bool partial = false}) {
    if (!partial || data.containsKey('blocked')) {
      membershipBlocked.value = data['blocked'] == true;
    }
    if (!partial || data.containsKey('message')) {
      membershipMessage.value = (data['message'] ?? '').toString();
    }
    if (!partial || data.containsKey('days_left')) {
      final daysLeft = data['days_left'];
      membershipDaysLeft.value = daysLeft is int ? daysLeft : null;
    }
    if (!partial || data.containsKey('plan_name')) {
      membershipPlanName.value = (data['plan_name'] ?? '').toString();
    }
    if (!partial || data.containsKey('device_count')) {
      final deviceCount = data['device_count'];
      membershipDeviceCount.value = deviceCount is int ? deviceCount : null;
    }
    if (!partial || data.containsKey('max_devices')) {
      final maxDevices = data['max_devices'];
      membershipMaxDevices.value = maxDevices is int ? maxDevices : null;
    }
    if (!partial || data.containsKey('plan_expires_at')) {
      final expiresAtRaw = data['plan_expires_at'];
      membershipExpiresAt.value =
          expiresAtRaw is String ? DateTime.tryParse(expiresAtRaw) : null;
    }
  }

  /// Polls unread admin/system messages (expiry warnings, suspension
  /// notices, manual broadcasts, ...) and surfaces each as a toast,
  /// acking it right away so it isn't shown again on the next poll.
  /// Same failure handling as [checkMembershipStatus]: any error here is
  /// swallowed, never disrupts the rest of the app.
  Future<void> checkMessages() async {
    if (!isLogin) return;
    try {
      final url = await bind.mainGetApiServer();
      if (url.trim().isEmpty) return;
      final resp = await http.get(Uri.parse('$url/api/messages?unread=1'),
          headers: getHttpHeaders());
      if (resp.statusCode != 200) return;
      final data = jsonDecode(decode_http_response(resp));
      if (data is! List) return;
      for (final item in data) {
        if (item is! Map) continue;
        _showMessageAndAck(item);
      }
    } catch (e) {
      debugPrint('Failed to checkMessages: $e');
    }
  }

  void _showMessageAndAck(Map item) {
    final title = (item['title'] ?? '').toString();
    final message = (item['message'] ?? '').toString();
    if (message.isEmpty) return;
    final id = (item['id'] ?? '').toString();
    if (id.isNotEmpty && !_seenNotificationIds.add(id)) return;
    notifications.insert(
      0,
      ServerNotification(
        id: id,
        title: title,
        message: message,
        receivedAt: DateTime.now(),
      ),
    );
    if (notifications.length > 50) {
      notifications.removeRange(50, notifications.length);
    }
    showToast(title.isEmpty ? message : '$title\n$message',
        timeout: const Duration(seconds: 5));
    unreadNotificationCount.value++;
    final rawId = item['id'];
    if (rawId != null) {
      unawaited(_ackMessage(rawId));
    }
  }

  Future<void> _ackMessage(dynamic id) async {
    try {
      final url = await bind.mainGetApiServer();
      await http.post(Uri.parse('$url/api/messages/$id/ack'),
          headers: getHttpHeaders());
    } catch (e) {
      debugPrint('Failed to ack message $id: $e');
    }
  }

  /// Opens the realtime push channel (`connected`/`membership_status`/
  /// `message`/`pong` events) so membership and message changes reach the
  /// client immediately instead of waiting for the next HTTP poll. The poll
  /// started by [startMembershipPolling] is kept running regardless, as a
  /// low-frequency fallback for when this socket is down. No-op with no
  /// api_server or access_token available.
  RealtimeChannelController _ensureRealtimeController() {
    return _realtimeController ??= RealtimeChannelController(
      apiServerProvider: () => bind.mainGetApiServer(),
      tokenProvider: () => bind.mainGetLocalOption(key: 'access_token'),
      socketFactory: (url) => _WebSocketChannelAdapter(url),
      onEvent: _handleRealtimeEvent,
      logger: debugPrint,
    );
  }

  void connectRealtimeChannel() {
    _mirrorPanelSessionToDaemon();
    _ensureRealtimeController().start();
  }

  /// Re-sends the stored panel token to the `--server` process, which opens
  /// its own channel to the panel so ScreenCam previews survive this window
  /// being closed.
  ///
  /// The write path in Rust already mirrors the token whenever it changes, but
  /// a client that was already signed in never writes it again: it just starts
  /// up with the value on disk. Without this, the daemon would only ever learn
  /// the token on the next sign-in — which, with 90-day sessions, could be
  /// months away. Re-sending the same value is harmless.
  void _mirrorPanelSessionToDaemon() {
    if (!isWindows) return;
    final token = bind.mainGetLocalOption(key: 'access_token');
    if (token.isEmpty) return;
    // Goes through the same setter the login path uses, so the mirroring rule
    // lives in exactly one place (main_set_local_option in src/flutter_ffi.rs).
    unawaited(bind.mainSetLocalOption(key: 'access_token', value: token));
  }

  /// The persisted access token may have just changed, so the socket has to be
  /// rebuilt: an open one is still authenticated with the previous credential.
  void refreshRealtimeChannel() {
    _ensureRealtimeController().restart();
  }

  void disconnectRealtimeChannel() {
    _realtimeController?.stop();
  }

  // Kept as the single safe path for Entrega E application events.
  // ignore: unused_element
  bool _sendRealtimeApplicationEvent(Map<String, Object?> payload) {
    return _realtimeController?.send(payload) ?? false;
  }

  /// Application events only: the controller has already decoded the frame and
  /// consumed the transport-level `pong`.
  void _handleRealtimeEvent(Map<Object?, Object?> event) {
    try {
      final data = event['data'];
      switch (event['type']) {
        case 'connected':
          // The publisher may have connected while this socket was down, in
          // which case its transition is still owed to the panel.
          _previewLifecycle?.flush();
          // Server dev confirmed (docs/SCREENCAM_PLAN.md section "Fase 4b",
          // point 12.4): screen_cam.update only pushes on the *next* change,
          // so a policy change that happened while this socket was down
          // (reconnect gap) would otherwise sit unnoticed until this app
          // restarts. Re-pulling client-policy on every fresh connection —
          // which 'connected' fires for, both the first connect and every
          // reconnect — closes that gap without needing a new endpoint.
          unawaited(UserModel.fetchForceLogin());
          break;
        case 'pong':
          break;
        case 'server_key_changed':
          unawaited(_refreshAndApplyServerKey());
          break;
        case 'membership_status':
          if (data is Map) _applyMembershipStatus(data, partial: true);
          break;
        case 'message':
          if (data is Map) _showMessageAndAck(data);
          break;
        case 'screen_cam.update':
          // The event carries the policy block itself and is applied directly,
          // without re-fetching (docs/SCREENCAM_PLAN.md, Fase 4c). Only an
          // account-wide notice, which names no device, triggers a fetch; that
          // fetch pushes nothing back, so there is no loop to debounce. It may however carry only a subset, so historical
          // fields go through the strictly-partial persister (an absent field
          // keeps its stored value) and selection/fallback keep going through
          // the display persister that owns them.
          if (data is Map) {
            unawaited(() async {
              // Sent to every machine of the account: only act on our own.
              final ownId = await bind.mainGetMyId();
              switch (screenCamUpdateTarget(data, ownId)) {
                case ScreenCamUpdateTarget.thisDevice:
                  await _persistScreenCamPolicyHistoryPartial(data);
                  await _persistScreenCamDisplayPolicy(data);
                  break;
                case ScreenCamUpdateTarget.otherDevice:
                  break;
                case ScreenCamUpdateTarget.account:
                  await UserModel.fetchForceLogin();
                  break;
              }
            }());
          }
          break;
        // ScreenCam preview no longer travels through here.
        //
        // This channel only exists while the window does, so a preview could
        // only ever be started with someone looking at the app — useless for a
        // feature whose whole point is unattended supervision. The `--server`
        // process now owns its own channel to the panel
        // (src/server/screen_cam/panel_link.rs), where capture already lives.
        //
        // Deliberately not handled here as well: the panel pushes to *every*
        // connection a user has (`pushToUser` in its src/ws.js), so with the
        // window open both channels would receive the same command and start
        // the same session twice.
      }
    } catch (_) {
      // Decoder errors can quote the source message, which may contain a
      // short-lived ScreenCam Preview credential.
      debugPrint('Failed to handle realtime event');
    }
  }

  Future<void> _handleScreenCamPreviewStart(Object? data) {
    return dispatchScreenCamPreviewStart(
      data,
      isWindowsPlatform: isWindows,
      getLocalId: () async => (await bind.mainGetMyId()).trim(),
      onValidated: _onScreenCamPreviewStartValidated,
    );
  }

  Future<void> _handleScreenCamPreviewStop(Object? data) {
    return dispatchScreenCamPreviewStop(
      data,
      isWindowsPlatform: isWindows,
      getLocalId: () async => (await bind.mainGetMyId()).trim(),
      onValidated: _onScreenCamPreviewStopValidated,
    );
  }

  Future<void> _onScreenCamPreviewStartValidated(
    ScreenCamPreviewStartMessage message,
  ) async {
    try {
      final response = await bind.mainStartScreencamPreview(
        sessionId: message.sessionId,
        rustdeskId: message.rustdeskId,
        publishUrl: message.publishUrl,
        publishToken: message.publishToken,
        streamName: message.streamName,
        expiresIn: message.expiresIn,
      );
      _isValidScreenCamPreviewAck(response, message.sessionId);
    } catch (_) {
      // Publisher state events, including failures, belong to Entrega E.
    }
  }

  Future<void> _onScreenCamPreviewStopValidated(
    ScreenCamPreviewStopMessage message,
  ) async {
    try {
      final response = await bind.mainStopScreencamPreview(
        sessionId: message.sessionId,
        rustdeskId: message.rustdeskId,
      );
      _isValidScreenCamPreviewAck(response, message.sessionId);
    } catch (_) {
      // Publisher state events, including failures, belong to Entrega E.
    }
  }

  Future<void> _refreshAndApplyServerKey() async {
    try {
      final apiUrl = Uri.parse(await bind.mainGetApiServer());
      if (apiUrl.scheme != 'https') {
        debugPrint('Rejected server key rotation over non-HTTPS API');
        return;
      }
      final uri = apiUrl.resolve('/api/public/server-key');
      final resp = await http.get(uri);
      if (resp.statusCode != 200) {
        debugPrint('Server key refresh failed: HTTP ${resp.statusCode}');
        return;
      }
      final decoded = jsonDecode(decode_http_response(resp));
      if (decoded is! Map) return;
      final payload =
          decoded['server_key'] is Map ? decoded['server_key'] as Map : decoded;
      if (payload['algorithm'] != 'Ed25519') {
        debugPrint('Rejected server key with unsupported algorithm');
        return;
      }
      final publicKey = (payload['public_key'] ?? '').toString().trim();
      final expectedFingerprint =
          (payload['fingerprint_sha256'] ?? '').toString().trim().toLowerCase();
      if (!RegExp(r'^[0-9a-f]{64}$').hasMatch(expectedFingerprint)) {
        debugPrint('Rejected server key with invalid SHA-256 fingerprint');
        return;
      }
      final keyBytes = base64Decode(publicKey);
      if (keyBytes.length != 32) {
        debugPrint('Rejected invalid Ed25519 public key length');
        return;
      }
      final currentKey = await bind.mainGetOption(key: 'key');
      if (currentKey == publicKey) return;

      await bind.mainSetOption(
          key: _trustedServerKeyOption,
          value: jsonEncode({
            'public_key': publicKey,
            'fingerprint_sha256': expectedFingerprint,
          }));
      await bind.mainSetLocalOption(
          key: _trustedServerKeyFingerprintOption, value: expectedFingerprint);
      debugPrint('Trusted server key rotated successfully');
    } catch (e) {
      debugPrint('Failed to rotate trusted server key: $e');
    }
  }

  static Map<String, dynamic>? getLocalUserInfo() {
    final userInfo = bind.mainGetLocalOption(key: 'user_info');
    if (userInfo == '') {
      return null;
    }
    try {
      return json.decode(userInfo);
    } catch (e) {
      debugPrint('Failed to get local user info "$userInfo": $e');
    }
    return null;
  }

  _updateLocalUserInfo() {
    final userInfo = getLocalUserInfo();
    if (userInfo != null) {
      userName.value = (userInfo['name'] ?? '').toString();
      displayName.value = (userInfo['display_name'] ?? '').toString();
      avatar.value = (userInfo['avatar'] ?? '').toString();
    }
  }

  Future<void> reset({bool resetOther = false}) async {
    await bind.mainSetLocalOption(key: 'access_token', value: '');
    await bind.mainSetLocalOption(key: 'user_info', value: '');
    if (resetOther) {
      await gFFI.abModel.reset();
      await gFFI.groupModel.reset();
    }
    userName.value = '';
    displayName.value = '';
    avatar.value = '';
    stopMembershipPolling();
  }

  _parseAndUpdateUser(UserPayload user) {
    userName.value = user.name;
    displayName.value = user.displayName;
    avatar.value = user.avatar;
    isAdmin.value = user.isAdmin;
    bind.mainSetLocalOption(key: 'user_info', value: jsonEncode(user));
    if (isWeb) {
      // ugly here, tmp solution
      bind.mainSetLocalOption(key: 'verifier', value: user.verifier ?? '');
    }
  }

  // update ab and group status
  static Future<void> updateOtherModels() async {
    await Future.wait([
      gFFI.abModel.pullAb(force: ForcePullAb.listAndCurrent, quiet: false),
      gFFI.groupModel.pull()
    ]);
  }

  Future<void> logOut({String? apiServer}) async {
    final tag = gFFI.dialogManager.showLoading(translate('Waiting'));
    try {
      final url = apiServer ?? await bind.mainGetApiServer();
      final authHeaders = getHttpHeaders();
      authHeaders['Content-Type'] = "application/json";
      await http
          .post(Uri.parse('$url/api/logout'),
              body: jsonEncode({
                'id': await bind.mainGetMyId(),
                'uuid': await bind.mainGetUuid(),
              }),
              headers: authHeaders)
          .timeout(Duration(seconds: 2));
    } catch (e) {
      debugPrint("request /api/logout failed: err=$e");
    } finally {
      await reset(resetOther: true);
      gFFI.dialogManager.dismissByTag(tag);
    }
  }

  /// throw [RequestException]
  Future<LoginResponse> login(LoginRequest loginRequest) async {
    final url = await bind.mainGetApiServer();
    final resp = await http.post(Uri.parse('$url/api/login'),
        body: jsonEncode(loginRequest.toJson()));

    final Map<String, dynamic> body;
    try {
      body = jsonDecode(decode_http_response(resp));
    } catch (e) {
      debugPrint("login: jsonDecode resp body failed: ${e.toString()}");
      if (resp.statusCode != 200) {
        BotToast.showText(
            contentColor: Colors.red, text: 'HTTP ${resp.statusCode}');
      }
      rethrow;
    }
    if (resp.statusCode != 200) {
      throw RequestException(resp.statusCode, body['error'] ?? '');
    }
    if (body['error'] != null) {
      throw RequestException(0, body['error']);
    }

    return getLoginResponseFromAuthBody(body);
  }

  LoginResponse getLoginResponseFromAuthBody(Map<String, dynamic> body) {
    final LoginResponse loginResponse;
    try {
      loginResponse = LoginResponse.fromJson(body);
    } catch (e) {
      debugPrint("login: jsonDecode LoginResponse failed: ${e.toString()}");
      rethrow;
    }

    final isLogInDone = loginResponse.type == HttpType.kAuthResTypeToken &&
        loginResponse.access_token != null;
    if (isLogInDone && loginResponse.user != null) {
      _parseAndUpdateUser(loginResponse.user!);
      startMembershipPolling();
    }

    return loginResponse;
  }

  /// Whether the configured api_server requires a logged-in user before the
  /// app can be used at all. Returns false (never force) on any failure:
  /// no api_server configured, network error, or malformed response.
  ///
  /// Also fetches and persists the `screen_cam` licensing block (see
  /// docs/SCREENCAM_PLAN.md section 11) while it's here — this endpoint is
  /// the only one the server-side contract requires work without a login
  /// (deliberately: a `supervised`-mode device must stay locked even with no
  /// session, per the server dev's note in section 11.1), so it's the right
  /// place to keep the licensing state fresh at every app start regardless
  /// of whether login succeeds afterward.
  static Future<bool> fetchForceLogin() async {
    String? url;
    Map? v1ScreenCamPolicy;
    var forceLogin = false;
    try {
      final apiServer = await bind.mainGetApiServer();
      if (apiServer.trim().isEmpty) return false;
      url = apiServer;
      final id = await bind.mainGetMyId();
      final uri = Uri.parse('$apiServer/api/client-policy')
          .replace(queryParameters: id.isEmpty ? null : {'id': id});
      final resp = await http.get(uri);
      if (resp.statusCode == 200) {
        final data = jsonDecode(decode_http_response(resp));
        if (data is Map && data['screen_cam'] is Map) {
          // An empty one also clears what an older version stored.
          v1ScreenCamPolicy = isAndroid && !isScreenCamApp
              ? const {}
              : data['screen_cam'] as Map;
          await _persistScreenCamPolicyHistory(v1ScreenCamPolicy);
        }
        // Server explicitly sends `null` (not just omits the field) when the
        // admin hasn't configured a number or has cleared one that used to be
        // set — must actively reset to '' in that case too, otherwise a
        // previously-fetched number would keep showing the WhatsApp button
        // after the admin removes it, since the `is String` check alone would
        // just skip the assignment and leave the stale cached value in place.
        if (data is Map) {
          final whatsapp = data['whatsapp_number'];
          gFFI.userModel.whatsappNumber.value =
              whatsapp is String ? whatsapp : '';
        }
        forceLogin = data is Map && data['force_login'] == true;
      }
    } catch (e) {
      debugPrint('Failed to fetchForceLogin: $e');
    }

    // V2 identifies the physical client with the same stable, encoded UUID
    // already used by login and native heartbeats (`mainGetUuid`), rather than
    // the mutable RustDesk ID. It only governs display selection; V1 remains
    // the authority for licensing, desired state, mode and credentials.
    if (url != null && url.trim().isNotEmpty) {
      final v2Decision = await _fetchScreenCamV2Policy(url);
      final displayPolicy =
          resolveScreenCamDisplayPolicy(v1ScreenCamPolicy, v2Decision);
      if (displayPolicy.isNotEmpty) {
        await _persistScreenCamDisplayPolicy(displayPolicy);
      }
    }
    return forceLogin;
  }

  static Future<ScreenCamV2PolicyDecision> _fetchScreenCamV2Policy(
      String url) async {
    try {
      final deviceUid = await bind.mainGetUuid();
      if (deviceUid.isEmpty) {
        final now = DateTime.now();
        if (_lastEmptyScreenCamUuidWarning == null ||
            now.difference(_lastEmptyScreenCamUuidWarning!) >=
                const Duration(minutes: 5)) {
          _lastEmptyScreenCamUuidWarning = now;
          debugPrint('ScreenCam V2 policy omitted: device UID is unavailable');
        }
        return const ScreenCamV2PolicyDecision(unresolved: true);
      }
      final uri = Uri.parse('$url/api/v2/client/policy')
          .replace(queryParameters: {'device_uid': deviceUid});
      final response = await http.get(uri).timeout(const Duration(seconds: 5));
      // A 404 is the expected compatibility response from a pre-V2 panel.
      if (response.statusCode != 200) {
        return screenCamV2PolicyDecision(response.statusCode, null);
      }
      final data = jsonDecode(decode_http_response(response));
      final decision = screenCamV2PolicyDecision(response.statusCode, data);
      if (decision.unresolved) {
        final now = DateTime.now();
        if (_lastUnresolvedScreenCamPolicyWarning == null ||
            now.difference(_lastUnresolvedScreenCamPolicyWarning!) >=
                const Duration(minutes: 5)) {
          _lastUnresolvedScreenCamPolicyWarning = now;
          debugPrint(
              'ScreenCam V2 policy ignored: device UID was not resolved');
        }
        return decision;
      }
      return decision;
    } catch (_) {
      // V2 is additive. Network failures, timeouts and malformed responses
      // must leave the last valid V1/display policy untouched.
      final now = DateTime.now();
      if (_lastScreenCamV2ErrorWarning == null ||
          now.difference(_lastScreenCamV2ErrorWarning!) >=
              const Duration(minutes: 5)) {
        _lastScreenCamV2ErrorWarning = now;
        debugPrint('ScreenCam V2 policy fetch failed; keeping previous policy');
      }
      return const ScreenCamV2PolicyDecision();
    }
  }

  /// Persists the historical fields of a complete V1 `screen_cam` policy into
  /// the same LocalConfig
  /// key/value store that the Rust side
  /// (`src/server/screen_cam/mod.rs`, `is_enabled()`/`is_supervised()`)
  /// already reads directly. No new bridge function needed for this either
  /// — `mainSetLocalOption` already exists.
  static Future<void> _persistScreenCamPolicyHistory(Map screenCam) async {
    final licensed = screenCam['licensed'] == true;
    final desiredState = (screenCam['desired_state'] ?? 'stopped').toString();
    final mode = (screenCam['mode'] ?? 'local').toString();
    await bind.mainSetLocalOption(
        key: 'screencam-licensed', value: licensed ? 'Y' : 'N');
    await bind.mainSetLocalOption(
        key: 'screencam-desired-state', value: desiredState);
    await bind.mainSetLocalOption(key: 'screencam-mode', value: mode);

    // RTSP credentials are issued by the panel and only ever flow in this
    // direction — the client never generates or edits them (see
    // src/server/screen_cam/auth.rs). Both fields are always written, even
    // when absent/null, so clearing them in the panel actually turns auth off
    // on the device instead of leaving the last pair cached forever — the
    // same explicit-null trap already hit with `whatsapp_number`.
    final rtspUser = screenCam['rtsp_user'];
    final rtspPassword = screenCam['rtsp_password'];
    await bind.mainSetLocalOption(
        key: 'screencam-rtsp-user', value: rtspUser is String ? rtspUser : '');
    await bind.mainSetLocalOption(
        key: 'screencam-rtsp-pass',
        value: rtspPassword is String ? rtspPassword : '');

    // Port overrides and transmission settings follow the same always-write
    // rule: the full V1 block is authoritative, so an absent one means "no
    // override" and has to clear a previously issued one rather than leave the
    // device pinned to it.
    for (final entry in screenCamHistoricalPolicyValues({
      'rtsp_port_override': screenCam['rtsp_port_override'],
      'onvif_port_override': screenCam['onvif_port_override'],
      'transmission_mode': screenCam['transmission_mode'],
      'fps': screenCam['fps'],
      'quality': screenCam['quality'],
    }).entries) {
      await bind.mainSetLocalOption(key: entry.key, value: entry.value);
    }
    await _prepareScreenCam();
  }

  /// Android's own service listens to the panel and obeys it. The app only has
  /// to ask for the capture while someone is looking, so that the order does not.
  static Future<void> _prepareScreenCam() async {
    if (!isScreenCamApp ||
        bind.mainGetLocalOption(key: 'screencam-licensed') != 'Y') {
      return;
    }
    try {
      await gFFI.invokeMethod('screencam_prepare', true);
    } catch (e) {
      debugPrint('Failed to prepare ScreenCam: $e');
    }
  }

  /// Strictly-partial counterpart of [_persistScreenCamPolicyHistory] for the
  /// WebSocket event, which may carry only a subset of the block. Only keys
  /// actually present are written, so an absent field never becomes
  /// `false`/`stopped`/`local` and an absent credential is never wiped. The
  /// daemon validates every value again before storing it.
  static Future<void> _persistScreenCamPolicyHistoryPartial(
      Map screenCam) async {
    if (isAndroid && !isScreenCamApp) return;
    for (final entry in screenCamHistoricalPolicyValues(screenCam).entries) {
      await bind.mainSetLocalOption(key: entry.key, value: entry.value);
    }
    await _prepareScreenCam();
  }

  static Future<bool> _persistScreenCamDisplayPolicy(Map screenCam) async {
    final result = await applyScreenCamDisplayPolicyUpdate(
      screenCam,
      (payload) async {
        return bind.mainApplyScreencamDisplayPolicy(value: payload);
      },
    );
    if (result.attempted && !result.applied) {
      final now = DateTime.now();
      if (_lastScreenCamPolicyIpcWarning == null ||
          now.difference(_lastScreenCamPolicyIpcWarning!) >=
              const Duration(minutes: 5)) {
        _lastScreenCamPolicyIpcWarning = now;
        debugPrint(
            'ScreenCam display policy was not applied by the service (${result.error ?? 'nack'})');
      }
    }
    return result.applied;
  }

  /// Throws on network failures, non-success responses, and invalid response
  /// data. Returns an empty list when no API server is configured or a
  /// successful response contains no third-party login options.
  static Future<List<dynamic>> queryOidcLoginOptions() async {
    final url = await bind.mainGetApiServer();
    if (url.trim().isEmpty) return [];
    final resp = await http.get(Uri.parse('$url/api/login-options'));
    const successStatusCodeStart = 200;
    const successStatusCodeEnd = 300;
    if (resp.statusCode < successStatusCodeStart ||
        resp.statusCode >= successStatusCodeEnd) {
      throw RequestException(
          resp.statusCode, resp.reasonPhrase ?? 'Request failed');
    }
    final List<String> ops = [];
    for (final item in jsonDecode(resp.body)) {
      ops.add(item as String);
    }
    for (final item in ops) {
      if (item.startsWith('common-oidc/')) {
        return jsonDecode(item.substring('common-oidc/'.length));
      }
    }
    return ops
        .where((item) => item.startsWith('oidc/'))
        .map((item) => {'name': item.substring('oidc/'.length)})
        .toList();
  }
}

bool _isValidScreenCamPreviewAck(String response, String sessionId) {
  try {
    final decoded = jsonDecode(response);
    return decoded is Map &&
        decoded['applied'] is bool &&
        decoded['changed'] is bool &&
        decoded['session_id'] == sessionId &&
        (decoded['error'] == null || decoded['error'] is String);
  } catch (_) {
    return false;
  }
}
