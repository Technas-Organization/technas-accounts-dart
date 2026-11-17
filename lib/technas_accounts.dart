/// Technas Accounts: your app's users, from a Dart server. Same secret as Technas Pay.
///
/// ```dart
/// final accounts = TechnasAccounts();               // reads TECHNAS_SECRET
/// final user = await accounts.users.resolve(phone: '+22890123456', proof: Proof.verified);
/// final check = await accounts.tokens.verify(accessToken);
/// ```
///
/// A `tps_test_` secret reads the sandbox users, a `tps_live_` secret the production ones.
/// Server side only: never ship a secret in a Flutter app.
library;

import 'dart:convert';
import 'dart:io' show Platform;

import 'package:http/http.dart' as http;

const defaultBaseUrl = 'https://pay-api.technas.fr';
const sdkVersion = '0.1.0';
const _secretEnvs = ['TECHNAS_SECRET', 'TECHNAS_PAY_SECRET'];
final _secretRe = RegExp(r'^tps_(live|test)_([^.\s]+)\.([^.\s]+)$');
final _segmentRe = RegExp(r'^[A-Za-z0-9_-]{1,128}$');

typedef Json = Map<String, dynamic>;

/// An error returned by Technas, or caught before any call ([status] is then 0). Test [code].
class TechnasException implements Exception {
  TechnasException(this.code, this.message, {this.status = 0, this.errors = const []});

  final String code;
  final String message;
  final int status;
  final List<dynamic> errors;

  /// Does sending THE SAME call again make sense?
  bool get retryable => code == 'rate_limited' || code == 'unavailable' || status >= 500;

  @override
  String toString() => 'TechnasException($code, status $status): $message';
}

/// Who verified the identifier. [verified]: you did (a code you sent, an inbound WhatsApp message).
enum Proof { verified, none }

class User {
  User.fromJson(Json j)
      : id = j['id'] as String,
        name = j['name'] as String?,
        email = j['email'] as String?,
        emailVerified = j['email_verified'] == true,
        phone = j['phone'] as String?,
        phoneVerified = j['phone_verified'] == true,
        enabled = j['enabled'] != false,
        createdAt = j['created_at'] as String?,
        methods = List<String>.from(j['methods'] as List? ?? const []),
        roles = j.containsKey('roles') ? List<String>.from(j['roles'] as List? ?? const []) : null,
        openSessions = j['open_sessions'] as int?,
        lastActivityAt = j['last_activity_at'] as String?,
        lastSignInAt = j['last_sign_in_at'] as String?;

  final String id;
  final String? name;
  final String? email;
  final bool emailVerified;
  final String? phone;
  final bool phoneVerified;
  final bool enabled;
  final String? createdAt;

  /// How this user can sign in: `email`, `whatsapp`, `google`, `apple`, `facebook`.
  final List<String> methods;

  /// Only on `users.get`.
  final List<String>? roles;
  final int? openSessions;
  final String? lastActivityAt;
  final String? lastSignInAt;
}

/// The account for a phone number or an e-mail: found, or just created.
class ResolvedUser {
  ResolvedUser.fromJson(Json j)
      : id = j['id'] as String,
        created = j['created'] == true,
        phone = j['phone'] as String?,
        phoneVerified = j['phone_verified'] == true,
        email = j['email'] as String?,
        emailVerified = j['email_verified'] == true;

  final String id;
  final bool created;
  final String? phone;
  final bool phoneVerified;
  final String? email;
  final bool emailVerified;
}

class UserPage {
  UserPage.fromJson(Json j)
      : total = j['total'] as int? ?? 0,
        page = j['page'] as int? ?? 0,
        pageSize = j['page_size'] as int? ?? 0,
        users = [for (final u in j['users'] as List? ?? const []) User.fromJson(u as Json)];

  final int total;
  final int page;
  final int pageSize;
  final List<User> users;
}

/// [valid] is false for an expired, malformed or foreign token (see [reason]): not an exception.
class TokenCheck {
  TokenCheck.fromJson(Json j)
      : valid = j['valid'] == true,
        reason = j['reason'] as String?,
        userId = j['user_id'] as String?,
        clientId = j['client_id'] as String?,
        email = j['email'] as String?,
        emailVerified = j['email_verified'] == true,
        phone = j['phone'] as String?,
        phoneVerified = j['phone_verified'] == true,
        roles = List<String>.from(j['roles'] as List? ?? const []),
        expiresAt = j['expires_at'] as int?;

  final bool valid;
  final String? reason;
  final String? userId;
  final String? clientId;
  final String? email;
  final bool emailVerified;
  final String? phone;
  final bool phoneVerified;
  final List<String> roles;
  final int? expiresAt;
}

/// What your app plugs in to sign users in (OpenID Connect with PKCE).
class SignInConfig {
  SignInConfig.fromJson(Json j)
      : issuer = j['issuer'] as String,
        clientId = j['client_id'] as String,
        discoveryUrl = j['discovery_url'] as String,
        authorizationEndpoint = j['authorization_endpoint'] as String?,
        tokenEndpoint = j['token_endpoint'] as String?,
        jwksUri = j['jwks_uri'] as String?,
        endSessionEndpoint = j['end_session_endpoint'] as String?,
        pkce = j['pkce'] as String?,
        methods = List<String>.from(j['methods'] as List? ?? const []),
        redirectUris = List<String>.from(j['redirect_uris'] as List? ?? const []);

  final String issuer;
  final String clientId;
  final String discoveryUrl;
  final String? authorizationEndpoint;
  final String? tokenEndpoint;
  final String? jwksUri;
  final String? endSessionEndpoint;
  final String? pkce;
  final List<String> methods;
  final List<String> redirectUris;
}

String _seg(String id) {
  if (!_segmentRe.hasMatch(id)) throw TechnasException('invalid_request', 'Invalid identifier');
  return id;
}

class TechnasAccounts {
  /// [secret]: otherwise read from `TECHNAS_SECRET` (then `TECHNAS_PAY_SECRET`) at the first call.
  TechnasAccounts(
      {String? secret, String baseUrl = defaultBaseUrl, http.Client? httpClient, Duration timeout = const Duration(seconds: 30)})
      : _rawSecret = secret,
        _baseUrl = baseUrl.replaceAll(RegExp(r'/+$'), ''),
        _http = httpClient ?? http.Client(),
        _ownsClient = httpClient == null,
        _timeout = timeout {
    users = Users._(this);
    roles = Roles._(this);
    tokens = Tokens._(this);
  }

  final String? _rawSecret;
  final String _baseUrl;
  final http.Client _http;
  final bool _ownsClient;
  final Duration _timeout;
  ({String mode, String apiKey})? _parsed;

  late final Users users;
  late final Roles roles;
  late final Tokens tokens;

  ({String mode, String apiKey}) get _secret {
    final known = _parsed;
    if (known != null) return known;
    String? raw = _rawSecret;
    if (raw == null) {
      for (final name in _secretEnvs) {
        final value = Platform.environment[name];
        if (value != null && value.isNotEmpty) {
          raw = value;
          break;
        }
      }
    }
    final match = _secretRe.firstMatch(raw ?? '');
    // Never quote the value received: it would end up in logs.
    if (match == null) {
      throw TechnasException('invalid_secret', 'Technas secret missing or malformed. Check the ${_secretEnvs.first} variable.');
    }
    return _parsed = (mode: match.group(1)!, apiKey: match.group(2)!);
  }

  /// True with a `tps_test_` secret: sandbox users only.
  bool get testMode => _secret.mode == 'test';

  void close() {
    if (_ownsClient) _http.close();
  }

  /// What your app plugs in to sign users in (issuer, client id, discovery URL).
  Future<SignInConfig> config() async => SignInConfig.fromJson(await _call('GET', '/v1/accounts/config') as Json);

  Future<dynamic> _call(String method, String path, {Object? body, Map<String, String>? query}) async {
    final apiKey = _secret.apiKey;
    final uri = Uri.parse('$_baseUrl$path').replace(queryParameters: query);
    final request = http.Request(method, uri)
      ..headers['Authorization'] = 'Bearer $apiKey'
      ..headers['User-Agent'] = 'technas-accounts-dart/$sdkVersion';
    if (body != null) {
      request.headers['Content-Type'] = 'application/json';
      request.body = jsonEncode(body);
    }
    http.Response response;
    try {
      response = await http.Response.fromStream(await _http.send(request).timeout(_timeout));
    } on TechnasException {
      rethrow;
    } catch (_) {
      throw TechnasException('unavailable', 'Technas could not be reached');
    }
    dynamic data;
    try {
      data = response.body.isEmpty ? null : jsonDecode(response.body);
    } on FormatException {
      data = null;
    }
    if (response.statusCode >= 400) {
      if (data is Map && data['code'] != null) {
        throw TechnasException('${data['code']}', '${data['message'] ?? ''}',
            status: response.statusCode, errors: data['errors'] as List? ?? const []);
      }
      throw TechnasException(response.statusCode >= 500 ? 'unavailable' : 'request_refused', 'HTTP ${response.statusCode}',
          status: response.statusCode);
    }
    return data;
  }
}

class Users {
  Users._(this._t);
  final TechnasAccounts _t;

  /// The account for this phone number or e-mail in your app: found, or created.
  ///
  /// A phone number is only stored once verified: pass [Proof.verified] when YOU verified it.
  Future<ResolvedUser> resolve({String? phone, String? email, Proof proof = Proof.none}) async {
    if ((phone == null) == (email == null)) throw TechnasException('invalid_request', 'Give either phone or email, not both');
    final body = <String, dynamic>{'proof': proof.name, if (phone != null) 'phone': phone else 'email': email};
    return ResolvedUser.fromJson(await _t._call('POST', '/v1/accounts/users/resolve', body: body) as Json);
  }

  Future<User> get(String userId) async => User.fromJson(await _t._call('GET', '/v1/accounts/users/${_seg(userId)}') as Json);

  Future<UserPage> list({String? search, int page = 0, int pageSize = 25}) async {
    if (page < 0) throw TechnasException('invalid_request', 'page starts at 0');
    if (pageSize < 1 || pageSize > 50) throw TechnasException('invalid_request', 'pageSize is between 1 and 50');
    final query = {'page': '$page', 'page_size': '$pageSize', if (search != null && search.isNotEmpty) 'search': search};
    return UserPage.fromJson(await _t._call('GET', '/v1/accounts/users', query: query) as Json);
  }

  /// This user's app roles, exactly: adds the missing ones, removes the others. Applies at the next token.
  Future<List<String>> setRoles(String userId, List<String> roles) async {
    final d = await _t._call('PUT', '/v1/accounts/users/${_seg(userId)}/roles', body: {'roles': roles}) as Json;
    return List<String>.from(d['roles'] as List? ?? const []);
  }

  /// The user can no longer sign in and is signed out everywhere. Nothing is deleted.
  Future<void> disable(String userId) => _t._call('PUT', '/v1/accounts/users/${_seg(userId)}/status', body: {'enabled': false});

  Future<void> enable(String userId) => _t._call('PUT', '/v1/accounts/users/${_seg(userId)}/status', body: {'enabled': true});

  /// Signs the user out everywhere. Completes with how many sessions were closed.
  Future<int> revokeSessions(String userId) async {
    final d = await _t._call('POST', '/v1/accounts/users/${_seg(userId)}/sessions/revoke') as Json;
    return d['revoked'] as int? ?? 0;
  }
}

class Roles {
  Roles._(this._t);
  final TechnasAccounts _t;

  Future<List<String>> list() async =>
      List<String>.from((await _t._call('GET', '/v1/accounts/roles') as Json)['roles'] as List? ?? const []);

  /// Adds roles. Never removes one: that would take it away from every user who carries it.
  Future<List<String>> declare(List<String> roles) async =>
      List<String>.from((await _t._call('PUT', '/v1/accounts/roles', body: {'roles': roles}) as Json)['roles'] as List? ?? const []);
}

class Tokens {
  Tokens._(this._t);
  final TechnasAccounts _t;

  /// Is this access token one of YOUR users', and still valid? Never throws for a bad token.
  Future<TokenCheck> verify(String token) async {
    // A token that cannot be one never leaves your server.
    if (token.length < 20) return TokenCheck.fromJson({'valid': false, 'reason': 'malformed'});
    return TokenCheck.fromJson(await _t._call('POST', '/v1/accounts/tokens/verify', body: {'token': token}) as Json);
  }
}
