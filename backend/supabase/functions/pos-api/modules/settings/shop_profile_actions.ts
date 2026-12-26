import type { Ctx } from "../../shared/types.ts";
import { json, rpcFailure, str } from "../../shared/helpers.ts";

// Shop profile: the optional owner-set header printed on documents.
// get_shop_profile is readable by any signed-in user; save_shop_profile is
// OWNER_ONLY in authorization.ts and re-checked inside pos_save_shop_profile.

function rpcJson(data: any): any {
  return typeof data === "string" ? JSON.parse(data) : (data ?? {});
}

export async function getShopProfile(db: any, ctx: Ctx, _body: any) {
  const { data, error } = await db.rpc("pos_get_shop_profile", {
    p_customer: ctx.customerId,
  });
  if (error) return rpcFailure(error.message);
  const res = rpcJson(data);
  return json({ ok: true, shop_profile: res.shop_profile ?? null });
}

export async function saveShopProfile(db: any, ctx: Ctx, body: any) {
  const raw = body?.shop_profile;
  if (raw == null || typeof raw !== "object") {
    return json({ ok: false, error: "Shop profile is missing." }, 400);
  }
  const profile = {
    id: "shop",
    name: str(raw.name) || null,
    phone: str(raw.phone) || null,
    address: str(raw.address) || null,
    tin: str(raw.tin) || null,
    footer_note: str(raw.footer_note) || null,
    logo_base64: str(raw.logo_base64) || null,
    banks: str(raw.banks) || null,
  };
  const { data, error } = await db.rpc("pos_save_shop_profile", {
    p_customer: ctx.customerId,
    p_user: ctx.userId,
    p_profile: profile,
  });
  if (error) return rpcFailure(error.message);
  const res = rpcJson(data);
  return json({ ok: true, shop_profile: res.shop_profile ?? null });
}
