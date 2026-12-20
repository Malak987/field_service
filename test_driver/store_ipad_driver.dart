import 'dart:io';
import 'package:integration_test/integration_test_driver_extended.dart';

Future<void> main() async {
  final directory = Directory('build/store-ipad');
  directory.createSync(recursive: true);
  await integrationDriver(
    onScreenshot: (name, bytes, [args]) async {
      if (!RegExp(r'^[a-z0-9_]+$').hasMatch(name) || bytes.isEmpty) return false;
      await File('${directory.path}/$name.png').writeAsBytes(bytes, flush: true);
      return true;
    },
  );
}
