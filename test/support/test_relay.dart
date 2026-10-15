import 'dart:convert';
import 'dart:io';

/// A minimal in-process relay: stores every EVENT it receives and answers OK,
/// and ends every REQ with an immediate EOSE.
class TestRelay {
  final HttpServer _server;
  final events = <Map<String, dynamic>>[];

  TestRelay._(this._server);

  static Future<TestRelay> start() async {
    final relay = TestRelay._(
      await HttpServer.bind(InternetAddress.loopbackIPv4, 0),
    );
    relay._server.listen(relay._handle);
    return relay;
  }

  String get url => 'ws://127.0.0.1:${_server.port}';

  Future<void> _handle(HttpRequest request) async {
    if (!WebSocketTransformer.isUpgradeRequest(request)) {
      request.response.statusCode = HttpStatus.notFound;
      await request.response.close();
      return;
    }
    final socket = await WebSocketTransformer.upgrade(request);
    socket.listen((data) {
      final message = jsonDecode(data as String) as List;
      switch (message.first) {
        case 'EVENT':
          final event = message[1] as Map<String, dynamic>;
          events.add(event);
          socket.add(jsonEncode(['OK', event['id'], true, '']));
        case 'REQ':
          socket.add(jsonEncode(['EOSE', message[1]]));
      }
    });
  }

  Future<void> close() => _server.close(force: true);
}
