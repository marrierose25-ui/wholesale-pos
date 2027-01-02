import { pickQuantityFor } from "../modules/sales/auto_picklist.ts";

// The same numbers as frontend/test/core/every_amount_test.dart.
Deno.test("Warehouse is asked for every amount exactly", () => {
  for (
    const size of [
      1000,
      333,
      1500,
      2000,
      6000,
      7000,
      12000,
      24000,
      25000,
      48000,
      50000,
      84000,
      100000,
      144000,
      999999,
    ]
  ) {
    const product = {
      unit: "Carton",
      pack_units_json: JSON.stringify([
        { unit: "Piece", factor_milliunits: size },
      ]),
    };
    for (let sold = 1; sold <= 20000; sold++) {
      const pick = pickQuantityFor(sold, size, product);
      const asked = BigInt(pick.qty) * BigInt(1000 / pick.scale);
      const small = (n: bigint) => (n * BigInt(size) * 2n + 1000n) / 2000n;
      const given = pick.unit === "Carton" ? small(asked) : asked;
      if (given !== small(BigInt(sold))) {
        throw new Error(`${sold} of ${size}: ${JSON.stringify(pick)}`);
      }
    }
  }
});
