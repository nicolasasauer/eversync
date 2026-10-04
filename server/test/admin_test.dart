/// Weboberfläche: Anmeldung, Schutz, Einladung, Entfernen, Passwort.
@TestOn('vm')
library;

import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:eversync_device/eversync_device.dart';
import 'package:eversync_server/eversync_server.dart';
import 'package:test/test.dart';

import 'support/harness.dart';

/// Ein Browser ohne Zertifikatsprüfung, der Cookies mitführt.
final class Browser {
  Browser(this.port);

  final int port;
  String? cookie;
  final HttpClient _client = HttpClient()
    ..badCertificateCallback = (c, h, p) => true;

  Future<(int, String, HttpHeaders)> get(String path) => _send('GET', path);

  Future<(int, String, HttpHeaders)> post(String path, Map<String, String> form,
          {String? origin}) =>
      _send('POST', path, form: form, origin: origin);

  Future<(int, String, HttpHeaders)> _send(String method, String path,
      {Map<String, String>? form, String? origin}) async {
    final request = await _client.openUrl(
        method, Uri.parse('https://127.0.0.1:$port$path'));
    request.followRedirects = false;
    if (cookie != null) request.headers.set(HttpHeaders.cookieHeader, cookie!);
    if (origin != null) request.headers.set('origin', origin);
    if (form != null) {
      request.headers.contentType =
          ContentType('application', 'x-www-form-urlencoded');
      request.write(Uri(queryParameters: form).query);
    }
    final response = await request.close();
    final body = await response.transform(utf8.decoder).join();
    for (final c in response.cookies) {
      if (c.name == AdminServer.cookieName) {
        cookie = c.value.isEmpty ? null : '${c.name}=${c.value}';
      }
    }
    return (response.statusCode, body, response.headers);
  }

  /// CSRF-Token aus der zuletzt geladenen Seite.
  static String csrf(String html) =>
      RegExp(r'name="csrf" value="([^"]+)"').firstMatch(html)!.group(1)!;

  void close() => _client.close(force: true);
}

void main() {
  late TestRelay relay;
  late Directory dir;
  late AdminPassword password;
  late AdminServer admin;
  late Browser browser;
  var now = DateTime.now().millisecondsSinceEpoch;
  const secret = 'richtig-langes-passwort';
  final nodes = <Node>[];

  setUp(() async {
    now = DateTime.now().millisecondsSinceEpoch;
    relay = await TestRelay.start();
    dir = tempDir();
    password = AdminPassword.loadOrCreate('${dir.path}/admin.json',
        announce: (_) {}, iterations: 1000);
    password.change(secret);
    admin = await AdminServer.start(
      relay: relay.server,
      password: password,
      bindAddress: InternetAddress.loopbackIPv4,
      clock: () => now,
      random: Random(1),
    );
    browser = Browser(admin.port);
  });

  tearDown(() async {
    browser.close();
    for (final n in nodes) {
      await n.close();
    }
    nodes.clear();
    await admin.close();
    await relay.close();
    dir.deleteSync(recursive: true);
  });

  Future<String> loginOk() async {
    final (status, _, headers) =
        await browser.post('/login', {'password': secret});
    expect(status, 303);
    final setCookie = headers[HttpHeaders.setCookieHeader]!.single;
    expect(setCookie, contains('Secure'));
    expect(setCookie, contains('HttpOnly'));
    expect(setCookie, contains('SameSite=Strict'));
    final (_, html, _) = await browser.get('/');
    return Browser.csrf(html);
  }

  test('ohne Anmeldung nur die Anmeldeseite, mit strengen Kopfzeilen',
      () async {
    final (status, html, headers) = await browser.get('/');
    expect(status, 200);
    expect(html, contains('Admin-Passwort'));
    expect(html, contains('Powered by EverSync'));
    expect(html, isNot(contains('Gerät hinzufügen')));
    expect(headers.value('content-security-policy'),
        contains("default-src 'none'"));
    expect(headers.value('x-frame-options'), 'DENY');
    expect(headers.value(HttpHeaders.cacheControlHeader), 'no-store');
    final (invite, _, _) = await browser.post('/invite', {'csrf': 'x'});
    expect(invite, 401);
    final (pw, _, _) = await browser.get('/password');
    expect(pw, 303);
    final (unknown, _, _) = await browser.get('/geheim');
    expect(unknown, 404);
  });

  test('falsches Passwort, nach 5 Fehlversuchen eine Minute Sperre', () async {
    for (var i = 0; i < AdminServer.maxLoginFailures; i++) {
      final (status, html, _) =
          await browser.post('/login', {'password': 'nein'});
      expect(status, 401);
      expect(html, contains('Falsches Passwort'));
    }
    // Auch das richtige Passwort wird jetzt nicht geprüft.
    final (blocked, _, headers) =
        await browser.post('/login', {'password': secret});
    expect(blocked, 429);
    expect(headers.value(HttpHeaders.retryAfterHeader), '60');
    expect(browser.cookie, isNull);
    now += 61000;
    await loginOk();
  });

  test('Anmeldung, Einladung mit QR-Code, Gerät koppelt mit dem Code',
      () async {
    final csrf = await loginOk();
    final (_, dashboard, _) = await browser.get('/');
    expect(dashboard, contains('Gerät hinzufügen'));
    expect(dashboard, contains(relay.fingerprint.substring(0, 4)));

    final (status, page, _) = await browser.post('/invite', {'csrf': csrf});
    expect(status, 200);
    expect(page, contains('<svg'));
    final code =
        RegExp(r'class="code">([0-9A-Z-]+)<').firstMatch(page)!.group(1)!;
    expect(code, hasLength(19));

    final laptop = await Node.start('laptop');
    nodes.add(laptop);
    await laptop.mesh.pair(
        PairingTarget.fromCode(code, addresses: ['127.0.0.1:${relay.port}']));
    final (_, after, _) = await browser.get('/');
    expect(after, contains(bachelor));
    expect(after, contains('laptop'));
  });

  test('Formulare nur mit CSRF-Token und vom gleichen Ursprung', () async {
    final csrf = await loginOk();
    final (noToken, _, _) = await browser.post('/invite', {});
    expect(noToken, 403);
    final (wrongToken, _, _) =
        await browser.post('/invite', {'csrf': '$csrf-x'});
    expect(wrongToken, 403);
    final (foreign, _, _) = await browser.post('/invite', {'csrf': csrf},
        origin: 'https://boese.example');
    expect(foreign, 403);
    final (own, _, _) = await browser.post('/invite', {'csrf': csrf},
        origin: 'https://127.0.0.1:${admin.port}');
    expect(own, 200);
    expect(relay.server.gate.openInvitations, 1);
  });

  test('Gerätenamen werden maskiert', () async {
    final evil = await Node.start('<script>alert(1)</script>');
    nodes.add(evil);
    await evil.mesh
        .pair(PairingTarget.fromUri((await relay.server.invite()).uri));
    await loginOk();
    final (_, html, _) = await browser.get('/');
    expect(html, isNot(contains('<script>')));
    expect(html, contains('&lt;script&gt;'));
  });

  test('Entfernen mit Rückfrage; das Relay selbst nicht', () async {
    final laptop = await Node.start('laptop');
    nodes.add(laptop);
    await laptop.mesh
        .pair(PairingTarget.fromUri((await relay.server.invite()).uri));
    final csrf = await loginOk();
    final form = {'csrf': csrf, 'app': bachelor, 'fp': laptop.fingerprint};

    final (ask, page, _) = await browser.post('/remove', form);
    expect(ask, 200);
    expect(page, contains('entfernen?'));
    expect(await relay.server.membership.member(bachelor, laptop.fingerprint),
        isNotNull);

    final (done, _, _) =
        await browser.post('/remove', {...form, 'confirm': '1'});
    expect(done, 303);
    expect(await relay.server.membership.member(bachelor, laptop.fingerprint),
        isNull);

    final (self, _, _) = await browser
        .post('/remove', {...form, 'fp': relay.fingerprint, 'confirm': '1'});
    expect(self, 404);
  });

  test('Passwort ändern', () async {
    final csrf = await loginOk();
    Future<int> change(String current, String next, String repeat) async =>
        (await browser.post('/password', {
          'csrf': csrf,
          'current': current,
          'new': next,
          'repeat': repeat,
        }))
            .$1;
    expect(await change('falsch', 'neues-passwort-1', 'neues-passwort-1'), 400);
    expect(await change(secret, 'neues-passwort-1', 'anders-passwort-1'), 400);
    expect(await change(secret, 'kurz', 'kurz'), 400);
    expect(await change(secret, 'neues-passwort-1', 'neues-passwort-1'), 200);

    final other = Browser(admin.port);
    addTearDown(other.close);
    expect((await other.post('/login', {'password': secret})).$1, 401);
    expect(
        (await other.post('/login', {'password': 'neues-passwort-1'})).$1, 303);
  });

  test('Abmelden und Ablauf beenden die Sitzung', () async {
    var csrf = await loginOk();
    final stolen = browser.cookie;
    final (out, _, _) = await browser.post('/logout', {'csrf': csrf});
    expect(out, 303);
    browser.cookie = stolen;
    expect((await browser.post('/invite', {'csrf': csrf})).$1, 401);

    csrf = await loginOk();
    now += const Duration(hours: 13).inMilliseconds;
    expect((await browser.post('/invite', {'csrf': csrf})).$1, 401);
  });
}
