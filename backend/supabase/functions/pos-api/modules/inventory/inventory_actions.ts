import type { Ctx } from "../../shared/types.ts";
import { ensureCategory } from "../catalog/product_actions.ts";
import { logChange, rowOf } from "../../shared/audit_changes.ts";
import {
  allRows,
  audit,
  json,
  rpcFailure,
  str,
  strip,
  stripCostFields,
} from "../../shared/helpers.ts";

// Inventory foundation: stores and per-store product stock. Mirrors the
// native InventoryRepository contract — same validation, same rules, and
// the product+opening-stock write goes through one RPC so it is atomic.

export async function listStores(db: any, ctx: Ctx, _body: any) {
  const { data, error } = await db.from("stores").select("*")
    .eq("customer_id", ctx.customerId).is("deleted_at", null)
    .order("name", { ascending: true });
  if (error) throw new Error(error.message);
  return json({ ok: true, stores: strip(data) });
}

export async function listSellableStores(db: any, ctx: Ctx, _body: any) {
  const { data, error } = await db.from("stores")
    .select("id, name, auto_picklist")
    .eq("customer_id", ctx.customerId)
    .eq("pos_direct_deduction", true)
    .is("deleted_at", null)
    .order("name", { ascending: true });
  if (error) throw new Error(error.message);
  return json({
    ok: true,
    stores: (data ?? []).map((row: any) => ({
      id: row.id,
      name: row.name,
      auto_picklist: row.auto_picklist === true,
    })),
  });
}

// Narrow POS-authorized lookup. It deliberately selects cashier-safe catalogue
// columns only: purchase price never leaves this function. The store must be
// explicitly classified for direct deduction; no name/balance heuristic is used.
export async function searchPosProducts(db: any, ctx: Ctx, body: any) {
  const storeId = str(body.store_id);
  if (!storeId) return json({ ok: false, error: "Missing store id." }, 400);
  // "_" matches any one character: a name with a comma or bracket still hits.
  const query = str(body.query).slice(0, 100).trim().replace(/[%,()"\\]/g, "_");
  const requestedLimit = Number(body.limit);
  const limit = Number.isInteger(requestedLimit)
    ? Math.min(50, Math.max(1, requestedLimit))
    : 20;

  const { data: store, error: storeError } = await db.from("stores")
    .select("id, name")
    .eq("customer_id", ctx.customerId)
    .eq("id", storeId)
    .eq("pos_direct_deduction", true)
    .is("deleted_at", null)
    .maybeSingle();
  if (storeError) throw new Error(storeError.message);
  if (!store) {
    return json({
      ok: false,
      error: "Store is not available for POS stock deduction.",
    }, 404);
  }

  const stock = await allRows(() =>
    db.from("store_inventory")
      .select("product_id, on_hand_milliunits")
      .eq("customer_id", ctx.customerId)
      .eq("store_id", storeId)
      .is("deleted_at", null)
  );
  if (!stock.length) return json({ ok: true, matches: [] });

  // A shop can hold thousands of items, too many ids for one address line.
  const productIds = new Set(stock.map((row: any) => row.product_id));
  const products = await allRows(() => {
    const q = db.from("pos_products")
      .select(
        "id, name, code, category, unit, pack_units_json, selling_price_minor_units, discount_price_minor_units, workers_price_minor_units, is_active, created_at, updated_at",
      )
      .eq("customer_id", ctx.customerId)
      .eq("is_active", 1)
      .order("name", { ascending: true });
    return query ? q.or(`name.ilike.%${query}%,code.ilike.%${query}%`) : q;
  });
  const rows = products.filter((row: any) => productIds.has(row.id))
    .slice(0, limit);
  if (!rows.length) return json({ ok: true, matches: [] });

  const { data: images, error: imageError } = await db.from("product_images")
    .select("product_id, image_data")
    .eq("customer_id", ctx.customerId)
    .is("deleted_at", null)
    .in("product_id", rows.map((row: any) => row.id));
  if (imageError) throw new Error(imageError.message);
  const imageByProduct = new Map(
    (images ?? []).map((row: any) => [row.product_id, row.image_data]),
  );
  const stockByProduct = new Map(
    stock.map((row: any) => [row.product_id, row.on_hand_milliunits]),
  );
  const matches = rows.map((row: any) => {
    const image = imageByProduct.get(row.id);
    return {
      product: {
        id: row.id,
        name: row.name,
        code: row.code,
        category: row.category,
        unit: row.unit,
        pack_units_json: row.pack_units_json ?? null,
        selling_price_minor_units: row.selling_price_minor_units,
        discount_price_minor_units: row.discount_price_minor_units,
        workers_price_minor_units: row.workers_price_minor_units,
        is_active: row.is_active,
        created_at: row.created_at,
        updated_at: row.updated_at,
        ...(image ? { image_data: image } : {}),
      },
      store_id: store.id,
      store_name: store.name,
      on_hand_milliunits: stockByProduct.get(row.id) ?? 0,
    };
  });
  return json({ ok: true, matches });
}

export async function listInventoryConflicts(db: any, ctx: Ctx, body: any) {
  const requestedLimit = Number(body.limit);
  const limit = Number.isInteger(requestedLimit)
    ? Math.min(500, Math.max(1, requestedLimit))
    : 100;
  const status = str(body.status).toUpperCase() || "OPEN";
  const { data, error } = await db.rpc("pos_list_inventory_conflicts", {
    p_customer: ctx.customerId,
    p_user: ctx.userId,
    p_status: status,
    p_limit: limit,
  });
  if (error) return json({ ok: false, error: error.message }, 400);
  return json({ ok: true, conflicts: data ?? [] });
}

export async function resolveInventoryConflict(db: any, ctx: Ctx, body: any) {
  const conflictId = str(body.conflict_id);
  const note = str(body.note);
  const counted = body.counted_on_hand_milliunits;
  if (!conflictId || !note) {
    return json({
      ok: false,
      error: "Conflict id and resolution note required.",
    }, 400);
  }
  if (!Number.isSafeInteger(counted) || counted < 0) {
    return json({
      ok: false,
      error: "A non-negative physical stock count in milliunits is required.",
    }, 400);
  }
  const { data, error } = await db.rpc("pos_resolve_inventory_conflict", {
    p_customer: ctx.customerId,
    p_user: ctx.userId,
    p_conflict_id: conflictId,
    p_counted_on_hand_milliunits: counted,
    p_note: note,
  });
  if (error) return json({ ok: false, error: error.message }, 400);
  await audit(
    db,
    ctx.customerId,
    ctx.userId,
    "INVENTORY_CONFLICT_RESOLVED",
    `Inventory conflict ${conflictId} marked resolved.`,
  );
  return json({ ok: true, ...(data ?? {}) });
}

export async function applyStockThroughLedger(db: any, ctx: Ctx, body: any) {
  const productId = str(body.product_id);
  const storeId = str(body.store_id);
  const delta = Number(body.delta_milliunits);
  const reason = str(body.reason) || null;
  if (!productId || !storeId) {
    return json(
      { ok: false, error: "Product id and store id are required." },
      400,
    );
  }
  if (!Number.isSafeInteger(delta)) {
    return json({
      ok: false,
      error: "Delta must be a safe whole number of milliunits.",
    }, 400);
  }

  // Zero delta is a no-op - return current state
  if (delta === 0) {
    const stockRow = await db.from("store_inventory")
      .select("*")
      .eq("customer_id", ctx.customerId)
      .eq("product_id", productId)
      .eq("store_id", storeId)
      .is("deleted_at", null)
      .single();
    if (stockRow.error) {
      return json({ ok: false, error: "Store inventory row not found." }, 404);
    }
    const productRow = await db.from("pos_products")
      .select("*")
      .eq("customer_id", ctx.customerId)
      .eq("id", productId)
      .single();
    if (productRow.error) {
      return json({ ok: false, error: "Product not found." }, 404);
    }
    const storeRow = await db.from("stores")
      .select("name")
      .eq("customer_id", ctx.customerId)
      .eq("id", storeId)
      .single();
    const storeName = storeRow.data?.name || "";
    return json({
      ok: true,
      product: ctx.canSeeCosts
        ? productRow.data
        : stripCostFields({ ...productRow.data }),
      stocks: [{
        store_id: storeId,
        store_name: storeName,
        on_hand_milliunits: stockRow.data?.on_hand_milliunits || 0,
        reorder_milliunits: stockRow.data?.reorder_milliunits || 0,
      }],
    });
  }

  const opId = `op:${crypto.randomUUID()}`;
  const isPositive = delta > 0;
  const kind = isPositive ? "ADJUSTMENT_IN" : "ADJUSTMENT_OUT";
  const quantity = Math.abs(delta);

  const { data, error } = await db.rpc("pos_apply_stock_operation", {
    p_customer: ctx.customerId,
    p_entity_id: opId,
    p_payload: {
      stock_operation: {
        id: opId,
        kind: "ADJUSTMENT",
        status: "POSTED",
        store_id: storeId,
        to_store_id: null,
        notes: reason,
        created_by: ctx.userId,
        created_at: new Date().toISOString(),
        posted_at: new Date().toISOString(),
      },
      stock_movements: [
        {
          id: `${opId}:mv:0`,
          operation_id: opId,
          kind,
          store_id: storeId,
          product_id: productId,
          quantity_milliunits: quantity,
          occurred_at: new Date().toISOString(),
          created_at: new Date().toISOString(),
        },
      ],
      stocktake_lines: [],
    },
    p_actor_id: ctx.userId,
  });
  if (error) {
    const msg = String(error.message ?? "");
    if (
      /already exists|required|negative|does not exist|insufficient/i.test(msg)
    ) {
      return json({ ok: false, error: msg }, 409);
    }
    throw new Error(msg || "Could not apply stock operation.");
  }
  await audit(
    db,
    ctx.customerId,
    ctx.userId,
    "STOCK_OPERATION_APPLIED",
    `Stock operation ${opId} applied for product ${productId} at store ${storeId}.`,
  );
  const [productRow, stockRow, storeRow] = await Promise.all([
    db.from("pos_products").select("*")
      .eq("customer_id", ctx.customerId).eq("id", productId).single(),
    db.from("store_inventory").select("*")
      .eq("customer_id", ctx.customerId).eq("product_id", productId)
      .eq("store_id", storeId).is("deleted_at", null).single(),
    db.from("stores").select("name")
      .eq("customer_id", ctx.customerId).eq("id", storeId).single(),
  ]);
  if (productRow.error || stockRow.error) {
    throw new Error(
      productRow.error?.message ?? stockRow.error?.message ??
        "Could not reload stock.",
    );
  }
  return json({
    ok: true,
    product: ctx.canSeeCosts
      ? productRow.data
      : stripCostFields({ ...productRow.data }),
    stocks: [{
      store_id: storeId,
      store_name: storeRow.data?.name ?? "",
      on_hand_milliunits: stockRow.data.on_hand_milliunits,
      reorder_milliunits: stockRow.data.reorder_milliunits,
    }],
  });
}

export async function reorderInventoryStock(db: any, ctx: Ctx, body: any) {
  const productId = str(body.product_id);
  const storeId = str(body.store_id);
  const newOnHand = Number(body.new_on_hand_milliunits);
  const reason = str(body.reason).slice(0, 500) || null;
  if (!productId || !storeId) {
    return json({ ok: false, error: "Product and store are required." }, 400);
  }
  if (!Number.isSafeInteger(newOnHand) || newOnHand < 0) {
    return json({
      ok: false,
      error: "On-hand must be a non-negative whole number of milliunits.",
    }, 400);
  }
  const { data, error } = await db.rpc("pos_set_inventory_on_hand", {
    p_customer: ctx.customerId,
    p_store_id: storeId,
    p_product_id: productId,
    p_new_on_hand: newOnHand,
    p_actor_id: ctx.userId,
    p_reason: reason,
  });
  if (error) {
    const message = String(error.message ?? "");
    if (/not found|insufficient|negative|invalid/i.test(message)) {
      return json({ ok: false, error: message }, 409);
    }
    throw new Error(message || "Could not set inventory quantity.");
  }
  await audit(
    db,
    ctx.customerId,
    ctx.userId,
    "STOCK_ON_HAND_SET",
    `Stock for product ${productId} at store ${storeId} set to ${newOnHand} milliunits.`,
  );
  const result = data && typeof data === "object" ? { ...(data as any) } : {};
  if (result.product) {
    if (!ctx.canSeeCosts) stripCostFields(result.product);
  }
  return json({ ok: true, ...result });
}

export async function setStorePosDeduction(db: any, ctx: Ctx, body: any) {
  const id = str(body.id);
  if (!id) return json({ ok: false, error: "Missing store id." }, 400);
  if (typeof body.enabled !== "boolean") {
    return json({ ok: false, error: "Enabled must be a boolean." }, 400);
  }
  const { data, error } = await db.from("stores")
    .update({
      pos_direct_deduction: body.enabled,
      updated_at: new Date().toISOString(),
    })
    .eq("customer_id", ctx.customerId)
    .eq("id", id)
    .is("deleted_at", null)
    .select("id")
    .maybeSingle();
  if (error) throw new Error(error.message);
  if (!data) return json({ ok: false, error: "Store not found." }, 404);
  await audit(
    db,
    ctx.customerId,
    ctx.userId,
    "STORE_POS_DEDUCTION_UPDATED",
    `Store ${id} direct POS deduction ${
      body.enabled ? "enabled" : "disabled"
    }.`,
  );
  return json({ ok: true });
}

export async function setStoreAutoPicklist(db: any, ctx: Ctx, body: any) {
  const id = str(body.id);
  if (!id) return json({ ok: false, error: "Missing store id." }, 400);
  if (typeof body.enabled !== "boolean") {
    return json({ ok: false, error: "Enabled must be a boolean." }, 400);
  }
  const { data, error } = await db.from("stores")
    .update({
      auto_picklist: body.enabled,
      updated_at: new Date().toISOString(),
    })
    .eq("customer_id", ctx.customerId)
    .eq("id", id)
    .is("deleted_at", null)
    .select("id")
    .maybeSingle();
  if (error) throw new Error(error.message);
  if (!data) return json({ ok: false, error: "Store not found." }, 404);
  await audit(
    db,
    ctx.customerId,
    ctx.userId,
    "STORE_AUTO_PICKLIST_UPDATED",
    `Store ${id} warehouse auto-picklist ${
      body.enabled ? "enabled" : "disabled"
    }.`,
  );
  return json({ ok: true });
}

export async function createStore(db: any, ctx: Ctx, body: any) {
  const name = str(body.name);
  if (!name) {
    return json({ ok: false, error: "A store name is required." }, 400);
  }
  // Escape SQL LIKE wildcards: underscores and percent signs are valid
  // store-name characters, not search operators.
  const exactPattern = name.replace(/[\\%_]/g, "\\$&");
  const dup = await db.from("stores").select("id")
    .eq("customer_id", ctx.customerId).is("deleted_at", null)
    .ilike("name", exactPattern).limit(1).maybeSingle();
  if (dup.error) throw new Error(dup.error.message);
  if (dup.data) {
    return json(
      { ok: false, error: `A store named "${name}" already exists.` },
      409,
    );
  }
  const row = {
    id: crypto.randomUUID(),
    customer_id: ctx.customerId,
    name,
    created_at: new Date().toISOString(),
    updated_at: new Date().toISOString(),
  };
  const ins = await db.from("stores").insert(row);
  if (ins.error) {
    if (/duplicate key|unique/i.test(ins.error.message)) {
      return json({
        ok: false,
        error: `A store named "${name}" already exists.`,
      }, 409);
    }
    throw new Error(ins.error.message);
  }
  await audit(
    db,
    ctx.customerId,
    ctx.userId,
    "STORE_CREATED",
    `Store "${name}" created.`,
  );
  return json({ ok: true, id: row.id });
}

export async function renameStore(db: any, ctx: Ctx, body: any) {
  const id = str(body.id);
  const name = str(body.name);
  if (!id) return json({ ok: false, error: "Missing store id." }, 400);
  if (!name) {
    return json({ ok: false, error: "A store name is required." }, 400);
  }
  const { data: current, error: curErr } = await db.from("stores")
    .select("id, name")
    .eq("customer_id", ctx.customerId)
    .eq("id", id)
    .is("deleted_at", null)
    .limit(1);
  if (curErr) return rpcFailure(curErr.message);
  const row = Array.isArray(current) ? current[0] : null;
  if (!row) return json({ ok: false, error: "Store not found." }, 404);
  if (String(row.name ?? "").trim() === name) return json({ ok: true });
  // Escape SQL LIKE wildcards before the case-insensitive duplicate check.
  const exactPattern = name.replace(/[\\%_]/g, "\\$&");
  const dup = await db.from("stores").select("id")
    .eq("customer_id", ctx.customerId).is("deleted_at", null)
    .ilike("name", exactPattern).neq("id", id).limit(1).maybeSingle();
  if (dup.error) return rpcFailure(dup.error.message);
  if (dup.data) {
    return json(
      { ok: false, error: `A store named "${name}" already exists.` },
      409,
    );
  }
  const { error } = await db.from("stores").update({
    name,
    updated_at: new Date().toISOString(),
  }).eq("customer_id", ctx.customerId).eq("id", id).is("deleted_at", null);
  if (error) {
    if (/duplicate key|unique/i.test(error.message)) {
      return json({
        ok: false,
        error: `A store named "${name}" already exists.`,
      }, 409);
    }
    return rpcFailure(error.message);
  }
  await audit(
    db,
    ctx.customerId,
    ctx.userId,
    "STORE_RENAMED",
    `Store ${id} renamed from "${row.name}" to "${name}".`,
  );
  return json({ ok: true });
}

export async function deleteStore(db: any, ctx: Ctx, body: any) {
  const id = str(body.id);
  if (!id) return json({ ok: false, error: "Missing store id." }, 400);
  // Atomic server-side delete: pos_delete_store locks the store row, refuses
  // while anything is in stock there, removes its empty stock rows,
  // and tombstones in the same transaction — no check-then-act race.
  const { data, error } = await db.rpc("pos_delete_store", {
    p_customer: ctx.customerId,
    p_store_id: id,
  });
  if (error) {
    const msg = String(error.message ?? "");
    if (msg.includes("still has stock")) {
      return json({
        ok: false,
        error:
          "This store still has products in stock. Remove its inventory before deleting it.",
      }, 409);
    }
    if (msg.includes("not found") || msg.includes("Not found")) {
      return json({ ok: false, error: "Store not found." }, 404);
    }
    throw new Error(msg || "Store delete failed.");
  }
  await audit(
    db,
    ctx.customerId,
    ctx.userId,
    "STORE_DELETED",
    `Store ${id} deleted.`,
  );
  return json({ ok: true });
}

export async function listInventory(db: any, ctx: Ctx, body: any) {
  const storeId = str(body.store_id) || null;
  const requestedLimit = Number(body.limit);
  const limit = Number.isSafeInteger(requestedLimit)
    ? Math.min(200, Math.max(1, requestedLimit))
    : 20;
  const cursor = str(body.cursor) || null;
  if (
    cursor !== null && (!/^[0-9a-f]+$/i.test(cursor) || cursor.length > 2048)
  ) {
    return json({ ok: false, error: "Inventory page cursor is invalid." }, 400);
  }
  const { data, error } = await db.rpc("pos_list_inventory_page", {
    p_customer: ctx.customerId,
    p_store_id: storeId,
    p_limit: limit,
    p_cursor: cursor,
  });
  if (error) throw new Error(error.message);
  const page = data && typeof data === "object" ? data : {};
  const items = Array.isArray(page.items) ? page.items : [];
  // pos_list_inventory_page returns to_jsonb(product) — avg_cost_mm is a
  // cost_profit field, stripped here for actors without the tick.
  if (!ctx.canSeeCosts) {
    for (const item of items) {
      if (item?.product) stripCostFields(item.product);
    }
  }
  return json({
    ok: true,
    items,
    next_cursor: typeof page.next_cursor === "string" ? page.next_cursor : null,
  });
}

// Independent product-photo write: set or replace the image, or pass
// `image_data: null`/empty to tombstone it. Kept out of the product payload
// so catalogue sync never carries image bytes. Tenant-scoped by ctx; the
// product must exist and belong to this customer.
export async function listProductImages(db: any, ctx: Ctx, body: any) {
  const productId = str(body.product_id);
  if (!productId) return json({ ok: false, error: "Missing product id." }, 400);
  const { data, error } = await db.from("product_images")
    .select("product_id,image_id,sort_order,image_data,created_at,updated_at")
    .eq("customer_id", ctx.customerId)
    .eq("product_id", productId)
    .is("deleted_at", null)
    .order("sort_order", { ascending: true })
    .order("created_at", { ascending: true });
  if (error) throw new Error(error.message);
  return json({ ok: true, images: data ?? [] });
}

export async function replaceProductImages(db: any, ctx: Ctx, body: any) {
  const productId = str(body.product_id);
  const raw = body.images;
  if (!productId || !Array.isArray(raw) || raw.length > 5) {
    return json({
      ok: false,
      error: "Product id and at most five images are required.",
    }, 400);
  }
  const images = [];
  const seen = new Set<string>();
  for (let i = 0; i < raw.length; i++) {
    const row = raw[i] ?? {};
    const imageId = str(row.image_id);
    const imageData = typeof row.image_data === "string"
      ? row.image_data.trim()
      : "";
    const sortOrder = Number(row.sort_order);
    if (!imageId || seen.has(imageId) || sortOrder !== i) {
      return json({
        ok: false,
        error: "Image ids must be unique and sort order must be contiguous.",
      }, 400);
    }
    if (
      !imageData || imageData.length > 190 * 1024 ||
      imageData.length % 4 !== 0 ||
      !/^[A-Za-z0-9+/]+={0,2}$/.test(imageData)
    ) {
      return json({
        ok: false,
        error: "Every image must contain valid bounded base64 data.",
      }, 400);
    }
    seen.add(imageId);
    images.push({
      image_id: imageId,
      sort_order: i,
      image_data: imageData,
      created_at: str(row.created_at) || new Date().toISOString(),
    });
  }

  const { data, error } = await db.rpc("pos_replace_product_images", {
    p_customer: ctx.customerId,
    p_product_id: productId,
    p_actor_id: ctx.userId,
    p_images: images,
  });
  if (error) {
    const message = String(error.message ?? "");
    if (/not found|invalid|five images/i.test(message)) {
      return json({ ok: false, error: message }, 409);
    }
    throw new Error(message || "Could not save product images.");
  }
  await audit(
    db,
    ctx.customerId,
    ctx.userId,
    "PRODUCT_IMAGES_REPLACED",
    `Saved ${images.length} image(s) for product ${productId}.`,
  );
  return json({ ok: true, images: data ?? [] });
}

export async function saveProductImage(db: any, ctx: Ctx, body: any) {
  const productId = str(body.product_id);
  if (!productId) return json({ ok: false, error: "Missing product id." }, 400);
  const product = await db.from("pos_products").select("id")
    .eq("customer_id", ctx.customerId).eq("id", productId).maybeSingle();
  if (product.error) throw new Error(product.error.message);
  if (!product.data) {
    return json({ ok: false, error: "Product not found." }, 404);
  }

  const raw = body.image_data;
  const imageData = typeof raw === "string" ? raw.trim() : "";
  // v34: one product may hold up to 5 ordered images; the row key is
  // (customer_id, product_id, image_id), with image 0 as the hero.
  const imageId = str(body.image_id) || "primary";
  const sortOrder = Number(body.sort_order ?? 0);
  if (!Number.isSafeInteger(sortOrder) || sortOrder < 0 || sortOrder > 4) {
    return json(
      { ok: false, error: "Image order must be between 0 and 4." },
      400,
    );
  }
  const now = new Date().toISOString();
  if (!imageData) {
    // Tombstone rather than delete: the sync feed has no delete channel, so
    // the removal must reach the other devices as a row they can read.
    const up = await db.from("product_images").upsert({
      customer_id: ctx.customerId,
      product_id: productId,
      image_id: imageId,
      image_data: null,
      updated_at: now,
      deleted_at: now,
    }, { onConflict: "customer_id,product_id,image_id" });
    if (up.error) throw new Error(up.error.message);
    await audit(
      db,
      ctx.customerId,
      ctx.userId,
      "PRODUCT_IMAGE_REMOVED",
      `Image ${imageId} removed from product ${productId}.`,
    );
    return json({ ok: true });
  }
  if (
    imageData.length > 400000 || imageData.length % 4 !== 0 ||
    !/^[A-Za-z0-9+/]+={0,2}$/.test(imageData)
  ) {
    return json(
      { ok: false, error: "Product image is not valid image data." },
      400,
    );
  }
  const current = await db.from("product_images")
    .select("image_id")
    .eq("customer_id", ctx.customerId)
    .eq("product_id", productId)
    .is("deleted_at", null);
  if (current.error) throw new Error(current.error.message);
  const alreadyPresent = (current.data ?? []).some((row: any) =>
    row.image_id === imageId
  );
  if (!alreadyPresent && (current.data?.length ?? 0) >= 5) {
    return json({
      ok: false,
      error: "A product can have no more than five images.",
    }, 409);
  }
  const up = await db.from("product_images").upsert({
    customer_id: ctx.customerId,
    product_id: productId,
    image_id: imageId,
    sort_order: sortOrder,
    image_data: imageData,
    created_at: str(body.created_at) || now,
    updated_at: now,
    deleted_at: null,
  }, { onConflict: "customer_id,product_id,image_id" });
  if (up.error) throw new Error(up.error.message);
  // The hero image id mirrors onto the product row so list reads can pick a
  // thumbnail without joining the image table.
  if (sortOrder === 0) {
    const prod = await db.from("pos_products")
      .update({ image_id: imageId })
      .eq("customer_id", ctx.customerId).eq("id", productId);
    if (prod.error) throw new Error(prod.error.message);
  }
  await audit(
    db,
    ctx.customerId,
    ctx.userId,
    "PRODUCT_IMAGE_SAVED",
    `Image ${imageId} saved for product ${productId}.`,
  );
  return json({ ok: true });
}

export async function createInventoryProduct(db: any, ctx: Ctx, body: any) {
  const p = body.product ?? {};
  const name = str(p.name);
  if (!name) {
    return json({ ok: false, error: "A product name is required." }, 400);
  }
  if (!str(p.unit)) {
    return json({ ok: false, error: "A unit is required." }, 400);
  }
  const sell = Number(p.selling_price_minor_units);
  const buy = Number(p.bought_price_minor_units ?? 0);
  if (
    !Number.isInteger(sell) || sell < 0 || !Number.isInteger(buy) || buy < 0
  ) {
    return json({
      ok: false,
      error: "Prices must be non-negative whole numbers.",
    }, 400);
  }
  const onHand = Number(body.on_hand_milliunits);
  const reorder = Number(body.reorder_milliunits);
  if (
    !Number.isInteger(onHand) || onHand < 0 ||
    !Number.isInteger(reorder) || reorder < 0
  ) {
    return json({
      ok: false,
      error: "Quantities must be non-negative whole numbers.",
    }, 400);
  }
  const storeId = str(body.store_id);
  if (!storeId) return json({ ok: false, error: "A store is required." }, 400);

  await ensureCategory(db, ctx, p.category);
  const { data, error } = await db.rpc("pos_create_inventory_product", {
    p_customer: ctx.customerId,
    p_user: ctx.userId,
    p_product: {
      id: str(p.id) || undefined,
      name,
      code: str(p.code) || undefined,
      category: str(p.category) || undefined,
      unit: str(p.unit),
      selling_price_minor_units: sell,
      discount_price_minor_units: p.discount_price_minor_units ?? null,
      // Cost field — the RPC also enforces this; send 0 without the tick.
      bought_price_minor_units: ctx.canSeeCosts ? buy : 0,
      pack_units_json: typeof p.pack_units_json === "string"
        ? p.pack_units_json
        : null,
      image_data: str(p.image_data) || undefined,
    },
    p_store_id: storeId,
    p_on_hand: onHand,
    p_reorder: reorder,
  });
  if (error) {
    const msg = String(error.message ?? "");
    if (/already exists|required|negative|does not exist/i.test(msg)) {
      return json({ ok: false, error: msg }, 409);
    }
    throw new Error(msg || "Could not create the product.");
  }
  const productId = str(data?.id ?? data?.product_id ?? p.id);
  let row: any = null;
  if (productId) {
    row = await rowOf(db, ctx, "pos_products", productId);
  }
  if (row) {
    await logChange(db, ctx, "pos_log_product", null, row);
  } else {
    await audit(
      db,
      ctx.customerId,
      ctx.userId,
      "PRODUCT_CREATED",
      `Product "${name}" created with opening stock.`,
    );
  }
  return json({ ok: true, ...(data ?? {}) });
}

export async function createInventoryProductMulti(
  db: any,
  ctx: Ctx,
  body: any,
) {
  const p = body.product ?? {};
  const name = str(p.name);
  if (!name) {
    return json({ ok: false, error: "A product name is required." }, 400);
  }
  if (!str(p.unit)) {
    return json({ ok: false, error: "A unit is required." }, 400);
  }
  const sell = Number(p.selling_price_minor_units);
  const buy = Number(p.bought_price_minor_units ?? 0);
  if (
    !Number.isInteger(sell) || sell < 0 || !Number.isInteger(buy) || buy < 0
  ) {
    return json({
      ok: false,
      error: "Prices must be non-negative whole numbers.",
    }, 400);
  }
  const storeStocks = body.store_stocks;
  if (!Array.isArray(storeStocks) || storeStocks.length === 0) {
    return json(
      { ok: false, error: "At least one store stock is required." },
      400,
    );
  }
  for (const s of storeStocks) {
    const storeId = str(s.store_id);
    if (!storeId) {
      return json({
        ok: false,
        error: "Each store stock must have a store_id.",
      }, 400);
    }
    const onHand = Number(s.on_hand_milliunits);
    const reorder = Number(s.reorder_milliunits);
    if (
      !Number.isInteger(onHand) || onHand < 0 || !Number.isInteger(reorder) ||
      reorder < 0
    ) {
      return json({
        ok: false,
        error: "Quantities must be non-negative whole numbers.",
      }, 400);
    }
  }

  await ensureCategory(db, ctx, p.category);
  const { data, error } = await db.rpc("pos_create_inventory_product_multi", {
    p_customer: ctx.customerId,
    p_user: ctx.userId,
    p_product: {
      id: str(p.id) || undefined,
      name,
      code: str(p.code) || undefined,
      category: str(p.category) || undefined,
      unit: str(p.unit),
      selling_price_minor_units: sell,
      discount_price_minor_units: p.discount_price_minor_units ?? null,
      // Cost field — the RPC also enforces this; send 0 without the tick.
      bought_price_minor_units: ctx.canSeeCosts ? buy : 0,
      weight_text: str(p.weight_text) || undefined,
      description_text: str(p.description_text) || undefined,
      image_id: str(p.image_id) || undefined,
      pack_units_json: typeof p.pack_units_json === "string"
        ? p.pack_units_json
        : null,
    },
    p_store_stocks: storeStocks.map((s: any) => ({
      store_id: str(s.store_id),
      on_hand_milliunits: Number(s.on_hand_milliunits),
      reorder_milliunits: Number(s.reorder_milliunits),
    })),
  });
  if (error) {
    const msg = String(error.message ?? "");
    if (/already exists|required|negative|does not exist/i.test(msg)) {
      return json({ ok: false, error: msg }, 409);
    }
    throw new Error(msg || "Could not create the product.");
  }
  const productId = str(data?.id ?? data?.product_id ?? p.id);
  let row: any = null;
  if (productId) {
    row = await rowOf(db, ctx, "pos_products", productId);
  }
  if (row) {
    await logChange(db, ctx, "pos_log_product", null, row);
  } else {
    await audit(
      db,
      ctx.customerId,
      ctx.userId,
      "PRODUCT_CREATED_MULTI",
      `Product "${name}" created with opening stock in ${storeStocks.length} stores.`,
    );
  }
  return json({ ok: true, ...(data ?? {}) });
}
