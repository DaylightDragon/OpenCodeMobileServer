/// Maximum decoded bytes for one PDF stream filter (Flate/LZW/RunLength).
///
/// Input documents are capped at 64 MiB by the app, but deflate can expand
/// hundreds of times; this bounds the allocation of any single stream.
const int maxPdfStreamBytes = 32 * 1024 * 1024;
