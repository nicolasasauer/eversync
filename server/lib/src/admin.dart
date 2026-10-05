import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:eversync/eversync.dart' show everSyncUrl, poweredByEverSync;
import 'package:eversync_device/eversync_device.dart';

import 'admin_password.dart';
import 'qr_svg.dart';
import 'relay_server.dart';

/// Weboberfläche des Relays auf einem eigenen Port: Einladung als QR-Code
/// und Code, Geräte je Namensraum, Entfernen, Passwort ändern.
///
/// - Nur über HTTPS (dasselbe selbst signierte Zertifikat wie das Relay; der
///   Fingerabdruck steht im Log zum Vergleichen).
/// - Admin-Passwort, danach ein Sitzungs-Cookie (`Secure`, `HttpOnly`,
///   `SameSite=Strict`) und ein CSRF-Token in jedem Formular.
/// - Höchstens [maxLoginFailures] Fehlversuche pro Minute.
/// - Kein JavaScript; strenge Content-Security-Policy.
final class AdminServer {
  AdminServer._(this._server, this.relay, this.password, this._clock,
      this._random, this.sessionTtl, this._log);

  static Future<AdminServer> start({
    required RelayServer relay,
    required AdminPassword password,
    Object? bindAddress,
    int port = 0,
    int Function()? clock,
    Random? random,
    Duration sessionTtl = const Duration(hours: 12),
    void Function(String message)? log,
  }) async {
    final identity = relay.identity;
    final context = SecurityContext(withTrustedRoots: false)
      ..useCertificateChainBytes(utf8.encode(identity.certificatePem))
      ..usePrivateKeyBytes(utf8.encode(identity.privateKeyPem));
    final server = await HttpServer.bindSecure(
      bindAddress ?? InternetAddress.anyIPv4,
      port,
      context,
    );
    final admin = AdminServer._(
      server,
      relay,
      password,
      clock ?? () => DateTime.now().millisecondsSinceEpoch,
      random ?? Random.secure(),
      sessionTtl,
      log ?? (_) {},
    );
    server.listen(admin._handle, onError: (Object _) {});
    return admin;
  }

  /// Name des Sitzungs-Cookies.
  static const String cookieName = 'eversync_admin';

  /// Fehlversuche pro Minute, danach wird abgewiesen.
  static const int maxLoginFailures = 5;

  static const int _maxFormBytes = 64 * 1024;

  final HttpServer _server;
  final RelayServer relay;
  final AdminPassword password;
  final Duration sessionTtl;
  final int Function() _clock;
  final Random _random;
  final void Function(String message) _log;

  final Map<String, ({String csrf, int expires})> _sessions = {};
  final List<int> _failures = [];

  int get port => _server.port;

  Future<void> close() => _server.close(force: true);

  Future<void> _handle(HttpRequest request) async {
    final response = request.response;
    try {
      _securityHeaders(response);
      await _route(request);
    } catch (e) {
      _log('Fehler in der Weboberfläche: $e');
      try {
        response.statusCode = HttpStatus.internalServerError;
        _html(response, _page('Fehler', '<p>Interner Fehler.</p>'));
      } catch (_) {
        // Antwort schon begonnen.
      }
    } finally {
      await response.close().catchError((Object _) {});
    }
  }

  Future<void> _route(HttpRequest request) async {
    final response = request.response;
    final path = request.uri.path;
    final method = request.method;
    final session = _session(request);

    if (method == 'GET' && path == '/') {
      if (session == null) return _html(response, _loginPage());
      return _html(response, await _dashboard(session.csrf));
    }
    if (method == 'POST' && path == '/login') {
      return _login(request, await _form(request));
    }
    if (method == 'GET' && path == '/password') {
      if (session == null) return _redirect(response, '/');
      return _html(response, _passwordPage(session.csrf));
    }
    if (method != 'POST' ||
        !const {'/logout', '/invite', '/remove', '/password'}.contains(path)) {
      response.statusCode = HttpStatus.notFound;
      return _html(
          response, _page('Nicht gefunden', '<p>Unbekannte Seite.</p>'));
    }

    // Alle übrigen Formulare: angemeldet, gleicher Ursprung, CSRF-Token.
    if (session == null) {
      response.statusCode = HttpStatus.unauthorized;
      return _html(response, _loginPage(message: 'Bitte anmelden.'));
    }
    final form = await _form(request);
    if (!_sameOrigin(request) || form['csrf'] != session.csrf) {
      response.statusCode = HttpStatus.forbidden;
      return _html(
          response,
          _page(
              'Abgelehnt', '<p>Ungültige Anfrage. Bitte Seite neu laden.</p>'));
    }
    switch (path) {
      case '/logout':
        _sessions.remove(_token(request));
        response.headers.add(HttpHeaders.setCookieHeader,
            '$cookieName=; Path=/; Secure; HttpOnly; SameSite=Strict; Max-Age=0');
        return _redirect(response, '/');
      case '/invite':
        final invitation = await relay.invite();
        return _html(response, _invitationPage(invitation));
      case '/remove':
        return _remove(response, form, session.csrf);
      case '/password':
        return _changePassword(response, form, session.csrf);
    }
  }

  // -------------------------------------------------------------------
  // Anmeldung

  void _login(HttpRequest request, Map<String, String> form) {
    final response = request.response;
    final now = _clock();
    _failures.removeWhere((t) => t < now - 60000);
    if (_failures.length >= maxLoginFailures) {
      response.statusCode = HttpStatus.tooManyRequests;
      response.headers.set(HttpHeaders.retryAfterHeader, '60');
      return _html(
          response,
          _loginPage(
              message: 'Zu viele Fehlversuche. Bitte eine Minute warten.'));
    }
    if (!_sameOrigin(request) || !password.verify(form['password'] ?? '')) {
      _failures.add(now);
      _log('Anmeldung an der Weboberfläche fehlgeschlagen');
      response.statusCode = HttpStatus.unauthorized;
      return _html(response, _loginPage(message: 'Falsches Passwort.'));
    }
    _sessions.removeWhere((_, s) => s.expires < now);
    final token = _randomToken();
    _sessions[token] =
        (csrf: _randomToken(), expires: now + sessionTtl.inMilliseconds);
    response.headers.add(
        HttpHeaders.setCookieHeader,
        '$cookieName=$token; Path=/; Secure; HttpOnly; SameSite=Strict; '
        'Max-Age=${sessionTtl.inSeconds}');
    _log('Anmeldung an der Weboberfläche');
    _redirect(response, '/');
  }

  ({String csrf, int expires})? _session(HttpRequest request) {
    final token = _token(request);
    if (token == null) return null;
    final session = _sessions[token];
    if (session == null) return null;
    if (session.expires < _clock()) {
      _sessions.remove(token);
      return null;
    }
    return session;
  }

  static String? _token(HttpRequest request) {
    for (final c in request.cookies) {
      if (c.name == cookieName) return c.value;
    }
    return null;
  }

  /// Formulare nur von dieser Seite (zusätzlich zu `SameSite=Strict`).
  static bool _sameOrigin(HttpRequest request) {
    final origin = request.headers.value('origin');
    if (origin == null || origin == 'null') return origin == null;
    final host = request.headers.value(HttpHeaders.hostHeader);
    return host != null && origin == 'https://$host';
  }

  String _randomToken() => base64Url.encode(
      [for (var i = 0; i < 32; i++) _random.nextInt(256)]).replaceAll('=', '');

  // -------------------------------------------------------------------
  // Aktionen

  Future<void> _remove(
      HttpResponse response, Map<String, String> form, String csrf) async {
    final app = form['app'] ?? '';
    final fp = form['fp'] ?? '';
    final device = await relay.membership.member(app, fp);
    if (device == null || device.fingerprint == relay.identity.fingerprint) {
      response.statusCode = HttpStatus.notFound;
      return _html(response,
          _page('Nicht gefunden', '<p>Gerät nicht gefunden.</p>$_backLink'));
    }
    if (form['confirm'] != '1') {
      return _html(
          response,
          _page(
              'Gerät entfernen',
              '<p>„${_e(device.name)}“ (${_e(_shortFp(fp))}) aus '
                  '„${_e(app)}“ entfernen? Es verliert sofort den Zugang zum '
                  'Relay und nach dem nächsten Sync auch zu allen anderen '
                  'Geräten. Was es schon hat, behält es.</p>'
                  '<form method="post" action="/remove">'
                  '${_hidden('csrf', csrf)}${_hidden('app', app)}'
                  '${_hidden('fp', fp)}${_hidden('confirm', '1')}'
                  '<button class="danger">Entfernen</button></form>'
                  '$_backLink'));
    }
    await relay.remove(app, fp);
    _redirect(response, '/');
  }

  void _changePassword(
      HttpResponse response, Map<String, String> form, String csrf) {
    final next = form['new'] ?? '';
    String? error;
    if (!password.verify(form['current'] ?? '')) {
      error = 'Das bisherige Passwort stimmt nicht.';
    } else if (next != form['repeat']) {
      error = 'Die neuen Passwörter stimmen nicht überein.';
    } else if (next.length < minPasswordLength) {
      error =
          'Das neue Passwort braucht mindestens $minPasswordLength Zeichen.';
    }
    if (error != null) {
      response.statusCode = HttpStatus.badRequest;
      return _html(response, _passwordPage(csrf, message: error));
    }
    password.change(next, random: _random);
    _log('Admin-Passwort geändert');
    _html(
        response,
        _page('Passwort geändert',
            '<p>Das neue Passwort gilt ab sofort.</p>$_backLink'));
  }

  // -------------------------------------------------------------------
  // Seiten

  String _loginPage({String? message}) => _page(
      'Anmelden',
      '${message == null ? '' : '<p class="msg">${_e(message)}</p>'}'
          '<form method="post" action="/login">'
          '<label>Admin-Passwort <input type="password" name="password" '
          'autocomplete="current-password" autofocus required></label>'
          '<button>Anmelden</button></form>'
          '<p class="hint">Das Passwort steht beim ersten Start im Log '
          '(<code>docker logs eversync-server</code>). Vergessen? '
          '<code>eversync-server reset-admin-password</code></p>');

  Future<String> _dashboard(String csrf) async {
    final addresses = await relay.addresses();
    final namespaces = StringBuffer();
    for (final app in relay.membership.namespaces) {
      final rows = StringBuffer();
      for (final d in await relay.membership.devices(app)) {
        final self = d.fingerprint == relay.identity.fingerprint;
        rows.write('<tr><td>${_e(d.name)}${self ? ' (dieses Relay)' : ''}</td>'
            '<td>${d.isRelay ? 'Relay' : 'Gerät'}</td>'
            '<td><code>${_e(_shortFp(d.fingerprint))}</code></td><td>');
        if (!self) {
          rows.write('<form method="post" action="/remove">'
              '${_hidden('csrf', csrf)}${_hidden('app', app)}'
              '${_hidden('fp', d.fingerprint)}'
              '<button class="small">Entfernen</button></form>');
        }
        rows.write('</td></tr>');
      }
      namespaces.write('<h3>${_e(app)}</h3><table><thead><tr><th>Name</th>'
          '<th>Rolle</th><th>Fingerabdruck</th><th></th></tr></thead>'
          '<tbody>$rows</tbody></table>');
    }
    return _page(
        relay.name,
        '<section><form method="post" action="/invite">${_hidden('csrf', csrf)}'
        '<button class="primary">Gerät hinzufügen</button></form>'
        '<p class="hint">Zeigt einen QR-Code und einen Code, gültig für ein '
        'Gerät und 5 Minuten. Den Namensraum (App, Konto) bringt das Gerät '
        'mit.</p></section>'
        '<section><h2>Namensräume</h2>'
        '${namespaces.isEmpty ? '<p>Noch keine. Der erste entsteht mit der '
            'ersten Kopplung.</p>' : namespaces}</section>'
        '<section><h2>Dieses Relay</h2><dl>'
        '<dt>Fingerabdruck</dt><dd><code>'
        '${_e(_groupFp(relay.identity.fingerprint))}</code></dd>'
        '<dt>Adressen</dt><dd>${addresses.map(_e).join('<br>')}</dd>'
        '</dl></section>'
        '<nav><a href="/password">Passwort ändern</a>'
        '<form method="post" action="/logout">${_hidden('csrf', csrf)}'
        '<button class="link">Abmelden</button></form></nav>');
  }

  String _invitationPage(PairingInvitation invitation) {
    final minutes =
        ((invitation.expiresAt - _clock()) / 60000).round().clamp(1, 60);
    return _page(
        'Gerät hinzufügen',
        '<div class="qr">${qrSvg(invitation.uri.toString())}</div>'
            '<p>In der App „Mit Relay verbinden“ wählen und den QR-Code '
            'scannen. Ohne Kamera den Code und eine der Adressen eingeben:</p>'
            '<p class="code">${_e(invitation.code)}</p>'
            '<p>${invitation.addresses.map((a) => '<code>${_e(a)}</code>').join(' · ')}</p>'
            '<p class="hint">Gilt für ein Gerät, noch etwa $minutes '
            'Minuten.</p>$_backLink');
  }

  String _passwordPage(String csrf, {String? message}) => _page(
      'Passwort ändern',
      '${message == null ? '' : '<p class="msg">${_e(message)}</p>'}'
          '<form method="post" action="/password">${_hidden('csrf', csrf)}'
          '<label>Bisheriges Passwort <input type="password" name="current" '
          'autocomplete="current-password" required></label>'
          '<label>Neues Passwort (mindestens $minPasswordLength Zeichen) '
          '<input type="password" name="new" autocomplete="new-password" '
          'minlength="$minPasswordLength" required></label>'
          '<label>Wiederholen <input type="password" name="repeat" '
          'autocomplete="new-password" required></label>'
          '<button>Ändern</button></form>$_backLink');

  static const String _backLink = '<p><a href="/">Zurück</a></p>';

  static String _page(String title, String body) => '<!doctype html>'
      '<html lang="de"><head><meta charset="utf-8">'
      '<meta name="viewport" content="width=device-width, initial-scale=1">'
      '<title>${_e(title)} – eversync</title><style>$_css</style></head>'
      '<body><main><header>eversync-server</header><h1>${_e(title)}</h1>'
      '$body<footer><a href="$everSyncUrl" rel="noreferrer">'
      '$poweredByEverSync</a></footer></main></body></html>';

  static const String _css = '''
:root{color-scheme:light dark;--fg:#1d1d1f;--bg:#f7f7f8;--card:#fff;--muted:#666;--accent:#2f6fde;--danger:#c62828;--line:#ddd}
@media (prefers-color-scheme:dark){:root{--fg:#eee;--bg:#161618;--card:#1f1f22;--muted:#aaa;--accent:#6c9bf2;--danger:#ef6b6b;--line:#333}}
body{margin:0;font:16px/1.5 system-ui,sans-serif;color:var(--fg);background:var(--bg)}
main{max-width:46rem;margin:0 auto;padding:1rem}
header{color:var(--muted);font-size:.9rem}
h1{margin:.2rem 0 1rem}
section{background:var(--card);border:1px solid var(--line);border-radius:8px;padding:1rem;margin:0 0 1rem}
table{width:100%;border-collapse:collapse}td,th{text-align:left;padding:.3rem;border-bottom:1px solid var(--line)}
label{display:block;margin:.5rem 0}input{display:block;width:100%;max-width:24rem;padding:.5rem;font:inherit;box-sizing:border-box}
button{font:inherit;padding:.5rem 1rem;border-radius:6px;border:1px solid var(--line);background:var(--card);color:var(--fg);cursor:pointer}
button.primary{background:var(--accent);border-color:var(--accent);color:#fff}
button.danger{background:var(--danger);border-color:var(--danger);color:#fff}
button.small{padding:.2rem .6rem;font-size:.9rem}
button.link{border:none;background:none;color:var(--accent);padding:0}
nav{display:flex;gap:1.5rem;align-items:center}a{color:var(--accent)}
.hint{color:var(--muted);font-size:.9rem}.msg{color:var(--danger)}
.code{font:600 1.8rem ui-monospace,monospace;letter-spacing:.1em}
.qr svg{max-width:100%;height:auto;background:#fff;padding:.5rem;border-radius:8px}
code{font-family:ui-monospace,monospace;word-break:break-all}
dt{color:var(--muted);font-size:.9rem}dd{margin:0 0 .5rem}
footer{margin-top:2rem;color:var(--muted);font-size:.85rem}footer a{color:inherit}
''';

  static void _securityHeaders(HttpResponse response) {
    final h = response.headers;
    h.set(
        'content-security-policy',
        "default-src 'none'; style-src 'unsafe-inline'; form-action 'self'; "
            "frame-ancestors 'none'; base-uri 'none'");
    h.set('x-content-type-options', 'nosniff');
    h.set('referrer-policy', 'no-referrer');
    h.set('x-frame-options', 'DENY');
    h.set(HttpHeaders.cacheControlHeader, 'no-store');
  }

  static void _html(HttpResponse response, String html) {
    response.headers.contentType = ContentType.html;
    response.write(html);
  }

  static void _redirect(HttpResponse response, String location) {
    response.statusCode = HttpStatus.seeOther;
    response.headers.set(HttpHeaders.locationHeader, location);
  }

  static Future<Map<String, String>> _form(HttpRequest request) async {
    final bytes = <int>[];
    await for (final chunk in request) {
      bytes.addAll(chunk);
      if (bytes.length > _maxFormBytes) return const {};
    }
    try {
      return Uri.splitQueryString(utf8.decode(bytes));
    } on FormatException {
      return const {};
    }
  }

  static String _e(String s) => const HtmlEscape(
          HtmlEscapeMode(escapeLtGt: true, escapeQuot: true, escapeApos: true))
      .convert(s);

  static String _hidden(String name, String value) =>
      '<input type="hidden" name="${_e(name)}" value="${_e(value)}">';

  static String _shortFp(String fp) => _groupFp(fp.substring(0, 12));

  static String _groupFp(String fp) => [
        for (var i = 0; i < fp.length; i += 4)
          fp.substring(i, i + 4 > fp.length ? fp.length : i + 4),
      ].join(' ');
}
