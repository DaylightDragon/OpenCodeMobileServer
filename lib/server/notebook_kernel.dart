/// Abstract Python notebook kernel. The Android implementation is Pyodide in
/// a sandboxed WebView (see `PyodideKernel`); tests inject a fake kernel.
abstract class NotebookKernel {
  /// Start (or boot) the kernel and complete once it is ready to execute.
  /// Events are delivered through [onEvent].
  Future<void> start({
    required void Function(Map<String, dynamic> event) onEvent,
  });

  /// Queue code for execution. Results arrive asynchronously as events with
  /// matching request [id]: stream/result/error followed by done.
  Future<void> execute(String id, String code);

  /// Install packages (pip/micropip) asynchronously; events use request [id]
  /// and finish with install_done.
  Future<void> install(String id, List<String> packages);

  /// Stop the kernel and discard its Python state. Pending operations must be
  /// completed/failed by the implementation (events with done ok:false) or
  /// discarded; the manager resets its own pending state.
  Future<void> reset();

  Future<void> dispose();
}

typedef NotebookKernelFactory = NotebookKernel Function();
