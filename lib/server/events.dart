import 'dart:async';

/// Broadcast bus behind GET /api/event (Server-Sent Events).
class EventBus {
  final _controller = StreamController<Map<String, dynamic>>.broadcast();

  Stream<Map<String, dynamic>> get stream => _controller.stream;

  void emit(String type, Map<String, dynamic> data) {
    if (_controller.isClosed) return;
    _controller.add({'type': type, 'data': data});
  }

  Future<void> dispose() => _controller.close();
}
