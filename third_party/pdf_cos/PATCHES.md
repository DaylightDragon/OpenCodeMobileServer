# Local patch: pdf_cos 16.5.2

Vendored from pub.dev `pdf_cos` 16.5.2 (Apache-2.0, see `LICENSE`) and wired in
via `dependency_overrides` in the root `pubspec.yaml`.

Patch: decompressed stream size limit (`maxPdfStreamBytes`, 32 MiB).

- `lib/src/stream_limits.dart` defines the shared cap.
- `lib/src/filters/zlib_inflate_io.dart` and `zlib_inflate_web.dart` enforce it
  for FlateDecode/zlib inflate before unbounded output can accumulate.
- `lib/src/filters/lzw.dart` and `run_length.dart` enforce it for LZWDecode
  and RunLengthDecode.

Upstream issue: FlateDecode called `ZLibDecoder` without `maxOutputSize`, so a
small PDF stream could expand to gigabytes inside the extraction isolate before
its 30 s timeout and cause OOM.
