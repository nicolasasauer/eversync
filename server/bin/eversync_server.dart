import 'dart:io';

import 'package:eversync_server/eversync_server.dart';

Future<void> main(List<String> arguments) async {
  exitCode = await runCli(arguments);
}
