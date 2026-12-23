// Run in CI: flutter test tool/footprint_test.dart
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:smart_money_trader/footprint.dart';

/// 3000 trades, one per second, served 500 at a time like an exchange.
class FakeTrades implements TradeSource {
  final List<Trade> all = <Trade>[
    for (var i = 0; i < 3000; i++)
      Trade(i + 1, 1700000000000 + i * 1000, 100.0 + (i % 37) * 0.1,
          1.0 + i % 3, i % 2 == 0),
  ];

  @override
  String get name => 'Fake';

  @override
  Duration get pause => Duration.zero;

  @override
  int get budget => 10;

  @override
  Future<List<Trade>> page(String symbol, {int? before}) async {
    final older =
        all.where((t) => before == null || t.id < before).toList();
    return older.sublist(older.length > 500 ? older.length - 500 : 0);
  }
}

class DeadTrades extends FakeTrades {
  @override
  Future<List<Trade>> page(String symbol, {int? before}) async =>
      throw Exception('blocked');
}

void main() {
  test('volumes are split by price row and aggressor side', () {
    final c = buildCandles(const <Trade>[
      Trade(1, 0, 10.0, 2, true),
      Trade(2, 1, 10.4, 3, false),
      Trade(3, 2, 11.0, 5, true),
      Trade(4, 60000, 11.0, 1, false),
    ], 60000, 1);
    expect(c.length, 2);
    expect(c.first.partial, isTrue);
    expect(c.last.partial, isFalse);
    expect(c.first.cells[10]!.buy, 2);
    expect(c.first.cells[10]!.sell, 3);
    expect(c.first.cells[11]!.buy, 5);
    expect(c.first.delta, 4);
    expect(c.first.poc, 10);
    expect(c.first.close, 11.0);
  });

  test('diagonal imbalance needs a 3x difference', () {
    final c = buildCandles(const <Trade>[
      Trade(1, 0, 10, 1, false),
      Trade(2, 1, 11, 9, true),
    ], 60000, 1)
        .single;
    expect(c.imbalance(11), 1); // 9 bought against 1 sold below
    expect(c.imbalance(10), 0); // 1 sold is below the noise floor
  });

  test('exchange rows are read with the right aggressor side', () {
    final b = BinanceTrades.parse(<dynamic>[
      <String, dynamic>{'a': 7, 'T': 5, 'p': '1.5', 'q': '2', 'm': true},
    ]).single;
    expect(b.buy, isFalse);
    final o = OkxTrades.parse(<dynamic>[
      <String, dynamic>{
        'tradeId': '9',
        'ts': '6',
        'px': '1.5',
        'sz': '2',
        'side': 'buy'
      },
      <String, dynamic>{
        'tradeId': '8',
        'ts': '5',
        'px': '1.4',
        'sz': '1',
        'side': 'sell'
      },
    ]);
    expect(o.first.id, 8);
    expect(o.last.buy, isTrue);
  });

  test('row size and volume formatting', () {
    expect(niceStep(0.13), closeTo(0.2, 1e-12));
    expect(niceStep(7), 10);
    expect(fmtVol(1500), '1.5K');
    expect(fmtVol(0), '0');
  });

  List<Trade> flow(int buys, int sells) => <Trade>[
        for (var i = 0; i < buys + sells; i++)
          Trade(i, i * 100, 100, 1, i < buys),
      ];

  test('flow verdict follows delta and refuses thin data', () {
    expect(FlowCheck.of(flow(80, 20)).verdict(true), Verdict.support);
    expect(FlowCheck.of(flow(80, 20)).verdict(false), Verdict.against);
    expect(FlowCheck.of(flow(52, 48)).verdict(true), Verdict.unclear);
    expect(FlowCheck.of(flow(10, 0)).verdict(true), Verdict.noData);
    expect(FlowCheck.of(<Trade>[]).verdict(true), Verdict.noData);
  });

  test('price note warns about a trade that is already over', () {
    const buy = Levels(isBuy: true, entry: 100, sl: 95, tp: 110);
    const sell = Levels(isBuy: false, entry: 100, sl: 105, tp: 90);
    expect(const FlowCheck(price: 94).priceNote(buy), contains('SL'));
    expect(const FlowCheck(price: 111).priceNote(buy), contains('TP'));
    expect(const FlowCheck(price: 89).priceNote(sell), contains('TP'));
    expect(const FlowCheck(price: 101).priceNote(buy), contains('+1.00%'));
  });

  testWidgets('signal badge and chart levels', (tester) async {
    FlowLoader.clear();
    FlowLoader.sources = <TradeSource>[DeadTrades(), FakeTrades()];
    const levels = Levels(isBuy: true, entry: 101, sl: 99, tp: 120);
    await tester.pumpWidget(const MaterialApp(
      home: Scaffold(body: FlowBadge(symbol: 'AAAUSDT', levels: levels)),
    ));
    for (var i = 0; i < 5; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(find.textContaining('Delta'), findsOneWidget);

    await tester.pumpWidget(MaterialApp(
      home: FootprintScreen(
        levels: levels,
        sources: <TradeSource>[FakeTrades()],
      ),
    ));
    for (var i = 0; i < 20; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('screen falls back, loads and paints', (tester) async {
    await tester.pumpWidget(MaterialApp(
      home: FootprintScreen(
        sources: <TradeSource>[DeadTrades(), FakeTrades()],
      ),
    ));
    for (var i = 0; i < 20; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(find.textContaining('Fake • 3000 trade'), findsOneWidget);
    expect(tester.takeException(), isNull);

    await tester.drag(find.byKey(const Key('footprint')), const Offset(200, 40));
    await tester.tap(find.text('5m'));
    await tester.pump(const Duration(seconds: 6)); // one live poll
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('every source failing shows why', (tester) async {
    await tester.pumpWidget(MaterialApp(
      home: FootprintScreen(sources: <TradeSource>[DeadTrades()]),
    ));
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.textContaining('load hoy nai'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });
}
