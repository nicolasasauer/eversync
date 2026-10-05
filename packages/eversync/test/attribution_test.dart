import 'package:eversync/eversync.dart';
import 'package:test/test.dart';

void main() {
  test('Hinweis für Apps', () {
    expect(poweredByEverSync, 'Powered by EverSync');
    expect(Uri.parse(everSyncUrl).isScheme('https'), isTrue);
  });
}
