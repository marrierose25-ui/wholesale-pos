#!/usr/bin/env python3
"""Assemble the rewritten 20270120000000_round3.sql.

Hand-written sections live in _round3_parts.sql. Verbatim copies come from
20270118000000_bulk_orders.sql (bulk order json/payload/save_core, the stock
operation poster, the shift drawer family) and 20270119000000_shop_profile.sql
(pos_sync_apply_inventory_base) and 20261231000000_store_auto_picklist.sql
(pos_sync_apply), each with the Round 3 adaptations the review requires.
"""
import pathlib

ROOT = pathlib.Path(__file__).parent.parent.parent / "migrations"
B18 = (ROOT / "20270118000000_bulk_orders.sql").read_text().splitlines()
SP = (ROOT / "20270119000000_shop_profile.sql").read_text().splitlines()
S31 = (ROOT / "20261231000000_store_auto_picklist.sql").read_text().splitlines()
OLD = (pathlib.Path(__file__).parent / "_round3_original.sql").read_text().splitlines()
PARTS = (pathlib.Path(__file__).parent / "_round3_parts.sql").read_text()

def chunk(lines, a, b):  # 1-based inclusive
    return "\n".join(lines[a - 1 : b])

# --- Section 1: header + additive ALTERs (unchanged from the old file) ------
out = []
out.append("-- ROUND 3 DATA (schema v50). Additive only. No table rebuilds.")
out.append("")
out.append(chunk(OLD, 3, 23))  # ALTER TABLE blocks for products/bulk/cash/sales
out.append("")

# --- Section 2: tenant-scoped sale-edit ledger tables -----------------------
out.append("""
-- B4: the sale-edit ledger is tenant-scoped exactly like sale_payments: the
-- PK is (customer_id, id), lookups filter by customer, and RLS is enabled
-- with the same grant shape (only service tools reach these tables).
CREATE TABLE IF NOT EXISTS public.sale_revisions (
  id text NOT NULL,
  customer_id uuid NOT NULL,
  sale_id text NOT NULL,
  revision_no integer NOT NULL,
  edited_by text NOT NULL,
  edited_at timestamptz NOT NULL,
  kind text NOT NULL CHECK (kind IN ('ITEMS', 'PAYMENTS', 'RETURN')),
  before_json jsonb NOT NULL,
  after_json jsonb NOT NULL,
  note text,
  received_at timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT sale_revisions_pkey PRIMARY KEY (customer_id, id),
  CONSTRAINT sale_revisions_customer_id_fkey FOREIGN KEY (customer_id)
    REFERENCES public.customers(id),
  CONSTRAINT sale_revisions_sale_fkey FOREIGN KEY (customer_id, sale_id)
    REFERENCES public.sales(customer_id, id) ON DELETE CASCADE,
  CONSTRAINT sale_revisions_sale_rev_unique UNIQUE (customer_id, sale_id, revision_no)
);

ALTER TABLE public.sale_revisions ENABLE ROW LEVEL SECURITY;

CREATE INDEX IF NOT EXISTS sale_revisions_customer_sale
  ON public.sale_revisions USING btree (customer_id, sale_id);

CREATE TRIGGER touch_received_at
  BEFORE UPDATE ON public.sale_revisions
  FOR EACH ROW
  EXECUTE FUNCTION public.pos_touch_received_at();

GRANT DELETE, INSERT, MAINTAIN, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE
  ON TABLE "public"."sale_revisions" TO "service_role";
REVOKE ALL ON TABLE "public"."sale_revisions" FROM "postgres";
GRANT DELETE, INSERT, MAINTAIN, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE
  ON TABLE "public"."sale_revisions" TO "postgres";
REVOKE ALL ON TABLE "public"."sale_revisions" FROM "anon", "authenticated";

CREATE TABLE IF NOT EXISTS public.sale_payment_changes (
  id text NOT NULL,
  customer_id uuid NOT NULL,
  sale_id text NOT NULL,
  revision_id text NOT NULL,
  method text NOT NULL CHECK (method IN ('CASH', 'BANK', 'LOAN')),
  delta_minor_units bigint NOT NULL CHECK (delta_minor_units <> 0),
  created_at timestamptz NOT NULL,
  user_id text NOT NULL,
  received_at timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT sale_payment_changes_pkey PRIMARY KEY (customer_id, id),
  CONSTRAINT sale_payment_changes_customer_id_fkey FOREIGN KEY (customer_id)
    REFERENCES public.customers(id),
  CONSTRAINT sale_payment_changes_sale_fkey FOREIGN KEY (customer_id, sale_id)
    REFERENCES public.sales(customer_id, id) ON DELETE CASCADE,
  CONSTRAINT sale_payment_changes_method_delta CHECK (delta_minor_units <> 0)
);

ALTER TABLE public.sale_payment_changes ENABLE ROW LEVEL SECURITY;

CREATE INDEX IF NOT EXISTS sale_payment_changes_customer_sale
  ON public.sale_payment_changes USING btree (customer_id, sale_id);

CREATE TRIGGER touch_received_at
  BEFORE UPDATE ON public.sale_payment_changes
  FOR EACH ROW
  EXECUTE FUNCTION public.pos_touch_received_at();

GRANT DELETE, INSERT, MAINTAIN, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE
  ON TABLE "public"."sale_payment_changes" TO "service_role";
REVOKE ALL ON TABLE "public"."sale_payment_changes" FROM "postgres";
GRANT DELETE, INSERT, MAINTAIN, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE
  ON TABLE "public"."sale_payment_changes" TO "postgres";
REVOKE ALL ON TABLE "public"."sale_payment_changes" FROM "anon", "authenticated";
""")
out.append("")

# --- Section 3: release guard + mark paid step (unchanged from old file) ----
out.append(chunk(OLD, 23, 67))
out.append("")

# --- Section 4: hand-written parts (void request, sale edit, register days) -
out.append(PARTS.rstrip())
out.append("")

# --- Section 5: pos_bulk_order_json + payload + save_core copies ------------
json_copy = chunk(B18, 378, 458)
json_copy = json_copy.replace(
    "    'released_by', o.released_by,\n",
    "    'released_by', o.released_by,\n"
    "    'paid_step_at', o.paid_step_at,\n"
    "    'paid_step_by', o.paid_step_by,\n",
    1,
)
out.append(json_copy)
out.append("")

payload_copy = chunk(B18, 1179, 1219)
payload_copy = payload_copy.replace(
    "      'released_by', o.released_by,\n",
    "      'released_by', o.released_by,\n"
    "      'paid_step_at', o.paid_step_at,\n"
    "      'paid_step_by', o.paid_step_by,\n",
    1,
)
out.append(payload_copy)
out.append("")

save_copy = chunk(B18, 459, 847)
save_copy = save_copy.replace(
    "  v_checked_at  timestamptz;\n  v_checked_by  text;\n",
    "  v_checked_at  timestamptz;\n  v_checked_by  text;\n"
    "  v_paid_step_at timestamptz;\n  v_paid_step_by text;\n",
    1,
)
save_copy = save_copy.replace(
    "  v_checked_at := NULLIF(v_bo->>'checked_at', '')::timestamptz;\n"
    "  v_checked_by := NULLIF(v_bo->>'checked_by', '');\n",
    "  v_checked_at := NULLIF(v_bo->>'checked_at', '')::timestamptz;\n"
    "  v_checked_by := NULLIF(v_bo->>'checked_by', '');\n"
    "  -- R3-B: the Paid step rides with the payload like every other state\n"
    "  -- field. One-way: an existing stamp is never cleared by a re-save.\n"
    "  v_paid_step_at := NULLIF(v_bo->>'paid_step_at', '')::timestamptz;\n"
    "  v_paid_step_by := NULLIF(v_bo->>'paid_step_by', '');\n",
    1,
)
save_copy = save_copy.replace(
    "      checked_at, checked_by, released_at, released_by,\n"
    "      cancelled_at, cancelled_by, received_at)\n",
    "      checked_at, checked_by, released_at, released_by,\n"
    "      paid_step_at, paid_step_by,\n"
    "      cancelled_at, cancelled_by, received_at)\n",
    1,
)
save_copy = save_copy.replace(
    "      v_checked_at, v_checked_by, v_released_at, v_released_by,\n"
    "      v_cancelled_at, v_cancelled_by, now());\n",
    "      v_checked_at, v_checked_by, v_released_at, v_released_by,\n"
    "      v_paid_step_at, v_paid_step_by,\n"
    "      v_cancelled_at, v_cancelled_by, now());\n",
    1,
)
save_copy = save_copy.replace(
    "    released_at = v_released_at,\n    released_by = v_released_by,\n",
    "    released_at = v_released_at,\n    released_by = v_released_by,\n"
    "    paid_step_at = COALESCE(v_existing.paid_step_at, v_paid_step_at),\n"
    "    paid_step_by = COALESCE(v_existing.paid_step_by, v_paid_step_by),\n",
    1,
)
assert "paid_step_at = COALESCE(v_existing.paid_step_at" in save_copy
out.append(save_copy)
out.append("")

# --- Section 6: stock operation poster with SALE_EDIT cost-bearing returns --
stock_copy = chunk(B18, 1733, 2003)
stock_copy = stock_copy.replace(
    "OR (v_mkind = 'ADJUSTMENT_IN' AND v_source_kind IN ('PICKUP_CANCEL', 'BULK_ORDER_RETURN'))",
    "OR (v_mkind = 'ADJUSTMENT_IN' AND v_source_kind IN "
    "('PICKUP_CANCEL', 'BULK_ORDER_RETURN', 'SALE_EDIT'))",
    1,
)
assert "'SALE_EDIT'" in stock_copy
out.append(stock_copy)
out.append("")

# --- Section 7: shift drawer family with APPROVED-void exclusion ------------
shift_copy = chunk(B18, 2004, 2446)
n = shift_copy.count("AND NOT public.pos_is_demo(p_customer, user_id)")
assert n == 6, f"expected 6 cash_movements demo filters, found {n}"
shift_copy = shift_copy.replace(
    "AND NOT public.pos_is_demo(p_customer, user_id)",
    "AND NOT public.pos_is_demo(p_customer, user_id)\n"
    "      AND void_status IS DISTINCT FROM 'APPROVED'",
)
out.append(shift_copy)
out.append("")

# --- Section 8: pos_sync_apply_inventory_base with Round 3 branches ---------
base_copy = chunk(SP, 124, 1931)
base_copy = base_copy.replace(
    "        WHEN 'sale'              THEN 8\n",
    "        WHEN 'sale'              THEN 8\n"
    "        WHEN 'sale_edit'         THEN 9\n",
    1,
)
base_copy = base_copy.replace(
    "      IF rec.entity_type IN (\n"
    "           'sale', 'shift', 'cash_movement', 'void_request', 'finance_entry') THEN",
    "      IF rec.entity_type IN (\n"
    "           'sale', 'sale_edit', 'shift', 'cash_movement', 'void_request',\n"
    "           'finance_entry') THEN",
    1,
)
sale_edit_branch = """
      ELSIF rec.entity_type = 'sale_edit' THEN
        -- R3-B: a finished-sale edit needs no approval. The resolved grant
        -- user is recorded as edited_by data only; the edit itself
        -- recomputes every figure in pos_sale_edit_apply_core, and a
        -- refused edit is a per-entry rejection via the loop's handler.
        PERFORM public.pos_require_any_feature(
          p_customer, v_actor_id, ARRAY['pos', 'history']);
        PERFORM public.pos_sale_edit_apply_core(p_customer, v_actor_id, rec.payload);
"""
anchor = "      ELSIF rec.entity_type = 'sale_pickup' THEN"
assert base_copy.count(anchor) == 1
base_copy = base_copy.replace(anchor, sale_edit_branch + anchor, 1)

cash_pending = """
        -- R3-B: a pushed cash_movement may carry a PENDING void request as
        -- data, but never a decision: APPROVED/REJECTED and the voided_by/
        -- voided_at stamps only arrive through the pos-api JWT actions.
        IF upper(COALESCE(mv->>'void_status', '')) = 'PENDING' THEN
          UPDATE public.cash_movements
             SET void_status = 'PENDING',
                 void_reason = NULLIF(mv->>'void_reason', ''),
                 void_requested_by = NULLIF(mv->>'void_requested_by', ''),
                 void_requested_at = COALESCE(
                   (mv->>'void_requested_at')::timestamptz, now())
           WHERE customer_id = p_customer AND id = v_move_result->>'id'
             AND void_status IS NULL;
        END IF;
"""
anchor = "      ELSIF rec.entity_type = 'void_request' THEN"
assert base_copy.count(anchor) == 1
base_copy = base_copy.replace(anchor, cash_pending + anchor, 1)

base_copy = base_copy.replace(
    "          selling_price_minor_units, bought_price_minor_units,\n"
    "          weight_text, description_text, image_id, pack_units_json,\n",
    "          selling_price_minor_units, bought_price_minor_units,\n"
    "          workers_price_minor_units,\n"
    "          weight_text, description_text, image_id, pack_units_json,\n",
    1,
)
base_copy = base_copy.replace(
    "               ELSE 0 END,\n"
    "          NULLIF(pr->>'weight_text', ''),",
    "               ELSE 0 END,\n"
    "          COALESCE((pr->>'workers_price_minor_units')::bigint, 0),\n"
    "          NULLIF(pr->>'weight_text', ''),",
    1,
)
base_copy = base_copy.replace(
    "            ELSE public.pos_products.bought_price_minor_units END,\n"
    "          weight_text              = EXCLUDED.weight_text,",
    "            ELSE public.pos_products.bought_price_minor_units END,\n"
    "          workers_price_minor_units = COALESCE(\n"
    "            (pr->>'workers_price_minor_units')::bigint,\n"
    "            public.pos_products.workers_price_minor_units),\n"
    "          weight_text              = EXCLUDED.weight_text,",
    1,
)
for marker in (
    "WHEN 'sale_edit'         THEN 9",
    "entity_type = 'sale_edit'",
    "void_requested_by = NULLIF(mv->>'void_requested_by', '')",
    "workers_price_minor_units = COALESCE(",
):
    assert marker in base_copy, marker
out.append(base_copy)
out.append("")

# --- Section 9: pos_sync_apply wrapper (last definition, verbatim) ----------
sync_copy = chunk(S31, 1436, 1823)
out.append(sync_copy)
out.append("")

# --- Section 10: grants for the hand-written functions ----------------------
out.append("""
REVOKE ALL ON FUNCTION public.pos_round3_bulk_release_guard()
  FROM PUBLIC, "anon", "authenticated";
GRANT EXECUTE ON FUNCTION public.pos_round3_bulk_release_guard()
  TO "service_role", "postgres";
REVOKE ALL ON FUNCTION public.pos_bulk_order_mark_paid_step(uuid, text, text)
  FROM PUBLIC, "anon", "authenticated";
GRANT EXECUTE ON FUNCTION public.pos_bulk_order_mark_paid_step(uuid, text, text)
  TO "service_role", "postgres";
REVOKE ALL ON FUNCTION public.pos_cash_movement_void_request(uuid, text, text, text)
  FROM PUBLIC, "anon", "authenticated";
GRANT EXECUTE ON FUNCTION public.pos_cash_movement_void_request(uuid, text, text, text)
  TO "service_role", "postgres";
REVOKE ALL ON FUNCTION public.pos_cash_movement_void_approve(uuid, text, text)
  FROM PUBLIC, "anon", "authenticated";
GRANT EXECUTE ON FUNCTION public.pos_cash_movement_void_approve(uuid, text, text)
  TO "service_role", "postgres";
REVOKE ALL ON FUNCTION public.pos_cash_movement_void_reject(uuid, text, text)
  FROM PUBLIC, "anon", "authenticated";
GRANT EXECUTE ON FUNCTION public.pos_cash_movement_void_reject(uuid, text, text)
  TO "service_role", "postgres";
REVOKE ALL ON FUNCTION public.pos_sale_edit_apply_core(uuid, text, jsonb)
  FROM PUBLIC, "anon", "authenticated";
GRANT EXECUTE ON FUNCTION public.pos_sale_edit_apply_core(uuid, text, jsonb)
  TO "service_role", "postgres";
REVOKE ALL ON FUNCTION public.pos_register_drawer_at(uuid, timestamptz)
  FROM PUBLIC, "anon", "authenticated";
GRANT EXECUTE ON FUNCTION public.pos_register_drawer_at(uuid, timestamptz)
  TO "service_role", "postgres";
REVOKE ALL ON FUNCTION public.pos_register_day(uuid, date)
  FROM PUBLIC, "anon", "authenticated";
GRANT EXECUTE ON FUNCTION public.pos_register_day(uuid, date)
  TO "service_role", "postgres";
REVOKE ALL ON FUNCTION public.pos_register_days(uuid, date, date)
  FROM PUBLIC, "anon", "authenticated";
GRANT EXECUTE ON FUNCTION public.pos_register_days(uuid, date, date)
  TO "service_role", "postgres";
""")

target = ROOT / "20270120000000_round3.sql"
target.write_text("\n".join(out))
print(f"wrote {target} ({len(out)} blocks, {sum(len(b.splitlines()) for b in out)} lines)")
