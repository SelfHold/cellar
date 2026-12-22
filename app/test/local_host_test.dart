import 'package:cellar/presentation/servers/server_dialogs.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('isLocalHost names this computer', () {
    for (final h in ['localhost', ' LocalHost ', 'db.localhost', '127.0.0.1', '127.1.2.3', '::1', '[::1]', '/run/postgresql']) {
      expect(isLocalHost(h), isTrue, reason: h);
    }
    for (final h in ['', 'db.example.com', '10.0.0.5', 'localhost.example.com', '1270.0.0.1']) {
      expect(isLocalHost(h), isFalse, reason: h);
    }
  });
}
