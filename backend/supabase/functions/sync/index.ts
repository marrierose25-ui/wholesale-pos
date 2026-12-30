// Wholesale POS — Sync Gateway Edge Function
//
// The multi-tenant replacement for shipping a Supabase secret key inside a
// build. Clients present their SIGNED LICENSE (issued by the licensing
// function, Ed25519-verified here); the gateway checks it, then reads/writes
// the analytics mirror tables with the service role, stamping every row with
// the customer_id carved into the license. The client NEVER holds a key that
// can touch these tables directly (RLS + REVOKE lock them to service_role).
//
// Deployment (same pattern as the licensing function):
//   supabase functions deploy sync --no-verify-jwt
//   supabase secrets set SYNC_LICENSE_PUBLIC_KEY=<64-hex-char-public-key>
//
// Security model:
//   * Ed25519 signature over the canonical license payload — forged or
//     tampered licenses fail cryptographically. No shared secret to leak.
//   * expires_at must be in the future (license has a 1-year rolling life;
//     devices re-activate periodically, so an old license stops working).
//   * The license's (activation_code, device_fingerprint) pair must match an
//     ACTIVE seat registration — deactivating a device cuts its sync too.
//   * customer_id is taken ONLY from the verified license payload; a client
//     cannot write rows into another shop's partition, ever.
//   * A revocation check on the license row itself kills stolen licenses on
//     the next request, even before their embedded expiry.
//   * BEARER SEMANTICS: the license is a signed document, not a
//     hardware-bound credential — there is no device-held key or
//     challenge-response, so a copied license_code authenticates as its
//     embedded (activation_code, device_fingerprint) regardless of which
//     hardware presents it. Tenant isolation still holds because
//     customer_id comes from the verified payload.
//   * DEVICE != USER. The license authenticates the device; it never proves
//     which human is operating the till. Every staged entry therefore carries
//     an opaque, server-issued ACTOR GRANT (minted by pos-api only after the
//     user's password was verified for this device). The gateway hashes that
//     token with SHA-256 before staging it in `sync_mirror.actor_grant_hash`;
//     `pos_sync_apply` resolves the hash to a live user and uses THAT user for
//     every actor column. Actor ids in the payload are ignored.
//   * A missing/expired/revoked grant leaves the mirror row PENDING with an
//     `ACTOR_AUTH_REQUIRED...` error. The entry is reported as `deferred`, not
//     `applied`, so the client keeps it in its outbox and retries after the
//     user signs in again. Nothing is silently discarded or marked synced.
//   * ABUSE LIMITS: bounded request bodies (8 MB), per-entry payloads (6 MB),
//     and durable per-device/per-tenant/sharded-global rate limits keyed by a
//     SHA-256 digest of the VERIFIED license identity — never an unverified
//     X-Forwarded-For header.
//
// Actions (POST /functions/v1/sync):
//   { action: 'push', license: '<licenseCode>', entries: [outbox entries] }
//     -> { ok: true, stored: n, deferred: n, failed: n,
//          results: [{entryId, entityId, status, error?}] }
//        status: applied | rejected | stored | deferred | retryable | failed
//        ok:false only for request-level errors (bad body, auth, batch too
//        large -> 413); a failed entry is reported per entry (SYNC-05).
//   { action: 'pull', license: '<licenseCode>', since: '<iso>',
//     tables: ['<one table>'], cursor?: {received_at, id}, limit?: n }
//     -> { ok, changes: { <table>: [...] }, server_time, next_cursor,
//          has_more }
//     Exactly ONE table per request: a keyset cursor is ordered within one
//     table only, so paging several tables together would silently skip rows.
//   { action: 'ping', license: '<licenseCode>' }
//     -> { ok, customer_id, seats_active }  (cheap connectivity/auth probe)
//
// Staging, not writing (audit 2 #2): a push never writes an operational table.
//   * A LEDGER entry only APPENDS to `sync_mirror`, and pos_sync_apply promotes
//     it through the same RPCs the tills use (`pos_create_sale`,
//     `pos_add_cash_movement`), so a device can neither publish totals it chose
//     nor delete a cloud row.
//   * MASTER data (accounts, saved names, the money tracker) is mutable, so a
//     newer version of the same row re-stages over the stale one and pos_sync_apply
//     resolves the race on `updated_at` — see pos_sync_apply in
//     backend/supabase/migrations/.

import { ed25519 } from "https://esm.sh/@noble/curves@1.4.0/ed25519";
import { createClient } from "https://esm.sh/@supabase/supabase-js@2.39.0";

// A missing secret used to surface as a key of "undefined": a license signed
// over a known string would then verify. Fail at start-up instead of quietly
// serving an insecure function.
function requireEnv(name: string, minLength = 16): string {
  const v = Deno.env.get(name);
  if (!v || v.length < minLength) {
    throw new Error(`Env var ${name} missing or too short (min ${minLength}).`);
  }
  return v;
}

const SUPABASE_URL = requireEnv("SUPABASE_URL");
const SERVICE_KEY = requireEnv("SUPABASE_SERVICE_ROLE_KEY");
// Hex, exactly as tools/print_public_key.dart prints it and as the Dart app
// bakes into WHOLESALE_POS_LICENSE_PUBLIC_KEY.
const PUBLIC_KEY_HEX = requireEnv("SYNC_LICENSE_PUBLIC_KEY", 64);

// Operational tables a pull may read, keyed by the name the client uses. A
// push cannot touch them: it only appends to `sync_mirror` and lets
// pos_sync_apply decide.
//
// `users` is `pos_users` behind an EXPLICIT column list. Sign-in is verified
// offline against the local PBKDF2 hash, so the salt/hash have to travel or a
// till that never created the account can never sign it in. The row is only
// released to a device holding a valid signed license for the same tenant —
// the same trust boundary the till's own SQLite file already sits behind — and
// `token_version` (nor any column added later) does not leak with it.
// Exported for the pull-cursor tests; the Edge Runtime loads this file as the
// main module, so the export changes nothing in production.
export const PULL_TABLES: Record<
  string,
  { from: string; select: string; keys?: string[]; ownerOnly?: boolean }
> = {
  users: {
    from: "pos_users",
    select:
      "id, username, role, active, pw_salt, pw_hash, permissions, is_demo, deleted_at, created_at, updated_at, received_at",
  },
  // Saved names are read off the till's own screen, so the browser's edits have
  // to reach it. `updated_at` is what the device compares to decide which of
  // its copy and the cloud's is stale. `bought_price_minor_units` is the
  // inventory-foundation cost column; without it a pulled product would lose
  // its cost price on every device.
  products: {
    from: "pos_products",
    select:
      "id, name, code, category, unit, pack_units_json, selling_price_minor_units, discount_price_minor_units, bought_price_minor_units, workers_price_minor_units, avg_cost_mm, is_active, created_at, updated_at, received_at",
  },
  // Inventory foundation: stores and per-store stock. Both are mutable
  // master data, read straight through like the picklist tables.
  stores: { from: "stores", select: "*" },
  store_inventory: { from: "store_inventory", select: "*" },
  // Product photos: one row per (customer, product), base64 JPEG in
  // image_data. Pulled like any other mutable master row so a photo taken on
  // one device reaches the rest of the shop's catalogue.
  product_images: {
    from: "product_images",
    select: "*",
    // No `id` column: the row is keyed by (product_id, image_id).
    keys: ["product_id", "image_id"],
  },
  // Product categories: mutable master data the shop edits after creating
  // (rename/archive). Pulled like the other master rows so a category created
  // on one device reaches the rest of the shop's catalogue.
  product_categories: { from: "product_categories", select: "*" },
  shifts: { from: "shifts", select: "*" },
  sales: { from: "sales", select: "*" },
  sale_items: { from: "sale_items", select: "*" },
  // Mixed-payment tenders (cash/bank collected, loan outstanding). Children
  // of the sale aggregate; pushed inside the sale payload, pulled as rows.
  sale_payments: { from: "sale_payments", select: "*" },
  // Collect-later ledger: append-only PICKUP/CANCEL rows against a sale
  // line. CANCEL rows carry the refund that actually left (cash/bank) or the
  // debt credit (loan); they are never updated or deleted.
  sale_pickups: { from: "sale_pickups", select: "*" },
  // Bulk orders: the mutable order header, its lines (children of the
  // order aggregate, pulled so consumers see the same shape), and the
  // append-only take/payment ledgers.
  bulk_orders: {
    from: "bulk_orders",
    select:
      "customer_id, id, pos_customer_id, order_no, store_id, status, note, created_by, created_at, updated_at, checked_at, checked_by, released_at, released_by, cancelled_at, cancelled_by, received_at, paid_step_at, paid_step_by, front_balance_minor_units, discount_on, archived_at, archived_by, rest_moved_at, rest_moved_by",
  },
  bulk_order_lines: { from: "bulk_order_lines", select: "*" },
  bulk_order_takes: { from: "bulk_order_takes", select: "*" },
  bulk_order_payments: { from: "bulk_order_payments", select: "*" },
  bulk_order_cancels: { from: "bulk_order_cancels", select: "*" },
  // Shop print header: one mutable row per tenant.
  shop_profile: { from: "shop_profile", select: "*" },
  // Applied movements are the authoritative cross-device stock feed. Rejected
  // deductions stay in the owner conflict queue and never move a balance.
  stock_movements: {
    from: "stock_movements",
    select:
      "id, sale_id, sale_item_id, operation_id, kind, store_id, product_id, quantity_milliunits, unit_cost_mm, occurred_at, created_at, created_by, cloud_seq, status, received_at",
  },
  // Non-sale stock operations (adjustments, transfers, stocktakes) and the
  // count lines a stocktake captured. Operation headers are mutable across
  // the DRAFT -> POSTED/CANCELLED lifecycle; lines and movements are ledger.
  stock_operations: { from: "stock_operations", select: "*" },
  stocktake_lines: {
    from: "stocktake_lines",
    select: "*",
    // No `id` column: the row is keyed by (operation_id, product_id).
    keys: ["operation_id", "product_id"],
  },
  // Procurement: supplier directory, orders with their lines, and posted
  // receipts. Receipt lines ride the receipt aggregate on upload but are
  // also exposed so pull consumers see the same shape.
  suppliers: { from: "suppliers", select: "*" },
  purchase_orders: { from: "purchase_orders", select: "*" },
  purchase_order_lines: { from: "purchase_order_lines", select: "*" },
  purchase_receipts: { from: "purchase_receipts", select: "*" },
  purchase_receipt_lines: { from: "purchase_receipt_lines", select: "*" },
  // Direct purchases: posted buy-and-stock transactions with no order.
  // Lines ride the purchase aggregate on upload and are also exposed for
  // pull consumers, same shape as receipts.
  direct_purchases: { from: "direct_purchases", select: "*" },
  direct_purchase_lines: { from: "direct_purchase_lines", select: "*" },
  inventory_sync_conflicts: {
    from: "inventory_sync_conflicts",
    select:
      "id, movement_id, sale_id, sale_item_id, kind, store_id, product_id, requested_milliunits, available_milliunits, reason_code, details, status, resolution_note, resolved_by, resolved_at, counted_on_hand_milliunits, created_at, received_at",
  },
  inventory_stock_adjustments: {
    from: "inventory_stock_adjustments",
    select:
      "id, conflict_id, movement_id, sale_id, sale_item_id, store_id, product_id, previous_on_hand_milliunits, counted_on_hand_milliunits, adjustment_seq, resolution_note, created_by, created_at, received_at",
  },
  cash_movements: { from: "cash_movements", select: "*" },
  void_requests: { from: "void_requests", select: "*" },
  // Warehouse Picklists (Digital Fulfillment): independent of the ledger, so
  // their own mirror tables read straight through with no column masking.
  picklists: { from: "picklists", select: "*" },
  picklist_items: { from: "picklist_items", select: "*" },
  // Customer credit: the receivables directory (mutable) and the
  // append-only repayment ledger.
  pos_customers: { from: "pos_customers", select: "*" },
  credit_repayments: { from: "credit_repayments", select: "*" },
  // sale-edit ledger: the immutable revisions and the signed
  // payment deltas, so every till keeps the old sale version viewable.
  sale_revisions: { from: "sale_revisions", select: "*" },
  sale_payment_changes: { from: "sale_payment_changes", select: "*" },
  // Purchase-edit revisions and the workers' pay ledger pull
  // as plain rows, same shape as sale_revisions / credit_repayments.
  purchase_revisions: { from: "purchase_revisions", select: "*" },
  workers_pay_entries: { from: "workers_pay_entries", select: "*" },
  // The owner's bulk-order customer list and fixed prices pull
  // as plain rows like pos_customers.
  bulk_customers: { from: "bulk_customers", select: "*" },
  // The app stopped asking for it in Dec 2026. A device that is updated later
  // still does, and one refused table ends its whole pull: never remove a
  // table from this list.
  bulk_customer_prices: { from: "bulk_customer_prices", select: "*" },
  faktur_cities: { from: "faktur_cities", select: "*" },
  // Salesman. The bought price is the owner's secret: a licence alone never
  // gets it, only a device where an owner is signed in (see pull).
  salesman_item_costs: {
    from: "salesman_item_costs",
    select: "id, bought_price_minor_units, updated_by, updated_at, received_at",
    ownerOnly: true,
  },
  salesman_items: { from: "salesman_items", select: "*" },
  salesman_customers: { from: "salesman_customers", select: "*" },
  salesman_sales: { from: "salesman_sales", select: "*" },
  salesman_payments: { from: "salesman_payments", select: "*" },
  salesman_returns: { from: "salesman_returns", select: "*" },
  salesman_adjustments: { from: "salesman_adjustments", select: "*" },
};
const TABLES = Object.keys(PULL_TABLES);

// Entity vocabulary the staging table accepts. Both the client's own names
// ('sale') and the table names older outboxes used ('sales') are folded here;
// anything else is refused per entry rather than stored.
const ENTITY_ALIAS: Record<string, string> = {
  sales: "sale",
  sale_items: "sale",
  shifts: "shift",
  cash_movements: "cash_movement",
  cash_void: "cash_void",
  void_requests: "void_request",
  sale: "sale",
  sale_edit: "sale_edit",
  sale_revisions: "sale_edit",
  sale_payment_changes: "sale_edit",
  purchase_edit: "purchase_edit",
  purchase_revisions: "purchase_edit",
  purchase_void_request: "purchase_void_request",
  workers_pay_entry: "workers_pay_entry",
  workers_pay_entries: "workers_pay_entry",
  bulk_customers: "bulk_customer",
  bulk_customer: "bulk_customer",
  bulkCustomer: "bulk_customer",
  bulk_customer_price: "bulk_customer_price",
  bulkCustomerPrices: "bulk_customer_price",
  faktur_cities: "faktur_city",
  faktur_city: "faktur_city",
  fakturCities: "faktur_city",
  shift: "shift",
  cash_movement: "cash_movement",
  void_request: "void_request",
  users: "user",
  user: "user",
  products: "product",
  product: "product",
  picklists: "picklist",
  picklist: "picklist",
  picklist_items: "picklist_item",
  picklist_item: "picklist_item",
  stores: "store",
  store: "store",
  store_inventory: "store_inventory",
  storeInventory: "store_inventory",
  product_images: "product_image",
  product_image: "product_image",
  productImage: "product_image",
  product_categories: "product_category",
  product_category: "product_category",
  productCategory: "product_category",
  stock_operations: "stock_operation",
  stock_operation: "stock_operation",
  stockOperation: "stock_operation",
  suppliers: "supplier",
  supplier: "supplier",
  purchase_orders: "purchase_order",
  purchase_order: "purchase_order",
  purchaseOrders: "purchase_order",
  purchase_receipts: "purchase_receipt",
  purchase_receipt: "purchase_receipt",
  purchaseReceipts: "purchase_receipt",
  direct_purchases: "direct_purchase",
  direct_purchase: "direct_purchase",
  directPurchases: "direct_purchase",
  pos_customers: "pos_customer",
  pos_customer: "pos_customer",
  posCustomer: "pos_customer",
  credit_repayments: "credit_repayment",
  credit_repayment: "credit_repayment",
  creditRepayment: "credit_repayment",
  sale_pickups: "sale_pickup",
  sale_pickup: "sale_pickup",
  salePickup: "sale_pickup",
  bulk_orders: "bulk_order",
  bulk_order: "bulk_order",
  bulkOrders: "bulk_order",
  bulk_order_takes: "bulk_order_take",
  bulk_order_take: "bulk_order_take",
  bulkOrderTakes: "bulk_order_take",
  bulk_order_reserve: "bulk_order_reserve",
  bulkOrderReserve: "bulk_order_reserve",
  bulkOrderReserves: "bulk_order_reserve",
  bulk_order_payments: "bulk_order_payment",
  bulk_order_payment: "bulk_order_payment",
  bulkOrderPayments: "bulk_order_payment",
  bulk_order_cancels: "bulk_order_cancel",
  bulk_order_cancel: "bulk_order_cancel",
  bulkOrderCancels: "bulk_order_cancel",
  shop_profile: "shop_profile",
  shopProfile: "shop_profile",
  salesman_item: "salesman_item",
  salesman_item_cost: "salesman_item_cost",
  salesman_customer: "salesman_customer",
  salesman_sale: "salesman_sale",
  salesman_payment: "salesman_payment",
  salesman_adjustment: "salesman_adjustment",
  salesman_return: "salesman_return",
};

// Master data, i.e. everything a shop EDITS after creating. A ledger row is
// staged once and never restated (`ignoreDuplicates: true` keeps that true even
// if a device re-pushes a sale with a modified payload). A mutable row is the
// opposite: the second edit must REPLACE the first copy in the mirror and re-enter
// the apply pass, or the device's outbox would be acked while the cloud kept the
// older version forever. Two surfaces editing one account/saved name resolve in
// `pos_sync_apply` on `updated_at`, not on who staged last.
const MUTABLE_ENTITIES = new Set([
  // Asked for, then decided.
  "cash_void",
  "user",
  "product",
  // A picklist's status and its items' taken quantities change as workers tick
  // stock, so a later edit must replace the earlier mirror copy, not freeze.
  "picklist",
  "picklist_item",
  // Stores and per-store stock are edited after creation, so a later change
  // must replace the earlier mirror copy rather than freeze at first push.
  // A product photo is replaced the same way — newest image_data wins.
  "store",
  "store_inventory",
  "product_image",
  // A stocktake moves DRAFT -> POSTED/CANCELLED, so a later payload must
  // replace the mirror copy and re-enter the apply pass. The server-side
  // apply keeps POSTED/CANCELLED terminal, so a stale replay cannot regress.
  "stock_operation",
  // Suppliers archive/unarchive; orders move DRAFT -> ORDERED -> receiving
  // states. Newest payload wins so pull consumers converge.
  "supplier",
  "purchase_order",
  // A posted receipt is immutable, but staging it mutable is harmless: the
  // server apply is idempotent on receipt id and rejects identity changes.
  "purchase_receipt",
  // A posted direct purchase is a ledger row: once staged, a duplicate push
  // must NOT replace the payload — a deferred purchase awaiting its store or
  // products keeps its original request, and the server apply rejects any
  // identity change anyway.
  // Category names and the archive flag are edited after creation, so a
  // later rename/archive must replace the earlier mirror copy, not freeze.
  "product_category",
  // A customer is renamed, re-phoned and soft-deleted after creation.
  // Staging it as an immutable row made the second push look like a duplicate:
  // the device was told APPLIED and dropped its outbox row while the cloud kept
  // the older copy forever.
  "pos_customer",
  // A bulk order is edited, checked, released and cancelled after
  // creation, so a later payload must replace the mirror copy. Takes and
  // payments stay immutable ledger rows.
  "bulk_order",
  // The owner edits the shop header in place.
  "shop_profile",
  // List membership and fixed prices are edited in place.
  "bulk_customer",
  "bulk_customer_price",
  // Faktur cities are renamed in place.
  "faktur_city",
  // Salesman: loads, their bought price and the steps of a sale change after
  // creation, and the owner decides a payment. Corrections and customers are
  // written once.
  "salesman_item",
  "salesman_item_cost",
  "salesman_sale",
  "salesman_payment",
]);

// Max outbox entries accepted in one push batch (abuse guard).
const MAX_BATCH = 500;

// --- Abuse bounds -----------------------------------------------------------
// Bodies are read incrementally and refused once they cross the ceiling, so a
// huge Content-Length cannot make the function buffer an arbitrary amount.
const MAX_BODY_BYTES = 8 * 1024 * 1024; // 8 MB
const MAX_ENTRY_PAYLOAD_BYTES = 6 * 1024 * 1024; // 6 MB
const MAX_LICENSE_LENGTH = 4096;
const MAX_GRANT_LENGTH = 512;

// Durable rate limits (see `rate_limit_hit`). Per verified device, per tenant,
// and a sharded global backstop. The shard keeps one row from becoming a
// cross-tenant contention point; an attacker with a valid license can still
// spread load across shards, so the global bucket bounds a single shard, not
// the whole fleet (documented residual risk).
const RATE_WINDOW_SECONDS = 60;
const PUSH_DEVICE_LIMIT = 120;
const PUSH_TENANT_LIMIT = 600;
// Sized for older apps, which ask for each of some 46 tables with a request of
// its own every few seconds; `pull_many` needs one.
const PULL_DEVICE_LIMIT = 900;
const PULL_TENANT_LIMIT = 9000;
const GLOBAL_SHARDS = 8;
const PUSH_GLOBAL_LIMIT_PER_SHARD = 2500;
const PULL_GLOBAL_LIMIT_PER_SHARD = 20000;

// ---------------------------------------------------------------------------
// Privileged state transitions are NOT applied here.
// ---------------------------------------------------------------------------
// This function previously inspected pushed payloads for `status: 'VOIDED'`
// sales and APPROVED/REJECTED void requests and replayed them through
// `pos_void_sale` / `pos_approve_void` / `pos_reject_void`, passing the
// caller-supplied `voided_by` / `decided_by` as `p_user`. Those RPCs only
// check that `p_user` is an OWNER of the tenant — a string any licensed
// device can invent (owner ids are handed out by `pull`'s `users` table).
// A valid license proves tenant + device identity, never WHICH USER acted,
// so a cashier's till could forge owner-authorized voids at will.
//
// The fix is structural, not a filter: the gateway now stages and applies
// only DATA. `pos_create_sale` hardcodes status 'COMPLETED' and
// `pos_sync_apply` inserts void requests as 'PENDING', so a pushed
// VOIDED/APPROVED payload can never become an authoritative transition —
// it lands (or no-ops idempotently) as ordinary content. The authoritative
// transition must come through `pos-api`'s authenticated actions
// (`void_sale`, `approve_void`, `reject_void`), where `p_user` is carved
// from the verified JWT, never from a request body. Devices that recorded
// such a transition offline keep it locally and reconcile it through that
// authenticated path once they can prove owner credentials.
//

// Exported for tests; the Edge Runtime loads this file as the main module,
// so the server still starts in production (same pattern as pos-api).
export async function handleSyncRequest(
  req: Request,
  dbOverride?: any,
): Promise<Response> {
  if (req.method !== "POST") {
    return json({ ok: false, error: "POST required" }, 405);
  }
  const read = await readJsonBody(req, MAX_BODY_BYTES);
  if (!read.ok) return json({ ok: false, error: read.error }, read.status);
  const body: any = read.body;

  const db = dbOverride ?? createClient(SUPABASE_URL, SERVICE_KEY, {
    auth: { persistSession: false },
  });

  // Every action authenticates the same way: a valid signed license.
  const licenseCode = String(body.license ?? "");
  if (licenseCode.length > MAX_LICENSE_LENGTH) {
    return json({ ok: false, error: "License is too long." }, 400);
  }
  let auth:
    | { ok: true; customerId: string; code: string; fingerprint: string }
    | { ok: false; status: number; error: string };
  try {
    auth = await verifyLicense(db, licenseCode);
  } catch (err) {
    console.error("sync auth error:", err);
    auth = { ok: false, status: 500, error: "Internal error." };
  }
  if (!auth.ok) return json({ ok: false, error: auth.error }, auth.status);

  try {
    switch (body.action) {
      case "push":
        return await push(db, auth, body);
      case "pull":
        return await pull(db, auth, body);
      case "pull_many":
        return await pullMany(db, auth, body);
      case "recover":
        return await recover(db, auth, body);
      case "ping":
        return await ping(db, auth);
      default:
        return json(
          { ok: false, error: `Unknown action: ${body.action}` },
          400,
        );
    }
  } catch (err) {
    console.error("sync function error:", err);
    return json({ ok: false, error: "Internal error." }, 500);
  }
}

if (import.meta.main) {
  Deno.serve((req) => handleSyncRequest(req));
}

// ---------------------------------------------------------------------------
// License verification — the entire security boundary of this function.
// Bearer semantics: a valid license_code asserts the device identity inside
// its signed payload; it does not prove the physical device holds a key
// (no challenge-response exists). See docs/LICENSING.md "Limitations".
// ---------------------------------------------------------------------------
async function verifyLicense(db: any, licenseCode: string) {
  if (!licenseCode) return fail(401, "Missing license.");
  const dot = licenseCode.indexOf(".");
  if (dot <= 0) return fail(401, "Malformed license.");
  let payload: any;
  try {
    const payloadBytes = base64UrlDecode(licenseCode.slice(0, dot));
    const signature = base64UrlDecode(licenseCode.slice(dot + 1));
    // Cryptographic check first: tampering with any field breaks this.
    if (!ed25519.verify(signature, payloadBytes, hexToBytes(PUBLIC_KEY_HEX))) {
      return fail(401, "License signature invalid.");
    }
    payload = JSON.parse(new TextDecoder().decode(payloadBytes));
  } catch {
    return fail(401, "License could not be parsed.");
  }

  if (payload.format !== "wholesale-pos-license" || payload.version !== 2) {
    return fail(401, "License format not supported by sync.");
  }
  const code = String(payload.activation_code ?? "");
  const fingerprint = String(payload.device_fingerprint ?? "");
  const customerId = String(payload.customer_id ?? "");
  if (!code || !fingerprint || !customerId) {
    return fail(401, "License fields missing.");
  }

  // Rolling expiry: an old, never-refreshed license must stop syncing.
  const expires = Date.parse(String(payload.expires_at ?? ""));
  if (!Number.isFinite(expires) || expires < Date.now()) {
    return fail(403, "License expired. Re-activate the device.");
  }

  // Server-side revocation beats the license's embedded expiry.
  const { data: licRow } = await db
    .from("licenses").select("revoked_at").eq("activation_code", code)
    .maybeSingle();
  if (!licRow) return fail(403, "License not found.");
  if (licRow.revoked_at) return fail(403, "License revoked.");

  // The presenting device must hold an ACTIVE seat — deactivation cuts sync.
  const { data: seat } = await db.from("device_registrations").select("id")
    .eq("activation_code", code).eq("device_fingerprint", fingerprint)
    .is("revoked_at", null).maybeSingle();
  if (!seat) return fail(403, "Device seat not registered (or deactivated).");

  return { ok: true as const, customerId, code, fingerprint };
}

function fail(status: number, error: string) {
  return { ok: false as const, status, error };
}

// ---------------------------------------------------------------------------
// Action: push — stage a client outbox, then let the server apply it.
// ---------------------------------------------------------------------------
// Entry shape (identical to the local SyncOutboxEntry jsonEncode):
//   { entryId, entityType, entityId, operation: 'upsert'|'delete', payload }
// The payload is stored verbatim; nothing from it is trusted until
// pos_sync_apply re-derives the money through the till RPCs.
async function push(
  db: any,
  auth: { customerId: string; fingerprint: string },
  body: any,
): Promise<Response> {
  const entries = Array.isArray(body.entries) ? body.entries : [];
  if (entries.length === 0) {
    return json({ ok: true, stored: 0, deferred: 0, results: [] });
  }
  if (entries.length > MAX_BATCH) {
    return json(
      { ok: false, error: `Batch too large (max ${MAX_BATCH}).` },
      413,
    );
  }

  // Charged once per request against the VERIFIED device identity. A missing
  // license never reaches here; an X-Forwarded-For header is never consulted.
  const limited = await syncRateLimit(
    db,
    "sync:push",
    auth.customerId,
    auth.fingerprint,
    PUSH_DEVICE_LIMIT,
    PUSH_TENANT_LIMIT,
    PUSH_GLOBAL_LIMIT_PER_SHARD,
  );
  if (!limited.allowed) return tooManyRequests(limited.retryAfter);

  let stored = 0;
  let deferred = 0;
  const results: {
    entryId: string;
    entityId: string;
    status: string;
    error?: string;
  }[] = [];
  const staged: { entryId: string; entityId: string; entityType: string }[] =
    [];

  // Applying is server-owned and idempotent: every staged entry is replayed
  // through pos_create_sale / pos_add_cash_movement, which recompute the money
  // and enforce the shift and receipt invariants. The third argument is the
  // VERIFIED device fingerprint; pos_sync_apply refuses to resolve an actor
  // for any row whose staged device does not match it.
  async function applyStaged() {
    if (staged.length === 0) return;
    // Decided before, but the answer got lost: while the device waited for it,
    // the pull passed over the cloud's own rows, so they are sent once more.
    const again = await db.from("sync_mirror")
      .update({ received_at: new Date().toISOString() })
      .eq("customer_id", auth.customerId)
      .in("apply_status", ["APPLIED", "REJECTED"])
      .in("entity_type", staged.map((s) => s.entityType))
      .in("entity_id", staged.map((s) => s.entityId));
    if (again.error) throw new Error(again.error.message);
    const { data, error } = await db.rpc("pos_sync_apply", {
      p_customer: auth.customerId,
      p_limit: Math.max(staged.length, 200),
      p_device_fingerprint: auth.fingerprint,
    });
    if (error) {
      // The entries are safely stored; report them retryable so the client
      // keeps its outbox until the apply path works again. The raw
      // database error is logged, never returned.
      console.error(
        "sync push apply failed:",
        staged.map((s) => s.entryId).join(","),
        error.message,
      );
      for (const s of staged) {
        results.push({
          entryId: s.entryId,
          entityId: s.entityId,
          status: "failed",
          error: "APPLY_FAILED",
        });
      }
    } else {
      // Read back the verdict per staged entity: APPLIED, REJECTED (permanent,
      // with the server's reason), DEFERRED (waiting for a valid actor grant —
      // the client MUST keep the outbox row) or still PENDING (stored, will be
      // applied on the next push).
      const { data: rows, error: readErr } = await db.from("sync_mirror")
        .select("entity_type, entity_id, device_id, apply_status, apply_error")
        .eq("customer_id", auth.customerId)
        .in("entity_id", staged.map((s) => s.entityId));
      if (readErr) throw new Error(readErr.message);
      const byKey: Record<string, any> = {};
      for (const r of rows ?? []) byKey[`${r.entity_type}:${r.entity_id}`] = r;
      for (const s of staged) {
        const r = byKey[`${s.entityType}:${s.entityId}`];
        const state = String(r?.apply_status ?? "PENDING");
        const reason = String(r?.apply_error ?? "");
        let status: string;
        // Another device's change of the same record took its place before the
        // answer was read: send ours again.
        if (
          r && r.device_id !== auth.fingerprint &&
          MUTABLE_ENTITIES.has(s.entityType)
        ) {
          status = "failed";
        } else if (state === "APPLIED") status = "applied";
        else if (state === "REJECTED") status = "rejected";
        else if (reason.startsWith("ACTOR_AUTH_REQUIRED")) status = "deferred";
        else if (reason.startsWith("RETRYABLE:")) status = "retryable";
        else if (reason.startsWith("DEFERRED:")) status = "deferred";
        else if (reason.startsWith("INVENTORY_CONFLICT:")) status = "deferred";
        else status = "stored";
        if (status === "deferred") deferred++;
        results.push({
          entryId: s.entryId,
          entityId: s.entityId,
          status,
          error: state === "REJECTED" || status === "deferred"
            ? reason
            : undefined,
        });
      }
      // `data` is unused beyond its error; kept for parity with the RPC call.
      void data;
    }
    staged.length = 0;
  }

  for (const entry of entries) {
    const entryId = String(entry.entryId ?? "");
    const entityId = String(entry.entityId ?? "");
    const rawType = String(entry.entityType ?? "");
    const entityType = ENTITY_ALIAS[rawType] ?? "";
    // A type we do not recognise is a permanent rejection: report it per entry
    // so the client drops it instead of acking unprocessed data or retrying
    // forever (audit #20).
    if (!entityType || !entityId) {
      results.push({
        entryId,
        entityId,
        status: "rejected",
        error: !entityType
          ? `unknown entity type: ${rawType}`
          : "missing entity id",
      });
      continue;
    }

    // Per-entry size ceiling. The whole-body limit already bounds the batch;
    // this stops one oversized payload (a giant base64 photo) from consuming
    // the entire allowance and starving every other queued row.
    const payload = entry.payload ?? {};
    let payloadBytes = 0;
    try {
      payloadBytes =
        new TextEncoder().encode(JSON.stringify(payload)).byteLength;
    } catch {
      results.push({
        entryId,
        entityId,
        status: "rejected",
        error: "payload is not serialisable",
      });
      continue;
    }
    if (payloadBytes > MAX_ENTRY_PAYLOAD_BYTES) {
      results.push({
        entryId,
        entityId,
        status: "rejected",
        error: `payload too large (max ${MAX_ENTRY_PAYLOAD_BYTES} bytes)`,
      });
      continue;
    }

    // The raw grant never reaches Postgres. Only its SHA-256 digest is staged,
    // matching pos_actor_grant_hash() so pos_sync_apply can resolve it.
    const grant = String(entry.actorGrant ?? "").trim();
    if (grant.length > MAX_GRANT_LENGTH) {
      results.push({
        entryId,
        entityId,
        status: "rejected",
        error: "actor grant is malformed",
      });
      continue;
    }
    const actorGrantHash = grant ? await sha256Hex(grant) : null;

    // Per-actor grants: a business record can name a
    // creator AND a completer/deleter who are different people. The client
    // sends `actorGrants` as a map of claimed-actor-id -> raw grant token;
    // only SHA-256 digests are staged, keyed the same way, so
    // pos_sync_apply can resolve each actor independently. The key only
    // selects which digest to resolve — the resolved user id is what lands.
    const actorGrantHashes: Record<string, string> = {};
    const rawGrants = entry.actorGrants;
    if (
      rawGrants && typeof rawGrants === "object" && !Array.isArray(rawGrants)
    ) {
      const keys = Object.keys(rawGrants as Record<string, unknown>);
      if (keys.length > 16) {
        results.push({
          entryId,
          entityId,
          status: "rejected",
          error: "too many actor grants",
        });
        continue;
      }
      for (const k of keys) {
        const v = String((rawGrants as Record<string, unknown>)[k] ?? "")
          .trim();
        if (!v || v.length > MAX_GRANT_LENGTH) continue;
        actorGrantHashes[k.slice(0, 128)] = await sha256Hex(v);
      }
    }

    // Append-only for the ledger. An entity that is already staged (pending or
    // already applied) is left untouched, so a replay cannot overwrite an applied
    // row with a different payload.
    //
    // Mutable master data is the reverse: the new version replaces the old copy
    // and is pushed back through the apply pass (`apply_status = 'PENDING'`),
    // otherwise the device would be told 'stored' for a row the cloud had already
    // applied and its edit would be silently dropped.
    const mutable = MUTABLE_ENTITIES.has(entityType);
    // Two changes of one record in one batch: apply the first before the second
    // takes its place. Each has its own author, and its own rights.
    if (
      mutable &&
      staged.some((s) => s.entityType === entityType && s.entityId === entityId)
    ) await applyStaged();
    const now = new Date().toISOString();
    const staging: Record<string, unknown> = {
      customer_id: auth.customerId,
      entity_type: entityType,
      entity_id: entityId,
      operation: String(entry.operation ?? "UPSERT").toUpperCase(),
      device_id: auth.fingerprint,
      payload,
      actor_grant_hash: actorGrantHash,
      actor_grant_hashes: Object.keys(actorGrantHashes).length > 0
        ? actorGrantHashes
        : null,
    };
    if (mutable) {
      staging.received_at = now;
      staging.apply_status = "PENDING";
      staging.apply_error = null;
      staging.applied_at = null;
    }
    const ins = await db.from("sync_mirror").upsert(staging, {
      onConflict: "customer_id,entity_type,entity_id",
      ignoreDuplicates: !mutable,
    });
    if (ins.error) {
      // Raw Postgres text stays in the server log, keyed by entry.
      console.error("sync push store failed:", entryId, ins.error.message);
      results.push({
        entryId,
        entityId,
        status: "failed",
        error: "STORE_FAILED",
      });
      continue;
    }
    if (!mutable) {
      // A ledger row staged earlier may still be PENDING because its grant was
      // missing/expired. Refresh the grant and arrival stamp so a re-push after
      // re-login can resolve the actor. Applied rows are never touched.
      const up = await db.from("sync_mirror").update({
        actor_grant_hash: actorGrantHash,
        actor_grant_hashes: Object.keys(actorGrantHashes).length > 0
          ? actorGrantHashes
          : null,
        received_at: now,
      })
        .eq("customer_id", auth.customerId)
        .eq("entity_type", entityType)
        .eq("entity_id", entityId)
        .eq("apply_status", "PENDING");
      if (up.error) {
        console.error("sync push refresh failed:", entryId, up.error.message);
        results.push({
          entryId,
          entityId,
          status: "failed",
          error: "STORE_FAILED",
        });
        continue;
      }
    }
    stored++;
    staged.push({ entryId, entityId, entityType });
  }

  await applyStaged();

  // No privileged transitions are applied from pushed payloads (see the
  // comment where terminalState used to live). A pushed VOIDED sale or a
  // decided void request is staged as data only: pos_sync_apply inserts the
  // sale as COMPLETED and the request as PENDING, and the authoritative
  // transition must arrive through pos-api's JWT-authenticated actions.
  // SYNC-05: the request itself was valid, so the answer is ok:true and the
  // per-entry verdicts decide what the till does. A failed entry stays queued
  // on the device and is retried; ok:false is kept for request-level errors
  // only, because the device discards every verdict on ok:false and would
  // resend the whole batch forever.
  const failed = results.filter((r) => r.status === "failed").length;
  // Once in about 50 pushes, so every day or two: drop old sync copies.
  if (Math.random() < 0.02) {
    const { error } = await db.rpc("pos_tidy", {
      p_customer: auth.customerId,
    });
    if (error) console.error("pos_tidy failed:", error.message);
  }
  return json({
    ok: true,
    stored,
    deferred,
    failed,
    results,
  });
}

// ---------------------------------------------------------------------------
// Action: recover — deliberate operator retry of quarantined records.
// ---------------------------------------------------------------------------
// A local outbox row the cloud permanently refused sits in quarantine. Re-
// queueing it locally changes nothing: the staged sync_mirror row is still
// REJECTED and every apply refuses it identically. This action asks
// pos_sync_recover to re-queue ONLY still-REJECTED rows and re-run them through
// pos_sync_apply — the same validation path as a fresh push — so grants,
// permissions and payloads are genuinely re-checked. APPLIED rows are never
// touched, the apply RPCs' idempotency prevents duplicate money
// transactions, and every recovery is audit-logged server-side.
//
//   { action: 'recover', license: '<licenseCode>',
//     entries: [{ entryId, entityType, entityId }] }
//     -> { ok, results: [{entryId, entityId, status, error?}] }
//        status: applied | rejected | deferred | stored | missing
async function recover(
  db: any,
  auth: { customerId: string; fingerprint: string },
  body: any,
): Promise<Response> {
  const entries = Array.isArray(body.entries) ? body.entries : [];
  if (entries.length === 0) {
    return json({ ok: true, results: [] });
  }
  if (entries.length > 200) {
    return json({ ok: false, error: "Batch too large (max 200)." }, 413);
  }

  const limited = await syncRateLimit(
    db,
    "sync:recover",
    auth.customerId,
    auth.fingerprint,
    PUSH_DEVICE_LIMIT,
    PUSH_TENANT_LIMIT,
    PUSH_GLOBAL_LIMIT_PER_SHARD,
  );
  if (!limited.allowed) return tooManyRequests(limited.retryAfter);

  // Fold the client's local vocabulary onto staging entity names exactly like
  // push does; entries that cannot be named are refused per-entry.
  const requested: {
    entry_id: string;
    entity_type: string;
    entity_id: string;
  }[] = [];
  const results: {
    entryId: string;
    entityId: string;
    status: string;
    error?: string;
  }[] = [];
  for (const entry of entries) {
    const entryId = String(entry.entryId ?? "");
    const entityId = String(entry.entityId ?? "");
    const rawType = String(entry.entityType ?? "");
    const entityType = ENTITY_ALIAS[rawType] ?? "";
    if (!entityType || !entityId) {
      results.push({
        entryId,
        entityId,
        status: "rejected",
        error: !entityType
          ? `unknown entity type: ${rawType}`
          : "missing entity id",
      });
      continue;
    }
    requested.push({
      entry_id: entryId,
      entity_type: entityType,
      entity_id: entityId,
    });
  }

  if (requested.length > 0) {
    const { data, error } = await db.rpc("pos_sync_recover", {
      p_customer: auth.customerId,
      p_device_fingerprint: auth.fingerprint,
      p_entries: requested,
    });
    if (error) throw new Error(error.message);
    const verdicts = (data as Record<string, unknown>)?.results;
    if (Array.isArray(verdicts)) {
      // The RPC echoes entry_id/entity_id back; join on entity identity as a
      // fallback for a verdict that lost its echo.
      const byKey: Record<string, any> = {};
      for (const v of verdicts) {
        if (v && typeof v === "object") {
          byKey[`${v.entity_type}:${v.entity_id}`] = v;
        }
      }
      const wanted = new Map(
        requested.map((r) => [`${r.entity_type}:${r.entity_id}`, r]),
      );
      for (const v of verdicts) {
        if (!v || typeof v !== "object") continue;
        const key = `${v.entity_type}:${v.entity_id}`;
        const req = wanted.get(key);
        results.push({
          entryId: String(v.entry_id ?? req?.entry_id ?? ""),
          entityId: String(v.entity_id ?? req?.entity_id ?? ""),
          status: String(v.status ?? "stored"),
          error: v.error == null ? undefined : String(v.error),
        });
        byKey[key] = undefined as any;
      }
      // A requested entry with no verdict at all stays 'stored' — the client
      // keeps it queued rather than guessing.
      for (const [key, req] of wanted) {
        if (byKey[key] !== undefined) continue;
        results.push({
          entryId: req.entry_id,
          entityId: req.entity_id,
          status: "stored",
        });
      }
    }
  }

  return json({ ok: true, results });
}

// True when the presented actor grant is live on this device and names an
// owner of this shop. Anything else reads as "no": the page is just empty.
async function isOwnerGrant(
  db: any,
  auth: { customerId: string; fingerprint: string },
  rawGrant: unknown,
): Promise<boolean> {
  const grant = String(rawGrant ?? "").trim();
  if (!grant || grant.length > MAX_GRANT_LENGTH) return false;
  const { data, error } = await db.rpc("pos_resolve_actor_grant", {
    p_customer: auth.customerId,
    p_grant_hash: await sha256Hex(grant),
    p_device_fingerprint: auth.fingerprint,
  });
  if (error) throw new Error(`owner grant: ${error.message}`);
  return data?.[0]?.role === "OWNER";
}

// ---------------------------------------------------------------------------
// Action: pull — delta feed so every device of a shop sees the same ledger.
// Clients page ONE table at a time (a keyset cursor is only ordered within a
// single table), so `tables: ['sales']` is the normal call shape.
// ---------------------------------------------------------------------------
async function pull(
  db: any,
  auth: { customerId: string; fingerprint: string },
  body: any,
): Promise<Response> {
  const limited = await syncRateLimit(
    db,
    "sync:pull",
    auth.customerId,
    auth.fingerprint,
    PULL_DEVICE_LIMIT,
    PULL_TENANT_LIMIT,
    PULL_GLOBAL_LIMIT_PER_SHARD,
  );
  if (!limited.allowed) return tooManyRequests(limited.retryAfter);

  // Cursor is either a movement sequence {seq} (stock_movements only), a
  // keyset {received_at, id} or {received_at, k:{...}} (preferred, exact
  // pagination), or a bare `since` ISO timestamp (legacy first page).
  // received_at alone is ambiguous because a push stamps every row it
  // applied with one timestamp, so the key tiebreaker makes the walk
  // strictly ordered and gap-free.
  const cursor = body.cursor && typeof body.cursor === "object"
    ? body.cursor
    : null;
  if (cursor && !isValidCursor(cursor)) {
    return json({ ok: false, error: "Invalid cursor." }, 400);
  }
  // A first sync has no cursor yet. Start from the beginning of the tenant's
  // history instead of rejecting the call — the request is already
  // authenticated by a signed license, and the tenant filter is applied below.
  const since = String(body.since ?? "") || "1970-01-01T00:00:00Z";
  if (!cursor && Number.isNaN(Date.parse(since))) {
    return json({
      ok: false,
      error: "since must be an ISO timestamp, or pass a cursor.",
    }, 400);
  }
  // Exactly ONE table per request. A keyset cursor is ordered within a single
  // table; paging several tables together advances one shared cursor past rows
  // a quieter table has not delivered yet, silently losing them. The client
  // already walks the tables in dependency order, one at a time.
  const requested: string[] = Array.isArray(body.tables)
    ? body.tables.map((t: unknown) => String(t))
    : [];
  if (requested.length !== 1) {
    return json({
      ok: false,
      error: `tables must name exactly one table: ${TABLES.join(", ")}`,
    }, 400);
  }
  const wanted = requested[0];
  if (!TABLES.includes(wanted)) {
    return json({
      ok: false,
      error: `tables must be one of: ${TABLES.join(", ")}`,
    }, 400);
  }
  // Rows per table per page. Callers loop on has_more/next_cursor so a busy
  // tenant's backlog is delivered in full rather than silently truncated at a
  // hard cap (audit #12: skipped rows / no pagination).
  const pageLimit = Math.min(Math.max(Number(body.limit) || 1000, 1), 1000);

  const spec = PULL_TABLES[wanted];
  if (spec.ownerOnly && !await isOwnerGrant(db, auth, body.actorGrant)) {
    return json({
      ok: true,
      changes: { [wanted]: [] },
      server_time: new Date().toISOString(),
      next_cursor: null,
      has_more: false,
    });
  }
  const page = await pullPage(
    db,
    auth.customerId,
    wanted,
    cursor,
    since,
    pageLimit,
  );
  return json({
    ok: true,
    changes: { [wanted]: page.rows },
    server_time: new Date().toISOString(),
    next_cursor: page.next_cursor,
    has_more: page.has_more,
  });
}

function isValidCursor(cursor: Record<string, any>): boolean {
  // The cursor is interpolated into a PostgREST `.or(...)` expression, which
  // parses commas, parentheses and dots — every value is quoted by
  // pgrstQuote before it touches the query string, and BOTH halves are
  // validated against their real shapes first, so a crafted cursor cannot
  // inject extra filter terms (or escape the tenant filter). Ids are NOT
  // restricted to the old [A-Za-z0-9_-] shape: the server itself mints ids
  // like 'inventory-conflict:<movement>' and 'si-sync-<uuid>-<uuid>' (81
  // chars), so the bound is length + no control characters instead.
  const cSeq = String(cursor.seq ?? "");
  const cAt = String(cursor.received_at ?? "");
  const sequenceCursor = cSeq !== "" && cAt === "" && cursor.id == null &&
    cursor.k == null;
  if (sequenceCursor) {
    if (!/^[0-9]{1,18}$/.test(cSeq)) {
      return false;
    }
  } else {
    const kObj = cursor.k;
    const kValid = kObj != null && typeof kObj === "object" &&
      Object.values(kObj as Record<string, unknown>).every(isCursorValue);
    if (
      !/^[0-9T:.+\-]{10,40}Z?$/.test(cAt) ||
      Number.isNaN(Date.parse(cAt)) ||
      (!isCursorValue(cursor.id) && !kValid)
    ) {
      return false;
    }
  }
  return true;
}

/// A row is stamped when its transaction STARTS but appears when it commits, so
/// a slow writer can surface a row older than one already handed out. The last
/// page therefore never moves the cursor past the newest [SETTLE]: those
/// rows are simply sent again (every applier is idempotent) until they settle.
export const SETTLE = { ms: 15_000 };

async function pullPage(
  db: any,
  customerId: string,
  t: string,
  cursor: Record<string, any> | null,
  since: string,
  pageLimit: number,
): Promise<
  {
    rows: any[];
    next_cursor: Record<string, unknown> | null;
    has_more: boolean;
  }
> {
  const spec = PULL_TABLES[t];
  const keys = spec.keys ?? ["id"];
  let q = db.from(spec.from).select(spec.select).eq(
    "customer_id",
    customerId,
  );
  if (t === "stock_movements") {
    const cSeq = String(cursor?.seq ?? "0");
    q = q.eq("status", "APPLIED").gt("cloud_seq", cSeq);
  } else if (cursor) {
    const cAt = String(cursor.received_at ?? "");
    const kObj = cursor.k;
    const kValues = kObj != null && typeof kObj === "object"
      ? kObj as Record<string, unknown>
      : null;
    const hasKeyset = kValues != null &&
      keys.every((key) => isCursorValue(kValues[key]));
    if (hasKeyset) {
      // {received_at, k:{<key>: value}} — the multi-key cursor this table
      // itself emitted on its last page.
      q = q.or(keysetFilter(cAt, keys, (key) => String(kValues![key])));
    } else if (keys.length === 1 && isCursorValue(cursor[keys[0]])) {
      // {received_at, id} — the shape single-key tables have always used.
      q = q.or(
        keysetFilter(cAt, keys, (key) => String(cursor[keys[0]])),
      );
    } else {
      // Shape mismatch — e.g. an old {received_at,id} cursor handed to a
      // multi-key table, or an id-less cursor. Restart at that
      // received_at with >= semantics: pages may repeat rows, but every
      // applier is an upsert, so duplicates converge and no row is lost.
      q = q.gte("received_at", cAt);
    }
  } else {
    q = q.gt("received_at", since);
  }
  const query = t === "stock_movements"
    ? q.order("cloud_seq", { ascending: true })
    : ["received_at", ...keys].reduce(
      (qq: any, col: string) => qq.order(col, { ascending: true }),
      q,
    );
  const { data, error } = await query.limit(pageLimit);
  if (error) throw new Error(`pull ${t}: ${error.message}`);
  const rows = data ?? [];
  const hasMore = rows.length === pageLimit;
  if (t === "stock_movements") {
    // cloud_seq is handed out under the tenant lock: already in commit order.
    const last = rows[rows.length - 1];
    return {
      rows,
      next_cursor: last ? { seq: String(last.cloud_seq) } : null,
      has_more: hasMore,
    };
  }
  const settled = Date.now() - SETTLE.ms;
  const last = hasMore
    ? rows[rows.length - 1]
    : rows.findLast((r: any) => !(Date.parse(r.received_at) > settled));
  return {
    rows,
    next_cursor: !last ? null : keys.length === 1
      ? {
        received_at: String(last.received_at),
        [keys[0]]: String(last[keys[0]]),
      }
      : {
        received_at: String(last.received_at),
        k: Object.fromEntries(keys.map((key) => [key, String(last[key])])),
      },
    has_more: hasMore,
  };
}

// ---------------------------------------------------------------------------
// Action: pull_many — one request per sync round instead of one per table.
// Body: { pages: [{ table, cursor? }, ...], limit? } in the caller's
// dependency order. The answer holds only the tables that have rows, in that
// order. It stops after a table with more pages (its children must wait) or
// once the answer is large; `next` then names the first table not looked at.
// ---------------------------------------------------------------------------
const PULL_MANY_ROWS = 2000;

async function pullMany(
  db: any,
  auth: { customerId: string; fingerprint: string },
  body: any,
): Promise<Response> {
  const limited = await syncRateLimit(
    db,
    "sync:pull",
    auth.customerId,
    auth.fingerprint,
    PULL_DEVICE_LIMIT,
    PULL_TENANT_LIMIT,
    PULL_GLOBAL_LIMIT_PER_SHARD,
  );
  if (!limited.allowed) return tooManyRequests(limited.retryAfter);

  const pages: any[] = Array.isArray(body.pages) ? body.pages : [];
  const names = pages.map((p) => String(p?.table ?? ""));
  if (
    pages.length === 0 || new Set(names).size !== names.length ||
    !names.every((t) => TABLES.includes(t))
  ) {
    return json({
      ok: false,
      error: `pages must name each table once: ${TABLES.join(", ")}`,
    }, 400);
  }
  for (const p of pages) {
    if (p.cursor == null) continue;
    if (typeof p.cursor !== "object" || !isValidCursor(p.cursor)) {
      return json({ ok: false, error: "Invalid cursor." }, 400);
    }
  }
  const pageLimit = Math.min(Math.max(Number(body.limit) || 1000, 1), 1000);

  const owner = names.some((t) => PULL_TABLES[t].ownerOnly) &&
    await isOwnerGrant(db, auth, body.actorGrant);
  const asked = pages.filter((p) => owner || !PULL_TABLES[p.table].ownerOnly);

  // One query finds the tables with news; on a quiet round that is all.
  const { data, error } = await db.rpc("pos_sync_changed", {
    p_customer: auth.customerId,
    p_pages: asked.map((p) => {
      const keys = PULL_TABLES[p.table].keys ?? ["id"];
      const c = p.cursor ?? {};
      const values = keys.map((key) => keys.length === 1 ? c[key] : c.k?.[key]);
      return {
        table: p.table,
        from: PULL_TABLES[p.table].from,
        seq: p.table === "stock_movements" ? String(c.seq ?? "0") : null,
        at: c.received_at ?? null,
        // A cursor of another shape restarts at its time, like pullPage does.
        ...(values.every(isCursorValue) ? { keys, values } : {}),
      };
    }),
  });
  if (error) throw new Error(`pull_many: ${error.message}`);
  const changed = new Set<string>(data ?? []);

  const out: unknown[] = [];
  let total = 0;
  let next: string | null = null;
  for (const [i, p] of asked.entries()) {
    if (!changed.has(p.table)) continue;
    const page = await pullPage(
      db,
      auth.customerId,
      p.table,
      p.cursor ?? null,
      "1970-01-01T00:00:00Z",
      pageLimit,
    );
    out.push({ table: p.table, ...page });
    total += page.rows.length;
    if (page.has_more || total >= PULL_MANY_ROWS) {
      next = asked[i + 1]?.table ?? null;
      break;
    }
  }
  return json({ ok: true, pages: out, next });
}

// ---------------------------------------------------------------------------
// Action: ping — cheap "is my seat still valid / server reachable" probe.
// ---------------------------------------------------------------------------
async function ping(
  db: any,
  auth: { customerId: string; code: string },
): Promise<Response> {
  const { count } = await db.from("device_registrations")
    .select("*", { count: "exact", head: true })
    .eq("activation_code", auth.code).is("revoked_at", null);
  return json({
    ok: true,
    customer_id: auth.customerId,
    seats_active: count ?? 0,
  });
}

// ---------------------------------------------------------------------------
// Helpers (base64url + hex; verification canonicalization already happened
// inside the signed bytes — we parse the payload as-is, the SIGNATURE is over
// the exact bytes the licensing function canonicalized, so re-encoding is
// never needed here.)
// ---------------------------------------------------------------------------
function base64UrlDecode(s: string): Uint8Array {
  const pad = s.length % 4 === 0 ? "" : "=".repeat(4 - (s.length % 4));
  const b64 = s.replace(/-/g, "+").replace(/_/g, "/");
  const bin = atob(b64 + pad);
  const out = new Uint8Array(bin.length);
  for (let i = 0; i < bin.length; i++) out[i] = bin.charCodeAt(i);
  return out;
}
function hexToBytes(hex: string): Uint8Array {
  const clean = hex.trim();
  const out = new Uint8Array(clean.length / 2);
  for (let i = 0; i < out.length; i++) {
    out[i] = parseInt(clean.substring(i * 2, i * 2 + 2), 16);
  }
  return out;
}
// ---------------------------------------------------------------------------
// Pull cursor helpers
// ---------------------------------------------------------------------------

/// A cursor key value: any string the server itself can mint — ids like
/// 'inventory-conflict:<movement_id>', 'reconcile:<id>' or the 81-char
/// 'si-sync-<uuid>-<uuid>' — bounded by length and free of control
/// characters, which is everything PostgREST quoting cannot express anyway.
function isCursorValue(value: unknown): value is string {
  if (typeof value !== "string" || value.length < 1 || value.length > 200) {
    return false;
  }
  for (const ch of value) {
    if (ch.charCodeAt(0) < 0x20) return false;
  }
  return true;
}

/// Quotes one value for interpolation into a PostgREST `.or(...)`/`.and(...)`
/// filter expression: wrapped in double quotes, with backslash and
/// double-quote backslash-escaped, so commas, parentheses, dots and quotes
/// inside the value are data, never syntax.
function pgrstQuote(value: string): string {
  return `"${value.replace(/\\/g, "\\\\").replace(/"/g, '\\"')}"`;
}

/// The lexicographic keyset filter for `received_at` plus [keys]:
///   received_at > cAt
///   OR (received_at = cAt AND k1 > v1)
///   OR (received_at = cAt AND k1 = v1 AND k2 > v2) ...
/// Every cursor value goes through [pgrstQuote]; the tenant filter stays a
/// separate `.eq`, never inside this string.
function keysetFilter(
  cAt: string,
  keys: string[],
  value: (key: string) => string,
): string {
  const ors = keys.map((_, i) => {
    const ands = [`received_at.eq.${pgrstQuote(cAt)}`];
    for (let j = 0; j < i; j++) {
      ands.push(`${keys[j]}.eq.${pgrstQuote(value(keys[j]))}`);
    }
    ands.push(`${keys[i]}.gt.${pgrstQuote(value(keys[i]))}`);
    return `and(${ands.join(",")})`;
  });
  return [`received_at.gt.${pgrstQuote(cAt)}`, ...ors].join(",");
}

// ---------------------------------------------------------------------------
// Abuse-control helpers
// ---------------------------------------------------------------------------

/// Read the request body incrementally, refusing anything over [maxBytes].
/// `Content-Length` is checked first as a cheap rejection, but the streaming
/// count is the real bound (a chunked request may omit or lie about it).
async function readJsonBody(
  req: Request,
  maxBytes: number,
): Promise<
  { ok: true; body: any } | { ok: false; status: number; error: string }
> {
  const declared = Number(req.headers.get("content-length") ?? "");
  if (Number.isFinite(declared) && declared > maxBytes) {
    return { ok: false, status: 413, error: "Request body too large." };
  }
  if (!req.body) return { ok: false, status: 400, error: "Invalid JSON" };
  const reader = req.body.getReader();
  const chunks: Uint8Array[] = [];
  let total = 0;
  try {
    while (true) {
      const { done, value } = await reader.read();
      if (done) break;
      if (!value) continue;
      total += value.byteLength;
      if (total > maxBytes) {
        await reader.cancel().catch(() => {});
        return { ok: false, status: 413, error: "Request body too large." };
      }
      chunks.push(value);
    }
  } catch {
    return { ok: false, status: 400, error: "Invalid JSON" };
  }
  const bytes = new Uint8Array(total);
  let offset = 0;
  for (const chunk of chunks) {
    bytes.set(chunk, offset);
    offset += chunk.byteLength;
  }
  try {
    return { ok: true, body: JSON.parse(new TextDecoder().decode(bytes)) };
  } catch {
    return { ok: false, status: 400, error: "Invalid JSON" };
  }
}

/// Lowercase hex SHA-256, matching `pos_actor_grant_hash()` in SQL.
async function sha256Hex(value: string): Promise<string> {
  const digest = await crypto.subtle.digest(
    "SHA-256",
    new TextEncoder().encode(value),
  );
  return Array.from(new Uint8Array(digest))
    .map((b) => b.toString(16).padStart(2, "0"))
    .join("");
}

/// Durable per-device + per-tenant + sharded-global throttle. Identity is the
/// VERIFIED (customer, device fingerprint) pair from the signed license, never
/// a client header. Each call charges one hit in every bucket; the first
/// refusal wins. A global bucket is sharded so a single row is not a
/// cross-tenant contention point, at the documented cost that a fleet-wide
/// flood is bounded per shard rather than in one counter.
async function syncRateLimit(
  db: any,
  scope: string,
  customerId: string,
  fingerprint: string,
  deviceLimit: number,
  tenantLimit: number,
  globalLimitPerShard: number,
): Promise<{ allowed: boolean; retryAfter: number }> {
  const deviceKey = `sync:${scope}:device:${await sha256Hex(
    `${customerId}|${fingerprint}`,
  )}`;
  const tenantKey = `sync:${scope}:tenant:${await sha256Hex(customerId)}`;
  const shardSeed = await sha256Hex(`${scope}|${customerId}|${fingerprint}`);
  const shard = parseInt(shardSeed.slice(0, 8), 16) % GLOBAL_SHARDS;
  const globalKey = `sync:${scope}:global:${shard}`;
  const buckets: [string, number][] = [
    [deviceKey, deviceLimit],
    [tenantKey, tenantLimit],
    [globalKey, globalLimitPerShard],
  ];
  for (const [key, limit] of buckets) {
    const { data, error } = await db.rpc("rate_limit_hit", {
      p_key: key,
      p_limit: limit,
      p_window_seconds: RATE_WINDOW_SECONDS,
      p_charge: true,
    });
    if (error) throw new Error(error.message);
    const r = (data ?? {}) as Record<string, unknown>;
    if (r.allowed === false) {
      return {
        allowed: false,
        retryAfter: Number(r.retry_after_seconds ?? RATE_WINDOW_SECONDS),
      };
    }
  }
  return { allowed: true, retryAfter: 0 };
}

function tooManyRequests(retryAfter: number): Response {
  return json({
    ok: false,
    error: `Too many sync requests. Retry in ${retryAfter}s.`,
    retry_after_seconds: retryAfter,
  }, 429);
}

function json(body: unknown, status = 200): Response {
  return new Response(JSON.stringify(body), {
    status,
    headers: { "Content-Type": "application/json" },
  });
}
