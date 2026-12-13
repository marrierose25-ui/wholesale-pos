-- SEC-01 (A): a device the owner deactivated stays deactivated.
--
-- Before this migration register_device reactivated a revoked fingerprint
-- whenever the shop's activation code was presented again, so anyone holding
-- a lost or stolen till plus the code could undo the owner's deactivation.
-- Now:
--   * register_device returns 'device_revoked' for a fingerprint whose only
--     registrations are revoked (active rows still refresh; new fingerprints
--     still activate; license-level revoked/expired are unchanged).
--   * pos_reactivate_device(registration_id, customer_id) is the only way
--     back. pos-api's owner-only reactivate_device action calls it. It locks
--     the license row (same lock as register_device), checks the tenant, and
--     reactivates the most recently revoked row for that fingerprint so the
--     choice is deterministic and device_reg_active_unique cannot fire.

CREATE OR REPLACE FUNCTION public.register_device (
  p_activation_code    text,
  p_device_fingerprint text,
  p_device_name        text
)
  RETURNS jsonb
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path TO 'public'
  AS $function$
declare
  v_license public.licenses%rowtype;
  v_reg     public.device_registrations%rowtype;
  v_used    int;
begin
  -- Serialize ALL activations for this code behind the license row lock, so
  -- a concurrent revocation cannot interleave with a registration and two
  -- requests for the same fingerprint cannot both insert.
  select * into v_license from public.licenses
    where activation_code = p_activation_code
    for update;
  if not found then
    return jsonb_build_object('status', 'not_found');
  end if;
  if v_license.revoked_at is not null then
    return jsonb_build_object('status', 'revoked');
  end if;
  if v_license.expires_at is not null and v_license.expires_at < now() then
    return jsonb_build_object('status', 'expired');
  end if;

  -- Existing ACTIVE (code, fingerprint) row? Reuse it; never inserts a
  -- duplicate. This is checked BEFORE any revoked row: a fingerprint can
  -- accumulate several historical revoked registrations, and reactivating
  -- one of those while an active row already exists would violate
  -- device_reg_active_unique.
  select * into v_reg from public.device_registrations
    where activation_code = p_activation_code
      and device_fingerprint = p_device_fingerprint
      and revoked_at is null;
  if found then
    update public.device_registrations
      set last_heartbeat = now(), device_name = p_device_name
      where id = v_reg.id;
    select count(*) into v_used from public.device_registrations
      where activation_code = p_activation_code and revoked_at is null;
    return jsonb_build_object('status', 'refreshed', 'seats_used', v_used,
      'seat_limit', v_license.seat_limit, 'customer_id', v_license.customer_id,
      'expires_at', v_license.expires_at);
  end if;

  -- No active row, but this fingerprint was deactivated by the owner
  -- (SEC-01 A): revocation is sticky. Presenting the activation code again
  -- does NOT bring it back; only the owner's reactivate_device action
  -- (pos_reactivate_device) can.
  perform 1 from public.device_registrations
    where activation_code = p_activation_code
      and device_fingerprint = p_device_fingerprint
      and revoked_at is not null;
  if found then
    return jsonb_build_object('status', 'device_revoked');
  end if;

  -- Brand-new device. Unlimited policy: no seat count is consulted. The
  -- license-row lock above still serializes this insert against concurrent
  -- activations for the same code, and device_reg_active_unique backstops
  -- the (activation_code, device_fingerprint) pair.
  insert into public.device_registrations
    (activation_code, device_fingerprint, device_name, last_heartbeat)
    values (p_activation_code, p_device_fingerprint, p_device_name, now());
  select count(*) into v_used from public.device_registrations
    where activation_code = p_activation_code and revoked_at is null;
  return jsonb_build_object('status', 'activated', 'seats_used', v_used,
    'seat_limit', v_license.seat_limit, 'customer_id', v_license.customer_id,
    'expires_at', v_license.expires_at);
end;
$function$;

REVOKE ALL ON FUNCTION public.register_device(text, text, text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.register_device(text, text, text) TO service_role;
GRANT EXECUTE ON FUNCTION public.register_device(text, text, text) TO postgres;

CREATE OR REPLACE FUNCTION public.pos_reactivate_device (
  p_registration_id uuid,
  p_customer_id     uuid
)
  RETURNS jsonb
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path TO 'public'
  AS $function$
declare
  v_reg     public.device_registrations%rowtype;
  v_license public.licenses%rowtype;
  v_target  uuid;
begin
  select * into v_reg from public.device_registrations
    where id = p_registration_id;
  if not found then
    return jsonb_build_object('status', 'not_found');
  end if;

  select * into v_license from public.licenses
    where activation_code = v_reg.activation_code
    for update;
  -- A foreign registration is indistinguishable from a missing one.
  if not found or v_license.customer_id is distinct from p_customer_id then
    return jsonb_build_object('status', 'not_found');
  end if;
  if v_license.revoked_at is not null then
    return jsonb_build_object('status', 'license_revoked');
  end if;

  perform 1 from public.device_registrations
    where activation_code = v_reg.activation_code
      and device_fingerprint = v_reg.device_fingerprint
      and revoked_at is null;
  if found then
    return jsonb_build_object('status', 'already_active');
  end if;

  select id into v_target from public.device_registrations
    where activation_code = v_reg.activation_code
      and device_fingerprint = v_reg.device_fingerprint
      and revoked_at is not null
    order by revoked_at desc, id
    limit 1;
  update public.device_registrations
    set revoked_at = null
    where id = v_target;
  return jsonb_build_object('status', 'reactivated', 'registration_id', v_target,
    'device_fingerprint', v_reg.device_fingerprint);
end;
$function$;

REVOKE ALL ON FUNCTION public.pos_reactivate_device(uuid, uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.pos_reactivate_device(uuid, uuid) TO service_role;
GRANT EXECUTE ON FUNCTION public.pos_reactivate_device(uuid, uuid) TO postgres;
