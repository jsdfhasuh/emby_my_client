import 'dart:io';

/// Playback rejects loopback destinations. Some virtual adapters advertise
/// tentative IPv4 addresses, so use the first interface we can actually bind.
Future<T> bindFixtureServer<T>(
  Future<T> Function(InternetAddress, int) bind,
) async {
  final interfaces = await NetworkInterface.list(
    type: InternetAddressType.IPv4,
  );
  SocketException? lastError;
  for (final address in interfaces.expand((i) => i.addresses)) {
    if (address.isLoopback) continue;
    try {
      return await bind(address, 0);
    } on SocketException catch (error) {
      lastError = error;
    }
  }
  throw lastError ??
      const SocketException('No bindable IPv4 fixture interface');
}
