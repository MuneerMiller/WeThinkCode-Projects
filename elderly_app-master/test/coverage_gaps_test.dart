// Copyright (c) 2026 Mogamat Muneer Miller. All rights reserved.
// Part of the Elderly Care app. Source-available for viewing only;
// copying or reuse without written permission is prohibited. See LICENSE.

// Unit tests for the pure-Dart corners the feature tests don't reach: the
// fromJson factories, ClockTime helpers, the hospital/location maths, and the
// longer branches of the doctor summary.
import 'package:elderly_app/data/app_store.dart';
import 'package:elderly_app/data/models.dart';
import 'package:elderly_app/data/summary.dart';
import 'package:elderly_app/l10n/l10n.dart';
import 'package:elderly_app/security/crypto.dart';
import 'package:elderly_app/services/location_service.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/testing.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  group('Model JSON round-trips', () {
    test('HealthDocument survives toJson/fromJson', () {
      final doc = HealthDocument(
        id: 7,
        name: 'Blood test',
        imageBase64: 'aGVsbG8=', // "hello"
        addedAt: DateTime(2026, 3, 9, 8, 30),
      );
      final back = HealthDocument.fromJson(doc.toJson());
      expect(back.id, 7);
      expect(back.name, 'Blood test');
      expect(back.imageBase64, 'aGVsbG8=');
      expect(back.addedAt, DateTime(2026, 3, 9, 8, 30));
      expect(back.bytes, [104, 101, 108, 108, 111]); // decoded "hello"
    });

    test('HealthDocument.fromJson tolerates missing name and image', () {
      final back = HealthDocument.fromJson({
        'id': 1,
        'addedAt': '2026-01-01T00:00:00.000',
      });
      expect(back.name, '');
      expect(back.imageBase64, '');
    });

    test('TrackerEntry survives toJson/fromJson for every type', () {
      for (final e in [
        TrackerEntry(
          id: 1,
          type: TrackerType.bloodPressure,
          at: DateTime(2026, 2, 1, 7),
          values: {'systolic': 128, 'diastolic': 82, 'pulse': 70},
          notes: 'am',
        ),
        TrackerEntry(
          id: 2,
          type: TrackerType.bloodSugar,
          at: DateTime(2026, 2, 2, 7),
          values: {'glucose': 95},
        ),
        TrackerEntry(
          id: 3,
          type: TrackerType.weight,
          at: DateTime(2026, 2, 3, 7),
          values: {'weight': 68.5},
        ),
        TrackerEntry(
          id: 4,
          type: TrackerType.sleep,
          at: DateTime(2026, 2, 4, 7),
          values: {'hours': 7, 'minutes': 30},
        ),
      ]) {
        final back = TrackerEntry.fromJson(e.toJson());
        expect(back.id, e.id);
        expect(back.type, e.type);
        expect(back.at, e.at);
        expect(back.values, e.values);
        expect(back.notes, e.notes);
      }
    });

    test('TrackerEntry.display and chartValue per type', () {
      TrackerEntry e(TrackerType t, Map<String, num> v) =>
          TrackerEntry(id: 1, type: t, at: DateTime(2026), values: v);
      // Fractional weight keeps one decimal; whole weight is trimmed.
      expect(e(TrackerType.weight, {'weight': 68.5}).display, '68.5 kg');
      expect(e(TrackerType.weight, {'weight': 70}).display, '70 kg');
      expect(e(TrackerType.weight, {'weight': 68.5}).chartValue, 68.5);
      expect(
        e(TrackerType.bloodPressure, {
          'systolic': 120,
          'diastolic': 80,
          'pulse': 66,
        }).display,
        '120/80 mmHg · 66 bpm',
      );
      expect(e(TrackerType.bloodSugar, {'glucose': 95}).display, '95 mg/dL');
      expect(e(TrackerType.sleep, {'hours': 7, 'minutes': 30}).chartValue, 7.5);
    });
  });

  group('ClockTime', () {
    test('parse, key and on()', () {
      final t = ClockTime.parse('08:05');
      expect(t.hour, 8);
      expect(t.minute, 5);
      expect(t.key, '08:05');
      expect(t.on(DateTime(2026, 3, 9)), DateTime(2026, 3, 9, 8, 5));
    });

    test('fromTimeOfDay and timeOfDay round-trip', () {
      const tod = TimeOfDay(hour: 21, minute: 15);
      final t = ClockTime.fromTimeOfDay(tod);
      expect(t.hour, 21);
      expect(t.minute, 15);
      expect(t.timeOfDay, tod);
    });

    test('equality, hashCode and ordering', () {
      expect(const ClockTime(8, 0), const ClockTime(8, 0));
      expect(const ClockTime(8, 0).hashCode, const ClockTime(8, 0).hashCode);
      expect(const ClockTime(8, 0) == const ClockTime(8, 1), isFalse);
      // Usable as a set/map key (exercises hashCode + ==).
      final set = <ClockTime>{}
        ..add(const ClockTime(8, 0))
        ..add(const ClockTime(8, 0));
      expect(set.length, 1);
      final sorted = [const ClockTime(20, 0), const ClockTime(8, 0)]..sort();
      expect(sorted.first, const ClockTime(8, 0));
      expect(const ClockTime(8, 0).toString(), '08:00');
    });
  });

  group('Geo and hospital search', () {
    test('distanceTo is ~0 for the same point and grows with separation', () {
      const a = GeoPoint(-33.9249, 18.4241); // Cape Town
      expect(a.distanceTo(a), closeTo(0, 0.001));
      const b = GeoPoint(-33.9411, 18.4654); // Observatory, a few km away
      final d = a.distanceTo(b);
      expect(d, greaterThan(1));
      expect(d, lessThan(10));
    });

    test(
      'HospitalService.parse maps tags, builds address, sorts by distance',
      () {
        const here = GeoPoint(-33.9249, 18.4241);
        final json = {
          'elements': [
            {
              'type': 'node',
              'lat': -33.95,
              'lon': 18.47, // farther
              'tags': {
                'name': 'Far Clinic',
                'amenity': 'clinic',
                'contact:phone': '+27 21 000 0000',
              },
            },
            {
              'type': 'way',
              'center': {'lat': -33.926, 'lon': 18.425}, // nearer, uses center
              'tags': {
                'name': 'Near Hospital',
                'amenity': 'hospital',
                'phone': '+27 21 111 1111',
                'addr:housenumber': '1',
                'addr:street': 'Main Road',
                'addr:suburb': 'Gardens',
              },
            },
            {
              // no name -> skipped
              'type': 'node',
              'lat': -33.9,
              'lon': 18.4,
              'tags': {'amenity': 'hospital'},
            },
            {
              // no coordinates -> skipped
              'type': 'node',
              'tags': {'name': 'Ghost', 'amenity': 'clinic'},
            },
          ],
        };
        final list = HospitalService.parse(json, here);
        expect(list.map((h) => h.name), ['Near Hospital', 'Far Clinic']);
        final near = list.first;
        expect(near.phone, '+27 21 111 1111');
        expect(near.address, '1 Main Road, Gardens');
        expect(near.distanceKm, lessThan(list[1].distanceKm));
        // contact:phone is used when phone is absent; no address tags -> null.
        expect(list[1].phone, '+27 21 000 0000');
        expect(list[1].address, isNull);
      },
    );

    test('parse of empty / missing elements is an empty list', () {
      const here = GeoPoint(0, 0);
      expect(HospitalService.parse({}, here), isEmpty);
      expect(HospitalService.parse({'elements': []}, here), isEmpty);
    });

    test(
      'near() posts the Overpass query and returns parsed hospitals',
      () async {
        String? sentBody;
        final client = MockClient((req) async {
          sentBody = req.bodyFields['data'];
          return http.Response(
            '{"elements":[{"type":"node","lat":-33.93,"lon":18.43,'
            '"tags":{"name":"Clinic A","amenity":"clinic"}}]}',
            200,
          );
        });
        final service = HospitalService(client: client);
        final list = await service.near(
          const GeoPoint(-33.9249, 18.4241),
          radiusMeters: 5000,
        );
        expect(list.single.name, 'Clinic A');
        expect(sentBody, contains('around:5000'));
        expect(sentBody, contains('amenity"="hospital"'));
      },
    );

    test('near() throws when Overpass returns a non-200', () async {
      final client = MockClient((req) async => http.Response('busy', 429));
      final service = HospitalService(client: client);
      expect(
        () => service.near(const GeoPoint(0, 0)),
        throwsA(isA<Exception>()),
      );
    });
  });

  group('LocationException', () {
    final en = lookupAppLocalizations(const Locale('en'));
    test('each problem has a distinct, non-empty message', () {
      final messages = {
        for (final p in LocationProblem.values)
          LocationException(p).message(en),
      };
      expect(messages.length, LocationProblem.values.length);
      for (final m in messages) {
        expect(m.trim(), isNotEmpty);
      }
      expect(
        const LocationException(LocationProblem.noPermission).toString(),
        contains('noPermission'),
      );
    });
  });

  group('healthSummary long branches', () {
    test(
      'caps readings at 10 with an "earlier" note and lists appointments',
      () async {
        TestWidgetsFlutterBinding.ensureInitialized();
        SharedPreferences.setMockInitialValues({});
        final store = await AppStore.load(keys: MemoryKeyStore());
        final now = DateTime(2026, 3, 20, 12);
        await store.saveProfile(UserProfile(name: 'Margaret'));
        // 11 recent blood-pressure readings (within the 30-day window).
        for (var i = 0; i < 11; i++) {
          await store.saveTrackerEntry(
            TrackerEntry(
              id: 100 + i,
              type: TrackerType.bloodPressure,
              at: DateTime(2026, 3, 1 + i, 8),
              values: {'systolic': 120 + i, 'diastolic': 80, 'pulse': 70},
            ),
          );
        }
        await store.saveAppointment(
          Appointment(
            id: 5,
            doctor: 'Dr. Naidoo',
            specialty: 'Cardiologist',
            dateTime: DateTime(2026, 3, 25, 10),
          ),
        );
        final text = healthSummary(store, now);
        expect(text, contains('BLOOD PRESSURE (11 readings)'));
        expect(text, contains('…and 1 earlier'));
        expect(text, contains('UPCOMING APPOINTMENTS'));
        expect(text, contains('Dr. Naidoo (Cardiologist)'));
      },
    );
  });
}
