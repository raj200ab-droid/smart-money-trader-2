// =====================================================================
// FOOTPRINT CHART
//
// Built from individual trades: for every candle, how much aggressive
// selling (left) and aggressive buying (right) happened at each price.
// Display only - it does not feed the signal engine or the backtest.
// =====================================================================

import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;

import 'main.dart' show K, fmtPrice;

/// One executed trade. [buy] is true when the taker (aggressor) bought.
class Trade {
  const Trade(this.id, this.time, this.price, this.qty, this.buy);

  final int id;
  final int time; // ms since epoch
  final double price;
  final double qty; // base coin
  final bool buy;
}

/// A place that can page through trades from newest to oldest.
abstract class TradeSource {
  String get name;

  /// Pause between two requests, to stay under the rate limit.
  Duration get pause;

  /// Requests spent on one load before the user has to ask for more.
  int get budget;

  /// Trades with an id below [before] (newest ones when null), oldest first.
  Future<List<Trade>> page(String symbol, {int? before});
}

Future<dynamic> _get(String url) async {
  final r =
      await http.get(Uri.parse(url)).timeout(const Duration(seconds: 12));
  if (r.statusCode != 200) throw Exception('HTTP ${r.statusCode}');
  return json.decode(r.body);
}

class BinanceTrades implements TradeSource {
  static const List<String> _hosts = <String>[
    'https://data-api.binance.vision',
    'https://api.binance.com',
    'https://api1.binance.com',
  ];

  int _host = 0;

  @override
  String get name => 'Binance';

  @override
  Duration get pause => const Duration(milliseconds: 60);

  @override
  int get budget => 30; // x1000 trades

  static List<Trade> parse(List<dynamic> rows) => rows.map((dynamic row) {
        final m = row as Map<String, dynamic>;
        return Trade(
          (m['a'] as num).toInt(),
          (m['T'] as num).toInt(),
          double.parse(m['p'].toString()),
          double.parse(m['q'].toString()),
          // m == true: the buyer was the maker, so the taker sold.
          m['m'] != true,
        );
      }).toList();

  @override
  Future<List<Trade>> page(String symbol, {int? before}) async {
    if (before != null && before <= 0) return <Trade>[];
    final from = before == null ? '' : '&fromId=${max(0, before - 1000)}';
    Object? last;
    for (var n = 0; n < _hosts.length; n++) {
      final i = (_host + n) % _hosts.length;
      try {
        final data = await _get('${_hosts[i]}/api/v3/aggTrades'
            '?symbol=$symbol&limit=1000$from') as List<dynamic>;
        _host = i;
        final list = parse(data);
        if (before != null) list.removeWhere((t) => t.id >= before);
        return list;
      } catch (e) {
        last = e;
      }
    }
    throw Exception('Binance: $last');
  }
}

class OkxTrades implements TradeSource {
  @override
  String get name => 'OKX';

  @override
  Duration get pause => const Duration(milliseconds: 120);

  @override
  int get budget => 60; // x100 trades

  /// OKX sends newest first; we return oldest first.
  static List<Trade> parse(List<dynamic> rows) => rows.reversed.map((dynamic r) {
        final m = r as Map<String, dynamic>;
        return Trade(
          int.parse(m['tradeId'].toString()),
          int.parse(m['ts'].toString()),
          double.parse(m['px'].toString()),
          double.parse(m['sz'].toString()),
          m['side'] == 'buy', // taker side
        );
      }).toList();

  @override
  Future<List<Trade>> page(String symbol, {int? before}) async {
    final inst = '${symbol.substring(0, symbol.length - 4)}-USDT';
    final after = before == null ? '' : '&after=$before';
    final res = await _get('https://www.okx.com/api/v5/market/history-trades'
        '?instId=$inst&limit=100$after') as Map<String, dynamic>;
    if (res['code'] != '0') throw Exception('OKX: ${res['msg']}');
    return parse(res['data'] as List<dynamic>);
  }
}

// ------------------------------------------------------------ aggregation

class Cell {
  double sell = 0;
  double buy = 0;
  double get total => sell + buy;
}

class FootCandle {
  FootCandle(this.openTime, double price)
      : open = price,
        high = price,
        low = price,
        close = price;

  final int openTime;
  final double open;
  double high;
  double low;
  double close;
  double buy = 0;
  double sell = 0;

  /// True when older trades of this candle have not been downloaded.
  bool partial = false;

  /// Price row index (price / step, rounded down) -> volumes.
  final Map<int, Cell> cells = <int, Cell>{};

  double get delta => buy - sell;

  /// Row with the most volume (point of control).
  int get poc {
    var best = cells.keys.first;
    for (final e in cells.entries) {
      if (e.value.total > cells[best]!.total) best = e.key;
    }
    return best;
  }

  /// Diagonal imbalance: buyers at this row against sellers one row below,
  /// sellers at this row against buyers one row above. 1 = buy side,
  /// -1 = sell side, 0 = none. Small rows are ignored as noise.
  int imbalance(int row, {double ratio = 3}) {
    final c = cells[row];
    if (c == null) return 0;
    final floor = (buy + sell) / cells.length / 2;
    final low0 = (low / _step + 1e-9).floor();
    final high0 = (high / _step + 1e-9).floor();
    if (row > low0 &&
        c.buy >= floor &&
        c.buy >= ratio * (cells[row - 1]?.sell ?? 0)) {
      return 1;
    }
    if (row < high0 &&
        c.sell >= floor &&
        c.sell >= ratio * (cells[row + 1]?.buy ?? 0)) {
      return -1;
    }
    return 0;
  }

  double _step = 1;
}

/// Groups [trades] (oldest first) into candles of [tfMs] with rows [step]
/// wide. When [complete] is false the oldest candle is missing trades.
List<FootCandle> buildCandles(
  List<Trade> trades,
  int tfMs,
  double step, {
  bool complete = false,
}) {
  final out = <FootCandle>[];
  for (final t in trades) {
    final open = t.time - t.time % tfMs;
    if (out.isEmpty || out.last.openTime != open) {
      out.add(FootCandle(open, t.price).._step = step);
    }
    final c = out.last;
    c.high = max(c.high, t.price);
    c.low = min(c.low, t.price);
    c.close = t.price;
    final cell =
        c.cells.putIfAbsent((t.price / step + 1e-9).floor(), () => Cell());
    if (t.buy) {
      cell.buy += t.qty;
      c.buy += t.qty;
    } else {
      cell.sell += t.qty;
      c.sell += t.qty;
    }
  }
  if (out.isNotEmpty && !complete) out.first.partial = true;
  return out;
}

/// Rounds up to 1, 2 or 5 times a power of ten.
double niceStep(double raw) {
  if (raw <= 0) return 1e-8;
  final p = pow(10, (log(raw) / ln10).floor()).toDouble();
  for (final m in <double>[1, 2, 5]) {
    if (raw <= m * p) return m * p;
  }
  return 10 * p;
}

/// Row height that gives a typical candle about a dozen rows.
double autoStep(List<Trade> trades, int tfMs) {
  final ranges = buildCandles(trades, tfMs, 1)
      .map((c) => c.high - c.low)
      .where((r) => r > 0)
      .toList()
    ..sort();
  if (ranges.isEmpty) {
    return niceStep(trades.isEmpty ? 1 : trades.last.price * 0.0001);
  }
  return niceStep(ranges[ranges.length ~/ 2] / 12);
}

String fmtVol(double v) {
  if (v >= 1e9) return '${(v / 1e9).toStringAsFixed(1)}B';
  if (v >= 1e6) return '${(v / 1e6).toStringAsFixed(1)}M';
  if (v >= 1e3) return '${(v / 1e3).toStringAsFixed(1)}K';
  if (v >= 100) return v.toStringAsFixed(0);
  if (v >= 1) return v.toStringAsFixed(1);
  if (v == 0) return '0';
  return v.toStringAsFixed(v >= 0.01 ? 2 : 4);
}

// ----------------------------------------------------------------- screen

class FootprintScreen extends StatefulWidget {
  const FootprintScreen({Key? key, this.symbol = 'BTCUSDT', this.sources})
      : super(key: key);

  final String symbol;

  /// Tried in order; replaced by fakes in tests.
  final List<TradeSource>? sources;

  @override
  State<FootprintScreen> createState() => _FootprintState();
}

class _FootprintState extends State<FootprintScreen> {
  static const Map<String, int> _frames = <String, int>{
    '1m': 60000,
    '5m': 300000,
    '15m': 900000,
  };
  static const int _wanted = 20; // candles per load
  static const int _maxTrades = 150000;

  late final List<TradeSource> _sources =
      widget.sources ?? <TradeSource>[BinanceTrades(), OkxTrades()];
  late final TextEditingController _input =
      TextEditingController(text: widget.symbol);

  late String _symbol = widget.symbol;
  String _tf = '1m';
  TradeSource? _source;
  List<Trade> _trades = <Trade>[];
  List<FootCandle> _candles = <FootCandle>[];
  double _step = 0;
  bool _complete = false; // reached the first trade ever
  bool _busy = false;
  String _msg = '';
  int _run = 0; // bumps on reload so stale requests are dropped
  Timer? _timer;

  double _dx = 0; // pixels scrolled back into history
  double _dy = 0; // pixels moved away from the last price

  @override
  void initState() {
    super.initState();
    _reload();
    _timer = Timer.periodic(const Duration(seconds: 5), (_) => _poll());
  }

  @override
  void dispose() {
    _run++;
    _timer?.cancel();
    _input.dispose();
    super.dispose();
  }

  void _rebuild() {
    if (_step == 0 && _trades.isNotEmpty) {
      _step = autoStep(_trades, _frames[_tf]!);
    }
    _candles = _trades.isEmpty
        ? <FootCandle>[]
        : buildCandles(_trades, _frames[_tf]!, _step, complete: _complete);
  }

  Future<void> _reload() async {
    final run = ++_run;
    setState(() {
      _source = null;
      _trades = <Trade>[];
      _candles = <FootCandle>[];
      _step = 0;
      _complete = false;
      _busy = true;
      _dx = 0;
      _dy = 0;
      _msg = '$_symbol trade load hocche...';
    });

    final errors = <String>[];
    for (final source in _sources) {
      try {
        final first = await source.page(_symbol);
        if (run != _run) return;
        if (first.isEmpty) {
          errors.add('${source.name}: kono trade nei');
          continue;
        }
        _source = source;
        _trades = first;
        break;
      } catch (e) {
        if (run != _run) return;
        errors.add('${source.name}: $e');
      }
    }

    if (_source == null) {
      var why = errors.join(' | ');
      if (why.length > 160) why = '${why.substring(0, 160)}...';
      setState(() {
        _busy = false;
        _msg = '$_symbol load hoy nai. $why';
      });
      return;
    }
    await _older(run, pickStep: true);
  }

  /// Walks back in time until [_wanted] more candles are complete or the
  /// request budget of the source is spent.
  Future<void> _older(int run, {bool pickStep = false}) async {
    final source = _source!;
    final ms = _frames[_tf]!;
    final oldest = _trades.first.time;
    final target = oldest - oldest % ms - _wanted * ms;
    setState(() {
      _busy = true;
      _rebuild();
    });
    var error = '';
    try {
      for (var n = 0; n < source.budget; n++) {
        if (_complete || _trades.first.time < target) break;
        if (_trades.length >= _maxTrades) break;
        if (source.pause > Duration.zero) {
          await Future<void>.delayed(source.pause);
        }
        if (run != _run) return;
        final batch = await source.page(_symbol, before: _trades.first.id);
        if (run != _run) return;
        if (batch.isEmpty) {
          _complete = true;
        } else {
          _trades.insertAll(0, batch);
        }
        setState(() => _msg = '${_trades.length} trade load holo...');
      }
    } catch (e) {
      if (run != _run) return;
      error = ' (purono data ar ashlo na)';
    }
    setState(() {
      // The first load picks the row size from everything it fetched.
      if (pickStep) _step = 0;
      _rebuild();
      _busy = false;
      _msg = '${source.name} • ${_trades.length} trade$error';
    });
  }

  /// Appends trades that happened since the last request.
  Future<void> _poll() async {
    final source = _source;
    if (source == null || _busy || _trades.isEmpty) return;
    final run = _run;
    _busy = true;
    try {
      final newest = _trades.last.id;
      var fresh = await source.page(_symbol);
      // Page backwards until the new block touches what we already have.
      var pages = 0;
      while (fresh.isNotEmpty && fresh.first.id > newest + 1 && pages < 10) {
        if (run != _run) return;
        final more = await source.page(_symbol, before: fresh.first.id);
        if (more.isEmpty || more.last.id <= newest) {
          fresh.insertAll(0, more);
          break;
        }
        fresh.insertAll(0, more);
        pages++;
      }
      if (run != _run) return;
      if (pages >= 10) {
        // Too far behind (app was in the background): start again rather
        // than show candles with a hole in the middle.
        _busy = false;
        await _reload();
        return;
      }
      fresh = fresh.where((t) => t.id > newest).toList();
      setState(() {
        _busy = false;
        if (fresh.isEmpty) return;
        _trades.addAll(fresh);
        if (_trades.length > _maxTrades) {
          _trades.removeRange(0, _trades.length - _maxTrades);
          _complete = false;
        }
        _rebuild();
        _msg = '${source.name} • ${_trades.length} trade • live';
      });
    } catch (_) {
      if (run == _run && mounted) {
        setState(() => _msg = '${source.name} • live update atke ache');
      }
    } finally {
      if (run == _run) _busy = false;
    }
  }

  void _open() {
    var s = _input.text.trim().toUpperCase();
    if (s.isEmpty) return;
    if (!s.endsWith('USDT')) s = '${s}USDT';
    _input.text = s;
    _symbol = s;
    FocusScope.of(context).unfocus();
    _reload();
  }

  void _zoom(double factor) {
    if (_step == 0) return;
    setState(() {
      _step = niceStep(_step * factor);
      _dy = 0;
      _rebuild();
    });
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: K.bg,
      appBar: AppBar(
        backgroundColor: K.panel,
        title: Text(
          'Footprint • $_symbol',
          style: const TextStyle(color: K.text, fontSize: 16),
        ),
        actions: <Widget>[
          IconButton(
            icon: const Icon(Icons.refresh, color: K.text),
            tooltip: 'Reload',
            onPressed: _reload,
          ),
        ],
      ),
      body: SafeArea(
        child: Column(
          children: <Widget>[
            _controls(),
            Expanded(child: _chart()),
            const Padding(
              padding: EdgeInsets.symmetric(horizontal: 10, vertical: 6),
              child: Text(
                'Ghore: sell × buy. Sobuj/lal ghor = 3x imbalance, holud '
                'border = POC. CVD shudhu load howa candle-er jog. * = '
                'asompurno candle. Signal score-e eta use hoy na.',
                style: TextStyle(color: K.muted, fontSize: 10, height: 1.3),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _controls() {
    return Container(
      color: K.panel,
      padding: const EdgeInsets.fromLTRB(10, 4, 10, 6),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Row(
            children: <Widget>[
              Expanded(
                child: TextField(
                  controller: _input,
                  style: const TextStyle(color: K.text, fontSize: 14),
                  textCapitalization: TextCapitalization.characters,
                  onSubmitted: (_) => _open(),
                  decoration: const InputDecoration(
                    isDense: true,
                    hintText: 'BTCUSDT',
                  ),
                ),
              ),
              TextButton(onPressed: _open, child: const Text('Open')),
            ],
          ),
          Wrap(
            spacing: 6,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: <Widget>[
              for (final tf in _frames.keys)
                ChoiceChip(
                  label: Text(tf),
                  selected: _tf == tf,
                  onSelected: (_) => setState(() {
                    _tf = tf;
                    _step = 0;
                    _dx = 0;
                    _dy = 0;
                    _rebuild();
                  }),
                ),
              IconButton(
                icon: const Icon(Icons.zoom_in, color: K.text, size: 20),
                tooltip: 'Soru price row',
                onPressed: () => _zoom(0.45),
              ),
              IconButton(
                icon: const Icon(Icons.zoom_out, color: K.text, size: 20),
                tooltip: 'Mota price row',
                onPressed: () => _zoom(1.5),
              ),
              TextButton(
                onPressed: _busy || _source == null || _complete
                    ? null
                    : () => _older(_run),
                child: const Text('Aro purono'),
              ),
            ],
          ),
          Text(
            _step > 0 ? '$_msg • row ${fmtPrice(_step)}' : _msg,
            style: const TextStyle(color: K.muted, fontSize: 11),
          ),
        ],
      ),
    );
  }

  Widget _chart() {
    if (_candles.isEmpty) {
      return Center(
        child: _busy
            ? const CircularProgressIndicator(color: K.green)
            : const Text('Data nei', style: TextStyle(color: K.muted)),
      );
    }
    return LayoutBuilder(
      builder: (context, box) => GestureDetector(
        onPanUpdate: (d) => setState(() {
          final maxDx = max(
            0.0,
            _candles.length * FootprintPainter.colW -
                (box.maxWidth - FootprintPainter.axisW),
          );
          _dx = (_dx + d.delta.dx).clamp(0.0, maxDx).toDouble();
          _dy += d.delta.dy;
        }),
        onDoubleTap: () => setState(() {
          _dx = 0;
          _dy = 0;
        }),
        child: CustomPaint(
          key: const Key('footprint'),
          size: Size(box.maxWidth, box.maxHeight),
          painter: FootprintPainter(_candles, _step, _dx, _dy),
        ),
      ),
    );
  }
}

// ---------------------------------------------------------------- painter

class FootprintPainter extends CustomPainter {
  FootprintPainter(this.candles, this.step, this.dx, this.dy);

  static const double colW = 108;
  static const double rowH = 17;
  static const double axisW = 64;
  static const double footH = 46;

  final List<FootCandle> candles;
  final double step;
  final double dx;
  final double dy;

  void _text(
    Canvas canvas,
    String value,
    Offset center,
    Color color, {
    double size = 9.5,
  }) {
    final p = TextPainter(
      text: TextSpan(
        text: value,
        style: TextStyle(color: color, fontSize: size),
      ),
      textDirection: TextDirection.ltr,
    )..layout();
    p.paint(canvas, center - Offset(p.width / 2, p.height / 2));
  }

  @override
  void paint(Canvas canvas, Size size) {
    final plot = Rect.fromLTRB(0, 0, size.width - axisW, size.height - footH);
    final lastRow = (candles.last.close / step + 1e-9).floor();
    // Top edge of a row on screen; the last price sits in the middle.
    double top(int row) =>
        plot.height / 2 - rowH / 2 - (row - lastRow) * rowH + dy;
    // Left edge of a candle column; the newest sits on the right.
    double left(int i) => plot.right - (candles.length - i) * colW + dx;

    final line = Paint()..color = K.line;
    final visible = <int>[
      for (var i = 0; i < candles.length; i++)
        if (left(i) < plot.right && left(i) + colW > 0) i,
    ];

    canvas.save();
    canvas.clipRect(plot);
    for (final i in visible) {
      final c = candles[i];
      final x = left(i);
      final color = c.close >= c.open ? K.green : K.red;
      int rowOf(double price) => (price / step + 1e-9).floor();

      // Thin candle on the left edge of the column.
      canvas.drawLine(
        Offset(x + 6, top(rowOf(c.high))),
        Offset(x + 6, top(rowOf(c.low)) + rowH),
        Paint()..color = color,
      );
      final a = top(rowOf(c.open)) + rowH / 2;
      final b = top(rowOf(c.close)) + rowH / 2;
      canvas.drawRect(
        Rect.fromLTRB(x + 3, min(a, b), x + 9, max(a, b) + 1),
        Paint()..color = color,
      );

      final poc = c.poc;
      for (final e in c.cells.entries) {
        final y = top(e.key);
        if (y > plot.bottom || y + rowH < 0) continue;
        final r = Rect.fromLTWH(x + 12, y + 0.5, colW - 16, rowH - 1);
        final imb = c.imbalance(e.key);
        canvas.drawRect(
          r,
          Paint()
            ..color = imb > 0
                ? K.green.withOpacity(0.35)
                : imb < 0
                    ? K.red.withOpacity(0.35)
                    : K.panel2,
        );
        if (e.key == poc) {
          canvas.drawRect(
            r,
            Paint()
              ..color = K.orange
              ..style = PaintingStyle.stroke,
          );
        }
        _text(canvas, '${fmtVol(e.value.sell)} × ${fmtVol(e.value.buy)}',
            r.center, K.text);
      }
    }
    canvas.restore();

    // Price axis.
    canvas.save();
    canvas.clipRect(Rect.fromLTRB(plot.right, 0, size.width, plot.bottom));
    final first = lastRow + ((dy - plot.height / 2) / rowH).floor() - 1;
    final count = (plot.height / rowH).ceil() + 3;
    for (var row = first; row < first + count; row++) {
      if (row < 0) continue;
      _text(
        canvas,
        fmtPrice(row * step),
        Offset(plot.right + axisW / 2, top(row) + rowH / 2),
        row == lastRow ? K.blue : K.muted,
      );
    }
    canvas.restore();

    // Delta and cumulative delta under every candle.
    canvas.drawLine(plot.bottomLeft, Offset(size.width, plot.bottom), line);
    canvas.drawLine(plot.topRight, Offset(plot.right, size.height), line);
    canvas.save();
    canvas.clipRect(Rect.fromLTRB(0, plot.bottom, plot.right, size.height));
    var cvd = 0.0;
    var next = 0;
    for (final i in visible) {
      while (next <= i) {
        cvd += candles[next++].delta;
      }
      final c = candles[i];
      final x = left(i) + colW / 2;
      final t = DateTime.fromMillisecondsSinceEpoch(c.openTime);
      String two(int n) => n.toString().padLeft(2, '0');
      String signed(double v) => '${v >= 0 ? '+' : '-'}${fmtVol(v.abs())}';
      _text(canvas, 'Δ ${signed(c.delta)}', Offset(x, plot.bottom + 9),
          c.delta >= 0 ? K.green : K.red, size: 10);
      _text(canvas, 'CVD ${signed(cvd)}', Offset(x, plot.bottom + 23),
          cvd >= 0 ? K.green : K.red);
      _text(
          canvas,
          '${two(t.hour)}:${two(t.minute)}${c.partial ? ' *' : ''}',
          Offset(x, plot.bottom + 37),
          K.muted);
    }
    canvas.restore();
    _text(canvas, 'Δ / CVD', Offset(plot.right + axisW / 2, plot.bottom + 16),
        K.muted);
  }

  @override
  bool shouldRepaint(FootprintPainter old) =>
      old.candles != candles || old.dx != dx || old.dy != dy;
}
