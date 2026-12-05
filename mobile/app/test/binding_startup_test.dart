import 'package:duman_messenger/identity/identity_android_runtime.dart';
import 'package:duman_messenger/identity/identity_channel.dart';
import 'package:duman_messenger/identity/identity_key_material.dart';
import 'package:duman_messenger/identity/identity_runtime_controller.dart';
import 'package:duman_messenger/identity/identity_service.dart';
import 'package:duman_messenger/identity/key_binding.dart';
import 'package:duman_messenger/identity/key_binding_store.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'identity_fake_platform.dart';

/// Regression tests for the case the handset actually reported: an identity that
/// already exists, with its key material, and no `bindings` slot on disk.
///
/// The previous milestone could not distinguish that from "no identity", "no keys" or
/// "the channel does not implement this", because all four returned `null` from a
/// method whose only trace was an in-memory string. Each branch now has a name.
void main() {
  late FakeIdentityPlatform platform;

  setUp(() {
    platform = FakeIdentityPlatform();
    platform.install();
  });

  tearDown(() {
    platform.uninstall();
  });

  Future<G2dAndroidIdentityRuntime> assemble() =>
      G2dAndroidIdentityRuntime.initialize(channel: G2dIdentityChannel());

  /// Models a device that has been running an earlier build: the identity record and
  /// its key material are stored, and the bindings slot has never been written.
  Future<G2dAndroidIdentityRuntime> existingInstall() async {
    final runtime = await assemble();
    final created = await runtime.createIdentity();
    expect(created.isSuccess, isTrue, reason: 'fixture: the identity must exist');
    expect(platform.storedBindings, isNotNull,
        reason: 'fixture: creation issues a binding');
    platform.storedBindings = null; // the state the handset reported
    runtime.lastKeyBinding = null;
    return runtime;
  }

  test('startup issues the binding for an identity that predates the slot', () async {
    final runtime = await existingInstall();
    final int before = platform.bindingSaveCount;

    final G2dKeyBinding? binding = await runtime.ensureKeyBinding();

    expect(binding, isNotNull, reason: 'an existing identity must get a binding');
    expect(runtime.lastKeyBindingOutcome, G2dKeyBindingInitOutcome.bound);
    expect(runtime.lastKeyBindingError, isNull);
    expect(platform.storedBindings, isNotNull);
    expect(platform.bindingSaveCount, before + 1);

    final G2dIdentityKeyMaterial? material = await runtime.keyMaterialStore.load();
    expect(material, isNotNull);
    expect(await binding!.verify(expectedEd25519PublicKey: material!.ed25519PublicKey),
        G2dBindingVerdict.valid);
    expect(binding.x25519PublicKey, material.x25519PublicKey);
  });

  test('a second startup re-verifies instead of re-issuing', () async {
    final runtime = await existingInstall();
    await runtime.ensureKeyBinding();
    final int afterFirst = platform.bindingSaveCount;

    await runtime.ensureKeyBinding();

    expect(runtime.lastKeyBindingOutcome, G2dKeyBindingInitOutcome.bound);
    expect(platform.bindingSaveCount, afterFirst);
  });

  test('an active identity with no key material is named, not silently skipped',
      () async {
    final runtime = await existingInstall();
    platform.storedKeyMaterial = null;
    final int before = platform.bindingSaveCount;

    final G2dKeyBinding? binding = await runtime.ensureKeyBinding();

    expect(binding, isNull);
    expect(runtime.lastKeyBindingOutcome, G2dKeyBindingInitOutcome.noKeyMaterial);
    expect(runtime.lastKeyBindingStage, 'key material');
    expect(runtime.lastKeyBindingError, isNotNull);
    expect(platform.bindingSaveCount, before, reason: 'nothing may be signed or written');
    expect(platform.storedBindings, isNull);
  });

  test('no identity at all is its own outcome, not a failure', () async {
    final runtime = await assemble();

    expect(await runtime.ensureKeyBinding(), isNull);
    expect(runtime.lastKeyBindingOutcome, G2dKeyBindingInitOutcome.noActiveIdentity);
    expect(platform.bindingSaveCount, 0);
    expect(platform.storedBindings, isNull);
  });

  test('a damaged binding slot is a refusal, and is not overwritten', () async {
    final runtime = await existingInstall();
    const String damaged = '{"version":1,"binding":"not-a-binding"}';
    platform.storedBindings = damaged;
    final int before = platform.bindingSaveCount;

    // The store's contract is a type: whatever part of the document failed — the JSON
    // envelope, the version, the encoding, or the binding's own strict decoder — what
    // comes back is one `G2dIdentityBindingException`. The sentence inside it is prose
    // for a human and is deliberately not asserted here, so rewording it can never turn
    // a corruption test red.
    await expectLater(
      G2dKeystoreKeyBindingStore(channel: G2dIdentityChannel()).load(),
      throwsA(isA<G2dIdentityBindingException>()),
    );

    expect(await runtime.ensureKeyBinding(), isNull);

    // The slot answered — it read fine and held something that is not a binding. That is
    // a refusal to trust the contents, not an unreadable store, and the two are kept
    // apart so a caller can tell "the Keystore is gone" from "these bytes are wrong".
    expect(runtime.lastKeyBindingOutcome, G2dKeyBindingInitOutcome.refused);
    expect(runtime.lastKeyBindingStage, 'bindings slot');
    expect(runtime.lastKeyBindingError, isNotNull);
    expect(platform.bindingSaveCount, before, reason: 'nothing may be written over it');
    expect(platform.storedBindings, damaged);
  });

  test('the startup sequence in main reaches the binding step', () async {
    // The state main meets on a second launch: an identity and its key material are
    // already stored. The previous version of this test forgot the fixture entirely and
    // therefore asserted against an installation that had no identity at all.
    final G2dAndroidIdentityRuntime fixture = await existingInstall();
    expect(await fixture.keyMaterialStore.load(), isNotNull);

    // Exactly what main.dart does after the first frame, in the same order.
    final controller = G2dIdentityRuntimeController(
      supportedPlatform: true,
      runtimeFactory: () => G2dAndroidIdentityRuntime.initialize(
        channel: G2dIdentityChannel(),
      ),
    );
    await controller.ensureInitialized();
    expect(controller.status, G2dIdentityRuntimeStatus.ready);
    await controller.reload();
    expect(controller.snapshot, isA<G2dIdentityActive>());

    final G2dKeyBinding? binding = await controller.ensureKeyBinding();

    expect(binding, isNotNull);
    expect(controller.lastBindingOutcome, G2dKeyBindingInitOutcome.bound);
    expect(controller.lastBindingError, isNull);
    expect(platform.storedBindings, isNotNull);
    expect(controller.snapshot, isA<G2dIdentityActive>(),
        reason: 'issuing a binding must not disturb the identity');
  });

  test('a failing identity read does not stop the binding step from reporting',
      () async {
    final G2dAndroidIdentityRuntime fixture = await existingInstall();
    expect(await fixture.keyMaterialStore.load(), isNotNull);
    // The record can no longer be read: encrypted data, unusable wrapping key.
    platform.persistentLoadFailure = PlatformException(
      code: 'auth_failed',
      message: 'simulated authentication failure',
    );

    final controller = G2dIdentityRuntimeController(
      supportedPlatform: true,
      runtimeFactory: () => G2dAndroidIdentityRuntime.initialize(
        channel: G2dIdentityChannel(),
      ),
    );
    await controller.ensureInitialized();
    // main guards the read and discards whatever it throws; the read here reports a
    // corrupt snapshot rather than throwing, which is the state a device reaches when
    // its wrapping key is gone. Either way the binding step must still run.
    Object? readError;
    try {
      await controller.reload();
    } catch (error) {
      readError = error;
    }
    expect(
      readError != null || controller.snapshot is G2dIdentityCorrupt,
      isTrue,
      reason: 'fixture: the identity must not read as healthy',
    );
    expect(controller.snapshot, isNot(isA<G2dIdentityActive>()));

    expect(await controller.ensureKeyBinding(), isNull);
    expect(controller.lastBindingOutcome, G2dKeyBindingInitOutcome.storeUnavailable,
        reason: 'the binding step ran and said which step failed');
    expect(controller.lastBindingError, isNotNull);
    // Nothing was written over records this runtime could not read.
    expect(platform.bindingSaveCount, 1, reason: 'only the creation write happened');
  });
}
