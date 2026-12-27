import 'package:fl_clash/common/common.dart';
import 'package:fl_clash/common/ios_logs.dart';
import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/models/models.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('iOS lifecycle diagnostics discard raw errors before export', () async {
    const message = 'Core session lost: https://user:pass@host/path?token=abc';
    final warning = Log.app(
      '[APP] ${iosLogMessage(message)}',
    ).copyWith(logLevel: LogLevel.warning);
    expect(warning.payload, '[APP] Core session lost');
    expect(iosLogMessage('ordinary message'), 'ordinary message');
    final history = appendIosLogs(FixedList<Log>(maxLogsLength), [
      warning,
      for (var i = 0; i <= maxLogsLength; i++) Log.app('info $i'),
    ]);
    expect(history.length, maxLogsLength);
    expect(history.list.first, same(warning));
    expect(history.list.last.payload, 'info $maxLogsLength');
    final exported = await encodeLogsTask(history.list);
    expect(exported, contains('Core session lost'));
    expect(exported, isNot(contains('user:pass')));
    expect(exported, isNot(contains('token=')));
  });

  test('a warning flood still leaves room for recent activity', () {
    var history = FixedList<Log>(4);
    for (var i = 0; i < 10; i++) {
      history = appendIosLogs(history, [
        Log.app('[APP] Core session lost').copyWith(logLevel: LogLevel.warning),
      ]);
    }
    history = appendIosLogs(history, [Log.app('latest')]);
    expect(history.length, 4);
    expect(history.list.last.payload, 'latest');
  });
}
