import 'package:flutter/foundation.dart';
import 'package:socket_io_client/socket_io_client.dart' as sio;

import '../config.dart';

/// One socket per app process. The backend verifies the PARENT JWT and joins
/// only the guardian's own `parent:<id>` room; it fans out child events to
/// the rooms of guardians with an ACTIVE link at notify time.
///
/// Events carry identifiers + status only (no child name / room / location),
/// so the UI refetches the authorised REST snapshot instead of trusting a
/// push payload for display.
class SocketService {
  SocketService._();

  static final SocketService instance = SocketService._();

  sio.Socket? _socket;

  bool get isConnected => _socket?.connected ?? false;

  sio.Socket connect(
    String token, {
    required void Function(String event, Map<String, dynamic> payload) onChildEvent,
  }) {
    disconnect();

    final socket = sio.io(
      AppConfig.socketUrl,
      sio.OptionBuilder()
          // WebSocket-only: no HTTP long-polling means no sticky session at
          // the load balancer. The server's Redis adapter fans events out to
          // whichever instance holds this socket.
          .setTransports(['websocket'])
          .setAuth({'token': token})
          .enableReconnection()
          .build(),
    );

    socket.onConnect((_) => debugPrint('[parent-socket] connected'));
    socket.onConnectError((error) => debugPrint('[parent-socket] error: $error'));

    for (final event in const [
      'child:alert:new',
      'child:alert:updated',
      'child:leave:updated',
    ]) {
      socket.on(event, (data) {
        if (data is Map) {
          onChildEvent(event, Map<String, dynamic>.from(data));
        }
      });
    }

    _socket = socket;
    return socket;
  }

  void disconnect() {
    _socket?.dispose();
    _socket = null;
  }
}
