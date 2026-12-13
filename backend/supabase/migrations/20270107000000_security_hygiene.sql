-- SEC-06: deactivating or removing a cashier must end their sessions on
-- every surface. pos-api's deactivate path bumps pos_users.token_version
-- (which invalidates the web JWT and every outstanding actor grant), but the
-- same deactivation arriving from a till through sync (the user branch of
-- pos_sync_apply_inventory_base) only flipped active/deleted_at, so the
-- cashier's live web session kept working.
--
-- A row trigger covers every path at once — sync, pos-api and any future
-- one — instead of copying the 1,500-line sync function again for a single
-- line. It only bumps when the writer did not already move token_version
-- forward, so pos-api's own bump is not doubled.

CREATE OR REPLACE FUNCTION public.tg_pos_users_bump_token_on_disable()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = ''
AS $$
BEGIN
  IF ((OLD.active IS TRUE AND NEW.active IS NOT TRUE)
      OR (OLD.deleted_at IS NULL AND NEW.deleted_at IS NOT NULL))
     AND COALESCE(NEW.token_version, 0) <= COALESCE(OLD.token_version, 0) THEN
    NEW.token_version := COALESCE(OLD.token_version, 0) + 1;
  END IF;
  RETURN NEW;
END;
$$;

REVOKE ALL ON FUNCTION public.tg_pos_users_bump_token_on_disable()
  FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS pos_users_bump_token_on_disable ON public.pos_users;
CREATE TRIGGER pos_users_bump_token_on_disable
  BEFORE UPDATE OF active, deleted_at ON public.pos_users
  FOR EACH ROW
  EXECUTE FUNCTION public.tg_pos_users_bump_token_on_disable();
