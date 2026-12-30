import { assertEquals } from "jsr:@std/assert@1";
import { pickQuantityFor } from "../modules/sales/auto_picklist.ts";

Deno.test("warehouse quantities retain exact fractions", () => {
  for (
    const [billed, factor, qty, scale] of [
      [1500, 1000, 1500, 1000],
      [2500, 1000, 2500, 1000],
      [1250, 1000, 1250, 1000],
      [300, 1000, 300, 1000],
      [1500, 12000, 18, 1],
      [2500, 12000, 30, 1],
      [1250, 12000, 15, 1],
      [300, 12000, 3600, 1000],
      [1250, 10000, 12500, 1000],
      [2147483500, 1000, 2147484, 1],
    ]
  ) {
    const product = factor === 1000 ? { unit: "kg", pack_units_json: null } : {
      unit: "Carton",
      pack_units_json: JSON.stringify([{
        unit: "Piece",
        factor_milliunits: factor,
      }]),
    };
    const pick = pickQuantityFor(billed, factor, product);
    assertEquals([pick.qty, pick.scale], [qty, scale]);
  }
  const carton = {
    unit: "Carton",
    pack_units_json: '[{"unit":"Piece","factor_milliunits":12000}]',
  };
  assertEquals(pickQuantityFor(1000, 12000, carton, true), {
    qty: 12,
    scale: 1,
    unit: "Piece",
  });
});
