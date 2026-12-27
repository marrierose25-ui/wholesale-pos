/// Home/Giveaway goods are free, but the person may still pay something.
/// That money becomes the sale's total, so the drawer, the bank and the
/// reports count it like any other sale.
abstract final class GiveawayMath {
  /// Spreads [paid] over the lines by their normal value (evenly when no line
  /// has one). Each line's price and discount give exactly its share, so the
  /// lines always add up to [paid]. [paid] stays below 90 billion Br, above
  /// which a web build can no longer count exactly.
  static List<({int unitPrice, int discount, int total})> spread(
    int paid,
    List<({int quantityMilliunits, int normalMinor})> lines,
  ) {
    final whole = lines.fold(0, (sum, l) => sum + l.normalMinor);
    final result = <({int unitPrice, int discount, int total})>[];
    var before = 0;
    var given = 0;
    for (final line in lines) {
      before += whole == 0 ? 1 : line.normalMinor;
      final upTo =
          (BigInt.from(paid) *
                  BigInt.from(before) ~/
                  BigInt.from(whole == 0 ? lines.length : whole))
              .toInt();
      final share = upTo - given;
      given = upTo;
      final qty = line.quantityMilliunits;
      // Rounded up, so the line is never worth less than its share.
      final price = (share * 1000 + qty - 1) ~/ qty;
      result.add((
        unitPrice: price,
        discount: (price * qty + 500) ~/ 1000 - share,
        total: share,
      ));
    }
    return result;
  }
}
