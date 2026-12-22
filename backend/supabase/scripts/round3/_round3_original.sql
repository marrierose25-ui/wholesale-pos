-- ROUND 3 DATA (schema v50). Additive only. No table rebuilds.

ALTER TABLE public.pos_products
  ADD COLUMN IF NOT EXISTS workers_price_minor_units bigint NOT NULL DEFAULT 0
    CHECK (workers_price_minor_units >= 0);

ALTER TABLE public.bulk_orders
  ADD COLUMN IF NOT EXISTS paid_step_at timestamptz,
  ADD COLUMN IF NOT EXISTS paid_step_by text;

ALTER TABLE public.cash_movements
  ADD COLUMN IF NOT EXISTS void_status text
    CHECK (void_status IN ('PENDING', 'APPROVED', 'REJECTED')),
  ADD COLUMN IF NOT EXISTS void_reason text,
  ADD COLUMN IF NOT EXISTS void_requested_by text,
  ADD COLUMN IF NOT EXISTS void_requested_at timestamptz,
  ADD COLUMN IF NOT EXISTS voided_by text,
  ADD COLUMN IF NOT EXISTS voided_at timestamptz;

ALTER TABLE public.sales
  ADD COLUMN IF NOT EXISTS edited_at timestamptz,
  ADD COLUMN IF NOT EXISTS edit_count integer NOT NULL DEFAULT 0;

-- B2: Release is a one-way owner step that requires CHECK and PAID.
CREATE OR REPLACE FUNCTION public.pos_round3_bulk_release_guard()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $function$
BEGIN
  IF NEW.released_at IS NOT NULL AND OLD.released_at IS NULL THEN
    IF NEW.checked_at IS NULL OR NEW.paid_step_at IS NULL THEN
      RAISE EXCEPTION 'Check and mark the order paid first.';
    END IF;
  END IF;
  RETURN NEW;
END;
$function$;

DROP TRIGGER IF EXISTS pos_round3_bulk_release_guard ON public.bulk_orders;
CREATE TRIGGER pos_round3_bulk_release_guard
  BEFORE UPDATE ON public.bulk_orders
  FOR EACH ROW EXECUTE FUNCTION public.pos_round3_bulk_release_guard();

-- B2: zero-cash Paid confirmation.
CREATE OR REPLACE FUNCTION public.pos_bulk_order_mark_paid_step(
  p_customer uuid,
  p_actor text,
  p_order_id text
)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $function$
BEGIN
  UPDATE public.bulk_orders
     SET paid_step_at = now(), paid_step_by = p_actor, updated_at = now()
   WHERE customer_id = p_customer AND id = p_order_id
     AND status = 'OPEN' AND checked_at IS NOT NULL
     AND paid_step_at IS NULL;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Check and mark the order paid first.';
  END IF;
END;
$function$;
