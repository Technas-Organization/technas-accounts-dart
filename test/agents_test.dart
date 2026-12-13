// AGENTS.md et llms.txt suivent le code : ce sont les fichiers que lisent les agents de code des clients.
// Un appel public ajouté au SDK et oublié dans AGENTS.md échoue ici, comme une erreur du contrat non expliquée.
import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';

/// Les appels publics, lus dans la source : `accounts.users.setRoles(`.
List<String> calls() {
  final source = File('lib/technas_accounts.dart').readAsStringSync();
  final found = <String>['accounts.config('];
  for (final group in ['Users', 'Roles', 'Tokens']) {
    final start = source.indexOf('\nclass $group {');
    final body = source.substring(start, source.indexOf('\n}\n', start));
    for (final m in RegExp(r'^  Future<.+?> ([a-z]\w*)\(', multiLine: true).allMatches(body)) {
      found.add('accounts.${group.toLowerCase()}.${m.group(1)}(');
    }
  }
  return found;
}

void main() {
  final contract = jsonDecode(File('contract/accounts-contract.v1.json').readAsStringSync()) as Map<String, dynamic>;
  final codes = [for (final e in contract['errors'] as List) (e as Map)['body']['code'] as String];
  final version = RegExp(r'^version: (\S+)', multiLine: true).firstMatch(File('pubspec.yaml').readAsStringSync())!.group(1);

  test('the guard sees the public calls', () {
    expect(calls(),
        containsAll(['accounts.users.resolve(', 'accounts.users.setRoles(', 'accounts.tokens.verify(', 'accounts.roles.declare(']));
    expect(calls().length, greaterThanOrEqualTo(11));
    expect(codes.length, greaterThanOrEqualTo(6));
  });

  for (final file in ['AGENTS.md', 'llms.txt']) {
    test('$file: every public call, every contract error, the version', () {
      final text = File(file).readAsStringSync();
      expect(calls().where((call) => !text.contains(call)).toList(), isEmpty);
      expect(codes.where((code) => !text.contains('`$code`')).toList(), isEmpty);
      expect(text, contains('ref: v$version'));
    });
  }

  test('AGENTS.md: five recipes, and what the package does not do', () {
    final text = File('AGENTS.md').readAsStringSync();
    expect(RegExp(r'^### [1-5]\. ', multiLine: true).allMatches(text).length, 5);
    expect(text, contains('aucun appel pour supprimer un compte'));
  });
}
