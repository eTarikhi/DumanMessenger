/// Prints a real, signed peer binding for manual import checks.
///
/// Run from `mobile/app`:
///
/// ```
/// dart run tool/peer_binding_fixture.dart      # fixture index 1
/// dart run tool/peer_binding_fixture.dart 7    # another peer
/// ```
///
/// The text it prints is produced by the production signer from a deterministic test
/// seed, so any machine prints the same bytes. It is not a device identity and it is not
/// copied from, or into, any device slot: paste it into the peer bindings screen and it
/// imports as verified-but-untrusted, exactly as a peer's own binding would.
library;

import 'dart:io';

import '../test/peer_binding_fixtures.dart';

Future<void> main(List<String> args) async {
  final int index = args.isEmpty ? 1 : (int.tryParse(args.first) ?? 1);
  final G2dPeerFixture fixture = await buildPeerFixture(index);
  final verdict = await fixture.binding.verify();

  stdout.writeln('fixture index : $index');
  stdout.writeln('generation    : ${fixture.generation}');
  stdout.writeln('identity fp   : ${fixture.identityFingerprint}');
  stdout.writeln('signature     : ${verdict.name}');
  stdout.writeln('bytes         : ${fixture.binding.toBytes().length}');
  stdout.writeln('');
  stdout.writeln(fixture.base64Url);
}
