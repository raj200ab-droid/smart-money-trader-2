// Run in CI: flutter test tool/engine_test.dart
import 'package:flutter_test/flutter_test.dart';
import 'package:smart_money_trader/main.dart';

void main() {
  test('the forming candle is dropped and closeTime is filled in', () {
    Candle at(int openTime) => Candle(
          openTime: openTime,
          closeTime: openTime, // what Bybit and OKX give us
          open: 1,
          high: 2,
          low: 1,
          close: 2,
          volume: 1,
        );
    final out = MarketData.closedOnly(
      <Candle>[at(0), at(900000), at(1800000)],
      '15m',
      now: 2000000,
    );
    expect(out.length, 2);
    expect(out.last.closeTime, 1799999);
  });

  test('cost grows as the stop gets tighter', () {
    expect(Backtester.costInR(100, 99), closeTo(0.3, 1e-9));
    expect(Backtester.costInR(100, 97), closeTo(0.1, 1e-9));
    expect(Backtester.costInR(100, 101), closeTo(0.3, 1e-9));
  });
}
