import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';
import 'package:streampath/presentation/widgets/film_graph_inertia.dart';

void main() {
  test('惯性按指数衰减并在 restDelta 内停止', () {
    const inertia = FilmGraphInertia(
      from: Offset(10, 20),
      direction: Offset(1, 0),
      amplitude: 300,
    );
    expect(inertia.positionAt(0), const Offset(10, 20));
    expect(inertia.positionAt(-1), const Offset(10, 20));
    expect(
      inertia.positionAt(FilmGraphInertia.defaultTimeConstant).dx,
      closeTo(10 + 300 * (1 - math.exp(-1)), .01),
    );
    expect(
      inertia.remainingAt(FilmGraphInertia.defaultTimeConstant),
      closeTo(300 * math.exp(-1), .01),
    );
    final end =
        FilmGraphInertia.defaultTimeConstant *
        math.log(300 / FilmGraphInertia.restDelta);
    expect(inertia.doneAt(end), isTrue);
    expect(inertia.doneAt(end - .01), isFalse);
    expect(inertia.positionAt(end).dx, closeTo(309.5, .6));
    expect(inertia.positionAt(end * 2).dx, closeTo(309.5, .6));
  });

  test('惯性参数与 Folia Bravais 墙一致', () {
    expect(FilmGraphInertia.power, .3);
    expect(FilmGraphInertia.defaultTimeConstant, .28);
    expect(FilmGraphInertia.restDelta, .5);
    expect(FilmGraphInertia.minSpeed, 40);
    expect(FilmGraphInertia.maxSpeed, 4000);
    expect(FilmGraphInertia.staleRelease, const Duration(milliseconds: 80));
  });
}
