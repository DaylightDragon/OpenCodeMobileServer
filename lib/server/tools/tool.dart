import 'package:http/http.dart' as http_pkg;

import '../documents/document_service.dart';
import '../file_scope.dart';

class ToolResult {
  ToolResult(this.output, {this.isError = false, this.metadata});
  final String output;
  final bool isError;
  final Map<String, dynamic>? metadata;
}

class ToolLimits {
  static const int maxReadChars = 60000;
  static const int maxToolOutputChars = 24000;
  static const int maxGrepMatches = 80;
  static const int maxInputBytes = 25 * 1024 * 1024;
  static const int maxTextGrepBytes = 1024 * 1024;
}

class ToolContext {
  ToolContext({
    required this.fs,
    required this.tmpDir,
    required this.documents,
    required this.http,
  });

  final ScopedFileSystem fs;
  final String tmpDir;
  final DocumentService documents;
  final http_pkg.Client http;
}

/// A self-contained model tool with its JSON schema and handler.
abstract class Tool {
  Map<String, dynamic> definition();
  Future<ToolResult> execute(Map<String, dynamic> args);
}
