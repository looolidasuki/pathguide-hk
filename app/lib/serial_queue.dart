/// Runs operations in order. Each caller sees its own error without blocking
/// later work. Keep a separate queue for each independent resource.
class SerialQueue {
  Future<void> _tail = Future.value();
  Future<T> run<T>(Future<T> Function() action) {
    final next = _tail.then((_) => action());
    _tail = next.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    return next;
  }
}
