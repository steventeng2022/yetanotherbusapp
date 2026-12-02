import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:geolocator/geolocator.dart';
import 'package:taiwanbus_flutter/core/user_location.dart';

class _HangingCurrentPosition extends GeolocatorPlatform {
  _HangingCurrentPosition(this.lastKnown, {this.serviceEnabled = true});

  final Position? lastKnown;
  final bool serviceEnabled;

  @override
  Future<bool> isLocationServiceEnabled() async => serviceEnabled;

  @override
  Future<LocationPermission> checkPermission() async =>
      LocationPermission.whileInUse;

  @override
  Future<Position?> getLastKnownPosition({
    bool forceLocationManager = false,
  }) async => lastKnown;

  @override
  Future<Position> getCurrentPosition({LocationSettings? locationSettings}) =>
      Completer<Position>().future;
}

class _DeniedPosition extends _HangingCurrentPosition {
  _DeniedPosition(this.permission) : super(null);

  final LocationPermission permission;

  @override
  Future<LocationPermission> checkPermission() async => permission;

  @override
  Future<LocationPermission> requestPermission() async => permission;

  @override
  Future<Position> getCurrentPosition({LocationSettings? locationSettings}) {
    throw StateError('Must not request a position without permission');
  }
}

/// Browser first visit: permission reads as `denied` (prompt) and
/// `requestPermission()` would block on a fix, so it must not be called.
class _WebPrompt extends _HangingCurrentPosition {
  _WebPrompt(
    this.result, {
    this.afterwards = LocationPermission.denied,
    this.before = LocationPermission.denied,
  }) : super(null);

  /// What `checkPermission()` reports while the prompt is unanswered.
  final LocationPermission before;

  final Future<Position> Function() result;

  /// What `checkPermission()` reports once the prompt has been answered.
  final LocationPermission afterwards;
  bool answered = false;
  LocationSettings? settings;

  @override
  Future<LocationPermission> checkPermission() async =>
      answered ? afterwards : before;

  @override
  Future<LocationPermission> requestPermission() =>
      throw StateError('Web must not call requestPermission');

  @override
  Future<Position> getCurrentPosition({LocationSettings? locationSettings}) {
    settings = locationSettings;
    return result();
  }
}

Position _position() => Position(
  latitude: 25.033,
  longitude: 121.5654,
  timestamp: DateTime(2026, 9, 21),
  altitude: 0,
  altitudeAccuracy: 0,
  accuracy: 20,
  heading: 0,
  headingAccuracy: 0,
  speed: 0,
  speedAccuracy: 0,
);

void main() {
  for (final permission in [
    LocationPermission.denied,
    LocationPermission.deniedForever,
  ]) {
    test('reports $permission as a permission failure', () async {
      final original = GeolocatorPlatform.instance;
      GeolocatorPlatform.instance = _DeniedPosition(permission);
      addTearDown(() => GeolocatorPlatform.instance = original);

      await expectLater(
        resolveUserPosition(),
        throwsA(
          isA<LocationFailure>()
              .having(
                (error) => error.permissionDenied,
                'permissionDenied',
                true,
              )
              .having(
                (error) => error.deniedForever,
                'deniedForever',
                permission == LocationPermission.deniedForever,
              ),
        ),
      );
    });
  }

  test('reports when the device location service is switched off', () async {
    final original = GeolocatorPlatform.instance;
    GeolocatorPlatform.instance = _HangingCurrentPosition(
      null,
      serviceEnabled: false,
    );
    addTearDown(() => GeolocatorPlatform.instance = original);

    await expectLater(
      resolveUserPosition(),
      throwsA(
        isA<LocationFailure>()
            .having((failure) => failure.message, 'message', '定位服務尚未開啟。')
            .having(
              (failure) => failure.serviceDisabled,
              'serviceDisabled',
              isTrue,
            ),
      ),
    );
  });

  test('a hanging current fix falls back to the last known position', () async {
    final original = GeolocatorPlatform.instance;
    final lastKnown = _position();
    GeolocatorPlatform.instance = _HangingCurrentPosition(lastKnown);
    addTearDown(() => GeolocatorPlatform.instance = original);

    final position = await resolveUserPosition(
      timeLimit: const Duration(milliseconds: 10),
    );

    expect(position, same(lastKnown));
  });

  test(
    'a hanging current fix fails after the limit without a fallback',
    () async {
      final original = GeolocatorPlatform.instance;
      GeolocatorPlatform.instance = _HangingCurrentPosition(null);
      addTearDown(() => GeolocatorPlatform.instance = original);

      await expectLater(
        resolveUserPosition(timeLimit: const Duration(milliseconds: 10)),
        throwsA(
          isA<LocationFailure>().having(
            (failure) => failure.message,
            'message',
            '目前無法取得定位，請稍後再試。',
          ),
        ),
      );
    },
  );

  group('web first visit', () {
    test('asks the browser directly with a unit-corrected timeout', () async {
      final original = GeolocatorPlatform.instance;
      final fix = _position();
      final platform = _WebPrompt(() async => fix);
      GeolocatorPlatform.instance = platform;
      addTearDown(() => GeolocatorPlatform.instance = original);

      final position = await resolveUserPosition(
        webOverride: true,
        timeLimit: const Duration(seconds: 6),
      );

      expect(position, same(fix));
      // geolocator_web 4.1.3 forwards `inMicroseconds` as browser milliseconds,
      // so 6000 microseconds is the 6000 ms the browser must enforce.
      expect(platform.settings?.timeLimit?.inMicroseconds, 6000);
    });

    test('the adapter is only valid for the pinned plugin version', () {
      final lock = File('pubspec.lock').readAsStringSync();
      final match = RegExp(
        r'geolocator_web:\n(?:.*\n)*?\s+version: "([^"]+)"',
      ).firstMatch(lock);
      expect(
        match?.group(1),
        '4.1.3',
        reason:
            'geolocator_web changed: re-check how it converts timeLimit for '
            'the browser, then update webBrowserTimeout and this pin.',
      );
    });

    for (final (name, state) in [
      ('a pending prompt', LocationPermission.denied),
      ('an unreadable permission state', LocationPermission.unableToDetermine),
    ]) {
      test('$name is never timed out on the Dart side', () async {
        final original = GeolocatorPlatform.instance;
        final fix = Completer<Position>();
        GeolocatorPlatform.instance = _WebPrompt(
          () => fix.future,
          before: state,
        );
        addTearDown(() => GeolocatorPlatform.instance = original);

        var settled = false;
        final result = resolveUserPosition(
          webOverride: true,
          timeLimit: const Duration(milliseconds: 20),
          webBackstopSlack: const Duration(milliseconds: 20),
        ).whenComplete(() => settled = true);
        await Future<void>.delayed(const Duration(milliseconds: 150));
        expect(settled, isFalse, reason: 'the user may still be answering');

        fix.complete(_position());
        expect(await result, isA<Position>());
      });
    }

    test('an already-granted stalled fix ends shortly after the limit', () async {
      final original = GeolocatorPlatform.instance;
      GeolocatorPlatform.instance = _HangingCurrentPosition(null);
      addTearDown(() => GeolocatorPlatform.instance = original);

      final clock = Stopwatch()..start();
      await expectLater(
        resolveUserPosition(
          webOverride: true,
          timeLimit: const Duration(milliseconds: 20),
          webBackstopSlack: const Duration(milliseconds: 20),
        ),
        throwsA(
          isA<LocationFailure>().having(
            (f) => f.permissionDenied,
            'permissionDenied',
            false,
          ),
        ),
      );
      expect(clock.elapsed, lessThan(const Duration(seconds: 2)));
    });

    test('a browser timeout is a failed fix, not a permission refusal', () async {
      final original = GeolocatorPlatform.instance;
      GeolocatorPlatform.instance = _WebPrompt(
        () => throw TimeoutException('no fix'),
      );
      addTearDown(() => GeolocatorPlatform.instance = original);

      await expectLater(
        resolveUserPosition(webOverride: true),
        throwsA(
          isA<LocationFailure>()
              .having((f) => f.permissionDenied, 'permissionDenied', false)
              .having((f) => f.message, 'message', '目前無法取得定位，請稍後再試。'),
        ),
      );
    });

    for (final (after, forever) in [
      (LocationPermission.deniedForever, true),
      (LocationPermission.denied, false),
    ]) {
      test('a refused prompt reports the settled state ($after)', () async {
        final original = GeolocatorPlatform.instance;
        late _WebPrompt platform;
        platform = _WebPrompt(() {
          platform.answered = true;
          throw const PermissionDeniedException('denied');
        }, afterwards: after);
        GeolocatorPlatform.instance = platform;
        addTearDown(() => GeolocatorPlatform.instance = original);

        await expectLater(
          resolveUserPosition(webOverride: true),
          throwsA(
            isA<LocationFailure>()
                .having((f) => f.permissionDenied, 'permissionDenied', true)
                .having((f) => f.deniedForever, 'deniedForever', forever),
          ),
        );
      });
    }
  });
}
