/// Request headers for cover images.
///
/// Plain image requests carry Dart's default User-Agent, which the
/// mirrors' CDNs (and the DDoS-Guard in front of them) can refuse - the
/// page itself loads fine because those requests send a browser
/// User-Agent. Covers get the same browser identity, plus a Referer from
/// the image's own host (some mirrors only serve covers with one).
const _browserUserAgent =
    'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 '
    '(KHTML, like Gecko) Chrome/125.0 Safari/537.36';

Map<String, String> coverRequestHeaders(String? coverUrl, {String? referer}) {
  final headers = <String, String>{
    'User-Agent': _browserUserAgent,
    'Accept': 'image/avif,image/webp,image/apng,image/*,*/*;q=0.8',
  };
  final origin =
      coverUrl == null ? null : Uri.tryParse(coverUrl)?.origin;
  if (referer != null && referer.isNotEmpty) {
    headers['Referer'] = referer;
  } else if (origin != null && origin.startsWith('http')) {
    headers['Referer'] = '$origin/';
  }
  return headers;
}

/// Fixes the few shapes a scraped `src` can have that Flutter cannot
/// fetch: protocol-relative (`//host/x.jpg`) and empty values.
String? normalizeCoverUrl(String? src) {
  if (src == null) return null;
  final value = src.trim();
  if (value.isEmpty || value.startsWith('data:')) return null;
  if (value.startsWith('//')) return 'https:$value';
  return value;
}
