import type { Ctx } from "../../shared/types.ts";
import { allRows, json, strip, stripCostFields } from "../../shared/helpers.ts";

export async function listProducts(db: any, ctx: Ctx, body: any) {
  const inactive = body.inactive === true;
  // Saved names are a POS surface too. Keep the legacy action available to a
  // cashier without granting inventory management or exposing cost prices.
  const columns = ctx.canSeePurchasePrice
    ? "*"
    : "id, name, code, category, unit, pack_units_json, selling_price_minor_units, discount_price_minor_units, workers_price_minor_units, is_active, created_at, updated_at";
  const data = await allRows(() =>
    db.from("pos_products").select(columns)
      .eq("customer_id", ctx.customerId).eq("is_active", inactive ? 0 : 1)
      .order("name", { ascending: true })
  );
  const products = strip(data).map((row: any) => {
    const safe = { ...row };
    if (!ctx.canSeePurchasePrice) delete safe.bought_price_minor_units;
    // avg_cost_mm is the cost_profit-gated average, stricter than the
    // purchase-price tick above.
    if (!ctx.canSeeCosts) stripCostFields(safe);
    return safe;
  });
  return json({ ok: true, products });
}
