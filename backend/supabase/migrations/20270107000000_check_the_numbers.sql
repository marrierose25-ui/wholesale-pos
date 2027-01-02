-- The owner's "Check the numbers": one sentence for each record that does not
-- add up. The app asks the same of its own database (`wrongNumbers`).
CREATE FUNCTION public.pos_wrong_numbers(p_customer uuid) RETURNS jsonb
    LANGUAGE sql STABLE SECURITY DEFINER SET search_path TO ''
    AS $$
  WITH s AS (SELECT * FROM public.sales WHERE customer_id = p_customer),
  i AS (
    SELECT *, public.pos_billed_to_smallest(billing_quantity_milliunits,
      COALESCE(unit_factor_milliunits, 1000)) AS sold
    FROM public.sale_items WHERE customer_id = p_customer),
  wrong AS (
    SELECT format('Sale %s: its items make %s, the sale says %s.',
        s.receipt_number, round(x.sum / 100.0, 2), round(s.total_minor_units / 100.0, 2)) AS line
      FROM s JOIN (SELECT sale_id, SUM(line_total_minor_units) AS sum FROM i
        GROUP BY sale_id) x ON x.sale_id = s.id
      -- A discount is in the lines, or only on the sale.
      WHERE x.sum NOT IN (s.total_minor_units,
        s.total_minor_units + s.discount_minor_units)
    UNION ALL
    SELECT format('Sale %s: %s was paid, the sale says %s.',
        s.receipt_number, round(x.sum / 100.0, 2), round(s.total_minor_units / 100.0, 2))
      FROM s JOIN (SELECT sale_id, SUM(amount_minor_units) AS sum
        FROM public.sale_payments WHERE customer_id = p_customer
        GROUP BY sale_id) x ON x.sale_id = s.id
      WHERE x.sum <> s.total_minor_units
    UNION ALL
    SELECT format('Sale %s, %s: %s left ቀሪ እቃ, only %s were sold.',
        s.receipt_number, i.product_name_snapshot,
        trim_scale(x.sum / 1000), trim_scale(i.sold / 1000.0))
      FROM (SELECT sale_item_id, SUM(CASE WHEN kind = 'UNDO_PICKUP'
            THEN -quantity_milliunits ELSE quantity_milliunits END) AS sum
          FROM public.sale_pickups WHERE customer_id = p_customer
          GROUP BY sale_item_id) x
        JOIN i ON i.id = x.sale_item_id JOIN s ON s.id = i.sale_id
      WHERE x.sum > i.sold
    UNION ALL
    SELECT format('Sale %s, %s: Warehouse gets %s, sold were %s (smallest unit).',
        receipt_number, product_name_snapshot,
        trim_scale(asked / 1000), trim_scale(sold / 1000.0))
      FROM (SELECT s.receipt_number, i.id, i.product_name_snapshot, i.sold,
          i.stock_store_id, bool_or(l.status = 'PENDING') AS waiting,
          SUM(p.requested_qty::numeric * u.in_small / p.qty_scale) AS asked,
          SUM(p.taken_qty::numeric * u.in_small / p.qty_scale) AS given
        FROM s JOIN i ON i.sale_id = s.id
          JOIN public.picklists l ON l.customer_id = p_customer
            AND l.sale_id = s.id AND l.deleted_at IS NULL
          JOIN public.picklist_items p ON p.customer_id = p_customer
            AND p.picklist_id = l.id AND p.deleted_at IS NULL
            AND i.id IN (p.sale_item_id, replace(p.id, 'auto:', ''))
          CROSS JOIN LATERAL (SELECT CASE
            WHEN p.unit = substr(i.quantity_text, strpos(i.quantity_text, ' ') + 1)
            THEN COALESCE(i.unit_factor_milliunits, 1000) ELSE 1000 END AS in_small) u
        WHERE s.status <> 'VOIDED' AND NOT s.collect_later
          -- pos_tidy deletes lists that were finished longer ago.
          AND s.created_at > now() - interval '90 days'
        GROUP BY s.receipt_number, i.id, i.product_name_snapshot, i.sold,
          i.stock_store_id) x
      -- More was given before the sale shrank, or its store uses no lists now.
      WHERE waiting AND asked <> sold AND NOT (given = asked AND asked > sold)
        AND NOT EXISTS (SELECT 1 FROM public.stores st
          WHERE st.customer_id = p_customer AND st.id = x.stock_store_id
            AND NOT (st.auto_picklist AND st.pos_direct_deduction))
  )
  SELECT COALESCE(jsonb_agg(line), '[]') FROM (SELECT line FROM wrong LIMIT 100) w
$$;
REVOKE ALL ON FUNCTION public.pos_wrong_numbers(uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.pos_wrong_numbers(uuid) TO service_role;
