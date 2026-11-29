import 'dart:convert';

import 'package:cestovni/db/app_database.dart';
import 'package:cestovni/db/repositories/fill_ups_repository.dart';
import 'package:cestovni/db/repositories/outbox_repository.dart';
import 'package:cestovni/db/repositories/vehicles_repository.dart';
import 'package:cestovni/sync/outbox_flush_worker.dart';
import 'package:cestovni/sync/sync_client.dart';
import 'package:drift/drift.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

import '../db/_harness.dart';

/// Worker-level tests for the M3 outbox flush (CES-44 gate slice).
///
/// We use `http`'s `MockClient` to assert request shape (path,
/// payload, headers, batch size) and to script success / failure
/// responses without spinning up the dev sync stub.
void main() {
  group('OutboxFlushWorker (CES-44 gate slice)', () {
    test('drains an applied insert: deletes outbox row, sends bearer + '
        'snake_case payload to /api/v1/mutations', () async {
      final db = openInMemoryDb();
      addTearDown(db.close);
      final vehicles = VehiclesRepository(db);
      final outbox = OutboxRepository(db);
      final repo = FillUpsRepository(db, outbox: outbox);

      final vehicleId = await vehicles.create(
        const VehicleDraft(name: 'A', fuelType: VehicleFuelType.gasoline),
      );
      final fillUpId = await repo.create(
        FillUpDraft(
          vehicleId: vehicleId,
          filledAt: DateTime.utc(2026, 5, 29, 10),
          odometerM: 120_000_000,
          volumeUL: 42_000_000,
          totalPriceCents: 5_912,
          currencyCode: 'EUR',
          isFull: true,
        ),
      );
      await _dropVehicleOutbox(db);

      late Map<String, String> capturedHeaders;
      late Map<String, dynamic> capturedBody;
      final mock = MockClient((req) async {
        expect(req.method, 'POST');
        expect(req.url.path, '/api/v1/mutations');
        capturedHeaders = req.headers;
        capturedBody = jsonDecode(req.body) as Map<String, dynamic>;
        final mutationId = (capturedBody['mutations'] as List).first
            ['mutation_id'] as String;
        return http.Response(
          jsonEncode({
            'results': [
              {
                'mutation_id': mutationId,
                'row_id': fillUpId,
                'row_version': 1,
                'server_updated_at': '2026-05-29T10:00:00Z',
                'status': 'applied',
              }
            ],
          }),
          200,
          headers: {'content-type': 'application/json'},
        );
      });

      final client = SyncClient(
        baseUrl: 'http://127.0.0.1:8787',
        bearerToken: 'dev-cestovni-token',
        httpClient: mock,
      );
      addTearDown(client.close);
      final worker = OutboxFlushWorker(outbox: outbox, client: client);

      final report = await worker.flushOnce();

      expect(report.sent, 1);
      expect(report.accepted, 1);
      expect(report.duplicates, 0);
      expect(report.rejected, 0);
      expect(report.retriable, 0);

      expect(capturedHeaders['authorization'], 'Bearer dev-cestovni-token');
      expect(capturedHeaders['content-type'],
          contains('application/json'));

      final mutations = capturedBody['mutations'] as List;
      expect(mutations, hasLength(1));
      final m = mutations.first as Map<String, dynamic>;
      expect(m['table'], 'fill_ups');
      expect(m['op'], 'insert');
      expect(m['row_id'], fillUpId);
      final payload = m['payload'] as Map<String, dynamic>;
      expect(payload['odometer_m'], 120_000_000);
      expect(payload['volume_uL'], 42_000_000);
      expect(payload['currency_code'], 'EUR');

      final remaining = await db.select(db.outbox).get();
      expect(remaining, isEmpty,
          reason: 'applied result must delete the outbox row');
    });

    test('duplicate result also deletes the outbox row '
        '(idempotent retry contract)', () async {
      final db = openInMemoryDb();
      addTearDown(db.close);
      final vehicles = VehiclesRepository(db);
      final outbox = OutboxRepository(db);
      final repo = FillUpsRepository(db, outbox: outbox);
      final vehicleId = await vehicles.create(
        const VehicleDraft(name: 'A', fuelType: VehicleFuelType.gasoline),
      );
      await repo.create(
        FillUpDraft(
          vehicleId: vehicleId,
          filledAt: DateTime.utc(2026, 5, 1),
          odometerM: 1_000_000,
          volumeUL: 30_000_000,
          totalPriceCents: 5_000,
          currencyCode: 'EUR',
          isFull: true,
        ),
      );
      await _dropVehicleOutbox(db);

      final mock = MockClient((req) async {
        final body = jsonDecode(req.body) as Map<String, dynamic>;
        final mutationId =
            (body['mutations'] as List).first['mutation_id'] as String;
        return http.Response(
          jsonEncode({
            'results': [
              {
                'mutation_id': mutationId,
                'row_id': 'x',
                'row_version': 1,
                'server_updated_at': '2026-05-29T10:00:00Z',
                'status': 'duplicate',
              }
            ],
          }),
          200,
        );
      });
      final client = SyncClient(
        baseUrl: 'http://127.0.0.1:8787',
        bearerToken: 't',
        httpClient: mock,
      );
      addTearDown(client.close);

      final report = await OutboxFlushWorker(outbox: outbox, client: client)
          .flushOnce();
      expect(report.duplicates, 1);
      expect(await db.select(db.outbox).get(), isEmpty);
    });

    test('5xx leaves the row queued and increments attempts', () async {
      final db = openInMemoryDb();
      addTearDown(db.close);
      final vehicles = VehiclesRepository(db);
      final outbox = OutboxRepository(db);
      final repo = FillUpsRepository(db, outbox: outbox);
      final vehicleId = await vehicles.create(
        const VehicleDraft(name: 'A', fuelType: VehicleFuelType.gasoline),
      );
      await repo.create(
        FillUpDraft(
          vehicleId: vehicleId,
          filledAt: DateTime.utc(2026, 5, 1),
          odometerM: 1_000_000,
          volumeUL: 30_000_000,
          totalPriceCents: 5_000,
          currencyCode: 'EUR',
          isFull: true,
        ),
      );
      await _dropVehicleOutbox(db);

      final mock = MockClient(
        (req) async => http.Response('upstream', 503),
      );
      final client = SyncClient(
        baseUrl: 'http://127.0.0.1:8787',
        bearerToken: 't',
        httpClient: mock,
      );
      addTearDown(client.close);

      final report = await OutboxFlushWorker(outbox: outbox, client: client)
          .flushOnce();
      expect(report.retriable, 1);
      expect(report.lastError, contains('503'));

      final rows = await db.select(db.outbox).get();
      expect(rows, hasLength(1));
      expect(rows.single.attempts, 1);
      expect(rows.single.lastError, contains('503'));
    });

    test('flushOnce on empty outbox is a no-op and never calls HTTP',
        () async {
      final db = openInMemoryDb();
      addTearDown(db.close);
      final outbox = OutboxRepository(db);
      var calls = 0;
      final mock = MockClient((req) async {
        calls += 1;
        return http.Response('{}', 200);
      });
      final client = SyncClient(
        baseUrl: 'http://127.0.0.1:8787',
        bearerToken: 't',
        httpClient: mock,
      );
      addTearDown(client.close);

      final report = await OutboxFlushWorker(outbox: outbox, client: client)
          .flushOnce();
      expect(report.sent, 0);
      expect(calls, 0);
    });
  });

  group('offline (CES-106)', () {
    test('transport failure x20 never dead-letters', () async {
      final db = openInMemoryDb();
      addTearDown(db.close);
      final outbox = OutboxRepository(db);
      await _seedOffline(db);
      final mock = MockClient((req) async {
        throw http.ClientException('offline');
      });
      final client = SyncClient(
        baseUrl: 'http://127.0.0.1:8787',
        bearerToken: 't',
        httpClient: mock,
      );
      addTearDown(client.close);
      final now = DateTime.utc(2026, 10, 20, 12);
      final worker = OutboxFlushWorker(
        outbox: outbox,
        client: client,
        clock: () => now,
        randomUnit: () => 0.5,
      );

      for (var i = 0; i < 20; i++) {
        final report = await worker.flushOnce();
        expect(report.deadLettered, 0);
        expect(report.retriable, 1);
      }

      final row = (await db.select(db.outbox).get()).single;
      expect(row.lastError, isNot(startsWith(outboxDeadLetterPrefix)));
      expect(row.attempts, 20);
      expect(await outbox.pendingBatch(), hasLength(1));
    });

    test('applied result after transport failures deletes the row', () async {
      final db = openInMemoryDb();
      addTearDown(db.close);
      final outbox = OutboxRepository(db);
      await _seedOffline(db);
      var calls = 0;
      final mock = MockClient((req) async {
        calls += 1;
        if (calls <= 20) {
          throw http.ClientException('offline');
        }
        final body = jsonDecode(req.body) as Map<String, dynamic>;
        final mutationId =
            (body['mutations'] as List).first['mutation_id'] as String;
        return http.Response(
          jsonEncode({
            'results': [
              {
                'mutation_id': mutationId,
                'row_id': '22222222-2222-4222-8222-222222222222',
                'row_version': 1,
                'server_updated_at': '2026-10-20T12:00:01Z',
                'status': 'applied',
              },
            ],
          }),
          200,
          headers: {'content-type': 'application/json'},
        );
      });
      final client = SyncClient(
        baseUrl: 'http://127.0.0.1:8787',
        bearerToken: 't',
        httpClient: mock,
      );
      addTearDown(client.close);
      final now = DateTime.utc(2026, 10, 20, 12);
      final worker = OutboxFlushWorker(
        outbox: outbox,
        client: client,
        clock: () => now,
        randomUnit: () => 0.5,
      );

      for (var i = 0; i < 20; i++) {
        final report = await worker.flushOnce();
        expect(report.deadLettered, 0);
        expect(report.retriable, 1);
      }
      expect(await outbox.pendingBatch(), hasLength(1));

      final recovered = await worker.flushOnce();
      expect(recovered.accepted, 1);
      expect(recovered.deadLettered, 0);
      expect(calls, 21);
      expect(await db.select(db.outbox).get(), isEmpty);
    });

    test(
      'refresh network failure x20 never dead-letters or pauses auth',
      () async {
        await _expectRefreshStaysPending(
          refresh: () async {
            throw const SyncHttpError(
              statusCode: 0,
              message: 'offline',
              retriable: true,
            );
          },
        );
        await _expectRefreshStaysPending(
          refresh: () async {
            throw Exception('offline');
          },
        );
      },
    );

    // dead_letter_test.dart does not cover this ceiling.
    test('six 503s still dead-letter on the sixth flush', () async {
      final db = openInMemoryDb();
      addTearDown(db.close);
      final outbox = OutboxRepository(db);
      await _seedOffline(db);
      final mock = MockClient((req) async => http.Response('upstream', 503));
      final client = SyncClient(
        baseUrl: 'http://127.0.0.1:8787',
        bearerToken: 't',
        httpClient: mock,
      );
      addTearDown(client.close);
      final now = DateTime.utc(2026, 10, 20, 12);
      final worker = OutboxFlushWorker(
        outbox: outbox,
        client: client,
        clock: () => now,
        randomUnit: () => 0.5,
      );

      for (var i = 0; i < 5; i++) {
        final report = await worker.flushOnce();
        expect(report.deadLettered, 0);
        expect(report.retriable, 1);
      }
      final sixth = await worker.flushOnce();
      expect(sixth.deadLettered, 1);
      final row = (await db.select(db.outbox).get()).single;
      expect(row.lastError, startsWith(outboxDeadLetterPrefix));
      expect(await outbox.pendingBatch(), isEmpty);
    });

    test('five 503s then ten transport failures stay pending; '
        'the next 503 dead-letters', () async {
      final db = openInMemoryDb();
      addTearDown(db.close);
      final outbox = OutboxRepository(db);
      await _seedOffline(db);
      var calls = 0;
      final mock = MockClient((req) async {
        calls += 1;
        if (calls <= 5 || calls == 16) {
          return http.Response('upstream', 503);
        }
        throw http.ClientException('offline');
      });
      final client = SyncClient(
        baseUrl: 'http://127.0.0.1:8787',
        bearerToken: 't',
        httpClient: mock,
      );
      addTearDown(client.close);
      final now = DateTime.utc(2026, 10, 20, 12);
      final worker = OutboxFlushWorker(
        outbox: outbox,
        client: client,
        clock: () => now,
        randomUnit: () => 0.5,
      );

      for (var i = 0; i < 15; i++) {
        final report = await worker.flushOnce();
        expect(report.deadLettered, 0, reason: 'flush ${i + 1}');
        expect(report.retriable, 1, reason: 'flush ${i + 1}');
      }
      expect(await outbox.pendingBatch(), hasLength(1));
      final before = (await db.select(db.outbox).get()).single;
      expect(before.lastError, isNot(startsWith(outboxDeadLetterPrefix)));

      final last = await worker.flushOnce();
      expect(last.deadLettered, 1);
      expect(calls, 16);
      final row = (await db.select(db.outbox).get()).single;
      expect(row.lastError, startsWith(outboxDeadLetterPrefix));
      expect(await outbox.pendingBatch(), isEmpty);
    });

    test('backoff holds after a transport failure', () async {
      final db = openInMemoryDb();
      addTearDown(db.close);
      final outbox = OutboxRepository(db);
      await _seedOffline(db);
      var calls = 0;
      final mock = MockClient((req) async {
        calls += 1;
        throw http.ClientException('offline');
      });
      final client = SyncClient(
        baseUrl: 'http://127.0.0.1:8787',
        bearerToken: 't',
        httpClient: mock,
      );
      addTearDown(client.close);
      var now = DateTime.utc(2026, 10, 20, 12);
      final worker = OutboxFlushWorker(
        outbox: outbox,
        client: client,
        clock: () => now,
        randomUnit: () => 0.5,
      );

      final first = await worker.flushOnce();
      expect(first.retriable, 1);
      expect(first.deadLettered, 0);
      expect(calls, 1);

      final held = await worker.flushOnce(manual: false);
      expect(calls, 1);
      expect(held.sent, 0);
      expect(held.lastError, contains('backoff until'));

      // randomUnit 0.5 is the exact 1s base. isBefore lets the call
      // through once the clock reaches that instant.
      now = now.add(const Duration(seconds: 1));
      final again = await worker.flushOnce(manual: false);
      expect(calls, 2);
      expect(again.retriable, 1);
      expect(again.deadLettered, 0);
    });
  });
}

Future<void> _dropVehicleOutbox(dynamic db) {
  return db.customStatement(
    'DELETE FROM outbox WHERE "table" = ?',
    ['vehicles'],
  );
}

Future<void> _seedOffline(AppDatabase db) {
  return db
      .into(db.outbox)
      .insert(
        OutboxCompanion.insert(
          mutationId: '11111111-1111-4111-8111-111111111111',
          table_: 'fill_ups',
          op: 'insert',
          rowId: '22222222-2222-4222-8222-222222222222',
          payloadJson: const Value(
            '{"id":"22222222-2222-4222-8222-222222222222"}',
          ),
          enqueuedAt: '2026-10-20T12:00:00.000Z',
        ),
      );
}

/// Twenty refresh failures that surface as `statusCode: 0`.
Future<void> _expectRefreshStaysPending({
  required Future<void> Function() refresh,
}) async {
  final db = openInMemoryDb();
  final outbox = OutboxRepository(db);
  final mock = MockClient((req) async => http.Response('no', 401));
  final client = SyncClient(
    baseUrl: 'http://127.0.0.1:8787',
    bearerToken: 't',
    httpClient: mock,
    refreshOnUnauthorized: refresh,
  );
  try {
    await _seedOffline(db);
    final now = DateTime.utc(2026, 10, 20, 12);
    final worker = OutboxFlushWorker(
      outbox: outbox,
      client: client,
      clock: () => now,
      randomUnit: () => 0.5,
    );

    for (var i = 0; i < 20; i++) {
      final report = await worker.flushOnce();
      expect(report.deadLettered, 0, reason: 'flush ${i + 1}');
      expect(report.retriable, 1, reason: 'flush ${i + 1}');
      expect(report.authPaused, isFalse);
      expect(worker.authPaused, isFalse);
    }

    final row = (await db.select(db.outbox).get()).single;
    expect(row.lastError, isNot(startsWith(outboxDeadLetterPrefix)));
    expect(row.attempts, 20);
    expect(await outbox.pendingBatch(), hasLength(1));
  } finally {
    client.close();
    await db.close();
  }
}
