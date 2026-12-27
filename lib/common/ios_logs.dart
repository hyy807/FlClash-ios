import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/models/models.dart';

import 'fixed.dart';

const _events = {
  'Core start failed',
  'Core session lost',
  'The Core in the app keeps its profile',
  'The Core in the app has no resolvers',
  'Tunnel stopped with an error',
  'Tunnel start failed',
};

String iosLogMessage(String message) {
  final separator = message.indexOf(':');
  if (separator < 0) return message;
  final event = message.substring(0, separator);
  return _events.contains(event) ? event : message;
}

FixedList<Log> appendIosLogs(FixedList<Log> history, List<Log> logs) {
  return history.appendAll(
    logs,
    reserve: 16,
    retain: (log) =>
        log.logLevel == LogLevel.warning &&
        log.payload.startsWith('[APP] ') &&
        _events.contains(log.payload.substring(6)),
  );
}
