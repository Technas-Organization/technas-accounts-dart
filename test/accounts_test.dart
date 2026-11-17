// The SDK against a fake server that answers from the shared contract.
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:technas_accounts/technas_accounts.dart';
import 'package:test/test.dart';

final contract = jsonDecode(File('contract/accounts-contract.v1.json').readAsStringSync()) as Map<String, dynamic>;
final routes = {for (final r in contract['routes'] as List) '${r['method']} ${r['path']}': r as Map<String, dynamic>};
final uid = contract['user_id'] as String;
const secret = 'tps_test_pk_demo12345678.whsec_demo';

(TechnasAccounts, List<http.Request>) sdk({int? status, Object? body}) {
  final seen = <http.Request>[];
  final client = MockClient((request) async {
    seen.add(request);
    if (status != null) return http.Response(jsonEncode(body), status);
    final route = routes['${request.method} ${request.url.path}'];
    if (route == null) fail('not in the contract: ${request.method} ${request.url.path}');
    if (route['request'] != null) expect(jsonDecode(request.body), route['request'], reason: route['name'] as String);
    if (route['query'] != null) expect(request.url.queryParameters, route['query'], reason: route['name'] as String);
    return http.Response(jsonEncode(route['response']), route['status'] as int,
        headers: {'content-type': 'application/json; charset=utf-8'});
  });
  return (TechnasAccounts(secret: secret, httpClient: client), seen);
}

void main() {
  test('every route of the contract is spoken', () async {
    final (t, seen) = sdk();
    final config = await t.config();
    expect(config.issuer, endsWith('/realms/app-demo'));
    expect(config.methods, ['email', 'whatsapp']);
    final check = await t.tokens.verify('eyJhbGciOiJSUzI1NiJ9.demo.signature');
    expect([
      check.valid,
      check.userId,
      check.phone,
      check.roles
    ], [
      true,
      uid,
      '+22890000002',
      ['admin']
    ]);
    final resolved = await t.users.resolve(phone: '+22890000002', proof: Proof.verified);
    expect([resolved.id, resolved.created, resolved.phoneVerified], [uid, true, true]);
    final page = await t.users.list(search: 'awa', pageSize: 10);
    expect([page.total, page.users.first.name, page.users.first.roles], [1, 'Awa Mensah', null]);
    final one = await t.users.get(uid);
    expect([
      one.roles,
      one.openSessions,
      one.methods
    ], [
      ['admin'],
      1,
      ['whatsapp']
    ]);
    expect(await t.users.setRoles(uid, ['admin']), ['admin']);
    await t.users.disable(uid);
    expect(await t.users.revokeSessions(uid), 2);
    expect(await t.roles.list(), ['admin', 'staff']);
    expect(await t.roles.declare(['staff']), ['admin', 'staff']);
    expect({for (final r in seen) '${r.method} ${r.url.path}'}, routes.keys.toSet());
  });

  test('only the API key part of the secret travels, never in the URL', () async {
    final (t, seen) = sdk();
    await t.roles.list();
    expect(seen.first.headers['Authorization'], 'Bearer pk_demo12345678');
    expect('${seen.first.url}${seen.first.headers}', isNot(contains('whsec_demo')));
    expect(t.testMode, isTrue);
  });

  test('a malformed secret is refused before any call and never quoted', () async {
    final t = TechnasAccounts(secret: 'not-a-secret-value', httpClient: MockClient((_) async => fail('a call left')));
    await expectLater(
        t.roles.list(),
        throwsA(isA<TechnasException>()
            .having((e) => e.code, 'code', 'invalid_secret')
            .having((e) => e.message, 'message', isNot(contains('not-a-secret-value')))));
  });

  for (final error in contract['errors'] as List) {
    final code = (error['body'] as Map)['code'];
    test('error $code carries a stable code', () async {
      final (t, _) = sdk(status: error['status'] as int, body: error['body']);
      await expectLater(
          t.users.get(uid),
          throwsA(isA<TechnasException>()
              .having((e) => e.code, 'code', code)
              .having((e) => e.status, 'status', error['status'])
              .having((e) => e.retryable, 'retryable', error['retryable'])));
    });
  }

  test('nothing leaves for a bad argument', () async {
    final (t, seen) = sdk();
    for (final bad in <Future<Object?> Function()>[
      () => t.users.get('../balance'),
      () => t.users.resolve(),
      () => t.users.list(pageSize: 500),
      () => t.users.resolve(phone: '+22890000002', email: 'a@b.fr'),
    ]) {
      await expectLater(bad(), throwsA(isA<TechnasException>()));
    }
    expect((await t.tokens.verify('short')).valid, isFalse);
    expect(seen, isEmpty);
  });

  test('a rejected token is an answer, not an exception', () async {
    final (t, _) = sdk(status: 200, body: {'valid': false, 'reason': 'expired'});
    final check = await t.tokens.verify('x' * 40);
    expect([check.valid, check.reason, check.userId], [false, 'expired', null]);
  });

  test('an unreachable server is a retryable error', () async {
    final t = TechnasAccounts(secret: secret, httpClient: MockClient((_) async => throw const SocketException('down')));
    await expectLater(t.roles.list(), throwsA(isA<TechnasException>().having((e) => e.retryable, 'retryable', isTrue)));
  });
}
