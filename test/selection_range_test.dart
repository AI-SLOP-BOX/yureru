import 'package:flutter_test/flutter_test.dart';
import 'package:yureru/presentation/selection_range.dart';

void main() {
  test('shift click selects the inclusive range from the anchor', () {
    final selected = <String>{};
    final order = ['a', 'b', 'c', 'd'];
    String? anchor;

    anchor = toggleSelectionInRange(
      selected: selected,
      order: order,
      id: 'b',
      anchor: anchor,
    );
    expect(selected, ['b']);

    anchor = toggleSelectionInRange(
      selected: selected,
      order: order,
      id: 'd',
      anchor: anchor,
      shift: true,
    );
    expect(selected, {'b', 'c', 'd'});
    expect(anchor, 'd');

    anchor = toggleSelectionInRange(
      selected: selected,
      order: order,
      id: 'b',
      anchor: anchor,
    );
    expect(selected, {'c', 'd'});
  });
}
