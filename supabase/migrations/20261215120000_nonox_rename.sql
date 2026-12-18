-- NoNox rename: brings a database built from the pre-rename migrations to
-- the schema the renamed migrations build. Generated from a catalog diff of
-- the two (see the pull request); do not edit by hand, regenerate instead.
--
-- What changes: function bodies (the custom GUC prefix becomes nonox.*,
-- messages, comments in code), comments on objects, and the seeded
-- agent_atom_registry skill rows. No table, column, type or function is
-- renamed: none of their names carried the old brand.
--
-- What does not change: posted journal entries and lines, audit and rattelse
-- logs, and every other business row. Rows that still name the old brand in
-- business data (for example tool names recorded in events) are history and
-- stay as written.
--
-- Idempotent: on a fresh install, which runs it after the renamed migrations,
-- every statement rewrites an object to the definition it already has and the
-- UPDATEs match no row.
--
-- Deploy note: the app and these functions must agree on the GUC names, so
-- ship the renamed app code in the same release as this migration.

BEGIN;

-- Function bodies: GUC names (nonox.*), messages and comments in code.
CREATE OR REPLACE FUNCTION public.account_reconciliation_attachments_no_delete()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
BEGIN
  IF current_setting('nonox.sandbox_cleanup', true) = 'true'
     AND current_user = (SELECT pg_catalog.pg_get_userbyid(p.proowner) FROM pg_catalog.pg_proc p
          WHERE p.oid = 'public.cleanup_sandbox_user(uuid)'::pg_catalog.regprocedure)
     AND (SELECT pg_catalog.bool_and(cs.is_sandbox IS TRUE) FROM public.company_settings cs
          WHERE cs.company_id = OLD.company_id) IS TRUE THEN
    RETURN OLD;
  END IF;
  RAISE EXCEPTION 'account_reconciliation_attachments rows are never deleted (BFL 7 kap.); stamp removed_at instead'
    USING ERRCODE = 'integrity_constraint_violation';
END;
$function$;
CREATE OR REPLACE FUNCTION public.add_company_attest_substitute(p_company_id uuid, p_user_id uuid, p_substitute_user_id uuid, p_starts_on date, p_ends_on date, p_actor uuid)
 RETURNS uuid
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
DECLARE
  v_id uuid;
BEGIN
  PERFORM set_config('nonox.attest_substitute_actor', coalesce(p_actor::text, ''), true);
  INSERT INTO public.company_attest_substitutes (company_id, user_id, substitute_user_id, starts_on, ends_on, created_by)
  VALUES (p_company_id, p_user_id, p_substitute_user_id, p_starts_on, p_ends_on, p_actor)
  RETURNING id INTO v_id;
  RETURN v_id;
END;
$function$;
CREATE OR REPLACE FUNCTION public.agent_client_family(p_client text)
 RETURNS text
 LANGUAGE sql
 IMMUTABLE
 SET search_path TO ''
AS $function$
  SELECT CASE
    WHEN p_client IS NULL OR p_client = '' THEN '(none)'
    WHEN lower(p_client) ~ '^claude[-_]?code' THEN 'claude-code'
    WHEN lower(p_client) ~ '^claude[-_]?desktop' THEN 'claude-desktop'
    WHEN lower(p_client) ~ '^claude' THEN 'claude'
    WHEN lower(p_client) ~ '^chatgpt' THEN 'chatgpt'
    WHEN lower(p_client) ~ '^codex' THEN 'codex'
    WHEN lower(p_client) ~ '^cursor' THEN 'cursor'
    WHEN lower(p_client) ~ '^gem[ie]ni' THEN 'gemini'
    WHEN lower(p_client) ~ '^grok' THEN 'grok'
    WHEN lower(p_client) ~ '^openclaw' THEN 'openclaw'
    WHEN lower(p_client) ~ '^opencode' THEN 'opencode'
    WHEN lower(p_client) ~ '^nonox-cli' THEN 'nonox-cli'
    WHEN lower(p_client) ~ '^(vscode|zed|antigravity|hermes|base44)' THEN substring(lower(p_client) FROM '^(vscode|zed|antigravity|hermes|base44)')
    ELSE 'other'
  END
$function$;
CREATE OR REPLACE FUNCTION public.agi_kvittenser_append_only()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO 'public'
AS $function$
BEGIN
  -- A receipt leaves only with its company (the cascade runs at trigger
  -- depth > 1) or under the operator and sandbox-teardown override. UPDATE
  -- has no exception: a receipt is kept as received.
  IF TG_OP = 'DELETE'
     AND (pg_trigger_depth() > 1 OR current_setting('nonox.allow_delete', true) = 'true') THEN
    RETURN OLD;
  END IF;
  RAISE EXCEPTION 'agi_kvittenser is append-only: % is not allowed', TG_OP;
END;
$function$;
CREATE OR REPLACE FUNCTION public.audit_asset_own_development()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  -- The signed-in user; for a service-role caller, the user
  -- set_asset_own_development was told acts; else the asset's creator, as
  -- write_audit_log records.
  v_user uuid := coalesce(
    auth.uid(),
    nullif(current_setting('nonox.actor_user_id', true), '')::uuid,
    NEW.user_id
  );
BEGIN
  INSERT INTO public.audit_log (
    user_id, company_id, action, table_name, record_id, actor_id,
    old_state, new_state, description, actor_type, actor_label
  ) VALUES (
    v_user,
    NEW.company_id,
    'UPDATE',
    'assets',
    NEW.id,
    v_user,
    jsonb_build_object('own_development', OLD.own_development, 'bas_asset_account', OLD.bas_asset_account),
    jsonb_build_object('own_development', NEW.own_development, 'bas_asset_account', NEW.bas_asset_account),
    CASE WHEN NEW.own_development
      THEN 'Asset marked as own development (K3 18.7; the fond för utvecklingsutgifter follows it)'
      ELSE 'Asset no longer marked as own development'
    END,
    coalesce(nullif(current_setting('nonox.actor_type', true), ''), 'user'),
    nullif(current_setting('nonox.actor_label', true), '')
  );
  RETURN NEW;
END;
$function$;
CREATE OR REPLACE FUNCTION public.audit_booked_lines()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_user_id     uuid;
  v_actor_type  text;
  v_actor_label text;
  v_request     record;
BEGIN
  -- Same teardown guard as write_audit_log() (20260807130000).
  IF current_setting('nonox.sandbox_cleanup', true) = 'true' THEN
    IF TG_LEVEL = 'ROW' THEN
      RETURN OLD;
    END IF;
    RETURN NULL;
  END IF;

  -- The way out of every booking and every draft saved: nothing to record.
  IF TG_LEVEL = 'STATEMENT' THEN
    IF TG_OP = 'INSERT' THEN
      PERFORM 1 FROM new_lines l JOIN public.journal_entries e ON e.id = l.journal_entry_id
        WHERE e.status <> 'draft' LIMIT 1;
    ELSE
      PERFORM 1 FROM old_lines l JOIN public.journal_entries e ON e.id = l.journal_entry_id
        WHERE e.status <> 'draft' LIMIT 1;
    END IF;
    IF NOT FOUND THEN
      RETURN NULL;
    END IF;
  END IF;

  -- WHO, as in write_audit_log() (20261031202000): the session's user, else
  -- the person a service-role request acts for; the credential the RPC was
  -- handed, else the request's.
  v_actor_type := nullif(current_setting('nonox.actor_type', true), '');
  v_actor_label := nullif(current_setting('nonox.actor_label', true), '');
  v_user_id := auth.uid();
  IF v_user_id IS NULL THEN
    SELECT r.user_id, r.actor_type, r.actor_label INTO v_request
      FROM public.service_request_actor() r;
    v_user_id := v_request.user_id;
    IF v_actor_type IS NULL AND v_request.actor_type IS NOT NULL THEN
      v_actor_type := v_request.actor_type;
      v_actor_label := v_request.actor_label;
    END IF;
  END IF;
  v_actor_type := coalesce(v_actor_type, CASE WHEN v_user_id IS NULL THEN 'system' ELSE 'user' END);

  -- A verifikat that has left draft is about to be deleted (the trigger's
  -- WHEN): its lines, before the cascade removes them.
  IF TG_LEVEL = 'ROW' THEN
    INSERT INTO public.audit_log (user_id, actor_id, actor_type, actor_label, company_id,
                                  action, table_name, record_id, old_state, new_state, description)
    SELECT v_user_id, v_user_id, v_actor_type, v_actor_label, OLD.company_id,
           'DELETE', 'journal_entry_lines', l.id, to_jsonb(l), NULL,
           concat('Deleted line of deleted voucher ', OLD.voucher_series, OLD.voucher_number)
      FROM public.journal_entry_lines l
     WHERE l.journal_entry_id = OLD.id;
    RETURN OLD;
  END IF;

  IF TG_OP = 'INSERT' THEN
    INSERT INTO public.audit_log (user_id, actor_id, actor_type, actor_label, company_id,
                                  action, table_name, record_id, old_state, new_state, description)
    SELECT v_user_id, v_user_id, v_actor_type, v_actor_label, e.company_id,
           TG_OP, TG_TABLE_NAME, n.id, NULL, to_jsonb(n),
           concat('Added line to voucher ', e.voucher_series, e.voucher_number)
      FROM new_lines n
      JOIN public.journal_entries e ON e.id = n.journal_entry_id
     WHERE e.status <> 'draft';

  ELSIF TG_OP = 'UPDATE' THEN
    INSERT INTO public.audit_log (user_id, actor_id, actor_type, actor_label, company_id,
                                  action, table_name, record_id, old_state, new_state, description)
    SELECT v_user_id, v_user_id, v_actor_type, v_actor_label, e.company_id,
           TG_OP, TG_TABLE_NAME, n.id, to_jsonb(o), to_jsonb(n),
           concat('Updated line of voucher ', e.voucher_series, e.voucher_number)
      FROM old_lines o
      JOIN new_lines n ON n.id = o.id
      JOIN public.journal_entries e ON e.id = o.journal_entry_id
     WHERE e.status <> 'draft'
       AND o IS DISTINCT FROM n;

  ELSE
    -- A line whose verifikat is out of sight went with it: logged above.
    INSERT INTO public.audit_log (user_id, actor_id, actor_type, actor_label, company_id,
                                  action, table_name, record_id, old_state, new_state, description)
    SELECT v_user_id, v_user_id, v_actor_type, v_actor_label, e.company_id,
           TG_OP, TG_TABLE_NAME, o.id, to_jsonb(o), NULL,
           concat('Deleted line of voucher ', e.voucher_series, e.voucher_number)
      FROM old_lines o
      JOIN public.journal_entries e ON e.id = o.journal_entry_id
     WHERE e.status <> 'draft';
  END IF;

  RETURN NULL;
END;
$function$;
CREATE OR REPLACE FUNCTION public.audit_cash_account_routing()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_user_id uuid := auth.uid();
BEGIN
  -- Same teardown guard as write_audit_log() (20260807130000).
  IF current_setting('nonox.sandbox_cleanup', true) = 'true' THEN
    RETURN NEW;
  END IF;

  INSERT INTO public.audit_log (
    user_id, company_id, action, table_name, record_id, actor_id,
    old_state, new_state, description, actor_type, actor_label
  )
  VALUES (
    v_user_id, NEW.company_id, 'UPDATE', TG_TABLE_NAME, NEW.id, v_user_id,
    to_jsonb(OLD), to_jsonb(NEW), 'Updated cash_accounts record',
    COALESCE(
      nullif(current_setting('nonox.actor_type', true), ''),
      CASE WHEN v_user_id IS NULL THEN 'system' ELSE 'user' END
    ),
    nullif(current_setting('nonox.actor_label', true), '')
  );
  RETURN NEW;
END;
$function$;
CREATE OR REPLACE FUNCTION public.audit_collection_connection()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_actor uuid;
BEGIN
  IF current_setting('nonox.sandbox_cleanup', true) = 'true' THEN
    RETURN NULL;
  END IF;
  v_actor := CASE WHEN TG_OP = 'DELETE' THEN NULL ELSE NEW.user_id END;
  INSERT INTO public.audit_log
    (user_id, company_id, action, table_name, record_id, actor_id, old_state, new_state, description, actor_type, actor_label)
  VALUES (
    v_actor,
    CASE WHEN TG_OP = 'DELETE' THEN OLD.company_id ELSE NEW.company_id END,
    TG_OP,
    TG_TABLE_NAME,
    CASE WHEN TG_OP = 'DELETE' THEN OLD.id ELSE NEW.id END,
    v_actor,
    CASE WHEN TG_OP = 'INSERT' THEN NULL ELSE to_jsonb(OLD) END,
    CASE WHEN TG_OP = 'DELETE' THEN NULL ELSE to_jsonb(NEW) END,
    CASE TG_OP WHEN 'INSERT' THEN 'Created' WHEN 'UPDATE' THEN 'Updated' ELSE 'Deleted' END
      || ' ' || TG_TABLE_NAME || ' record',
    COALESCE(nullif(current_setting('nonox.actor_type', true), ''), CASE WHEN v_actor IS NULL THEN 'system' ELSE 'user' END),
    nullif(current_setting('nonox.actor_label', true), '')
  );
  RETURN NULL;
END;
$function$;
CREATE OR REPLACE FUNCTION public.audit_collection_settlement_decision()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_actor uuid;
  v_desc text;
BEGIN
  IF current_setting('nonox.sandbox_cleanup', true) = 'true' THEN
    RETURN NEW;
  END IF;
  IF NEW.status = 'ignored' AND OLD.status IS DISTINCT FROM 'ignored' THEN
    v_actor := NEW.ignored_by;
    v_desc := 'Collections payout marked as handled elsewhere: ' || NEW.ignored_reason;
  ELSIF NEW.duplicate_cleared_at IS NOT NULL AND OLD.duplicate_cleared_at IS NULL THEN
    v_actor := NEW.duplicate_cleared_by;
    v_desc := 'Collections payout confirmed as not a duplicate of a voucher booked by hand';
  ELSE
    RETURN NEW;
  END IF;

  INSERT INTO public.audit_log (user_id, company_id, action, table_name, record_id, actor_id, old_state, new_state, description, actor_type, actor_label)
  VALUES (
    v_actor, NEW.company_id, 'UPDATE', TG_TABLE_NAME, NEW.id, v_actor,
    jsonb_build_object('status', OLD.status, 'needs_mapping_reason', OLD.needs_mapping_reason),
    jsonb_build_object(
      'status', NEW.status,
      'needs_mapping_reason', NEW.needs_mapping_reason,
      'duplicate_cleared_at', NEW.duplicate_cleared_at,
      'ignored_reason', NEW.ignored_reason,
      'provider_settlement_ref', NEW.provider_settlement_ref,
      'amount', NEW.amount,
      'payment_date', NEW.payment_date
    ),
    left(v_desc, 1000),
    'user',
    NULL
  );
  RETURN NEW;
END;
$function$;
CREATE OR REPLACE FUNCTION public.audit_company_attest_limits()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_row public.company_attest_limits := CASE WHEN TG_OP = 'DELETE' THEN OLD ELSE NEW END;
  v_user_id uuid := coalesce(
    auth.uid(),
    nullif(current_setting('nonox.attest_limit_actor', true), '')::uuid,
    v_row.updated_by
  );
BEGIN
  -- Sandbox teardown deletes the company itself (see write_audit_log), and
  -- a row that goes with its company has no company left to log against.
  IF current_setting('nonox.sandbox_cleanup', true) = 'true'
     OR (TG_OP = 'DELETE' AND NOT EXISTS (SELECT 1 FROM public.companies c WHERE c.id = OLD.company_id)) THEN
    RETURN NULL;
  END IF;
  INSERT INTO public.audit_log (user_id, company_id, action, table_name, record_id, actor_id, old_state, new_state, description, actor_type, actor_label)
  VALUES (
    v_user_id, v_row.company_id, TG_OP, TG_TABLE_NAME, v_row.id, v_user_id,
    CASE WHEN TG_OP <> 'INSERT' THEN to_jsonb(OLD) END,
    CASE WHEN TG_OP <> 'DELETE' THEN to_jsonb(NEW) END,
    CASE TG_OP WHEN 'INSERT' THEN 'Set attest limit' WHEN 'UPDATE' THEN 'Changed attest limit' ELSE 'Removed attest limit' END,
    COALESCE(nullif(current_setting('nonox.actor_type', true), ''), 'user'),
    nullif(current_setting('nonox.actor_label', true), '')
  );
  RETURN NULL;
END;
$function$;
CREATE OR REPLACE FUNCTION public.audit_company_attest_policies()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_user_id uuid := coalesce(auth.uid(), NEW.updated_by);
BEGIN
  INSERT INTO public.audit_log (user_id, company_id, action, table_name, record_id, actor_id, old_state, new_state, description, actor_type, actor_label)
  VALUES (
    v_user_id, NEW.company_id, TG_OP, TG_TABLE_NAME, NEW.company_id, v_user_id,
    CASE WHEN TG_OP = 'UPDATE' THEN to_jsonb(OLD) END, to_jsonb(NEW),
    CASE WHEN TG_OP = 'INSERT' THEN 'Created attest policy' ELSE 'Updated attest policy' END,
    COALESCE(nullif(current_setting('nonox.actor_type', true), ''), 'user'),
    nullif(current_setting('nonox.actor_label', true), '')
  );
  RETURN NULL;
END;
$function$;
CREATE OR REPLACE FUNCTION public.audit_company_attest_substitutes()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_row public.company_attest_substitutes := CASE WHEN TG_OP = 'DELETE' THEN OLD ELSE NEW END;
  v_user_id uuid := coalesce(
    auth.uid(),
    nullif(current_setting('nonox.attest_substitute_actor', true), '')::uuid,
    v_row.created_by
  );
BEGIN
  IF current_setting('nonox.sandbox_cleanup', true) = 'true'
     OR (TG_OP = 'DELETE' AND NOT EXISTS (SELECT 1 FROM public.companies c WHERE c.id = OLD.company_id)) THEN
    RETURN NULL;
  END IF;
  INSERT INTO public.audit_log (user_id, company_id, action, table_name, record_id, actor_id, old_state, new_state, description, actor_type, actor_label)
  VALUES (
    v_user_id, v_row.company_id, TG_OP, TG_TABLE_NAME, v_row.id, v_user_id,
    CASE WHEN TG_OP <> 'INSERT' THEN to_jsonb(OLD) END,
    CASE WHEN TG_OP <> 'DELETE' THEN to_jsonb(NEW) END,
    CASE TG_OP WHEN 'INSERT' THEN 'Added attest substitute' WHEN 'UPDATE' THEN 'Changed attest substitute' ELSE 'Removed attest substitute' END,
    COALESCE(nullif(current_setting('nonox.actor_type', true), ''), 'user'),
    nullif(current_setting('nonox.actor_label', true), '')
  );
  RETURN NULL;
END;
$function$;
CREATE OR REPLACE FUNCTION public.audit_development_expenditure_model()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  -- The signed-in user; for a service-role caller, the user
  -- set_development_expenditure_model was told acts.
  v_user uuid := coalesce(auth.uid(), nullif(current_setting('nonox.actor_user_id', true), '')::uuid);
BEGIN
  INSERT INTO public.audit_log (
    user_id, company_id, action, table_name, record_id, actor_id,
    old_state, new_state, description, actor_type, actor_label
  ) VALUES (
    v_user,
    NEW.id,
    'UPDATE',
    'companies',
    NEW.id,
    v_user,
    jsonb_build_object('development_expenditure_model', OLD.development_expenditure_model),
    jsonb_build_object('development_expenditure_model', NEW.development_expenditure_model),
    'Model for internally generated intangible assets changed (K3 18.7)',
    coalesce(nullif(current_setting('nonox.actor_type', true), ''), 'user'),
    nullif(current_setting('nonox.actor_label', true), '')
  );
  RETURN NEW;
END;
$function$;
CREATE OR REPLACE FUNCTION public.audit_employee_pay_basis()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  -- The pay basis. Keep in step with EMPLOYEE_PAY_FIELDS in
  -- src/lib/reports/behandlingshistorik.ts (a unit test compares them).
  c_pay_keys CONSTANT text[] := ARRAY[
    'employment_type', 'personnel_category', 'employment_start', 'employment_end',
    'employment_degree', 'hours_per_week', 'workdays_per_week',
    'salary_type', 'monthly_salary', 'hourly_rate',
    'tax_table_number', 'tax_column', 'is_sidoinkomst',
    'jamkning_percentage', 'jamkning_valid_from', 'jamkning_valid_to',
    'extra_tax_amount', 'extra_tax_percentage',
    'f_skatt_status', 'f_skatt_verified_at',
    'vacation_rule', 'vacation_days_per_year', 'vacation_days_saved',
    'vacation_pay_rate', 'semestertillagg_rate',
    'housing_benefit_type', 'vaxa_stod_eligible', 'vaxa_stod_start', 'vaxa_stod_end',
    'regional_support',
    'fora_fok_id', 'fora_fok_start_date', 'default_dimensions', 'is_active'];
  -- Whose pay it is: stored with the pay basis, never compared.
  c_identity_keys CONSTANT text[] := ARRAY['first_name', 'last_name'];
  v_old_state   jsonb;
  v_new_state   jsonb;
  v_user_id     uuid;
  v_session     uuid;
  v_actor_type  text;
  v_actor_label text;
  v_request     record;
BEGIN
  -- Same teardown guard as write_audit_log() (20260807130000).
  IF current_setting('nonox.sandbox_cleanup', true) = 'true' THEN
    RETURN NEW;
  END IF;

  SELECT coalesce(jsonb_object_agg(e.key, e.value), '{}'::jsonb)
    INTO v_new_state
    FROM jsonb_each(to_jsonb(NEW)) e
   WHERE e.key = ANY (c_pay_keys || c_identity_keys);

  IF TG_OP = 'UPDATE' THEN
    SELECT coalesce(jsonb_object_agg(e.key, e.value), '{}'::jsonb)
      INTO v_old_state
      FROM jsonb_each(to_jsonb(OLD)) e
     WHERE e.key = ANY (c_pay_keys || c_identity_keys);
    -- An edit of the address, bank account, e-mail or name only: no pay
    -- basis changed, nothing to log.
    IF (v_old_state - c_identity_keys) = (v_new_state - c_identity_keys) THEN
      RETURN NEW;
    END IF;
  END IF;

  -- WHO, as in write_audit_log (20261031202000): the session's user, else the
  -- person a service-role request acts for, else the row's user_id; the
  -- credential the RPC was handed, else the request's, else 'user'.
  v_user_id := NEW.user_id;
  v_actor_type := nullif(current_setting('nonox.actor_type', true), '');
  v_actor_label := nullif(current_setting('nonox.actor_label', true), '');
  v_session := auth.uid();
  IF v_session IS NOT NULL THEN
    v_user_id := v_session;
  ELSE
    SELECT r.user_id, r.actor_type, r.actor_label INTO v_request
      FROM public.service_request_actor() r;
    v_user_id := COALESCE(v_request.user_id, v_user_id);
    IF v_actor_type IS NULL AND v_request.actor_type IS NOT NULL THEN
      v_actor_type := v_request.actor_type;
      v_actor_label := v_request.actor_label;
    END IF;
  END IF;

  INSERT INTO public.audit_log (
    user_id, company_id, action, table_name, record_id, actor_id,
    old_state, new_state, description, actor_type, actor_label
  )
  VALUES (
    v_user_id, NEW.company_id, TG_OP, TG_TABLE_NAME, NEW.id, v_user_id,
    v_old_state, v_new_state,
    CASE TG_OP WHEN 'INSERT' THEN 'Created employee pay basis' ELSE 'Updated employee pay basis' END,
    COALESCE(v_actor_type, 'user'),
    v_actor_label
  );

  RETURN NEW;
END;
$function$;
CREATE OR REPLACE FUNCTION public.audit_invoice_due_date()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_user_id     uuid;
  v_session     uuid;
  v_actor_type  text;
  v_actor_label text;
  v_request     record;
BEGIN
  -- Same teardown guard as write_audit_log() (20260807130000).
  IF current_setting('nonox.sandbox_cleanup', true) = 'true' THEN
    RETURN NEW;
  END IF;

  -- WHO, as in write_audit_log (20261031202000): the session's user, else the
  -- person a service-role request acts for, else the row's user_id; the
  -- credential the RPC was handed, else the request's, else 'user'.
  v_user_id := NEW.user_id;
  v_actor_type := nullif(current_setting('nonox.actor_type', true), '');
  v_actor_label := nullif(current_setting('nonox.actor_label', true), '');
  v_session := auth.uid();
  IF v_session IS NOT NULL THEN
    v_user_id := v_session;
  ELSE
    SELECT r.user_id, r.actor_type, r.actor_label INTO v_request
      FROM public.service_request_actor() r;
    v_user_id := COALESCE(v_request.user_id, v_user_id);
    IF v_actor_type IS NULL AND v_request.actor_type IS NOT NULL THEN
      v_actor_type := v_request.actor_type;
      v_actor_label := v_request.actor_label;
    END IF;
  END IF;

  INSERT INTO public.audit_log (
    user_id, company_id, action, table_name, record_id, actor_id,
    old_state, new_state, description, actor_type, actor_label
  )
  VALUES (
    v_user_id, NEW.company_id, 'UPDATE', TG_TABLE_NAME, NEW.id, v_user_id,
    jsonb_build_object('due_date', OLD.due_date, 'status', OLD.status, 'invoice_number', OLD.invoice_number),
    jsonb_build_object('due_date', NEW.due_date, 'status', NEW.status, 'invoice_number', NEW.invoice_number),
    'Changed due date of invoice ' || COALESCE(NEW.invoice_number, NEW.id::text),
    COALESCE(v_actor_type, 'user'),
    v_actor_label
  );

  RETURN NEW;
END;
$function$;
CREATE OR REPLACE FUNCTION public.audit_log_immutable()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO 'public'
AS $function$
BEGIN
  -- Sandbox teardown may delete audit rows, but only rows whose company is
  -- provably a sandbox: the per-row re-check means a set flag alone can
  -- never unlock real companies' audit trail. UPDATE stays forbidden even
  -- during teardown. Rows must be purged while the company_settings row
  -- still exists (cleanup_sandbox_user does this before auth.users).
  IF TG_OP = 'DELETE'
     AND current_setting('nonox.sandbox_cleanup', true) = 'true'
     AND OLD.company_id IS NOT NULL
     AND EXISTS (
       SELECT 1 FROM public.company_settings cs
       WHERE cs.company_id = OLD.company_id AND cs.is_sandbox = true
     ) THEN
    RETURN OLD;
  END IF;

  RAISE EXCEPTION 'Audit log entries cannot be modified or deleted';
END;
$function$;
CREATE OR REPLACE FUNCTION public.audit_service_accounts()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_user_id uuid;
  v_desc    text;
BEGIN
  IF TG_OP = 'INSERT' THEN
    v_user_id := NEW.created_by;
    v_desc := 'Created service account "' || NEW.name || '"';
  ELSE
    v_user_id := coalesce(NEW.revoked_by, auth.uid());
    v_desc := 'Revoked service account "' || NEW.name || '"';
  END IF;

  INSERT INTO public.audit_log (user_id, company_id, action, table_name, record_id, actor_id, old_state, new_state, description, actor_type, actor_label)
  VALUES (
    v_user_id, NEW.company_id, TG_OP, TG_TABLE_NAME, NEW.id, v_user_id,
    CASE WHEN TG_OP = 'UPDATE' THEN to_jsonb(OLD) END, to_jsonb(NEW), v_desc,
    COALESCE(nullif(current_setting('nonox.actor_type', true), ''), 'user'),
    nullif(current_setting('nonox.actor_label', true), '')
  );
  RETURN NULL;
END;
$function$;
CREATE OR REPLACE FUNCTION public.audit_sie_completed_chunk()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE v_job public.sie_imports;
BEGIN
  IF NEW.phase NOT IN ('vouchers','finalize') OR NEW.state <> 'completed' OR OLD.state = 'completed' THEN RETURN NEW; END IF;
  SELECT * INTO v_job FROM public.sie_imports WHERE id=NEW.import_id AND company_id=NEW.company_id;
  IF v_job.audit_mode <> 'chunk' THEN RETURN NEW; END IF;
  INSERT INTO public.audit_log(user_id,company_id,actor_id,actor_type,actor_label,action,table_name,record_id,new_state,description)
    VALUES(coalesce(v_job.execution_actor_id,v_job.user_id),NEW.company_id,
      coalesce(v_job.execution_actor_id,v_job.user_id),
      coalesce(nullif(current_setting('nonox.actor_type', true), ''), 'user'),
      nullif(current_setting('nonox.actor_label', true), ''),'COMMIT','sie_import_chunks',NEW.id,
      jsonb_build_object('import_id',NEW.import_id,'phase',NEW.phase,'chunk_no',NEW.chunk_no,
        'payload_hash',NEW.payload_hash,'registered_at',NEW.completed_at,'entries',NEW.result->'inserted_entries'),
      'SIE import chunk committed with durable entry identities');
  RETURN NEW;
END;
$function$;
CREATE OR REPLACE FUNCTION public.beneficial_owner_assessments_append_only()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO 'public'
AS $function$
BEGIN
  IF TG_OP = 'DELETE'
     AND (pg_trigger_depth() > 1 OR current_setting('nonox.allow_delete', true) = 'true') THEN
    RETURN OLD;
  END IF;
  RAISE EXCEPTION 'BENEFICIAL_OWNER_APPEND_ONLY: an assessment is kept as made (% refused)', TG_OP
    USING ERRCODE = 'check_violation';
END;
$function$;
CREATE OR REPLACE FUNCTION public.block_annual_report_version_deletion()
 RETURNS trigger
 LANGUAGE plpgsql
AS $function$
BEGIN
  IF current_setting('nonox.sandbox_cleanup', true) = 'true'
     AND current_user = (SELECT pg_get_userbyid(p.proowner) FROM pg_proc p
          WHERE p.oid = 'public.cleanup_sandbox_user(uuid)'::regprocedure)
     AND (SELECT bool_and(cs.is_sandbox IS TRUE) FROM public.company_settings cs
          WHERE cs.company_id = OLD.company_id) IS TRUE THEN
    RETURN OLD;
  END IF;
  RAISE EXCEPTION 'Annual report versions are retained as immutable accounting information (id=%)', OLD.id
    USING ERRCODE = 'check_violation';
END;
$function$;
CREATE OR REPLACE FUNCTION public.block_booked_mileage_trip_deletion()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
BEGIN
  IF OLD.status = 'booked' THEN
    IF current_setting('nonox.sandbox_cleanup', true) = 'true'
       AND (SELECT bool_and(cs.is_sandbox IS TRUE) FROM public.company_settings cs
            WHERE cs.company_id = OLD.company_id) IS TRUE THEN
      RETURN OLD;
    END IF;
    RAISE EXCEPTION 'Cannot delete a booked mileage trip: it is retained as underlag (BFL). Reverse the verifikat first.'
      USING ERRCODE = 'P0001';
  END IF;
  RETURN OLD;
END;
$function$;
CREATE OR REPLACE FUNCTION public.block_delete_collected_payment()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
BEGIN
  IF OLD.source IS DISTINCT FROM 'collections' THEN
    RETURN OLD;
  END IF;
  -- The collections rebook service reopens and re-settles the invoice in the
  -- same transaction.
  IF current_setting('nonox.collections_rebook', true) = 'true' THEN
    RETURN OLD;
  END IF;
  -- The row of a failed settlement: its voucher was cancelled as an orphan,
  -- so nothing in the books rests on the row.
  IF OLD.journal_entry_id IS NOT NULL AND EXISTS (
       SELECT 1 FROM public.journal_entries je
        WHERE je.id = OLD.journal_entry_id
          AND je.company_id = OLD.company_id
          AND je.status = 'cancelled') THEN
    RETURN OLD;
  END IF;
  -- The sandbox teardown: flag set, running as its owner, and the row's
  -- company still marked as a sandbox.
  IF current_setting('nonox.sandbox_cleanup', true) = 'true'
     AND current_user = (SELECT pg_catalog.pg_get_userbyid(p.proowner) FROM pg_catalog.pg_proc p
          WHERE p.oid = 'public.cleanup_sandbox_user(uuid)'::pg_catalog.regprocedure)
     AND (SELECT pg_catalog.bool_and(cs.is_sandbox IS TRUE) FROM public.company_settings cs
          WHERE cs.company_id = OLD.company_id) IS TRUE THEN
    RETURN OLD;
  END IF;
  RAISE EXCEPTION 'COLLECTED_PAYMENT_DELETE_BLOCKED: a payment the collections provider collected cannot be removed; rebook it through the collections settlement instead'
    USING ERRCODE = 'restrict_violation';
END;
$function$;
CREATE OR REPLACE FUNCTION public.block_invoice_attachment_document_deletion()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
BEGIN
  IF current_setting('nonox.sandbox_cleanup', true) = 'true'
     AND EXISTS (
       SELECT 1 FROM public.company_settings cs
       WHERE cs.company_id = OLD.company_id AND cs.is_sandbox = true
     ) THEN
    RETURN OLD;
  END IF;

  IF EXISTS (
    SELECT 1 FROM public.invoice_attachments a
    WHERE a.document_id = OLD.id
      AND public.invoice_attachments_fixed(a.invoice_id)
  ) THEN
    RAISE EXCEPTION 'retention: document was sent as an attachment with a customer invoice'
      USING ERRCODE = '23514';
  END IF;

  RETURN OLD;
END;
$function$;
CREATE OR REPLACE FUNCTION public.block_operation_terminal_delete()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO 'public'
AS $function$
BEGIN
  IF OLD.status IN ('succeeded', 'failed', 'cancelled') THEN
    -- Invoker context matters: SECURITY DEFINER here would make every caller
    -- appear to be the owner and turn a caller-controlled flag into a bypass.
    IF current_setting('nonox.sandbox_cleanup', true) = 'true'
      AND current_user = (SELECT pg_get_userbyid(proowner) FROM pg_proc
        WHERE oid = 'public.cleanup_sandbox_user(uuid)'::regprocedure)
      AND (SELECT bool_and(cs.is_sandbox IS TRUE) FROM public.company_settings cs
        WHERE cs.company_id = OLD.company_id) IS TRUE THEN RETURN OLD; END IF;
    RAISE EXCEPTION
      'operations row in terminal status (%) cannot be deleted (BFNAR 2013:2 kap 8 § behandlingshistorik integrity)',
      OLD.status
      USING ERRCODE = 'check_violation';
  END IF;
  RETURN OLD;
END;
$function$;
CREATE OR REPLACE FUNCTION public.block_posted_depreciation_schedule_delete()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
BEGIN
  -- Unposted proposals are free to go, and never pay for the flag lookup.
  IF OLD.journal_entry_id IS NULL THEN
    RETURN OLD;
  END IF;

  -- Tenant teardown removes the row together with the verifikat it points at.
  IF current_setting('nonox.allow_delete', true) = 'true' THEN
    RETURN OLD;
  END IF;

  RAISE EXCEPTION 'Cannot delete a posted depreciation schedule (id=%): it is linked to journal entry %',
    OLD.id, OLD.journal_entry_id
    USING ERRCODE = '23514',
          HINT = 'Reverse the depreciation voucher or dispose the asset. The register row is räkenskapsinformation (BFL 7 kap.).';
END;
$function$;
CREATE OR REPLACE FUNCTION public.block_webhook_delivery_terminal_delete()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
BEGIN
  IF current_setting('nonox.sandbox_cleanup', true) = 'true'
     AND EXISTS (
       SELECT 1 FROM public.company_settings cs
       WHERE cs.company_id = OLD.company_id AND cs.is_sandbox = true
     ) THEN
    RETURN OLD;
  END IF;

  IF OLD.status IN ('delivered', 'dead') THEN
    RAISE EXCEPTION
      'webhook_deliveries row in terminal status (%) cannot be deleted (audit-log integrity policy; accounting-event rows additionally fall under BFL 7 kap 1 § retention)',
      OLD.status
      USING ERRCODE = 'check_violation';
  END IF;
  RETURN OLD;
END;
$function$;
CREATE OR REPLACE FUNCTION public.business_events_append_only()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO 'public'
AS $function$
BEGIN
  -- A row leaves only with what it describes: the foreign-key cascade from its
  -- company (and, for a link, its event or verifikat) runs at trigger depth
  -- > 1. nonox.allow_delete is the operator and sandbox-teardown override
  -- used across the schema. UPDATE has no exception: an event is recorded once.
  IF TG_OP = 'DELETE'
     AND (pg_trigger_depth() > 1 OR current_setting('nonox.allow_delete', true) = 'true') THEN
    RETURN OLD;
  END IF;

  RAISE EXCEPTION '% is append-only: % is not allowed', TG_TABLE_NAME, TG_OP
    USING ERRCODE = '42501';
END;
$function$;
CREATE OR REPLACE FUNCTION public.byra_client_kyc_append_only()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO 'public'
AS $function$
BEGIN
  IF TG_OP = 'DELETE' THEN
    IF pg_trigger_depth() > 1 OR current_setting('nonox.allow_delete', true) = 'true' THEN
      RETURN OLD;
    END IF;
  ELSIF ROW(NEW.id, NEW.team_id, NEW.company_id, NEW.risk_level, NEW.risk_reason, NEW.pep, NEW.pep_note,
            NEW.purpose, NEW.identity_methods, NEW.identity_note, NEW.created_at)
        IS NOT DISTINCT FROM
        ROW(OLD.id, OLD.team_id, OLD.company_id, OLD.risk_level, OLD.risk_reason, OLD.pep, OLD.pep_note,
            OLD.purpose, OLD.identity_methods, OLD.identity_note, OLD.created_at)
    AND (NEW.created_by IS NULL OR NEW.created_by IS NOT DISTINCT FROM OLD.created_by)
    AND (NEW.beneficial_owner_assessment_id IS NULL
         OR NEW.beneficial_owner_assessment_id IS NOT DISTINCT FROM OLD.beneficial_owner_assessment_id) THEN
    RETURN NEW;
  END IF;
  RAISE EXCEPTION 'BYRA_CLIENT_KYC_APPEND_ONLY: a kundkännedom record is kept as made; a new one supersedes it (% refused)', TG_OP
    USING ERRCODE = 'check_violation';
END;
$function$;
CREATE OR REPLACE FUNCTION public.cancel_orphaned_entry(p_company_id uuid, p_entry_id uuid, p_user_id uuid DEFAULT NULL::uuid, p_gap_explanation text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_actor        uuid := p_user_id;
  v_entry        record;
  v_is_closed    boolean;
  v_locked_at    timestamptz;
  v_lock_date    date;
  v_series       text;
  v_explanation  text := nullif(btrim(coalesce(p_gap_explanation, '')), '');
  v_gap_recorded boolean := false;
  v_gap_rows     integer;
BEGIN
  -- Same trust split as commit_journal_entry, the door that posted the
  -- orphan, so cleanup is never stricter than the post it undoes:
  --   * JWT caller (anon/authenticated): acts as auth.uid() only, whatever
  --     p_user_id says, and must hold write access to the company.
  --   * service_role / no-JWT caller: trusted backend that authenticated the
  --     user application-side; p_user_id names the user whose workflow
  --     created the entry and is required.
  IF public.jwt_caller_is_end_user() THEN
    v_actor := auth.uid();
    IF v_actor IS NULL OR NOT public.caller_can_write_company(p_company_id) THEN
      RAISE EXCEPTION 'cancel_orphaned_entry: no write access to company %', p_company_id
        USING ERRCODE = '42501';
    END IF;
  ELSIF v_actor IS NULL THEN
    RAISE EXCEPTION 'cancel_orphaned_entry: p_user_id is required for a backend caller'
      USING ERRCODE = '22023';
  END IF;

  SELECT je.id, je.company_id, je.status, je.user_id, je.committed_at, je.committed_by,
         je.fiscal_period_id, je.voucher_series, je.voucher_number, je.entry_date
    INTO v_entry
    FROM public.journal_entries je
   WHERE je.id = p_entry_id
     FOR UPDATE;

  IF NOT FOUND OR v_entry.company_id IS DISTINCT FROM p_company_id THEN
    RAISE EXCEPTION 'cancel_orphaned_entry: journal entry % not found in company %', p_entry_id, p_company_id
      USING ERRCODE = 'P0002';
  END IF;

  -- Idempotent: a retried cleanup finds its own earlier result.
  IF v_entry.status = 'cancelled' THEN
    RETURN jsonb_build_object('cancelled', false, 'previous_status', 'cancelled', 'gap_recorded', false);
  END IF;

  -- The workflow failed before its post landed: a plain draft cancel, which
  -- the immutability trigger allows for every writer anyway.
  IF v_entry.status = 'draft' THEN
    UPDATE public.journal_entries
       SET status = 'cancelled'
     WHERE id = p_entry_id AND status = 'draft';
    RETURN jsonb_build_object('cancelled', true, 'previous_status', 'draft', 'gap_recorded', false);
  END IF;

  IF v_entry.status <> 'posted' THEN
    RAISE EXCEPTION 'cancel_orphaned_entry: a % journal entry cannot be cancelled (id: %)', v_entry.status, p_entry_id
      USING ERRCODE = '55000';
  END IF;

  -- Proof that this posted entry is the orphan of the caller's own workflow.
  IF v_entry.user_id IS DISTINCT FROM v_actor THEN
    RAISE EXCEPTION 'cancel_orphaned_entry: journal entry % was not created by the acting user; use a storno instead', p_entry_id
      USING ERRCODE = '42501';
  END IF;

  IF v_entry.committed_by IS DISTINCT FROM v_actor THEN
    RAISE EXCEPTION 'cancel_orphaned_entry: journal entry % was not posted by the acting user; use a storno instead', p_entry_id
      USING ERRCODE = '42501';
  END IF;

  IF v_entry.committed_at IS NULL OR v_entry.committed_at < now() - interval '15 minutes' THEN
    RAISE EXCEPTION 'cancel_orphaned_entry: journal entry % was not posted within the last 15 minutes; use a storno instead', p_entry_id
      USING ERRCODE = '55000';
  END IF;

  IF EXISTS (
    SELECT 1 FROM public.journal_entries r
     WHERE r.company_id = p_company_id
       AND r.id <> p_entry_id
       AND r.status <> 'cancelled'
       AND (r.reverses_id = p_entry_id
            OR r.correction_of_id = p_entry_id
            OR r.reversed_by_id = p_entry_id)
  ) THEN
    RAISE EXCEPTION 'cancel_orphaned_entry: journal entry % is referenced by another verifikat; use a storno instead', p_entry_id
      USING ERRCODE = '55000';
  END IF;

  SELECT fp.is_closed, fp.locked_at
    INTO v_is_closed, v_locked_at
    FROM public.fiscal_periods fp
   WHERE fp.id = v_entry.fiscal_period_id;

  IF v_is_closed OR v_locked_at IS NOT NULL THEN
    RAISE EXCEPTION 'cancel_orphaned_entry: the fiscal period of journal entry % is closed or locked', p_entry_id
      USING ERRCODE = '55000';
  END IF;

  SELECT cs.bookkeeping_locked_through INTO v_lock_date
    FROM public.company_settings cs
   WHERE cs.company_id = p_company_id;

  IF v_lock_date IS NOT NULL AND v_entry.entry_date <= v_lock_date THEN
    RAISE EXCEPTION 'cancel_orphaned_entry: bookkeeping is locked through % (journal entry %)', v_lock_date, p_entry_id
      USING ERRCODE = '55000';
  END IF;

  PERFORM set_config('nonox.allow_posted_cancel', 'true', true);

  UPDATE public.journal_entries
     SET status = 'cancelled'
   WHERE id = p_entry_id AND status = 'posted';

  PERFORM set_config('nonox.allow_posted_cancel', 'false', true);

  -- The stranded number as a closed single-voucher range: every reader keys
  -- explanations on series:gap_start:gap_end. An existing explanation for
  -- the same number (possibly a human's) wins, and gap_recorded then says
  -- false: it reports whether this call wrote the row.
  --
  -- Being DEFINER, this insert would bypass the owner/admin RLS on
  -- voucher_gap_explanations, so a JWT caller gets the row only when that
  -- same predicate would have let them insert it themselves. Otherwise the
  -- note is skipped (gap_recorded false); no gap is left unexplained, since
  -- the cancelled header still occupies the number, which detect_voucher_gaps
  -- counts as used. A trusted backend caller keeps writing it.
  IF v_explanation IS NOT NULL
     AND (NOT public.jwt_caller_is_end_user()
          OR EXISTS (
            SELECT 1
              FROM public.team_members tm
              JOIN public.companies c ON c.team_id = tm.team_id
             WHERE c.id = p_company_id
               AND tm.user_id = v_actor
               AND tm.role IN ('owner', 'admin'))) THEN
    v_series := coalesce(nullif(v_entry.voucher_series, ''), 'A');
    INSERT INTO public.voucher_gap_explanations
      (company_id, user_id, fiscal_period_id, voucher_series, gap_start, gap_end, explanation)
    VALUES
      (p_company_id, v_actor, v_entry.fiscal_period_id, v_series,
       v_entry.voucher_number, v_entry.voucher_number, left(v_explanation, 500))
    ON CONFLICT (company_id, fiscal_period_id, voucher_series, gap_start, gap_end) DO NOTHING;
    GET DIAGNOSTICS v_gap_rows = ROW_COUNT;
    v_gap_recorded := v_gap_rows > 0;
  END IF;

  RETURN jsonb_build_object(
    'cancelled', true,
    'previous_status', 'posted',
    'voucher_series', v_entry.voucher_series,
    'voucher_number', v_entry.voucher_number,
    'gap_recorded', v_gap_recorded
  );
END;
$function$;
CREATE OR REPLACE FUNCTION public.capital_changes_guard()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO 'public'
AS $function$
BEGIN
  IF pg_trigger_depth() > 1 OR current_setting('nonox.allow_delete', true) = 'true' THEN
    RETURN CASE WHEN TG_OP = 'DELETE' THEN OLD ELSE NEW END;
  END IF;
  IF TG_OP = 'DELETE' THEN
    RAISE EXCEPTION 'CAPITAL_CHANGE_APPEND_ONLY: a capital change is cancelled, never deleted'
      USING ERRCODE = 'check_violation';
  END IF;
  IF NEW.company_id IS DISTINCT FROM OLD.company_id
     OR NEW.kind IS DISTINCT FROM OLD.kind
     OR NEW.created_by IS DISTINCT FROM OLD.created_by
     OR NEW.created_at IS DISTINCT FROM OLD.created_at THEN
    RAISE EXCEPTION 'CAPITAL_CHANGE_APPEND_ONLY: what a capital change is never changes'
      USING ERRCODE = 'check_violation';
  END IF;
  IF OLD.status IN ('registered', 'cancelled') AND NEW.status IS DISTINCT FROM OLD.status THEN
    RAISE EXCEPTION 'CAPITAL_CHANGE_FROZEN: a % capital change keeps its status', OLD.status
      USING ERRCODE = 'check_violation';
  END IF;
  -- Once money was booked or the change registered, the figures stay.
  IF (OLD.payment_entry_id IS NOT NULL OR OLD.status = 'registered') AND (
       NEW.decided_on IS DISTINCT FROM OLD.decided_on
       OR NEW.share_count IS DISTINCT FROM OLD.share_count
       OR NEW.share_capital_amount IS DISTINCT FROM OLD.share_capital_amount
       OR NEW.price_per_share IS DISTINCT FROM OLD.price_per_share
       OR NEW.premium_amount IS DISTINCT FROM OLD.premium_amount
       OR NEW.premium_bound_amount IS DISTINCT FROM OLD.premium_bound_amount
       OR NEW.source_account IS DISTINCT FROM OLD.source_account
       OR NEW.purpose IS DISTINCT FROM OLD.purpose
       OR NEW.target_account IS DISTINCT FROM OLD.target_account
       OR (OLD.payment_entry_id IS NOT NULL AND NEW.payment_entry_id IS DISTINCT FROM OLD.payment_entry_id)
       OR (OLD.registration_entry_id IS NOT NULL AND NEW.registration_entry_id IS DISTINCT FROM OLD.registration_entry_id)
       OR (OLD.registered_on IS NOT NULL AND NEW.registered_on IS DISTINCT FROM OLD.registered_on)) THEN
    RAISE EXCEPTION 'CAPITAL_CHANGE_FROZEN: a booked capital change keeps its figures; correct the verifikat by storno'
      USING ERRCODE = 'check_violation';
  END IF;
  RETURN NEW;
END;
$function$;
CREATE OR REPLACE FUNCTION public.cleanup_sandbox_user(p_user_id uuid)
 RETURNS integer
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_deleted integer := 0;
  v_companies uuid[];
  v_company uuid;
BEGIN
  -- Verify this is a sandbox user: at least one settings row, and EVERY
  -- settings row flagged sandbox.
  IF NOT EXISTS (
    SELECT 1 FROM public.company_settings cs WHERE cs.user_id = p_user_id
  ) OR EXISTS (
    SELECT 1 FROM public.company_settings cs
    WHERE cs.user_id = p_user_id AND cs.is_sandbox IS NOT TRUE
  ) THEN
    RAISE EXCEPTION 'User % is not a sandbox user', p_user_id;
  END IF;

  SELECT array_agg(cs.company_id ORDER BY cs.company_id) INTO v_companies
    FROM public.company_settings cs WHERE cs.user_id = p_user_id AND cs.is_sandbox IS TRUE;

  -- The account delete at the end cascades into every company the user
  -- created and every row they authored through a user_id foreign key, with
  -- the delete bypass set. Refuse while anything of theirs lives outside the
  -- sandbox set: a membership, a created company, or authored vouchers or
  -- documents (the BFL-retained rows a former membership can leave behind).
  IF EXISTS (SELECT 1 FROM public.company_members cm
             WHERE cm.user_id = p_user_id AND cm.company_id <> ALL (v_companies))
     OR EXISTS (SELECT 1 FROM public.companies c
                WHERE c.created_by = p_user_id AND c.id <> ALL (v_companies))
     OR EXISTS (SELECT 1 FROM public.journal_entries je
                WHERE je.user_id = p_user_id AND je.company_id <> ALL (v_companies))
     OR EXISTS (SELECT 1 FROM public.document_attachments d
                WHERE d.user_id = p_user_id AND d.company_id <> ALL (v_companies)) THEN
    RAISE EXCEPTION 'User % has data in a company that is not a sandbox', p_user_id;
  END IF;

  -- Serialize teardown with every worker before changing holds or receipts.
  FOREACH v_company IN ARRAY v_companies LOOP
    PERFORM pg_advisory_xact_lock(hashtextextended('sie-company:' || v_company::text, 0));
    -- Pin the classification until teardown finishes. company_id is unique,
    -- but fail closed even if future schema changes permit conflicting rows.
    PERFORM 1 FROM public.company_settings cs WHERE cs.company_id = v_company FOR SHARE;
    IF NOT FOUND OR EXISTS (SELECT 1 FROM public.company_settings cs
      WHERE cs.company_id = v_company AND cs.is_sandbox IS NOT TRUE) THEN
      RAISE EXCEPTION 'User % is not a sandbox user', p_user_id;
    END IF;
  END LOOP;

  PERFORM set_config('nonox.allow_delete', 'true', true);
  PERFORM set_config('nonox.sandbox_cleanup', 'true', true);

  -- SIE work state: remove the SIE-only blockers while the classification
  -- remains available to each retention guard, then release holds and the
  -- IB review pointers so the ordinary deletes below can run.
  DELETE FROM public.sie_duplicate_repair_items WHERE company_id = ANY(v_companies);
  DELETE FROM public.sie_import_chunks WHERE company_id = ANY(v_companies);
  DELETE FROM public.sie_period_read_leases WHERE company_id = ANY(v_companies);
  UPDATE public.fiscal_periods SET import_hold = NULL WHERE company_id = ANY(v_companies);
  UPDATE public.fiscal_periods SET opening_balance_review_import_id = NULL,
    opening_balance_review_token = NULL, opening_balance_review_entry_id = NULL,
    opening_balance_review_reason = NULL WHERE company_id = ANY(v_companies);
  UPDATE public.sie_imports SET opening_balance_entry_id = NULL WHERE company_id = ANY(v_companies);

  -- The user's API keys die with the account; api_keys.sod_acknowledged_by
  -- (NO ACTION to auth.users) would otherwise block the account delete.
  DELETE FROM public.api_keys WHERE user_id = p_user_id OR company_id = ANY(v_companies);

  -- WORM logs and registers whose delete guard re-verifies sandbox-ness
  -- through company_settings: purged first, while it still exists.
  DELETE FROM public.dimension_retag_log WHERE company_id = ANY(v_companies);
  -- Kundförlust decisions (20261021120700): RESTRICT references to documents,
  -- vouchers, cases and invoices.
  DELETE FROM public.invoice_write_offs WHERE company_id = ANY(v_companies);
  -- Match log: some rows carry no company_id (lib/invoices/match-log.ts), so
  -- the user's own rows go too; purged before supplier_invoices because
  -- payment_match_log_supplier_invoice_id_fkey is ON DELETE SET NULL and the
  -- guard refuses that UPDATE even during teardown.
  DELETE FROM public.payment_match_log
  WHERE user_id = p_user_id OR company_id = ANY(v_companies);
  DELETE FROM public.journal_entry_rattelse_log WHERE company_id = ANY(v_companies);
  DELETE FROM public.account_reconciliation_attachments WHERE company_id = ANY(v_companies);
  -- signed_by is RESTRICT into auth.users.
  DELETE FROM public.account_reconciliations WHERE company_id = ANY(v_companies);
  -- Before documents: source_document_id is ON DELETE SET NULL and the guard
  -- refuses that UPDATE.
  DELETE FROM public.company_facts WHERE company_id = ANY(v_companies);
  -- Before journal entries: journal_entry_id is ON DELETE SET NULL and a
  -- booked trip refuses that UPDATE.
  DELETE FROM public.mileage_trips WHERE company_id = ANY(v_companies);
  -- Before fiscal periods (RESTRICT) and while the period rows still exist.
  DELETE FROM public.fiscal_period_tax_adjustments WHERE company_id = ANY(v_companies);

  -- Annual report: signature requests and submissions hold RESTRICT
  -- references to the versions, validation runs to versions and periods,
  -- versions to periods and the company.
  DELETE FROM public.arsredovisning_signature_requests WHERE company_id = ANY(v_companies);
  DELETE FROM public.annual_report_validation_runs WHERE company_id = ANY(v_companies);

  -- Documents: unlink from vouchers (block_document_deletion refuses a
  -- document on a posted voucher), detach the bank rows
  -- (transactions_document_id_fkey is RESTRICT; the detach is allowed once
  -- the document no longer sits on a voucher), then the deliveries that
  -- point at the sent PDF (RESTRICT, and block_sent_invoice_document_deletion),
  -- then the documents. The bank rows themselves stay for the companies
  -- cascade, as before: deleting them this early would rewrite every
  -- invoice and supplier invoice payment that points at one.
  -- Collected payments and settlements (20261021120000) hold RESTRICT
  -- references to their vouchers, archived documents, invoices, cases and
  -- connection: they go before all of those (the lines go with their
  -- settlement).
  DELETE FROM public.collection_collected_payments WHERE company_id = ANY(v_companies);
  DELETE FROM public.collection_settlements WHERE company_id = ANY(v_companies);
  UPDATE public.document_attachments
  SET journal_entry_id = NULL, journal_entry_line_id = NULL
  WHERE company_id = ANY(v_companies);
  UPDATE public.transactions SET document_id = NULL
  WHERE company_id = ANY(v_companies) AND document_id IS NOT NULL;
  DELETE FROM public.invoice_deliveries WHERE company_id = ANY(v_companies);
  DELETE FROM public.document_attachments WHERE company_id = ANY(v_companies);

  -- Salary payment file archive (20260919105035): WORM with a teardown
  -- bypass that re-verifies through company_settings, and RESTRICT on
  -- salary_runs.
  DELETE FROM public.salary_payment_files WHERE company_id = ANY(v_companies);

  -- Registers that point at vouchers with RESTRICT or NO ACTION.
  UPDATE public.salary_runs
  SET salary_entry_id = NULL,
      avgifter_entry_id = NULL,
      pension_entry_id = NULL,
      vacation_entry_id = NULL
  WHERE company_id = ANY(v_companies);
  -- fiscal_periods points at its IB and bokslut vouchers with NO ACTION FKs,
  -- and previous_period_id chains periods to each other the same way.
  UPDATE public.fiscal_periods
  SET opening_balance_entry_id = NULL,
      closing_entry_id = NULL,
      previous_period_id = NULL
  WHERE company_id = ANY(v_companies);
  -- Posted depreciation (RESTRICT; block_posted_depreciation_schedule_delete
  -- honours nonox.allow_delete) and disposals (assets.disposal_journal_entry_id,
  -- RESTRICT). The schedules go first, then the register rows.
  DELETE FROM public.depreciation_schedules WHERE company_id = ANY(v_companies);
  DELETE FROM public.assets WHERE company_id = ANY(v_companies);
  DELETE FROM public.accrual_schedule_installments WHERE company_id = ANY(v_companies);
  DELETE FROM public.accrual_schedules WHERE company_id = ANY(v_companies);
  DELETE FROM public.vacation_year_closures WHERE company_id = ANY(v_companies);
  DELETE FROM public.agi_declarations WHERE company_id = ANY(v_companies);
  DELETE FROM public.stripe_payment_events WHERE company_id = ANY(v_companies);
  DELETE FROM public.stripe_payouts WHERE company_id = ANY(v_companies);
  DELETE FROM public.webshop_orders WHERE company_id = ANY(v_companies);

  DELETE FROM public.journal_entry_lines
  WHERE journal_entry_id IN (
    SELECT je.id FROM public.journal_entries je WHERE je.company_id = ANY(v_companies)
  );
  DELETE FROM public.journal_entries WHERE company_id = ANY(v_companies);

  -- Betalfil batches: their items reference supplier_invoices with
  -- ON DELETE RESTRICT, so the batch headers go first (the items cascade).
  DELETE FROM public.supplier_payment_batches WHERE company_id = ANY(v_companies);
  -- Bokio supplier completion: entries hold NO ACTION references to the
  -- supplier invoices and to the work row, the work row to the company.
  DELETE FROM public.bokio_supplier_completion_entries WHERE company_id = ANY(v_companies);
  DELETE FROM public.bokio_supplier_completion_work WHERE company_id = ANY(v_companies);
  DELETE FROM public.supplier_invoices WHERE company_id = ANY(v_companies);

  -- Collections cases (20261012030200): the case trail is append-only and
  -- its teardown window re-verifies through company_settings, so it goes
  -- while those rows exist. The cases hold RESTRICT references to invoices
  -- and connections (deleted further down) and point at pending operations
  -- with SET NULL, so they go before all three.
  -- Payment forwards (20261012030400): a RESTRICT reference to their case,
  -- so they go first.
  DELETE FROM public.collection_payment_forwards WHERE company_id = ANY(v_companies);
  DELETE FROM public.collection_case_events WHERE company_id = ANY(v_companies);
  DELETE FROM public.collection_cases WHERE company_id = ANY(v_companies);

  DELETE FROM public.pending_operations WHERE company_id = ANY(v_companies);
  DELETE FROM public.dimensions WHERE company_id = ANY(v_companies);

  -- Journal references are gone. Delete import rows explicitly instead of
  -- relying on the cascade, whose settings-delete order is unknown.
  DELETE FROM public.sie_imports WHERE company_id = ANY(v_companies);
  -- Durable SIE jobs project terminal API operations: guarded, re-verified
  -- through company_settings.
  DELETE FROM public.operations WHERE company_id = ANY(v_companies);
  -- NO ACTION to companies, no cascade.
  DELETE FROM public.processing_history WHERE company_id = ANY(v_companies);
  -- Terminal webhook deliveries: guarded against DELETE.
  DELETE FROM public.webhook_deliveries WHERE company_id = ANY(v_companies);

  -- Rows that the companies cascade would otherwise reach in an order
  -- decided by trigger names: each holds a RESTRICT or NO ACTION reference
  -- to another row of the same company.
  DELETE FROM public.salary_line_items WHERE company_id = ANY(v_companies);
  DELETE FROM public.salary_payslip_deliveries WHERE company_id = ANY(v_companies);
  DELETE FROM public.salary_payslip_links WHERE company_id = ANY(v_companies);
  DELETE FROM public.salary_run_employees WHERE company_id = ANY(v_companies);
  DELETE FROM public.rot_rut_payout_request_items
  WHERE request_id IN (
    SELECT r.id FROM public.rot_rut_payout_requests r WHERE r.company_id = ANY(v_companies)
  );
  DELETE FROM public.recurring_invoice_schedules WHERE company_id = ANY(v_companies);
  -- Payment rows (20261012030300): a collected payment's delete guard
  -- re-verifies the sandbox through company_settings, so they go explicitly
  -- before the invoices cascade would take them.
  DELETE FROM public.invoice_payments WHERE company_id = ANY(v_companies);
  -- Customer merge log (20261023003000): NO ACTION references to both
  -- cards, so it goes before the companies cascade takes the customers.
  DELETE FROM public.customer_merges WHERE company_id = ANY(v_companies);
  DELETE FROM public.invoices WHERE company_id = ANY(v_companies);
  DELETE FROM public.deadlines WHERE company_id = ANY(v_companies);
  DELETE FROM public.tax_assessment_notices WHERE company_id = ANY(v_companies);
  DELETE FROM public.annual_report_versions WHERE company_id = ANY(v_companies);
  DELETE FROM public.migration_job_chunks WHERE company_id = ANY(v_companies);
  DELETE FROM public.migration_jobs WHERE company_id = ANY(v_companies);
  DELETE FROM public.migration_source_records WHERE company_id = ANY(v_companies);

  -- Collections connections (20261012030100): the event trail is append-only
  -- and its teardown window re-verifies through company_settings, so it goes
  -- while those rows exist; the connections follow it.
  DELETE FROM public.collection_connection_events WHERE company_id = ANY(v_companies);
  DELETE FROM public.collection_connections WHERE company_id = ANY(v_companies);

  DELETE FROM public.audit_log WHERE company_id = ANY(v_companies);

  -- The companies themselves, before the account: every company-scoped row
  -- that references auth.users is gone before the account delete checks it.
  DELETE FROM public.companies WHERE id = ANY(v_companies);

  DELETE FROM auth.users WHERE id = p_user_id;
  GET DIAGNOSTICS v_deleted = ROW_COUNT;

  PERFORM set_config('nonox.allow_delete', '', true);
  PERFORM set_config('nonox.sandbox_cleanup', '', true);

  RETURN v_deleted;
END;
$function$;
CREATE OR REPLACE FUNCTION public.collection_case_events_immutable()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
BEGIN
  IF TG_OP = 'DELETE'
     AND current_setting('nonox.sandbox_cleanup', true) = 'true'
     AND current_user = (SELECT pg_catalog.pg_get_userbyid(p.proowner) FROM pg_catalog.pg_proc p
          WHERE p.oid = 'public.cleanup_sandbox_user(uuid)'::pg_catalog.regprocedure)
     AND (SELECT pg_catalog.bool_and(cs.is_sandbox IS TRUE) FROM public.company_settings cs
          WHERE cs.company_id = OLD.company_id) IS TRUE THEN
    RETURN OLD;
  END IF;
  RAISE EXCEPTION 'collection_case_events is append-only: rows cannot be changed or deleted'
    USING ERRCODE = 'restrict_violation';
END;
$function$;
CREATE OR REPLACE FUNCTION public.collection_connection_events_immutable()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
BEGIN
  IF TG_OP = 'DELETE'
     AND current_setting('nonox.sandbox_cleanup', true) = 'true'
     AND current_user = (SELECT pg_catalog.pg_get_userbyid(p.proowner) FROM pg_catalog.pg_proc p
          WHERE p.oid = 'public.cleanup_sandbox_user(uuid)'::pg_catalog.regprocedure)
     AND (SELECT pg_catalog.bool_and(cs.is_sandbox IS TRUE) FROM public.company_settings cs
          WHERE cs.company_id = OLD.company_id) IS TRUE THEN
    RETURN OLD;
  END IF;
  RAISE EXCEPTION 'collection_connection_events is append-only: rows cannot be changed or deleted'
    USING ERRCODE = 'restrict_violation';
END;
$function$;
CREATE OR REPLACE FUNCTION public.collections_rebook_release(p_company_id uuid, p_collected_payment_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_row public.collection_collected_payments%ROWTYPE;
  v_entry public.journal_entries%ROWTYPE;
  v_storno_status text;
  v_payment_id uuid;
BEGIN
  SELECT * INTO v_row
    FROM public.collection_collected_payments
   WHERE id = p_collected_payment_id AND company_id = p_company_id
   FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'COLLECTIONS_REBOOK_NOT_FOUND: no such collected payment in this company'
      USING ERRCODE = 'no_data_found';
  END IF;
  IF v_row.status <> 'booked' OR v_row.journal_entry_id IS NULL OR v_row.invoice_payment_id IS NULL THEN
    RAISE EXCEPTION 'COLLECTIONS_REBOOK_NOT_BOOKED: only a booked collected payment can be rebooked'
      USING ERRCODE = 'check_violation';
  END IF;
  -- A payout already cleared this capital: the payout voucher is reversed
  -- first, which unties the payment (settlement-reversal.ts).
  IF v_row.settlement_id IS NOT NULL THEN
    RAISE EXCEPTION 'COLLECTIONS_REBOOK_SETTLED: the payment is part of a booked payout; reverse the payout voucher first'
      USING ERRCODE = 'check_violation';
  END IF;

  SELECT * INTO v_entry
    FROM public.journal_entries
   WHERE id = v_row.journal_entry_id AND company_id = p_company_id;
  SELECT s.status INTO v_storno_status
    FROM public.journal_entries s
   WHERE s.id = v_entry.reversed_by_id AND s.company_id = p_company_id AND s.source_type = 'storno';
  IF v_entry.status IS DISTINCT FROM 'reversed' OR v_storno_status IS DISTINCT FROM 'posted' THEN
    RAISE EXCEPTION 'COLLECTIONS_REBOOK_NOT_REVERSED: the voucher of the collected payment must be reversed by a posted storno first'
      USING ERRCODE = 'check_violation';
  END IF;

  SELECT p.id INTO v_payment_id
    FROM public.invoice_payments p
   WHERE p.id = v_row.invoice_payment_id
     AND p.company_id = p_company_id
     AND p.invoice_id = v_row.invoice_id
     AND p.journal_entry_id = v_row.journal_entry_id
     AND p.source = 'collections'
     AND p.external_ref = v_row.provider_payment_ref
   FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'COLLECTIONS_REBOOK_PAYMENT_MISMATCH: the payment row of the collected payment is not the one on its voucher'
      USING ERRCODE = 'check_violation';
  END IF;

  -- The one window block_delete_collected_payment opens, for this statement.
  PERFORM set_config('nonox.collections_rebook', 'true', true);
  DELETE FROM public.invoice_payments WHERE id = v_payment_id;
  PERFORM set_config('nonox.collections_rebook', 'false', true);

  UPDATE public.collection_collected_payments
     SET status = 'pending',
         invoice_payment_id = NULL,
         journal_entry_id = NULL,
         payment_record_document_id = NULL,
         booked_by = NULL,
         booked_at = NULL,
         review_reason = NULL,
         booking_lease_until = NULL,
         rebooked_entry_ids = array_append(rebooked_entry_ids, v_row.journal_entry_id)
   WHERE id = v_row.id;

  RETURN jsonb_build_object(
    'reversed_entry_id', v_row.journal_entry_id,
    'storno_entry_id', v_entry.reversed_by_id,
    'invoice_id', v_row.invoice_id
  );
END;
$function$;
CREATE OR REPLACE FUNCTION public.commit_asset_component_replacement(p_company_id uuid, p_asset_id uuid, p_component_id uuid, p_entry_id uuid, p_fiscal_period_id uuid, p_derecognised_at date, p_depreciation_to_date numeric, p_accumulated_cleared numeric, p_new_component jsonb DEFAULT NULL::jsonb, p_actor_type text DEFAULT NULL::text, p_actor_label text DEFAULT NULL::text)
 RETURNS TABLE(voucher_number integer, new_component_id uuid)
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_asset public.assets;
  v_component public.asset_components;
  v_entry_user_id uuid;
  v_period_start date;
  v_period_end date;
  v_period_closed boolean;
  v_period_locked_at timestamptz;
  v_company_lock_date date;
  v_period_posted boolean;
  v_posted_component numeric;
  v_credit_asset numeric;
  v_debit_expense numeric;
  v_debit_accumulated numeric;
  v_voucher_number integer;
  v_new_id uuid;
  v_jwt_role text := coalesce(
    nullif(current_setting('request.jwt.claims', true), '')::jsonb ->> 'role',
    ''
  );
BEGIN
  IF v_jwt_role IN ('anon', 'authenticated')
     AND (
       NOT public.caller_is_company_member(p_company_id)
       OR NOT public.current_user_can_write()
     ) THEN
    RAISE EXCEPTION 'unauthorized component replacement for company %', p_company_id
      USING ERRCODE = '42501';
  END IF;

  IF p_depreciation_to_date IS NULL OR p_depreciation_to_date < 0
     OR p_accumulated_cleared IS NULL OR p_accumulated_cleared < 0 THEN
    RAISE EXCEPTION 'Depreciation amounts must be non-negative' USING ERRCODE = '23514';
  END IF;

  PERFORM public.lock_cash_account_company(p_company_id);

  SELECT a.* INTO v_asset
    FROM public.assets a
   WHERE a.id = p_asset_id
     AND a.company_id = p_company_id
     AND a.disposed_at IS NULL
   FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Asset not found or already disposed: %', p_asset_id
      USING ERRCODE = 'P0002';
  END IF;

  SELECT c.* INTO v_component
    FROM public.asset_components c
   WHERE c.id = p_component_id
     AND c.asset_id = p_asset_id
   FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Component not found: %', p_component_id USING ERRCODE = 'P0002';
  END IF;

  IF v_component.derecognised_at IS NOT NULL THEN
    RAISE EXCEPTION 'ASSET_COMPONENT_NOT_ACTIVE' USING ERRCODE = 'PT409';
  END IF;

  IF p_derecognised_at < v_component.acquisition_date THEN
    RAISE EXCEPTION 'A component cannot be derecognised before it was acquired'
      USING ERRCODE = '23514';
  END IF;

  -- The last active component going without a replacement is the whole
  -- asset going: that is a disposal (commit_asset_disposal), which also
  -- settles proceeds and VAT.
  IF (p_new_component IS NULL OR jsonb_typeof(p_new_component) <> 'object')
     AND NOT EXISTS (
       SELECT 1 FROM public.asset_components c
        WHERE c.asset_id = p_asset_id
          AND c.id <> p_component_id
          AND c.derecognised_at IS NULL
     ) THEN
    RAISE EXCEPTION 'ASSET_LAST_COMPONENT' USING ERRCODE = 'PT409',
      HINT = 'Dispose the asset instead.';
  END IF;

  SELECT fp.period_start, fp.period_end, fp.is_closed, fp.locked_at
    INTO v_period_start, v_period_end, v_period_closed, v_period_locked_at
    FROM public.fiscal_periods fp
   WHERE fp.id = p_fiscal_period_id
     AND fp.company_id = p_company_id
     AND p_derecognised_at BETWEEN fp.period_start AND fp.period_end;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Fiscal period does not contain the derecognition date'
      USING ERRCODE = '22007';
  END IF;

  IF v_period_closed OR v_period_locked_at IS NOT NULL THEN
    RAISE EXCEPTION 'Cannot derecognise a component in a locked or closed fiscal period'
      USING ERRCODE = '23514';
  END IF;

  SELECT cs.bookkeeping_locked_through
    INTO v_company_lock_date
    FROM public.company_settings cs
   WHERE cs.company_id = p_company_id;

  IF v_company_lock_date IS NOT NULL AND p_derecognised_at <= v_company_lock_date THEN
    RAISE EXCEPTION 'Bookkeeping is locked through %', v_company_lock_date
      USING ERRCODE = '23514';
  END IF;

  -- Depreciation already posted for a later year planned the component
  -- through that year: replacing it now would leave that charge on the books.
  IF EXISTS (
    SELECT 1
      FROM public.depreciation_schedules ds
      JOIN public.fiscal_periods fp ON fp.id = ds.fiscal_period_id
     WHERE ds.company_id = p_company_id
       AND ds.asset_id = p_asset_id
       AND ds.journal_entry_id IS NOT NULL
       AND fp.period_start > v_period_start
  ) THEN
    RAISE EXCEPTION 'Later depreciation is already posted for asset %', p_asset_id
      USING ERRCODE = '23514';
  END IF;

  -- This year's depreciation already posted charged the component through
  -- the year end: only a derecognition on the balance sheet date, with no
  -- further charge, agrees with it.
  SELECT EXISTS (
    SELECT 1 FROM public.depreciation_schedules ds
     WHERE ds.asset_id = p_asset_id
       AND ds.fiscal_period_id = p_fiscal_period_id
       AND ds.journal_entry_id IS NOT NULL
  ) INTO v_period_posted;

  IF v_period_posted AND (p_derecognised_at <> v_period_end OR p_depreciation_to_date > 0.005) THEN
    RAISE EXCEPTION 'Depreciation for this fiscal year is already posted for asset %', p_asset_id
      USING ERRCODE = '23514';
  END IF;

  -- The accumulated depreciation the voucher clears is what the register
  -- holds for the component: its opening, its posted split and the charge to
  -- date.
  SELECT coalesce(sum(dsc.amount), 0)
    INTO v_posted_component
    FROM public.depreciation_schedule_components dsc
    JOIN public.depreciation_schedules ds ON ds.id = dsc.schedule_id
   WHERE dsc.component_id = p_component_id
     AND ds.journal_entry_id IS NOT NULL;

  IF abs(v_component.opening_accumulated_depreciation + v_posted_component + p_depreciation_to_date
         - p_accumulated_cleared) > 0.005 THEN
    RAISE EXCEPTION 'ASSET_COMPONENT_STATE_CHANGED' USING ERRCODE = 'PT409';
  END IF;

  SELECT je.user_id
    INTO v_entry_user_id
    FROM public.journal_entries je
   WHERE je.id = p_entry_id
     AND je.company_id = p_company_id
     AND je.fiscal_period_id = p_fiscal_period_id
     AND je.entry_date = p_derecognised_at
     AND je.status = 'draft'
     AND je.source_type = 'system'
   FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Valid replacement draft not found: %', p_entry_id
      USING ERRCODE = '22023';
  END IF;

  SELECT
    coalesce(sum(l.credit_amount) FILTER (WHERE l.account_number = v_asset.bas_asset_account), 0),
    coalesce(sum(l.debit_amount) FILTER (WHERE l.account_number = v_asset.bas_expense_account), 0),
    coalesce(sum(l.debit_amount) FILTER (WHERE l.account_number = v_asset.bas_accumulated_account), 0)
    INTO v_credit_asset, v_debit_expense, v_debit_accumulated
    FROM public.journal_entry_lines l
   WHERE l.journal_entry_id = p_entry_id;

  IF abs(v_credit_asset - v_component.cost) > 0.005
     OR abs(v_debit_expense - p_depreciation_to_date) > 0.005
     OR abs(v_debit_accumulated - p_accumulated_cleared) > 0.005 THEN
    RAISE EXCEPTION 'The replacement voucher does not match the component (cost %, charge %, accumulated %)',
      v_component.cost, p_depreciation_to_date, p_accumulated_cleared
      USING ERRCODE = '23514';
  END IF;

  SELECT committed.voucher_number
    INTO v_voucher_number
    FROM public.commit_journal_entry(
      p_company_id,
      p_entry_id,
      'user_accept',
      NULL,
      p_actor_type,
      p_actor_label
    ) AS committed;

  PERFORM set_config('nonox.asset_component_derecognition', 'on', true);
  UPDATE public.asset_components
     SET derecognised_at = p_derecognised_at,
         derecognition_journal_entry_id = p_entry_id,
         derecognition_depreciation = p_depreciation_to_date
   WHERE id = p_component_id;
  PERFORM set_config('nonox.asset_component_derecognition', 'off', true);

  IF p_new_component IS NOT NULL AND jsonb_typeof(p_new_component) = 'object' THEN
    INSERT INTO public.asset_components (
      user_id,
      company_id,
      asset_id,
      name,
      cost,
      useful_life_months,
      salvage_value,
      acquisition_date,
      depreciation_start_date,
      replaces_component_id,
      sort_order
    ) VALUES (
      coalesce(v_entry_user_id, v_asset.user_id),
      p_company_id,
      p_asset_id,
      p_new_component ->> 'name',
      (p_new_component ->> 'cost')::numeric,
      (p_new_component ->> 'useful_life_months')::integer,
      coalesce((p_new_component ->> 'salvage_value')::numeric, 0),
      coalesce((p_new_component ->> 'acquisition_date')::date, p_derecognised_at),
      (p_new_component ->> 'depreciation_start_date')::date,
      p_component_id,
      v_component.sort_order
    )
    RETURNING id INTO v_new_id;
  END IF;

  RETURN QUERY SELECT v_voucher_number, v_new_id;
END;
$function$;
CREATE OR REPLACE FUNCTION public.commit_journal_entry(p_company_id uuid, p_entry_id uuid, p_commit_method text DEFAULT NULL::text, p_rubric_version text DEFAULT NULL::text, p_actor_type text DEFAULT NULL::text, p_actor_label text DEFAULT NULL::text)
 RETURNS TABLE(voucher_number integer)
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_next integer;
  v_fiscal_period_id uuid;
  v_series text;
  v_entry_user_id uuid;
BEGIN
  IF (public.jwt_caller_is_end_user()
      OR current_setting('role', true) IN ('authenticated', 'anon')
      OR auth.uid() IS NOT NULL)
     AND NOT public.caller_can_write_company(p_company_id) THEN
    RAISE EXCEPTION 'CASH_ACCOUNT_COMPANY_WRITE_DENIED' USING ERRCODE = '42501';
  END IF;

  PERFORM set_config('nonox.actor_type', coalesce(p_actor_type, ''), true);
  PERFORM set_config('nonox.actor_label', coalesce(p_actor_label, ''), true);

  -- Use the same first lock as cash-account promotion, before the draft row.
  PERFORM public.lock_cash_account_company(p_company_id);

  SELECT je.fiscal_period_id, COALESCE(je.voucher_series, 'A'), je.user_id
  INTO v_fiscal_period_id, v_series, v_entry_user_id
  FROM public.journal_entries je
  WHERE je.id = p_entry_id
    AND je.company_id = p_company_id
    AND je.status = 'draft'
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Draft journal entry not found: %', p_entry_id;
  END IF;

  -- Hard blocks (nonox#130, migration 20261031150000): a draft a
  -- booking_review_rules row matches is posted only by a person's reviewed
  -- commit, which stamps it in this same transaction
  -- (commit_reviewed_journal_entry). An API key, an agent, a grant, cron, a
  -- bulk accept, a one click and the SQL posting functions are refused here,
  -- before a voucher number is drawn. Storno, rättelse and imports are never
  -- matched (booking_review_entry_matches).
  IF public.booking_review_entry_matches(p_company_id, p_entry_id) <> '[]'::jsonb
     AND NOT (
       coalesce(p_actor_type, '') = 'user'
       AND p_commit_method IS NOT DISTINCT FROM 'user_accept'
       AND EXISTS (
         SELECT 1 FROM public.booking_review_stamps s
          WHERE s.journal_entry_id = p_entry_id
            AND s.company_id = p_company_id
            AND s.reviewed_at = now()))
  THEN
    RAISE EXCEPTION 'BOOKING_REVIEW_REQUIRED: a booking review rule matches this booking, so a person books it from its review'
      USING ERRCODE = 'P0001', HINT = 'booking_review_required';
  END IF;

  INSERT INTO public.voucher_sequences (company_id, user_id, fiscal_period_id, voucher_series, last_number)
  VALUES (p_company_id, COALESCE(auth.uid(), v_entry_user_id), v_fiscal_period_id, v_series, 1)
  ON CONFLICT (company_id, fiscal_period_id, voucher_series)
  DO UPDATE SET
    last_number = public.voucher_sequences.last_number + 1,
    updated_at = now()
  RETURNING last_number INTO v_next;

  UPDATE public.journal_entries
  SET voucher_number = v_next,
      status = 'posted',
      commit_method = p_commit_method,
      rubric_version = p_rubric_version,
      committed_actor_type = p_actor_type,
      committed_actor_label = p_actor_label
  WHERE id = p_entry_id
    AND company_id = p_company_id;

  -- journal_entry.committed, in the transaction that posts the verifikat
  -- (migration 20261016001100): the event exists exactly when the entry was
  -- posted. Same payload the event-bus handler stores, and the same
  -- dedupe_key, so its later write for this entry is a no-op.
  INSERT INTO public.event_log (user_id, company_id, event_type, entity_id, data, dedupe_key)
  SELECT COALESCE(auth.uid(), v_entry_user_id),
         p_company_id,
         'journal_entry.committed',
         je.id,
         jsonb_build_object(
           'entry',
           to_jsonb(je) || jsonb_build_object(
             'lines',
             COALESCE(
               (SELECT jsonb_agg(to_jsonb(l) ORDER BY l.sort_order, l.created_at, l.id)
                  FROM public.journal_entry_lines l
                 WHERE l.journal_entry_id = je.id),
               '[]'::jsonb
             )
           )
         ),
         'journal_entry.committed:' || je.id::text
    FROM public.journal_entries je
   WHERE je.id = p_entry_id
     AND je.company_id = p_company_id
  ON CONFLICT (dedupe_key) DO NOTHING;

  RETURN QUERY SELECT v_next;
END;
$function$;
CREATE OR REPLACE FUNCTION public.commit_k3_transition(p_company_id uuid, p_entry_id uuid, p_equity_account text, p_opening_deferred_tax numeric, p_deferred_tax_change numeric, p_deferred_tax_items jsonb, p_actor_type text DEFAULT NULL::text, p_actor_label text DEFAULT NULL::text)
 RETURNS TABLE(voucher_number integer)
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_transition public.k3_transitions;
  v_period_start date;
  v_period_closed boolean;
  v_period_locked_at timestamptz;
  v_company_lock_date date;
  v_bad_lines integer;
  v_net_change numeric;
  v_items_sum numeric;
  v_voucher_number integer;
  v_jwt_role text := coalesce(
    nullif(current_setting('request.jwt.claims', true), '')::jsonb ->> 'role',
    ''
  );
BEGIN
  IF v_jwt_role IN ('anon', 'authenticated')
     AND (
       NOT public.caller_is_company_member(p_company_id)
       OR NOT public.current_user_can_write()
     ) THEN
    RAISE EXCEPTION 'unauthorized K3 transition for company %', p_company_id
      USING ERRCODE = '42501';
  END IF;

  IF p_deferred_tax_items IS NULL OR jsonb_typeof(p_deferred_tax_items) <> 'array' THEN
    RAISE EXCEPTION 'Deferred tax items must be an array' USING ERRCODE = '22023';
  END IF;
  IF EXISTS (
    SELECT 1
      FROM jsonb_array_elements(p_deferred_tax_items) AS e(v)
     WHERE jsonb_typeof(e.v) <> 'object'
        OR coalesce(e.v ->> 'kind', '') NOT IN ('loss_carryforward', 'building', 'manual')
        OR length(btrim(coalesce(e.v ->> 'label', ''))) = 0
        OR jsonb_typeof(e.v -> 'carrying_amount') <> 'number'
        OR jsonb_typeof(e.v -> 'tax_value') <> 'number'
        OR jsonb_typeof(e.v -> 'temporary_difference') <> 'number'
        OR jsonb_typeof(e.v -> 'tax_rate') <> 'number'
        OR jsonb_typeof(e.v -> 'deferred_tax') <> 'number'
        OR (e.v ? 'reason' AND jsonb_typeof(e.v -> 'reason') NOT IN ('string', 'null'))
  ) THEN
    RAISE EXCEPTION 'Invalid deferred tax item' USING ERRCODE = '22023';
  END IF;
  -- K3 29.29: a loss carried into the first K3 year is recognised only with
  -- its reason, kept on the committed transition's items.
  IF EXISTS (
    SELECT 1
      FROM jsonb_array_elements(p_deferred_tax_items) AS e(v)
     WHERE e.v ->> 'kind' = 'loss_carryforward'
       AND length(btrim(coalesce(e.v ->> 'reason', ''))) = 0
  ) THEN
    RAISE EXCEPTION 'A recognised loss carried forward needs its reason (K3 29.29)' USING ERRCODE = '22023';
  END IF;
  IF p_equity_account IS NULL OR p_equity_account !~ '^20[0-9]{2}$' THEN
    RAISE EXCEPTION 'Invalid equity account %', p_equity_account USING ERRCODE = '22023';
  END IF;

  -- Serialises with every other posting of the company.
  PERFORM public.lock_cash_account_company(p_company_id);

  SELECT * INTO v_transition
    FROM public.k3_transitions t
   WHERE t.company_id = p_company_id
   FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'K3_TRANSITION_NOT_STARTED' USING ERRCODE = 'PT409';
  END IF;
  IF public.k3_transition_is_committed(v_transition.journal_entry_id, v_transition.committed_at) THEN
    RAISE EXCEPTION 'K3_TRANSITION_COMMITTED' USING ERRCODE = 'PT409';
  END IF;

  SELECT fp.period_start, fp.is_closed, fp.locked_at
    INTO v_period_start, v_period_closed, v_period_locked_at
    FROM public.fiscal_periods fp
   WHERE fp.id = v_transition.fiscal_period_id;
  IF v_period_closed OR v_period_locked_at IS NOT NULL THEN
    RAISE EXCEPTION 'Cannot book the K3 transition in a locked or closed fiscal period'
      USING ERRCODE = '23514';
  END IF;
  IF public.fiscal_year_framework(p_company_id, v_transition.fiscal_period_id) IS DISTINCT FROM 'k3' THEN
    RAISE EXCEPTION 'K3_TRANSITION_NOT_K3' USING ERRCODE = 'PT409',
      HINT = 'The transition year must be reported under K3.';
  END IF;
  SELECT cs.bookkeeping_locked_through INTO v_company_lock_date
    FROM public.company_settings cs WHERE cs.company_id = p_company_id;
  IF v_company_lock_date IS NOT NULL AND v_period_start <= v_company_lock_date THEN
    RAISE EXCEPTION 'Bookkeeping is locked through %', v_company_lock_date USING ERRCODE = '23514';
  END IF;

  SELECT coalesce(sum((e.v ->> 'deferred_tax')::numeric), 0)
    INTO v_items_sum
    FROM jsonb_array_elements(p_deferred_tax_items) AS e(v);
  IF abs(v_items_sum - coalesce(p_opening_deferred_tax, 0)) > 0.005 THEN
    RAISE EXCEPTION 'Deferred tax items % do not sum to the opening deferred tax %', v_items_sum, p_opening_deferred_tax
      USING ERRCODE = '23514';
  END IF;
  IF v_transition.deferred_tax_relief AND (
    coalesce(p_opening_deferred_tax, 0) <> 0 OR jsonb_array_length(p_deferred_tax_items) > 0
  ) THEN
    RAISE EXCEPTION 'The 35.27 relief books no opening deferred tax' USING ERRCODE = '23514';
  END IF;

  IF p_entry_id IS NULL THEN
    IF abs(coalesce(p_deferred_tax_change, 0)) > 0.005 THEN
      RAISE EXCEPTION 'A deferred tax change needs a voucher' USING ERRCODE = '23514';
    END IF;
  ELSE
    PERFORM 1
       FROM public.journal_entries je
      WHERE je.id = p_entry_id
        AND je.company_id = p_company_id
        AND je.fiscal_period_id = v_transition.fiscal_period_id
        AND je.entry_date = v_period_start
        AND je.status = 'draft'
        AND je.source_type = 'system'
      FOR UPDATE;
    IF NOT FOUND THEN
      RAISE EXCEPTION 'Valid K3 transition draft not found: %', p_entry_id USING ERRCODE = '22023';
    END IF;

    -- Balance sheet lines against the equity account only (35.11): no
    -- result account, and no other equity account.
    SELECT count(*) FILTER (
             WHERE l.account_number !~ '^[12][0-9]{3}$'
                OR (l.account_number ~ '^20' AND l.account_number <> p_equity_account)
           ),
           coalesce(sum(l.credit_amount - l.debit_amount) FILTER (WHERE l.account_number = '2240'), 0)
             - coalesce(sum(l.debit_amount - l.credit_amount) FILTER (WHERE l.account_number = '1370'), 0)
      INTO v_bad_lines, v_net_change
      FROM public.journal_entry_lines l
     WHERE l.journal_entry_id = p_entry_id;

    IF v_bad_lines > 0 THEN
      RAISE EXCEPTION 'The transition voucher books balance sheet accounts against % only', p_equity_account
        USING ERRCODE = '23514';
    END IF;
    -- K3 35.16: development expensed in earlier financial reports is never
    -- capitalised at the transition, and a K2 company has nothing on 101x
    -- (BFNAR 2016:10 punkt 10.4) to adjust.
    IF EXISTS (
      SELECT 1 FROM public.journal_entry_lines l
       WHERE l.journal_entry_id = p_entry_id AND l.account_number ~ '^101[0-9]$'
    ) THEN
      RAISE EXCEPTION 'K3 35.16: expensed development cannot be capitalised at the transition'
        USING ERRCODE = '23514';
    END IF;
    IF abs(v_net_change - coalesce(p_deferred_tax_change, 0)) > 0.005 THEN
      RAISE EXCEPTION 'The draft voucher does not book the deferred tax change % on 2240 and 1370', p_deferred_tax_change
        USING ERRCODE = '23514';
    END IF;

    SELECT committed.voucher_number
      INTO v_voucher_number
      FROM public.commit_journal_entry(
        p_company_id,
        p_entry_id,
        'user_accept',
        NULL,
        p_actor_type,
        p_actor_label
      ) AS committed;
  END IF;

  PERFORM set_config('nonox.k3_transition_commit', 'on', true);
  UPDATE public.k3_transitions t
     SET journal_entry_id = p_entry_id,
         committed_at = now(),
         opening_deferred_tax = round(coalesce(p_opening_deferred_tax, 0), 2),
         deferred_tax_items = p_deferred_tax_items
   WHERE t.id = v_transition.id;
  PERFORM set_config('nonox.k3_transition_commit', 'off', true);

  RETURN QUERY SELECT v_voucher_number;
END;
$function$;
CREATE OR REPLACE FUNCTION public.company_facts_guard()
 RETURNS trigger
 LANGUAGE plpgsql
AS $function$
BEGIN
  IF TG_OP = 'DELETE' THEN
    IF current_setting('nonox.sandbox_cleanup', true) = 'true'
       AND current_user = (SELECT pg_get_userbyid(p.proowner) FROM pg_proc p
            WHERE p.oid = 'public.cleanup_sandbox_user(uuid)'::regprocedure)
       AND (SELECT bool_and(cs.is_sandbox IS TRUE) FROM public.company_settings cs
            WHERE cs.company_id = OLD.company_id) IS TRUE THEN
      RETURN OLD;
    END IF;
    RAISE EXCEPTION 'company_facts rows are never deleted; deprecate or supersede instead' USING ERRCODE = 'restrict_violation';
  END IF;
  IF NEW.id <> OLD.id OR NEW.company_id <> OLD.company_id OR NEW.subject_kind <> OLD.subject_kind OR NEW.subject_id <> OLD.subject_id
     OR NEW.predicate <> OLD.predicate OR NEW.value <> OLD.value OR NEW.value_text <> OLD.value_text
     OR NEW.valid_from IS DISTINCT FROM OLD.valid_from OR NEW.valid_to IS DISTINCT FROM OLD.valid_to
     OR NEW.sys_from <> OLD.sys_from OR NEW.supersedes_id IS DISTINCT FROM OLD.supersedes_id
     OR NEW.source_kind <> OLD.source_kind OR NEW.source_document_id IS DISTINCT FROM OLD.source_document_id
     OR NEW.source_extraction_id IS DISTINCT FROM OLD.source_extraction_id OR NEW.created_at <> OLD.created_at
     OR NEW.asserted_by_agent_id IS DISTINCT FROM OLD.asserted_by_agent_id THEN
    RAISE EXCEPTION 'company_facts rows are immutable apart from closing, deprecating, confirming and adding evidence' USING ERRCODE = 'restrict_violation';
  END IF;
  IF OLD.sys_to IS NOT NULL AND NEW.sys_to IS DISTINCT FROM OLD.sys_to THEN
    RAISE EXCEPTION 'a closed fact stays closed' USING ERRCODE = 'restrict_violation';
  END IF;
  IF OLD.rank = 'deprecated' AND NEW.rank <> 'deprecated' THEN
    RAISE EXCEPTION 'a deprecated fact stays deprecated; record a new one' USING ERRCODE = 'restrict_violation';
  END IF;
  IF OLD.status = 'confirmed' AND NEW.status <> 'confirmed' THEN
    RAISE EXCEPTION 'a confirmed fact cannot go back to proposed' USING ERRCODE = 'restrict_violation';
  END IF;
  RETURN NEW;
END;
$function$;
CREATE OR REPLACE FUNCTION public.company_roles_guard()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO 'public'
AS $function$
DECLARE
  v_correctable boolean;
BEGIN
  v_correctable := OLD.decision_id IS NULL
    AND OLD.role <> 'verklig_huvudman'
    AND OLD.source IN ('person', 'registry_tic')
    AND NOT (OLD.details ? 'ended_by_decision_id');

  IF TG_OP = 'DELETE' THEN
    IF v_correctable OR pg_trigger_depth() > 1 OR current_setting('nonox.allow_delete', true) = 'true' THEN
      RETURN OLD;
    END IF;
    RAISE EXCEPTION 'COMPANY_ROLE_APPEND_ONLY: a role a protocol made or ended, or a verklig huvudman, is end-dated, never deleted'
      USING ERRCODE = 'check_violation';
  END IF;

  IF NEW.company_id IS DISTINCT FROM OLD.company_id
     OR NEW.decision_id IS DISTINCT FROM OLD.decision_id
     OR NEW.created_by IS DISTINCT FROM OLD.created_by
     OR NEW.created_at IS DISTINCT FROM OLD.created_at THEN
    RAISE EXCEPTION 'COMPANY_ROLE_APPEND_ONLY: the company, decision and writer of a role never change'
      USING ERRCODE = 'check_violation';
  END IF;

  IF v_correctable THEN
    -- A correction: the person, role and dates may change. The row stays an
    -- entry of the register's own, never an LRVH record.
    IF NEW.role = 'verklig_huvudman' OR NEW.source NOT IN (OLD.source, 'person') THEN
      RAISE EXCEPTION 'COMPANY_ROLE_APPEND_ONLY: a corrected role stays a role entered by a person'
        USING ERRCODE = 'check_violation';
    END IF;
    RETURN NEW;
  END IF;

  IF NEW.party_id IS DISTINCT FROM OLD.party_id
     OR NEW.role IS DISTINCT FROM OLD.role
     OR NEW.valid_from IS DISTINCT FROM OLD.valid_from
     OR NEW.source IS DISTINCT FROM OLD.source THEN
    RAISE EXCEPTION 'COMPANY_ROLE_APPEND_ONLY: only the end date, registration date and details of a role change'
      USING ERRCODE = 'check_violation';
  END IF;
  IF OLD.details ? 'ended_by_decision_id'
     AND (NEW.details -> 'ended_by_decision_id') IS DISTINCT FROM (OLD.details -> 'ended_by_decision_id') THEN
    RAISE EXCEPTION 'COMPANY_ROLE_APPEND_ONLY: the decision that ended a role stays on it'
      USING ERRCODE = 'check_violation';
  END IF;
  IF OLD.valid_to IS NOT NULL AND NEW.valid_to IS DISTINCT FROM OLD.valid_to THEN
    RAISE EXCEPTION 'COMPANY_ROLE_ALREADY_ENDED: the role has already ended'
      USING ERRCODE = 'check_violation';
  END IF;
  RETURN NEW;
END;
$function$;
CREATE OR REPLACE FUNCTION public.company_settings_peppol_gln_service_only()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO 'public'
AS $function$
DECLARE
  v_before text := CASE WHEN TG_OP = 'UPDATE' THEN OLD.peppol_gln ELSE NULL END;
BEGIN
  IF NEW.peppol_gln IS NOT DISTINCT FROM v_before THEN
    RETURN NEW;
  END IF;
  IF auth.uid() IS NULL
     AND (
       COALESCE(auth.role(), '') = 'service_role'
       OR (auth.role() IS NULL AND session_user <> 'authenticator')
     ) THEN
    RETURN NEW;
  END IF;
  RAISE EXCEPTION 'peppol_gln is set by NoNox support once it has checked that the GLN is the firm''s'
    USING ERRCODE = '42501';
END;
$function$;
CREATE OR REPLACE FUNCTION public.company_signatory_rules_guard()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO 'public'
AS $function$
BEGIN
  IF TG_OP = 'DELETE' THEN
    IF pg_trigger_depth() > 1 OR current_setting('nonox.allow_delete', true) = 'true' THEN
      RETURN OLD;
    END IF;
    RAISE EXCEPTION 'COMPANY_ROLE_APPEND_ONLY: a signatory rule is end-dated, never deleted'
      USING ERRCODE = 'check_violation';
  END IF;
  IF NEW.company_id IS DISTINCT FROM OLD.company_id
     OR NEW.rule_text IS DISTINCT FROM OLD.rule_text
     OR NEW.valid_from IS DISTINCT FROM OLD.valid_from
     OR NEW.source IS DISTINCT FROM OLD.source
     OR NEW.decision_id IS DISTINCT FROM OLD.decision_id
     OR NEW.created_by IS DISTINCT FROM OLD.created_by
     OR NEW.created_at IS DISTINCT FROM OLD.created_at THEN
    RAISE EXCEPTION 'COMPANY_ROLE_APPEND_ONLY: only the end date and registration date of a signatory rule change'
      USING ERRCODE = 'check_violation';
  END IF;
  IF OLD.valid_to IS NOT NULL AND NEW.valid_to IS DISTINCT FROM OLD.valid_to THEN
    RAISE EXCEPTION 'COMPANY_ROLE_ALREADY_ENDED: the signatory rule has already ended'
      USING ERRCODE = 'check_violation';
  END IF;
  RETURN NEW;
END;
$function$;
CREATE OR REPLACE FUNCTION public.complete_sie_import_job(p_company_id uuid, p_import_id uuid, p_worker_id uuid, p_attempt integer, p_result jsonb, p_documentation jsonb)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE v_job public.sie_imports; v_opening uuid; v_opening_count integer; v_manifest jsonb;
  v_adjustment_ordinal integer; v_old uuid[]; v_new uuid[]; v_moved jsonb;
  v_invoices integer; v_registrations integer; v_payments integer;
  v_replaced public.sie_imports; v_actor_type text; v_actor_label text;
BEGIN
  v_job := public.lock_sie_execution(p_company_id, p_import_id, p_worker_id, p_attempt);
  IF v_job.job_phase <> 'finalize' OR v_job.chunks_done <> v_job.chunks_total OR EXISTS (
    SELECT 1 FROM public.sie_import_chunks WHERE import_id = p_import_id AND phase IN ('vouchers','finalize') AND state <> 'completed'
  ) THEN RAISE EXCEPTION 'SIE import has unfinished work' USING ERRCODE = '55000'; END IF;
  IF p_result->>'success' IS DISTINCT FROM 'true' OR p_documentation IS NULL OR v_job.file_storage_path IS NULL THEN
    RAISE EXCEPTION 'SIE import archive or result missing' USING ERRCODE = '55000';
  END IF;
  SELECT count(*), (array_agg(id))[1] INTO v_opening_count,v_opening FROM public.journal_entries
    WHERE import_batch_id = p_import_id AND source_type = 'opening_balance' AND status = 'posted';
  IF v_opening_count > 1 THEN RAISE EXCEPTION 'SIE has multiple opening balance entries'; END IF;
  IF v_opening IS NOT NULL THEN
    UPDATE public.fiscal_periods SET opening_balance_entry_id = v_opening,opening_balances_set = true
      WHERE id = v_job.fiscal_period_id AND (opening_balance_entry_id IS NULL OR opening_balance_entry_id = v_opening);
    IF NOT FOUND THEN RAISE EXCEPTION 'SIE opening balance was changed concurrently'; END IF;
  END IF;
  -- A replacement takes over the invoice links its predecessor's undo kept
  -- for it (20261119020000): each moves from the reversed copy to this
  -- import's copy of the same verifikat (see the header). Before the job
  -- reads completed, since the manifest that records it is sealed then.
  IF v_job.supersedes_import_id IS NOT NULL THEN
    -- WHO the audit rows of the moves name: the actor that asked for the
    -- replacement, as the predecessor's undo recorded it, set the way
    -- undo_sie_import_chunk sets it. Put back after the moves.
    SELECT * INTO v_replaced FROM public.sie_imports
      WHERE id = v_job.supersedes_import_id AND company_id = p_company_id;
    v_actor_type := current_setting('nonox.actor_type', true);
    v_actor_label := current_setting('nonox.actor_label', true);
    PERFORM set_config('nonox.actor_type', coalesce(v_replaced.undo_actor_type, ''), true);
    PERFORM set_config('nonox.actor_label', CASE WHEN v_replaced.undo_actor_type IS NULL THEN ''
      ELSE coalesce(v_replaced.undo_actor_label, '') END, true);
    BEGIN
      SELECT coalesce(array_agg(o.id ORDER BY o.id), '{}'), coalesce(array_agg(n.id ORDER BY o.id), '{}')
        INTO v_old, v_new
        FROM public.journal_entries o
        JOIN public.journal_entries n
          ON n.company_id = p_company_id AND n.import_batch_id = p_import_id
         AND n.source_type = 'import' AND n.status = 'posted'
         AND n.fiscal_period_id = o.fiscal_period_id
         AND n.source_voucher_series = o.source_voucher_series
         AND n.source_voucher_number = o.source_voucher_number
         AND n.entry_date = o.entry_date
        WHERE o.company_id = p_company_id AND o.import_batch_id = v_job.supersedes_import_id
          AND o.source_type = 'import' AND o.status = 'reversed'
          -- Named by an invoice: the only copies with a link to hand over.
          AND (EXISTS (SELECT 1 FROM public.invoices i WHERE i.journal_entry_id = o.id)
            OR EXISTS (SELECT 1 FROM public.supplier_invoices s WHERE s.registration_journal_entry_id = o.id)
            OR EXISTS (SELECT 1 FROM public.supplier_invoices s WHERE s.payment_journal_entry_id = o.id))
          -- A payment row stays on the reversed copy, and the links with it.
          AND NOT EXISTS (SELECT 1 FROM public.invoice_payments p WHERE p.journal_entry_id = o.id)
          AND NOT EXISTS (SELECT 1 FROM public.supplier_invoice_payments p WHERE p.journal_entry_id = o.id)
          -- Nothing names the new copy yet.
          AND NOT EXISTS (SELECT 1 FROM public.invoices i WHERE i.journal_entry_id = n.id)
          AND NOT EXISTS (SELECT 1 FROM public.supplier_invoices s WHERE s.registration_journal_entry_id = n.id)
          AND NOT EXISTS (SELECT 1 FROM public.supplier_invoices s WHERE s.payment_journal_entry_id = n.id)
          AND NOT EXISTS (SELECT 1 FROM public.invoice_payments p WHERE p.journal_entry_id = n.id)
          AND NOT EXISTS (SELECT 1 FROM public.supplier_invoice_payments p WHERE p.journal_entry_id = n.id)
          -- The new file books this verifikat as the old one did.
          AND NOT EXISTS (
            (SELECT l.account_number, l.debit_amount, l.credit_amount
               FROM public.journal_entry_lines l WHERE l.journal_entry_id = o.id
             EXCEPT ALL
             SELECT l.account_number, l.debit_amount, l.credit_amount
               FROM public.journal_entry_lines l WHERE l.journal_entry_id = n.id)
            UNION ALL
            (SELECT l.account_number, l.debit_amount, l.credit_amount
               FROM public.journal_entry_lines l WHERE l.journal_entry_id = n.id
             EXCEPT ALL
             SELECT l.account_number, l.debit_amount, l.credit_amount
               FROM public.journal_entry_lines l WHERE l.journal_entry_id = o.id));
      UPDATE public.invoices i SET journal_entry_id = c.new_id
        FROM unnest(v_old, v_new) AS c(old_id, new_id)
        WHERE i.company_id = p_company_id AND i.journal_entry_id = c.old_id;
      GET DIAGNOSTICS v_invoices = ROW_COUNT;
      UPDATE public.supplier_invoices s SET registration_journal_entry_id = c.new_id
        FROM unnest(v_old, v_new) AS c(old_id, new_id)
        WHERE s.company_id = p_company_id AND s.registration_journal_entry_id = c.old_id;
      GET DIAGNOSTICS v_registrations = ROW_COUNT;
      UPDATE public.supplier_invoices s SET payment_journal_entry_id = c.new_id
        FROM unnest(v_old, v_new) AS c(old_id, new_id)
        WHERE s.company_id = p_company_id AND s.payment_journal_entry_id = c.old_id;
      GET DIAGNOSTICS v_payments = ROW_COUNT;
      v_moved := jsonb_build_object('invoices', v_invoices, 'supplierRegistrations', v_registrations,
        'supplierPayments', v_payments);
    EXCEPTION WHEN OTHERS THEN
      -- The import completes either way, every link where it was. The code
      -- only: a constraint message can carry row data.
      v_moved := jsonb_build_object('error', SQLSTATE);
      RAISE WARNING 'complete_sie_import_job: replacement % kept its invoice links on the replaced import (SQLSTATE %)',
        p_import_id, SQLSTATE;
    END;
    PERFORM set_config('nonox.actor_type', coalesce(v_actor_type, ''), true);
    PERFORM set_config('nonox.actor_label', coalesce(v_actor_label, ''), true);
  END IF;
  v_adjustment_ordinal := CASE WHEN v_job.manifest #>> '{finalOrdinals,adjustment}' ~ '^[0-9]{1,9}$'
    THEN (v_job.manifest #>> '{finalOrdinals,adjustment}')::integer ELSE 50001 END;
  SELECT v_job.manifest || jsonb_build_object('chunks',coalesce(jsonb_agg(jsonb_build_object(
      'phase',phase,'number',chunk_no,'hash',payload_hash) ORDER BY phase,chunk_no),'[]'::jsonb),
      'openingBalanceEntryId',v_opening,'adjustmentEntryId',(SELECT id FROM public.journal_entries
        WHERE import_batch_id = p_import_id AND source_ordinal = v_adjustment_ordinal))
      || CASE WHEN v_moved IS NULL THEN '{}'::jsonb ELSE jsonb_build_object('invoiceLinksMoved',v_moved) END
    INTO v_manifest
    FROM public.sie_import_chunks WHERE import_id = p_import_id AND phase IN ('vouchers','finalize');
  UPDATE public.sie_imports SET job_state = 'completed', status = 'completed',
    manifest = v_manifest,opening_balance_entry_id = v_opening,
    job_result = p_result, migration_documentation = p_documentation, imported_at = clock_timestamp(),
    worker_id = NULL, lease_until = NULL, error_message = NULL
    WHERE id = p_import_id;
  UPDATE public.fiscal_periods SET import_hold = NULL WHERE id = v_job.fiscal_period_id AND import_hold = p_import_id;
  UPDATE public.sie_import_chunks SET payload = NULL WHERE import_id = p_import_id AND
    (phase IN ('vouchers','finalize') OR (phase = 'prepare' AND chunk_no > 100000 AND chunk_no < 200000));
END;
$function$;
CREATE OR REPLACE FUNCTION public.corporate_decisions_guard()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO 'public'
AS $function$
DECLARE
  v_meeting_id uuid;
  v_company uuid;
  v_status text;
  v_signing uuid;
BEGIN
  IF pg_trigger_depth() > 1 OR current_setting('nonox.allow_delete', true) = 'true' THEN
    IF TG_OP = 'DELETE' THEN
      RETURN OLD;
    END IF;
    RETURN NEW;
  END IF;

  IF TG_OP = 'DELETE' THEN
    v_meeting_id := OLD.meeting_id;
  ELSE
    v_meeting_id := NEW.meeting_id;
  END IF;
  SELECT company_id, status, signing_request_id INTO v_company, v_status, v_signing
    FROM public.corporate_meetings WHERE id = v_meeting_id;
  IF TG_OP <> 'DELETE' THEN
    IF v_company IS DISTINCT FROM NEW.company_id THEN
      RAISE EXCEPTION 'CORPORATE_MEETING_NOT_FOUND: the decision belongs to a meeting of another company' USING ERRCODE = '42501';
    END IF;
  END IF;
  IF v_status = 'signed' OR v_signing IS NOT NULL THEN
    RAISE EXCEPTION 'CORPORATE_MEETING_LOCKED: the decisions of signed minutes never change' USING ERRCODE = '55000';
  END IF;
  IF TG_OP = 'UPDATE' THEN
    IF NEW.meeting_id <> OLD.meeting_id OR NEW.company_id <> OLD.company_id
       OR NEW.created_by IS DISTINCT FROM OLD.created_by OR NEW.created_at <> OLD.created_at THEN
      RAISE EXCEPTION 'CORPORATE_MEETING_LOCKED: a decision stays on its meeting' USING ERRCODE = '55000';
    END IF;
  END IF;
  IF TG_OP = 'DELETE' THEN
    RETURN OLD;
  END IF;
  RETURN NEW;
END;
$function$;
CREATE OR REPLACE FUNCTION public.corporate_meetings_guard()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO 'public'
AS $function$
BEGIN
  IF pg_trigger_depth() > 1 OR current_setting('nonox.allow_delete', true) = 'true' THEN
    IF TG_OP = 'DELETE' THEN
      RETURN OLD;
    END IF;
    RETURN NEW;
  END IF;

  IF TG_OP = 'INSERT' THEN
    IF NEW.status <> 'draft' OR NEW.sequence_number IS NOT NULL OR NEW.signing_request_id IS NOT NULL
       OR NEW.signed_document_id IS NOT NULL THEN
      RAISE EXCEPTION 'CORPORATE_MEETING_LOCKED: a meeting starts as an unnumbered draft' USING ERRCODE = '55000';
    END IF;
    RETURN NEW;
  END IF;

  IF TG_OP = 'DELETE' THEN
    IF OLD.status <> 'draft' THEN
      RAISE EXCEPTION 'CORPORATE_MEETING_LOCKED: held or signed minutes are kept' USING ERRCODE = '55000';
    END IF;
    RETURN OLD;
  END IF;

  IF NEW.company_id <> OLD.company_id OR NEW.organ <> OLD.organ
     OR NEW.created_by IS DISTINCT FROM OLD.created_by OR NEW.created_at <> OLD.created_at THEN
    RAISE EXCEPTION 'CORPORATE_MEETING_LOCKED: the company and body of a meeting never change' USING ERRCODE = '55000';
  END IF;

  -- Signed: the minutes are the record. Only a signed copy still being
  -- sealed is filled in, once.
  IF OLD.status = 'signed' THEN
    IF ROW(NEW.kind, NEW.sequence_number, NEW.meeting_date, NEW.meeting_time, NEW.place, NEW.is_digital,
           NEW.chair_party_id, NEW.secretary_party_id, NEW.adjuster_party_ids, NEW.kallelse_date,
           NEW.kallelse_method, NEW.fiscal_period_id, NEW.voting_list, NEW.attendees, NEW.notes, NEW.status,
           NEW.held_at, NEW.signed_at, NEW.signature_names, NEW.minutes_document_id, NEW.signing_request_id)
       IS DISTINCT FROM
       ROW(OLD.kind, OLD.sequence_number, OLD.meeting_date, OLD.meeting_time, OLD.place, OLD.is_digital,
           OLD.chair_party_id, OLD.secretary_party_id, OLD.adjuster_party_ids, OLD.kallelse_date,
           OLD.kallelse_method, OLD.fiscal_period_id, OLD.voting_list, OLD.attendees, OLD.notes, OLD.status,
           OLD.held_at, OLD.signed_at, OLD.signature_names, OLD.minutes_document_id, OLD.signing_request_id)
       OR (OLD.signed_document_id IS NOT NULL AND NEW.signed_document_id IS DISTINCT FROM OLD.signed_document_id) THEN
      RAISE EXCEPTION 'CORPORATE_MEETING_LOCKED: signed minutes never change' USING ERRCODE = '55000';
    END IF;
    RETURN NEW;
  END IF;

  IF NEW.sequence_number IS DISTINCT FROM OLD.sequence_number THEN
    RAISE EXCEPTION 'CORPORATE_MEETING_LOCKED: the minutes number is given when the meeting is held' USING ERRCODE = '55000';
  END IF;

  -- Out for BankID signing: the content is what the signers see.
  IF OLD.signing_request_id IS NOT NULL THEN
    IF ROW(NEW.kind, NEW.meeting_date, NEW.meeting_time, NEW.place, NEW.is_digital, NEW.chair_party_id,
           NEW.secretary_party_id, NEW.adjuster_party_ids, NEW.kallelse_date, NEW.kallelse_method,
           NEW.fiscal_period_id, NEW.voting_list, NEW.attendees, NEW.notes, NEW.held_at, NEW.minutes_document_id)
       IS DISTINCT FROM
       ROW(OLD.kind, OLD.meeting_date, OLD.meeting_time, OLD.place, OLD.is_digital, OLD.chair_party_id,
           OLD.secretary_party_id, OLD.adjuster_party_ids, OLD.kallelse_date, OLD.kallelse_method,
           OLD.fiscal_period_id, OLD.voting_list, OLD.attendees, OLD.notes, OLD.held_at, OLD.minutes_document_id)
       OR NOT (
         (NEW.status = 'signed' AND NEW.signing_request_id IS NOT DISTINCT FROM OLD.signing_request_id)
         OR (NEW.status = OLD.status AND NEW.signing_request_id IS NULL)
       ) THEN
      RAISE EXCEPTION 'CORPORATE_MEETING_LOCKED: the minutes are out for signing' USING ERRCODE = '55000';
    END IF;
    RETURN NEW;
  END IF;

  IF NEW.status = 'draft' AND OLD.status <> 'draft' THEN
    RAISE EXCEPTION 'CORPORATE_MEETING_LOCKED: a held meeting does not go back to draft' USING ERRCODE = '55000';
  END IF;
  IF NEW.status = 'signed' AND OLD.status <> 'held' THEN
    RAISE EXCEPTION 'CORPORATE_MEETING_NOT_HELD: a meeting is held before its minutes are signed' USING ERRCODE = '55000';
  END IF;
  IF NEW.signing_request_id IS NOT NULL AND NEW.status <> 'held' THEN
    RAISE EXCEPTION 'CORPORATE_MEETING_NOT_HELD: only the minutes of a held meeting go out for signing' USING ERRCODE = '55000';
  END IF;

  -- Held: a board meeting takes the company's next minutes number.
  IF OLD.status = 'draft' AND NEW.status = 'held' AND NEW.organ = 'styrelse' THEN
    PERFORM pg_advisory_xact_lock(hashtextextended('corporate_meetings_number:' || NEW.company_id::text, 0));
    SELECT coalesce(max(m.sequence_number), 0) + 1
      INTO NEW.sequence_number
      FROM public.corporate_meetings m
     WHERE m.company_id = NEW.company_id
       AND m.organ = 'styrelse';
  END IF;
  RETURN NEW;
END;
$function$;
CREATE OR REPLACE FUNCTION public.correct_company_entity_type(p_company_id uuid, p_entity_type text, p_accounting_framework text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_actor            uuid := auth.uid();
  v_role             text;
  v_company          public.companies%ROWTYPE;
  v_entry_count      integer;
  v_invoice_count    integer;
  v_supplier_count   integer;
  v_custom_accounts  integer;
  v_configured_refs  integer;
  v_removed_accounts integer;
  v_entries_after    integer;
BEGIN
  IF v_actor IS NULL THEN
    RETURN jsonb_build_object('ok', false, 'code', 'ENTITY_TYPE_CHANGE_FORBIDDEN');
  END IF;

  IF p_entity_type IS NULL OR NOT (p_entity_type = ANY (public.supported_entity_types())) THEN
    RETURN jsonb_build_object('ok', false, 'code', 'ENTITY_TYPE_CHANGE_UNSUPPORTED');
  END IF;

  SELECT role INTO v_role
  FROM public.company_members
  WHERE company_id = p_company_id
    AND user_id = v_actor;

  IF NOT FOUND THEN
    RETURN jsonb_build_object('ok', false, 'code', 'ENTITY_TYPE_CHANGE_NOT_FOUND');
  END IF;

  IF v_role <> 'owner' THEN
    RETURN jsonb_build_object('ok', false, 'code', 'ENTITY_TYPE_CHANGE_FORBIDDEN');
  END IF;

  SELECT * INTO v_company
  FROM public.companies
  WHERE id = p_company_id
  FOR UPDATE;

  IF NOT FOUND OR v_company.archived_at IS NOT NULL THEN
    RETURN jsonb_build_object('ok', false, 'code', 'ENTITY_TYPE_CHANGE_NOT_FOUND');
  END IF;

  IF v_company.entity_type = p_entity_type THEN
    IF p_accounting_framework IS NOT NULL THEN
      UPDATE public.companies
      SET accounting_framework = p_accounting_framework
      WHERE id = p_company_id;
    END IF;
    RETURN jsonb_build_object('ok', true, 'changed', false, 'entity_type', p_entity_type);
  END IF;

  -- Serialise corrections of the same company and prove the books are
  -- empty. A single verifikat of any status makes the company ineligible.
  PERFORM pg_advisory_xact_lock(hashtextextended('correct_company_entity_type:' || p_company_id::text, 0));
  PERFORM 1 FROM public.chart_of_accounts WHERE company_id = p_company_id FOR UPDATE;

  SELECT count(*) INTO v_entry_count FROM public.journal_entries WHERE company_id = p_company_id;
  SELECT count(*) INTO v_invoice_count FROM public.invoices WHERE company_id = p_company_id;
  SELECT count(*) INTO v_supplier_count FROM public.supplier_invoices WHERE company_id = p_company_id;
  IF v_entry_count > 0 OR v_invoice_count > 0 OR v_supplier_count > 0 THEN
    RETURN jsonb_build_object(
      'ok', false,
      'code', 'ENTITY_TYPE_CHANGE_BOOKS_NOT_EMPTY',
      'journal_entries', v_entry_count,
      'invoices', v_invoice_count,
      'supplier_invoices', v_supplier_count
    );
  END IF;

  SELECT count(*) INTO v_custom_accounts
  FROM public.chart_of_accounts
  WHERE company_id = p_company_id
    AND is_system_account IS DISTINCT FROM true;
  IF v_custom_accounts > 0 THEN
    RETURN jsonb_build_object(
      'ok', false,
      'code', 'ENTITY_TYPE_CHANGE_CUSTOM_ACCOUNTS',
      'custom_accounts', v_custom_accounts
    );
  END IF;

  SELECT
    (SELECT count(*) FROM public.mapping_rules WHERE company_id = p_company_id)
    + (SELECT count(*) FROM public.account_dimension_rules WHERE company_id = p_company_id)
    + (SELECT count(*) FROM public.categorization_templates WHERE company_id = p_company_id)
    -- Budget amounts name accounts of the chart this replaces (nonox#134).
    + (SELECT count(*) FROM public.budget_lines WHERE company_id = p_company_id)
  INTO v_configured_refs;
  IF v_configured_refs > 0 THEN
    RETURN jsonb_build_object(
      'ok', false,
      'code', 'ENTITY_TYPE_CHANGE_CONFIGURED_ACCOUNTS',
      'configured_references', v_configured_refs
    );
  END IF;

  DELETE FROM public.chart_of_accounts WHERE company_id = p_company_id;
  GET DIAGNOSTICS v_removed_accounts = ROW_COUNT;

  -- Second look after the delete: a verifikat committed since the first
  -- count would reference accounts that no longer exist.
  SELECT count(*) INTO v_entries_after FROM public.journal_entries WHERE company_id = p_company_id;
  IF v_entries_after > 0 THEN
    RAISE EXCEPTION 'correct_company_entity_type: a journal entry was posted during the correction'
      USING ERRCODE = '40001';
  END IF;

  UPDATE public.companies
  SET entity_type = p_entity_type,
      accounting_framework = COALESCE(p_accounting_framework, accounting_framework)
  WHERE id = p_company_id;

  UPDATE public.company_settings
  SET entity_type = p_entity_type
  WHERE company_id = p_company_id;

  PERFORM public.seed_chart_of_accounts(p_company_id, p_entity_type);

  INSERT INTO public.audit_log (
    user_id,
    company_id,
    action,
    table_name,
    record_id,
    actor_id,
    old_state,
    new_state,
    description
  ) VALUES (
    v_actor,
    p_company_id,
    'UPDATE',
    'companies',
    p_company_id,
    v_actor,
    jsonb_build_object(
      'entity_type', v_company.entity_type,
      'accounting_framework', v_company.accounting_framework
    ),
    jsonb_build_object(
      'entity_type', p_entity_type,
      'accounting_framework', COALESCE(p_accounting_framework, v_company.accounting_framework),
      'replaced_system_accounts', v_removed_accounts
    ),
    'Legal form corrected by the owner while the books were empty; seeded chart replaced'
  );

  RETURN jsonb_build_object(
    'ok', true,
    'changed', true,
    'entity_type', p_entity_type,
    'previous_entity_type', v_company.entity_type,
    'replaced_system_accounts', v_removed_accounts
  );
END;
$function$;
CREATE OR REPLACE FUNCTION public.correct_entry_lines_inline(p_company_id uuid, p_entry_id uuid, p_strike_line_ids uuid[], p_new_lines jsonb DEFAULT '[]'::jsonb, p_user_id uuid DEFAULT NULL::uuid, p_actor_type text DEFAULT NULL::text, p_actor_label text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_jwt_role     text := coalesce(nullif(current_setting('request.jwt.claims', true), '')::jsonb ->> 'role', '');
  v_actor        uuid := COALESCE(p_user_id, auth.uid());
  v_caller_role  text;
  v_entry        record;
  v_is_closed    boolean;
  v_locked_at    timestamptz;
  v_lock_date    date;
  v_strike_ids   uuid[] := ARRAY(SELECT DISTINCT unnest(COALESCE(p_strike_line_ids, '{}'::uuid[])));
  v_strike_count int := COALESCE(array_length(v_strike_ids, 1), 0);
  v_owned_count  int;
  v_line         jsonb;
  v_acc          text;
  v_debit        numeric;
  v_credit       numeric;
  v_currency     text;
  v_aic          numeric;
  v_rate         numeric;
  v_new_count    int := 0;
  v_new_debit    numeric := 0;
  v_new_credit   numeric := 0;
  v_rem_debit    numeric;
  v_rem_credit   numeric;
  v_rem_count    int;
  v_struck_json  jsonb;
  v_struck_keys  text[];
  v_added_keys   text[];
  v_sort         int;
  v_added_ids    uuid[] := '{}';
  v_added_json   jsonb;
  v_new_id       uuid;
  v_log_id       uuid;
  v_fin_debit    numeric;
  v_fin_credit   numeric;
  v_fin_count    int;
  v_bank_linked     boolean;
  v_bank_origin_unlinked boolean;
  v_invoice_linked  boolean;
  v_supplier_linked boolean;
  v_delta        numeric;
  v_anchor       numeric;
  v_post_net     numeric;
  v_is_ob        boolean := false;
  v_linked_ob    uuid;
  v_salary_run_id uuid;
BEGIN
  IF v_jwt_role IN ('anon', 'authenticated') THEN
    IF NOT public.caller_is_company_member(p_company_id) THEN
      RAISE EXCEPTION 'unauthorized: caller is not a member of company %', p_company_id
        USING ERRCODE = '42501';
    END IF;
    -- A JWT caller can never act as someone else: p_user_id is only for
    -- service-role paths, which authenticate the user application-side.
    v_actor := auth.uid();
  END IF;

  SELECT cm.role INTO v_caller_role
  FROM company_members cm
  WHERE cm.company_id = p_company_id AND cm.user_id = v_actor;

  IF v_caller_role IS NULL OR v_caller_role NOT IN ('owner', 'admin', 'member') THEN
    RAISE EXCEPTION 'Endast användare med skrivbehörighet kan rätta verifikat.';
  END IF;

  IF p_new_lines IS NULL OR jsonb_typeof(p_new_lines) <> 'array' THEN
    RAISE EXCEPTION 'Nya rader måste vara en lista.';
  END IF;

  IF v_strike_count = 0 AND jsonb_array_length(p_new_lines) = 0 THEN
    RAISE EXCEPTION 'Rättelsen måste stryka eller lägga till minst en rad.';
  END IF;

  IF jsonb_array_length(p_new_lines) > 100 THEN
    RAISE EXCEPTION 'Högst 100 nya rader per rättelse.';
  END IF;

  PERFORM public.lock_cash_account_company(p_company_id);

  SELECT je.id, je.status, je.entry_date, je.source_type,
         je.fiscal_period_id, je.company_id AS entry_company_id
    INTO v_entry
    FROM public.journal_entries je
   WHERE je.id = p_entry_id
     FOR UPDATE OF je;

  IF NOT FOUND OR v_entry.entry_company_id <> p_company_id THEN
    RAISE EXCEPTION 'Verifikationen hittades inte.';
  END IF;

  IF v_entry.status <> 'posted' THEN
    RAISE EXCEPTION 'Endast bokförda verifikat kan rättas (utkast redigeras direkt).';
  END IF;

  -- A storno moved out of a locked year leaves its original 'posted': its
  -- lines stay as the storno reverses them, also once that year is unlocked
  -- or reopened. The application refuses the same
  -- (journal-entry-corrections.ts, stornoedRefusal).
  IF EXISTS (
    SELECT 1 FROM public.journal_entries s
     WHERE s.company_id = p_company_id
       AND s.reverses_id = p_entry_id
       AND s.status = 'posted'
  ) THEN
    RAISE EXCEPTION 'Verifikationen är redan rättad med storno i en senare period. Rätta det rättade verifikatet i stället.';
  END IF;

  -- Structural entry types keep their dedicated flows: a storno mirrors its
  -- original, year-end vouchers feed dispositions/idempotency checks. An IB
  -- (source_type 'opening_balance') IS allowed since 20260831150000: the
  -- entry id (and thus fiscal_periods.opening_balance_entry_id) never
  -- changes, and the IB-specific guards below apply.
  IF v_entry.source_type IN ('storno', 'year_end', 'vat_settlement') THEN
    RAISE EXCEPTION 'Den här verifikationstypen kan inte rättas radvis: använd dess egen rättelsefunktion.';
  END IF;

  v_is_ob := v_entry.source_type = 'opening_balance';

  SELECT fp.is_closed, fp.locked_at, fp.opening_balance_entry_id
    INTO v_is_closed, v_locked_at, v_linked_ob
    FROM public.fiscal_periods fp
   WHERE fp.id = v_entry.fiscal_period_id;

  IF v_is_closed OR v_locked_at IS NOT NULL THEN
    RAISE EXCEPTION 'Perioden är stängd eller låst: använd rättelseverifikat (storno).';
  END IF;

  SELECT cs.bookkeeping_locked_through INTO v_lock_date
    FROM public.company_settings cs
   WHERE cs.company_id = p_company_id;

  IF v_lock_date IS NOT NULL AND v_entry.entry_date <= v_lock_date THEN
    RAISE EXCEPTION 'Bokföringen är låst t.o.m. %: använd rättelseverifikat (storno).', v_lock_date;
  END IF;

  -- A verifikat of a booked salary run is corrected with Korrigera
  -- lönekörning while that flow can act: the run's pointers do not follow a
  -- rättelse. The run is the one the verifikat's source_id names in this
  -- company, booked, with one of its four pointers on the verifikat. The flow
  -- reverses each posted verifikat of the run on its own date, so one on
  -- another date in a closed or locked period, or on or before the company
  -- lock date, stops it, and the rättelse goes through. This verifikat's own
  -- period passed the checks above. The application refuses the same
  -- (own-correction-flow.ts, refuseSalaryRun).
  IF v_entry.source_type = 'salary_payment' THEN
    SELECT sr.id INTO v_salary_run_id
      FROM public.journal_entries je
      JOIN public.salary_runs sr
        ON sr.company_id = p_company_id
       AND sr.id = je.source_id
     WHERE je.id = p_entry_id
       AND sr.status = 'booked'
       AND p_entry_id IN (sr.salary_entry_id, sr.avgifter_entry_id, sr.vacation_entry_id, sr.pension_entry_id)
       AND NOT EXISTS (
         SELECT 1
           FROM public.journal_entries o
           LEFT JOIN public.fiscal_periods ofp ON ofp.id = o.fiscal_period_id
          WHERE o.company_id = p_company_id
            AND o.id IN (sr.salary_entry_id, sr.avgifter_entry_id, sr.vacation_entry_id, sr.pension_entry_id)
            AND o.status = 'posted'
            AND o.entry_date <> v_entry.entry_date
            AND (ofp.is_closed
                 OR ofp.locked_at IS NOT NULL
                 OR (v_lock_date IS NOT NULL AND o.entry_date <= v_lock_date))
       );

    IF v_salary_run_id IS NOT NULL THEN
      RAISE EXCEPTION 'Verifikatet hör till en bokförd lönekörning och rättas med Korrigera lönekörning på lönekörningen.'
        USING ERRCODE = 'P0001',
              HINT = 'salary_run_correction_own_flow',
              DETAIL = v_salary_run_id::text;
    END IF;
  END IF;

  -- Half of a month end's currency revaluation pair is undone only whole: a
  -- storno of the half on its own date, then the month end revalued again,
  -- which stornoes the other half and books a new pair. Its lines change no
  -- other way: the revaluation and its återföring turn each other back
  -- across the month end (is_month_end_revaluation_half). The application
  -- refuses the same (journal-entry-corrections.ts, monthEndPairRefusal;
  -- storno-service.ts, refuseMonthEndRevaluationHalf).
  IF public.is_month_end_revaluation_half(p_entry_id) THEN
    RAISE EXCEPTION 'Valutaomvärderingen per månadsskifte och dess återföring rättas inte var för sig. Makulera verifikatet på sitt eget datum och omvärdera per månadsskiftet igen.'
      USING ERRCODE = 'P0001',
            HINT = 'fx_monthly_revaluation_pair',
            DETAIL = p_entry_id::text;
  END IF;

  -- The verifikat a K3 transition was booked with (k3_transitions names it
  -- once commit_k3_transition has posted it) keeps the lines
  -- commit_k3_transition checked and booked: balance sheet lines against
  -- the equity account (K3 35.11) with the deferred tax change the
  -- transition records. It is corrected by a storno, which opens the
  -- transition again, and the transition is booked again with a new
  -- verifikat (see the file header).
  IF EXISTS (
    SELECT 1
      FROM public.k3_transitions t
     WHERE t.company_id = p_company_id
       AND t.journal_entry_id = p_entry_id
  ) THEN
    RAISE EXCEPTION 'JOURNAL_RATTELSE_K3_TRANSITION_LINES'
      USING ERRCODE = 'PT409',
            HINT = 'The transition voucher keeps its lines: reverse it (storno), and the transition opens again and is booked again.',
            DETAIL = p_entry_id::text;
  END IF;

  IF v_is_ob THEN
    -- Guard 1: only the period's CURRENT linked IB is a rättelse target.
    IF v_linked_ob IS DISTINCT FROM p_entry_id THEN
      RAISE EXCEPTION 'Verifikationen är inte periodens aktuella ingående balans.';
    END IF;

    -- Guard 2: a posted bokslut on the period must be unwound first, same
    -- rule as the storno-based IB correction flow.
    IF EXISTS (
      SELECT 1 FROM public.journal_entries je2
       WHERE je2.company_id = p_company_id
         AND je2.fiscal_period_id = v_entry.fiscal_period_id
         AND je2.source_type = 'year_end'
         AND je2.status = 'posted'
    ) THEN
      RAISE EXCEPTION 'Perioden har ett bokslut. Återför bokslutet innan ingående balanser kan rättas.';
    END IF;
  END IF;

  -- Every struck id must be a line of THIS entry.
  SELECT count(*) INTO v_owned_count
    FROM public.journal_entry_lines jel
   WHERE jel.journal_entry_id = p_entry_id
     AND jel.id = ANY (v_strike_ids);

  IF v_owned_count <> v_strike_count THEN
    RAISE EXCEPTION 'En eller flera rader som ska strykas hör inte till verifikationen.';
  END IF;

  -- A struck line in a foreign currency is replaced by lines that state their
  -- own: every added line names its currency (a foreign code with its amount
  -- in the currency and rate, or SEK), so no added line drops to kronor
  -- because its caller left the currency out.
  IF EXISTS (
    SELECT 1 FROM public.journal_entry_lines jel
     WHERE jel.journal_entry_id = p_entry_id
       AND jel.id = ANY (v_strike_ids)
       AND NULLIF(upper(btrim(jel.currency)), '') <> 'SEK'
  ) AND EXISTS (
    SELECT 1 FROM jsonb_array_elements(p_new_lines) AS l
     WHERE NULLIF(btrim(COALESCE(l ->> 'currency', '')), '') IS NULL
  ) THEN
    RAISE EXCEPTION 'Rättelsen stryker en rad i utländsk valuta. Ange valuta på varje ny rad (valutakod med belopp i valutan och kurs, eller SEK för en rad i kronor), eller använd rättelseverifikat (storno).';
  END IF;

  -- A struck line with a line-level underlag link would sever the document
  -- coupling (document_attachments.journal_entry_line_id is ON DELETE
  -- RESTRICT, so the DELETE would fail anyway: this gives a clear message).
  IF EXISTS (
    SELECT 1 FROM public.document_attachments da
     WHERE da.journal_entry_line_id = ANY (v_strike_ids)
  ) THEN
    RAISE EXCEPTION 'En rad som ska strykas har ett kopplat underlag: använd rättelseverifikat (storno).';
  END IF;

  -- Validate the replacement lines. A line in a foreign currency carries its
  -- code, its amount in the currency and its rate; the debit and credit stay
  -- kronor, as on every journal line.
  FOR v_line IN SELECT * FROM jsonb_array_elements(p_new_lines)
  LOOP
    v_acc    := btrim(COALESCE(v_line ->> 'account_number', ''));
    v_debit  := round(COALESCE((v_line ->> 'debit_amount')::numeric, 0), 2);
    v_credit := round(COALESCE((v_line ->> 'credit_amount')::numeric, 0), 2);

    IF v_acc !~ '^[0-9]{4}$' THEN
      RAISE EXCEPTION 'Ogiltigt kontonummer: "%".', v_acc;
    END IF;
    IF NOT EXISTS (
      SELECT 1 FROM public.chart_of_accounts coa
       WHERE coa.company_id = p_company_id AND coa.account_number = v_acc
    ) THEN
      RAISE EXCEPTION 'Kontot % finns inte i kontoplanen.', v_acc;
    END IF;
    -- Guard 3 (IB only): opening balances hold balance-sheet accounts
    -- (class 1-2). P&L balances reset at year start (BFNAR 2013:2).
    IF v_is_ob AND left(v_acc, 1) NOT IN ('1', '2') THEN
      RAISE EXCEPTION 'Resultatkonton (klass 3-8) kan inte användas i ingående balanser (konto %).', v_acc;
    END IF;
    IF v_debit < 0 OR v_credit < 0 THEN
      RAISE EXCEPTION 'Belopp kan inte vara negativa (konto %).', v_acc;
    END IF;
    IF v_debit > 0 AND v_credit > 0 THEN
      RAISE EXCEPTION 'En rad kan inte ha både debet och kredit (konto %).', v_acc;
    END IF;
    IF v_debit = 0 AND v_credit = 0 THEN
      RAISE EXCEPTION 'En rad måste ha ett belopp (konto %).', v_acc;
    END IF;
    -- The currency as it is stored: the code in upper case, SEK when the
    -- line names none.
    v_currency := COALESCE(upper(NULLIF(btrim(COALESCE(v_line ->> 'currency', '')), '')), 'SEK');
    IF v_currency !~ '^[A-Z]{3}$' THEN
      RAISE EXCEPTION 'Valutakoden "%" är ogiltig: ange tre bokstäver, till exempel EUR (konto %).', v_line ->> 'currency', v_acc;
    END IF;
    IF v_currency <> 'SEK' THEN
      -- JSON numbers only: a string such as "NaN" or "Infinity" casts to a
      -- numeric that passes "> 0".
      IF jsonb_typeof(v_line -> 'amount_in_currency') IS DISTINCT FROM 'number'
         OR jsonb_typeof(v_line -> 'exchange_rate') IS DISTINCT FROM 'number' THEN
        RAISE EXCEPTION 'En rad i % måste ha belopp i valutan och kurs, båda över noll (konto %).', v_currency, v_acc;
      END IF;
      v_aic  := round((v_line ->> 'amount_in_currency')::numeric, 2);
      v_rate := (v_line ->> 'exchange_rate')::numeric;
      IF v_aic <= 0 OR v_rate <= 0 THEN
        RAISE EXCEPTION 'En rad i % måste ha belopp i valutan och kurs, båda över noll (konto %).', v_currency, v_acc;
      END IF;
    END IF;

    v_new_count  := v_new_count + 1;
    v_new_debit  := v_new_debit + v_debit;
    v_new_credit := v_new_credit + v_credit;
  END LOOP;

  -- Effective post-state must balance and stay a real bokföringspost.
  SELECT COALESCE(sum(jel.debit_amount), 0), COALESCE(sum(jel.credit_amount), 0), count(*)
    INTO v_rem_debit, v_rem_credit, v_rem_count
    FROM public.journal_entry_lines jel
   WHERE jel.journal_entry_id = p_entry_id
     AND NOT (jel.id = ANY (v_strike_ids));

  IF (v_rem_count + v_new_count) < 2 THEN
    RAISE EXCEPTION 'Verifikationen måste ha minst två rader efter rättelsen. Använd "Återför (storno)" för att makulera hela verifikationen.';
  END IF;

  IF abs((v_rem_debit + v_new_debit) - (v_rem_credit + v_new_credit)) >= 0.005 THEN
    RAISE EXCEPTION 'Verifikationen balanserar inte efter rättelsen (debet %, kredit %).',
      round(v_rem_debit + v_new_debit, 2), round(v_rem_credit + v_new_credit, 2);
  END IF;

  IF (v_rem_debit + v_new_debit) < 0.005 THEN
    RAISE EXCEPTION 'Rättelsen skulle nollställa verifikationen. Använd "Återför (storno)" i stället.';
  END IF;

  -- A rättelse must change something: striking rows and re-adding an
  -- identical set is a no-op in disguise. The key includes dimensions (as
  -- canonical jsonb text) so a dimensions-only rättelse counts as a change
  -- (CodeRabbit finding on PR #2076; the 20260819 version omitted it).
  -- It ends with the currency facts, so a rättelse of only a line's currency,
  -- amount in currency or rate is a change too. A kronor line is plain SEK
  -- (an amount in currency or a rate on it means nothing); numbers compare
  -- by value (trim_scale), the amount in currency to the öre as it is stored.
  SELECT COALESCE(array_agg(k ORDER BY k), '{}'), COALESCE(jsonb_agg(to_jsonb(jel) ORDER BY jel.sort_order), '[]'::jsonb)
    INTO v_struck_keys, v_struck_json
    FROM public.journal_entry_lines jel,
         LATERAL (SELECT jel.account_number || '|' || round(jel.debit_amount, 2)::text || '|'
                         || round(jel.credit_amount, 2)::text || '|' || COALESCE(jel.line_description, '') || '|'
                         || COALESCE(jel.dimensions, '{}'::jsonb)::text || '|'
                         || CASE WHEN COALESCE(NULLIF(upper(btrim(jel.currency)), ''), 'SEK') = 'SEK' THEN 'SEK'
                                 ELSE upper(btrim(jel.currency)) || '|'
                                      || COALESCE(trim_scale(round(jel.amount_in_currency, 2))::text, '') || '|'
                                      || COALESCE(trim_scale(jel.exchange_rate)::text, '')
                            END) AS key(k)
   WHERE jel.journal_entry_id = p_entry_id
     AND jel.id = ANY (v_strike_ids);

  SELECT COALESCE(array_agg(k ORDER BY k), '{}')
    INTO v_added_keys
    FROM (
      SELECT btrim(l ->> 'account_number') || '|'
             || round(COALESCE((l ->> 'debit_amount')::numeric, 0), 2)::text || '|'
             || round(COALESCE((l ->> 'credit_amount')::numeric, 0), 2)::text || '|'
             || COALESCE(NULLIF(btrim(COALESCE(l ->> 'line_description', '')), ''), '') || '|'
             || COALESCE(l -> 'dimensions', '{}'::jsonb)::text || '|'
             || CASE WHEN COALESCE(upper(NULLIF(btrim(COALESCE(l ->> 'currency', '')), '')), 'SEK') = 'SEK' THEN 'SEK'
                     ELSE upper(btrim(l ->> 'currency')) || '|'
                          || COALESCE(trim_scale(round((l ->> 'amount_in_currency')::numeric, 2))::text, '') || '|'
                          || COALESCE(trim_scale((l ->> 'exchange_rate')::numeric)::text, '')
                END AS k
        FROM jsonb_array_elements(p_new_lines) AS l
    ) keys;

  IF v_struck_keys = v_added_keys THEN
    RAISE EXCEPTION 'Rättelsen ändrar ingenting.';
  END IF;

  -- Reconciliation guard: when the entry is anchored to external records
  -- (bank transactions, payment links), the anchored side must agree with
  -- the external amount. The bank feed / payment amount is immutable, so a
  -- strike that moves the 19xx/cash-account (or reskontra) net AWAY from it
  -- would create a permanent unexplained reconciliation difference.
  --
  -- On the bank side two shapes are allowed:
  --   1. net-preserving strikes (e.g. fixing a line description);
  --   2. strikes whose post-state net on the account EQUALS the linked bank
  --      amount. This is the "wrong contra line on the bank account itself"
  --      case (1930 D / 1930 K against a deposit): the entry never matched
  --      the feed, and the rättelse is exactly what makes it match again.
  -- Anything else still needs a rättelseverifikat (storno). Reskontra sides
  -- (15xx for customer payments, 24xx for supplier payments) stay strictly
  -- net-preserving: their anchor is the payment row, not a bank amount.

  -- Source context is immutable after posting and also covers invoice and
  -- supplier payment vouchers. Missing/partial links must not turn a bank
  -- origin into an unrestricted manual voucher during correction.
  v_bank_origin_unlinked := EXISTS (
    SELECT 1 FROM (
      SELECT j.source_id AS transaction_id FROM public.journal_entries j
        WHERE j.company_id = p_company_id AND j.id = p_entry_id AND j.source_type = 'bank_transaction'
      UNION
      SELECT (c->>'transaction_id')::uuid FROM public.journal_entries j,
        LATERAL jsonb_array_elements(j.bank_booking_context) c
        WHERE j.company_id = p_company_id AND j.id = p_entry_id
    ) origin WHERE NOT EXISTS (
      SELECT 1 FROM public.transactions t WHERE t.company_id = p_company_id AND t.id = origin.transaction_id
        AND (t.journal_entry_id = p_entry_id OR EXISTS (
          SELECT 1 FROM public.transaction_voucher_links l WHERE l.transaction_id = t.id
            AND l.journal_entry_id = p_entry_id AND l.role = 'bank_line'))
    )
  );
  v_bank_linked := v_bank_origin_unlinked
                OR EXISTS (SELECT 1 FROM public.transactions t WHERE t.journal_entry_id = p_entry_id)
                OR EXISTS (SELECT 1 FROM public.transaction_voucher_links tvl WHERE tvl.journal_entry_id = p_entry_id);
  v_invoice_linked := EXISTS (SELECT 1 FROM public.invoice_payments ip WHERE ip.journal_entry_id = p_entry_id);
  v_supplier_linked := EXISTS (SELECT 1 FROM public.supplier_invoice_payments sp WHERE sp.journal_entry_id = p_entry_id);

  IF v_bank_linked OR v_invoice_linked OR v_supplier_linked THEN
    FOR v_acc, v_delta IN
      SELECT x.acc, sum(x.delta)
        FROM (
          SELECT jel.account_number AS acc,
                 -(jel.debit_amount - jel.credit_amount) AS delta
            FROM public.journal_entry_lines jel
           WHERE jel.journal_entry_id = p_entry_id
             AND jel.id = ANY (v_strike_ids)
          UNION ALL
          SELECT btrim(l ->> 'account_number'),
                 round(COALESCE((l ->> 'debit_amount')::numeric, 0), 2)
                 - round(COALESCE((l ->> 'credit_amount')::numeric, 0), 2)
            FROM jsonb_array_elements(p_new_lines) AS l
        ) x
       GROUP BY x.acc
    LOOP
      IF abs(v_delta) < 0.005 THEN
        CONTINUE;
      END IF;

      IF v_bank_linked AND (v_acc LIKE '19%' OR v_acc IN (
           SELECT ca.ledger_account FROM public.cash_accounts ca WHERE ca.company_id = p_company_id)) THEN
        IF v_bank_origin_unlinked THEN
          RAISE EXCEPTION 'Raden mot konto % kan inte ändras: verifikationen är kopplad till en banktransaktion eller betalning. Använd rättelseverifikat (storno).', v_acc;
        END IF;
        -- Signed bank amount anchored on this account across every linked
        -- transaction, counted once per transaction: a split link
        -- (transaction_voucher_links, bank_line role) carries the allocated
        -- slice, otherwise the transaction's own amount (the 1:1 path sets
        -- both the direct FK and a link row for the same transaction).
        -- Positive = deposit = debit on the bank account, so it compares to
        -- the post-state net debit - credit. A transaction without a
        -- cash_account_id resolves to the company's primary cash account,
        -- falling back to 1930 (the historical default ledger).
        SELECT sum(x.amount) INTO v_anchor
          FROM (
            SELECT COALESCE(
                     (SELECT sum(tvl.allocated_amount)
                        FROM public.transaction_voucher_links tvl
                       WHERE tvl.transaction_id = t.id
                         AND tvl.journal_entry_id = p_entry_id
                         AND tvl.role = 'bank_line'),
                     t.amount) AS amount
              FROM public.transactions t
             WHERE t.company_id = p_company_id
               AND (t.journal_entry_id = p_entry_id
                    OR EXISTS (SELECT 1 FROM public.transaction_voucher_links tvl
                                WHERE tvl.transaction_id = t.id
                                  AND tvl.journal_entry_id = p_entry_id
                                  AND tvl.role = 'bank_line'))
               AND COALESCE(
                     (SELECT ca.ledger_account FROM public.cash_accounts ca WHERE ca.id = t.cash_account_id),
                     (SELECT ca.ledger_account FROM public.cash_accounts ca
                       WHERE ca.company_id = p_company_id AND ca.is_primary
                       ORDER BY ca.created_at LIMIT 1),
                     '1930') = v_acc
          ) x;

        SELECT COALESCE(sum(jel.debit_amount - jel.credit_amount), 0) INTO v_post_net
          FROM public.journal_entry_lines jel
         WHERE jel.journal_entry_id = p_entry_id
           AND jel.account_number = v_acc
           AND NOT (jel.id = ANY (v_strike_ids));
        v_post_net := v_post_net + COALESCE((
          SELECT sum(round(COALESCE((l ->> 'debit_amount')::numeric, 0), 2)
                     - round(COALESCE((l ->> 'credit_amount')::numeric, 0), 2))
            FROM jsonb_array_elements(p_new_lines) AS l
           WHERE btrim(l ->> 'account_number') = v_acc), 0);

        IF v_anchor IS NULL THEN
          RAISE EXCEPTION 'Raden mot konto % kan inte ändras: verifikationen är kopplad till en banktransaktion eller betalning. Använd rättelseverifikat (storno).', v_acc;
        END IF;
        IF abs(v_post_net - v_anchor) >= 0.005 THEN
          RAISE EXCEPTION 'Raden mot konto % kan inte ändras så: verifikationen är kopplad till en banktransaktion på % kr, och kontots belopp efter rättelsen skulle bli % kr. Rättelsen måste få bankkontot att stämma med banken, annars: använd rättelseverifikat (storno).',
            v_acc, round(v_anchor, 2), round(v_post_net, 2);
        END IF;
      ELSIF (v_invoice_linked AND v_acc LIKE '15%')
         OR (v_supplier_linked AND v_acc LIKE '24%') THEN
        RAISE EXCEPTION 'Raden mot konto % kan inte ändras: verifikationen är kopplad till en banktransaktion eller betalning. Använd rättelseverifikat (storno).', v_acc;
      END IF;
    END LOOP;
  END IF;

  -- WHO beside the uuid: the credential that relayed this rättelse (the user,
  -- API key, OAuth client, cron job or assistant), as commit_journal_entry
  -- records it for a commit. The transaction-local GUCs hand the same actor
  -- to write_audit_log for the rows this rättelse writes. Left as they are
  -- when no actor is passed.
  IF p_actor_type IS NOT NULL THEN
    PERFORM set_config('nonox.actor_type', p_actor_type, true);
    PERFORM set_config('nonox.actor_label', coalesce(p_actor_label, ''), true);
  END IF;

  PERFORM set_config('nonox.allow_line_rattelse', 'true', true);

  DELETE FROM public.journal_entry_lines
   WHERE journal_entry_id = p_entry_id
     AND id = ANY (v_strike_ids);

  SELECT COALESCE(max(jel.sort_order), 0) INTO v_sort
    FROM public.journal_entry_lines jel
   WHERE jel.journal_entry_id = p_entry_id;

  FOR v_line IN SELECT * FROM jsonb_array_elements(p_new_lines)
  LOOP
    v_sort := v_sort + 1;
    -- Validated above: a foreign line has its amount in the currency and its
    -- rate; a kronor line stores neither.
    v_currency := COALESCE(upper(NULLIF(btrim(COALESCE(v_line ->> 'currency', '')), '')), 'SEK');
    -- cost_center/project are GENERATED columns derived from dimensions:
    -- never inserted explicitly, they recompute from the bag.
    INSERT INTO public.journal_entry_lines
      (journal_entry_id, account_number, account_id, debit_amount, credit_amount,
       line_description, sort_order, dimensions, currency, amount_in_currency, exchange_rate)
    VALUES
      (p_entry_id,
       btrim(v_line ->> 'account_number'),
       (SELECT coa.id FROM public.chart_of_accounts coa
         WHERE coa.company_id = p_company_id
           AND coa.account_number = btrim(v_line ->> 'account_number')
         ORDER BY (coa.is_active IS TRUE) DESC, coa.created_at
         LIMIT 1),
       round(COALESCE((v_line ->> 'debit_amount')::numeric, 0), 2),
       round(COALESCE((v_line ->> 'credit_amount')::numeric, 0), 2),
       NULLIF(btrim(COALESCE(v_line ->> 'line_description', '')), ''),
       v_sort,
       COALESCE(v_line -> 'dimensions', '{}'::jsonb),
       v_currency,
       CASE WHEN v_currency <> 'SEK' THEN round((v_line ->> 'amount_in_currency')::numeric, 2) END,
       CASE WHEN v_currency <> 'SEK' THEN (v_line ->> 'exchange_rate')::numeric END)
    RETURNING id INTO v_new_id;
    v_added_ids := v_added_ids || v_new_id;
  END LOOP;

  PERFORM set_config('nonox.allow_line_rattelse', 'false', true);

  -- Authoritative post-state verification straight from the table: the entry
  -- must still balance to the öre and hold at least two lines, or everything
  -- rolls back.
  SELECT COALESCE(sum(jel.debit_amount), 0), COALESCE(sum(jel.credit_amount), 0), count(*)
    INTO v_fin_debit, v_fin_credit, v_fin_count
    FROM public.journal_entry_lines jel
   WHERE jel.journal_entry_id = p_entry_id;

  IF abs(v_fin_debit - v_fin_credit) >= 0.005 OR v_fin_count < 2 OR v_fin_debit < 0.005 THEN
    RAISE EXCEPTION 'Internt fel: verifikationen balanserar inte efter rättelsen: ändringen har återställts.';
  END IF;

  -- Close the check-then-write window on period locks: if a lock or close
  -- committed while this rättelse was running, abort and roll back rather
  -- than write into a period that is now locked.
  SELECT fp.is_closed, fp.locked_at INTO v_is_closed, v_locked_at
    FROM public.fiscal_periods fp
   WHERE fp.id = v_entry.fiscal_period_id;
  IF v_is_closed OR v_locked_at IS NOT NULL THEN
    RAISE EXCEPTION 'Perioden är stängd eller låst: använd rättelseverifikat (storno).';
  END IF;

  SELECT COALESCE(jsonb_agg(to_jsonb(jel) ORDER BY jel.sort_order), '[]'::jsonb)
    INTO v_added_json
    FROM public.journal_entry_lines jel
   WHERE jel.id = ANY (v_added_ids);

  INSERT INTO public.journal_entry_rattelse_log
    (company_id, journal_entry_id, rattelse_type, struck_lines, added_lines, actor,
     actor_type, actor_label)
  VALUES
    (p_company_id, p_entry_id, 'lines', v_struck_json, v_added_json, v_actor,
     p_actor_type, p_actor_label)
  RETURNING id INTO v_log_id;

  RETURN jsonb_build_object(
    'log_id', v_log_id,
    'struck_count', v_strike_count,
    'added_count', v_new_count,
    'total_debit', round(v_fin_debit, 2),
    'total_credit', round(v_fin_credit, 2)
  );
END;
$function$;
CREATE OR REPLACE FUNCTION public.correct_entry_metadata(p_company_id uuid, p_entry_id uuid, p_description text DEFAULT NULL::text, p_entry_date date DEFAULT NULL::date, p_user_id uuid DEFAULT NULL::uuid, p_actor_type text DEFAULT NULL::text, p_actor_label text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_jwt_role    text := coalesce(nullif(current_setting('request.jwt.claims', true), '')::jsonb ->> 'role', '');
  v_actor       uuid := COALESCE(p_user_id, auth.uid());
  v_caller_role text;
  v_entry       record;
  v_is_closed   boolean;
  v_locked_at   timestamptz;
  v_p_start     date;
  v_p_end       date;
  v_lock_date   date;
  v_new_desc    text;
  v_new_date    date;
  v_log_id      uuid;
  v_salary_run_id uuid;
BEGIN
  IF v_jwt_role IN ('anon', 'authenticated') THEN
    IF NOT public.caller_is_company_member(p_company_id) THEN
      RAISE EXCEPTION 'unauthorized: caller is not a member of company %', p_company_id
        USING ERRCODE = '42501';
    END IF;
    -- A JWT caller can never act as someone else: p_user_id is only for
    -- service-role paths, which authenticate the user application-side.
    v_actor := auth.uid();
  END IF;

  SELECT cm.role INTO v_caller_role
  FROM company_members cm
  WHERE cm.company_id = p_company_id AND cm.user_id = v_actor;

  IF v_caller_role IS NULL OR v_caller_role NOT IN ('owner', 'admin', 'member') THEN
    RAISE EXCEPTION 'Endast användare med skrivbehörighet kan rätta verifikat.';
  END IF;

  SELECT je.id, je.status, je.description, je.entry_date, je.source_type,
         je.fiscal_period_id, je.company_id AS entry_company_id
    INTO v_entry
    FROM public.journal_entries je
   WHERE je.id = p_entry_id
     FOR UPDATE OF je;

  IF NOT FOUND OR v_entry.entry_company_id <> p_company_id THEN
    RAISE EXCEPTION 'Verifikationen hittades inte.';
  END IF;

  IF v_entry.status <> 'posted' THEN
    RAISE EXCEPTION 'Endast bokförda verifikat kan rättas (utkast redigeras direkt).';
  END IF;

  -- A storno moved out of a locked year leaves its original 'posted': its
  -- text and date stay as the storno reverses them, also once that year is
  -- unlocked or reopened. The application refuses the same
  -- (journal-entry-corrections.ts, stornoedRefusal).
  IF EXISTS (
    SELECT 1 FROM public.journal_entries s
     WHERE s.company_id = p_company_id
       AND s.reverses_id = p_entry_id
       AND s.status = 'posted'
  ) THEN
    RAISE EXCEPTION 'Verifikationen är redan rättad med storno i en senare period. Rätta det rättade verifikatet i stället.';
  END IF;

  v_new_desc := COALESCE(NULLIF(btrim(p_description), ''), v_entry.description);
  v_new_date := COALESCE(p_entry_date, v_entry.entry_date);

  IF length(v_new_desc) > 500 THEN
    RAISE EXCEPTION 'Beskrivningen får vara högst 500 tecken.';
  END IF;

  -- A storno mirrors its original: its generated text and date are part of
  -- the correction chain and are never edited directly.
  IF v_entry.source_type = 'storno' THEN
    RAISE EXCEPTION 'Stornoverifikat kan inte rättas: rätta eller återför originalverifikatet i stället.';
  END IF;

  -- Date moves are forbidden for entry types whose date carries structural
  -- meaning (IB and year-end are period-bound; a vat_settlement is looked up
  -- by entry_date when the "already booked" gate runs, so moving it enables
  -- double-booking a settlement).
  IF v_new_date <> v_entry.entry_date
     AND v_entry.source_type IN ('opening_balance', 'year_end', 'vat_settlement') THEN
    RAISE EXCEPTION 'Datumet på den här verifikationstypen kan inte ändras.';
  END IF;

  SELECT fp.is_closed, fp.locked_at, fp.period_start, fp.period_end
    INTO v_is_closed, v_locked_at, v_p_start, v_p_end
    FROM public.fiscal_periods fp
   WHERE fp.id = v_entry.fiscal_period_id;

  IF v_is_closed OR v_locked_at IS NOT NULL THEN
    RAISE EXCEPTION 'Perioden är stängd eller låst: använd rättelseverifikat (storno).';
  END IF;

  -- The date may only move WITHIN the entry's fiscal period; cross-period
  -- moves change period sums and must go through the recordate (storno) flow.
  IF v_new_date <> v_entry.entry_date
     AND (v_new_date < v_p_start OR v_new_date > v_p_end) THEN
    RAISE EXCEPTION 'Nytt datum måste ligga inom samma bokföringsperiod (% till %). Använd "Flytta till annat datum" för att byta period.', v_p_start, v_p_end;
  END IF;

  SELECT cs.bookkeeping_locked_through INTO v_lock_date
    FROM public.company_settings cs
   WHERE cs.company_id = p_company_id;

  IF v_lock_date IS NOT NULL
     AND (v_entry.entry_date <= v_lock_date OR v_new_date <= v_lock_date) THEN
    RAISE EXCEPTION 'Bokföringen är låst t.o.m. %: använd rättelseverifikat (storno).', v_lock_date;
  END IF;

  -- A verifikat of a booked salary run keeps the run's date while Korrigera
  -- lönekörning can act: the run's pointers do not follow a rättelse. Asked
  -- only when the date changes; a text rättelse changes no amount and no
  -- date. The run is the one the verifikat's source_id names in this
  -- company, booked, with one of its four pointers on the verifikat. The
  -- flow reverses each posted verifikat of the run on its own date, so one on
  -- another date in a closed or locked period, or on or before the company
  -- lock date, stops it, and the rättelse goes through. This verifikat's own
  -- period and both its dates passed the checks above. The same refusal as
  -- correct_entry_lines_inline (20261128150000); the application refuses the
  -- same (journal-entry-corrections.ts, previewMetadataCorrection).
  IF v_new_date <> v_entry.entry_date AND v_entry.source_type = 'salary_payment' THEN
    SELECT sr.id INTO v_salary_run_id
      FROM public.journal_entries je
      JOIN public.salary_runs sr
        ON sr.company_id = p_company_id
       AND sr.id = je.source_id
     WHERE je.id = p_entry_id
       AND sr.status = 'booked'
       AND p_entry_id IN (sr.salary_entry_id, sr.avgifter_entry_id, sr.vacation_entry_id, sr.pension_entry_id)
       AND NOT EXISTS (
         SELECT 1
           FROM public.journal_entries o
           LEFT JOIN public.fiscal_periods ofp ON ofp.id = o.fiscal_period_id
          WHERE o.company_id = p_company_id
            AND o.id IN (sr.salary_entry_id, sr.avgifter_entry_id, sr.vacation_entry_id, sr.pension_entry_id)
            AND o.status = 'posted'
            AND o.entry_date <> v_entry.entry_date
            AND (ofp.is_closed
                 OR ofp.locked_at IS NOT NULL
                 OR (v_lock_date IS NOT NULL AND o.entry_date <= v_lock_date))
       );

    IF v_salary_run_id IS NOT NULL THEN
      RAISE EXCEPTION 'Verifikatet hör till en bokförd lönekörning och rättas med Korrigera lönekörning på lönekörningen.'
        USING ERRCODE = 'P0001',
              HINT = 'salary_run_correction_own_flow',
              DETAIL = v_salary_run_id::text;
    END IF;
  END IF;

  -- Half of a month end's currency revaluation pair keeps its date: the
  -- revaluation is the month end's and its återföring the next day's, and
  -- the pair is undone only whole, by a storno of the half on its own date
  -- and the month end revalued again. Asked only when the date changes; a
  -- text rättelse changes no amount and no date. The same refusal as
  -- correct_entry_lines_inline above; the application refuses the same
  -- (journal-entry-corrections.ts, previewMetadataCorrection).
  IF v_new_date <> v_entry.entry_date
     AND public.is_month_end_revaluation_half(p_entry_id) THEN
    RAISE EXCEPTION 'Valutaomvärderingen per månadsskifte och dess återföring rättas inte var för sig. Makulera verifikatet på sitt eget datum och omvärdera per månadsskiftet igen.'
      USING ERRCODE = 'P0001',
            HINT = 'fx_monthly_revaluation_pair',
            DETAIL = p_entry_id::text;
  END IF;

  -- The verifikat a K3 transition was booked with (k3_transitions names it
  -- once commit_k3_transition has posted it) keeps its date: the transition
  -- date, the first day of the transition year (K3 35.7), the only date
  -- commit_k3_transition books it on. It is corrected by a storno, which
  -- opens the transition again, and the transition is booked again with a
  -- new verifikat (see the file header). Asked only when the date changes; a
  -- text rättelse changes no amount and no date.
  IF v_new_date <> v_entry.entry_date
     AND EXISTS (
       SELECT 1
         FROM public.k3_transitions t
        WHERE t.company_id = p_company_id
          AND t.journal_entry_id = p_entry_id
     ) THEN
    RAISE EXCEPTION 'JOURNAL_RATTELSE_K3_TRANSITION_DATE'
      USING ERRCODE = 'PT409',
            HINT = 'The transition voucher keeps the transition date: reverse it (storno), and the transition opens again and is booked again. Its text alone can be corrected.',
            DETAIL = p_entry_id::text;
  END IF;

  IF v_new_desc = v_entry.description AND v_new_date = v_entry.entry_date THEN
    RETURN jsonb_build_object('changed', false, 'log_id', NULL);
  END IF;

  -- WHO beside the uuid: the credential that relayed this rättelse (the user,
  -- API key, OAuth client, cron job or assistant), as commit_journal_entry
  -- records it for a commit. The transaction-local GUCs hand the same actor
  -- to write_audit_log for the rows this rättelse writes. Left as they are
  -- when no actor is passed.
  IF p_actor_type IS NOT NULL THEN
    PERFORM set_config('nonox.actor_type', p_actor_type, true);
    PERFORM set_config('nonox.actor_label', coalesce(p_actor_label, ''), true);
  END IF;

  -- Immutable who/when log FIRST: the carve-out is only ever exercised in a
  -- transaction that has already recorded the rättelse (BFL 5 kap 9 §).
  INSERT INTO public.journal_entry_rattelse_log
    (company_id, journal_entry_id, rattelse_type,
     old_description, new_description, old_entry_date, new_entry_date, actor,
     actor_type, actor_label)
  VALUES
    (p_company_id, p_entry_id, 'metadata',
     v_entry.description, v_new_desc, v_entry.entry_date, v_new_date, v_actor,
     p_actor_type, p_actor_label)
  RETURNING id INTO v_log_id;

  PERFORM set_config('nonox.allow_metadata_rattelse', 'true', true);

  UPDATE public.journal_entries
     SET description = v_new_desc,
         entry_date  = v_new_date
   WHERE id = p_entry_id;

  PERFORM set_config('nonox.allow_metadata_rattelse', 'false', true);

  RETURN jsonb_build_object(
    'changed', true,
    'log_id', v_log_id,
    'old_description', v_entry.description,
    'new_description', v_new_desc,
    'old_entry_date', v_entry.entry_date,
    'new_entry_date', v_new_date
  );
END;
$function$;
CREATE OR REPLACE FUNCTION public.counterparty_setoffs_guard()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
BEGIN
  IF current_setting('nonox.sandbox_cleanup', true) = 'true'
     AND current_user = (SELECT pg_catalog.pg_get_userbyid(p.proowner) FROM pg_catalog.pg_proc p
          WHERE p.oid = 'public.cleanup_sandbox_user(uuid)'::pg_catalog.regprocedure)
     AND (SELECT pg_catalog.bool_and(cs.is_sandbox IS TRUE) FROM public.company_settings cs
          WHERE cs.company_id = OLD.company_id) IS TRUE THEN
    IF TG_OP = 'DELETE' THEN
      RETURN OLD;
    END IF;
    RETURN NEW;
  END IF;
  IF TG_OP = 'DELETE' THEN
    RAISE EXCEPTION 'SETOFF_DELETE_BLOCKED: a set-off is undone by a storno of its voucher, never deleted'
      USING ERRCODE = 'restrict_violation';
  END IF;
  IF OLD.status = 'booked' AND NEW.status = 'reversed'
     AND NEW.id = OLD.id
     AND NEW.company_id = OLD.company_id
     AND NEW.user_id = OLD.user_id
     AND NEW.party_id = OLD.party_id
     AND NEW.invoice_id = OLD.invoice_id
     AND NEW.supplier_invoice_id = OLD.supplier_invoice_id
     AND NEW.amount = OLD.amount
     AND NEW.currency = OLD.currency
     AND NEW.setoff_date = OLD.setoff_date
     AND NEW.journal_entry_id = OLD.journal_entry_id
     AND NEW.invoice_payment_id = OLD.invoice_payment_id
     AND NEW.supplier_invoice_payment_id = OLD.supplier_invoice_payment_id
     AND NEW.note IS NOT DISTINCT FROM OLD.note
     AND NEW.created_at = OLD.created_at THEN
    RETURN NEW;
  END IF;
  RAISE EXCEPTION 'SETOFF_IMMUTABLE: a set-off changes only from booked to reversed, by a storno of its voucher'
    USING ERRCODE = 'restrict_violation';
END;
$function$;
CREATE OR REPLACE FUNCTION public.create_byra_account(p_owner_email text, p_name text)
 RETURNS TABLE(byra_team_id uuid, owner_user_id uuid, created boolean)
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_name  text := btrim(coalesce(p_name, ''));
  v_email text := lower(btrim(coalesce(p_owner_email, '')));
  v_owner uuid;
  v_found integer;
  v_team  uuid;
BEGIN
  IF auth.uid() IS NOT NULL OR coalesce(auth.role(), '') IN ('anon', 'authenticated') THEN
    RAISE EXCEPTION 'byrå accounts are created by NoNox; a user session cannot create one'
      USING ERRCODE = '42501';
  END IF;

  IF v_name = '' THEN
    RAISE EXCEPTION 'a byrå account needs a name' USING ERRCODE = '22023';
  END IF;

  SELECT min(u.id::text)::uuid, count(*) INTO v_owner, v_found
    FROM auth.users u
   WHERE lower(u.email) = v_email;

  IF v_found = 0 THEN
    RAISE EXCEPTION 'no user signs in with that address' USING ERRCODE = 'P0002';
  END IF;
  IF v_found > 1 THEN
    RAISE EXCEPTION 'more than one user signs in with that address' USING ERRCODE = 'P0003';
  END IF;

  -- One call per owner at a time: a second call waits here and then finds
  -- the team the first one made.
  PERFORM pg_advisory_xact_lock(hashtext('create_byra_account'), hashtext(v_owner::text));

  SELECT t.id INTO v_team
    FROM public.teams t
    JOIN public.team_members m ON m.team_id = t.id
   WHERE m.user_id = v_owner
     AND m.role = 'owner'
     AND t.kind = 'byra'
   ORDER BY t.created_at, t.id
   LIMIT 1;

  IF v_team IS NOT NULL THEN
    RETURN QUERY SELECT v_team, v_owner, false;
    RETURN;
  END IF;

  INSERT INTO public.teams (name, created_by, kind)
  VALUES (v_name, v_owner, 'byra')
  RETURNING id INTO v_team;

  INSERT INTO public.team_members (team_id, user_id, role, all_companies)
  VALUES (v_team, v_owner, 'owner', true);

  INSERT INTO public.capability_grants (team_id, company_id, capability_key, source, expires_at, metadata)
  SELECT v_team, NULL, k, 'manual', NULL, jsonb_build_object('reason', 'byra_setup')
    FROM unnest(ARRAY[
      'ai',
      'bank_sync',
      'skatteverket',
      'email_send',
      'stripe_payments',
      'woocommerce_sync',
      'shopify_sync',
      'zettle_sync',
      'multi_user',
      'collections',
      'signing',
      'custom_sender_domain'
    ]) AS k
  ON CONFLICT (company_id, team_id, capability_key, source) DO NOTHING;

  RETURN QUERY SELECT v_team, v_owner, true;
END;
$function$;
CREATE OR REPLACE FUNCTION public.create_document_version(p_user_id uuid, p_original_doc_id uuid, p_storage_path text, p_file_name text, p_file_size_bytes bigint, p_mime_type text, p_sha256_hash text)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_caller uuid := auth.uid();
  v_current document_attachments%ROWTYPE;
  v_new_id uuid;
  v_root_id uuid;
  v_next_version integer;
  v_caller_role text;
BEGIN
  IF v_caller IS NULL THEN
    RAISE EXCEPTION 'Authentication required to create document version';
  END IF;
  IF p_user_id IS DISTINCT FROM v_caller THEN
    RAISE EXCEPTION 'p_user_id does not match authenticated user';
  END IF;

  SELECT * INTO v_current
  FROM public.document_attachments
  WHERE id = p_original_doc_id
    AND is_current_version = true
  FOR UPDATE;

  IF v_current IS NULL THEN
    RAISE EXCEPTION 'Document % not found or is not the current version', p_original_doc_id;
  END IF;

  SELECT cm.role INTO v_caller_role
  FROM public.company_members cm
  WHERE cm.company_id = v_current.company_id
    AND cm.user_id = v_caller;

  IF v_caller_role IS NULL THEN
    INSERT INTO public.audit_log (user_id, company_id, action, table_name, record_id, description)
    VALUES (v_caller, v_current.company_id, 'SECURITY_EVENT', 'document_attachments', p_original_doc_id,
      'Blocked cross-company create_document_version attempt');
    RAISE EXCEPTION 'User is not a member of the document''s company';
  END IF;

  -- Read-only members supersede nothing: same rule as every document write.
  IF v_caller_role = 'viewer' THEN
    RAISE EXCEPTION 'read-only role cannot create document versions' USING ERRCODE = '42501';
  END IF;

  -- The new object must live in this company's folder (or the caller's own
  -- legacy user folder): a foreign key would re-anchor another tenant's file.
  IF p_storage_path IS NULL
     OR NOT (
       p_storage_path LIKE 'documents/' || v_current.company_id::text || '/%'
       OR p_storage_path LIKE 'documents/' || v_caller::text || '/%'
     ) THEN
    RAISE EXCEPTION 'storage_path must be under the document''s company folder' USING ERRCODE = '42501';
  END IF;

  v_root_id := COALESCE(v_current.original_id, v_current.id);
  v_next_version := v_current.version + 1;

  PERFORM set_config('nonox.allow_supersede', 'true', true);

  INSERT INTO public.document_attachments (
    user_id, company_id, storage_path, file_name, file_size_bytes,
    mime_type, sha256_hash, version, original_id, is_current_version,
    uploaded_by, upload_source, digitization_date,
    journal_entry_id, journal_entry_line_id, prev_version_hash,
    link_basis, link_evidence
  ) VALUES (
    p_user_id, v_current.company_id, p_storage_path, p_file_name,
    p_file_size_bytes, p_mime_type, p_sha256_hash, v_next_version,
    v_root_id, true, p_user_id, v_current.upload_source, now(),
    v_current.journal_entry_id, v_current.journal_entry_line_id,
    v_current.sha256_hash,
    v_current.link_basis, v_current.link_evidence
  )
  RETURNING id INTO v_new_id;

  UPDATE public.document_attachments
  SET is_current_version = false,
      superseded_by_id = v_new_id
  WHERE id = p_original_doc_id;

  INSERT INTO public.audit_log (user_id, company_id, action, table_name, record_id, actor_id, description)
  VALUES (
    v_caller, v_current.company_id, 'UPDATE', 'document_attachments', p_original_doc_id, v_caller,
    'Document superseded: v' || v_current.version || ' (' || v_current.sha256_hash || ') -> v' || v_next_version || ' (' || p_sha256_hash || '); new id=' || v_new_id
  );

  RETURN v_new_id;
END;
$function$;
CREATE OR REPLACE FUNCTION public.create_service_account(p_company_id uuid, p_name text, p_sponsor_user_id uuid, p_created_by uuid, p_actor_type text DEFAULT NULL::text, p_actor_label text DEFAULT NULL::text)
 RETURNS service_accounts
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_row public.service_accounts;
  v_live integer;
BEGIN
  IF NOT public.service_account_actor_is_admin(p_company_id, p_created_by) THEN
    RAISE EXCEPTION 'SERVICE_ACCOUNT_ADMIN_REQUIRED: only an owner or admin may create a service account'
      USING ERRCODE = '42501';
  END IF;

  -- One creation at a time per company, so the cap below holds.
  PERFORM pg_advisory_xact_lock(hashtextextended('service-accounts:' || p_company_id::text, 0));

  SELECT count(*) INTO v_live
  FROM public.service_accounts
  WHERE company_id = p_company_id AND revoked_at IS NULL;
  IF v_live >= 25 THEN
    RAISE EXCEPTION 'SERVICE_ACCOUNT_LIMIT: a company has at most 25 live service accounts'
      USING ERRCODE = '54000';
  END IF;

  PERFORM set_config('nonox.actor_type', coalesce(p_actor_type, ''), true);
  PERFORM set_config('nonox.actor_label', coalesce(p_actor_label, ''), true);

  INSERT INTO public.service_accounts (company_id, name, sponsor_user_id, created_by)
  VALUES (p_company_id, btrim(p_name), p_sponsor_user_id, p_created_by)
  RETURNING * INTO v_row;

  RETURN v_row;
END;
$function$;
CREATE OR REPLACE FUNCTION public.create_service_account_key(p_company_id uuid, p_service_account_id uuid, p_key_hash text, p_key_prefix text, p_name text, p_scopes text[], p_mode text, p_read_only boolean, p_sod_acknowledged_at timestamp with time zone, p_created_by uuid, p_actor_type text DEFAULT NULL::text, p_actor_label text DEFAULT NULL::text)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_account public.service_accounts;
  v_live integer;
  v_key_id uuid;
BEGIN
  IF NOT public.service_account_actor_is_admin(p_company_id, p_created_by) THEN
    RAISE EXCEPTION 'SERVICE_ACCOUNT_ADMIN_REQUIRED: only an owner or admin may mint a service-account key'
      USING ERRCODE = '42501';
  END IF;
  IF p_scopes IS NULL OR cardinality(p_scopes) = 0 THEN
    RAISE EXCEPTION 'create_service_account_key: at least one scope is required'
      USING ERRCODE = '22023';
  END IF;

  -- The row lock serialises mints per account, so the key cap holds.
  SELECT * INTO v_account
  FROM public.service_accounts
  WHERE id = p_service_account_id AND company_id = p_company_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'SERVICE_ACCOUNT_NOT_FOUND: no such service account in this company'
      USING ERRCODE = 'P0002';
  END IF;
  IF v_account.revoked_at IS NOT NULL THEN
    RAISE EXCEPTION 'SERVICE_ACCOUNT_REVOKED: the service account is revoked'
      USING ERRCODE = '55000';
  END IF;
  IF NOT public.service_account_is_active(v_account.id) THEN
    RAISE EXCEPTION 'SERVICE_ACCOUNT_SUSPENDED: the sponsor is no longer an owner or admin of the company'
      USING ERRCODE = '55000';
  END IF;

  SELECT count(*) INTO v_live
  FROM public.api_keys
  WHERE service_account_id = v_account.id AND revoked_at IS NULL;
  IF v_live >= 5 THEN
    RAISE EXCEPTION 'SERVICE_ACCOUNT_KEY_LIMIT: a service account has at most 5 live keys'
      USING ERRCODE = '54000';
  END IF;

  PERFORM set_config('nonox.actor_type', coalesce(p_actor_type, ''), true);
  PERFORM set_config('nonox.actor_label', coalesce(p_actor_label, ''), true);

  INSERT INTO public.api_keys (
    user_id,
    company_id,
    key_hash,
    key_prefix,
    name,
    scopes,
    mode,
    service_account_id,
    sod_acknowledged_at,
    sod_acknowledged_by
  ) VALUES (
    v_account.sponsor_user_id,
    v_account.company_id,
    p_key_hash,
    p_key_prefix,
    COALESCE(nullif(btrim(p_name), ''), v_account.name),
    p_scopes,
    COALESCE(p_mode, 'live'),
    v_account.id,
    p_sod_acknowledged_at,
    CASE WHEN p_sod_acknowledged_at IS NULL THEN NULL ELSE p_created_by END
  )
  RETURNING id INTO v_key_id;

  INSERT INTO public.api_key_companies (api_key_id, company_id, access)
  VALUES (v_key_id, v_account.company_id, CASE WHEN p_read_only THEN 'read' ELSE 'write' END);

  RETURN v_key_id;
END;
$function$;
CREATE OR REPLACE FUNCTION public.delete_last_voucher(p_company_id uuid, p_entry_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_entry            record;
  v_period           record;
  v_max_voucher      integer;
  v_ref_count        integer;
  v_caller_role      text;
  v_snapshot         jsonb;
  v_lines_snapshot   jsonb;
  v_is_period_ib     boolean := false;
  v_claim_ids        uuid[];
  v_removed_payments jsonb := '[]'::jsonb;
  v_touched_invoices uuid[];
  v_register_effects jsonb := '{}'::jsonb;
  v_original_source_type text;
  v_original_source_id   uuid;
  v_row_id               uuid;
  v_row_entry_id         uuid;
  v_row_ignored          boolean;
  v_row_elsewhere        boolean := false;
  v_returned_tax_row_ids uuid[];
  v_tax_row_id           uuid;
  v_relinked_invoice_id  uuid;
  v_root_source_type     text;
  v_root_source_id       uuid;
  v_corrected_status     text;
  v_released_invoice_ids uuid[];
  v_lock_date            date;
BEGIN
  SELECT cm.role INTO v_caller_role
  FROM company_members cm
  WHERE cm.company_id = p_company_id
    AND cm.user_id = auth.uid();

  IF v_caller_role IS NULL OR v_caller_role NOT IN ('owner', 'admin') THEN
    RAISE EXCEPTION 'Only company owners and admins can delete vouchers';
  END IF;

  SELECT * INTO v_entry
  FROM journal_entries
  WHERE id = p_entry_id
    AND company_id = p_company_id
  FOR UPDATE;

  IF v_entry IS NULL THEN
    RAISE EXCEPTION 'Journal entry not found';
  END IF;

  IF v_entry.status NOT IN ('posted', 'draft') THEN
    RAISE EXCEPTION 'Only posted or draft entries can be deleted (current status: %)', v_entry.status;
  END IF;

  SELECT jsonb_agg(to_jsonb(l)) INTO v_lines_snapshot
  FROM journal_entry_lines l
  WHERE l.journal_entry_id = p_entry_id;

  v_snapshot := to_jsonb(v_entry) || jsonb_build_object('lines', COALESCE(v_lines_snapshot, '[]'::jsonb));

  IF v_entry.status = 'draft' THEN
    PERFORM set_config('nonox.allow_delete', 'true', true);

    UPDATE document_attachments
    SET journal_entry_id = NULL
    WHERE journal_entry_id = p_entry_id;

    DELETE FROM journal_entries WHERE id = p_entry_id;

    PERFORM set_config('nonox.allow_delete', '', true);

    INSERT INTO audit_log (user_id, company_id, action, table_name, record_id, actor_id, old_state, description)
    VALUES (
      v_entry.user_id,
      p_company_id,
      'DELETE',
      'journal_entries',
      p_entry_id,
      auth.uid(),
      v_snapshot,
      'Deleted draft journal entry (delete_last_voucher RPC, caller: ' || auth.uid() || ')'
    );

    RETURN jsonb_build_object(
      'deleted', true,
      'voucher_series', v_entry.voucher_series,
      'voucher_number', v_entry.voucher_number,
      'was_draft', true
    );
  END IF;

  SELECT * INTO v_period
  FROM fiscal_periods
  WHERE id = v_entry.fiscal_period_id
  FOR UPDATE;

  IF v_period.is_closed THEN
    RAISE EXCEPTION 'Cannot delete voucher in a closed fiscal period';
  END IF;

  IF v_period.locked_at IS NOT NULL THEN
    RAISE EXCEPTION 'Cannot delete voucher in a locked fiscal period';
  END IF;

  PERFORM 1 FROM voucher_sequences
  WHERE company_id = p_company_id
    AND fiscal_period_id = v_entry.fiscal_period_id
    AND voucher_series = v_entry.voucher_series
  FOR UPDATE;

  SELECT MAX(voucher_number) INTO v_max_voucher
  FROM journal_entries
  WHERE company_id = p_company_id
    AND fiscal_period_id = v_entry.fiscal_period_id
    AND voucher_series = v_entry.voucher_series
    AND status NOT IN ('cancelled', 'draft');

  IF v_entry.voucher_number != v_max_voucher THEN
    RAISE EXCEPTION 'Kan bara radera det sista verifikatet i serien. % har nummer % men senaste är %',
      v_entry.voucher_series, v_entry.voucher_number, v_max_voucher;
  END IF;

  SELECT COUNT(*) INTO v_ref_count
  FROM journal_entries
  WHERE company_id = p_company_id
    AND status != 'cancelled'
    AND (reverses_id = p_entry_id OR correction_of_id = p_entry_id);

  IF v_ref_count > 0 THEN
    RAISE EXCEPTION 'Cannot delete: other entries reference this voucher (% references)',
      v_ref_count;
  END IF;

  -- Half of a month end's currency revaluation pair is undone only whole,
  -- by a storno of each half on its own date: the two turn each other back
  -- across the month end, and the half left after a delete would stand
  -- alone (is_month_end_revaluation_half). A draft of one was deleted above
  -- as any draft is.
  IF public.is_month_end_revaluation_half(p_entry_id) THEN
    RAISE EXCEPTION 'Verifikatet är ena halvan av valutaomvärderingen per månadsskifte och dess återföring, som tar ut varandra över månadsskiftet, och raderas inte ensamt. Makulera båda verifikaten, vart och ett på sitt eget datum.'
      USING ERRCODE = 'P0001',
            HINT = 'fx_monthly_revaluation_pair',
            DETAIL = p_entry_id::text;
  END IF;

  -- The verifikat a K3 transition was booked with, which k3_transitions
  -- names once commit_k3_transition has posted it, is corrected by a storno
  -- (BFL 5 kap. 5 §), never deleted: the delete would take the transition
  -- and its split records with it (ON DELETE CASCADE) and leave the
  -- components the splits made on the assets (K3 35.18). The storno opens
  -- the transition again with its splits (see the file header).
  IF EXISTS (
    SELECT 1
    FROM k3_transitions t
    WHERE t.company_id = p_company_id
      AND t.journal_entry_id = p_entry_id
  ) THEN
    RAISE EXCEPTION 'JOURNAL_ENTRY_DELETE_K3_TRANSITION'
      USING ERRCODE = 'PT409',
            HINT = 'Reverse the transition voucher (storno): the transition opens again with its component splits and is booked again.',
            DETAIL = p_entry_id::text;
  END IF;

  -- The company's lock date, as enforce_company_lock_date reads it for a new
  -- verifikat. Read after the lock on the fiscal year's row above: see the
  -- file header.
  SELECT cs.bookkeeping_locked_through INTO v_lock_date
  FROM company_settings cs
  WHERE cs.company_id = p_company_id;

  IF v_lock_date IS NOT NULL AND v_entry.entry_date <= v_lock_date THEN
    RAISE EXCEPTION 'Bokföringen är låst t.o.m. %: använd rättelseverifikat (storno).', v_lock_date;
  END IF;

  -- A correction carries the pointer of the utlagg correctEntry moved off the
  -- original. Returned here, ahead of the register checks: they read a claim
  -- that names this verifikat as its own, refused when paid out and removed
  -- with the verifikat, and this claim's verifikat is the original again. A
  -- refusal further down rolls this back with everything else.
  IF v_entry.correction_of_id IS NOT NULL THEN
    UPDATE expense_claims
    SET journal_entry_id = v_entry.correction_of_id
    WHERE company_id = p_company_id
      AND journal_entry_id = p_entry_id;
  END IF;

  -- ===== Registers that hang on this verifikat (see the file header) =====
  -- Refusals first, mutations after: nothing below may change a row before
  -- every reason to refuse the whole delete has been checked.

  -- Utlagg, by the forward FK and by the entry's own source link (covers a
  -- failed back-link write). Locked: create_expense_payout_batch and
  -- settle_expense_claims_via_salary_run lock the same rows, so payout state
  -- cannot appear between this check and the delete.
  SELECT array_agg(c.id) INTO v_claim_ids
  FROM (
    SELECT ec.id
    FROM expense_claims ec
    WHERE ec.company_id = p_company_id
      AND (
        ec.journal_entry_id = p_entry_id
        OR (v_entry.source_type = 'expense_claim' AND ec.id = v_entry.source_id)
      )
    FOR UPDATE
  ) c;

  IF v_claim_ids IS NOT NULL THEN
    -- Money that has moved outranks the delete. Refuse here, while the
    -- verifikat still exists, instead of leaving a paid claim without one.
    IF EXISTS (
      SELECT 1 FROM expense_claims ec
      WHERE ec.id = ANY (v_claim_ids)
        AND (ec.status = 'paid' OR ec.payout_batch_id IS NOT NULL)
    ) THEN
      RAISE EXCEPTION 'Verifikatet kan inte raderas: utlägget är redan utbetalt eller ligger i en utbetalning. Ångra utbetalningen först.';
    END IF;

    -- Any payslip line, draft included: deleting a verifikat is not a request
    -- to change a salary run. The register's own delete handles a draft line.
    IF EXISTS (
      SELECT 1 FROM salary_line_items sli
      WHERE sli.source_expense_claim_id = ANY (v_claim_ids)
    ) THEN
      RAISE EXCEPTION 'Verifikatet kan inte raderas: utlägget ligger på ett lönebesked. Ta bort raden från lönebeskedet först.';
    END IF;
  END IF;

  -- Supplier payment rows on this entry, by FK. Removed by id and kept whole
  -- in the snapshot: the table has no audit trigger of its own.
  WITH removed AS (
    DELETE FROM supplier_invoice_payments sip
    WHERE sip.company_id = p_company_id
      AND sip.journal_entry_id = p_entry_id
    RETURNING sip.*
  )
  SELECT COALESCE(jsonb_agg(to_jsonb(r)), '[]'::jsonb) INTO v_removed_payments
  FROM removed r;

  -- Revert each invoice by exactly its removed share. An invoice whose
  -- payment verifikat this is but that has no payment row (cash payment:
  -- always a full payment) is reverted in full, as the TS sync does.
  WITH share AS (
    SELECT (p ->> 'supplier_invoice_id')::uuid AS invoice_id,
           SUM((p ->> 'amount')::numeric)      AS amount
    FROM jsonb_array_elements(v_removed_payments) p
    GROUP BY 1
  ),
  target AS (
    SELECT si.id,
           -- A row of an invoice below zero is negative (20261210002000):
           -- its revert stays on that side of zero, as every other does.
           CASE WHEN COALESCE(s.amount, si.paid_amount) < 0
                THEN LEAST(ROUND(si.paid_amount - COALESCE(s.amount, si.paid_amount), 2), 0)
                ELSE GREATEST(ROUND(si.paid_amount - COALESCE(s.amount, si.paid_amount), 2), 0)
           END AS new_paid
    FROM supplier_invoices si
    LEFT JOIN share s ON s.invoice_id = si.id
    WHERE si.company_id = p_company_id
      AND (s.invoice_id IS NOT NULL OR si.payment_journal_entry_id = p_entry_id)
    FOR UPDATE OF si
  ),
  reverted AS (
    UPDATE supplier_invoices si
    SET paid_amount      = t.new_paid,
        remaining_amount = ROUND(si.total - t.new_paid, 2),
        -- Back to what the row's own facts say. 'approved' only if someone
        -- attested it: a privately paid invoice is inserted as 'paid' and was
        -- never approved, so claiming 'approved' would invent an attest.
        status = CASE
          WHEN t.new_paid <> 0 THEN 'partially_paid'
          WHEN si.due_date IS NOT NULL AND si.due_date < CURRENT_DATE THEN 'overdue'
          WHEN si.approved_at IS NOT NULL THEN 'approved'
          ELSE 'registered'
        END,
        paid_at = CASE WHEN t.new_paid <> 0 THEN si.paid_at ELSE NULL END,
        payment_journal_entry_id = CASE
          WHEN si.payment_journal_entry_id = p_entry_id THEN NULL
          ELSE si.payment_journal_entry_id
        END,
        -- "Paid with private funds" describes a payment. With nothing paid
        -- it is no longer true, and the row is an ordinary unpaid invoice.
        paid_with_private_funds = CASE WHEN t.new_paid <> 0 THEN si.paid_with_private_funds ELSE false END
    FROM target t
    WHERE si.id = t.id
    RETURNING si.id
  )
  SELECT array_agg(id) INTO v_touched_invoices FROM reverted;

  -- Release the bank lines: the pointer FK clears itself on delete, but
  -- supplier_invoice_id / category / is_business do not, and they keep the
  -- line out of the inbox. Only lines tied to this entry or its payment rows.
  UPDATE transactions t
  SET journal_entry_id    = NULL,
      supplier_invoice_id = NULL,
      is_business         = NULL,
      category            = NULL
  WHERE t.company_id = p_company_id
    AND v_touched_invoices IS NOT NULL
    AND t.supplier_invoice_id = ANY (v_touched_invoices)
    AND (
      t.journal_entry_id = p_entry_id
      OR t.id IN (
        SELECT (p ->> 'transaction_id')::uuid
        FROM jsonb_array_elements(v_removed_payments) p
        WHERE p ->> 'transaction_id' IS NOT NULL
      )
    );

  -- Eligibility was settled above, under lock. salary_line_items is
  -- ON DELETE RESTRICT, so a line that appeared anyway still refuses here.
  IF v_claim_ids IS NOT NULL THEN
    DELETE FROM expense_claims ec
    WHERE ec.company_id = p_company_id
      AND ec.id = ANY (v_claim_ids);
  END IF;

  v_register_effects := jsonb_build_object(
    'removed_expense_claim_ids',       COALESCE(to_jsonb(v_claim_ids), '[]'::jsonb),
    'removed_supplier_payments',       v_removed_payments,
    'reverted_supplier_invoice_ids',   COALESCE(to_jsonb(v_touched_invoices), '[]'::jsonb)
  );
  v_snapshot := v_snapshot || jsonb_build_object('register_effects', v_register_effects);

  -- The original the rättelse chain starts from: the verifikat this storno
  -- reverses or this correction corrects, followed over correction_of_id to
  -- the one that corrects nothing, at most 10 hops counted from the
  -- verifikat the storno reverses or from this correction, as
  -- correctedOriginalOf (lib/core/bookkeeping/correction-chain.ts) walks it
  -- for the reversal hooks. A verifikat that is not a correction is its own
  -- root. A chain that does not end within the hops gives no root.
  IF COALESCE(v_entry.correction_of_id, v_entry.reverses_id) IS NOT NULL THEN
    WITH RECURSIVE chain AS (
      SELECT e.id, e.correction_of_id, e.source_type, e.source_id,
             CASE WHEN v_entry.correction_of_id IS NOT NULL THEN 1 ELSE 0 END AS hops
      FROM journal_entries e
      WHERE e.id = COALESCE(v_entry.correction_of_id, v_entry.reverses_id)
        AND e.company_id = p_company_id
      UNION ALL
      SELECT p.id, p.correction_of_id, p.source_type, p.source_id, c.hops + 1
      FROM chain c
      JOIN journal_entries p
        ON p.id = c.correction_of_id
       AND p.company_id = p_company_id
      WHERE c.hops < 10
    )
    SELECT c.source_type, c.source_id
    INTO v_root_source_type, v_root_source_id
    FROM chain c
    WHERE c.correction_of_id IS NULL
    LIMIT 1;
  END IF;

  IF v_entry.reverses_id IS NOT NULL THEN
    -- Deleting a storno brings its original back as posted. When the original
    -- booked a bank row, that row was released when it was un-booked (pointer,
    -- is_business and category cleared). Without the row the original is a
    -- posted verifikat its bank row does not know about: the row waits in
    -- Att bokfora and a second booking books the money twice.
    SELECT o.source_type, o.source_id
    INTO v_original_source_type, v_original_source_id
    FROM journal_entries o
    WHERE o.id = v_entry.reverses_id
      AND o.company_id = p_company_id;

    IF v_original_source_type = 'bank_transaction' AND v_original_source_id IS NOT NULL THEN
      SELECT t.id, t.journal_entry_id, t.is_ignored
      INTO v_row_id, v_row_entry_id, v_row_ignored
      FROM transactions t
      WHERE t.id = v_original_source_id
        AND t.company_id = p_company_id
      FOR UPDATE;

      IF v_row_id IS NOT NULL THEN
        v_row_elsewhere :=
          (v_row_entry_id IS NOT NULL AND v_row_entry_id <> v_entry.reverses_id)
          OR EXISTS (SELECT 1 FROM transaction_voucher_links l
                     WHERE l.transaction_id = v_row_id AND l.journal_entry_id <> v_entry.reverses_id)
          OR EXISTS (SELECT 1 FROM invoice_payments ip
                     WHERE ip.transaction_id = v_row_id AND ip.journal_entry_id IS DISTINCT FROM v_entry.reverses_id)
          OR EXISTS (SELECT 1 FROM supplier_invoice_payments sp
                     WHERE sp.transaction_id = v_row_id AND sp.journal_entry_id IS DISTINCT FROM v_entry.reverses_id);

        -- The row was booked again after the storno: bringing the original
        -- back would book the same money twice. Refused before anything moves.
        IF v_row_elsewhere THEN
          RAISE EXCEPTION 'Verifikatet kan inte raderas: bankraden som det makulerade verifikatet bokade är bokförd igen. Radera eller makulera den nya bokningen först.';
        END IF;
      END IF;
    END IF;

    -- The same for a supplier invoice: the original is its registration, or
    -- a correction of it, and the invoice was booked on another verifikat
    -- that stands since the storno (Bokför after the storno cleared the
    -- pointer). Bringing the original back would book the purchase twice.
    -- Refused before anything moves.
    IF v_original_source_type IN ('supplier_invoice_registered', 'correction')
       AND v_root_source_type = 'supplier_invoice_registered'
       AND v_root_source_id IS NOT NULL
       AND EXISTS (
         SELECT 1
         FROM supplier_invoices si
         JOIN journal_entries b
           ON b.id = si.registration_journal_entry_id
          AND b.company_id = p_company_id
          AND b.status = 'posted'
         WHERE si.id = v_root_source_id
           AND si.company_id = p_company_id
           AND si.registration_journal_entry_id <> v_entry.reverses_id
       ) THEN
      RAISE EXCEPTION 'Verifikatet kan inte raderas: leverantörsfakturan som det makulerade verifikatet bokade är bokförd igen. Radera eller makulera den nya bokningen först.';
    END IF;

    PERFORM set_config('nonox.allow_delete', 'true', true);
    UPDATE journal_entries
    SET status = 'posted', reversed_by_id = NULL
    WHERE id = v_entry.reverses_id
      AND company_id = p_company_id;

    -- The row follows its verifikat back, in the state the booking flows
    -- leave it in ('uncategorized' is the column default; the verifikat is the
    -- booking truth). A row the user ignored stays as the user left it.
    IF v_row_id IS NOT NULL AND v_row_entry_id IS NULL AND NOT COALESCE(v_row_ignored, false) THEN
      UPDATE transactions
      SET journal_entry_id = v_entry.reverses_id,
          is_business      = true,
          category         = 'uncategorized'
      WHERE id = v_row_id
        AND company_id = p_company_id
        AND journal_entry_id IS NULL;

      v_snapshot := jsonb_set(
        v_snapshot, '{register_effects,reanchored_transaction_id}', to_jsonb(v_row_id), true
      );
    END IF;

    -- A tax account booking ('tax_account', or 'system' from before that
    -- type) names its skattekonto row in source_id, and reverseEntry cleared
    -- the row's pointer. The row names the original again, and its proposal
    -- goes with the link as Koppla writes it. A row linked elsewhere or
    -- ignored since stays as it is. A 'system' verifikat that is not a tax
    -- account booking (a disposal, a component replacement) names no tax row
    -- and matches nothing.
    IF v_original_source_type IN ('tax_account', 'system') AND v_original_source_id IS NOT NULL THEN
      UPDATE skattekonto_transactions
      SET journal_entry_id           = v_entry.reverses_id,
          suggested_journal_entry_id = NULL,
          suggested_at               = NULL
      WHERE id = v_original_source_id
        AND company_id = p_company_id
        AND journal_entry_id IS NULL
        AND is_ignored = false
      RETURNING id INTO v_tax_row_id;

      IF v_tax_row_id IS NOT NULL THEN
        v_snapshot := jsonb_set(
          v_snapshot, '{register_effects,reanchored_tax_account_row_id}', to_jsonb(v_tax_row_id), true
        );
      END IF;
    END IF;

    -- A supplier invoice's registration names the invoice in source_id, and
    -- the storno cleared the invoice's pointer to it. The invoice names the
    -- original again, the pointer alone as Bokför's hand-back writes it. An
    -- invoice that names another verifikat (one that stands refused the
    -- delete above), or retired ('reversed': the undo of a failed
    -- registration), stays as it is. The original is the
    -- registration itself or a correction of it: the reversal hook follows a
    -- correction to its registration and clears the pointer the same way, so
    -- the invoice is the one the chain's root names.
    IF v_original_source_type IN ('supplier_invoice_registered', 'correction')
       AND v_root_source_type = 'supplier_invoice_registered'
       AND v_root_source_id IS NOT NULL THEN
      UPDATE supplier_invoices
      SET registration_journal_entry_id = v_entry.reverses_id
      WHERE id = v_root_source_id
        AND company_id = p_company_id
        AND registration_journal_entry_id IS NULL
        AND status <> 'reversed'
        AND reversed_at IS NULL
      RETURNING id INTO v_relinked_invoice_id;

      IF v_relinked_invoice_id IS NOT NULL THEN
        v_snapshot := jsonb_set(
          v_snapshot, '{register_effects,reanchored_supplier_invoice_id}', to_jsonb(v_relinked_invoice_id), true
        );
      END IF;
    END IF;
  END IF;

  -- #2364: a correction carries the bank anchors correctEntry moved off the
  -- original. Return them before the FKs drop them with the row (pointer:
  -- ON DELETE SET NULL, junction: ON DELETE CASCADE), so the original, once
  -- its storno is deleted too, still explains its bank rows.
  --
  -- It carries the pointers of the records it books the same way: the invoice
  -- (invoices.journal_entry_id, supplier_invoices.registration_journal_entry_id)
  -- and the inbox item it was booked from
  -- (invoice_inbox_items.created_journal_entry_id), all ON DELETE SET NULL.
  -- Returned to the original too, so each names the verifikat that books it
  -- once the storno is deleted as well. The utlagg went back above.
  IF v_entry.correction_of_id IS NOT NULL THEN
    UPDATE transactions
    SET journal_entry_id = v_entry.correction_of_id
    WHERE company_id = p_company_id
      AND journal_entry_id = p_entry_id;

    DELETE FROM transaction_voucher_links l
    WHERE l.company_id = p_company_id
      AND l.journal_entry_id = p_entry_id
      AND EXISTS (
        SELECT 1 FROM transaction_voucher_links x
        WHERE x.transaction_id = l.transaction_id
          AND x.journal_entry_id = v_entry.correction_of_id
      );

    UPDATE transaction_voucher_links
    SET journal_entry_id = v_entry.correction_of_id
    WHERE company_id = p_company_id
      AND journal_entry_id = p_entry_id;

    UPDATE invoices
    SET journal_entry_id = v_entry.correction_of_id
    WHERE company_id = p_company_id
      AND journal_entry_id = p_entry_id;

    -- A correction of a registration whose storno still stands: the
    -- registration stays reversed after this delete, and a supplier invoice
    -- never names a reversed registration (the reversal hook clears the
    -- pointer after a storno of it or of its correction). The invoice the
    -- registration was booked from (the chain root's source_id) names
    -- nothing instead, so it reads not booked and Bokför books it, and
    -- deleting the storno later hands it back (the storno branch above, by
    -- that same source_id). Any other invoice that names the correction is
    -- handed back to the verifikat it corrects, as before.
    SELECT o.status INTO v_corrected_status
    FROM journal_entries o
    WHERE o.id = v_entry.correction_of_id
      AND o.company_id = p_company_id;

    IF v_corrected_status IS DISTINCT FROM 'posted'
       AND v_root_source_type = 'supplier_invoice_registered'
       AND v_root_source_id IS NOT NULL THEN
      WITH released AS (
        UPDATE supplier_invoices
        SET registration_journal_entry_id = NULL
        WHERE id = v_root_source_id
          AND company_id = p_company_id
          AND registration_journal_entry_id = p_entry_id
        RETURNING id
      )
      SELECT array_agg(id) INTO v_released_invoice_ids FROM released;

      IF v_released_invoice_ids IS NOT NULL THEN
        v_snapshot := jsonb_set(
          v_snapshot, '{register_effects,released_supplier_invoice_ids}', to_jsonb(v_released_invoice_ids), true
        );
      END IF;
    END IF;

    UPDATE supplier_invoices
    SET registration_journal_entry_id = v_entry.correction_of_id
    WHERE company_id = p_company_id
      AND registration_journal_entry_id = p_entry_id;

    UPDATE invoice_inbox_items
    SET created_journal_entry_id = v_entry.correction_of_id
    WHERE company_id = p_company_id
      AND created_journal_entry_id = p_entry_id;

    -- The tax account rows the correction took over from the original
    -- (lib/skatteverket/handlers/tax-row-follows-correction.ts) go back the
    -- same way, the pointer alone as that move wrote it.
    WITH returned AS (
      UPDATE skattekonto_transactions
      SET journal_entry_id = v_entry.correction_of_id
      WHERE company_id = p_company_id
        AND journal_entry_id = p_entry_id
      RETURNING id
    )
    SELECT array_agg(id) INTO v_returned_tax_row_ids FROM returned;

    IF v_returned_tax_row_ids IS NOT NULL THEN
      v_snapshot := jsonb_set(
        v_snapshot, '{register_effects,returned_tax_account_row_ids}', to_jsonb(v_returned_tax_row_ids), true
      );
    END IF;
  END IF;

  v_is_period_ib := (v_period.opening_balance_entry_id = p_entry_id);
  IF v_is_period_ib THEN
    UPDATE fiscal_periods
    SET opening_balances_set = false
    WHERE id = v_entry.fiscal_period_id;

    UPDATE fiscal_periods
    SET opening_balance_entry_id = NULL
    WHERE id = v_entry.fiscal_period_id;
  END IF;

  UPDATE sie_imports
  SET opening_balance_entry_id = NULL
  WHERE opening_balance_entry_id = p_entry_id;

  PERFORM set_config('nonox.allow_delete', 'true', true);

  UPDATE document_attachments
  SET journal_entry_id = NULL
  WHERE journal_entry_id = p_entry_id;

  DELETE FROM journal_entries WHERE id = p_entry_id;

  PERFORM set_config('nonox.allow_delete', '', true);

  UPDATE voucher_sequences
  SET last_number = GREATEST(last_number - 1, 0)
  WHERE company_id = p_company_id
    AND fiscal_period_id = v_entry.fiscal_period_id
    AND voucher_series = v_entry.voucher_series;

  INSERT INTO audit_log (user_id, company_id, action, table_name, record_id, actor_id, old_state, description)
  VALUES (
    v_entry.user_id,
    p_company_id,
    'DELETE',
    'journal_entries',
    p_entry_id,
    auth.uid(),
    v_snapshot,
    'Deleted voucher ' || v_entry.voucher_series || v_entry.voucher_number ||
    CASE WHEN v_is_period_ib THEN ' (was period IB)' ELSE '' END ||
    ' (delete_last_voucher RPC, caller: ' || auth.uid() || ')'
  );

  RETURN jsonb_build_object(
    'deleted', true,
    'voucher_series', v_entry.voucher_series,
    'voucher_number', v_entry.voucher_number,
    'was_period_ib', v_is_period_ib
  );
END;
$function$;
CREATE OR REPLACE FUNCTION public.detach_underlag_duplicate(p_company_id uuid, p_document_id uuid, p_user_id uuid DEFAULT NULL::uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_jwt_role     text := coalesce(nullif(current_setting('request.jwt.claims', true), '')::jsonb ->> 'role', '');
  v_actor        uuid := COALESCE(p_user_id, auth.uid());
  v_caller_role  text;
  v_doc          record;
  v_entry        record;
  v_is_closed    boolean;
  v_locked_at    timestamptz;
  v_lock_date    date;
  v_siblings     integer;
  v_duplicates   integer;
  v_pinned_tx    uuid;
  v_pinned_si    uuid;
BEGIN
  IF v_jwt_role IN ('anon', 'authenticated') THEN
    IF NOT public.caller_is_company_member(p_company_id) THEN
      RAISE EXCEPTION 'unauthorized: caller is not a member of company %', p_company_id
        USING ERRCODE = '42501';
    END IF;
    -- A JWT caller can never act as someone else: p_user_id is only for
    -- service-role paths, which authenticate the user application-side.
    v_actor := auth.uid();
  END IF;

  SELECT cm.role INTO v_caller_role
  FROM company_members cm
  WHERE cm.company_id = p_company_id AND cm.user_id = v_actor;

  IF v_caller_role IS NULL OR v_caller_role NOT IN ('owner', 'admin', 'member') THEN
    RAISE EXCEPTION 'Endast användare med skrivbehörighet kan koppla bort underlag.';
  END IF;

  SELECT d.id, d.company_id, d.journal_entry_id, d.file_name, d.is_current_version, d.sha256_hash,
         d.link_struck_at
    INTO v_doc
    FROM public.document_attachments d
   WHERE d.id = p_document_id
     FOR UPDATE OF d;

  IF NOT FOUND OR v_doc.company_id <> p_company_id THEN
    RAISE EXCEPTION 'Underlaget hittades inte.';
  END IF;
  IF v_doc.journal_entry_id IS NULL THEN
    RAISE EXCEPTION 'Underlaget är inte kopplat till någon verifikation.';
  END IF;
  IF v_doc.is_current_version IS DISTINCT FROM true THEN
    RAISE EXCEPTION 'Endast den aktuella versionen av ett underlag kan kopplas bort.';
  END IF;
  -- A struck link stays where it was struck: clearing it would erase the
  -- strike (BFL 5 kap 9 §, enforce_document_link_strike).
  IF v_doc.link_struck_at IS NOT NULL THEN
    RAISE EXCEPTION 'Underlaget är struket från verifikationen och ligger kvar där som spår av rättelsen.';
  END IF;

  SELECT je.id, je.entry_date, je.status, je.fiscal_period_id, je.company_id AS entry_company_id
    INTO v_entry
    FROM public.journal_entries je
   WHERE je.id = v_doc.journal_entry_id
     FOR UPDATE OF je;

  IF NOT FOUND OR v_entry.entry_company_id <> p_company_id THEN
    RAISE EXCEPTION 'Verifikationen hittades inte.';
  END IF;

  IF v_entry.status <> 'posted' THEN
    RAISE EXCEPTION 'Underlag kan bara kopplas bort från bokförda verifikat.';
  END IF;

  SELECT fp.is_closed, fp.locked_at
    INTO v_is_closed, v_locked_at
    FROM public.fiscal_periods fp
   WHERE fp.id = v_entry.fiscal_period_id;

  IF v_is_closed OR v_locked_at IS NOT NULL THEN
    RAISE EXCEPTION 'Perioden är stängd eller låst: underlaget kan inte kopplas bort.';
  END IF;

  SELECT cs.bookkeeping_locked_through INTO v_lock_date
    FROM public.company_settings cs
   WHERE cs.company_id = p_company_id;

  IF v_lock_date IS NOT NULL AND v_entry.entry_date <= v_lock_date THEN
    RAISE EXCEPTION 'Bokföringen är låst t.o.m. %: underlaget kan inte kopplas bort.', v_lock_date;
  END IF;

  -- The verifikat must keep at least one anchored underlag (BFL 5 kap 7 par),
  -- and only a byte-identical duplicate may leave: a remaining sibling must
  -- carry the same immutable sha256_hash. Two different handlingar on one
  -- verifikation are each rakenskapsinformation and both stay. A struck
  -- sibling is not the verifikat's underlag, so it neither counts as the one
  -- that remains nor as the duplicate.
  SELECT count(*),
         count(*) FILTER (WHERE d.sha256_hash = v_doc.sha256_hash)
    INTO v_siblings, v_duplicates
  FROM public.document_attachments d
  WHERE d.journal_entry_id = v_doc.journal_entry_id
    AND d.company_id = p_company_id
    AND d.is_current_version = true
    AND d.link_struck_at IS NULL
    AND d.id <> v_doc.id;

  IF v_siblings = 0 THEN
    RAISE EXCEPTION 'Verifikationen skulle stå utan underlag: det sista underlaget kan inte kopplas bort. Ersätt det med en ny version i stället.';
  END IF;

  IF v_duplicates = 0 THEN
    RAISE EXCEPTION 'Underlaget är inte en dubblett: ingen identisk kopia finns kvar på verifikationen. Bara dubbletter kan kopplas bort.';
  END IF;

  -- A doc pinned to a bank transaction or serving as a supplier invoice's
  -- retained source document is replaced through those flows, never detached.
  SELECT t.id INTO v_pinned_tx
  FROM public.transactions t
  WHERE t.document_id = v_doc.id AND t.company_id = p_company_id
  LIMIT 1;
  IF v_pinned_tx IS NOT NULL THEN
    RAISE EXCEPTION 'Underlaget är kopplat till en banktransaktion och kan inte kopplas bort här. Byt transaktionens underlag i stället.';
  END IF;

  SELECT si.id INTO v_pinned_si
  FROM public.supplier_invoices si
  WHERE si.document_id = v_doc.id AND si.company_id = p_company_id
  LIMIT 1;
  IF v_pinned_si IS NOT NULL THEN
    RAISE EXCEPTION 'Underlaget är leverantörsfakturans originalunderlag och kan inte kopplas bort. Ersätt det med en ny version i stället.';
  END IF;

  -- Append-only audit FIRST: the carve-out below is only ever exercised in a
  -- transaction that has already recorded who detached what from where.
  -- company_id must be set explicitly: the audit_log SELECT policy filters on
  -- company_id IN user_company_ids(), so a NULL row is invisible to every
  -- reader (the exact delete_last_voucher defect 20260528120600 fixed).
  INSERT INTO public.audit_log
    (user_id, company_id, action, table_name, record_id, actor_id, old_state, new_state, description)
  VALUES
    (v_actor, p_company_id, 'UPDATE', 'document_attachments', v_doc.id, v_actor,
     jsonb_build_object('journal_entry_id', v_doc.journal_entry_id, 'company_id', p_company_id, 'file_name', v_doc.file_name),
     jsonb_build_object('journal_entry_id', NULL, 'company_id', p_company_id, 'file_name', v_doc.file_name),
     'Dubblett-underlag frånkopplat från verifikation (annat underlag kvarstår)');

  PERFORM set_config('nonox.allow_delete', 'true', true);

  UPDATE public.document_attachments
     SET journal_entry_id = NULL,
         journal_entry_line_id = NULL
   WHERE id = v_doc.id;

  PERFORM set_config('nonox.allow_delete', 'false', true);

  RETURN jsonb_build_object(
    'detached', true,
    'document_id', v_doc.id,
    'journal_entry_id', v_doc.journal_entry_id,
    'remaining_documents', v_siblings
  );
END;
$function$;
CREATE OR REPLACE FUNCTION public.dimension_retag_log_immutable()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
BEGIN
  -- Sandbox teardown removes the whole demo company; its retag log goes
  -- with it. Transaction-local flag, only set by cleanup_sandbox_user after
  -- its all-rows is_sandbox check, re-verified per row so the flag alone
  -- can never unlock a real company's log. UPDATE stays forbidden.
  IF TG_OP = 'DELETE'
     AND current_setting('nonox.sandbox_cleanup', true) = 'true'
     AND EXISTS (
       SELECT 1 FROM public.company_settings cs
       WHERE cs.company_id = OLD.company_id AND cs.is_sandbox = true
     ) THEN
    RETURN OLD;
  END IF;
  RAISE EXCEPTION 'dimension_retag_log är oföränderlig — rader kan inte ändras eller tas bort.';
END;
$function$;
CREATE OR REPLACE FUNCTION public.dividend_distributions_guard()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO 'public'
AS $function$
DECLARE
  v_dividend uuid;
  v_status text;
BEGIN
  IF pg_trigger_depth() > 1 OR current_setting('nonox.allow_delete', true) = 'true' THEN
    RETURN CASE WHEN TG_OP = 'DELETE' THEN OLD ELSE NEW END;
  END IF;
  v_dividend := CASE WHEN TG_OP = 'DELETE' THEN OLD.dividend_id ELSE NEW.dividend_id END;
  SELECT status INTO v_status FROM public.dividends WHERE id = v_dividend;
  IF v_status IS DISTINCT FROM 'decided' THEN
    RAISE EXCEPTION 'DIVIDEND_FROZEN: the split of a booked dividend never changes'
      USING ERRCODE = 'check_violation';
  END IF;
  IF TG_OP = 'UPDATE' AND NEW.dividend_id IS DISTINCT FROM OLD.dividend_id THEN
    SELECT status INTO v_status FROM public.dividends WHERE id = OLD.dividend_id;
    IF v_status IS DISTINCT FROM 'decided' THEN
      RAISE EXCEPTION 'DIVIDEND_FROZEN: the split of a booked dividend never changes'
        USING ERRCODE = 'check_violation';
    END IF;
  END IF;
  RETURN CASE WHEN TG_OP = 'DELETE' THEN OLD ELSE NEW END;
END;
$function$;
CREATE OR REPLACE FUNCTION public.dividends_guard()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO 'public'
AS $function$
BEGIN
  IF pg_trigger_depth() > 1 OR current_setting('nonox.allow_delete', true) = 'true' THEN
    RETURN CASE WHEN TG_OP = 'DELETE' THEN OLD ELSE NEW END;
  END IF;
  IF TG_OP = 'DELETE' THEN
    RAISE EXCEPTION 'DIVIDEND_APPEND_ONLY: a dividend is cancelled, never deleted'
      USING ERRCODE = 'check_violation';
  END IF;
  IF NEW.company_id IS DISTINCT FROM OLD.company_id
     OR NEW.created_by IS DISTINCT FROM OLD.created_by
     OR NEW.created_at IS DISTINCT FROM OLD.created_at
     OR NEW.origin IS DISTINCT FROM OLD.origin THEN
    RAISE EXCEPTION 'DIVIDEND_APPEND_ONLY: who and where a dividend came from never change'
      USING ERRCODE = 'check_violation';
  END IF;
  -- A storno once recorded stays, and only the cancellation records one.
  IF (OLD.decision_reversal_entry_id IS NOT NULL AND NEW.decision_reversal_entry_id IS DISTINCT FROM OLD.decision_reversal_entry_id)
     OR (OLD.payout_reversal_entry_id IS NOT NULL AND NEW.payout_reversal_entry_id IS DISTINCT FROM OLD.payout_reversal_entry_id) THEN
    RAISE EXCEPTION 'DIVIDEND_FROZEN: the storno of a cancelled dividend never changes'
      USING ERRCODE = 'check_violation';
  END IF;
  IF (NEW.decision_reversal_entry_id IS DISTINCT FROM OLD.decision_reversal_entry_id
      OR NEW.payout_reversal_entry_id IS DISTINCT FROM OLD.payout_reversal_entry_id)
     AND NOT (OLD.status IN ('booked', 'paid') AND NEW.status = 'cancelled') THEN
    RAISE EXCEPTION 'DIVIDEND_STATUS_INVALID: a storno is recorded only when a booked dividend is cancelled'
      USING ERRCODE = 'check_violation';
  END IF;
  -- Cancelling a booked or paid dividend: the stornos of what it posted are
  -- recorded in the same write. A ledger record posted nothing of its own.
  IF OLD.status IN ('booked', 'paid') AND NEW.status = 'cancelled' THEN
    IF OLD.origin = 'register' AND NOT (
         OLD.decision_entry_id IS NOT NULL
         AND NEW.decision_reversal_entry_id IS NOT NULL
         AND (OLD.status = 'booked' OR (OLD.payout_entry_id IS NOT NULL AND NEW.payout_reversal_entry_id IS NOT NULL))
       ) THEN
      RAISE EXCEPTION 'DIVIDEND_STATUS_INVALID: a booked dividend is cancelled only with the stornos of its verifikat'
        USING ERRCODE = 'check_violation';
    END IF;
  ELSE
    -- A booking claims its step first (decided -> booked, booked -> paid) and
    -- writes the verifikat id after the engine posted it, so two approvals
    -- racing each other cannot both post. A claim whose posting failed (no
    -- verifikat id yet) is released back one step; nothing else goes back.
    IF OLD.status = 'paid' AND NEW.status IS DISTINCT FROM OLD.status
       AND NOT (NEW.status = 'booked' AND OLD.payout_entry_id IS NULL AND OLD.origin = 'register') THEN
      RAISE EXCEPTION 'DIVIDEND_STATUS_INVALID: a paid dividend does not change status'
        USING ERRCODE = 'check_violation';
    END IF;
    IF OLD.status = 'cancelled' AND NEW.status IS DISTINCT FROM OLD.status THEN
      RAISE EXCEPTION 'DIVIDEND_STATUS_INVALID: a cancelled dividend does not change status'
        USING ERRCODE = 'check_violation';
    END IF;
    IF OLD.status = 'booked' AND NEW.status NOT IN ('booked', 'paid')
       AND NOT (NEW.status = 'decided' AND OLD.decision_entry_id IS NULL AND OLD.origin = 'register') THEN
      RAISE EXCEPTION 'DIVIDEND_STATUS_INVALID: a booked dividend can only be paid'
        USING ERRCODE = 'check_violation';
    END IF;
  END IF;
  IF OLD.status <> 'decided' AND NEW.status <> 'decided' THEN
    IF NEW.decided_on IS DISTINCT FROM OLD.decided_on
       OR NEW.decided_by IS DISTINCT FROM OLD.decided_by
       OR NEW.share_class_ids IS DISTINCT FROM OLD.share_class_ids
       OR NEW.amount_per_share IS DISTINCT FROM OLD.amount_per_share
       OR NEW.total_amount IS DISTINCT FROM OLD.total_amount
       OR NEW.record_date IS DISTINCT FROM OLD.record_date
       OR NEW.record_date_basis IS DISTINCT FROM OLD.record_date_basis
       OR NEW.payment_date IS DISTINCT FROM OLD.payment_date
       OR NEW.source_account IS DISTINCT FROM OLD.source_account
       OR NEW.prudence_confirmed IS DISTINCT FROM OLD.prudence_confirmed
       OR NEW.equity_check IS DISTINCT FROM OLD.equity_check
       OR (OLD.decision_entry_id IS NOT NULL AND NEW.decision_entry_id IS DISTINCT FROM OLD.decision_entry_id)
       OR (OLD.decision_id IS NOT NULL AND NEW.decision_id IS DISTINCT FROM OLD.decision_id)
       OR (OLD.payout_entry_id IS NOT NULL AND NEW.payout_entry_id IS DISTINCT FROM OLD.payout_entry_id)
       OR (OLD.payout_entry_id IS NOT NULL AND NEW.paid_on IS DISTINCT FROM OLD.paid_on) THEN
      RAISE EXCEPTION 'DIVIDEND_FROZEN: a booked dividend keeps its decision; correct the verifikat by storno'
        USING ERRCODE = 'check_violation';
    END IF;
  END IF;
  RETURN NEW;
END;
$function$;
CREATE OR REPLACE FUNCTION public.enforce_asset_opening_after_depreciation()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
BEGIN
  IF coalesce(current_setting('nonox.asset_components_sync', true), '') = 'on' THEN
    RETURN NEW;
  END IF;
  IF EXISTS (
    SELECT 1 FROM public.depreciation_schedules ds
    WHERE ds.asset_id = OLD.id AND ds.company_id = OLD.company_id
      AND ds.journal_entry_id IS NOT NULL
  ) OR EXISTS (
    SELECT 1
      FROM public.asset_value_adjustments v
      JOIN public.journal_entries je ON je.id = v.journal_entry_id AND je.status = 'posted'
     WHERE v.asset_id = OLD.id AND v.company_id = OLD.company_id
  ) THEN
    RAISE EXCEPTION 'ASSET_CORRECTION_BLOCKED' USING ERRCODE = 'PT409';
  END IF;
  RETURN NEW;
END;
$function$;
CREATE OR REPLACE FUNCTION public.enforce_dimension_registry_guards()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_budget text;
BEGIN
  IF TG_OP = 'UPDATE' THEN
    IF NEW.sie_dim_no <> OLD.sie_dim_no THEN
      RAISE EXCEPTION 'Dimensionsnumret kan inte ändras (rader är taggade med numret).';
    END IF;
    IF NEW.is_system <> OLD.is_system THEN
      RAISE EXCEPTION 'is_system kan inte ändras.';
    END IF;
    RETURN NEW;
  END IF;

  -- DELETE
  -- Sandbox teardown deletes the entire company; its registry rows go with
  -- it. Transaction-local flag, only set by cleanup_sandbox_user after its
  -- is_sandbox check, plus a per-row re-verification (same pattern as
  -- audit_log_immutable) so the flag alone can never unlock a real
  -- company's registry. cleanup_sandbox_user deletes these rows explicitly
  -- while company_settings still exists; the re-check would fail mid-cascade
  -- once that row is gone.
  IF current_setting('nonox.sandbox_cleanup', true) = 'true'
     AND EXISTS (
       SELECT 1 FROM public.company_settings cs
       WHERE cs.company_id = OLD.company_id AND cs.is_sandbox = true
     ) THEN
    RETURN OLD;
  END IF;
  IF OLD.is_system THEN
    RAISE EXCEPTION 'Systemdimensionen % (%) kan inte tas bort: avaktivera den istället.',
      OLD.sie_dim_no, OLD.name;
  END IF;
  IF EXISTS (
    SELECT 1
    FROM public.journal_entries je
    JOIN public.journal_entry_lines jel ON jel.journal_entry_id = je.id
    WHERE je.company_id = OLD.company_id
      AND je.status IN ('posted', 'reversed')
      AND jel.dimensions ? OLD.sie_dim_no::text
  ) THEN
    RAISE EXCEPTION 'Dimensionen % (%) används på bokförda verifikat och kan inte tas bort: avaktivera den istället.',
      OLD.sie_dim_no, OLD.name;
  END IF;
  -- Same destructive window as enforce_dimension_value_retention.
  IF coalesce(current_setting('nonox.allow_delete', true), '') <> 'true' THEN
    SELECT b.name INTO v_budget
    FROM public.budget_lines bl
    JOIN public.budgets b ON b.id = bl.budget_id
    WHERE bl.company_id = OLD.company_id
      AND bl.dimensions ? OLD.sie_dim_no::text
    ORDER BY b.name
    LIMIT 1;
  END IF;
  IF v_budget IS NOT NULL THEN
    RAISE EXCEPTION 'Dimensionen % (%) används i budgeten "%" och kan inte tas bort: avaktivera den istället.',
      OLD.sie_dim_no, OLD.name, v_budget;
  END IF;
  RETURN OLD;
END;
$function$;
CREATE OR REPLACE FUNCTION public.enforce_dimension_value_retention()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_dim_no int;
  v_budget text;
BEGIN
  SELECT d.sie_dim_no INTO v_dim_no
  FROM public.dimensions d
  WHERE d.id = OLD.dimension_id;

  IF v_dim_no IS NULL THEN
    -- Parent dimension row already gone (same-statement cascade edge): the
    -- registry guard checked the dimension's number before it went. This is
    -- also how the sandbox teardown reaches values (DELETE FROM dimensions),
    -- so its demo budget lines never block it.
    RETURN OLD;
  END IF;

  IF EXISTS (
    SELECT 1
    FROM public.journal_entries je
    JOIN public.journal_entry_lines jel ON jel.journal_entry_id = je.id
    WHERE je.company_id = OLD.company_id
      AND je.status IN ('posted', 'reversed')
      AND jel.dimensions ->> v_dim_no::text = OLD.code
  ) THEN
    RAISE EXCEPTION 'Värdet "%" används på bokförda verifikat och kan inte tas bort: arkivera det istället.',
      OLD.code;
  END IF;

  -- A budget line keeps its tag as text, like a journal line. Inside the
  -- destructive window (nonox.allow_delete: reset_fiscal_year and
  -- undo_sie_import removing the values an import created) the budget does
  -- not stop the removal: the tag stays on the line, and the re-import that
  -- usually follows creates the same code again.
  IF coalesce(current_setting('nonox.allow_delete', true), '') <> 'true' THEN
    SELECT b.name INTO v_budget
    FROM public.budget_lines bl
    JOIN public.budgets b ON b.id = bl.budget_id
    WHERE bl.company_id = OLD.company_id
      AND bl.dimensions ->> v_dim_no::text = OLD.code
    ORDER BY b.name
    LIMIT 1;
  END IF;
  IF v_budget IS NOT NULL THEN
    RAISE EXCEPTION 'Värdet "%" används i budgeten "%" och kan inte tas bort: arkivera det istället.',
      OLD.code, v_budget;
  END IF;

  RETURN OLD;
END;
$function$;
CREATE OR REPLACE FUNCTION public.enforce_document_journal_entry_immutability()
 RETURNS trigger
 LANGUAGE plpgsql
AS $function$
BEGIN
  IF current_setting('nonox.allow_delete', true) = 'true' THEN
    RETURN NEW;
  END IF;

  -- Correction relink: set ONLY by relink_documents_to_correction() after it
  -- has validated the correction chain. It moves journal_entry_id uuid -> uuid
  -- and clears journal_entry_line_id to NULL. Both are allowed only here, and
  -- only as long as journal_entry_id is not itself cleared (a NULL there would
  -- be a soft-delete bypass of BFL 7 kap 2 §).
  IF current_setting('nonox.allow_correction_relink', true) = 'true'
     AND NEW.journal_entry_id IS NOT NULL THEN
    RETURN NEW;
  END IF;

  -- journal_entry_id: once set, cannot be cleared or re-pointed.
  IF OLD.journal_entry_id IS NOT NULL
     AND NEW.journal_entry_id IS DISTINCT FROM OLD.journal_entry_id THEN
    RAISE EXCEPTION
      'BFL_DOCUMENT_IMMUTABILITY: cannot clear or change journal_entry_id on document % once set (BFL 5 kap 6 §). Reverse the journal entry first.',
      OLD.id;
  END IF;

  -- journal_entry_line_id: same durability. Setting it from NULL -> uuid (a
  -- later, more precise link) stays allowed; clearing or re-pointing a set
  -- value is blocked, status-independent.
  IF OLD.journal_entry_line_id IS NOT NULL
     AND NEW.journal_entry_line_id IS DISTINCT FROM OLD.journal_entry_line_id THEN
    RAISE EXCEPTION
      'BFL_DOCUMENT_IMMUTABILITY: cannot clear or change journal_entry_line_id on document % once set (BFL 5 kap 6 §).',
      OLD.id;
  END IF;

  RETURN NEW;
END;
$function$;
CREATE OR REPLACE FUNCTION public.enforce_document_link_strike()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_jwt_role text := coalesce(nullif(current_setting('request.jwt.claims', true), '')::jsonb ->> 'role', '');
  v_entry record;
  v_period record;
  v_lock_date date;
  v_copy record;
BEGIN
  -- A strike is made on the row of a linked document, by the rules below,
  -- never written with a new row: an inserted one would carry whatever who,
  -- when and verifikat the writer chose.
  IF TG_OP = 'INSERT' THEN
    IF NEW.link_struck_at IS NOT NULL OR NEW.link_struck_by IS NOT NULL
       OR NEW.link_struck_reason IS NOT NULL OR NEW.link_struck_copy_id IS NOT NULL THEN
      RAISE EXCEPTION 'DOC_STRIKE_NOT_LINKED: a document is struck on its own row once it is linked, never inserted struck';
    END IF;
    RETURN NEW;
  END IF;

  -- The carve-outs that own the whole row (delete_last_voucher, the resets).
  -- One that takes the document off its verifikat ends the link the strike
  -- was about, so the strike ends with it and the document is a plain one
  -- again; the audit row of this update keeps both.
  IF current_setting('nonox.allow_delete', true) = 'true' THEN
    IF NEW.journal_entry_id IS NULL AND OLD.link_struck_at IS NOT NULL THEN
      NEW.link_struck_at := NULL;
      NEW.link_struck_by := NULL;
      NEW.link_struck_reason := NULL;
      NEW.link_struck_copy_id := NULL;
    END IF;
    RETURN NEW;
  END IF;

  IF OLD.link_struck_at IS NOT NULL THEN
    IF NEW.link_struck_at IS DISTINCT FROM OLD.link_struck_at
       OR NEW.link_struck_by IS DISTINCT FROM OLD.link_struck_by
       OR NEW.link_struck_reason IS DISTINCT FROM OLD.link_struck_reason
       OR NEW.link_struck_copy_id IS DISTINCT FROM OLD.link_struck_copy_id THEN
      RAISE EXCEPTION 'DOC_STRIKE_PERMANENT: the struck link of document % cannot change (BFL 5 kap 9 §)', OLD.id;
    END IF;
    -- A new version would put the wrong underlag back on the verifikat,
    -- unstruck, and take the strike out of the current versions.
    IF NEW.is_current_version IS DISTINCT FROM OLD.is_current_version
       OR NEW.superseded_by_id IS DISTINCT FROM OLD.superseded_by_id THEN
      RAISE EXCEPTION 'DOC_STRIKE_PERMANENT: document % has a struck link and keeps its place; attach the right underlag as a document of its own', OLD.id;
    END IF;
    -- The strike belongs to the verifikat it was made on: the link stays
    -- there, even where a correction's relink could move it.
    IF NEW.journal_entry_id IS DISTINCT FROM OLD.journal_entry_id
       OR NEW.journal_entry_line_id IS DISTINCT FROM OLD.journal_entry_line_id THEN
      RAISE EXCEPTION 'DOC_STRIKE_PERMANENT: document % has a struck link and stays on the verifikat it was struck from', OLD.id;
    END IF;
    RETURN NEW;
  END IF;

  IF NEW.link_struck_at IS NULL THEN
    RETURN NEW;
  END IF;

  -- A new strike: of a link, on the current version, moving nothing.
  IF OLD.journal_entry_id IS NULL THEN
    RAISE EXCEPTION 'DOC_STRIKE_NOT_LINKED: document % is on no verifikat', OLD.id;
  END IF;
  IF NEW.journal_entry_id IS DISTINCT FROM OLD.journal_entry_id
     OR NEW.journal_entry_line_id IS DISTINCT FROM OLD.journal_entry_line_id THEN
    RAISE EXCEPTION 'DOC_STRIKE_NOT_LINKED: a strike leaves document % on its verifikat', OLD.id;
  END IF;
  IF OLD.is_current_version IS DISTINCT FROM true OR NEW.is_current_version IS DISTINCT FROM true THEN
    RAISE EXCEPTION 'DOC_STRIKE_NOT_CURRENT: only the current version of document % can be struck', OLD.id;
  END IF;

  SELECT je.status, je.entry_date, je.fiscal_period_id
    INTO v_entry
    FROM public.journal_entries je
   WHERE je.id = OLD.journal_entry_id
     AND je.company_id = OLD.company_id;
  IF NOT FOUND OR v_entry.status IS DISTINCT FROM 'posted' THEN
    RAISE EXCEPTION 'DOC_STRIKE_NOT_POSTED: document % is not on a posted verifikat', OLD.id;
  END IF;

  -- The window of a rättelse in the same verifikat: past a close, a lock or
  -- the lock date the verifikation stays as it is.
  SELECT fp.is_closed, fp.locked_at
    INTO v_period
    FROM public.fiscal_periods fp
   WHERE fp.id = v_entry.fiscal_period_id;
  IF coalesce(v_period.is_closed, false) OR v_period.locked_at IS NOT NULL THEN
    RAISE EXCEPTION 'DOC_STRIKE_PERIOD_LOCKED: the verifikat of document % is in a closed or locked period', OLD.id;
  END IF;
  SELECT cs.bookkeeping_locked_through
    INTO v_lock_date
    FROM public.company_settings cs
   WHERE cs.company_id = OLD.company_id;
  IF v_lock_date IS NOT NULL AND v_entry.entry_date <= v_lock_date THEN
    RAISE EXCEPTION 'DOC_STRIKE_PERIOD_LOCKED: the books are locked through % and the verifikat of document % is dated before that', v_lock_date, OLD.id;
  END IF;

  IF btrim(coalesce(NEW.link_struck_reason, '')) = '' THEN
    RAISE EXCEPTION 'DOC_STRIKE_REASON_REQUIRED: say why the link of document % is struck', OLD.id;
  END IF;

  -- Who: a person in a session strikes as themselves; a server-side caller
  -- (no user in its claims) names the person it acts for. Either way a
  -- member of the company.
  IF v_jwt_role IN ('anon', 'authenticated') THEN
    NEW.link_struck_by := auth.uid();
  END IF;
  IF NEW.link_struck_by IS NULL OR NOT EXISTS (
    SELECT 1 FROM public.company_members cm
     WHERE cm.company_id = OLD.company_id
       AND cm.user_id = NEW.link_struck_by
  ) THEN
    RAISE EXCEPTION 'DOC_STRIKE_ACTOR_REQUIRED: a strike names a member of the company as the person who made it';
  END IF;
  -- When: the database's clock, not the caller's.
  NEW.link_struck_at := now();

  -- A document a register holds as its own underlag is changed through that
  -- register, never struck here (as for detach_underlag_duplicate).
  IF EXISTS (
    SELECT 1 FROM public.transactions t
     WHERE t.document_id = OLD.id AND t.company_id = OLD.company_id
  ) THEN
    RAISE EXCEPTION 'DOC_STRIKE_PINNED: document % is the underlag of a bank transaction', OLD.id;
  END IF;
  IF EXISTS (
    SELECT 1 FROM public.supplier_invoices si
     WHERE si.document_id = OLD.id AND si.company_id = OLD.company_id
  ) THEN
    RAISE EXCEPTION 'DOC_STRIKE_PINNED: document % is the original underlag of a supplier invoice', OLD.id;
  END IF;

  -- The copy the right verifikat got: the same bytes, the company's own, on
  -- another posted verifikat, itself not struck.
  IF NEW.link_struck_copy_id IS NOT NULL THEN
    SELECT c.company_id, c.sha256_hash, c.journal_entry_id, c.is_current_version, c.link_struck_at,
           je.status AS entry_status
      INTO v_copy
      FROM public.document_attachments c
      LEFT JOIN public.journal_entries je
        ON je.id = c.journal_entry_id
       AND je.company_id = c.company_id
     WHERE c.id = NEW.link_struck_copy_id;
    IF NOT FOUND
       OR v_copy.company_id IS DISTINCT FROM OLD.company_id
       OR v_copy.sha256_hash IS DISTINCT FROM OLD.sha256_hash
       OR v_copy.journal_entry_id IS NULL
       OR v_copy.journal_entry_id = OLD.journal_entry_id
       OR v_copy.entry_status IS DISTINCT FROM 'posted'
       OR v_copy.is_current_version IS DISTINCT FROM true
       OR v_copy.link_struck_at IS NOT NULL THEN
      RAISE EXCEPTION 'DOC_STRIKE_COPY_INVALID: the copy named for document % is not the same underlag on another posted verifikat', OLD.id;
    END IF;
  END IF;

  RETURN NEW;
END;
$function$;
CREATE OR REPLACE FUNCTION public.enforce_document_metadata_immutability()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_entry_status text;
  v_allow_supersede boolean;
  v_allow_relink boolean;
BEGIN
  IF current_setting('nonox.allow_delete', true) = 'true' THEN
    RETURN NEW;
  END IF;

  v_allow_supersede := current_setting('nonox.allow_supersede', true) = 'true';
  v_allow_relink := current_setting('nonox.allow_correction_relink', true) = 'true';

  IF OLD.journal_entry_id IS NULL THEN
    RETURN NEW;
  END IF;

  SELECT status INTO v_entry_status
  FROM public.journal_entries
  WHERE id = OLD.journal_entry_id;

  IF v_entry_status IS NULL OR v_entry_status NOT IN ('posted', 'reversed') THEN
    RETURN NEW;
  END IF;

  -- Even with allow_supersede or allow_correction_relink, every field other
  -- than the ones each narrow bypass covers remains immutable. A session
  -- that obtains a GUC (e.g. via SQL injection) still cannot mutate
  -- sha256_hash, storage_path, or any other field the BFL 7 kap audit trail
  -- depends on.
  IF NEW.file_name              IS DISTINCT FROM OLD.file_name
     OR NEW.storage_path        IS DISTINCT FROM OLD.storage_path
     OR NEW.file_size_bytes     IS DISTINCT FROM OLD.file_size_bytes
     OR NEW.mime_type           IS DISTINCT FROM OLD.mime_type
     OR NEW.sha256_hash         IS DISTINCT FROM OLD.sha256_hash
     OR NEW.upload_source       IS DISTINCT FROM OLD.upload_source
     OR NEW.digitization_date   IS DISTINCT FROM OLD.digitization_date
     OR NEW.uploaded_by         IS DISTINCT FROM OLD.uploaded_by
     OR NEW.version             IS DISTINCT FROM OLD.version
     OR NEW.original_id         IS DISTINCT FROM OLD.original_id
     OR (NOT v_allow_relink
         AND (NEW.journal_entry_id      IS DISTINCT FROM OLD.journal_entry_id
              OR NEW.journal_entry_line_id IS DISTINCT FROM OLD.journal_entry_line_id))
  THEN
    INSERT INTO public.audit_log (user_id, company_id, action, table_name, record_id, description)
    VALUES (OLD.user_id, OLD.company_id, 'SECURITY_EVENT', 'document_attachments', OLD.id,
      'Blocked metadata or link modification of document linked to ' || v_entry_status || ' entry ' || OLD.journal_entry_id);

    RAISE EXCEPTION 'Cannot modify metadata or journal entry link of document linked to a % journal entry (BFL 7 kap)', v_entry_status;
  END IF;

  -- is_current_version and superseded_by_id may only be changed under the
  -- supersede GUC. Without it, those flips are also blocked.
  IF NOT v_allow_supersede
     AND (NEW.is_current_version IS DISTINCT FROM OLD.is_current_version
          OR NEW.superseded_by_id IS DISTINCT FROM OLD.superseded_by_id)
  THEN
    INSERT INTO public.audit_log (user_id, company_id, action, table_name, record_id, description)
    VALUES (OLD.user_id, OLD.company_id, 'SECURITY_EVENT', 'document_attachments', OLD.id,
      'Blocked is_current_version/superseded_by_id flip without supersede GUC on document linked to ' || v_entry_status || ' entry ' || OLD.journal_entry_id);

    RAISE EXCEPTION 'Cannot modify is_current_version of document linked to a % journal entry without supersede GUC (BFL 7 kap)', v_entry_status;
  END IF;

  RETURN NEW;
END;
$function$;
CREATE OR REPLACE FUNCTION public.enforce_invoice_delivery_immutability()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'public'
AS $function$
BEGIN
  IF TG_OP = 'DELETE' THEN
    -- Sandbox teardown (cleanup_sandbox_user) removes the whole demo
    -- company; without this the DELETE is silently swallowed (RETURN NULL
    -- plus a SECURITY_EVENT audit row) and the companies FK blocks the
    -- teardown. Same transaction-local flag plus per-row sandbox
    -- re-verification as the other guards in 20260807130000.
    IF current_setting('nonox.sandbox_cleanup', true) = 'true'
      AND EXISTS (
        SELECT 1 FROM public.company_settings cs
        WHERE cs.company_id = OLD.company_id AND cs.is_sandbox = true
      )
    THEN
      RETURN OLD;
    END IF;

    IF OLD.status = 'preparing'
      AND OLD.created_at <= now() - interval '15 minutes'
    THEN
      RETURN OLD;
    END IF;

    INSERT INTO public.audit_log (
      user_id, company_id, action, table_name, record_id, actor_id,
      old_state, description
    ) VALUES (
      OLD.user_id, OLD.company_id, 'SECURITY_EVENT', 'invoice_deliveries',
      OLD.id, auth.uid(), public.invoice_delivery_audit_state(OLD),
      'Blocked deletion of immutable invoice delivery history.'
    );
    RETURN NULL;
  END IF;

  IF OLD.status = 'preparing' THEN
    IF NEW.status <> 'pending'
      OR NEW.company_id IS DISTINCT FROM OLD.company_id
      OR NEW.user_id IS DISTINCT FROM OLD.user_id
      OR NEW.invoice_id IS DISTINCT FROM OLD.invoice_id
      OR NEW.channel IS DISTINCT FROM OLD.channel
      OR NEW.provider IS NOT NULL
      OR NEW.provider_message_id IS NOT NULL
      OR NEW.provider_status IS NOT NULL
      OR NEW.provider_status_at IS NOT NULL
      OR NEW.provider_status_detail IS NOT NULL
      OR NEW.provider_recipient_statuses <> '{}'::jsonb
      OR NEW.error_code IS NOT NULL
      OR NEW.sent_at IS NOT NULL
      OR NEW.failed_at IS NOT NULL
      OR NEW.retention_expires_at IS DISTINCT FROM OLD.retention_expires_at
      OR NEW.pii_redacted_at IS NOT NULL
      OR NEW.created_at IS DISTINCT FROM OLD.created_at
    THEN
      RAISE EXCEPTION 'preparing invoice delivery may only capture its pending payload'
        USING ERRCODE = '23514';
    END IF;
    RETURN NEW;
  END IF;

  IF OLD.status = 'pending' THEN
    IF NEW.status NOT IN ('sent', 'failed') THEN
      RAISE EXCEPTION 'pending invoice delivery may only transition to sent or failed'
        USING ERRCODE = '23514';
    END IF;

    IF NEW.company_id IS DISTINCT FROM OLD.company_id
      OR NEW.user_id IS DISTINCT FROM OLD.user_id
      OR NEW.invoice_id IS DISTINCT FROM OLD.invoice_id
      OR NEW.channel IS DISTINCT FROM OLD.channel
      OR NEW.to_addresses IS DISTINCT FROM OLD.to_addresses
      OR NEW.cc_addresses IS DISTINCT FROM OLD.cc_addresses
      OR NEW.bcc_addresses IS DISTINCT FROM OLD.bcc_addresses
      OR NEW.reply_to IS DISTINCT FROM OLD.reply_to
      OR NEW.from_name IS DISTINCT FROM OLD.from_name
      OR NEW.subject IS DISTINCT FROM OLD.subject
      OR NEW.body_text IS DISTINCT FROM OLD.body_text
      OR NEW.body_html IS DISTINCT FROM OLD.body_html
      OR NEW.attachment_filename IS DISTINCT FROM OLD.attachment_filename
      OR NEW.attachment_content_type IS DISTINCT FROM OLD.attachment_content_type
      OR NEW.attachment_sha256 IS DISTINCT FROM OLD.attachment_sha256
      OR NEW.retention_expires_at IS DISTINCT FROM OLD.retention_expires_at
      OR NEW.pii_redacted_at IS DISTINCT FROM OLD.pii_redacted_at
      OR NEW.created_at IS DISTINCT FROM OLD.created_at
      OR NEW.provider_status IS NOT NULL
      OR NEW.provider_status_at IS NOT NULL
      OR NEW.provider_status_detail IS NOT NULL
      OR NEW.provider_recipient_statuses <> '{}'::jsonb
      OR (
        NEW.status = 'sent'
        AND NEW.document_attachment_id IS DISTINCT FROM OLD.document_attachment_id
      )
      OR (NEW.status = 'failed' AND NEW.document_attachment_id IS NOT NULL)
    THEN
      RAISE EXCEPTION 'invoice delivery payload is immutable'
        USING ERRCODE = '23514';
    END IF;
    RETURN NEW;
  END IF;

  IF OLD.status = 'sent'
    AND OLD.pii_redacted_at IS NULL
    AND NEW.provider_status IS NOT NULL
    AND (to_jsonb(NEW)
      - 'provider_status'
      - 'provider_status_at'
      - 'provider_status_detail'
      - 'provider_recipient_statuses'
      - 'updated_at')
      IS NOT DISTINCT FROM
      (to_jsonb(OLD)
      - 'provider_status'
      - 'provider_status_at'
      - 'provider_status_detail'
      - 'provider_recipient_statuses'
      - 'updated_at')
  THEN
    RETURN NEW;
  END IF;

  IF OLD.status IN ('sent', 'failed')
    AND OLD.pii_redacted_at IS NULL
    AND CURRENT_DATE >= OLD.retention_expires_at
    AND NEW.pii_redacted_at IS NOT NULL
    AND NEW.company_id IS NOT DISTINCT FROM OLD.company_id
    AND NEW.user_id IS NOT DISTINCT FROM OLD.user_id
    AND NEW.invoice_id IS NOT DISTINCT FROM OLD.invoice_id
    AND NEW.channel IS NOT DISTINCT FROM OLD.channel
    AND NEW.status IS NOT DISTINCT FROM OLD.status
    AND cardinality(NEW.to_addresses) = 0
    AND cardinality(NEW.cc_addresses) = 0
    AND cardinality(NEW.bcc_addresses) = 0
    AND NEW.reply_to IS NULL
    AND NEW.from_name IS NULL
    AND NEW.subject IS NULL
    AND NEW.body_text IS NULL
    AND NEW.body_html IS NULL
    AND NEW.provider IS NOT DISTINCT FROM OLD.provider
    AND NEW.provider_message_id IS NULL
    AND NEW.provider_status IS NOT DISTINCT FROM OLD.provider_status
    AND NEW.provider_status_at IS NOT DISTINCT FROM OLD.provider_status_at
    AND NEW.provider_status_detail IS NULL
    AND NEW.provider_recipient_statuses = '{}'::jsonb
    AND NEW.error_code IS NOT DISTINCT FROM OLD.error_code
    AND NEW.document_attachment_id IS NOT DISTINCT FROM OLD.document_attachment_id
    AND NEW.attachment_filename IS NULL
    AND NEW.attachment_content_type IS NOT DISTINCT FROM OLD.attachment_content_type
    AND NEW.attachment_sha256 IS NULL
    AND NEW.sent_at IS NOT DISTINCT FROM OLD.sent_at
    AND NEW.failed_at IS NOT DISTINCT FROM OLD.failed_at
    AND NEW.retention_expires_at IS NOT DISTINCT FROM OLD.retention_expires_at
    AND NEW.created_at IS NOT DISTINCT FROM OLD.created_at
  THEN
    RETURN NEW;
  END IF;

  RAISE EXCEPTION 'terminal invoice delivery (%) is immutable', OLD.status
    USING ERRCODE = '23514';
END;
$function$;
CREATE OR REPLACE FUNCTION public.enforce_journal_entry_immutability()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO 'public'
AS $function$
DECLARE
  v_last_number integer;
BEGIN
  IF TG_OP = 'DELETE' THEN
    IF current_setting('nonox.allow_delete', true) = 'true' THEN
      RETURN OLD;
    END IF;
    RAISE EXCEPTION 'Cannot delete journal entries (id: %, status: %). Use cancelled status instead.',
      OLD.id, OLD.status;
  END IF;

  IF OLD.status = 'draft' AND NEW.status IN ('draft', 'posted', 'cancelled') THEN
    IF NEW.status = 'posted' AND current_user IN ('anon', 'authenticated') THEN
      SELECT vs.last_number INTO v_last_number
      FROM public.voucher_sequences vs
      WHERE vs.company_id = NEW.company_id
        AND vs.fiscal_period_id = NEW.fiscal_period_id
        AND vs.voucher_series = NEW.voucher_series;
      IF NEW.voucher_number IS NULL OR NEW.voucher_number <= 0
         OR v_last_number IS NULL OR NEW.voucher_number > v_last_number THEN
        RAISE EXCEPTION 'journal_entries: voucher number % was not issued by the sequence; post through commit_journal_entry',
          NEW.voucher_number USING ERRCODE = '42501';
      END IF;
    END IF;
    RETURN NEW;
  END IF;

  IF OLD.status = 'posted' AND NEW.status IN ('reversed', 'cancelled') THEN
    IF NEW.status = 'reversed' THEN
      -- Unchanged from the live definition: the storno path sets
      -- reversed_by_id alongside the status, so this stays an enumerated list.
      IF NEW.description != OLD.description OR NEW.entry_date != OLD.entry_date
         OR NEW.fiscal_period_id != OLD.fiscal_period_id
         OR NEW.voucher_number != OLD.voucher_number
         OR NEW.commit_method IS DISTINCT FROM OLD.commit_method
         OR NEW.rubric_version IS DISTINCT FROM OLD.rubric_version
         OR NEW.source_voucher_series IS DISTINCT FROM OLD.source_voucher_series
         OR NEW.source_voucher_number IS DISTINCT FROM OLD.source_voucher_number THEN
        RAISE EXCEPTION 'Cannot modify fields of a posted entry during reversal (id: %)', OLD.id;
      END IF;
    ELSE
      -- cancelled: nothing but the status may move.
      IF (to_jsonb(NEW) - 'status' - 'updated_at') != (to_jsonb(OLD) - 'status' - 'updated_at') THEN
        RAISE EXCEPTION 'Cannot modify fields of a posted entry during cancellation (id: %)', OLD.id;
      END IF;
    END IF;
    RETURN NEW;
  END IF;

  -- Narrow un-reversal path: when delete_last_voucher removes a storno entry,
  -- it flips the original from 'reversed' back to 'posted'. No other fields
  -- may change, and the bypass flag must be set.
  IF OLD.status = 'reversed' AND NEW.status = 'posted'
     AND current_setting('nonox.allow_delete', true) = 'true' THEN
    IF NEW.description != OLD.description OR NEW.entry_date != OLD.entry_date
       OR NEW.fiscal_period_id != OLD.fiscal_period_id
       OR NEW.voucher_number != OLD.voucher_number THEN
      RAISE EXCEPTION 'Cannot modify fields during un-reversal (id: %)', OLD.id;
    END IF;
    RETURN NEW;
  END IF;

  -- Notes-only annotation on a committed entry (posted/reversed/cancelled).
  IF OLD.status = NEW.status
     AND OLD.status IN ('posted', 'reversed', 'cancelled')
     AND (to_jsonb(NEW) - 'notes' - 'updated_at')
       = (to_jsonb(OLD) - 'notes' - 'updated_at') THEN
    RETURN NEW;
  END IF;

  -- Source-type re-tag of a mis-typed opening balance (mark_entry_as_opening_balance).
  IF OLD.status = NEW.status
     AND OLD.status = 'posted'
     AND current_setting('nonox.allow_source_type_retag', true) = 'true'
     AND OLD.source_type IN ('manual', 'import')
     AND NEW.source_type = 'opening_balance'
     AND (to_jsonb(NEW) - 'source_type' - 'updated_at')
       = (to_jsonb(OLD) - 'source_type' - 'updated_at') THEN
    RETURN NEW;
  END IF;

  -- Metadata rättelse of a posted verifikation (correct_entry_metadata).
  IF OLD.status = NEW.status
     AND OLD.status = 'posted'
     AND current_setting('nonox.allow_metadata_rattelse', true) = 'true'
     AND (to_jsonb(NEW) - 'description' - 'entry_date' - 'updated_at')
       = (to_jsonb(OLD) - 'description' - 'entry_date' - 'updated_at') THEN
    RETURN NEW;
  END IF;

  -- Renumbering by support_remove_undone_sie_import (crm#1954): a posted
  -- verifikat of the one replacement import it names gets its old-system
  -- number. Only voucher_number (and updated_at) may change, and only while
  -- that function runs as its owner.
  IF OLD.status = 'posted' AND NEW.status = 'posted'
     AND coalesce(current_setting('nonox.support_sie_renumber', true), '') <> '' THEN
    IF current_setting('nonox.support_sie_renumber', true) = OLD.import_batch_id::text
       AND current_user = (SELECT pg_get_userbyid(p.proowner) FROM pg_proc p
         WHERE p.oid = to_regprocedure('public.support_remove_undone_sie_import(uuid,uuid,text,text,boolean)'))
       AND (to_jsonb(NEW) - 'voucher_number' - 'updated_at')
         = (to_jsonb(OLD) - 'voucher_number' - 'updated_at') THEN
      RETURN NEW;
    END IF;
  END IF;

  RAISE EXCEPTION 'Cannot modify a % journal entry (id: %). Committed entries are immutable per Bokforingslagen.',
    OLD.status, OLD.id;
END;
$function$;
CREATE OR REPLACE FUNCTION public.enforce_journal_entry_line_immutability()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO 'public'
AS $function$
DECLARE v_status text;
BEGIN
  IF current_setting('nonox.allow_delete', true) = 'true' THEN
    IF TG_OP = 'DELETE' THEN RETURN OLD; END IF;
    RETURN NEW;
  END IF;

  SELECT status INTO v_status FROM public.journal_entries
  WHERE id = COALESCE(NEW.journal_entry_id, OLD.journal_entry_id);

  IF TG_OP = 'INSERT' THEN
    IF v_status IS DISTINCT FROM 'draft'
       AND current_user IN ('anon', 'authenticated')
       AND current_setting('nonox.allow_line_rattelse', true) IS DISTINCT FROM 'true' THEN
      RAISE EXCEPTION 'journal_entry_lines: cannot add lines to a % journal entry', v_status
        USING ERRCODE = '42501';
    END IF;
    RETURN NEW;
  END IF;

  -- Dimension retag carve-out (dimensions plan PR6, founder-approved):
  -- while the transaction-local GUC set by retag_line_dimensions is active,
  -- permit UPDATE of a POSTED line iff ONLY the dimension columns change.
  IF TG_OP = 'UPDATE'
     AND v_status = 'posted'
     AND current_setting('nonox.allow_dimension_retag', true) = 'true'
     AND (to_jsonb(NEW) - 'dimensions' - 'cost_center' - 'project')
       = (to_jsonb(OLD) - 'dimensions' - 'cost_center' - 'project') THEN
    RETURN NEW;
  END IF;

  -- Inline rättelse carve-out (BFL 5 kap 5 §, founder-approved 2026-07-23):
  -- while the transaction-local GUC set by correct_entry_lines_inline() is
  -- active, permit DELETE of a POSTED line (a struck line).
  IF TG_OP = 'DELETE'
     AND v_status = 'posted'
     AND current_setting('nonox.allow_line_rattelse', true) = 'true' THEN
    RETURN OLD;
  END IF;

  IF v_status = 'draft' THEN
    IF TG_OP = 'DELETE' THEN RETURN OLD; END IF;
    RETURN NEW;
  END IF;

  IF v_status = 'cancelled' THEN
    IF TG_OP = 'DELETE' THEN RETURN OLD; END IF;
    RAISE EXCEPTION 'Cannot % lines of a cancelled journal entry.', TG_OP;
  END IF;

  RAISE EXCEPTION 'Cannot % lines of a % journal entry.', TG_OP, v_status;
END; $function$;
CREATE OR REPLACE FUNCTION public.enforce_opening_balance_immutability()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO 'public'
AS $function$
BEGIN
  -- Sandbox teardown clears the period's voucher links so the journal delete
  -- can proceed; the period itself dies with the tenant moments later. Flag
  -- first so a normal tenant never pays for the company_settings lookup, and
  -- per-row re-verification so the flag alone unlocks nothing.
  IF current_setting('nonox.sandbox_cleanup', true) = 'true'
     AND EXISTS (
       SELECT 1 FROM public.company_settings cs
       WHERE cs.company_id = OLD.company_id AND cs.is_sandbox = true
     ) THEN
    RETURN NEW;
  END IF;

  -- Only check if opening_balance_entry_id is being changed
  IF OLD.opening_balance_entry_id IS NOT NULL
     AND OLD.opening_balances_set = true
     AND NEW.opening_balance_entry_id IS DISTINCT FROM OLD.opening_balance_entry_id THEN
    RAISE EXCEPTION 'Cannot modify opening_balance_entry_id on period "%": opening balances are immutable once set',
      OLD.name;
  END IF;

  -- Block changing closing_entry_id once set, UNLESS the referenced closing
  -- entry has been reversed by a real storno (administrative year-end undo).
  IF OLD.closing_entry_id IS NOT NULL
     AND NEW.closing_entry_id IS DISTINCT FROM OLD.closing_entry_id THEN

    IF NOT EXISTS (
      SELECT 1
      FROM journal_entries je
      JOIN journal_entries storno
        ON storno.reverses_id = je.id
       AND storno.source_type = 'storno'
       AND storno.status = 'posted'
       AND storno.company_id = OLD.company_id
      WHERE je.id = OLD.closing_entry_id
        AND je.company_id = OLD.company_id
        AND je.status = 'reversed'
    ) THEN
      RAISE EXCEPTION 'Cannot modify closing_entry_id on period "%": year-end closing is immutable',
        OLD.name;
    END IF;

    IF NEW.closing_entry_id IS NOT NULL AND NOT EXISTS (
      SELECT 1 FROM journal_entries ne
      WHERE ne.id = NEW.closing_entry_id
        AND ne.company_id = NEW.company_id
        AND ne.fiscal_period_id = NEW.id
        AND ne.source_type = 'year_end'
        AND ne.status = 'posted'
    ) THEN
      RAISE EXCEPTION 'closing_entry_id on period "%" must reference a posted year_end entry in the same period',
        OLD.name;
    END IF;
  END IF;

  RETURN NEW;
END;
$function$;
CREATE OR REPLACE FUNCTION public.enforce_pending_operations_no_delete()
 RETURNS trigger
 LANGUAGE plpgsql
AS $function$
BEGIN
  -- Sandbox teardown: transaction-local flag, only set by
  -- cleanup_sandbox_user after its is_sandbox check, plus a per-row
  -- re-verification (same pattern as audit_log_immutable) so the flag alone
  -- can never unlock a real company's rows. cleanup_sandbox_user deletes
  -- these rows explicitly while company_settings still exists.
  IF current_setting('nonox.sandbox_cleanup', true) = 'true'
     AND EXISTS (
       SELECT 1 FROM public.company_settings cs
       WHERE cs.company_id = OLD.company_id AND cs.is_sandbox = true
     ) THEN
    RETURN OLD;
  END IF;
  IF OLD.status IN ('committed', 'rejected', 'failed_partial', 'unknown') THEN
    RAISE EXCEPTION
      'pending_operations row % is in terminal state % and cannot be deleted (BFL 7 kap.)',
      OLD.id, OLD.status
      USING ERRCODE = 'check_violation';
  END IF;
  RETURN OLD;
END;
$function$;
CREATE OR REPLACE FUNCTION public.enforce_peppol_delivery_immutability()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO 'pg_catalog', 'public'
AS $function$
BEGIN
  IF TG_OP = 'DELETE' THEN
    RAISE EXCEPTION 'Peppol delivery records are retained and cannot be deleted'
      USING ERRCODE = '23514';
  END IF;

  IF current_setting('nonox.peppol_projection_update', true) IS DISTINCT FROM '1' THEN
    RAISE EXCEPTION 'Peppol delivery state may only change through its event RPC'
      USING ERRCODE = '42501';
  END IF;

  IF NEW.company_id IS DISTINCT FROM OLD.company_id
    OR NEW.user_id IS DISTINCT FROM OLD.user_id
    OR NEW.invoice_id IS DISTINCT FROM OLD.invoice_id
    OR NEW.idempotency_key IS DISTINCT FROM OLD.idempotency_key
    OR NEW.recipient_scheme IS DISTINCT FROM OLD.recipient_scheme
    OR NEW.recipient_identifier IS DISTINCT FROM OLD.recipient_identifier
    OR NEW.customization_id IS DISTINCT FROM OLD.customization_id
    OR NEW.profile_id IS DISTINCT FROM OLD.profile_id
    OR NEW.filename IS DISTINCT FROM OLD.filename
    OR NEW.xml_payload IS DISTINCT FROM OLD.xml_payload
    OR NEW.xml_sha256 IS DISTINCT FROM OLD.xml_sha256
    OR NEW.retention_expires_at IS DISTINCT FROM OLD.retention_expires_at
    OR NEW.created_at IS DISTINCT FROM OLD.created_at
  THEN
    RAISE EXCEPTION 'Peppol staged document and tenant identity are immutable'
      USING ERRCODE = '23514';
  END IF;

  IF OLD.provider IS NOT NULL AND NEW.provider IS DISTINCT FROM OLD.provider THEN
    RAISE EXCEPTION 'Peppol provider cannot change on an existing delivery'
      USING ERRCODE = '23514';
  END IF;
  IF OLD.provider_tenant_id IS NOT NULL
    AND NEW.provider_tenant_id IS DISTINCT FROM OLD.provider_tenant_id
  THEN
    RAISE EXCEPTION 'Peppol provider tenant cannot change on an existing delivery'
      USING ERRCODE = '23514';
  END IF;
  IF OLD.provider_submission_id IS NOT NULL
    AND NEW.provider_submission_id IS DISTINCT FROM OLD.provider_submission_id
  THEN
    RAISE EXCEPTION 'Peppol provider submission cannot change on an existing delivery'
      USING ERRCODE = '23514';
  END IF;

  RETURN NEW;
END;
$function$;
CREATE OR REPLACE FUNCTION public.enforce_period_lock()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO 'public'
AS $function$
DECLARE
  v_is_closed boolean;
  v_locked_at timestamptz;
  v_period_name text;
BEGIN
  SELECT is_closed, locked_at, name
  INTO v_is_closed, v_locked_at, v_period_name
  FROM public.fiscal_periods
  WHERE id = NEW.fiscal_period_id;

  IF v_is_closed OR v_locked_at IS NOT NULL THEN
    -- Renumbering by support_remove_undone_sie_import (crm#1954) in a
    -- locked, not closed, year: a posted verifikat of the one replacement
    -- import it names, voucher_number (and updated_at) only, while that
    -- function runs as its owner.
    IF TG_OP = 'UPDATE' AND NOT coalesce(v_is_closed, false)
       AND coalesce(current_setting('nonox.support_sie_renumber', true), '') <> '' THEN
      IF OLD.status = 'posted' AND NEW.status = 'posted'
         AND current_setting('nonox.support_sie_renumber', true) = OLD.import_batch_id::text
         AND current_user = (SELECT pg_get_userbyid(p.proowner) FROM pg_proc p
           WHERE p.oid = to_regprocedure('public.support_remove_undone_sie_import(uuid,uuid,text,text,boolean)'))
         AND (to_jsonb(NEW) - 'voucher_number' - 'updated_at')
           = (to_jsonb(OLD) - 'voucher_number' - 'updated_at') THEN
        RETURN NEW;
      END IF;
    END IF;
    RAISE EXCEPTION 'Cannot write to locked/closed fiscal period "%" (is_closed=%, locked_at=%)',
      v_period_name, v_is_closed, v_locked_at;
  END IF;

  RETURN NEW;
END;
$function$;
CREATE OR REPLACE FUNCTION public.enforce_retention_journal_entries()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
AS $function$
DECLARE
  v_retention_expires date;
BEGIN
  IF current_setting('nonox.allow_delete', true) = 'true' THEN
    RETURN OLD;
  END IF;

  SELECT fp.retention_expires_at INTO v_retention_expires
  FROM public.fiscal_periods fp
  WHERE fp.id = OLD.fiscal_period_id;

  IF v_retention_expires IS NOT NULL AND v_retention_expires > CURRENT_DATE THEN
    INSERT INTO public.audit_log (user_id, action, table_name, record_id, description)
    VALUES (OLD.user_id, 'RETENTION_BLOCK', 'journal_entries', OLD.id,
      'Attempted deletion within retention period (expires ' || v_retention_expires || ')');

    RAISE EXCEPTION 'Cannot delete journal entry within 7-year retention period (expires %)',
      v_retention_expires;
  END IF;

  RETURN OLD;
END; $function$;
CREATE OR REPLACE FUNCTION public.enforce_salary_payment_file_version()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO 'public'
AS $function$
DECLARE
  v_current integer;
BEGIN
  IF NEW.format <> 'pain001' THEN
    IF NEW.version <> 1 OR NEW.previous_not_approved_confirmed THEN
      RAISE EXCEPTION 'salary_payment_files: only a pain.001 payment file has versions';
    END IF;
    RETURN NEW;
  END IF;

  SELECT r.payment_file_version INTO v_current
  FROM public.salary_runs r
  WHERE r.id = NEW.salary_run_id AND r.company_id = NEW.company_id
  FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'salary_payment_files: salary run % does not belong to company %',
      NEW.salary_run_id, NEW.company_id;
  END IF;

  IF NEW.version = v_current THEN
    RETURN NEW;
  END IF;

  IF NEW.version = v_current + 1 THEN
    IF NOT NEW.previous_not_approved_confirmed THEN
      RAISE EXCEPTION 'salary_payment_files: a new payment file version needs the confirmation that the earlier file was not approved at the bank';
    END IF;
    PERFORM set_config('nonox.salary_payment_file_version_raise', NEW.salary_run_id::text, true);
    UPDATE public.salary_runs SET payment_file_version = NEW.version WHERE id = NEW.salary_run_id;
    PERFORM set_config('nonox.salary_payment_file_version_raise', '', true);
    RETURN NEW;
  END IF;

  RAISE EXCEPTION 'salary_payment_files: version % is neither the run''s current payment file version % nor the next one',
    NEW.version, v_current;
END;
$function$;
CREATE OR REPLACE FUNCTION public.enforce_salary_payment_files_worm()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO 'public'
AS $function$
BEGIN
  IF TG_OP = 'INSERT' THEN
    IF NOT EXISTS (
      SELECT 1 FROM public.salary_runs r
      WHERE r.id = NEW.salary_run_id AND r.company_id = NEW.company_id
    ) THEN
      RAISE EXCEPTION 'salary_payment_files: salary run % does not belong to company %',
        NEW.salary_run_id, NEW.company_id;
    END IF;
    RETURN NEW;
  END IF;

  IF TG_OP = 'DELETE'
     AND current_setting('nonox.sandbox_cleanup', true) = 'true'
     AND EXISTS (
       SELECT 1 FROM public.company_settings cs
       WHERE cs.company_id = OLD.company_id AND cs.is_sandbox = true
     ) THEN
    RETURN OLD;
  END IF;

  RAISE EXCEPTION 'salary_payment_files are räkenskapsinformation (BFL 7 kap. 1 §) and cannot be modified or deleted';
END;
$function$;
CREATE OR REPLACE FUNCTION public.guard_asset_components()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_row public.asset_components;
  v_asset_company uuid;
  v_asset_disposed date;
  v_asset_acquired date;
  v_asset_has_components boolean;
  v_asset_plain_history boolean;
  v_posted boolean;
BEGIN
  IF TG_OP = 'DELETE' THEN
    v_row := OLD;
    -- Tenant teardown removes the register with the verifikat.
    IF current_setting('nonox.allow_delete', true) = 'true' THEN
      RETURN OLD;
    END IF;
  ELSE
    v_row := NEW;
  END IF;

  IF coalesce(current_setting('nonox.asset_components_backfill', true), '') = 'on' THEN
    IF TG_OP = 'DELETE' THEN RETURN OLD; END IF;
    RETURN NEW;
  END IF;

  -- The asset row lock is what component edits and the posting RPCs
  -- (commit_asset_depreciation, commit_asset_disposal,
  -- commit_asset_component_replacement) serialise on: a proposal computed
  -- before an edit is refused by its snapshot check, never posted stale.
  SELECT a.company_id, a.disposed_at, a.acquisition_date
    INTO v_asset_company, v_asset_disposed, v_asset_acquired
    FROM public.assets a
   WHERE a.id = v_row.asset_id
   FOR UPDATE;

  IF NOT FOUND THEN
    -- The asset is being deleted and its components go with it (ON DELETE
    -- CASCADE): delete_never_posted_asset decided that under the lock.
    IF TG_OP = 'DELETE' THEN RETURN OLD; END IF;
    RAISE EXCEPTION 'Asset not found: %', v_row.asset_id USING ERRCODE = '23503';
  END IF;

  IF TG_OP = 'INSERT' THEN
    IF NEW.company_id IS DISTINCT FROM v_asset_company THEN
      RAISE EXCEPTION 'Component company does not match its asset' USING ERRCODE = '23514';
    END IF;
    IF v_asset_disposed IS NOT NULL THEN
      RAISE EXCEPTION 'Cannot add a component to a disposed asset (id=%)', NEW.asset_id
        USING ERRCODE = '23514';
    END IF;
    IF NEW.acquisition_date < v_asset_acquired THEN
      RAISE EXCEPTION 'A component cannot be acquired before its asset' USING ERRCODE = '23514';
    END IF;
    IF NEW.derecognised_at IS NOT NULL THEN
      RAISE EXCEPTION 'A component is derecognised only by commit_asset_component_replacement'
        USING ERRCODE = '23514';
    END IF;

    SELECT EXISTS (SELECT 1 FROM public.asset_components c WHERE c.asset_id = NEW.asset_id)
      INTO v_asset_has_components;
    -- Depreciation posted on the asset as a whole (no component split): its
    -- plan cannot be continued per component by adding rows. A K3 split of
    -- an asset with history sets each component's opening from the carrying
    -- amount at the split date (K3 35.18) and goes through its own RPC.
    SELECT EXISTS (
      SELECT 1 FROM public.depreciation_schedules ds
       WHERE ds.asset_id = NEW.asset_id
         AND ds.journal_entry_id IS NOT NULL
         AND NOT EXISTS (
           SELECT 1 FROM public.depreciation_schedule_components dsc WHERE dsc.schedule_id = ds.id
         )
    ) INTO v_asset_plain_history;
    IF NOT v_asset_has_components AND v_asset_plain_history
       AND coalesce(current_setting('nonox.asset_component_split', true), '') <> 'on' THEN
      RAISE EXCEPTION 'ASSET_CORRECTION_BLOCKED' USING ERRCODE = 'PT409',
        HINT = 'Depreciation is posted on the asset as a whole; split it into components with the K3 split instead.';
    END IF;
    -- An opening balance describes depreciation before the asset's history
    -- in NoNox. Once the asset has posted history, a new (tillkommande)
    -- component starts at zero.
    IF NEW.opening_accumulated_depreciation > 0
       AND coalesce(current_setting('nonox.asset_component_split', true), '') <> 'on'
       AND EXISTS (
         SELECT 1 FROM public.depreciation_schedules ds
          WHERE ds.asset_id = NEW.asset_id AND ds.journal_entry_id IS NOT NULL
       ) THEN
      RAISE EXCEPTION 'ASSET_CORRECTION_BLOCKED' USING ERRCODE = 'PT409';
    END IF;
    RETURN NEW;
  END IF;

  v_posted := public.asset_component_has_posted_depreciation(v_row.id);

  IF TG_OP = 'DELETE' THEN
    IF v_asset_disposed IS NOT NULL THEN
      RAISE EXCEPTION 'Cannot delete a component of a disposed asset (id=%)', OLD.asset_id
        USING ERRCODE = '23514';
    END IF;
    IF OLD.derecognised_at IS NOT NULL OR v_posted THEN
      RAISE EXCEPTION 'Cannot delete a component that has reached the books (id=%)', OLD.id
        USING ERRCODE = '23514',
              HINT = 'Replace or derecognise the component instead. The register row is räkenskapsinformation (BFL 7 kap.).';
    END IF;
    RETURN OLD;
  END IF;

  -- UPDATE
  IF NEW.id IS DISTINCT FROM OLD.id
     OR NEW.asset_id IS DISTINCT FROM OLD.asset_id
     OR NEW.company_id IS DISTINCT FROM OLD.company_id
     OR NEW.user_id IS DISTINCT FROM OLD.user_id
     OR NEW.replaces_component_id IS DISTINCT FROM OLD.replaces_component_id THEN
    RAISE EXCEPTION 'A component''s identity and trail are immutable' USING ERRCODE = '23514';
  END IF;

  IF v_asset_disposed IS NOT NULL THEN
    RAISE EXCEPTION 'Cannot modify a component of a disposed asset (id=%)', OLD.asset_id
      USING ERRCODE = '23514';
  END IF;

  IF NEW.derecognised_at IS DISTINCT FROM OLD.derecognised_at
     OR NEW.derecognition_journal_entry_id IS DISTINCT FROM OLD.derecognition_journal_entry_id
     OR NEW.derecognition_depreciation IS DISTINCT FROM OLD.derecognition_depreciation THEN
    IF OLD.derecognised_at IS NULL
       AND coalesce(current_setting('nonox.asset_component_derecognition', true), '') = 'on' THEN
      NULL; -- commit_asset_component_replacement, in its voucher transaction
    ELSIF OLD.derecognised_at IS NOT NULL
       AND NEW.derecognised_at IS NULL
       AND NEW.derecognition_journal_entry_id IS NULL
       AND NEW.derecognition_depreciation = 0
       -- Storno release, the trust rule of 20260925194235: the reversed flag
       -- alone is not trusted, the posted storno that reverses the voucher
       -- must exist.
       AND EXISTS (
         SELECT 1
           FROM public.journal_entries je
           JOIN public.journal_entries storno
             ON storno.reverses_id = je.id
            AND storno.source_type = 'storno'
            AND storno.status = 'posted'
            AND storno.company_id = OLD.company_id
          WHERE je.id = OLD.derecognition_journal_entry_id
            AND je.company_id = OLD.company_id
            AND je.status = 'reversed'
       ) THEN
      NULL;
    ELSE
      RAISE EXCEPTION 'A component is derecognised only by commit_asset_component_replacement and released only by the storno of that voucher'
        USING ERRCODE = '23514';
    END IF;
    -- Nothing else changes in the same statement.
    IF NEW.name IS DISTINCT FROM OLD.name
       OR NEW.cost IS DISTINCT FROM OLD.cost
       OR NEW.useful_life_months IS DISTINCT FROM OLD.useful_life_months
       OR NEW.salvage_value IS DISTINCT FROM OLD.salvage_value
       OR NEW.acquisition_date IS DISTINCT FROM OLD.acquisition_date
       OR NEW.depreciation_start_date IS DISTINCT FROM OLD.depreciation_start_date
       OR NEW.opening_accumulated_depreciation IS DISTINCT FROM OLD.opening_accumulated_depreciation
       OR NEW.opening_depreciation_date IS DISTINCT FROM OLD.opening_depreciation_date
       OR NEW.sort_order IS DISTINCT FROM OLD.sort_order THEN
      RAISE EXCEPTION 'A derecognition changes only the derecognition columns' USING ERRCODE = '23514';
    END IF;
    RETURN NEW;
  END IF;

  IF OLD.derecognised_at IS NOT NULL THEN
    RAISE EXCEPTION 'Cannot modify a derecognised component (id=%)', OLD.id USING ERRCODE = '23514';
  END IF;

  -- Once the component's plan has driven a posting, its basis (cost, dates,
  -- opening) is locked: a correction goes through storno. Useful life,
  -- salvage value and name stay editable: a changed estimate is applied
  -- prospectively (K3 10.9-10.10), which the engine does from the posted
  -- history.
  IF v_posted THEN
    IF NEW.opening_accumulated_depreciation IS DISTINCT FROM OLD.opening_accumulated_depreciation
       OR NEW.opening_depreciation_date IS DISTINCT FROM OLD.opening_depreciation_date
       OR NEW.cost IS DISTINCT FROM OLD.cost
       OR NEW.acquisition_date IS DISTINCT FROM OLD.acquisition_date
       OR NEW.depreciation_start_date IS DISTINCT FROM OLD.depreciation_start_date THEN
      RAISE EXCEPTION 'ASSET_CORRECTION_BLOCKED' USING ERRCODE = 'PT409';
    END IF;
  END IF;

  IF NEW.acquisition_date < v_asset_acquired THEN
    RAISE EXCEPTION 'A component cannot be acquired before its asset' USING ERRCODE = '23514';
  END IF;

  RETURN NEW;
END;
$function$;
CREATE OR REPLACE FUNCTION public.guard_asset_components_projection()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
BEGIN
  IF coalesce(current_setting('nonox.asset_components_sync', true), '') = 'on'
     OR coalesce(current_setting('nonox.asset_components_backfill', true), '') = 'on' THEN
    RETURN NEW;
  END IF;

  IF TG_OP = 'INSERT' THEN
    IF NEW.k3_components IS NOT NULL THEN
      RAISE EXCEPTION 'assets.k3_components is a projection of asset_components: write the components'
        USING ERRCODE = '23514';
    END IF;
    RETURN NEW;
  END IF;

  IF NEW.k3_components IS DISTINCT FROM OLD.k3_components THEN
    RAISE EXCEPTION 'assets.k3_components is a projection of asset_components: write the components'
      USING ERRCODE = '23514';
  END IF;

  IF (NEW.acquisition_cost IS DISTINCT FROM OLD.acquisition_cost
      OR NEW.salvage_value IS DISTINCT FROM OLD.salvage_value
      OR NEW.opening_accumulated_depreciation IS DISTINCT FROM OLD.opening_accumulated_depreciation
      OR NEW.opening_depreciation_date IS DISTINCT FROM OLD.opening_depreciation_date)
     AND EXISTS (SELECT 1 FROM public.asset_components c WHERE c.asset_id = NEW.id) THEN
    RAISE EXCEPTION 'The cost, salvage value and opening of a component asset are the sum of its components: write the components'
      USING ERRCODE = '23514';
  END IF;

  RETURN NEW;
END;
$function$;
CREATE OR REPLACE FUNCTION public.guard_asset_value_adjustments()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
BEGIN
  IF TG_OP = 'UPDATE' THEN
    RAISE EXCEPTION 'A value adjustment is never updated: reverse its voucher (storno)'
      USING ERRCODE = '23514';
  END IF;
  -- Tenant teardown removes the register with the verifikat.
  IF current_setting('nonox.allow_delete', true) = 'true' THEN
    RETURN OLD;
  END IF;
  RAISE EXCEPTION 'Cannot delete a posted value adjustment (id=%)', OLD.id
    USING ERRCODE = '23514',
          HINT = 'Reverse the voucher (storno). The row is räkenskapsinformation (BFL 7 kap.).';
END;
$function$;
CREATE OR REPLACE FUNCTION public.guard_collected_payment_source()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
BEGIN
  IF COALESCE(OLD.source = 'collections', false) <> COALESCE(NEW.source = 'collections', false)
     AND current_setting('nonox.collections_rebook', true) IS DISTINCT FROM 'true' THEN
    RAISE EXCEPTION 'COLLECTED_PAYMENT_SOURCE_LOCKED: the source of a payment collected by the collections provider cannot change'
      USING ERRCODE = 'restrict_violation';
  END IF;
  RETURN NEW;
END;
$function$;
CREATE OR REPLACE FUNCTION public.guard_collections_batch_insert()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO 'public'
AS $function$
BEGIN
  IF current_user IN ('authenticated', 'anon') OR COALESCE(auth.role(), '') IN ('authenticated', 'anon') THEN
    RAISE EXCEPTION 'COLLECTION_BATCH_SYSTEM_ONLY: a collections batch is staged by NoNox only'
      USING ERRCODE = '42501';
  END IF;
  RETURN NEW;
END;
$function$;
CREATE OR REPLACE FUNCTION public.guard_company_skill_change()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO 'public', 'pg_temp'
AS $function$
BEGIN
  IF TG_OP = 'INSERT' AND NEW.atom_id IS NOT NULL THEN
    IF NOT EXISTS (SELECT 1 FROM public.agent_atom_registry a WHERE a.id = NEW.atom_id AND a.is_active AND a.mcp_exposed AND a.parent_atom_id IS NULL AND a.tier <> 'horizontal') THEN
      RAISE EXCEPTION 'Skill is unavailable or always enabled' USING ERRCODE = '23514';
    END IF;
  END IF;
  IF current_user = 'authenticated' THEN
    IF TG_OP = 'INSERT' THEN
      IF NEW.share_status <> 'private' OR NEW.published_atom_id IS NOT NULL OR NEW.reviewed_at IS NOT NULL OR NEW.review_url IS NOT NULL OR NEW.review_note IS NOT NULL OR NEW.approved_body_sha IS NOT NULL OR NEW.published_notified_at IS NOT NULL THEN
        RAISE EXCEPTION 'New skills must be private' USING ERRCODE = '42501';
      END IF;
    ELSE
      IF ROW(NEW.company_id, NEW.team_id, NEW.created_by, NEW.created_at, NEW.atom_id, NEW.published_atom_id, NEW.reviewed_at, NEW.review_url, NEW.review_note, NEW.approved_body_sha, NEW.published_notified_at)
        IS DISTINCT FROM ROW(OLD.company_id, OLD.team_id, OLD.created_by, OLD.created_at, OLD.atom_id, OLD.published_atom_id, OLD.reviewed_at, OLD.review_url, OLD.review_note, OLD.approved_body_sha, OLD.published_notified_at) THEN
        RAISE EXCEPTION 'Skill ownership and review evidence are immutable' USING ERRCODE = '42501';
      END IF;
      IF OLD.share_status <> 'private' AND ROW(NEW.name, NEW.description, NEW.body, NEW.author_handle, NEW.share_confirmed_at, NEW.submission_body_hash)
        IS DISTINCT FROM ROW(OLD.name, OLD.description, OLD.body, OLD.author_handle, OLD.share_confirmed_at, OLD.submission_body_hash) THEN
        RAISE EXCEPTION 'Submitted content is frozen for review' USING ERRCODE = '42501';
      END IF;
      IF NEW.share_status <> OLD.share_status AND NOT (
        (OLD.share_status = 'private' AND NEW.share_status = 'submitted') OR
        (OLD.share_status IN ('submitted', 'published') AND NEW.share_status = 'private')
      ) THEN
        RAISE EXCEPTION 'Invalid skill sharing transition' USING ERRCODE = '42501';
      END IF;
    END IF;
  END IF;
  IF NEW.share_status = 'submitted' AND (TG_OP = 'INSERT' OR OLD.share_status = 'private') THEN
    NEW.submission_body_hash := encode(extensions.digest(NEW.body, 'sha256'), 'hex');
  END IF;
  IF TG_OP = 'UPDATE' THEN
    -- Leaving review: what was approved or published no longer holds.
    IF NEW.share_status = 'private' AND OLD.share_status IN ('submitted', 'published') THEN
      NEW.approved_body_sha := NULL;
      NEW.published_atom_id := NULL;
      NEW.reviewed_at := NULL;
      NEW.review_url := NULL;
      NEW.published_notified_at := NULL;
      -- The author withdrew it; NoNox's send-back writes its note in this same update.
      IF current_user = 'authenticated' THEN
        NEW.review_note := NULL;
      END IF;
    END IF;
  END IF;
  RETURN NEW;
END;
$function$;
CREATE OR REPLACE FUNCTION public.guard_contract_revenue_bookings()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
BEGIN
  IF TG_OP = 'UPDATE' THEN
    RAISE EXCEPTION 'A contract revenue booking is never updated: reverse its verifikat (storno) and book again'
      USING ERRCODE = '23514';
  END IF;
  -- The destructive paths remove the booking with its verifikat.
  IF current_setting('nonox.allow_delete', true) = 'true' THEN
    RETURN OLD;
  END IF;
  RAISE EXCEPTION 'Cannot delete a posted contract revenue booking (id=%)', OLD.id
    USING ERRCODE = '23514',
          HINT = 'Reverse the verifikat (storno). The booking is räkenskapsinformation (BFL 7 kap.).';
END;
$function$;
CREATE OR REPLACE FUNCTION public.guard_deferred_tax_items()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
BEGIN
  IF TG_OP = 'UPDATE' THEN
    RAISE EXCEPTION 'A deferred tax item is never updated: reverse its voucher (storno) and post again'
      USING ERRCODE = '23514';
  END IF;
  -- Tenant teardown removes the items with the verifikat.
  IF current_setting('nonox.allow_delete', true) = 'true' THEN
    RETURN OLD;
  END IF;
  RAISE EXCEPTION 'Cannot delete a posted deferred tax item (id=%)', OLD.id
    USING ERRCODE = '23514',
          HINT = 'Reverse the voucher (storno). The item is räkenskapsinformation (BFL 7 kap.).';
END;
$function$;
CREATE OR REPLACE FUNCTION public.guard_depreciation_schedule_components()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_posted boolean;
BEGIN
  IF TG_OP = 'UPDATE' THEN
    RAISE EXCEPTION 'A component split row is never updated: the posting RPC replaces an unposted schedule''s rows'
      USING ERRCODE = '23514';
  END IF;

  -- Tenant teardown removes the row together with the verifikat.
  IF current_setting('nonox.allow_delete', true) = 'true' THEN
    RETURN OLD;
  END IF;

  SELECT ds.journal_entry_id IS NOT NULL
    INTO v_posted
    FROM public.depreciation_schedules ds
   WHERE ds.id = OLD.schedule_id;

  -- The schedule is already gone (a cascade from an unposted schedule, which
  -- block_posted_depreciation_schedule_delete let through), or it is an
  -- unposted proposal the posting RPC is about to post again.
  IF v_posted IS DISTINCT FROM true THEN
    RETURN OLD;
  END IF;

  RAISE EXCEPTION 'Cannot delete the component split of a posted depreciation schedule (id=%)', OLD.schedule_id
    USING ERRCODE = '23514',
          HINT = 'Reverse the depreciation voucher (storno). The split is räkenskapsinformation (BFL 7 kap.).';
END;
$function$;
CREATE OR REPLACE FUNCTION public.guard_fiscal_period_tax_adjustment()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  adjustment_row public.fiscal_period_tax_adjustments%ROWTYPE;
  period_row public.fiscal_periods%ROWTYPE;
BEGIN
  -- Sandbox teardown removes the adjustments together with the closed
  -- period they belong to; the lock check below would refuse that forever.
  IF TG_OP = 'DELETE'
     AND current_setting('nonox.sandbox_cleanup', true) = 'true'
     AND current_user = (SELECT pg_get_userbyid(p.proowner) FROM pg_proc p
          WHERE p.oid = 'public.cleanup_sandbox_user(uuid)'::regprocedure)
     AND (SELECT bool_and(cs.is_sandbox IS TRUE) FROM public.company_settings cs
          WHERE cs.company_id = OLD.company_id) IS TRUE THEN
    RETURN OLD;
  END IF;

  IF TG_OP = 'UPDATE'
     AND (
       OLD.company_id IS DISTINCT FROM NEW.company_id
       OR OLD.fiscal_period_id IS DISTINCT FROM NEW.fiscal_period_id
     ) THEN
    RAISE EXCEPTION 'Tax adjustment company and fiscal period are immutable'
      USING ERRCODE = '23514';
  END IF;

  IF TG_OP = 'DELETE' THEN
    adjustment_row := OLD;
  ELSE
    adjustment_row := NEW;
  END IF;

  SELECT * INTO period_row
  FROM public.fiscal_periods
  WHERE id = adjustment_row.fiscal_period_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Fiscal period not found for tax adjustment'
      USING ERRCODE = '23503';
  END IF;

  IF period_row.company_id IS DISTINCT FROM adjustment_row.company_id THEN
    RAISE EXCEPTION 'Tax adjustment company does not match fiscal period company'
      USING ERRCODE = '23514';
  END IF;

  IF period_row.is_closed
     OR period_row.locked_at IS NOT NULL
     OR period_row.closing_entry_id IS NOT NULL THEN
    RAISE EXCEPTION 'Fiscal period is locked for tax adjustments'
      USING ERRCODE = '23514';
  END IF;

  IF TG_OP = 'DELETE' THEN
    RETURN OLD;
  END IF;
  RETURN NEW;
END;
$function$;
CREATE OR REPLACE FUNCTION public.guard_invoice_attachment()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
BEGIN
  IF TG_OP = 'UPDATE' THEN
    RAISE EXCEPTION 'invoice attachments are never rewritten: remove the link and add another'
      USING ERRCODE = '23514';
  END IF;

  IF TG_OP = 'INSERT' THEN
    IF NOT EXISTS (
      SELECT 1 FROM public.invoices i
      WHERE i.id = NEW.invoice_id AND i.company_id = NEW.company_id
    ) THEN
      RAISE EXCEPTION 'invoice attachment invoice/company mismatch'
        USING ERRCODE = '23514';
    END IF;
    IF NOT EXISTS (
      SELECT 1 FROM public.document_attachments d
      WHERE d.id = NEW.document_id AND d.company_id = NEW.company_id
    ) THEN
      RAISE EXCEPTION 'invoice attachment document/company mismatch'
        USING ERRCODE = '23514';
    END IF;
    IF public.invoice_attachments_fixed(NEW.invoice_id) THEN
      RAISE EXCEPTION 'invoice attachments are fixed once the invoice is issued or emailed'
        USING ERRCODE = '23514';
    END IF;
    RETURN NEW;
  END IF;

  -- DELETE. The sandbox teardown removes the whole company.
  IF current_setting('nonox.sandbox_cleanup', true) = 'true'
     AND EXISTS (
       SELECT 1 FROM public.company_settings cs
       WHERE cs.company_id = OLD.company_id AND cs.is_sandbox = true
     ) THEN
    RETURN OLD;
  END IF;

  -- A cascade from a deleted draft: the invoice row is already gone.
  IF NOT EXISTS (SELECT 1 FROM public.invoices i WHERE i.id = OLD.invoice_id) THEN
    RETURN OLD;
  END IF;

  IF public.invoice_attachments_fixed(OLD.invoice_id) THEN
    RAISE EXCEPTION 'retention: an issued or emailed invoice keeps the files it was sent with'
      USING ERRCODE = '23514';
  END IF;

  RETURN OLD;
END;
$function$;
CREATE OR REPLACE FUNCTION public.guard_invoice_written_off_status()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
BEGIN
  IF current_setting('nonox.customer_loss_status', true) = 'true' THEN
    RETURN NEW;
  END IF;
  IF TG_OP = 'INSERT' THEN
    IF NEW.status = 'written_off' THEN
      RAISE EXCEPTION 'INVOICE_WRITTEN_OFF_STATUS_LOCKED: an invoice is written off only by a recorded customer loss'
        USING ERRCODE = 'check_violation';
    END IF;
    RETURN NEW;
  END IF;
  IF NEW.status IS DISTINCT FROM OLD.status
     AND (OLD.status = 'written_off' OR NEW.status = 'written_off') THEN
    RAISE EXCEPTION 'INVOICE_WRITTEN_OFF_STATUS_LOCKED: the written-off status changes only through a recorded customer loss or its storno'
      USING ERRCODE = 'check_violation';
  END IF;
  RETURN NEW;
END;
$function$;
CREATE OR REPLACE FUNCTION public.guard_journal_entry_posted_cancel()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO 'public'
AS $function$
BEGIN
  IF current_setting('nonox.allow_posted_cancel', true) IS DISTINCT FROM 'true' THEN
    RAISE EXCEPTION 'Cannot cancel a posted journal entry (id: %). Use a storno (reversal) instead; only cancel_orphaned_entry may void the orphan of a failed workflow.',
      OLD.id
      USING ERRCODE = '42501';
  END IF;
  RETURN NEW;
END;
$function$;
CREATE OR REPLACE FUNCTION public.guard_k3_transitions()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_commit boolean := coalesce(current_setting('nonox.k3_transition_commit', true), '') = 'on';
BEGIN
  IF TG_OP = 'DELETE' THEN
    -- Tenant teardown removes the transition with the company.
    IF current_setting('nonox.allow_delete', true) = 'true' THEN
      RETURN OLD;
    END IF;
    IF public.k3_transition_is_committed(OLD.journal_entry_id, OLD.committed_at) THEN
      RAISE EXCEPTION 'K3_TRANSITION_COMMITTED' USING ERRCODE = 'PT409',
        HINT = 'Reverse the transition voucher (storno) first.';
    END IF;
    IF EXISTS (SELECT 1 FROM public.asset_transition_splits s WHERE s.transition_id = OLD.id) THEN
      RAISE EXCEPTION 'K3_TRANSITION_HAS_SPLITS' USING ERRCODE = 'PT409',
        HINT = 'Undo the component splits made at the transition first.';
    END IF;
    RETURN OLD;
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM public.fiscal_periods fp
     WHERE fp.id = NEW.fiscal_period_id AND fp.company_id = NEW.company_id
  ) THEN
    RAISE EXCEPTION 'The transition year is not a fiscal year of the company' USING ERRCODE = '23514';
  END IF;

  -- The transition is made in the first K3 year (35.7): that year's own
  -- framework, not the company's latest.
  IF (TG_OP = 'INSERT' OR NEW.fiscal_period_id IS DISTINCT FROM OLD.fiscal_period_id)
     AND public.fiscal_year_framework(NEW.company_id, NEW.fiscal_period_id) IS DISTINCT FROM 'k3' THEN
    RAISE EXCEPTION 'K3_TRANSITION_NOT_K3' USING ERRCODE = 'PT409',
      HINT = 'The transition year must be reported under K3.';
  END IF;

  IF TG_OP = 'INSERT' THEN
    IF NOT v_commit AND (
      NEW.journal_entry_id IS NOT NULL
      OR NEW.committed_at IS NOT NULL
      OR NEW.opening_deferred_tax <> 0
      OR jsonb_array_length(NEW.deferred_tax_items) > 0
    ) THEN
      RAISE EXCEPTION 'A K3 transition is committed only by commit_k3_transition' USING ERRCODE = '23514';
    END IF;
    RETURN NEW;
  END IF;

  IF NEW.id IS DISTINCT FROM OLD.id OR NEW.company_id IS DISTINCT FROM OLD.company_id THEN
    RAISE EXCEPTION 'A K3 transition''s identity is immutable' USING ERRCODE = '23514';
  END IF;

  IF NOT v_commit AND (
    NEW.journal_entry_id IS DISTINCT FROM OLD.journal_entry_id
    OR NEW.committed_at IS DISTINCT FROM OLD.committed_at
    OR NEW.opening_deferred_tax IS DISTINCT FROM OLD.opening_deferred_tax
    OR NEW.deferred_tax_items IS DISTINCT FROM OLD.deferred_tax_items
  ) THEN
    RAISE EXCEPTION 'A K3 transition is committed only by commit_k3_transition' USING ERRCODE = '23514';
  END IF;

  IF NOT v_commit AND public.k3_transition_is_committed(OLD.journal_entry_id, OLD.committed_at) THEN
    -- The notes (relief rules, principles) stay editable; what was booked
    -- does not.
    IF NEW.fiscal_period_id IS DISTINCT FROM OLD.fiscal_period_id
       OR NEW.deferred_tax_relief IS DISTINCT FROM OLD.deferred_tax_relief THEN
      RAISE EXCEPTION 'K3_TRANSITION_COMMITTED' USING ERRCODE = 'PT409',
        HINT = 'Reverse the transition voucher (storno) first.';
    END IF;
  END IF;

  IF NEW.fiscal_period_id IS DISTINCT FROM OLD.fiscal_period_id
     AND EXISTS (SELECT 1 FROM public.asset_transition_splits s WHERE s.transition_id = OLD.id) THEN
    RAISE EXCEPTION 'K3_TRANSITION_HAS_SPLITS' USING ERRCODE = 'PT409',
      HINT = 'Undo the component splits made at the transition first.';
  END IF;

  -- K3 35.27: the relief leaves no deferred tax in the opening balance. A
  -- transition whose voucher was reversed is open again and still holds the
  -- opening deferred tax it booked: choosing the relief clears it here, in
  -- the same write. A committed one never gets here (K3_TRANSITION_COMMITTED
  -- above).
  IF NEW.deferred_tax_relief AND NOT OLD.deferred_tax_relief THEN
    NEW.opening_deferred_tax := 0;
    NEW.deferred_tax_items := '[]'::jsonb;
  END IF;

  RETURN NEW;
END;
$function$;
CREATE OR REPLACE FUNCTION public.guard_kontantmetod_carry_delete()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM public.kontantmetod_cutoff_entries k
    WHERE k.journal_entry_id = OLD.id
      AND k.kind IN ('receivable_invoice', 'payable_invoice')
  ) THEN
    RETURN OLD;
  END IF;

  IF current_setting('nonox.sandbox_cleanup', true) = 'true'
     AND (SELECT bool_and(cs.is_sandbox IS TRUE) FROM public.company_settings cs
          WHERE cs.company_id = OLD.company_id) IS TRUE THEN
    RETURN OLD;
  END IF;

  RAISE EXCEPTION 'KONTANTMETOD_CARRY_DELETE_REFUSED'
    USING ERRCODE = '55000',
          DETAIL = format('verifikat %s is a posted kontantmetod year-end carry', OLD.id),
          HINT = 'Storno the carry on its own date instead of deleting it.';
END;
$function$;
CREATE OR REPLACE FUNCTION public.guard_payment_order_delete()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO 'public'
AS $function$
BEGIN
  IF OLD.submitted_at IS NULL AND OLD.provider_payment_id IS NULL AND OLD.batch_id IS NULL
     AND OLD.status IN ('draft', 'approved', 'cancelled') THEN
    RETURN OLD;
  END IF;
  -- The teardown runs inside cleanup_sandbox_user (its owner is the current
  -- user there); a sandbox company never holds an order, so this is a window,
  -- not a path anything takes.
  IF current_setting('nonox.allow_delete', true) = 'true'
     OR (current_setting('nonox.sandbox_cleanup', true) = 'true'
         AND current_user = (SELECT pg_catalog.pg_get_userbyid(p.proowner) FROM pg_catalog.pg_proc p
                              WHERE p.oid = 'public.cleanup_sandbox_user(uuid)'::pg_catalog.regprocedure)) THEN
    RETURN OLD;
  END IF;
  RAISE EXCEPTION 'payment_orders: an order that was sent to a bank is kept (status %)', OLD.status
    USING ERRCODE = 'check_violation';
END;
$function$;
CREATE OR REPLACE FUNCTION public.guard_payment_order_event_change()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO 'public'
AS $function$
BEGIN
  IF TG_OP = 'DELETE' THEN
    IF (OLD.payment_order_id IS NOT NULL
        AND NOT EXISTS (SELECT 1 FROM public.payment_orders po WHERE po.id = OLD.payment_order_id))
       OR (OLD.payment_order_id IS NULL AND OLD.batch_id IS NOT NULL
           AND NOT EXISTS (SELECT 1 FROM public.payment_order_batches b WHERE b.id = OLD.batch_id)) THEN
      RETURN OLD;
    END IF;
    IF current_setting('nonox.allow_delete', true) = 'true'
       OR (current_setting('nonox.sandbox_cleanup', true) = 'true'
           AND current_user = (SELECT pg_catalog.pg_get_userbyid(p.proowner) FROM pg_catalog.pg_proc p
                                WHERE p.oid = 'public.cleanup_sandbox_user(uuid)'::pg_catalog.regprocedure)) THEN
      RETURN OLD;
    END IF;
  END IF;
  RAISE EXCEPTION 'payment_order_events are append-only'
    USING ERRCODE = 'check_violation';
END;
$function$;
CREATE OR REPLACE FUNCTION public.guard_posted_entry_line_delete()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO 'public'
AS $function$
DECLARE
  v_status text;
  v_committed_at timestamptz;
BEGIN
  IF current_setting('nonox.allow_delete', true) = 'true' THEN
    RETURN OLD;
  END IF;

  SELECT je.status, je.committed_at
    INTO v_status, v_committed_at
    FROM public.journal_entries je
   WHERE je.id = OLD.journal_entry_id;

  IF v_status = 'cancelled' AND v_committed_at IS NOT NULL THEN
    RAISE EXCEPTION 'Cannot delete lines of a cancelled journal entry that was posted (id: %). Its lines are retained accounting records.',
      OLD.journal_entry_id
      USING ERRCODE = '42501';
  END IF;

  RETURN OLD;
END;
$function$;
CREATE OR REPLACE FUNCTION public.guard_reminder_batch_insert()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO 'public'
AS $function$
BEGIN
  IF current_user IN ('authenticated', 'anon') OR COALESCE(auth.role(), '') IN ('authenticated', 'anon') THEN
    RAISE EXCEPTION 'REMINDER_BATCH_SYSTEM_ONLY: a reminder batch is staged by NoNox only'
      USING ERRCODE = '42501';
  END IF;
  RETURN NEW;
END;
$function$;
CREATE OR REPLACE FUNCTION public.guard_reminders_automatic()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO 'public'
AS $function$
BEGIN
  IF NEW.send_invoice_reminders IS NOT TRUE THEN
    NEW.reminders_automatic_at := NULL;
    NEW.reminders_automatic_by := NULL;
  ELSIF current_user IN ('authenticated', 'anon') OR COALESCE(auth.role(), '') IN ('authenticated', 'anon') THEN
    -- A member's write never moves it: only NoNox, after the clean batches.
    IF TG_OP = 'UPDATE' THEN
      NEW.reminders_automatic_at := OLD.reminders_automatic_at;
      NEW.reminders_automatic_by := OLD.reminders_automatic_by;
    ELSE
      NEW.reminders_automatic_at := NULL;
      NEW.reminders_automatic_by := NULL;
    END IF;
  END IF;
  RETURN NEW;
END;
$function$;
CREATE OR REPLACE FUNCTION public.guard_salary_run_payment_file_version()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO 'public'
AS $function$
BEGIN
  IF TG_OP = 'INSERT' THEN
    IF NEW.payment_file_version <> 1 THEN
      RAISE EXCEPTION 'salary_runs: a new run starts at payment file version 1';
    END IF;
    RETURN NEW;
  END IF;

  IF NEW.payment_file_version IS DISTINCT FROM OLD.payment_file_version
     AND NOT (
       coalesce(current_setting('nonox.salary_payment_file_version_raise', true), '') = OLD.id::text
       AND NEW.payment_file_version = OLD.payment_file_version + 1
     ) THEN
    RAISE EXCEPTION 'salary_runs: the payment file version changes only by archiving a confirmed new version of the file';
  END IF;
  RETURN NEW;
END;
$function$;
CREATE OR REPLACE FUNCTION public.guard_self_billing_identity()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
BEGIN
  IF TG_OP = 'DELETE' THEN
    IF NOT OLD.is_self_billed OR OLD.document_id IS NULL THEN
      RETURN OLD;
    END IF;
    -- The sandbox teardown: flag set, running as its owner, and the row's
    -- company still marked as a sandbox (as block_delete_collected_payment).
    IF current_setting('nonox.sandbox_cleanup', true) = 'true'
       AND current_user = (SELECT pg_catalog.pg_get_userbyid(p.proowner) FROM pg_catalog.pg_proc p
            WHERE p.oid = 'public.cleanup_sandbox_user(uuid)'::pg_catalog.regprocedure)
       AND (SELECT pg_catalog.bool_and(cs.is_sandbox IS TRUE) FROM public.company_settings cs
            WHERE cs.company_id = OLD.company_id) IS TRUE THEN
      RETURN OLD;
    END IF;
    RAISE EXCEPTION 'SI_SELF_BILL_IMMUTABLE: an issued self-billing invoice cannot be deleted; correct it with a credit note'
      USING ERRCODE = 'P0001';
  END IF;

  IF NOT OLD.is_self_billed AND NOT NEW.is_self_billed THEN
    RETURN NEW;
  END IF;
  IF NEW.is_self_billed IS DISTINCT FROM OLD.is_self_billed
     OR NEW.self_billing_number IS DISTINCT FROM OLD.self_billing_number
     OR NEW.supplier_invoice_number IS DISTINCT FROM OLD.supplier_invoice_number
     OR NEW.self_billing_agreement_ref IS DISTINCT FROM OLD.self_billing_agreement_ref
     OR NEW.self_billing_snapshot IS DISTINCT FROM OLD.self_billing_snapshot THEN
    RAISE EXCEPTION 'SI_SELF_BILL_IMMUTABLE: the number, agreement and parties of an issued self-billing invoice cannot change'
      USING ERRCODE = 'P0001';
  END IF;
  RETURN NEW;
END;
$function$;
CREATE OR REPLACE FUNCTION public.guard_sie_execution_metadata()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO 'public'
AS $function$
BEGIN
  IF TG_OP = 'DELETE' THEN
    IF current_setting('nonox.sandbox_cleanup', true) = 'true'
      AND current_user = (SELECT pg_get_userbyid(proowner) FROM pg_proc
        WHERE oid = 'public.cleanup_sandbox_user(uuid)'::regprocedure)
      AND (SELECT bool_and(cs.is_sandbox IS TRUE) FROM public.company_settings cs
        WHERE cs.company_id = OLD.company_id) IS TRUE THEN RETURN OLD; END IF;
    RAISE EXCEPTION 'SIE execution history cannot be deleted' USING ERRCODE = '23514';
  END IF;
  IF current_user IN ('anon','authenticated','service_role')
     AND (NEW.job_state IS NOT NULL OR (TG_OP = 'UPDATE' AND OLD.job_state IS NOT NULL)) THEN
    RAISE EXCEPTION 'SIE execution metadata requires an authorized RPC' USING ERRCODE = '42501';
  END IF;
  IF TG_OP = 'UPDATE' AND OLD.job_state IN ('completed','undone')
     AND NEW.manifest IS DISTINCT FROM OLD.manifest THEN
    RAISE EXCEPTION 'SIE execution manifest is immutable' USING ERRCODE = '23514';
  END IF;
  RETURN NEW;
END;
$function$;
CREATE OR REPLACE FUNCTION public.guard_sie_repair_item()
 RETURNS trigger
 LANGUAGE plpgsql
AS $function$
BEGIN
  IF TG_OP = 'DELETE' AND current_setting('nonox.sandbox_cleanup', true) = 'true'
      AND current_user = (SELECT pg_get_userbyid(proowner) FROM pg_proc
        WHERE oid = 'public.cleanup_sandbox_user(uuid)'::regprocedure)
      AND (SELECT bool_and(cs.is_sandbox IS TRUE) FROM public.company_settings cs
        WHERE cs.company_id = OLD.company_id) IS TRUE THEN RETURN OLD; END IF;
  IF TG_OP='DELETE' OR current_user IN ('anon','authenticated','service_role') THEN
    RAISE EXCEPTION 'SIE repair scope is immutable' USING ERRCODE='42501';
  END IF;
  IF TG_OP='UPDATE' AND ((to_jsonb(NEW)-'reversal_id'-'cancelled_at'-'updated_at') IS DISTINCT FROM
    (to_jsonb(OLD)-'reversal_id'-'cancelled_at'-'updated_at') OR OLD.reversal_id IS NOT NULL OR OLD.cancelled_at IS NOT NULL) THEN
    RAISE EXCEPTION 'SIE repair receipt is immutable' USING ERRCODE='23514';
  END IF;
  RETURN NEW;
END;
$function$;
CREATE OR REPLACE FUNCTION public.guard_supplier_invoice_attest_marker()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
BEGIN
  IF current_user IN ('authenticated', 'anon') THEN
    RAISE EXCEPTION 'Attesten sätts bara när fakturan attesteras (Attestera på fakturan, API:t eller ett godkänt agentförslag).'
      USING ERRCODE = '42501',
            DETAIL = format('supplier invoice %s: approved_at and approved_by are written by the attest service only', NEW.id),
            HINT = 'POST /api/supplier-invoices/{id}/approve, POST /api/v1/companies/{companyId}/supplier-invoices/{id}/approve or nonox_approve_supplier_invoice.';
  END IF;
  RETURN NEW;
END;
$function$;
CREATE OR REPLACE FUNCTION public.guard_transition_split_components()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_row public.asset_components;
  v_split_date date;
BEGIN
  v_row := CASE WHEN TG_OP = 'DELETE' THEN OLD ELSE NEW END;
  IF current_setting('nonox.allow_delete', true) = 'true'
     OR coalesce(current_setting('nonox.asset_component_split', true), '') = 'on'
     OR coalesce(current_setting('nonox.asset_components_backfill', true), '') = 'on' THEN
    RETURN v_row;
  END IF;

  SELECT s.split_date INTO v_split_date
    FROM public.asset_transition_splits s
   WHERE s.asset_id = v_row.asset_id;
  IF NOT FOUND OR OLD.acquisition_date >= v_split_date THEN
    RETURN v_row;
  END IF;

  IF TG_OP = 'DELETE' THEN
    RAISE EXCEPTION 'ASSET_CORRECTION_BLOCKED' USING ERRCODE = 'PT409',
      HINT = 'The component was made by the K3 transition split: change or undo the split instead.';
  END IF;

  IF NEW.cost IS DISTINCT FROM OLD.cost
     OR NEW.opening_accumulated_depreciation IS DISTINCT FROM OLD.opening_accumulated_depreciation
     OR NEW.opening_depreciation_date IS DISTINCT FROM OLD.opening_depreciation_date
     OR NEW.acquisition_date IS DISTINCT FROM OLD.acquisition_date
     OR NEW.depreciation_start_date IS DISTINCT FROM OLD.depreciation_start_date THEN
    RAISE EXCEPTION 'ASSET_CORRECTION_BLOCKED' USING ERRCODE = 'PT409',
      HINT = 'The component was made by the K3 transition split: change or undo the split instead.';
  END IF;
  RETURN NEW;
END;
$function$;
CREATE OR REPLACE FUNCTION public.import_sie_chunk(p_company_id uuid, p_import_id uuid, p_worker_id uuid, p_attempt integer, p_phase text, p_chunk_no integer)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
 SET statement_timeout TO '30s'
AS $function$
DECLARE v_job public.sie_imports; v_chunk public.sie_import_chunks;
  v_result jsonb; v_bad_source text; v_new jsonb; v_existing jsonb; v_actor_type text;
BEGIN
  v_job := public.lock_sie_execution(p_company_id, p_import_id, p_worker_id, p_attempt);
  SELECT * INTO v_chunk FROM public.sie_import_chunks WHERE import_id = p_import_id
    AND phase = p_phase AND chunk_no = p_chunk_no FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'SIE chunk not found' USING ERRCODE = 'P0002'; END IF;
  IF v_chunk.state = 'completed' THEN RETURN v_chunk.result; END IF;
  -- A lease can expire during a slow transaction. Actual writer slots remain
  -- held until commit/rollback, so expiry cannot increase platform concurrency.
  IF NOT pg_try_advisory_xact_lock(hashtextextended('sie-writer-slot:0', 0)) AND
     NOT pg_try_advisory_xact_lock(hashtextextended('sie-writer-slot:1', 0)) THEN
    RAISE EXCEPTION 'SIE platform write capacity is busy' USING ERRCODE = '55P03';
  END IF;
  IF p_phase NOT IN ('vouchers','finalize') OR p_phase IS NULL OR v_job.job_phase <> p_phase OR
     (p_phase = 'vouchers' AND p_chunk_no <> v_job.chunks_done) OR
     EXISTS (SELECT 1 FROM public.sie_import_chunks WHERE import_id = p_import_id
       AND phase = p_phase AND chunk_no < p_chunk_no AND state <> 'completed') THEN
    RAISE EXCEPTION 'SIE chunk is out of order' USING ERRCODE = '55000';
  END IF;
  -- Private writer receives only frozen, bounded, company-owned payload.
  -- Validate account ownership here even if a service-role caller prepared it.
  IF EXISTS (SELECT 1 FROM jsonb_array_elements(v_chunk.payload) e,
    LATERAL jsonb_array_elements(e->'lines') l
    WHERE NOT EXISTS (SELECT 1 FROM public.chart_of_accounts a WHERE a.company_id = p_company_id
      AND a.account_number = l->>'account_number' AND a.id = (l->>'account_id')::uuid)) THEN
    RAISE EXCEPTION 'SIE account does not belong to company' USING ERRCODE = '42501';
  END IF;
  SELECT e->>'sourceId' INTO v_bad_source
  FROM jsonb_array_elements(v_chunk.payload) e JOIN public.journal_entries j
    ON j.company_id = p_company_id AND j.fiscal_period_id = v_job.fiscal_period_id
    AND ((j.import_batch_id = p_import_id AND j.source_ordinal = (e->>'sourceOrdinal')::integer)
      OR (j.source_type = 'import' AND j.status = 'posted' AND
        j.source_voucher_series = e->>'sourceSeries' AND j.source_voucher_number = (e->>'sourceNumber')::integer
        AND (v_job.base_import_id IS NULL OR j.import_batch_id = p_import_id OR EXISTS (
          SELECT 1 FROM public.sie_imports b WHERE b.id = j.import_batch_id AND b.company_id = p_company_id
            AND (b.migration_documentation->>'sourceSystem') IS NOT DISTINCT FROM (v_job.manifest->>'source_program')))))
  WHERE j.import_batch_id IS DISTINCT FROM p_import_id OR j.source_ordinal IS DISTINCT FROM (e->>'sourceOrdinal')::integer OR
    j.source_content_hash IS DISTINCT FROM encode(extensions.digest((e - 'sieImportId' - 'sourceOrdinal' - 'numberGap')::text,'sha256'),'hex')
  LIMIT 1;
  IF FOUND THEN RAISE EXCEPTION 'SIE conflicting voucher %', v_bad_source USING ERRCODE = '23505'; END IF;

  SELECT coalesce(jsonb_agg(e ORDER BY ord), '[]'::jsonb) INTO v_new
    FROM jsonb_array_elements(v_chunk.payload) WITH ORDINALITY p(e,ord)
    WHERE NOT EXISTS (SELECT 1 FROM public.journal_entries WHERE import_batch_id = p_import_id
      AND source_ordinal = (e->>'sourceOrdinal')::integer);
  SELECT coalesce(jsonb_agg(jsonb_build_object('id', j.id,'sourceId',e->>'sourceId',
      'sourceOrdinal',j.source_ordinal,'series',j.voucher_series,'voucherNumber',j.voucher_number,'sourceType',j.source_type)), '[]'::jsonb)
    INTO v_existing FROM jsonb_array_elements(v_chunk.payload) e JOIN public.journal_entries j
      ON j.import_batch_id = p_import_id AND j.source_ordinal = (e->>'sourceOrdinal')::integer;
  -- WHO the chunk's verifikat record as committer: the actor sealed into the
  -- manifest when the import was submitted (the user, key or OAuth client),
  -- not the worker or cron running the chunk. write_sie_job_entries stamps
  -- it from these transaction-local settings, which the audit triggers read
  -- too. A type outside the committed_actor_type list is dropped, never a
  -- reason to fail the chunk; set on every chunk, so nothing carries over.
  v_actor_type := v_job.manifest #>> '{commit_actor,type}';
  IF v_actor_type NOT IN ('user','api_key','mcp_oauth','cron','system','agent_chat','service_account') THEN
    v_actor_type := NULL;
  END IF;
  PERFORM set_config('nonox.actor_type', coalesce(v_actor_type, ''), true);
  PERFORM set_config('nonox.actor_label', CASE WHEN v_actor_type IS NULL THEN ''
    ELSE coalesce(left(v_job.manifest #>> '{commit_actor,label}', 200), '') END, true);
  v_result := public.write_sie_job_entries(p_company_id, coalesce(v_job.execution_actor_id, v_job.user_id), v_job.fiscal_period_id, v_new);
  v_result := jsonb_build_object('inserted_entries', v_existing || (v_result->'inserted_entries'));
  UPDATE public.sie_import_chunks SET state = 'completed', result = v_result, completed_at = clock_timestamp()
    WHERE id = v_chunk.id;
  UPDATE public.sie_imports SET transactions_count = transactions_count + jsonb_array_length(v_new),
    chunks_done = chunks_done + CASE WHEN p_phase = 'vouchers' THEN 1 ELSE 0 END,
    job_phase = CASE WHEN p_phase = 'vouchers' AND chunks_done + 1 = chunks_total THEN 'finalize' ELSE job_phase END,
    job_state = CASE WHEN p_phase = 'vouchers' AND chunks_done + 1 = chunks_total THEN 'finalizing' ELSE job_state END,
    consecutive_failures = 0, error_message = NULL
    WHERE id = p_import_id;
  RETURN v_result;
END;
$function$;
CREATE OR REPLACE FUNCTION public.inventory_count_rows_guard()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO 'public'
AS $function$
DECLARE
  v_count_id uuid;
  v_company uuid;
  v_status text;
  v_signing uuid;
BEGIN
  IF pg_trigger_depth() > 1 OR current_setting('nonox.allow_delete', true) = 'true' THEN
    IF TG_OP = 'DELETE' THEN
      RETURN OLD;
    END IF;
    RETURN NEW;
  END IF;

  IF TG_OP = 'DELETE' THEN
    v_count_id := OLD.inventory_count_id;
  ELSE
    v_count_id := NEW.inventory_count_id;
  END IF;
  SELECT company_id, status, signing_request_id INTO v_company, v_status, v_signing
    FROM public.inventory_counts WHERE id = v_count_id;
  IF TG_OP <> 'DELETE' THEN
    IF v_company IS DISTINCT FROM NEW.company_id THEN
      RAISE EXCEPTION 'INVENTORY_COUNT_NOT_FOUND: the row belongs to a count of another company' USING ERRCODE = '42501';
    END IF;
  END IF;
  IF v_status IS DISTINCT FROM 'draft' OR v_signing IS NOT NULL THEN
    RAISE EXCEPTION 'INVENTORY_COUNT_LOCKED: the rows of a signed inventory count never change' USING ERRCODE = '55000';
  END IF;
  IF TG_OP = 'UPDATE' AND NEW.inventory_count_id <> OLD.inventory_count_id THEN
    RAISE EXCEPTION 'INVENTORY_COUNT_LOCKED: a row stays on its count' USING ERRCODE = '55000';
  END IF;
  IF TG_OP = 'DELETE' THEN
    RETURN OLD;
  END IF;
  RETURN NEW;
END;
$function$;
CREATE OR REPLACE FUNCTION public.inventory_counts_guard()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO 'public'
AS $function$
BEGIN
  IF pg_trigger_depth() > 1 OR current_setting('nonox.allow_delete', true) = 'true' THEN
    IF TG_OP = 'DELETE' THEN
      RETURN OLD;
    END IF;
    RETURN NEW;
  END IF;

  IF TG_OP = 'DELETE' THEN
    IF OLD.status <> 'draft' THEN
      RAISE EXCEPTION 'INVENTORY_COUNT_LOCKED: a signed inventory count is kept' USING ERRCODE = '55000';
    END IF;
    RETURN OLD;
  END IF;

  IF NEW.company_id <> OLD.company_id OR NEW.fiscal_period_id <> OLD.fiscal_period_id OR NEW.user_id <> OLD.user_id THEN
    RAISE EXCEPTION 'INVENTORY_COUNT_LOCKED: the company and fiscal year of a count never change' USING ERRCODE = '55000';
  END IF;

  IF OLD.status = 'draft' THEN
    IF NEW.status = 'booked' THEN
      RAISE EXCEPTION 'INVENTORY_COUNT_NOT_SIGNED: a count is signed before it is booked' USING ERRCODE = '55000';
    END IF;
    RETURN NEW;
  END IF;

  IF OLD.status = 'signed' THEN
    IF NEW.balance_date IS DISTINCT FROM OLD.balance_date
       OR NEW.count_date IS DISTINCT FROM OLD.count_date
       OR NEW.roll_forward_note IS DISTINCT FROM OLD.roll_forward_note
       OR NEW.note IS DISTINCT FROM OLD.note
       OR NEW.signer_name IS DISTINCT FROM OLD.signer_name
       OR NEW.signed_at IS DISTINCT FROM OLD.signed_at
       OR NEW.signing_request_id IS DISTINCT FROM OLD.signing_request_id
       OR (OLD.signed_document_id IS NOT NULL AND NEW.signed_document_id IS DISTINCT FROM OLD.signed_document_id)
       OR NEW.status NOT IN ('signed', 'booked')
       OR (NEW.status = 'signed' AND (NEW.journal_entry_id IS NOT NULL OR NEW.booked_at IS NOT NULL)) THEN
      RAISE EXCEPTION 'INVENTORY_COUNT_LOCKED: a signed inventory count only gets booked' USING ERRCODE = '55000';
    END IF;
    RETURN NEW;
  END IF;

  -- booked: the record of what was booked.
  IF ROW(NEW.status, NEW.balance_date, NEW.count_date, NEW.roll_forward_note, NEW.note, NEW.signer_name,
         NEW.signed_at, NEW.signing_request_id, NEW.journal_entry_id, NEW.booked_at)
     IS DISTINCT FROM
     ROW(OLD.status, OLD.balance_date, OLD.count_date, OLD.roll_forward_note, OLD.note, OLD.signer_name,
         OLD.signed_at, OLD.signing_request_id, OLD.journal_entry_id, OLD.booked_at)
     OR (OLD.signed_document_id IS NOT NULL AND NEW.signed_document_id IS DISTINCT FROM OLD.signed_document_id) THEN
    RAISE EXCEPTION 'INVENTORY_COUNT_LOCKED: a booked inventory count never changes' USING ERRCODE = '55000';
  END IF;
  RETURN NEW;
END;
$function$;
CREATE OR REPLACE FUNCTION public.invoice_number_series_position(p_company_id uuid, p_prefix text, p_counter bigint, p_proforma boolean)
 RETURNS TABLE(next_value bigint, highest_value bigint, width integer)
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  WITH series AS (
    SELECT
      substr(i.invoice_number, length(p_prefix) + 1) AS digits,
      substr(i.invoice_number, length(p_prefix) + 1)::numeric AS v,
      -- NoNox's own year-style numbers (20260510120000 dropped the
      -- year): the last one in prod was issued 2026-05-09.
      (i.created_at < timestamptz '2026-05-11 00:00:00+00'
        AND substr(i.invoice_number, length(p_prefix) + 1) ~ '^20[0-9]{2}[0-9]{3,}$') AS closed
    FROM public.invoices i
    WHERE i.company_id = p_company_id
      AND i.invoice_number IS NOT NULL
      AND CASE
            WHEN p_proforma THEN i.document_type = 'proforma'
            ELSE COALESCE(i.document_type, 'invoice') = 'invoice'
          END
      AND starts_with(i.invoice_number, p_prefix)
      AND substr(i.invoice_number, length(p_prefix) + 1) ~ '^[0-9]{1,15}$'
  ),
  used AS (
    SELECT DISTINCT v FROM series WHERE v >= p_counter
  ),
  -- A run of consecutive used values starting at the counter has
  -- v - row_number() = counter - 1 on every row.
  run AS (
    SELECT v, v - row_number() OVER (ORDER BY v) AS grp FROM used
  )
  SELECT
    CASE
      WHEN NOT EXISTS (SELECT 1 FROM used WHERE v = p_counter) THEN p_counter
      ELSE (SELECT max(v) + 1 FROM run WHERE grp = p_counter - 1)::bigint
    END AS next_value,
    (SELECT max(v) FROM series WHERE NOT closed)::bigint AS highest_value,
    COALESCE(
      (SELECT length(s.digits) FROM series s
       WHERE NOT s.closed
       ORDER BY s.v DESC, length(s.digits) DESC
       LIMIT 1),
      3
    )::integer AS width
$function$;
CREATE OR REPLACE FUNCTION public.invoice_write_offs_immutable()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
BEGIN
  IF TG_OP = 'DELETE'
     AND current_setting('nonox.sandbox_cleanup', true) = 'true'
     AND current_user = (SELECT pg_catalog.pg_get_userbyid(p.proowner) FROM pg_catalog.pg_proc p
          WHERE p.oid = 'public.cleanup_sandbox_user(uuid)'::pg_catalog.regprocedure)
     AND (SELECT pg_catalog.bool_and(cs.is_sandbox IS TRUE) FROM public.company_settings cs
          WHERE cs.company_id = OLD.company_id) IS TRUE THEN
    RETURN OLD;
  END IF;
  RAISE EXCEPTION 'invoice_write_offs is append-only: rows cannot be changed or deleted'
    USING ERRCODE = 'restrict_violation';
END;
$function$;
CREATE OR REPLACE FUNCTION public.issue_oauth_partner_client_secret(p_slug text, p_overlap interval DEFAULT '7 days'::interval)
 RETURNS TABLE(client_id text, client_secret text, client_id_issued_at bigint, client_secret_expires_at bigint, previous_secrets_expire_at timestamp with time zone)
 LANGUAGE plpgsql
 SET search_path TO 'public'
AS $function$
DECLARE
  v_issued_at timestamptz;
  v_until     timestamptz;
  v_previous  integer;
  v_secret    text;
BEGIN
  IF p_overlap IS NULL OR p_overlap < interval '0' OR p_overlap > interval '30 days' THEN
    RAISE EXCEPTION 'issue_oauth_partner_client_secret: the overlap must be between 0 and 30 days'
      USING ERRCODE = '22023';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM public.oauth_partner_clients c
     WHERE c.slug = p_slug AND c.revoked_at IS NULL
  ) THEN
    RAISE EXCEPTION 'issue_oauth_partner_client_secret: no active partner client has the slug %', p_slug
      USING ERRCODE = 'P0002';
  END IF;

  PERFORM pg_advisory_xact_lock(hashtextextended('oauth_partner_client_secret:' || p_slug, 0));

  SELECT min(c.created_at) INTO v_issued_at
    FROM public.oauth_partner_clients c
   WHERE c.slug = p_slug;

  v_until := now() + p_overlap;
  UPDATE public.oauth_partner_client_secrets s
     SET expires_at = least(coalesce(s.expires_at, 'infinity'::timestamptz), v_until)
   WHERE s.slug = p_slug
     AND s.revoked_at IS NULL
     AND (s.expires_at IS NULL OR s.expires_at > now());
  GET DIAGNOSTICS v_previous = ROW_COUNT;

  v_secret := 'nonox_cs_' || encode(public.gen_random_bytes(32), 'hex');
  INSERT INTO public.oauth_partner_client_secrets (slug, secret_hash)
  VALUES (p_slug, encode(sha256(convert_to(v_secret, 'UTF8')), 'hex'));

  RETURN QUERY SELECT
    p_slug,
    v_secret,
    extract(epoch FROM v_issued_at)::bigint,
    0::bigint,
    CASE WHEN v_previous > 0 THEN v_until END;
END;
$function$;
CREATE OR REPLACE FUNCTION public.journal_entry_rattelse_log_immutable()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
BEGIN
  IF TG_OP = 'DELETE'
     AND current_setting('nonox.sandbox_cleanup', true) = 'true'
     AND (SELECT bool_and(cs.is_sandbox IS TRUE) FROM public.company_settings cs
          WHERE cs.company_id = OLD.company_id) IS TRUE THEN
    RETURN OLD;
  END IF;
  RAISE EXCEPTION 'journal_entry_rattelse_log är oföränderlig: rader kan inte ändras eller tas bort.';
END;
$function$;
CREATE OR REPLACE FUNCTION public.ledger_entry_sums_min_left_out()
 RETURNS integer
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  SELECT coalesce(nullif(current_setting('nonox.entry_sums_min_left_out', true), '')::integer, 1000)
$function$;
CREATE OR REPLACE FUNCTION public.log_committed_at_override(p_entry journal_entries, p_jwt_role text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  -- clock_timestamp(), not now(): the seeding flows post many entries inside
  -- one transaction, and now() would stamp every override with the
  -- transaction start instead of the moment it actually happened.
  v_wall_clock timestamptz := clock_timestamp();
BEGIN
  INSERT INTO public.audit_log (
    user_id, company_id, action, table_name, record_id, actor_id,
    old_state, new_state, description, actor_type, actor_label
  )
  VALUES (
    COALESCE(auth.uid(), p_entry.user_id),
    p_entry.company_id,
    'COMMITTED_AT_OVERRIDE',
    'journal_entries',
    p_entry.id,
    COALESCE(auth.uid(), p_entry.user_id),
    NULL,
    jsonb_build_object(
      'preset_committed_at', p_entry.committed_at,
      'wall_clock', v_wall_clock,
      'jwt_role', COALESCE(NULLIF(p_jwt_role, ''), 'none')
    ),
    format(
      'Preserved preset committed_at %s on draft-to-posted; wall clock %s (jwt role: %s)',
      p_entry.committed_at, v_wall_clock, COALESCE(NULLIF(p_jwt_role, ''), 'none')
    ),
    COALESCE(NULLIF(current_setting('nonox.actor_type', true), ''), 'system'),
    NULLIF(current_setting('nonox.actor_label', true), '')
  );
END;
$function$;
CREATE OR REPLACE FUNCTION public.mark_entry_as_opening_balance(p_company_id uuid, p_entry_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_caller_role     text;
  v_entry           record;
  v_is_closed       boolean;
  v_locked_at       timestamptz;
  v_period_start    date;
  v_has_bank_line   boolean;
  v_old_source_type text;
  v_jwt_role        text := coalesce(nullif(current_setting('request.jwt.claims', true), '')::jsonb ->> 'role', '');
BEGIN
  -- Tenant guard: anon/authenticated may only act on their own companies;
  -- service_role / direct access (no JWT role) bypasses BY DESIGN.
  -- NULL-safe membership predicate (20260703180000): the raw
  -- NOT IN (SELECT user_company_ids()) pattern skips the deny branch on
  -- UNKNOWN and is ratchet-blocked by null-safe-tenant-guards.pg.test.
  IF v_jwt_role IN ('anon', 'authenticated')
     AND NOT public.caller_is_company_member(p_company_id) THEN
    RAISE EXCEPTION 'unauthorized: caller is not a member of company %', p_company_id
      USING ERRCODE = '42501';
  END IF;

  -- Owner/admin only (defense in depth alongside RLS; the function is SECURITY
  -- DEFINER so it must enforce tenancy + role itself).
  SELECT cm.role INTO v_caller_role
  FROM company_members cm
  WHERE cm.company_id = p_company_id
    AND cm.user_id = auth.uid();

  IF v_caller_role IS NULL OR v_caller_role NOT IN ('owner', 'admin') THEN
    RAISE EXCEPTION 'Only company owners and admins can re-tag opening balances';
  END IF;

  SELECT * INTO v_entry
  FROM journal_entries
  WHERE id = p_entry_id
    AND company_id = p_company_id
  FOR UPDATE;

  IF v_entry IS NULL THEN
    RAISE EXCEPTION 'Journal entry not found';
  END IF;

  IF v_entry.status <> 'posted' THEN
    RAISE EXCEPTION 'Only posted entries can be re-tagged as opening balance (current status: %)', v_entry.status;
  END IF;

  IF v_entry.source_type NOT IN ('manual', 'import') THEN
    RAISE EXCEPTION 'Only manual/import entries can be re-tagged as opening balance (current source_type: %)', v_entry.source_type;
  END IF;

  -- Must touch a bank/cash account. Re-tagging excludes the WHOLE entry from the
  -- reconciliation period movement, so it must genuinely be a bank-account IB.
  SELECT EXISTS (
    SELECT 1 FROM journal_entry_lines l
    WHERE l.journal_entry_id = p_entry_id
      AND l.account_number IN ('1910','1920','1930','1931','1932','1940','1941','1950')
  ) INTO v_has_bank_line;

  IF NOT v_has_bank_line THEN
    RAISE EXCEPTION 'Entry does not touch a bank/cash account (19xx); refusing to tag as opening balance';
  END IF;

  -- An entry with a linked bank transaction has a bank-feed counterpart and is
  -- therefore not an opening balance (a genuine IB predates the feed). It would
  -- also strand the linked transaction against an excluded entry, creating a
  -- permanent reconciliation difference. Unlink first if the tag is truly right.
  -- The pointer and the junction (1:N slices, bulk-book, residual) alike.
  IF EXISTS (
    SELECT 1 FROM transactions t
    WHERE t.journal_entry_id = p_entry_id
      AND t.company_id = p_company_id
  ) OR EXISTS (
    SELECT 1 FROM transaction_voucher_links l
    WHERE l.journal_entry_id = p_entry_id
      AND l.company_id = p_company_id
  ) THEN
    RAISE EXCEPTION 'Entry has linked bank transactions; unlink them before re-tagging as opening balance';
  END IF;

  SELECT is_closed, locked_at, period_start INTO v_is_closed, v_locked_at, v_period_start
  FROM fiscal_periods
  WHERE id = v_entry.fiscal_period_id;

  -- An opening balance is the position at the start of a fiscal year, so it
  -- is dated on that year's first day. A mid-year verifikat (a rättelse, a
  -- payment) is a movement in the year, never an IB.
  IF v_entry.entry_date IS DISTINCT FROM v_period_start THEN
    RAISE EXCEPTION 'Only an entry dated on the first day of its fiscal period can be re-tagged as opening balance (entry date %, period start %)',
      v_entry.entry_date, v_period_start;
  END IF;

  -- Respect period lock (mirror delete_last_voucher). enforce_period_lock would
  -- block the UPDATE anyway; we refuse first with a clearer message.
  IF v_is_closed THEN
    RAISE EXCEPTION 'Cannot re-tag an entry in a closed fiscal period';
  END IF;
  IF v_locked_at IS NOT NULL THEN
    RAISE EXCEPTION 'Cannot re-tag an entry in a locked fiscal period';
  END IF;

  v_old_source_type := v_entry.source_type;

  -- Transaction-local bypass consumed by the immutability carve-out
  -- (20260613120000).
  PERFORM set_config('nonox.allow_source_type_retag', 'true', true);

  UPDATE journal_entries
  SET source_type = 'opening_balance'
  WHERE id = p_entry_id
    AND company_id = p_company_id;

  -- Provenance row (write_audit_log also logs old/new state via the AFTER trigger;
  -- this adds the human-readable reason, matching the delete_last_voucher pattern).
  INSERT INTO audit_log (user_id, company_id, action, table_name, record_id, actor_id, description)
  VALUES (
    v_entry.user_id,
    p_company_id,
    'UPDATE',
    'journal_entries',
    p_entry_id,
    auth.uid(),
    'Re-tagged source_type ' || v_old_source_type || ' -> opening_balance ' ||
    '(mark_entry_as_opening_balance RPC, caller: ' || auth.uid() || ')'
  );

  RETURN jsonb_build_object(
    'retagged', true,
    'entry_id', p_entry_id,
    'previous_source_type', v_old_source_type,
    'voucher_series', v_entry.voucher_series,
    'voucher_number', v_entry.voucher_number
  );
END;
$function$;
CREATE OR REPLACE FUNCTION public.owner_loans_guard()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO 'public'
AS $function$
BEGIN
  IF pg_trigger_depth() > 1 OR current_setting('nonox.allow_delete', true) = 'true' THEN
    RETURN CASE WHEN TG_OP = 'DELETE' THEN OLD ELSE NEW END;
  END IF;
  IF TG_OP = 'DELETE' THEN
    RAISE EXCEPTION 'OWNER_LOAN_APPEND_ONLY: a loan is repaid or cancelled, never deleted'
      USING ERRCODE = 'check_violation';
  END IF;
  IF NEW.company_id IS DISTINCT FROM OLD.company_id
     OR NEW.created_by IS DISTINCT FROM OLD.created_by
     OR NEW.created_at IS DISTINCT FROM OLD.created_at THEN
    RAISE EXCEPTION 'OWNER_LOAN_APPEND_ONLY: who registered a loan and when never change'
      USING ERRCODE = 'check_violation';
  END IF;
  RETURN NEW;
END;
$function$;
CREATE OR REPLACE FUNCTION public.party_person_private_history_append_only()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO 'public'
AS $function$
BEGIN
  -- A row leaves only with its party or company (the cascade runs at trigger
  -- depth > 1) or under the operator and sandbox-teardown override.
  IF TG_OP = 'DELETE'
     AND (pg_trigger_depth() > 1 OR current_setting('nonox.allow_delete', true) = 'true') THEN
    RETURN OLD;
  END IF;
  RAISE EXCEPTION 'SHARE_REGISTER_APPEND_ONLY: earlier particulars of a holder are kept as they were (% refused)', TG_OP
    USING ERRCODE = 'check_violation';
END;
$function$;
CREATE OR REPLACE FUNCTION public.pause_agent_identity(p_id uuid)
 RETURNS agent_identities
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_uid uuid := auth.uid();
  v_row public.agent_identities;
BEGIN
  SELECT * INTO v_row FROM public.agent_identities WHERE id = p_id FOR UPDATE;

  IF NOT FOUND OR v_uid IS NULL OR v_row.sponsor_user_id IS DISTINCT FROM v_uid THEN
    RAISE EXCEPTION 'AGENT_IDENTITY_NOT_FOUND: no such agent among the ones you answer for'
      USING ERRCODE = 'P0002';
  END IF;
  IF v_row.revoked_at IS NOT NULL THEN
    RAISE EXCEPTION 'AGENT_IDENTITY_REVOKED: the agent is revoked'
      USING ERRCODE = '55000';
  END IF;
  IF v_row.paused_at IS NOT NULL THEN
    RETURN v_row;
  END IF;

  UPDATE public.agent_identities
     SET paused_at = now(),
         paused_by = v_uid
   WHERE id = p_id
  RETURNING * INTO v_row;

  UPDATE public.mcp_tasks t
     SET status = 'cancelled',
         status_message = 'Den här agenten är pausad i NoNox. Den som ansvarar för den kan återuppta den under Inställningar.'
   WHERE t.user_id = v_row.sponsor_user_id
     AND t.status IN ('working', 'input_required')
     AND t.api_key_id IN (
       SELECT ak.id FROM public.api_keys ak WHERE ak.agent_identity_id = p_id
     );

  RETURN v_row;
END;
$function$;
CREATE OR REPLACE FUNCTION public.payment_match_log_immutable()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
BEGIN
  -- Sandbox teardown removes the whole demo tenant; its match log goes with
  -- it. Two accepted row shapes: a company_id that provably belongs to a
  -- sandbox company, or a NULL company_id whose user is provably a sandbox
  -- user. The second branch is the whole point of splitting this off
  -- audit_log_immutable(), and it only works while the company_settings row
  -- still exists, which is why cleanup_sandbox_user deletes these rows
  -- explicitly rather than letting the auth.users cascade reach them.
  -- UPDATE stays forbidden even during teardown.
  IF TG_OP = 'DELETE'
     AND current_setting('nonox.sandbox_cleanup', true) = 'true'
     AND (
       (OLD.company_id IS NOT NULL AND EXISTS (
          SELECT 1 FROM public.company_settings cs
          WHERE cs.company_id = OLD.company_id AND cs.is_sandbox = true
        ))
       OR
       (OLD.company_id IS NULL AND EXISTS (
          SELECT 1 FROM public.company_settings cs
          WHERE cs.user_id = OLD.user_id AND cs.is_sandbox = true
        ))
     ) THEN
    RETURN OLD;
  END IF;

  -- Same wording as audit_log_immutable(): app/api/transactions/[id]/route.ts
  -- matches this text to turn the cascade refusal into a Swedish 409.
  RAISE EXCEPTION 'Audit log entries cannot be modified or deleted';
END;
$function$;
CREATE OR REPLACE FUNCTION public.record_invoice_write_off(p_id uuid, p_company_id uuid, p_invoice_id uuid, p_kind text, p_entry_date date, p_amount numeric, p_net_amount numeric, p_vat_amount numeric, p_vat_by_rate jsonb, p_reserve_released numeric, p_journal_entry_id uuid, p_evidence_document_id uuid, p_reason text, p_case_id uuid, p_reverses_id uuid, p_decided_by uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_actor uuid := (SELECT auth.uid());
  v_decided_by uuid;
  v_invoice record;
  v_entry record;
  v_reversed record;
  v_status text;
  v_amount numeric := p_amount;
  v_net numeric := p_net_amount;
  v_vat numeric := COALESCE(p_vat_amount, 0);
  v_shares jsonb := COALESCE(p_vat_by_rate, '[]'::jsonb);
  v_released numeric := COALESCE(p_reserve_released, 0);
  v_reserve_cr numeric;
  v_receivable_cr numeric;
BEGIN
  IF v_actor IS NOT NULL THEN
    IF NOT EXISTS (
      SELECT 1 FROM public.company_members m
      WHERE m.company_id = p_company_id AND m.user_id = v_actor AND m.role <> 'viewer'
    ) THEN
      RAISE EXCEPTION 'CUSTOMER_LOSS_FORBIDDEN: not a writer in this company'
        USING ERRCODE = 'insufficient_privilege';
    END IF;
    v_decided_by := v_actor;
  ELSE
    v_decided_by := p_decided_by;
  END IF;

  SELECT i.id, i.status, i.currency, i.paid_amount, i.due_date, i.journal_entry_id
    INTO v_invoice
    FROM public.invoices i
    WHERE i.id = p_invoice_id AND i.company_id = p_company_id
    FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'CUSTOMER_LOSS_INVOICE_NOT_FOUND: invoice % not found in company %', p_invoice_id, p_company_id
      USING ERRCODE = 'no_data_found';
  END IF;
  IF COALESCE(v_invoice.currency, 'SEK') <> 'SEK' THEN
    RAISE EXCEPTION 'CUSTOMER_LOSS_CURRENCY_UNSUPPORTED: only SEK invoices'
      USING ERRCODE = 'check_violation';
  END IF;

  IF p_journal_entry_id IS NOT NULL THEN
    SELECT je.id, je.status, je.source_type, je.source_id, je.reverses_id, je.entry_date
      INTO v_entry
      FROM public.journal_entries je
      WHERE je.id = p_journal_entry_id AND je.company_id = p_company_id;
    IF NOT FOUND THEN
      RAISE EXCEPTION 'CUSTOMER_LOSS_VOUCHER_MISMATCH: voucher % not found in company %', p_journal_entry_id, p_company_id
        USING ERRCODE = 'check_violation';
    END IF;
    IF v_entry.entry_date <> p_entry_date THEN
      RAISE EXCEPTION 'CUSTOMER_LOSS_VOUCHER_MISMATCH: the row date must be the voucher date'
        USING ERRCODE = 'check_violation';
    END IF;
  END IF;

  IF p_evidence_document_id IS NOT NULL AND NOT EXISTS (
    SELECT 1 FROM public.document_attachments d
    WHERE d.id = p_evidence_document_id AND d.company_id = p_company_id
  ) THEN
    RAISE EXCEPTION 'CUSTOMER_LOSS_EVIDENCE_NOT_FOUND: document % not found in company %', p_evidence_document_id, p_company_id
      USING ERRCODE = 'check_violation';
  END IF;

  IF p_case_id IS NOT NULL AND NOT EXISTS (
    SELECT 1 FROM public.collection_cases c
    WHERE c.id = p_case_id AND c.company_id = p_company_id AND c.invoice_id = p_invoice_id
  ) THEN
    RAISE EXCEPTION 'CUSTOMER_LOSS_CASE_MISMATCH: case % is not this invoice''s', p_case_id
      USING ERRCODE = 'check_violation';
  END IF;

  IF p_kind = 'annulled' THEN
    SELECT w.* INTO v_reversed
      FROM public.invoice_write_offs w
      WHERE w.id = p_reverses_id AND w.invoice_id = p_invoice_id AND w.company_id = p_company_id;
    IF NOT FOUND OR v_reversed.kind = 'annulled' OR v_reversed.journal_entry_id IS NULL THEN
      RAISE EXCEPTION 'CUSTOMER_LOSS_ANNUL_INVALID: nothing to annul'
        USING ERRCODE = 'check_violation';
    END IF;
    IF EXISTS (SELECT 1 FROM public.invoice_write_offs a WHERE a.reverses_id = v_reversed.id) THEN
      RAISE EXCEPTION 'CUSTOMER_LOSS_ANNUL_INVALID: the decision is already annulled'
        USING ERRCODE = 'check_violation';
    END IF;
    IF p_journal_entry_id IS NULL THEN
      RAISE EXCEPTION 'CUSTOMER_LOSS_VOUCHER_MISMATCH: an annulment names the storno of the decision''s voucher'
        USING ERRCODE = 'check_violation';
    END IF;
    IF v_entry.source_type <> 'storno' OR v_entry.reverses_id IS DISTINCT FROM v_reversed.journal_entry_id THEN
      RAISE EXCEPTION 'CUSTOMER_LOSS_VOUCHER_MISMATCH: an annulment names the storno of the decision''s voucher'
        USING ERRCODE = 'check_violation';
    END IF;
    -- The annulment undoes exactly what the decision recorded.
    v_amount := v_reversed.amount;
    v_net := v_reversed.net_amount;
    v_vat := v_reversed.vat_amount;
    v_shares := v_reversed.vat_by_rate;
    v_released := v_reversed.reserve_released;
  ELSIF p_journal_entry_id IS NOT NULL THEN
    IF v_entry.source_type <> 'customer_loss' OR v_entry.source_id IS DISTINCT FROM p_id
       OR v_entry.status <> 'posted' THEN
      RAISE EXCEPTION 'CUSTOMER_LOSS_VOUCHER_MISMATCH: the voucher is not this decision''s posted customer_loss voucher'
        USING ERRCODE = 'check_violation';
    END IF;

    -- The reserve and receivable lines carry the row's amounts.
    SELECT
      COALESCE(sum(l.credit_amount - l.debit_amount) FILTER (WHERE l.account_number = '1519'), 0),
      COALESCE(sum(l.credit_amount - l.debit_amount) FILTER (
        WHERE l.account_number ~ '^151[0-9]$' AND l.account_number NOT IN ('1513', '1519')), 0)
      INTO v_reserve_cr, v_receivable_cr
      FROM public.journal_entry_lines l
      WHERE l.journal_entry_id = p_journal_entry_id;
    IF (p_kind = 'doubtful' AND (v_reserve_cr <> v_net OR v_receivable_cr <> 0))
       OR (p_kind = 'reversed_doubtful' AND (-v_reserve_cr <> v_net OR v_receivable_cr <> 0))
       OR (p_kind = 'confirmed' AND (v_receivable_cr <> v_amount OR -v_reserve_cr <> v_released))
       OR (p_kind = 'recovered' AND (v_receivable_cr <> 0 OR v_reserve_cr <> 0)) THEN
      RAISE EXCEPTION 'CUSTOMER_LOSS_VOUCHER_MISMATCH: the voucher''s 1519 and 151x lines do not carry the decision''s amounts'
        USING ERRCODE = 'check_violation';
    END IF;
  END IF;

  -- The output VAT a konstaterad or recovery row records is what the
  -- momsdeklaration reads: well-formed shares that sum to vat_amount, each
  -- base matching its VAT at its rate, and account by account what the
  -- voucher moved on 26xx (debit for konstaterad, credit for a recovery).
  IF jsonb_typeof(v_shares) <> 'array' THEN
    RAISE EXCEPTION 'CUSTOMER_LOSS_VAT_MISMATCH: vat_by_rate is not a list'
      USING ERRCODE = 'check_violation';
  END IF;
  IF p_kind IN ('confirmed', 'recovered') THEN
    IF EXISTS (
      SELECT 1 FROM jsonb_array_elements(v_shares) s
      WHERE jsonb_typeof(s) <> 'object'
         OR NOT (s ? 'account' AND s ? 'rate' AND s ? 'vat' AND s ? 'base')
         OR (s ->> 'account') !~ '^26[0-9]{2}$'
         OR (s ->> 'rate')::numeric NOT IN (25, 12, 6)
         OR (s ->> 'vat')::numeric <= 0
         OR abs((s ->> 'base')::numeric * (s ->> 'rate')::numeric / 100 - (s ->> 'vat')::numeric) > 0.01
    ) OR COALESCE((SELECT sum((s ->> 'vat')::numeric) FROM jsonb_array_elements(v_shares) s), 0) <> v_vat THEN
      RAISE EXCEPTION 'CUSTOMER_LOSS_VAT_MISMATCH: vat_by_rate does not add up to vat_amount'
        USING ERRCODE = 'check_violation';
    END IF;

    IF p_journal_entry_id IS NULL THEN
      -- Only a claim that never reached the ledger as a fordran (kontantmetoden)
      -- is written off without a voucher, and it has no VAT to take back.
      IF v_vat <> 0 OR EXISTS (
        SELECT 1
          FROM public.journal_entries je
          JOIN public.journal_entry_lines l ON l.journal_entry_id = je.id
          WHERE je.id = v_invoice.journal_entry_id
            AND je.company_id = p_company_id
            AND je.status = 'posted'
            AND l.account_number ~ '^151[0-9]$'
            AND l.account_number NOT IN ('1513', '1519')
            AND l.debit_amount > 0
      ) THEN
        RAISE EXCEPTION 'CUSTOMER_LOSS_VOUCHER_MISMATCH: a claim on the ledger is written off by a voucher'
          USING ERRCODE = 'check_violation';
      END IF;
    ELSIF EXISTS (
      WITH booked AS (
        SELECT l.account_number AS account,
               sum(CASE WHEN p_kind = 'confirmed' THEN l.debit_amount - l.credit_amount
                        ELSE l.credit_amount - l.debit_amount END) AS vat
          FROM public.journal_entry_lines l
          WHERE l.journal_entry_id = p_journal_entry_id
            AND l.account_number ~ '^26[0-9]{2}$'
          GROUP BY l.account_number
      ), recorded AS (
        SELECT s ->> 'account' AS account, sum((s ->> 'vat')::numeric) AS vat
          FROM jsonb_array_elements(v_shares) s
          GROUP BY 1
      )
      SELECT 1
        FROM booked b
        FULL JOIN recorded r ON r.account = b.account
        WHERE COALESCE(b.vat, 0) <> COALESCE(r.vat, 0)
    ) THEN
      RAISE EXCEPTION 'CUSTOMER_LOSS_VAT_MISMATCH: the voucher''s output VAT lines differ from vat_by_rate'
        USING ERRCODE = 'check_violation';
    END IF;
  END IF;

  v_status := v_invoice.status;

  IF p_kind = 'doubtful' THEN
    IF v_invoice.status NOT IN ('sent', 'overdue', 'partially_paid') THEN
      RAISE EXCEPTION 'CUSTOMER_LOSS_INVOICE_NOT_OPEN: invoice status %', v_invoice.status
        USING ERRCODE = 'check_violation';
    END IF;
  ELSIF p_kind = 'confirmed' THEN
    IF v_invoice.status NOT IN ('sent', 'overdue', 'partially_paid') THEN
      RAISE EXCEPTION 'CUSTOMER_LOSS_INVOICE_NOT_OPEN: invoice status %', v_invoice.status
        USING ERRCODE = 'check_violation';
    END IF;
    v_status := 'written_off';
  ELSIF p_kind = 'recovered' THEN
    IF v_invoice.status <> 'written_off' THEN
      RAISE EXCEPTION 'CUSTOMER_LOSS_NOT_WRITTEN_OFF: invoice status %', v_invoice.status
        USING ERRCODE = 'check_violation';
    END IF;
  ELSIF p_kind = 'reversed_doubtful' THEN
    IF v_invoice.status IN ('draft', 'cancelled') THEN
      RAISE EXCEPTION 'CUSTOMER_LOSS_INVOICE_NOT_OPEN: invoice status %', v_invoice.status
        USING ERRCODE = 'check_violation';
    END IF;
  ELSIF p_kind = 'annulled' THEN
    -- Undo in order: only the latest live decision on the invoice.
    IF EXISTS (
      SELECT 1 FROM public.invoice_write_offs w
      WHERE w.invoice_id = p_invoice_id
        AND w.kind <> 'annulled'
        AND w.id <> v_reversed.id
        AND w.decided_at > v_reversed.decided_at
        AND NOT EXISTS (SELECT 1 FROM public.invoice_write_offs a WHERE a.reverses_id = w.id)
    ) THEN
      RAISE EXCEPTION 'CUSTOMER_LOSS_ANNUL_NOT_LATEST: a later decision on the invoice must be reversed first'
        USING ERRCODE = 'check_violation';
    END IF;
    IF v_reversed.kind = 'confirmed' THEN
      IF v_invoice.status <> 'written_off' THEN
        RAISE EXCEPTION 'CUSTOMER_LOSS_NOT_WRITTEN_OFF: invoice status %', v_invoice.status
          USING ERRCODE = 'check_violation';
      END IF;
      v_status := CASE
        WHEN COALESCE(v_invoice.paid_amount, 0) > 0 THEN 'partially_paid'
        WHEN v_invoice.due_date < public.stockholm_today() THEN 'overdue'
        ELSE 'sent'
      END;
    END IF;
  ELSE
    RAISE EXCEPTION 'CUSTOMER_LOSS_KIND_INVALID: %', p_kind USING ERRCODE = 'check_violation';
  END IF;

  INSERT INTO public.invoice_write_offs (
    id, company_id, invoice_id, kind, entry_date, amount, net_amount, vat_amount,
    vat_by_rate, reserve_released, journal_entry_id, evidence_document_id, reason,
    case_id, reverses_id, decided_by
  ) VALUES (
    p_id, p_company_id, p_invoice_id, p_kind, p_entry_date, v_amount, v_net,
    v_vat, v_shares, v_released,
    p_journal_entry_id, p_evidence_document_id, p_reason, p_case_id, p_reverses_id, v_decided_by
  );

  IF v_status IS DISTINCT FROM v_invoice.status THEN
    PERFORM pg_catalog.set_config('nonox.customer_loss_status', 'true', true);
    UPDATE public.invoices SET status = v_status WHERE id = p_invoice_id;
    PERFORM pg_catalog.set_config('nonox.customer_loss_status', '', true);
  END IF;

  RETURN jsonb_build_object('id', p_id, 'invoice_status', v_status);
END;
$function$;
CREATE OR REPLACE FUNCTION public.record_peppol_delivery_event(p_company_id uuid, p_idempotency_key uuid, p_provider text, p_provider_tenant_id text, p_provider_submission_id text, p_provider_event_id text, p_provider_event_code text, p_normalized_status text, p_is_terminal boolean, p_detail text, p_raw_payload jsonb, p_event_sha256 text, p_verification_method text, p_occurred_at timestamp with time zone)
 RETURNS peppol_deliveries
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'public'
AS $function$
DECLARE
  target public.peppol_deliveries%ROWTYPE;
  inserted_count integer := 0;
  next_rank integer;
  current_rank integer;
BEGIN
  IF COALESCE(current_setting('request.jwt.claim.role', true), '') <> 'service_role'
    AND COALESCE(current_setting('request.jwt.claims', true), '{}')::jsonb ->> 'role'
      IS DISTINCT FROM 'service_role'
  THEN
    RAISE EXCEPTION 'Peppol provider events require service role'
      USING ERRCODE = '42501';
  END IF;

  IF p_normalized_status NOT IN (
    'staged', 'recipient_verified', 'submitting', 'retryable_failure',
    'submission_accepted', 'transport_succeeded', 'recipient_acknowledged',
    'business_accepted', 'business_rejected', 'no_route', 'failed'
  ) THEN
    RAISE EXCEPTION 'unsupported normalized Peppol status'
      USING ERRCODE = '22023';
  END IF;

  SELECT * INTO target
  FROM public.peppol_deliveries AS delivery
  WHERE delivery.company_id = p_company_id
    AND delivery.idempotency_key = p_idempotency_key
  FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Peppol delivery not found'
      USING ERRCODE = 'P0002';
  END IF;

  IF target.provider IS NOT NULL AND target.provider IS DISTINCT FROM p_provider THEN
    RAISE EXCEPTION 'Peppol provider correlation mismatch'
      USING ERRCODE = '23514';
  END IF;
  IF target.provider_tenant_id IS NOT NULL
    AND target.provider_tenant_id IS DISTINCT FROM p_provider_tenant_id
  THEN
    RAISE EXCEPTION 'Peppol provider tenant correlation mismatch'
      USING ERRCODE = '23514';
  END IF;
  IF target.provider_submission_id IS NOT NULL
    AND p_provider_submission_id IS NOT NULL
    AND target.provider_submission_id IS DISTINCT FROM p_provider_submission_id
  THEN
    RAISE EXCEPTION 'Peppol submission correlation mismatch'
      USING ERRCODE = '23514';
  END IF;

  INSERT INTO public.peppol_delivery_events (
    company_id, delivery_id, source, provider, provider_event_id,
    provider_event_code, normalized_status, is_terminal, detail, raw_payload,
    event_sha256, verification_method, occurred_at
  ) VALUES (
    p_company_id, target.id, 'provider', p_provider, p_provider_event_id,
    p_provider_event_code, p_normalized_status, p_is_terminal, p_detail,
    COALESCE(p_raw_payload, '{}'::jsonb), lower(p_event_sha256),
    p_verification_method, COALESCE(p_occurred_at, now())
  )
  ON CONFLICT DO NOTHING;
  GET DIAGNOSTICS inserted_count = ROW_COUNT;

  IF inserted_count = 0 THEN
    RETURN target;
  END IF;

  next_rank := public.peppol_delivery_status_rank(p_normalized_status);
  current_rank := public.peppol_delivery_status_rank(target.status);

  PERFORM set_config('nonox.peppol_projection_update', '1', true);
  UPDATE public.peppol_deliveries AS delivery
  SET provider = COALESCE(delivery.provider, p_provider),
      provider_tenant_id = COALESCE(delivery.provider_tenant_id, p_provider_tenant_id),
      provider_submission_id = COALESCE(
        delivery.provider_submission_id,
        p_provider_submission_id
      ),
      status = CASE
        WHEN delivery.terminal_at IS NOT NULL THEN delivery.status
        WHEN next_rank > current_rank THEN p_normalized_status
        WHEN delivery.status = 'retryable_failure'
          AND p_normalized_status IN ('submitting', 'submission_accepted')
          THEN p_normalized_status
        WHEN next_rank = current_rank AND COALESCE(p_occurred_at, now()) > delivery.status_at
          THEN p_normalized_status
        ELSE delivery.status
      END,
      status_at = CASE
        WHEN delivery.terminal_at IS NOT NULL THEN delivery.status_at
        WHEN next_rank > current_rank
          OR (delivery.status = 'retryable_failure'
            AND p_normalized_status IN ('submitting', 'submission_accepted'))
          OR (next_rank = current_rank AND COALESCE(p_occurred_at, now()) > delivery.status_at)
          THEN COALESCE(p_occurred_at, now())
        ELSE delivery.status_at
      END,
      status_detail = CASE
        WHEN delivery.terminal_at IS NULL AND (
          next_rank > current_rank
          OR (delivery.status = 'retryable_failure'
            AND p_normalized_status IN ('submitting', 'submission_accepted'))
          OR (next_rank = current_rank AND COALESCE(p_occurred_at, now()) > delivery.status_at)
        ) THEN p_detail
        ELSE delivery.status_detail
      END,
      submitted_at = CASE
        WHEN p_normalized_status IN (
          'submission_accepted', 'transport_succeeded', 'recipient_acknowledged',
          'business_accepted', 'business_rejected'
        ) THEN COALESCE(delivery.submitted_at, COALESCE(p_occurred_at, now()))
        ELSE delivery.submitted_at
      END,
      terminal_at = CASE
        WHEN delivery.terminal_at IS NULL AND p_is_terminal
          THEN COALESCE(p_occurred_at, now())
        ELSE delivery.terminal_at
      END,
      updated_at = now()
  WHERE delivery.id = target.id
  RETURNING * INTO target;

  RETURN target;
END;
$function$;
CREATE OR REPLACE FUNCTION public.record_peppol_delivery_evidence(p_company_id uuid, p_idempotency_key uuid, p_provider text, p_evidence_type text, p_evidence_payload jsonb, p_document_payload text, p_document_sha256 text, p_evidence_sha256 text, p_retrieved_at timestamp with time zone)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'public'
AS $function$
DECLARE
  target public.peppol_deliveries%ROWTYPE;
  evidence_id uuid;
BEGIN
  IF COALESCE(current_setting('request.jwt.claim.role', true), '') <> 'service_role'
    AND COALESCE(current_setting('request.jwt.claims', true), '{}')::jsonb ->> 'role'
      IS DISTINCT FROM 'service_role'
  THEN
    RAISE EXCEPTION 'Peppol evidence writes require service role'
      USING ERRCODE = '42501';
  END IF;

  SELECT * INTO target
  FROM public.peppol_deliveries AS delivery
  WHERE delivery.company_id = p_company_id
    AND delivery.idempotency_key = p_idempotency_key
  FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Peppol delivery not found'
      USING ERRCODE = 'P0002';
  END IF;
  IF target.provider IS DISTINCT FROM p_provider THEN
    RAISE EXCEPTION 'Peppol evidence provider correlation mismatch'
      USING ERRCODE = '23514';
  END IF;

  INSERT INTO public.peppol_delivery_evidence (
    company_id, delivery_id, provider, evidence_type, evidence_payload,
    document_payload, document_sha256, evidence_sha256, retrieved_at
  ) VALUES (
    p_company_id, target.id, p_provider, p_evidence_type,
    COALESCE(p_evidence_payload, '{}'::jsonb), p_document_payload,
    lower(p_document_sha256), lower(p_evidence_sha256),
    COALESCE(p_retrieved_at, now())
  )
  ON CONFLICT (delivery_id, evidence_sha256) DO NOTHING
  RETURNING id INTO evidence_id;

  IF evidence_id IS NULL THEN
    SELECT evidence.id INTO evidence_id
    FROM public.peppol_delivery_evidence AS evidence
    WHERE evidence.delivery_id = target.id
      AND evidence.evidence_sha256 = lower(p_evidence_sha256);
  END IF;

  PERFORM set_config('nonox.peppol_projection_update', '1', true);
  UPDATE public.peppol_deliveries
  SET evidence_retrieved_at = GREATEST(
        COALESCE(evidence_retrieved_at, '-infinity'::timestamptz),
        COALESCE(p_retrieved_at, now())
      ),
      updated_at = now()
  WHERE id = target.id;

  RETURN evidence_id;
END;
$function$;
CREATE OR REPLACE FUNCTION public.record_signing_signature(p_signer_id uuid, p_session_id text, p_evidence jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_request_id uuid;
  v_request public.signing_requests%ROWTYPE;
  v_signer public.signing_request_signers%ROWTYPE;
  v_private public.signing_signer_private%ROWTYPE;
  v_version_status text;
  v_hash text := p_evidence->>'personnummer_hash';
  v_completed_at timestamptz;
  v_signed_at timestamptz;
  v_remaining integer;
BEGIN
  IF p_session_id IS NULL OR v_hash IS NULL OR v_hash !~ '^[0-9a-f]{64}$'
     OR nullif(btrim(p_evidence->>'given_name'), '') IS NULL
     OR nullif(btrim(p_evidence->>'surname'), '') IS NULL
     OR nullif(p_evidence->>'user_visible_data', '') IS NULL
     OR nullif(p_evidence->>'signature_xml', '') IS NULL
     OR nullif(p_evidence->>'ocsp_response', '') IS NULL
     OR nullif(p_evidence->>'completed_at', '') IS NULL THEN
    RETURN jsonb_build_object('ok', false, 'code', 'SIGNING_EVIDENCE_INCOMPLETE');
  END IF;
  v_completed_at := (p_evidence->>'completed_at')::timestamptz;

  SELECT s.signing_request_id INTO v_request_id FROM public.signing_request_signers s WHERE s.id = p_signer_id;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('ok', false, 'code', 'SIGNING_SIGNER_NOT_FOUND');
  END IF;

  -- Lock order: request, then version, then signer (every writer of a
  -- request's signers takes the request first).
  SELECT * INTO v_request FROM public.signing_requests r WHERE r.id = v_request_id FOR UPDATE;
  IF v_request.status <> 'open' OR v_request.expires_at <= now() THEN
    RETURN jsonb_build_object('ok', false, 'code', 'SIGNING_REQUEST_CLOSED');
  END IF;

  IF v_request.annual_report_version_id IS NOT NULL THEN
    SELECT v.status INTO v_version_status FROM public.annual_report_versions v
     WHERE v.id = v_request.annual_report_version_id FOR SHARE;
    IF v_version_status IS DISTINCT FROM 'ready_for_signature' THEN
      RETURN jsonb_build_object('ok', false, 'code', 'SIGNING_SUBJECT_CHANGED');
    END IF;
  END IF;

  SELECT * INTO v_signer FROM public.signing_request_signers s WHERE s.id = p_signer_id FOR UPDATE;
  IF v_signer.status <> 'pending' THEN
    RETURN jsonb_build_object('ok', false, 'code', 'SIGNING_SIGNER_NOT_PENDING');
  END IF;
  IF v_signer.bankid_session_id IS DISTINCT FROM p_session_id THEN
    RETURN jsonb_build_object('ok', false, 'code', 'SIGNING_SESSION_MISMATCH');
  END IF;

  SELECT * INTO v_private FROM public.signing_signer_private p WHERE p.signer_id = p_signer_id FOR UPDATE;
  IF v_signer.lock_kind = 'personnummer'
     AND (v_private.lock_personnummer_hash IS NULL OR v_private.lock_personnummer_hash <> v_hash) THEN
    RETURN jsonb_build_object('ok', false, 'code', 'SIGNING_SIGNER_MISMATCH');
  END IF;
  IF v_signer.lock_kind = 'member' AND NOT EXISTS (
    SELECT 1 FROM public.bankid_identities b
     WHERE b.user_id = v_signer.user_id AND b.personal_number_hash = v_hash
  ) THEN
    RETURN jsonb_build_object('ok', false, 'code', 'SIGNING_SIGNER_MISMATCH');
  END IF;

  -- A BankID session signs once.
  INSERT INTO public.bankid_consumed_sessions (session_id) VALUES (p_session_id)
  ON CONFLICT (session_id) DO NOTHING;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('ok', false, 'code', 'SIGNING_SESSION_CONSUMED');
  END IF;

  -- TIC's clock may run a moment ahead of the database's.
  v_signed_at := least(v_completed_at, now());

  PERFORM set_config('nonox.recording_signature', p_signer_id::text, true);

  INSERT INTO public.signing_signer_private AS p (
    signer_id, company_id, bankid_personnummer_hash, personnummer_masked, signature_xml, ocsp_response, bankid_session_id
  ) VALUES (
    p_signer_id, v_signer.company_id, v_hash, nullif(p_evidence->>'personnummer_masked', ''),
    p_evidence->>'signature_xml', p_evidence->>'ocsp_response', p_session_id
  )
  ON CONFLICT (signer_id) DO UPDATE
     SET bankid_personnummer_hash = EXCLUDED.bankid_personnummer_hash,
         personnummer_masked = EXCLUDED.personnummer_masked,
         signature_xml = EXCLUDED.signature_xml,
         ocsp_response = EXCLUDED.ocsp_response,
         bankid_session_id = EXCLUDED.bankid_session_id,
         lock_personnummer_encrypted = NULL;

  UPDATE public.signing_request_signers s
     SET status = 'signed',
         signed_at = v_signed_at,
         bankid_given_name = btrim(p_evidence->>'given_name'),
         bankid_surname = btrim(p_evidence->>'surname'),
         user_visible_data = p_evidence->>'user_visible_data',
         poll_lease_until = NULL,
         last_error_code = NULL
   WHERE s.id = p_signer_id;

  IF v_signer.annual_report_signature_id IS NOT NULL THEN
    UPDATE public.arsredovisning_signature_requests a
       SET status = 'signed',
           signed_at = v_signed_at,
           signing_method = 'bankid',
           evidence_reference = 'receipt:signing/' || v_request.id::text || '/' || p_signer_id::text,
           evidence_recorded_by = v_signer.user_id,
           evidence_recorded_at = now(),
           bankid_signature_data = jsonb_build_object(
             'signing_request_id', v_request.id,
             'signing_signer_id', p_signer_id,
             'given_name', btrim(p_evidence->>'given_name'),
             'surname', btrim(p_evidence->>'surname'),
             'completed_at', v_completed_at,
             'document_sha256', v_request.document_sha256
           )
     WHERE a.id = v_signer.annual_report_signature_id
       AND a.company_id = v_signer.company_id
       AND a.annual_report_version_id = v_request.annual_report_version_id
       AND a.status = 'pending';
    IF NOT FOUND THEN
      RAISE EXCEPTION 'SIGNING_SLOT_NOT_PENDING: the årsredovisning slot is no longer waiting for this signature'
        USING ERRCODE = 'check_violation';
    END IF;
  END IF;

  PERFORM set_config('nonox.recording_signature', '', true);

  SELECT count(*) INTO v_remaining FROM public.signing_request_signers s
   WHERE s.signing_request_id = v_request.id AND s.status <> 'signed';
  IF v_remaining = 0 THEN
    UPDATE public.signing_requests r SET status = 'completed', completed_at = now() WHERE r.id = v_request.id;
  END IF;

  RETURN jsonb_build_object(
    'ok', true,
    'signing_request_id', v_request.id,
    'signer_id', p_signer_id,
    'signed_at', v_signed_at,
    'completed', v_remaining = 0
  );
END;
$function$;
CREATE OR REPLACE FUNCTION public.redate_fiscal_period(p_company_id uuid, p_period_id uuid, p_period_start date, p_period_end date, p_name text DEFAULT NULL::text, p_dry_run boolean DEFAULT false, p_user_id uuid DEFAULT NULL::uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_end_user      boolean := public.jwt_caller_is_end_user()
                             OR coalesce(current_setting('role', true), '') IN ('anon', 'authenticated');
  v_actor         uuid;
  v_role          text;
  v_period        public.fiscal_periods%ROWTYPE;
  v_updated       public.fiscal_periods%ROWTYPE;
  v_entity_type   text;
  v_new_start     date;
  v_new_end       date;
  v_new_name      text;
  v_start_moves   boolean;
  v_end_moves     boolean;
  v_dates_move    boolean;
  v_start_fix     boolean;
  v_first_changed date;
  v_is_first      boolean;
  v_months        integer;
  v_blockers      jsonb := '[]'::jsonb;
  v_lock_through  date;
  v_count         integer;
  v_examples      text;
  v_first_date    date;
  v_last_date     date;
  v_other         record;
  v_label         text;
  v_filed         text;
BEGIN
  -- Actor resolution and role gate.
  IF v_end_user THEN
    v_actor := auth.uid();
  ELSE
    v_actor := COALESCE(p_user_id, auth.uid());
  END IF;

  SELECT cm.role INTO v_role
    FROM public.company_members cm
   WHERE cm.company_id = p_company_id
     AND cm.user_id = v_actor;

  IF v_actor IS NULL OR v_role IS NULL OR v_role = 'viewer' THEN
    RETURN jsonb_build_object('ok', false, 'code', 'FORBIDDEN');
  END IF;

  -- Serialize against concurrent edits of the same year. FOR UPDATE also
  -- conflicts with the FOR KEY SHARE lock a journal_entries insert takes on
  -- its period, so no verifikat can land in the year between the checks
  -- below and the UPDATE. A dry run only reads.
  IF p_dry_run THEN
    SELECT * INTO v_period
      FROM public.fiscal_periods
     WHERE id = p_period_id
       AND company_id = p_company_id;
  ELSE
    SELECT * INTO v_period
      FROM public.fiscal_periods
     WHERE id = p_period_id
       AND company_id = p_company_id
       FOR UPDATE;
  END IF;

  IF NOT FOUND THEN
    RETURN jsonb_build_object('ok', false, 'code', 'PERIOD_NOT_FOUND');
  END IF;

  v_new_start   := COALESCE(p_period_start, v_period.period_start);
  v_new_end     := COALESCE(p_period_end, v_period.period_end);
  v_new_name    := COALESCE(NULLIF(btrim(p_name), ''), v_period.name);
  v_start_moves := v_new_start <> v_period.period_start;
  v_end_moves   := v_new_end <> v_period.period_end;
  v_dates_move  := v_start_moves OR v_end_moves;

  -- The first-year start correction (crm#1140): only the start of the
  -- company's earliest räkenskapsår moves, within the calendar month it
  -- already starts in, and the name stays. Such a move reassigns nothing:
  -- no year precedes it, the days that change hands hold no verifikat or
  -- draft (checked below like any re-date), and every amount the bokslut
  -- computed in whole months (the 18-month count, överavskrivningar) is the
  -- same for every start inside one month. So the year's own close and lock,
  -- its closing verifikat and the company lock date do not block it: the
  -- year keeps is_closed, locked_at and its closing entry, and every day it
  -- holds afterwards is still behind the same locks (a day added at the
  -- start is earlier than the lock date, a day removed leaves every year and
  -- can hold nothing). What does depend on the exact start keeps blocking:
  -- posted opening balances, planned depreciation (computed in days), the
  -- kontantmetod cut-off, a tax depreciation election, a finalized annual
  -- report and anything filed for the year.
  v_start_fix := v_start_moves
    AND NOT v_end_moves
    AND v_new_name = v_period.name
    AND date_trunc('month', v_new_start::timestamp) = date_trunc('month', v_period.period_start::timestamp)
    AND NOT EXISTS (
      SELECT 1 FROM public.fiscal_periods o
       WHERE o.company_id = p_company_id
         AND o.id <> p_period_id
         AND o.period_start < LEAST(v_new_start, v_period.period_start)
    );

  -- 1. The year's own state.
  IF NOT v_start_fix
     AND (COALESCE(v_period.is_closed, false) OR v_period.closed_externally OR v_period.closing_entry_id IS NOT NULL) THEN
    v_blockers := v_blockers || jsonb_build_array(jsonb_build_object(
      'code', 'period_closed',
      'message_sv', 'Räkenskapsåret är stängt.'));
  END IF;
  IF NOT v_start_fix AND v_period.locked_at IS NOT NULL THEN
    v_blockers := v_blockers || jsonb_build_array(jsonb_build_object(
      'code', 'period_locked',
      'message_sv', 'Räkenskapsåret är låst. Lås upp det först om datumen behöver rättas.'));
  END IF;
  IF v_period.import_hold IS NOT NULL THEN
    v_blockers := v_blockers || jsonb_build_array(jsonb_build_object(
      'code', 'sie_import_hold',
      'message_sv', 'En SIE-import pågår i räkenskapsåret. Slutför eller ångra importen först.'));
  END IF;
  IF v_period.opening_balance_review_import_id IS NOT NULL THEN
    v_blockers := v_blockers || jsonb_build_array(jsonb_build_object(
      'code', 'opening_balance_review',
      'message_sv', 'Ingående balanser från en SIE-import väntar på granskning. Granska dem först.'));
  END IF;

  IF v_dates_move AND v_new_end <= v_new_start THEN
    v_blockers := v_blockers || jsonb_build_array(jsonb_build_object(
      'code', 'end_not_after_start',
      'message_sv', 'Slutdatumet måste ligga efter startdatumet.',
      'period_start', to_char(v_new_start, 'YYYY-MM-DD'),
      'period_end', to_char(v_new_end, 'YYYY-MM-DD')));
  ELSIF v_dates_move THEN
    -- 2. BFL 3 kap. shape of the new year.
    SELECT entity_type INTO v_entity_type FROM public.companies WHERE id = p_company_id;

    v_is_first := NOT EXISTS (
      SELECT 1 FROM public.fiscal_periods o
       WHERE o.company_id = p_company_id
         AND o.id <> p_period_id
         AND o.period_start < v_new_start
    );

    IF v_new_end <> (date_trunc('month', v_new_end::timestamp) + interval '1 month - 1 day')::date THEN
      v_blockers := v_blockers || jsonb_build_array(jsonb_build_object(
        'code', 'end_not_month_end',
        'message_sv', 'Räkenskapsåret måste sluta på sista dagen i en månad (BFL 3 kap.).',
        'period_end', to_char(v_new_end, 'YYYY-MM-DD')));
    END IF;

    IF NOT v_is_first AND extract(day FROM v_new_start) <> 1 THEN
      v_blockers := v_blockers || jsonb_build_array(jsonb_build_object(
        'code', 'start_not_first_of_month',
        'message_sv', 'Räkenskapsåret måste börja den 1:a i en månad. Bara företagets första räkenskapsår får börja mitt i en månad (BFL 3 kap. 1 och 3 §§).',
        'period_start', to_char(v_new_start, 'YYYY-MM-DD')));
    END IF;

    -- Same count as monthsBetween() in lib/bookkeeping/validate-period-duration.ts:
    -- a mid-month start counts its month in full.
    v_months := (extract(year FROM v_new_end)::integer - extract(year FROM v_new_start)::integer) * 12
              + (extract(month FROM v_new_end)::integer - extract(month FROM v_new_start)::integer) + 1;
    IF v_months > 18 THEN
      v_blockers := v_blockers || jsonb_build_array(jsonb_build_object(
        'code', 'exceeds_18_months',
        'message_sv', format('Räkenskapsåret blir %s månader. Ett räkenskapsår får vara högst 18 månader (BFL 3 kap.).', v_months),
        'months', v_months,
        'max_months', 18));
    END IF;

    IF v_entity_type = 'enskild_firma' THEN
      IF extract(month FROM v_new_end) <> 12 OR extract(day FROM v_new_end) <> 31 THEN
        v_blockers := v_blockers || jsonb_build_array(jsonb_build_object(
          'code', 'enskild_firma_calendar_year',
          'message_sv', 'Enskild firma måste ha slutdatum 31 december enligt BFL 3 kap.',
          'period_end', to_char(v_new_end, 'YYYY-MM-DD')));
      ELSIF NOT v_is_first AND (extract(month FROM v_new_start) <> 1 OR extract(day FROM v_new_start) <> 1) THEN
        v_blockers := v_blockers || jsonb_build_array(jsonb_build_object(
          'code', 'enskild_firma_calendar_year',
          'message_sv', 'Enskild firma måste använda kalenderår (1 januari till 31 december) enligt BFL 3 kap.',
          'period_start', to_char(v_new_start, 'YYYY-MM-DD')));
      END IF;
    END IF;

    -- 3. Neighbours: never overlap, stay contiguous (BFNAR 2013:2).
    SELECT o.id, o.name INTO v_other
      FROM public.fiscal_periods o
     WHERE o.company_id = p_company_id
       AND o.id <> p_period_id
       AND o.period_start <= v_new_end
       AND o.period_end >= v_new_start
     ORDER BY o.period_start
     LIMIT 1;
    IF FOUND THEN
      v_blockers := v_blockers || jsonb_build_array(jsonb_build_object(
        'code', 'overlap',
        'message_sv', format('De nya datumen överlappar %s.', v_other.name),
        'overlapping_period_id', v_other.id,
        'overlapping_period_name', v_other.name));
    ELSE
      SELECT o.id, o.name, o.period_end INTO v_other
        FROM public.fiscal_periods o
       WHERE o.company_id = p_company_id
         AND o.id <> p_period_id
         AND o.period_end < v_new_start
       ORDER BY o.period_end DESC
       LIMIT 1;
      IF FOUND AND v_new_start <> v_other.period_end + 1 THEN
        v_blockers := v_blockers || jsonb_build_array(jsonb_build_object(
          'code', 'not_contiguous',
          'message_sv', format('Räkenskapsåret måste börja %s, dagen efter att %s slutar.',
                               to_char(v_other.period_end + 1, 'YYYY-MM-DD'), v_other.name),
          'expected_start', to_char(v_other.period_end + 1, 'YYYY-MM-DD'),
          'preceding_period_id', v_other.id));
      END IF;

      SELECT o.id, o.name, o.period_start INTO v_other
        FROM public.fiscal_periods o
       WHERE o.company_id = p_company_id
         AND o.id <> p_period_id
         AND o.period_start > v_new_end
       ORDER BY o.period_start
       LIMIT 1;
      IF FOUND AND v_new_end <> v_other.period_start - 1 THEN
        v_blockers := v_blockers || jsonb_build_array(jsonb_build_object(
          'code', 'not_contiguous',
          'message_sv', format('Räkenskapsåret måste sluta %s, dagen innan %s börjar.',
                               to_char(v_other.period_start - 1, 'YYYY-MM-DD'), v_other.name),
          'expected_end', to_char(v_other.period_start - 1, 'YYYY-MM-DD'),
          'following_period_id', v_other.id));
      END IF;
    END IF;

    -- 4. Verifikat: nothing booked may end up outside its year. Numbered
    -- verifikat (posted, reversed, or a cancelled orphan that kept its
    -- number) and drafts are counted apart: a draft can be re-dated or
    -- deleted, a verifikat only corrected.
    SELECT count(*),
           min(je.entry_date),
           max(je.entry_date),
           string_agg(format('%s%s (%s)', je.voucher_series, je.voucher_number, to_char(je.entry_date, 'YYYY-MM-DD')),
                      ', ' ORDER BY je.entry_date, je.voucher_series, je.voucher_number)
             FILTER (WHERE je.rn <= 5)
      INTO v_count, v_first_date, v_last_date, v_examples
      FROM (
        SELECT e.entry_date, e.voucher_series, e.voucher_number,
               row_number() OVER (ORDER BY e.entry_date, e.voucher_series, e.voucher_number) AS rn
          FROM public.journal_entries e
         WHERE e.company_id = p_company_id
           AND e.fiscal_period_id = p_period_id
           AND (e.status IN ('posted', 'reversed')
                OR (e.status = 'cancelled' AND COALESCE(e.voucher_number, 0) > 0))
           AND (e.entry_date < v_new_start OR e.entry_date > v_new_end)
      ) je;
    IF v_count > 0 THEN
      v_blockers := v_blockers || jsonb_build_array(jsonb_build_object(
        'code', 'entries_outside',
        'message_sv', CASE WHEN v_count = 1
          THEN format('En bokförd verifikation ligger utanför de nya datumen: %s.', v_examples)
          ELSE format('%s bokförda verifikationer ligger utanför de nya datumen: %s%s.',
                      v_count, v_examples, CASE WHEN v_count > 5 THEN ' med flera' ELSE '' END)
        END,
        'count', v_count,
        'first_date', to_char(v_first_date, 'YYYY-MM-DD'),
        'last_date', to_char(v_last_date, 'YYYY-MM-DD')));
    END IF;

    SELECT count(*) INTO v_count
      FROM public.journal_entries e
     WHERE e.company_id = p_company_id
       AND e.fiscal_period_id = p_period_id
       AND e.status = 'draft'
       AND (e.entry_date < v_new_start OR e.entry_date > v_new_end);
    IF v_count > 0 THEN
      v_blockers := v_blockers || jsonb_build_array(jsonb_build_object(
        'code', 'drafts_outside',
        'message_sv', CASE WHEN v_count = 1
          THEN 'Ett utkast ligger utanför de nya datumen. Ändra dess datum eller ta bort det först.'
          ELSE format('%s utkast ligger utanför de nya datumen. Ändra deras datum eller ta bort dem först.', v_count)
        END,
        'count', v_count));
    END IF;

    SELECT count(*) INTO v_count
      FROM public.journal_entries e
     WHERE e.company_id = p_company_id
       AND e.fiscal_period_id <> p_period_id
       AND e.status <> 'cancelled'
       AND e.entry_date BETWEEN v_new_start AND v_new_end;
    IF v_count > 0 THEN
      v_blockers := v_blockers || jsonb_build_array(jsonb_build_object(
        'code', 'other_year_entries',
        'message_sv', CASE WHEN v_count = 1
          THEN 'En verifikation i ett annat räkenskapsår ligger inom de nya datumen.'
          ELSE format('%s verifikationer i ett annat räkenskapsår ligger inom de nya datumen.', v_count)
        END,
        'count', v_count));
    END IF;

    -- 4b. Budgets (nonox#134): every budget month stays inside the
    -- year, the start month in full. The budget is named, so the user knows
    -- which months to remove first.
    SELECT count(DISTINCT b.id),
           string_agg(DISTINCT format('"%s"', b.name), ', ')
      INTO v_count, v_examples
      FROM public.budgets b
      JOIN public.budget_lines bl ON bl.budget_id = b.id
     WHERE b.company_id = p_company_id
       AND b.fiscal_period_id = p_period_id
       AND (bl.month < date_trunc('month', v_new_start::timestamp)::date OR bl.month > v_new_end);
    IF v_count > 0 THEN
      v_blockers := v_blockers || jsonb_build_array(jsonb_build_object(
        'code', 'budget_months_outside',
        'message_sv', CASE WHEN v_count = 1
          THEN format('Budgeten %s har belopp för månader utanför de nya datumen. Ta bort de månaderna ur budgeten först.', v_examples)
          ELSE format('Budgetarna %s har belopp för månader utanför de nya datumen. Ta bort de månaderna ur budgetarna först.', v_examples)
        END,
        'count', v_count));
    END IF;

    -- 5. Opening balances open the year on its first day: the start cannot
    -- move away from posted ones.
    IF v_start_moves THEN
      SELECT count(*),
             string_agg(format('%s%s (%s)', e.voucher_series, e.voucher_number, to_char(e.entry_date, 'YYYY-MM-DD')),
                        ', ' ORDER BY e.entry_date, e.voucher_series, e.voucher_number)
        INTO v_count, v_examples
        FROM public.journal_entries e
       WHERE e.company_id = p_company_id
         AND e.fiscal_period_id = p_period_id
         AND e.status = 'posted'
         AND (e.source_type = 'opening_balance' OR e.id = v_period.opening_balance_entry_id);
      IF v_count > 0 THEN
        v_blockers := v_blockers || jsonb_build_array(jsonb_build_object(
          'code', 'opening_balance',
          'message_sv', format('Räkenskapsåret har bokförda ingående balanser (%s). Startdatumet kan inte flyttas så länge de finns.', v_examples),
          'count', v_count));
      END IF;
    END IF;

    -- 6. The company lock date may not reach any day that changes hands.
    v_first_changed := CASE
      WHEN v_start_moves THEN LEAST(v_new_start, v_period.period_start)
      ELSE LEAST(v_new_end, v_period.period_end) + 1
    END;
    SELECT cs.bookkeeping_locked_through INTO v_lock_through
      FROM public.company_settings cs
     WHERE cs.company_id = p_company_id;
    IF NOT v_start_fix AND v_lock_through IS NOT NULL AND v_lock_through >= v_first_changed THEN
      v_blockers := v_blockers || jsonb_build_array(jsonb_build_object(
        'code', 'company_lock_date',
        'message_sv', format('Bokföringen är låst t.o.m. %s och ändringen rör dagar i den låsta delen. Flytta låsdatumet först.',
                             to_char(v_lock_through, 'YYYY-MM-DD')),
        'locked_through', to_char(v_lock_through, 'YYYY-MM-DD')));
    END IF;

    -- 7. Year-end work computed on the current dates. The first-year start
    -- correction leaves the closing verifikat valid (see v_start_fix); the
    -- year-end work that reads the start keeps blocking below.
    IF NOT v_start_fix AND EXISTS (
      SELECT 1 FROM public.journal_entries e
       WHERE e.company_id = p_company_id
         AND e.fiscal_period_id = p_period_id
         AND e.source_type = 'year_end'
         AND e.status = 'posted'
    ) THEN
      v_blockers := v_blockers || jsonb_build_array(jsonb_build_object(
        'code', 'year_end_entries',
        'message_sv', 'Räkenskapsåret har ett bokfört bokslut. Återför bokslutet först.'));
    END IF;
    IF EXISTS (
      SELECT 1 FROM public.kontantmetod_cutoff_entries k
        JOIN public.journal_entries e ON e.id = k.journal_entry_id
       WHERE k.company_id = p_company_id
         AND k.fiscal_period_id = p_period_id
         AND e.status = 'posted'
    ) THEN
      v_blockers := v_blockers || jsonb_build_array(jsonb_build_object(
        'code', 'kontantmetod_cutoff',
        'message_sv', 'Bokslutsposter för kontantmetoden är bokförda för räkenskapsåret. Återför dem först.'));
    END IF;
    IF EXISTS (
      SELECT 1 FROM public.depreciation_schedules d
        JOIN public.journal_entries e ON e.id = d.journal_entry_id
       WHERE d.company_id = p_company_id
         AND d.fiscal_period_id = p_period_id
         AND e.status = 'posted'
    ) THEN
      v_blockers := v_blockers || jsonb_build_array(jsonb_build_object(
        'code', 'depreciation_posted',
        'message_sv', 'Årets avskrivningar är bokförda och beräknade på de nuvarande datumen. Återför dem först.'));
    END IF;
    IF v_period.tax_depreciation_method IS NOT NULL THEN
      v_blockers := v_blockers || jsonb_build_array(jsonb_build_object(
        'code', 'tax_depreciation',
        'message_sv', 'En skattemässig avskrivning är vald för räkenskapsåret och beräknad på de nuvarande datumen.'));
    END IF;

    -- 8. Filings that state the year's dates.
    SELECT (SELECT count(*) FROM public.annual_report_versions v
             WHERE v.company_id = p_company_id
               AND v.fiscal_period_id = p_period_id
               AND v.status IN ('ready_for_signature', 'signed', 'filed', 'registered'))
         + (SELECT count(*) FROM public.arsredovisning_signature_requests s
             WHERE s.company_id = p_company_id
               AND s.fiscal_period_id = p_period_id
               AND s.status = 'signed')
         + (SELECT count(*) FROM public.arsredovisning_submissions s
             WHERE s.company_id = p_company_id
               AND s.fiscal_period_id = p_period_id
               AND s.status NOT IN ('draft', 'kontrollerad', 'error'))
      INTO v_count;
    IF v_count > 0 THEN
      v_blockers := v_blockers || jsonb_build_array(jsonb_build_object(
        'code', 'annual_report',
        'message_sv', 'Årsredovisningen för räkenskapsåret är färdigställd, signerad eller inskickad med de nuvarande datumen.'));
    END IF;

    IF EXISTS (
      SELECT 1 FROM public.tax_assessment_notices t
       WHERE t.company_id = p_company_id
         AND t.fiscal_period_id = p_period_id
    ) THEN
      v_blockers := v_blockers || jsonb_build_array(jsonb_build_object(
        'code', 'tax_assessment',
        'message_sv', 'Ett beslut om slutlig skatt är registrerat för räkenskapsåret.'));
    END IF;

    -- Annual deadlines carry the year's label (getFiscalYearLabel in
    -- lib/tax/deadline-config.ts): "2026" for a calendar year, "2025/2026"
    -- for a broken one. A filed one (submitted by hand or confirmed at
    -- Skatteverket) was declared on the current dates.
    v_label := CASE
      WHEN extract(month FROM v_period.period_end) = 12 THEN extract(year FROM v_period.period_end)::integer::text
      ELSE (extract(year FROM v_period.period_end)::integer - 1)::text || '/' || extract(year FROM v_period.period_end)::integer::text
    END;
    SELECT string_agg(DISTINCT CASE
             WHEN d.tax_deadline_type = 'moms_yearly' THEN 'momsdeklaration för helår'
             WHEN d.tax_deadline_type LIKE 'inkomstdeklaration%' THEN 'inkomstdeklaration'
             ELSE 'årsredovisning'
           END, ', ')
      INTO v_filed
      FROM public.deadlines d
     WHERE d.company_id = p_company_id
       AND d.tax_period = v_label
       AND d.status IN ('submitted', 'confirmed')
       AND d.tax_deadline_type IN ('moms_yearly', 'inkomstdeklaration_ab', 'inkomstdeklaration_ef',
                                   'inkomstdeklaration_ekonomisk_forening',
                                   'inkomstdeklaration_ideell_forening', 'arsredovisning',
                                   'arsredovisning_ekonomisk_forening');
    IF v_filed IS NOT NULL THEN
      v_blockers := v_blockers || jsonb_build_array(jsonb_build_object(
        'code', 'annual_filing',
        'message_sv', format('Följande är redan inlämnat för räkenskapsåret: %s.', v_filed),
        'tax_period', v_label));
    END IF;
  END IF;

  IF jsonb_array_length(v_blockers) > 0 THEN
    RETURN jsonb_build_object(
      'ok', false,
      'code', 'FISCAL_PERIOD_DATES_BLOCKED',
      'blockers', v_blockers,
      'period', jsonb_build_object(
        'id', v_period.id,
        'name', v_period.name,
        'period_start', to_char(v_period.period_start, 'YYYY-MM-DD'),
        'period_end', to_char(v_period.period_end, 'YYYY-MM-DD')),
      'requested', jsonb_build_object(
        'period_start', to_char(v_new_start, 'YYYY-MM-DD'),
        'period_end', to_char(v_new_end, 'YYYY-MM-DD')));
  END IF;

  IF NOT v_dates_move AND v_new_name = v_period.name THEN
    RETURN jsonb_build_object('ok', true, 'changed', false, 'dry_run', p_dry_run, 'period', to_jsonb(v_period));
  END IF;

  IF p_dry_run THEN
    RETURN jsonb_build_object(
      'ok', true,
      'changed', true,
      'dry_run', true,
      'period', to_jsonb(v_period),
      'requested', jsonb_build_object(
        'name', v_new_name,
        'period_start', to_char(v_new_start, 'YYYY-MM-DD'),
        'period_end', to_char(v_new_end, 'YYYY-MM-DD')));
  END IF;

  BEGIN
    UPDATE public.fiscal_periods
       SET period_start = v_new_start,
           period_end   = v_new_end,
           name         = v_new_name
     WHERE id = p_period_id
       AND company_id = p_company_id
    RETURNING * INTO v_updated;
  EXCEPTION WHEN exclusion_violation THEN
    -- A concurrent create won the race past the overlap read above.
    RETURN jsonb_build_object(
      'ok', false,
      'code', 'FISCAL_PERIOD_DATES_BLOCKED',
      'blockers', jsonb_build_array(jsonb_build_object(
        'code', 'overlap',
        'message_sv', 'De nya datumen överlappar ett annat räkenskapsår.')));
  END;

  RETURN jsonb_build_object(
    'ok', true,
    'changed', true,
    'dry_run', false,
    'period', to_jsonb(v_updated),
    'previous', jsonb_build_object(
      'name', v_period.name,
      'period_start', to_char(v_period.period_start, 'YYYY-MM-DD'),
      'period_end', to_char(v_period.period_end, 'YYYY-MM-DD')));
END;
$function$;
CREATE OR REPLACE FUNCTION public.relink_documents_to_correction(p_user_id uuid, p_from_entry_id uuid, p_to_entry_id uuid)
 RETURNS integer
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_caller uuid := auth.uid();
  v_jwt_role text := coalesce(
    nullif(current_setting('request.jwt.claims', true), '')::jsonb ->> 'role',
    ''
  );
  v_from journal_entries%ROWTYPE;
  v_to journal_entries%ROWTYPE;
  v_is_member boolean;
  v_moved integer;
BEGIN
  -- Caller identity. Two legitimate caller shapes:
  --   - authenticated user session (role anon/authenticated): auth.uid() is
  --     present and MUST match p_user_id (the route layer passes the user's
  --     own id; a mismatch is always malicious).
  --   - service-role / direct (pending-operations executor / MCP approve flow
  --     / migrations / pg-harness): no user JWT subject; p_user_id is trusted
  --     and still membership-checked below. See undo_sie_import's auth.uid()
  --     regression for why service-role callers must not be keyed on
  --     auth.uid().
  IF v_jwt_role IN ('anon', 'authenticated') THEN
    IF v_caller IS NULL THEN
      RAISE EXCEPTION 'Authentication required to relink documents';
    END IF;
    IF p_user_id IS DISTINCT FROM v_caller THEN
      RAISE EXCEPTION 'p_user_id does not match authenticated user';
    END IF;
  ELSE
    IF p_user_id IS NULL THEN
      RAISE EXCEPTION 'p_user_id is required';
    END IF;
  END IF;

  SELECT * INTO v_from FROM public.journal_entries WHERE id = p_from_entry_id;
  IF v_from.id IS NULL THEN
    RAISE EXCEPTION 'Source entry % not found', p_from_entry_id;
  END IF;

  SELECT * INTO v_to FROM public.journal_entries WHERE id = p_to_entry_id;
  IF v_to.id IS NULL THEN
    RAISE EXCEPTION 'Target entry % not found', p_to_entry_id;
  END IF;

  -- Tenant boundary: both entries in one company, and the acting user must
  -- be a member. SECURITY DEFINER bypasses RLS, so enforce it here.
  IF v_from.company_id IS DISTINCT FROM v_to.company_id THEN
    INSERT INTO public.audit_log (user_id, company_id, action, table_name, record_id, description)
    VALUES (p_user_id, v_from.company_id, 'SECURITY_EVENT', 'document_attachments', p_from_entry_id,
      'Blocked cross-company document relink attempt to entry ' || p_to_entry_id);
    RAISE EXCEPTION 'Entries belong to different companies';
  END IF;

  SELECT EXISTS (
    SELECT 1 FROM public.company_members cm
    WHERE cm.company_id = v_from.company_id AND cm.user_id = p_user_id
  ) INTO v_is_member;
  IF NOT v_is_member THEN
    INSERT INTO public.audit_log (user_id, company_id, action, table_name, record_id, description)
    VALUES (p_user_id, v_from.company_id, 'SECURITY_EVENT', 'document_attachments', p_from_entry_id,
      'Blocked document relink by non-member');
    RAISE EXCEPTION 'User is not a member of the entries'' company';
  END IF;

  -- The move is only legal along a genuine correction chain: the target is
  -- the posted correction of the reversed source. Anything else is an
  -- arbitrary re-link, which BFL 5 kap 6 § forbids.
  IF v_from.status <> 'reversed' THEN
    RAISE EXCEPTION 'Source entry % is not reversed (status: %)', p_from_entry_id, v_from.status;
  END IF;
  IF v_to.status <> 'posted' THEN
    RAISE EXCEPTION 'Target entry % is not posted (status: %)', p_to_entry_id, v_to.status;
  END IF;
  IF v_to.correction_of_id IS DISTINCT FROM p_from_entry_id THEN
    RAISE EXCEPTION 'Target entry % is not the correction of source entry %', p_to_entry_id, p_from_entry_id;
  END IF;

  -- Transaction-local: resets automatically at COMMIT/ROLLBACK.
  PERFORM set_config('nonox.allow_correction_relink', 'true', true);

  -- A struck link stays on the original it was struck from: it was never that
  -- verifikat's underlag, so it is not the correction's either
  -- (enforce_document_link_strike refuses to move it).
  UPDATE public.document_attachments
  SET journal_entry_id = p_to_entry_id,
      journal_entry_line_id = NULL
  WHERE company_id = v_from.company_id
    AND journal_entry_id = p_from_entry_id
    AND link_struck_at IS NULL;
  GET DIAGNOSTICS v_moved = ROW_COUNT;

  IF v_moved > 0 THEN
    -- The row chain (correction_of_id) carries the legal traceability; this
    -- audit row makes the underlag move visible without joining timelines.
    INSERT INTO public.audit_log (user_id, company_id, action, table_name, record_id, actor_id, description)
    VALUES (p_user_id, v_from.company_id, 'UPDATE', 'document_attachments', p_from_entry_id, p_user_id,
      'Relinked ' || v_moved || ' document(s) from reversed entry ' || p_from_entry_id || ' to correction ' || p_to_entry_id);
  END IF;

  RETURN v_moved;
END;
$function$;
CREATE OR REPLACE FUNCTION public.remove_collection_batch_items(p_operation_id uuid, p_invoice_ids uuid[])
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_actor uuid := auth.uid();
  v_op record;
  v_removed integer := 0;
  v_remaining integer := 0;
  v_total integer := 0;
  v_removed_ids uuid[] := ARRAY[]::uuid[];
BEGIN
  SELECT id, company_id, operation_type, status, params
    INTO v_op
    FROM public.pending_operations
   WHERE id = p_operation_id
   FOR UPDATE;
  IF NOT FOUND OR v_op.operation_type NOT IN ('collections_daily_batch', 'reminder_daily_batch')
     OR v_actor IS NULL
     OR NOT EXISTS (SELECT 1 FROM public.company_members cm WHERE cm.company_id = v_op.company_id AND cm.user_id = v_actor AND cm.role <> 'invoicer') THEN
    RAISE EXCEPTION 'COLLECTION_BATCH_NOT_FOUND: no such daily batch' USING ERRCODE = 'P0002';
  END IF;
  IF NOT public.user_is_company_admin(v_op.company_id) THEN
    RAISE EXCEPTION 'COLLECTION_BATCH_ADMIN_ONLY: only an owner or administrator changes the batch' USING ERRCODE = '42501';
  END IF;
  IF v_op.status <> 'pending' THEN
    RAISE EXCEPTION 'COLLECTION_BATCH_NOT_PENDING: the batch is already decided' USING ERRCODE = '55000';
  END IF;

  -- The audit row names only what this call took out: not ids outside the
  -- batch, and not items an earlier call already removed.
  WITH inserted AS (
    INSERT INTO public.collection_batch_removals (company_id, pending_operation_id, invoice_id, kind, removed_by)
    SELECT DISTINCT v_op.company_id, v_op.id, (item ->> 'invoice_id')::uuid, item ->> 'kind', v_actor
      FROM jsonb_array_elements(COALESCE(v_op.params -> 'items', '[]'::jsonb)) AS item
     WHERE (item ->> 'invoice_id')::uuid = ANY (COALESCE(p_invoice_ids, ARRAY[]::uuid[]))
    ON CONFLICT ON CONSTRAINT collection_batch_removals_once DO NOTHING
    RETURNING invoice_id
  )
  SELECT count(*)::integer, COALESCE(array_agg(DISTINCT invoice_id), ARRAY[]::uuid[])
    INTO v_removed, v_removed_ids
    FROM inserted;

  SELECT count(*) INTO v_total
    FROM jsonb_array_elements(COALESCE(v_op.params -> 'items', '[]'::jsonb));
  SELECT count(*) INTO v_remaining
    FROM jsonb_array_elements(COALESCE(v_op.params -> 'items', '[]'::jsonb)) AS item
   WHERE NOT EXISTS (
     SELECT 1 FROM public.collection_batch_removals r
      WHERE r.pending_operation_id = v_op.id
        AND r.invoice_id = (item ->> 'invoice_id')::uuid
        AND r.kind = item ->> 'kind'
   );
  IF v_remaining = 0 AND v_total > 0 THEN
    RAISE EXCEPTION 'COLLECTION_BATCH_EMPTY: at least one item must remain' USING ERRCODE = '22023';
  END IF;

  IF v_removed > 0 THEN
    INSERT INTO public.audit_log
      (user_id, company_id, action, table_name, record_id, actor_id, old_state, new_state, description, actor_type, actor_label)
    VALUES (
      v_actor,
      v_op.company_id,
      'UPDATE',
      'pending_operations',
      v_op.id,
      v_actor,
      jsonb_build_object('operation_type', v_op.operation_type, 'remaining', v_remaining + v_removed),
      jsonb_build_object('operation_type', v_op.operation_type, 'remaining', v_remaining,
        'removed_invoice_ids', to_jsonb(v_removed_ids)),
      'Removed ' || v_removed::text || ' item(s) from a '
        || CASE v_op.operation_type WHEN 'reminder_daily_batch' THEN 'reminder' ELSE 'collections' END || ' batch',
      COALESCE(nullif(current_setting('nonox.actor_type', true), ''), 'user'),
      nullif(current_setting('nonox.actor_label', true), '')
    );
  END IF;

  RETURN jsonb_build_object('removed', v_removed, 'remaining', v_remaining);
END;
$function$;
CREATE OR REPLACE FUNCTION public.remove_company_attest_substitute(p_company_id uuid, p_id uuid, p_actor uuid)
 RETURNS boolean
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
BEGIN
  PERFORM set_config('nonox.attest_substitute_actor', coalesce(p_actor::text, ''), true);
  DELETE FROM public.company_attest_substitutes s WHERE s.company_id = p_company_id AND s.id = p_id;
  RETURN FOUND;
END;
$function$;
CREATE OR REPLACE FUNCTION public.repair_fortnox_supplier_invoice_numbers(p_company_id uuid, p_rows jsonb, p_actor jsonb, p_dry_run boolean DEFAULT true, p_correlation_id uuid DEFAULT NULL::uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SET search_path TO 'pg_catalog', 'public'
AS $function$
DECLARE
  v_correlation_id uuid := COALESCE(p_correlation_id, gen_random_uuid());
  p record;
  v_id uuid;
  v_ids uuid[];
  v_blocked boolean;
  v_holder boolean;
  v_holder_date date;
  v_outcome text;
  v_seq integer := 0;
  v_progress boolean;
  v_written integer;
  v_report jsonb;
BEGIN
  IF p_company_id IS NULL THEN
    RAISE EXCEPTION 'repair_fortnox_supplier_invoice_numbers: p_company_id is required, this never runs across companies'
      USING ERRCODE = '22023';
  END IF;
  IF p_rows IS NULL OR jsonb_typeof(p_rows) <> 'array' THEN
    RAISE EXCEPTION 'repair_fortnox_supplier_invoice_numbers: p_rows must be a json array'
      USING ERRCODE = '22023';
  END IF;
  IF NOT p_dry_run AND (
       p_actor IS NULL
       OR jsonb_typeof(p_actor) <> 'object'
       OR COALESCE(p_actor->>'type', '') = ''
       OR COALESCE(p_actor->>'id', '') = '') THEN
    RAISE EXCEPTION 'repair_fortnox_supplier_invoice_numbers: p_actor {type, id} is required for a write'
      USING ERRCODE = '22023';
  END IF;
  IF EXISTS (SELECT 1 FROM public.company_migration_resets WHERE source_company_id = p_company_id) THEN
    RAISE EXCEPTION 'repair_fortnox_supplier_invoice_numbers: company % is a migration-reset source and stays frozen', p_company_id
      USING ERRCODE = '55000';
  END IF;

  IF NOT p_dry_run THEN
    -- The run decides and writes against one state of the company's
    -- invoices: an edit or a payment that starts meanwhile waits for it.
    PERFORM 1 FROM public.supplier_invoices WHERE company_id = p_company_id FOR UPDATE;
  END IF;

  CREATE TEMP TABLE IF NOT EXISTS fortnox_number_repair_plan (
    ord integer PRIMARY KEY,
    given text,
    given_num numeric,
    rec_date date,
    rec_total numeric,
    rec_currency text,
    rec_credit boolean,
    new_number text,
    source text,
    target uuid,
    supplier_id uuid,
    status text,
    row_date date,
    old_number text,
    old_reference text,
    fortnox text,
    outcome text,
    stamp boolean NOT NULL DEFAULT false,
    final_number text,
    final_reference text,
    seq integer
  ) ON COMMIT DROP;
  TRUNCATE pg_temp.fortnox_number_repair_plan;
  CREATE INDEX IF NOT EXISTS fortnox_number_repair_plan_target ON pg_temp.fortnox_number_repair_plan (target);

  INSERT INTO pg_temp.fortnox_number_repair_plan
    (ord, given, given_num, rec_date, rec_total, rec_currency, rec_credit, new_number, source)
  SELECT e.ord::integer,
         NULLIF(btrim(e.value->>'given_number'), ''),
         CASE WHEN btrim(e.value->>'given_number') ~ '^[0-9]{1,30}$' THEN btrim(e.value->>'given_number')::numeric END,
         NULLIF(e.value->>'invoice_date', '')::date,
         NULLIF(e.value->>'total', '')::numeric,
         NULLIF(btrim(e.value->>'currency'), ''),
         COALESCE((e.value->>'is_credit_note')::boolean, false),
         -- The caller sends it trimmed, the value the import stores for it;
         -- a blank one still counts as none.
         CASE WHEN COALESCE(e.value->>'invoice_number', '') ~ '[^[:space:]]' THEN e.value->>'invoice_number' END,
         e.value->>'source'
    FROM jsonb_array_elements(p_rows) WITH ORDINALITY AS e(value, ord);

  -- 1. Every record to its invoice, and every outcome no other record affects.
  FOR p IN SELECT * FROM pg_temp.fortnox_number_repair_plan ORDER BY ord LOOP
    v_id := NULL;
    v_ids := NULL;
    IF p.given IS NULL OR EXISTS (
      SELECT 1 FROM pg_temp.fortnox_number_repair_plan d WHERE d.given = p.given AND d.ord < p.ord) THEN
      UPDATE pg_temp.fortnox_number_repair_plan SET outcome = 'invalid_row' WHERE ord = p.ord;
      CONTINUE;
    END IF;
    SELECT si.id INTO v_id
      FROM public.supplier_invoices si
     WHERE si.company_id = p_company_id AND si.fortnox_number = p.given;
    IF v_id IS NULL THEN
      -- Imported before fortnox_number: the löpnummer is its supplier
      -- number, and only the same header makes it this record.
      SELECT array_agg(si.id ORDER BY si.id) INTO v_ids
        FROM public.supplier_invoices si
       WHERE si.company_id = p_company_id
         AND si.fortnox_number IS NULL
         AND si.supplier_invoice_number = p.given
         AND si.invoice_date IS NOT DISTINCT FROM p.rec_date
         AND si.total IS NOT DISTINCT FROM p.rec_total
         AND si.currency IS NOT DISTINCT FROM p.rec_currency
         AND si.is_credit_note = p.rec_credit;
      IF COALESCE(cardinality(v_ids), 0) = 1 THEN
        v_id := v_ids[1];
      ELSE
        UPDATE pg_temp.fortnox_number_repair_plan
           SET outcome = CASE
                 WHEN COALESCE(cardinality(v_ids), 0) > 1 THEN 'ambiguous'
                 WHEN EXISTS (
                   SELECT 1 FROM public.supplier_invoices si
                    WHERE si.company_id = p_company_id
                      AND si.fortnox_number IS NULL
                      AND si.supplier_invoice_number = p.given) THEN 'header_mismatch'
                 ELSE 'not_found' END
         WHERE ord = p.ord;
        CONTINUE;
      END IF;
    END IF;
    UPDATE pg_temp.fortnox_number_repair_plan pl
       SET target = si.id,
           supplier_id = si.supplier_id,
           status = si.status,
           row_date = si.invoice_date,
           old_number = si.supplier_invoice_number,
           -- As stored, so the event can be reverted to exactly this value.
           old_reference = si.payment_reference,
           fortnox = si.fortnox_number,
           outcome = CASE
             WHEN si.invoice_date IS DISTINCT FROM pl.rec_date
               OR si.total IS DISTINCT FROM pl.rec_total
               OR si.currency IS DISTINCT FROM pl.rec_currency
               OR si.is_credit_note IS DISTINCT FROM pl.rec_credit THEN 'header_mismatch'
             WHEN pl.new_number IS NULL THEN 'no_supplier_number'
             WHEN si.supplier_invoice_number IS NOT DISTINCT FROM pl.new_number THEN 'already_correct'
             WHEN si.supplier_invoice_number IS DISTINCT FROM pl.given THEN 'changed_by_user'
             ELSE 'pending' END,
           stamp = si.fortnox_number IS NULL
             AND si.invoice_date IS NOT DISTINCT FROM pl.rec_date
             AND si.total IS NOT DISTINCT FROM pl.rec_total
             AND si.currency IS NOT DISTINCT FROM pl.rec_currency
             AND si.is_credit_note IS NOT DISTINCT FROM pl.rec_credit
             AND (pl.new_number IS NULL OR si.supplier_invoice_number IS NOT DISTINCT FROM pl.new_number)
      FROM public.supplier_invoices si
     WHERE pl.ord = p.ord AND si.id = v_id;
  END LOOP;

  -- 2. The records that change a number, earliest invoice first, on the state
  -- the run leaves behind (crm#1039's rule, as commit_provider_migration_records
  -- applies it on import). A pass that decides nothing ends the loop.
  LOOP
    v_progress := false;
    FOR p IN SELECT * FROM pg_temp.fortnox_number_repair_plan
              WHERE outcome = 'pending'
              ORDER BY row_date NULLS LAST, given_num NULLS LAST, given LOOP
      v_outcome := NULL;
      IF p.status IN ('credited', 'reversed') THEN
        -- Outside the unique number rule: nothing can hold the number against it.
        v_outcome := 'corrected';
      ELSE
        -- A live invoice of this supplier with the number that this run does
        -- not move: wait for it while it is still undecided here.
        v_blocked := EXISTS (
          SELECT 1 FROM public.supplier_invoices si
            JOIN pg_temp.fortnox_number_repair_plan m ON m.target = si.id
           WHERE si.company_id = p_company_id
             AND si.supplier_id = p.supplier_id
             AND si.supplier_invoice_number = p.new_number
             AND si.status NOT IN ('credited', 'reversed')
             AND si.id <> p.target
             AND m.outcome = 'pending');
        IF v_blocked THEN
          CONTINUE;
        END IF;
        v_holder := false;
        v_holder_date := NULL;
        SELECT true, h.invoice_date INTO v_holder, v_holder_date
          FROM (
            SELECT si.invoice_date
              FROM public.supplier_invoices si
             WHERE si.company_id = p_company_id
               AND si.supplier_id = p.supplier_id
               AND si.supplier_invoice_number = p.new_number
               AND si.status NOT IN ('credited', 'reversed')
               AND si.id <> p.target
               AND NOT EXISTS (
                 SELECT 1 FROM pg_temp.fortnox_number_repair_plan m
                  WHERE m.target = si.id AND m.outcome IN ('corrected', 'reused_number'))
            UNION ALL
            SELECT m.row_date
              FROM pg_temp.fortnox_number_repair_plan m
             WHERE m.outcome = 'corrected'
               AND m.supplier_id = p.supplier_id
               AND m.final_number = p.new_number
               AND m.status NOT IN ('credited', 'reversed')
               AND m.target <> p.target
          ) h
         LIMIT 1;
        IF NOT COALESCE(v_holder, false) THEN
          v_outcome := 'corrected';
        ELSIF p.row_date IS NOT DISTINCT FROM v_holder_date
          OR EXISTS (
            -- An invoice already stored with the number as its payment
            -- reference on the same date is the same invoice too.
            SELECT 1 FROM public.supplier_invoices si
             WHERE si.company_id = p_company_id
               AND si.supplier_id = p.supplier_id
               AND si.supplier_invoice_number IS NULL
               AND si.payment_reference = p.new_number
               AND si.status NOT IN ('credited', 'reversed')
               AND si.invoice_date IS NOT DISTINCT FROM p.row_date
               AND si.id <> p.target
               AND NOT EXISTS (
                 SELECT 1 FROM pg_temp.fortnox_number_repair_plan m
                  WHERE m.target = si.id AND m.outcome IN ('corrected', 'reused_number'))
            UNION ALL
            SELECT 1 FROM pg_temp.fortnox_number_repair_plan m
             WHERE m.outcome = 'reused_number'
               AND m.supplier_id = p.supplier_id
               AND m.final_reference = p.new_number
               AND m.status NOT IN ('credited', 'reversed')
               AND m.row_date IS NOT DISTINCT FROM p.row_date
               AND m.target <> p.target)
          OR (NULLIF(p.old_reference, '') IS NOT NULL AND p.old_reference <> p.new_number) THEN
          v_outcome := 'number_taken';
        ELSE
          v_outcome := 'reused_number';
        END IF;
      END IF;

      v_seq := v_seq + 1;
      UPDATE pg_temp.fortnox_number_repair_plan
         SET outcome = v_outcome,
             seq = v_seq,
             final_number = CASE v_outcome WHEN 'corrected' THEN p.new_number END,
             final_reference = CASE v_outcome WHEN 'reused_number' THEN p.new_number END,
             stamp = v_outcome IN ('corrected', 'reused_number') AND p.fortnox IS NULL
       WHERE ord = p.ord;
      v_progress := true;
    END LOOP;
    EXIT WHEN NOT v_progress;
  END LOOP;
  -- Still waiting when nothing moves any more (two invoices each holding the
  -- other's number): left alone.
  UPDATE pg_temp.fortnox_number_repair_plan SET outcome = 'number_taken' WHERE outcome = 'pending';

  -- 3. The write, in decision order: a number is taken only after the
  -- invoice that held it has moved off it.
  IF NOT p_dry_run THEN
    FOR p IN SELECT * FROM pg_temp.fortnox_number_repair_plan
              WHERE outcome IN ('corrected', 'reused_number')
              ORDER BY seq LOOP
      UPDATE public.supplier_invoices
         SET supplier_invoice_number = p.final_number,
             payment_reference = COALESCE(p.final_reference, payment_reference),
             fortnox_number = COALESCE(fortnox_number, p.given)
       WHERE id = p.target
         AND company_id = p_company_id
         AND supplier_invoice_number = p.given;
      GET DIAGNOSTICS v_written = ROW_COUNT;
      IF v_written <> 1 THEN
        RAISE EXCEPTION 'repair_fortnox_supplier_invoice_numbers: invoice % changed during the run', p.target
          USING ERRCODE = '40001';
      END IF;
      INSERT INTO public.processing_history
        (company_id, correlation_id, aggregate_type, aggregate_id, event_type, payload, actor, occurred_at)
      VALUES (
        p_company_id,
        v_correlation_id,
        'SupplierInvoice',
        p.target,
        'SupplierInvoiceNumberCorrected',
        jsonb_build_object(
          'issue', 'crm#1157',
          'rule', CASE p.outcome WHEN 'reused_number' THEN 'reused_number_as_payment_reference'
                                 ELSE 'fortnox_lopnummer_as_supplier_number' END,
          'fortnox_number', p.given,
          'source', p.source,
          -- The write order: a revert goes back in reverse.
          'seq', p.seq,
          'before', jsonb_build_object('supplier_invoice_number', p.old_number,
                                       'payment_reference', p.old_reference,
                                       'fortnox_number', p.fortnox),
          'after', jsonb_build_object('supplier_invoice_number', p.final_number,
                                      'payment_reference', COALESCE(p.final_reference, p.old_reference),
                                      'fortnox_number', COALESCE(p.fortnox, p.given))
        ),
        p_actor,
        now()
      );
    END LOOP;
    UPDATE public.supplier_invoices si
       SET fortnox_number = pl.given
      FROM pg_temp.fortnox_number_repair_plan pl
     WHERE si.id = pl.target
       AND si.company_id = p_company_id
       AND pl.stamp
       AND pl.outcome IN ('already_correct', 'no_supplier_number')
       AND si.fortnox_number IS NULL;
  END IF;

  SELECT jsonb_build_object(
           'company_id', p_company_id,
           'dry_run', p_dry_run,
           'correlation_id', CASE WHEN p_dry_run THEN NULL ELSE v_correlation_id END,
           'counts', COALESCE((
             SELECT jsonb_object_agg(c.outcome, c.n)
               FROM (SELECT outcome, count(*) AS n FROM pg_temp.fortnox_number_repair_plan GROUP BY outcome) c), '{}'::jsonb),
           'rows', COALESCE(jsonb_agg(jsonb_build_object(
             'given_number', pl.given,
             'invoice_id', pl.target,
             'outcome', pl.outcome,
             'old_number', pl.old_number,
             'new_number', pl.new_number,
             'payment_reference', pl.final_reference,
             'stamped', pl.stamp,
             'old_reference_used', COALESCE(refs.used, '[]'::jsonb)
           ) ORDER BY pl.ord), '[]'::jsonb))
    INTO v_report
    FROM pg_temp.fortnox_number_repair_plan pl
    LEFT JOIN LATERAL (
      -- Payments made from NoNox with the löpnummer as their reference.
      SELECT jsonb_agg(x.ref ORDER BY x.ref->>'date', x.ref->>'source') AS used
        FROM (
          SELECT jsonb_build_object('source', 'payment_file', 'status', b.status, 'date', i.payment_date) AS ref
            FROM public.supplier_payment_batch_items i
            JOIN public.supplier_payment_batches b ON b.id = i.batch_id
           WHERE i.supplier_invoice_id = pl.target
             AND i.company_id = p_company_id
             AND i.reference_type = 'invoice_number'
             AND btrim(i.reference) = pl.given
          UNION ALL
          SELECT jsonb_build_object('source', 'payment_order', 'status', o.status, 'date', o.requested_execution_date)
            FROM public.payment_orders o
           WHERE o.supplier_invoice_id = pl.target
             AND o.company_id = p_company_id
             AND o.reference_type = 'message'
             AND btrim(o.reference) = pl.given
        ) x
       WHERE pl.target IS NOT NULL
         AND pl.new_number IS DISTINCT FROM pl.given
    ) refs ON true;

  RETURN v_report;
END;
$function$;
CREATE OR REPLACE FUNCTION public.request_trace_id()
 RETURNS text
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  SELECT substring(
    current_setting('request.headers', true)
    FROM '"x-nonox-trace"\s*:\s*"([0-9a-f]{32})"'
  )
$function$;
CREATE OR REPLACE FUNCTION public.reset_fiscal_year(p_company_id uuid, p_period_id uuid, p_confirmed_name text, p_user_id uuid DEFAULT NULL::uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
 SET statement_timeout TO '290s'
AS $function$
DECLARE
  v_actor         uuid;
  v_caller_role   text;
  v_snapshot      jsonb;
  v_period_name   text;
  v_period_start  date;
  v_period_end    date;
  v_deleted       integer := 0;
  v_docs_detached integer := 0;
  v_flipped       uuid[] := '{}';
BEGIN
  IF auth.role() = 'service_role' THEN
    v_actor := COALESCE(p_user_id, auth.uid());
  ELSE
    v_actor := auth.uid();
  END IF;

  SELECT cm.role INTO v_caller_role
    FROM company_members cm
   WHERE cm.company_id = p_company_id
     AND cm.user_id = v_actor;

  IF v_caller_role IS NULL OR v_caller_role NOT IN ('owner', 'admin') THEN
    RETURN jsonb_build_object('ok', false, 'code', 'FISCAL_YEAR_RESET_FORBIDDEN');
  END IF;

  -- Serialize concurrent resets / lock-state changes on the same year.
  SELECT name, period_start, period_end
    INTO v_period_name, v_period_start, v_period_end
    FROM public.fiscal_periods
   WHERE id = p_period_id
     AND company_id = p_company_id
   FOR UPDATE;

  IF NOT FOUND THEN
    RETURN jsonb_build_object('ok', false, 'code', 'FISCAL_YEAR_RESET_NOT_FOUND');
  END IF;

  v_snapshot := public.fiscal_year_reset_snapshot(p_company_id, p_period_id);
  IF NOT (v_snapshot ->> 'ok')::boolean THEN
    RETURN v_snapshot;
  END IF;
  IF NOT (v_snapshot ->> 'eligible')::boolean THEN
    RETURN jsonb_build_object(
      'ok', false,
      'code', 'FISCAL_YEAR_RESET_INELIGIBLE',
      'blockers', v_snapshot -> 'blockers'
    );
  END IF;

  -- Typed confirmation: the caller must restate the year's label exactly.
  IF p_confirmed_name IS NULL OR btrim(p_confirmed_name) <> btrim(v_period_name) THEN
    RETURN jsonb_build_object('ok', false, 'code', 'FISCAL_YEAR_RESET_CONFIRMATION_MISMATCH');
  END IF;

  BEGIN
    -- The sanctioned escape hatch (same as undo_sie_import): disarms the
    -- immutability/retention DELETE guards for this transaction only. The
    -- enforcement triggers themselves are untouched.
    PERFORM set_config('nonox.allow_delete', 'true', true);

    -- Detach documents (entry- and line-level). Documents are NEVER deleted:
    -- BFL 7 kap retention. They stay in the archive as unlinked underlag.
    UPDATE public.document_attachments da
       SET journal_entry_id      = NULL,
           journal_entry_line_id = NULL
     WHERE da.journal_entry_id IN (
             SELECT je.id FROM public.journal_entries je
              WHERE je.company_id = p_company_id AND je.fiscal_period_id = p_period_id)
        OR da.journal_entry_line_id IN (
             SELECT jel.id
               FROM public.journal_entry_lines jel
               JOIN public.journal_entries je ON je.id = jel.journal_entry_id
              WHERE je.company_id = p_company_id AND je.fiscal_period_id = p_period_id);
    GET DIAGNOSTICS v_docs_detached = ROW_COUNT;

    -- Clear the fiscal-period OB pointer (two-step around
    -- enforce_opening_balance_immutability, same as undo_sie_import).
    UPDATE public.fiscal_periods
       SET opening_balances_set = false
     WHERE id = p_period_id
       AND opening_balance_entry_id IS NOT NULL;
    UPDATE public.fiscal_periods
       SET opening_balance_entry_id = NULL
     WHERE id = p_period_id
       AND opening_balance_entry_id IS NOT NULL;

    -- Drop sie_imports -> opening_balance_entry FKs before the delete.
    UPDATE public.sie_imports
       SET opening_balance_entry_id = NULL
     WHERE company_id = p_company_id
       AND fiscal_period_id = p_period_id
       AND opening_balance_entry_id IS NOT NULL;

    -- Räkenskapsinformation preservation (BFL 7 kap, BFNAR 2013:2 kap 8):
    -- the trigger's per-entry DELETE audit row keeps only the voucher
    -- header, and line-level trigger rows carry no company_id (invisible to
    -- every company-scoped surface). Archive the FULL content of every
    -- verifikat (accounts, amounts, line text, dimensions) in company-scoped
    -- RESET_SNAPSHOT rows BEFORE deleting, so what is destroyed stays
    -- retrievable for the retention period.
    INSERT INTO public.audit_log (
      user_id, company_id, action, table_name, record_id, actor_id,
      old_state, description
    )
    SELECT v_actor, p_company_id, 'RESET_SNAPSHOT', 'journal_entries', je.id, v_actor,
           to_jsonb(je) || jsonb_build_object('lines', COALESCE(l.lines, '[]'::jsonb)),
           'Fiscal year reset: full verifikat content archived before deletion (BFL 7 kap)'
      FROM public.journal_entries je
      LEFT JOIN LATERAL (
        SELECT jsonb_agg(jsonb_build_object(
                 'account_number',   jel.account_number,
                 'debit_amount',     jel.debit_amount,
                 'credit_amount',    jel.credit_amount,
                 'line_description', jel.line_description,
                 'dimensions',       jel.dimensions
               ) ORDER BY jel.sort_order) AS lines
          FROM public.journal_entry_lines jel
         WHERE jel.journal_entry_id = je.id
      ) l ON true
     WHERE je.company_id = p_company_id
       AND je.fiscal_period_id = p_period_id;

    -- Hard-delete the year's journal entries: every source_type and status.
    -- SET NULL FKs (transactions, invoice payments) unlink, which is the
    -- meaning of resetting the year; RESTRICT / NO ACTION FKs (assets,
    -- accrual schedules, salary runs) abort the whole reset below.
    WITH deleted AS (
      DELETE FROM public.journal_entries
       WHERE company_id = p_company_id
         AND fiscal_period_id = p_period_id
      RETURNING id
    )
    SELECT count(*) INTO v_deleted FROM deleted;

    -- The year's completed SIE imports no longer have any vouchers: mark
    -- them undone so the import history reflects reality and the partial
    -- unique slot (sie_imports_company_id_file_hash_active_idx) frees for a
    -- clean re-import.
    WITH flipped AS (
      UPDATE public.sie_imports
         SET status = 'undone', replaced_at = now()
       WHERE company_id = p_company_id
         AND fiscal_period_id = p_period_id
         AND status = 'completed'
      RETURNING id
    )
    SELECT COALESCE(array_agg(id), '{}') INTO v_flipped FROM flipped;

    -- Registry lockstep (mirrors undo_sie_import, 20260702154500): dimension
    -- values and custom dimensions the flipped imports introduced would
    -- otherwise be orphaned forever: undo_sie_import requires
    -- status = 'completed' and can never run for an import this reset just
    -- marked undone. Remove the ones no surviving posted/reversed line still
    -- references; user-created rows (created_by_import_id NULL) are never
    -- touched.
    DELETE FROM public.dimension_values dv
     USING public.dimensions d
     WHERE dv.created_by_import_id = ANY (v_flipped)
       AND dv.company_id           = p_company_id
       AND d.id                    = dv.dimension_id
       AND NOT EXISTS (
         SELECT 1
           FROM public.journal_entries je
           JOIN public.journal_entry_lines jel ON jel.journal_entry_id = je.id
          WHERE je.company_id = p_company_id
            AND je.status IN ('posted', 'reversed')
            AND jel.dimensions ->> d.sie_dim_no::text = dv.code
       );

    DELETE FROM public.dimensions d
     WHERE d.created_by_import_id = ANY (v_flipped)
       AND d.company_id           = p_company_id
       AND d.is_system            = false
       AND NOT EXISTS (
         SELECT 1 FROM public.dimension_values dv WHERE dv.dimension_id = d.id
       )
       AND NOT EXISTS (
         SELECT 1
           FROM public.journal_entries je
           JOIN public.journal_entry_lines jel ON jel.journal_entry_id = je.id
          WHERE je.company_id = p_company_id
            AND je.status IN ('posted', 'reversed')
            AND jel.dimensions ? d.sie_dim_no::text
       );

    -- Gap explanations describe a numbering that no longer exists.
    DELETE FROM public.voucher_gap_explanations
     WHERE company_id = p_company_id
       AND fiscal_period_id = p_period_id;

    -- Reset voucher_sequences per series to the max remaining number (0
    -- after a full delete; same query as undo_sie_import for consistency).
    UPDATE public.voucher_sequences vs
       SET last_number = COALESCE((
             SELECT MAX(je.voucher_number)
               FROM public.journal_entries je
              WHERE je.company_id       = vs.company_id
                AND je.fiscal_period_id = vs.fiscal_period_id
                AND je.voucher_series   = vs.voucher_series
                AND je.voucher_number  > 0
           ), 0),
           updated_at = now()
     WHERE vs.company_id       = p_company_id
       AND vs.fiscal_period_id = p_period_id;

    -- The year's IB continuity claim no longer describes anything.
    UPDATE public.fiscal_periods
       SET continuity_verified = NULL,
           opening_balances_set = false
     WHERE id = p_period_id
       AND company_id = p_company_id;

    -- Disarm the escape hatch before leaving the block (mirrors
    -- cleanup_sandbox_user, 20260807130000): nothing later in the same
    -- transaction may run with the delete guard down.
    PERFORM set_config('nonox.allow_delete', '', true);

  EXCEPTION
    WHEN foreign_key_violation THEN
      -- An entry in the year is referenced by another record (asset,
      -- periodisering, salary run, ...). Half-deleting is worse than
      -- refusing: the exception rolls back every change made in this block.
      RETURN jsonb_build_object('ok', false, 'code', 'FISCAL_YEAR_RESET_LINKED_ENTRIES');
    WHEN raise_exception THEN
      -- A protection trigger refused part of the reset (defense in depth
      -- behind the snapshot guards, e.g. an immutability RAISE on a
      -- referential-action UPDATE). The exception rolls back every change
      -- made in this block; surface a typed refusal instead of a bare 500.
      RETURN jsonb_build_object(
        'ok', false,
        'code', 'FISCAL_YEAR_RESET_LINKED_ENTRIES',
        'detail', SQLERRM
      );
  END;

  -- Behandlingshistorik (BFNAR 2013:2 kap 8): each deleted entry already
  -- fired write_audit_log; this summary row records the reset as one control
  -- action with who/when/what.
  INSERT INTO public.audit_log (
    user_id, company_id, action, table_name, record_id, actor_id,
    old_state, new_state, description
  ) VALUES (
    v_actor, p_company_id, 'DELETE', 'journal_entries', p_period_id, v_actor,
    jsonb_build_object(
      'fiscal_period_id', p_period_id,
      'period_name', v_period_name,
      'period_start', v_period_start,
      'period_end', v_period_end
    ),
    jsonb_build_object(
      'deleted_entries', v_deleted,
      'detached_documents', v_docs_detached
    ),
    'Fiscal year reset: all verifikationer in the open year hard-deleted on user request; documents detached, never deleted (BFL 7 kap)'
  );

  RETURN jsonb_build_object(
    'ok', true,
    'deleted', v_deleted,
    'detached_documents', v_docs_detached,
    'period_name', v_period_name
  );
END;
$function$;
CREATE OR REPLACE FUNCTION public.resolve_link_basis(p_door text, p_actor_type text DEFAULT NULL::text)
 RETURNS text
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  SELECT CASE
    WHEN p_door IS NULL
      OR p_door NOT IN (
        'user_confirmed', 'user_created', 'rule_ocr_reference', 'rule_amount_date',
        'rule_counterparty', 'import_carried_over', 'system_derived'
      ) THEN NULL
    WHEN p_door NOT IN ('user_confirmed', 'user_created') THEN p_door
    WHEN scope.actor IN ('api_key', 'mcp_oauth', 'service_account', 'agent_chat') THEN 'client_asserted'
    WHEN scope.actor IN ('cron', 'system') THEN 'system_derived'
    ELSE p_door
  END
  FROM (
    SELECT COALESCE(
      NULLIF(p_actor_type, ''),
      NULLIF(pg_catalog.current_setting('nonox.actor_type', true), '')
    ) AS actor
  ) AS scope
$function$;
CREATE OR REPLACE FUNCTION public.retag_line_dimensions(p_company_id uuid, p_line_id uuid, p_dimensions jsonb, p_reason text, p_user_id uuid DEFAULT NULL::uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_jwt_role   text := coalesce(nullif(current_setting('request.jwt.claims', true), '')::jsonb ->> 'role', '');
  v_actor      uuid := COALESCE(p_user_id, auth.uid());
  v_caller_role text;
  v_line       record;
  v_is_closed  boolean;
  v_locked_at  timestamptz;
  v_lock_date  date;
  v_key        text;
  v_value      text;
  v_log_id     uuid;
BEGIN
  -- Tenant guard (20260619130100 pattern): anon/authenticated JWTs must be
  -- members; service_role/no-JWT callers are scoped by the application layer.
  IF v_jwt_role IN ('anon', 'authenticated')
     AND NOT public.caller_is_company_member(p_company_id) THEN
    RAISE EXCEPTION 'unauthorized: caller is not a member of company %', p_company_id
      USING ERRCODE = '42501';
  END IF;

  -- Actor pinning (20260928200000): the actor is the behandlingshistorik
  -- attribution of this change, so a JWT caller can never name someone
  -- else. p_user_id is only for service_role/no-JWT callers, which
  -- authenticate the user application-side.
  IF v_jwt_role IN ('anon', 'authenticated') THEN
    IF p_user_id IS NOT NULL AND p_user_id IS DISTINCT FROM auth.uid() THEN
      RAISE EXCEPTION 'Du kan inte ange en annan användare som utförare av ändringen.'
        USING ERRCODE = '42501';
    END IF;
    v_actor := auth.uid();
  END IF;

  -- Writer gate: any member except viewers (Fortnox parity: retag is
  -- ordinary bookkeeping work, not an admin operation).
  SELECT cm.role INTO v_caller_role
  FROM company_members cm
  WHERE cm.company_id = p_company_id
    AND cm.user_id = v_actor;

  IF v_caller_role IS NULL OR v_caller_role NOT IN ('owner', 'admin', 'member') THEN
    RAISE EXCEPTION 'Endast användare med skrivbehörighet kan ändra dimensioner.';
  END IF;

  IF p_reason IS NULL OR length(btrim(p_reason)) < 3 THEN
    RAISE EXCEPTION 'Ange en anledning till ändringen (minst 3 tecken).';
  END IF;

  IF p_dimensions IS NULL OR jsonb_typeof(p_dimensions) <> 'object' THEN
    RAISE EXCEPTION 'Dimensionerna måste vara ett objekt ({"1":"KS01","6":"P001"}).';
  END IF;

  -- Lock the line + parent entry state.
  SELECT jel.id, jel.dimensions, je.id AS entry_id, je.status, je.entry_date,
         je.fiscal_period_id, je.company_id AS entry_company_id
    INTO v_line
    FROM public.journal_entry_lines jel
    JOIN public.journal_entries je ON je.id = jel.journal_entry_id
   WHERE jel.id = p_line_id
     FOR UPDATE OF jel;

  IF NOT FOUND OR v_line.entry_company_id <> p_company_id THEN
    RAISE EXCEPTION 'Verifikationsraden hittades inte.';
  END IF;

  IF v_line.status <> 'posted' THEN
    RAISE EXCEPTION 'Endast rader på bokförda verifikat kan taggas om (utkast redigeras direkt).';
  END IF;

  -- Tier boundaries: open periods only, company lock date honored.
  SELECT fp.is_closed, fp.locked_at INTO v_is_closed, v_locked_at
    FROM public.fiscal_periods fp
   WHERE fp.id = v_line.fiscal_period_id;

  IF v_is_closed THEN
    RAISE EXCEPTION 'Perioden är stängd: använd rättelseverifikat (storno) för att ändra dimensioner.';
  END IF;
  IF v_locked_at IS NOT NULL THEN
    RAISE EXCEPTION 'Perioden är låst: använd rättelseverifikat (storno) för att ändra dimensioner.';
  END IF;

  SELECT cs.bookkeeping_locked_through INTO v_lock_date
    FROM public.company_settings cs
   WHERE cs.company_id = p_company_id;

  IF v_lock_date IS NOT NULL AND v_line.entry_date <= v_lock_date THEN
    RAISE EXCEPTION 'Bokföringen är låst t.o.m. %: använd rättelseverifikat (storno).', v_lock_date;
  END IF;

  -- Validate every (dimension, code) pair against the ACTIVE registry.
  -- Retag is a deliberate act on history: unlike import passthrough it
  -- must reference real, active registry values (same posture as the
  -- engine's soft validation for NEW entries).
  FOR v_key, v_value IN SELECT key, value FROM jsonb_each_text(p_dimensions)
  LOOP
    IF v_key !~ '^[1-9][0-9]{0,3}$' THEN
      RAISE EXCEPTION 'Ogiltigt dimensionsnummer: %.', v_key;
    END IF;
    IF v_value IS NULL OR length(btrim(v_value)) = 0 THEN
      RAISE EXCEPTION 'Dimension % saknar kod.', v_key;
    END IF;
    IF NOT EXISTS (
      SELECT 1
        FROM public.dimensions d
        JOIN public.dimension_values dv
          ON dv.dimension_id = d.id AND dv.company_id = d.company_id
       WHERE d.company_id = p_company_id
         AND d.sie_dim_no = v_key::int
         AND d.is_active
         AND dv.code = v_value
         AND dv.is_active
    ) THEN
      RAISE EXCEPTION 'Värdet "%" finns inte som aktivt värde för dimension %: registrera eller återaktivera det först.', v_value, v_key;
    END IF;
  END LOOP;

  -- Idempotent no-op: nothing to log, nothing to write.
  IF v_line.dimensions = p_dimensions THEN
    RETURN jsonb_build_object('changed', false, 'log_id', NULL);
  END IF;

  -- Immutable before/after audit row FIRST: the trigger carve-out is only
  -- ever exercised in a transaction that has already recorded the change.
  INSERT INTO public.dimension_retag_log
    (company_id, journal_entry_id, line_id, old_dimensions, new_dimensions, actor, reason)
  VALUES
    (p_company_id, v_line.entry_id, p_line_id, v_line.dimensions, p_dimensions, v_actor, btrim(p_reason))
  RETURNING id INTO v_log_id;

  -- Transaction-local GUC → the carve-out admits exactly this UPDATE.
  PERFORM set_config('nonox.allow_dimension_retag', 'true', true);

  -- PR9: write the bag only; cost_center/project are GENERATED and
  -- recompute from the bag in the same statement.
  UPDATE public.journal_entry_lines
     SET dimensions = p_dimensions
   WHERE id = p_line_id;

  -- 20260928200000: close the carve-out again so it admits exactly the
  -- UPDATE above and nothing that runs later in the caller's transaction.
  PERFORM set_config('nonox.allow_dimension_retag', 'false', true);

  RETURN jsonb_build_object(
    'changed', true,
    'log_id', v_log_id,
    'old_dimensions', v_line.dimensions,
    'new_dimensions', p_dimensions
  );
END;
$function$;
CREATE OR REPLACE FUNCTION public.retain_sie_batch_entry()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO 'public'
AS $function$
BEGIN
  IF OLD.import_batch_id IS NOT NULL THEN
    IF current_setting('nonox.sandbox_cleanup', true) = 'true'
      AND current_user = (SELECT pg_get_userbyid(proowner) FROM pg_proc
        WHERE oid = 'public.cleanup_sandbox_user(uuid)'::regprocedure)
      AND (SELECT bool_and(cs.is_sandbox IS TRUE) FROM public.company_settings cs
        WHERE cs.company_id = OLD.company_id) IS TRUE THEN RETURN OLD; END IF;
    -- support_remove_undone_sie_import (crm#1954): a reversed verifikat of
    -- the one undone import it names, while it runs as its owner.
    IF coalesce(current_setting('nonox.support_sie_removal', true), '') <> '' THEN
      IF current_setting('nonox.support_sie_removal', true) = OLD.import_batch_id::text
        AND OLD.status = 'reversed'
        AND current_user = (SELECT pg_get_userbyid(p.proowner) FROM pg_proc p
          WHERE p.oid = to_regprocedure('public.support_remove_undone_sie_import(uuid,uuid,text,text,boolean)'))
      THEN RETURN OLD; END IF;
    END IF;
    RAISE EXCEPTION 'SIE batch entries cannot be deleted; use batch storno' USING ERRCODE = '55000';
  END IF;
  RETURN OLD;
END;
$function$;
CREATE OR REPLACE FUNCTION public.revoke_service_account(p_company_id uuid, p_service_account_id uuid, p_revoked_by uuid, p_actor_type text DEFAULT NULL::text, p_actor_label text DEFAULT NULL::text)
 RETURNS service_accounts
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_row public.service_accounts;
BEGIN
  IF NOT public.service_account_actor_is_admin(p_company_id, p_revoked_by) THEN
    RAISE EXCEPTION 'SERVICE_ACCOUNT_ADMIN_REQUIRED: only an owner or admin may revoke a service account'
      USING ERRCODE = '42501';
  END IF;

  SELECT * INTO v_row
  FROM public.service_accounts
  WHERE id = p_service_account_id AND company_id = p_company_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RETURN NULL;
  END IF;
  IF v_row.revoked_at IS NOT NULL THEN
    RETURN v_row;
  END IF;

  PERFORM set_config('nonox.actor_type', coalesce(p_actor_type, ''), true);
  PERFORM set_config('nonox.actor_label', coalesce(p_actor_label, ''), true);

  UPDATE public.service_accounts
     SET revoked_at = now(),
         revoked_by = p_revoked_by
   WHERE id = p_service_account_id
  RETURNING * INTO v_row;

  RETURN v_row;
END;
$function$;
CREATE OR REPLACE FUNCTION public.revoke_service_account_key(p_company_id uuid, p_service_account_id uuid, p_api_key_id uuid, p_revoked_by uuid, p_actor_type text DEFAULT NULL::text, p_actor_label text DEFAULT NULL::text)
 RETURNS timestamp with time zone
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_revoked_at timestamptz;
BEGIN
  IF NOT public.service_account_actor_is_admin(p_company_id, p_revoked_by) THEN
    RAISE EXCEPTION 'SERVICE_ACCOUNT_ADMIN_REQUIRED: only an owner or admin may revoke a service-account key'
      USING ERRCODE = '42501';
  END IF;

  SELECT ak.revoked_at INTO v_revoked_at
  FROM public.api_keys ak
  WHERE ak.id = p_api_key_id
    AND ak.service_account_id = p_service_account_id
    AND ak.company_id = p_company_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RETURN NULL;
  END IF;
  IF v_revoked_at IS NOT NULL THEN
    RETURN v_revoked_at;
  END IF;

  PERFORM set_config('nonox.actor_type', coalesce(p_actor_type, ''), true);
  PERFORM set_config('nonox.actor_label', coalesce(p_actor_label, ''), true);

  UPDATE public.api_keys
     SET revoked_at = now()
   WHERE id = p_api_key_id
  RETURNING revoked_at INTO v_revoked_at;

  RETURN v_revoked_at;
END;
$function$;
CREATE OR REPLACE FUNCTION public.rollup_agent_telemetry(p_since timestamp with time zone, p_max_days integer DEFAULT 1)
 RETURNS integer
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_first date;
  v_last  date := (now() AT TIME ZONE 'UTC')::date - 1;
  v_days  date[];
  v_from  timestamptz;
  v_to    timestamptz;
BEGIN
  IF p_since IS NULL THEN
    RAISE EXCEPTION 'p_since is required' USING ERRCODE = 'invalid_parameter_value';
  END IF;
  IF p_max_days IS NULL OR p_max_days < 1 OR p_max_days > 400 THEN
    RAISE EXCEPTION 'p_max_days must be between 1 and 400' USING ERRCODE = 'invalid_parameter_value';
  END IF;

  -- Two runs at once would pick the same days and fail on the primary key.
  PERFORM pg_advisory_xact_lock(hashtext('public.rollup_agent_telemetry'));

  v_first := (p_since AT TIME ZONE 'UTC')::date;
  IF (v_first::timestamp AT TIME ZONE 'UTC') < p_since THEN
    v_first := v_first + 1;
  END IF;

  SELECT array_agg(d.day ORDER BY d.day) INTO v_days
    FROM (
      SELECT g::date AS day
        FROM generate_series(v_first::timestamp, v_last::timestamp, interval '1 day') g
       WHERE NOT EXISTS (SELECT 1 FROM public.agent_telemetry_rollup_days r WHERE r.day = g::date)
       ORDER BY 1
       LIMIT p_max_days
    ) d;

  IF v_days IS NULL THEN
    RETURN 0;
  END IF;

  v_from := v_days[1]::timestamp AT TIME ZONE 'UTC';
  v_to := (v_days[array_length(v_days, 1)] + 1)::timestamp AT TIME ZONE 'UTC';

  INSERT INTO public.agent_telemetry_daily (
    day, event_type, name, client, actor_type, outcome, error_kind, error_code,
    events, actors, companies, latency_ms_p50, latency_ms_p95
  )
  SELECT m.day, m.event_type, m.name, m.client, m.actor_type, m.outcome, m.error_kind, m.error_code,
         count(*), count(DISTINCT m.actor_id), count(DISTINCT m.company_id),
         percentile_disc(0.5) WITHIN GROUP (ORDER BY m.latency_ms),
         percentile_disc(0.95) WITHIN GROUP (ORDER BY m.latency_ms)
    FROM (
      SELECT (e.created_at AT TIME ZONE 'UTC')::date AS day,
             e.event_type,
             e.company_id,
             nullif(e.data->>'actorId', '') AS actor_id,
             CASE e.event_type
               WHEN 'mcp.tool_called' THEN public.agent_telemetry_tool_label(e.data->>'tool', e.data->>'errorKind')
               WHEN 'mcp.skill_loaded' THEN
                 CASE WHEN e.data->>'tier' = 'own' THEN '(own)'
                      WHEN e.data->>'slug' ~ '^[a-z0-9][a-z0-9/_-]{0,79}$' THEN e.data->>'slug'
                      ELSE '(other)' END
               WHEN 'mcp.workflow_started' THEN
                 CASE WHEN e.data->>'slug' ~ '^[a-z0-9][a-z0-9/_-]{0,79}$' THEN e.data->>'slug' ELSE '(other)' END
               WHEN 'mcp.resource_read' THEN coalesce(substring(e.data->>'kind' FROM '^[a-z_]{1,32}$'), '(other)')
               -- Feedback names a tool in its own words; only the product's
               -- tool namespaces are kept.
               WHEN 'agent.feedback' THEN
                 CASE WHEN coalesce(e.data->>'toolName', '') = '' THEN ''
                      WHEN e.data->>'toolName' ~ '^(nonox|nonox)_[a-z0-9_]{1,80}$' THEN e.data->>'toolName'
                      ELSE '(other)' END
               ELSE ''
             END AS name,
             public.agent_client_family(e.data->>'client') AS client,
             coalesce(substring(e.data->>'actorType' FROM '^[a-z_]{1,32}$'), '') AS actor_type,
             CASE
               WHEN e.event_type = 'agent.feedback' THEN coalesce(substring(e.data->>'sentiment' FROM '^[a-z_]{1,32}$'), '(other)')
               WHEN e.data->>'success' = 'true' THEN 'ok'
               WHEN e.data->>'success' = 'false' THEN 'error'
               ELSE ''
             END AS outcome,
             coalesce(substring(e.data->>'errorKind' FROM '^[a-z_]{1,40}$'), '') AS error_kind,
             CASE
               WHEN e.data->>'errorCode' IS NULL THEN ''
               WHEN e.data->>'errorCode' ~ '^[A-Z][A-Z0-9_]{0,63}$' THEN e.data->>'errorCode'
               ELSE '(other)'
             END AS error_code,
             CASE WHEN e.data->>'latencyMs' ~ '^[0-9]{1,9}$' THEN (e.data->>'latencyMs')::integer END AS latency_ms
        FROM public.event_log e
       WHERE e.created_at >= v_from
         AND e.created_at < v_to
         AND (e.event_type LIKE 'mcp.%' OR e.event_type LIKE 'agent.%')
    ) m
   WHERE m.day = ANY (v_days)
   GROUP BY 1, 2, 3, 4, 5, 6, 7, 8;

  -- Agents do not send Mcp-Session-Id (no prod call has carried one), so a
  -- session is inferred the usual way: the same agent (session id when there
  -- is one, else the API key), with more than 30 minutes of silence starting
  -- a new one. Calls from the day before are read so a session that crossed
  -- midnight keeps its real predecessor.
  INSERT INTO public.agent_tool_transitions_daily (
    day, client, from_tool, from_outcome, to_tool, to_outcome, transitions, actors, companies
  )
  SELECT t.day, t.client, t.from_tool, t.from_outcome, t.to_tool, t.to_outcome,
         count(*), count(DISTINCT t.agent), count(DISTINCT t.company_id)
    FROM (
      SELECT (c.created_at AT TIME ZONE 'UTC')::date AS day,
             c.agent,
             c.company_id,
             c.client,
             CASE WHEN lag(c.created_at) OVER w IS NULL OR c.created_at - lag(c.created_at) OVER w > interval '30 minutes'
                  THEN '(start)' ELSE lag(c.tool) OVER w END AS from_tool,
             CASE WHEN lag(c.created_at) OVER w IS NULL OR c.created_at - lag(c.created_at) OVER w > interval '30 minutes'
                  THEN '' ELSE lag(c.outcome) OVER w END AS from_outcome,
             c.tool AS to_tool,
             c.outcome AS to_outcome
        FROM (
          SELECT e.created_at,
                 e.sequence,
                 e.company_id,
                 coalesce(nullif(e.data->>'sessionId', ''), nullif(e.data->>'actorId', '')) AS agent,
                 public.agent_client_family(e.data->>'client') AS client,
                 public.agent_telemetry_tool_label(e.data->>'tool', e.data->>'errorKind') AS tool,
                 CASE WHEN e.data->>'success' = 'true' THEN 'ok' ELSE 'error' END AS outcome
            FROM public.event_log e
           WHERE e.event_type = 'mcp.tool_called'
             AND e.created_at >= v_from - interval '1 day'
             AND e.created_at < v_to
             AND coalesce(nullif(e.data->>'sessionId', ''), nullif(e.data->>'actorId', '')) IS NOT NULL
        ) c
      WINDOW w AS (PARTITION BY c.agent ORDER BY c.created_at, c.sequence)
    ) t
   WHERE t.day = ANY (v_days)
   GROUP BY 1, 2, 3, 4, 5, 6;

  INSERT INTO public.agent_telemetry_rollup_days (day)
  SELECT unnest(v_days);

  RETURN array_length(v_days, 1);
END;
$function$;
CREATE OR REPLACE FUNCTION public.salary_absence_days_request_claim_held()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_request_id uuid;
  v_claimed_at timestamptz;
BEGIN
  SELECT c.report_id, c.claimed_at INTO v_request_id, v_claimed_at
    FROM public.request_report_claim('x-nonox-absence-claim') c;
  IF v_request_id IS NULL THEN
    RETURN NEW;
  END IF;
  PERFORM 1
    FROM public.employee_absence_requests r
   WHERE r.id = v_request_id
     AND r.company_id = NEW.company_id
     AND r.employee_id = NEW.employee_id
     AND r.absence_type = NEW.absence_type
     AND NEW.absence_date BETWEEN r.date_from AND r.date_to
     AND r.status = 'approving'
     AND r.decided_at = v_claimed_at
     -- Not lapsed either: past the two minutes, decide_employee_absence_request
     -- lets a colleague take the claim over, and this write may be the stalled one.
     AND r.decided_at >= clock_timestamp() - interval '2 minutes'
   FOR SHARE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'EMPLOYEE_ABSENCE_REQUEST_CLAIM_LOST: the approval''s claim on the request is no longer held'
      USING ERRCODE = 'lock_not_available';
  END IF;
  RETURN NEW;
END;
$function$;
CREATE OR REPLACE FUNCTION public.salary_worked_days_report_claim_held()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_report_id  uuid;
  v_claimed_at timestamptz;
BEGIN
  SELECT c.report_id, c.claimed_at INTO v_report_id, v_claimed_at
    FROM public.request_report_claim('x-nonox-worked-hours-claim') c;
  IF v_report_id IS NULL THEN
    RETURN NEW;
  END IF;
  PERFORM 1
    FROM public.employee_worked_hours_reports r
   WHERE r.id = v_report_id
     AND r.company_id = NEW.company_id
     AND r.employee_id = NEW.employee_id
     AND r.work_date = NEW.work_date
     AND r.status = 'approving'
     AND r.decided_at = v_claimed_at
     -- Not lapsed either: past the two minutes, decide_employee_worked_hours_report
     -- lets a colleague take the claim over, and this write may be the stalled one.
     AND r.decided_at >= clock_timestamp() - interval '2 minutes'
   FOR SHARE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'EMPLOYEE_WORKED_HOURS_REPORT_CLAIM_LOST: the approval''s claim on the report is no longer held'
      USING ERRCODE = 'lock_not_available';
  END IF;
  RETURN NEW;
END;
$function$;
CREATE OR REPLACE FUNCTION public.save_company_attest_policy(p_company_id uuid, p_enabled boolean, p_threshold_amount numeric, p_mode text, p_attesters uuid[], p_preparer_may_attest boolean, p_two_step_from_sek numeric, p_limits jsonb, p_updated_by uuid, p_pre_attesters uuid[] DEFAULT NULL::uuid[], p_project_attesters jsonb DEFAULT NULL::jsonb)
 RETURNS void
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
BEGIN
  INSERT INTO public.company_attest_policies AS p
    (company_id, enabled, threshold_amount, mode, attesters, preparer_may_attest, two_step_from_sek, updated_by,
     pre_attesters, project_attesters)
  VALUES
    (p_company_id, p_enabled, p_threshold_amount, p_mode, p_attesters, p_preparer_may_attest, p_two_step_from_sek, p_updated_by,
     coalesce(p_pre_attesters, '{}'::uuid[]), coalesce(p_project_attesters, '{}'::jsonb))
  ON CONFLICT (company_id) DO UPDATE SET
    enabled = EXCLUDED.enabled,
    threshold_amount = EXCLUDED.threshold_amount,
    mode = EXCLUDED.mode,
    attesters = EXCLUDED.attesters,
    preparer_may_attest = EXCLUDED.preparer_may_attest,
    two_step_from_sek = EXCLUDED.two_step_from_sek,
    updated_by = EXCLUDED.updated_by,
    pre_attesters = coalesce(p_pre_attesters, p.pre_attesters),
    project_attesters = coalesce(p_project_attesters, p.project_attesters);

  IF p_limits IS NOT NULL AND jsonb_typeof(p_limits) <> 'array' THEN
    RAISE EXCEPTION 'save_company_attest_policy: p_limits must be an array' USING ERRCODE = '22023';
  END IF;

  -- Who changed the limits, for audit_company_attest_limits when no session names them.
  PERFORM set_config('nonox.attest_limit_actor', coalesce(p_updated_by::text, ''), true);

  -- A limit is an attester's: whoever is no longer one loses theirs.
  DELETE FROM public.company_attest_limits l
   WHERE l.company_id = p_company_id
     AND l.scope = 'supplier_invoice'
     AND NOT (l.user_id = ANY (coalesce(p_attesters, '{}'::uuid[])));

  IF p_limits IS NULL THEN
    RETURN;
  END IF;

  DELETE FROM public.company_attest_limits l
   WHERE l.company_id = p_company_id
     AND l.scope = 'supplier_invoice'
     AND NOT EXISTS (
       SELECT 1 FROM jsonb_array_elements(p_limits) AS e(item) WHERE (e.item->>'user_id')::uuid = l.user_id);

  INSERT INTO public.company_attest_limits AS l (company_id, user_id, scope, max_amount_sek, updated_by)
  SELECT p_company_id, (e.item->>'user_id')::uuid, 'supplier_invoice', (e.item->>'max_amount_sek')::numeric, p_updated_by
    FROM jsonb_array_elements(p_limits) AS e(item)
  ON CONFLICT (company_id, user_id, scope) DO UPDATE
    SET max_amount_sek = EXCLUDED.max_amount_sek,
        updated_by = EXCLUDED.updated_by
    WHERE l.max_amount_sek IS DISTINCT FROM EXCLUDED.max_amount_sek;
END;
$function$;
CREATE OR REPLACE FUNCTION public.service_request_actor(OUT user_id uuid, OUT actor_type text, OUT actor_label text)
 RETURNS record
 LANGUAGE plpgsql
 STABLE
 SET search_path TO ''
AS $function$
DECLARE
  v_headers text;
  v_actor   jsonb;
BEGIN
  -- Only the service role may name someone else.
  IF current_setting('role', true) IS DISTINCT FROM 'service_role' THEN
    RETURN;
  END IF;

  -- A request without the header costs no parse and no exception block.
  v_headers := current_setting('request.headers', true);
  IF v_headers IS NULL OR strpos(v_headers, 'x-nonox-actor') = 0 THEN
    RETURN;
  END IF;

  -- Record-only: anything unreadable names nobody instead of failing the write.
  BEGIN
    v_actor := (v_headers::jsonb ->> 'x-nonox-actor')::jsonb;
  EXCEPTION WHEN OTHERS THEN
    RETURN;
  END;
  IF jsonb_typeof(v_actor) IS DISTINCT FROM 'object' THEN
    RETURN;
  END IF;

  IF (v_actor ->> 'user_id') ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' THEN
    user_id := (v_actor ->> 'user_id')::uuid;
  END IF;
  -- The values audit_log_actor_type_check allows; anything else names no credential.
  IF (v_actor ->> 'type') IN ('user', 'api_key', 'mcp_oauth', 'cron', 'system', 'agent_chat', 'service_account') THEN
    actor_type := v_actor ->> 'type';
    actor_label := left(nullif(btrim(v_actor ->> 'label'), ''), 200);
  END IF;
END;
$function$;
CREATE OR REPLACE FUNCTION public.set_asset_own_development(p_company_id uuid, p_asset_id uuid, p_own boolean, p_user_id uuid DEFAULT NULL::uuid, p_actor_type text DEFAULT NULL::text, p_actor_label text DEFAULT NULL::text)
 RETURNS boolean
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_account text;
  v_acquired date;
  v_framework text;
  v_model text;
  v_jwt_role text := coalesce(
    nullif(current_setting('request.jwt.claims', true), '')::jsonb ->> 'role',
    ''
  );
BEGIN
  IF v_jwt_role IN ('anon', 'authenticated') AND NOT public.caller_can_write_company(p_company_id) THEN
    RAISE EXCEPTION 'unauthorized asset change for company %', p_company_id USING ERRCODE = '42501';
  END IF;
  IF p_own IS NULL THEN
    RAISE EXCEPTION 'p_own is required' USING ERRCODE = '22023';
  END IF;

  SELECT a.bas_asset_account, a.acquisition_date INTO v_account, v_acquired
    FROM public.assets a
   WHERE a.id = p_asset_id AND a.company_id = p_company_id
   FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'ASSET_NOT_FOUND' USING ERRCODE = 'P0002';
  END IF;

  IF p_own THEN
    IF v_account !~ '^101[0-9]$' THEN
      RAISE EXCEPTION 'OWN_DEVELOPMENT_ACCOUNT' USING ERRCODE = '23514',
        HINT = 'Only an asset on 1010-1019 is own development.';
    END IF;
    -- K2 forbids own development as an asset (BFNAR 2016:10 10.4): the year
    -- the asset was acquired in must be a K3 year.
    v_framework := public.fiscal_framework_on(p_company_id, v_acquired);
    SELECT c.development_expenditure_model INTO v_model
      FROM public.companies c WHERE c.id = p_company_id;
    IF v_framework IS DISTINCT FROM 'k3' OR v_model IS DISTINCT FROM 'capitalise' THEN
      RAISE EXCEPTION 'OWN_DEVELOPMENT_NOT_CAPITALISED' USING ERRCODE = '23514',
        HINT = 'Own development is capitalised only under K3 with the aktiveringsmodell (18.7).';
    END IF;
  END IF;

  PERFORM set_config('nonox.actor_user_id', coalesce(p_user_id::text, ''), true);
  PERFORM set_config('nonox.actor_type', coalesce(p_actor_type, ''), true);
  PERFORM set_config('nonox.actor_label', coalesce(p_actor_label, ''), true);

  UPDATE public.assets
     SET own_development = p_own
   WHERE id = p_asset_id AND company_id = p_company_id;

  PERFORM set_config('nonox.actor_user_id', '', true);
  RETURN p_own;
END;
$function$;
CREATE OR REPLACE FUNCTION public.set_development_expenditure_model(p_company_id uuid, p_model text, p_user_id uuid DEFAULT NULL::uuid, p_actor_type text DEFAULT NULL::text, p_actor_label text DEFAULT NULL::text)
 RETURNS text
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_framework text;
  v_jwt_role text := coalesce(
    nullif(current_setting('request.jwt.claims', true), '')::jsonb ->> 'role',
    ''
  );
BEGIN
  IF v_jwt_role IN ('anon', 'authenticated') AND NOT public.user_is_company_admin(p_company_id) THEN
    RAISE EXCEPTION 'unauthorized accounting policy change for company %', p_company_id
      USING ERRCODE = '42501';
  END IF;

  IF p_model IS NULL OR p_model NOT IN ('expense', 'capitalise') THEN
    RAISE EXCEPTION 'Invalid development expenditure model %', p_model USING ERRCODE = '22023';
  END IF;

  PERFORM 1 FROM public.companies c WHERE c.id = p_company_id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Company not found: %', p_company_id USING ERRCODE = 'P0002';
  END IF;
  -- The model is a policy for the company's K3 years: chosen when an open
  -- year (not closed, not locked) is reported under K3, an elected next year
  -- included; with no fiscal year yet, the company setting decides.
  IF EXISTS (SELECT 1 FROM public.fiscal_periods p WHERE p.company_id = p_company_id) THEN
    SELECT CASE WHEN EXISTS (
             SELECT 1 FROM public.fiscal_periods p
              WHERE p.company_id = p_company_id
                AND NOT p.is_closed
                AND p.locked_at IS NULL
                AND public.fiscal_year_framework(p_company_id, p.id) = 'k3'
           ) THEN 'k3' ELSE 'k2' END
      INTO v_framework;
  ELSE
    v_framework := public.fiscal_year_framework(p_company_id, NULL);
  END IF;
  IF v_framework IS DISTINCT FROM 'k3' THEN
    RAISE EXCEPTION 'DEVELOPMENT_MODEL_REFUSED' USING ERRCODE = 'PT409',
      HINT = 'The K3 18.7 model is chosen only under K3.';
  END IF;

  PERFORM set_config('nonox.actor_user_id', coalesce(p_user_id::text, ''), true);
  PERFORM set_config('nonox.actor_type', coalesce(p_actor_type, ''), true);
  PERFORM set_config('nonox.actor_label', coalesce(p_actor_label, ''), true);

  UPDATE public.companies
     SET development_expenditure_model = p_model
   WHERE id = p_company_id;

  PERFORM set_config('nonox.actor_user_id', '', true);

  RETURN p_model;
END;
$function$;
CREATE OR REPLACE FUNCTION public.share_register_events_append_only()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO 'public'
AS $function$
BEGIN
  -- An entry leaves only with its company (the cascade runs at trigger
  -- depth > 1) or under the operator and sandbox-teardown override.
  IF TG_OP = 'DELETE'
     AND (pg_trigger_depth() > 1 OR current_setting('nonox.allow_delete', true) = 'true') THEN
    RETURN OLD;
  END IF;
  RAISE EXCEPTION 'SHARE_REGISTER_APPEND_ONLY: the aktiebok is append-only (% refused); correct with a rattelse entry', TG_OP
    USING ERRCODE = 'check_violation';
END;
$function$;
CREATE OR REPLACE FUNCTION public.shareholder_contributions_guard()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO 'public'
AS $function$
BEGIN
  IF pg_trigger_depth() > 1 OR current_setting('nonox.allow_delete', true) = 'true' THEN
    RETURN CASE WHEN TG_OP = 'DELETE' THEN OLD ELSE NEW END;
  END IF;
  IF TG_OP = 'DELETE' THEN
    RAISE EXCEPTION 'CONTRIBUTION_APPEND_ONLY: a shareholder contribution is cancelled, never deleted'
      USING ERRCODE = 'check_violation';
  END IF;
  IF OLD.status = 'booked' AND (
       NEW.company_id IS DISTINCT FROM OLD.company_id
       OR NEW.party_id IS DISTINCT FROM OLD.party_id
       OR NEW.kind IS DISTINCT FROM OLD.kind
       OR NEW.repays_contribution_id IS DISTINCT FROM OLD.repays_contribution_id
       OR NEW.promised_on IS DISTINCT FROM OLD.promised_on
       OR NEW.amount IS DISTINCT FROM OLD.amount
       OR NEW.conditional IS DISTINCT FROM OLD.conditional
       OR NEW.counter_account IS DISTINCT FROM OLD.counter_account
       OR NEW.journal_entry_id IS DISTINCT FROM OLD.journal_entry_id
       OR NEW.status IS DISTINCT FROM OLD.status
       OR NEW.created_by IS DISTINCT FROM OLD.created_by
       OR NEW.created_at IS DISTINCT FROM OLD.created_at) THEN
    RAISE EXCEPTION 'CONTRIBUTION_FROZEN: a booked shareholder contribution keeps its figures; correct the verifikat by storno'
      USING ERRCODE = 'check_violation';
  END IF;
  IF OLD.status = 'cancelled' AND NEW.status IS DISTINCT FROM OLD.status THEN
    RAISE EXCEPTION 'CONTRIBUTION_FROZEN: a cancelled shareholder contribution stays cancelled'
      USING ERRCODE = 'check_violation';
  END IF;
  RETURN NEW;
END;
$function$;
CREATE OR REPLACE FUNCTION public.signing_in_sandbox_teardown(p_company_id uuid)
 RETURNS boolean
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  SELECT current_setting('nonox.sandbox_cleanup', true) = 'true'
     AND current_user = (SELECT pg_catalog.pg_get_userbyid(p.proowner) FROM pg_catalog.pg_proc p
          WHERE p.oid = 'public.cleanup_sandbox_user(uuid)'::pg_catalog.regprocedure)
     AND coalesce((SELECT pg_catalog.bool_and(cs.is_sandbox IS TRUE) FROM public.company_settings cs
          WHERE cs.company_id = p_company_id), false)
$function$;
CREATE OR REPLACE FUNCTION public.signing_private_consistency()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM public.signing_request_signers s
                  WHERE s.id = NEW.signer_id AND s.company_id = NEW.company_id) THEN
    RAISE EXCEPTION 'SIGNING_SIGNER_COMPANY_MISMATCH: private signer data belongs to its signer''s company'
      USING ERRCODE = 'check_violation';
  END IF;
  IF NEW.signature_xml IS NOT NULL
     AND current_setting('nonox.recording_signature', true) IS DISTINCT FROM NEW.signer_id::text THEN
    RAISE EXCEPTION 'SIGNING_SIGNATURE_RPC_ONLY: a signature is recorded through record_signing_signature'
      USING ERRCODE = 'restrict_violation';
  END IF;
  RETURN NEW;
END;
$function$;
CREATE OR REPLACE FUNCTION public.signing_request_signers_guard()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
BEGIN
  IF TG_OP = 'DELETE' THEN
    IF current_setting('nonox.sandbox_cleanup', true) = 'true'
       AND public.signing_in_sandbox_teardown(OLD.company_id) THEN
      RETURN OLD;
    END IF;
    IF OLD.status = 'signed' THEN
      RAISE EXCEPTION 'SIGNING_SIGNER_DELETE_BLOCKED: a signature is evidence and is never deleted'
        USING ERRCODE = 'restrict_violation';
    END IF;
    RETURN OLD;
  END IF;

  IF NEW.id IS DISTINCT FROM OLD.id
     OR NEW.company_id IS DISTINCT FROM OLD.company_id
     OR NEW.signing_request_id IS DISTINCT FROM OLD.signing_request_id
     OR NEW.position IS DISTINCT FROM OLD.position
     OR NEW.name IS DISTINCT FROM OLD.name
     OR NEW.role_label IS DISTINCT FROM OLD.role_label
     OR NEW.user_id IS DISTINCT FROM OLD.user_id
     OR NEW.lock_kind IS DISTINCT FROM OLD.lock_kind
     OR NEW.annual_report_signature_id IS DISTINCT FROM OLD.annual_report_signature_id
     OR NEW.created_at IS DISTINCT FROM OLD.created_at THEN
    RAISE EXCEPTION 'SIGNING_SIGNER_FROZEN: who a signer is never changes'
      USING ERRCODE = 'restrict_violation';
  END IF;

  -- Signed or declined: the whole row is frozen.
  IF OLD.status IN ('signed', 'declined') AND to_jsonb(NEW) IS DISTINCT FROM to_jsonb(OLD) THEN
    RAISE EXCEPTION 'SIGNING_SIGNER_FINAL: a signed or declined signer never changes'
      USING ERRCODE = 'restrict_violation';
  END IF;

  -- Only record_signing_signature makes a signature (it sets the flag below).
  IF NEW.status = 'signed' AND OLD.status <> 'signed'
     AND current_setting('nonox.recording_signature', true) IS DISTINCT FROM NEW.id::text THEN
    RAISE EXCEPTION 'SIGNING_SIGNATURE_RPC_ONLY: a signature is recorded through record_signing_signature'
      USING ERRCODE = 'restrict_violation';
  END IF;
  RETURN NEW;
END;
$function$;
CREATE OR REPLACE FUNCTION public.signing_requests_guard()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
BEGIN
  IF TG_OP = 'DELETE' THEN
    -- The flag is read here too, not only in the helper: the teardown
    -- coverage test (sandbox-teardown-coverage.pg.test.ts) reads each guard's
    -- own body for it.
    IF current_setting('nonox.sandbox_cleanup', true) = 'true'
       AND public.signing_in_sandbox_teardown(OLD.company_id) THEN
      RETURN OLD;
    END IF;
    IF EXISTS (SELECT 1 FROM public.signing_request_signers s
                WHERE s.signing_request_id = OLD.id AND s.status = 'signed') THEN
      RAISE EXCEPTION 'SIGNING_REQUEST_DELETE_BLOCKED: a request someone signed is evidence and is never deleted'
        USING ERRCODE = 'restrict_violation';
    END IF;
    RETURN OLD;
  END IF;

  -- What the request is never changes.
  IF NEW.id IS DISTINCT FROM OLD.id
     OR NEW.company_id IS DISTINCT FROM OLD.company_id
     OR NEW.created_by IS DISTINCT FROM OLD.created_by
     OR NEW.created_via IS DISTINCT FROM OLD.created_via
     OR NEW.document_id IS DISTINCT FROM OLD.document_id
     OR NEW.document_sha256 IS DISTINCT FROM OLD.document_sha256
     OR NEW.title IS DISTINCT FROM OLD.title
     OR NEW.message IS DISTINCT FROM OLD.message
     OR NEW.annual_report_version_id IS DISTINCT FROM OLD.annual_report_version_id
     OR NEW.expires_at IS DISTINCT FROM OLD.expires_at
     OR NEW.created_at IS DISTINCT FROM OLD.created_at THEN
    RAISE EXCEPTION 'SIGNING_REQUEST_FROZEN: the document, hash, text and expiry of a signing request never change'
      USING ERRCODE = 'restrict_violation';
  END IF;

  IF OLD.status = 'open' THEN
    RETURN NEW;
  END IF;

  -- A closed request takes one more change: the sealed copies, once.
  IF NEW.status IS DISTINCT FROM OLD.status
     OR NEW.completed_at IS DISTINCT FROM OLD.completed_at
     OR NEW.declined_at IS DISTINCT FROM OLD.declined_at
     OR NEW.cancelled_at IS DISTINCT FROM OLD.cancelled_at
     OR (OLD.signed_document_id IS NOT NULL AND NEW.signed_document_id IS DISTINCT FROM OLD.signed_document_id)
     OR (OLD.evidence_document_id IS NOT NULL AND NEW.evidence_document_id IS DISTINCT FROM OLD.evidence_document_id) THEN
    RAISE EXCEPTION 'SIGNING_REQUEST_CLOSED: a closed signing request only takes its sealed copies, once'
      USING ERRCODE = 'restrict_violation';
  END IF;
  RETURN NEW;
END;
$function$;
CREATE OR REPLACE FUNCTION public.signing_signer_audit()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_withheld constant text[] := ARRAY['token_hash', 'bankid_session_id', 'poll_lease_until', 'updated_at'];
  v_old jsonb;
  v_new jsonb;
  v_row jsonb;
  v_user_id uuid;
BEGIN
  IF current_setting('nonox.sandbox_cleanup', true) = 'true' THEN
    IF TG_OP = 'DELETE' THEN
      RETURN OLD;
    END IF;
    RETURN NEW;
  END IF;
  IF TG_OP <> 'INSERT' THEN
    v_old := to_jsonb(OLD) - v_withheld;
  END IF;
  IF TG_OP <> 'DELETE' THEN
    v_new := to_jsonb(NEW) - v_withheld;
  END IF;
  IF TG_OP = 'UPDATE' AND v_old = v_new THEN
    RETURN NEW;
  END IF;
  v_row := coalesce(v_new, v_old);
  v_user_id := coalesce((v_row->>'user_id')::uuid, auth.uid());
  INSERT INTO public.audit_log (user_id, company_id, action, table_name, record_id, actor_id, old_state, new_state, description, actor_type, actor_label)
  VALUES (
    v_user_id, (v_row->>'company_id')::uuid, TG_OP, TG_TABLE_NAME, (v_row->>'id')::uuid, v_user_id, v_old, v_new,
    CASE TG_OP WHEN 'INSERT' THEN 'Created ' WHEN 'UPDATE' THEN 'Updated ' ELSE 'Deleted ' END || TG_TABLE_NAME || ' record',
    coalesce(nullif(current_setting('nonox.actor_type', true), ''), 'user'),
    nullif(current_setting('nonox.actor_label', true), '')
  );
  IF TG_OP = 'DELETE' THEN
    RETURN OLD;
  END IF;
  RETURN NEW;
END;
$function$;
CREATE OR REPLACE FUNCTION public.signing_signer_private_guard()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
BEGIN
  IF TG_OP = 'DELETE' THEN
    IF current_setting('nonox.sandbox_cleanup', true) = 'true'
       AND public.signing_in_sandbox_teardown(OLD.company_id) THEN
      RETURN OLD;
    END IF;
    IF OLD.signature_xml IS NOT NULL THEN
      RAISE EXCEPTION 'SIGNING_SIGNATURE_DELETE_BLOCKED: a signature is evidence and is never deleted'
        USING ERRCODE = 'restrict_violation';
    END IF;
    RETURN OLD;
  END IF;

  IF NEW.signer_id IS DISTINCT FROM OLD.signer_id OR NEW.company_id IS DISTINCT FROM OLD.company_id THEN
    RAISE EXCEPTION 'SIGNING_SIGNER_FROZEN: private signer data stays with its signer'
      USING ERRCODE = 'restrict_violation';
  END IF;
  IF OLD.signature_xml IS NOT NULL AND to_jsonb(NEW) IS DISTINCT FROM to_jsonb(OLD) THEN
    RAISE EXCEPTION 'SIGNING_SIGNER_FINAL: a recorded signature never changes'
      USING ERRCODE = 'restrict_violation';
  END IF;
  IF NEW.signature_xml IS NOT NULL
     AND current_setting('nonox.recording_signature', true) IS DISTINCT FROM NEW.signer_id::text THEN
    RAISE EXCEPTION 'SIGNING_SIGNATURE_RPC_ONLY: a signature is recorded through record_signing_signature'
      USING ERRCODE = 'restrict_violation';
  END IF;
  RETURN NEW;
END;
$function$;
CREATE OR REPLACE FUNCTION public.split_asset_at_k3_transition(p_company_id uuid, p_asset_id uuid, p_components jsonb)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_transition public.k3_transitions;
  v_period_start date;
  v_period_closed boolean;
  v_period_locked_at timestamptz;
  v_company_lock_date date;
  v_asset public.assets;
  v_split public.asset_transition_splits;
  v_plain_posted numeric;
  v_carried numeric;
  v_cost_sum numeric;
  v_opening_sum numeric;
  v_jwt_role text := coalesce(
    nullif(current_setting('request.jwt.claims', true), '')::jsonb ->> 'role',
    ''
  );
BEGIN
  IF v_jwt_role IN ('anon', 'authenticated')
     AND (
       NOT public.caller_is_company_member(p_company_id)
       OR NOT public.current_user_can_write()
     ) THEN
    RAISE EXCEPTION 'unauthorized K3 transition split for company %', p_company_id
      USING ERRCODE = '42501';
  END IF;

  IF p_components IS NULL OR jsonb_typeof(p_components) <> 'array' THEN
    RAISE EXCEPTION 'Components must be an array' USING ERRCODE = '22023';
  END IF;

  IF EXISTS (
    SELECT 1
      FROM jsonb_array_elements(p_components) AS e(v)
     WHERE jsonb_typeof(e.v) <> 'object'
        OR length(btrim(coalesce(e.v ->> 'name', ''))) = 0
        OR length(e.v ->> 'name') > 200
        OR jsonb_typeof(e.v -> 'cost') <> 'number'
        OR jsonb_typeof(e.v -> 'salvage_value') <> 'number'
        OR jsonb_typeof(e.v -> 'opening_accumulated_depreciation') <> 'number'
        OR coalesce(jsonb_typeof(e.v -> 'useful_life_months'), 'null') NOT IN ('number', 'null')
  ) THEN
    RAISE EXCEPTION 'Invalid component' USING ERRCODE = '22023';
  END IF;

  SELECT * INTO v_transition
    FROM public.k3_transitions t
   WHERE t.company_id = p_company_id
   FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'K3_TRANSITION_NOT_STARTED' USING ERRCODE = 'PT409';
  END IF;
  IF public.k3_transition_is_committed(v_transition.journal_entry_id, v_transition.committed_at) THEN
    RAISE EXCEPTION 'K3_TRANSITION_COMMITTED' USING ERRCODE = 'PT409';
  END IF;

  SELECT fp.period_start, fp.is_closed, fp.locked_at
    INTO v_period_start, v_period_closed, v_period_locked_at
    FROM public.fiscal_periods fp
   WHERE fp.id = v_transition.fiscal_period_id;
  IF v_period_closed OR v_period_locked_at IS NOT NULL THEN
    RAISE EXCEPTION 'Cannot split at the K3 transition in a locked or closed fiscal period'
      USING ERRCODE = '23514';
  END IF;
  SELECT cs.bookkeeping_locked_through INTO v_company_lock_date
    FROM public.company_settings cs WHERE cs.company_id = p_company_id;
  IF v_company_lock_date IS NOT NULL AND v_period_start <= v_company_lock_date THEN
    RAISE EXCEPTION 'Bookkeeping is locked through %', v_company_lock_date USING ERRCODE = '23514';
  END IF;

  SELECT * INTO v_asset
    FROM public.assets a
   WHERE a.id = p_asset_id AND a.company_id = p_company_id
   FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Asset not found: %', p_asset_id USING ERRCODE = 'P0002';
  END IF;
  IF v_asset.disposed_at IS NOT NULL THEN
    RAISE EXCEPTION 'ASSET_DISPOSED' USING ERRCODE = 'PT409';
  END IF;
  -- 17.4 is about materiella anläggningstillgångar, and mark is never
  -- depreciated; an asset acquired in a K3 year is split the ordinary way.
  IF v_asset.category IN ('immaterial', 'land') THEN
    RAISE EXCEPTION 'ASSET_NOT_SPLITTABLE' USING ERRCODE = 'PT409';
  END IF;
  IF v_asset.acquisition_date >= v_period_start THEN
    RAISE EXCEPTION 'ASSET_ACQUIRED_UNDER_K3' USING ERRCODE = 'PT409';
  END IF;
  -- The split is at the transition date: nothing may be posted on the asset
  -- from that day on.
  IF EXISTS (
    SELECT 1
      FROM public.depreciation_schedules ds
      JOIN public.fiscal_periods fp ON fp.id = ds.fiscal_period_id
     WHERE ds.asset_id = p_asset_id
       AND ds.journal_entry_id IS NOT NULL
       AND fp.period_end >= v_period_start
  ) THEN
    RAISE EXCEPTION 'LATER_DEPRECIATION_POSTED' USING ERRCODE = 'PT409';
  END IF;
  IF public.asset_net_impairment(p_asset_id, NULL) <> 0 THEN
    RAISE EXCEPTION 'ASSET_IMPAIRED' USING ERRCODE = 'PT409';
  END IF;

  SELECT * INTO v_split
    FROM public.asset_transition_splits s
   WHERE s.asset_id = p_asset_id
   FOR UPDATE;

  IF FOUND THEN
    -- Re-split or undo: only while nothing has reached the books per
    -- component and the components are still the split's own.
    IF EXISTS (
      SELECT 1
        FROM public.asset_components c
       WHERE c.asset_id = p_asset_id
         AND (
           c.derecognised_at IS NOT NULL
           OR c.acquisition_date >= v_split.split_date
           OR public.asset_component_has_posted_depreciation(c.id)
         )
    ) THEN
      RAISE EXCEPTION 'TRANSITION_SPLIT_IN_USE' USING ERRCODE = 'PT409';
    END IF;
    PERFORM set_config('nonox.asset_component_split', 'on', true);
    DELETE FROM public.asset_components c WHERE c.asset_id = p_asset_id;
    PERFORM set_config('nonox.asset_component_split', 'off', true);
    PERFORM set_config('nonox.asset_components_sync', 'on', true);
    UPDATE public.assets a
       SET acquisition_cost = v_split.original_cost,
           salvage_value = v_split.original_salvage,
           opening_accumulated_depreciation = v_split.original_opening,
           opening_depreciation_date = v_split.original_opening_date
     WHERE a.id = p_asset_id;
    PERFORM set_config('nonox.asset_components_sync', 'off', true);
    DELETE FROM public.asset_transition_splits s WHERE s.asset_id = p_asset_id;
    SELECT * INTO v_asset FROM public.assets a WHERE a.id = p_asset_id;
  ELSIF EXISTS (SELECT 1 FROM public.asset_components c WHERE c.asset_id = p_asset_id) THEN
    RAISE EXCEPTION 'ASSET_HAS_COMPONENTS' USING ERRCODE = 'PT409';
  END IF;

  IF jsonb_array_length(p_components) = 0 THEN
    RETURN;
  END IF;

  SELECT coalesce(sum(ds.planned_depreciation), 0)
    INTO v_plain_posted
    FROM public.depreciation_schedules ds
   WHERE ds.asset_id = p_asset_id
     AND ds.journal_entry_id IS NOT NULL;
  v_carried := round(coalesce(v_asset.opening_accumulated_depreciation, 0) + v_plain_posted, 2);

  SELECT coalesce(sum((e.v ->> 'cost')::numeric), 0),
         coalesce(sum((e.v ->> 'opening_accumulated_depreciation')::numeric), 0)
    INTO v_cost_sum, v_opening_sum
    FROM jsonb_array_elements(p_components) AS e(v);

  -- The service computes the split from the same figures: a mismatch means
  -- the asset changed under it.
  IF abs(v_cost_sum - v_asset.acquisition_cost) > 0.005 OR abs(v_opening_sum - v_carried) > 0.005 THEN
    RAISE EXCEPTION 'ASSET_COMPONENTS_CHANGED' USING ERRCODE = 'PT409',
      DETAIL = format('cost %s of %s, opening %s of %s', v_cost_sum, v_asset.acquisition_cost, v_opening_sum, v_carried);
  END IF;

  INSERT INTO public.asset_transition_splits (
    asset_id, company_id, transition_id, split_date, carried_accumulated,
    original_cost, original_salvage, original_opening, original_opening_date
  ) VALUES (
    p_asset_id, p_company_id, v_transition.id, v_period_start, v_carried,
    v_asset.acquisition_cost, v_asset.salvage_value,
    coalesce(v_asset.opening_accumulated_depreciation, 0), v_asset.opening_depreciation_date
  );

  PERFORM set_config('nonox.asset_component_split', 'on', true);
  INSERT INTO public.asset_components (
    user_id, company_id, asset_id, name, cost, useful_life_months, salvage_value,
    acquisition_date, depreciation_start_date, opening_accumulated_depreciation,
    opening_depreciation_date, sort_order
  )
  SELECT coalesce(auth.uid(), v_asset.user_id), p_company_id, p_asset_id, btrim(e.v ->> 'name'),
         (e.v ->> 'cost')::numeric,
         (e.v ->> 'useful_life_months')::integer,
         (e.v ->> 'salvage_value')::numeric,
         v_asset.acquisition_date,
         v_asset.depreciation_start_date,
         (e.v ->> 'opening_accumulated_depreciation')::numeric,
         CASE WHEN (e.v ->> 'opening_accumulated_depreciation')::numeric > 0 THEN v_period_start - 1 END,
         (e.ord - 1)::integer
    FROM jsonb_array_elements(p_components) WITH ORDINALITY AS e(v, ord);
  PERFORM set_config('nonox.asset_component_split', 'off', true);
END;
$function$;
CREATE OR REPLACE FUNCTION public.stage_company_suggestion(p_company_id uuid, p_user_id uuid, p_suggestion_key text, p_detector text, p_rank integer, p_operation_type text, p_title text, p_params jsonb, p_preview_data jsonb, p_risk_level text, p_title_i18n jsonb DEFAULT NULL::jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_row public.company_suggestions;
  v_op_status text;
  v_op_id uuid;
BEGIN
  -- Serialise stagers of one key: two events at once (two employees saved
  -- together) must not both find the key free.
  PERFORM pg_advisory_xact_lock(hashtextextended('company-suggestion:' || p_company_id::text || ':' || p_suggestion_key, 0));

  SELECT * INTO v_row
    FROM public.company_suggestions
   WHERE company_id = p_company_id AND suggestion_key = p_suggestion_key
   FOR UPDATE;

  IF v_row.id IS NOT NULL THEN
    IF v_row.state = 'declined' THEN
      RETURN jsonb_build_object('staged', false, 'reason', 'declined', 'suggestion_id', v_row.id);
    END IF;
    IF v_row.state = 'snoozed' AND v_row.snoozed_until > now() THEN
      RETURN jsonb_build_object('staged', false, 'reason', 'snoozed', 'suggestion_id', v_row.id,
                                'snoozed_until', v_row.snoozed_until);
    END IF;
    IF v_row.state = 'open' AND v_row.pending_operation_id IS NOT NULL THEN
      SELECT status INTO v_op_status FROM public.pending_operations WHERE id = v_row.pending_operation_id;
      IF v_op_status IN ('pending', 'committing') THEN
        RETURN jsonb_build_object('staged', false, 'reason', 'open', 'suggestion_id', v_row.id,
                                  'pending_operation_id', v_row.pending_operation_id);
      END IF;
    END IF;
  END IF;

  INSERT INTO public.pending_operations (
    company_id, user_id, operation_type, title, title_i18n, params, preview_data, actor_type, actor_label, risk_level
  )
  VALUES (
    p_company_id, p_user_id, p_operation_type, p_title, p_title_i18n,
    coalesce(p_params, '{}'::jsonb) || jsonb_build_object('suggestion_key', p_suggestion_key),
    coalesce(p_preview_data, '{}'::jsonb),
    'system', 'NoNox', p_risk_level
  )
  RETURNING id INTO v_op_id;

  INSERT INTO public.company_suggestions (company_id, suggestion_key, detector, state, rank, pending_operation_id)
  VALUES (p_company_id, p_suggestion_key, p_detector, 'open', coalesce(p_rank, 0), v_op_id)
  ON CONFLICT (company_id, suggestion_key) DO UPDATE
     SET detector = EXCLUDED.detector,
         state = 'open',
         rank = EXCLUDED.rank,
         pending_operation_id = EXCLUDED.pending_operation_id,
         snoozed_until = NULL,
         decided_at = NULL
  RETURNING * INTO v_row;

  RETURN jsonb_build_object('staged', true, 'suggestion_id', v_row.id, 'pending_operation_id', v_op_id);
END;
$function$;
CREATE OR REPLACE FUNCTION public.suggestion_log_append_only()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO 'public'
AS $function$
BEGIN
  -- A row leaves only with what it describes: the foreign-key cascade from its
  -- company, bank line, inbox item or document runs at trigger depth > 1.
  -- nonox.allow_delete is the operator and sandbox-teardown override used
  -- across the schema. UPDATE has no exception: a decision is recorded once.
  IF TG_OP = 'DELETE'
     AND (pg_trigger_depth() > 1 OR current_setting('nonox.allow_delete', true) = 'true') THEN
    RETURN OLD;
  END IF;

  RAISE EXCEPTION 'suggestion_log is append-only: % is not allowed', TG_OP;
END;
$function$;
CREATE OR REPLACE FUNCTION public.supplier_invoice_operation_unfit(p_params jsonb, p_preview jsonb)
 RETURNS text
 LANGUAGE plpgsql
 IMMUTABLE
 SET search_path TO 'public'
AS $function$
DECLARE
  v_items jsonb;
  v_item jsonb;
  -- What nonox_create_supplier_invoice_from_inbox stages today.
  known_params constant text[] := ARRAY[
    'inbox_item_id', 'supplier_id', 'document_id', 'supplier_invoice_number', 'invoice_date', 'due_date', 'currency',
    'exchange_rate', 'vat_treatment', 'payment_reference', 'subtotal', 'vat_amount', 'total', 'notes', 'items',
    'default_dimensions', 'mode'
  ];
  known_item_fields constant text[] := ARRAY[
    'line_number', 'description', 'quantity', 'unit', 'unit_price', 'line_total', 'account_number', 'vat_rate',
    'vat_amount', 'apply_slp', 'dimensions'
  ];
BEGIN
  IF p_params IS NULL OR jsonb_typeof(p_params) IS DISTINCT FROM 'object' THEN
    RETURN 'pattern_unreadable';
  END IF;
  IF p_params->>'mode' = 'register_booked' THEN
    RETURN 'register_booked';
  END IF;
  IF EXISTS (SELECT 1 FROM jsonb_object_keys(p_params) AS k WHERE NOT (k = ANY (known_params))) THEN
    RETURN 'unsupported_params';
  END IF;
  v_items := CASE WHEN jsonb_typeof(p_params->'items') = 'array' THEN p_params->'items' ELSE '[]'::jsonb END;
  FOR v_item IN SELECT * FROM jsonb_array_elements(v_items) LOOP
    IF jsonb_typeof(v_item) IS DISTINCT FROM 'object' THEN
      RETURN 'pattern_unreadable';
    END IF;
    IF EXISTS (SELECT 1 FROM jsonb_object_keys(v_item) AS k WHERE NOT (k = ANY (known_item_fields))) THEN
      RETURN 'unsupported_params';
    END IF;
  END LOOP;

  IF coalesce(p_params->>'currency', 'SEK') <> 'SEK'
     OR coalesce(jsonb_typeof(p_params->'exchange_rate'), 'null') <> 'null' THEN
    RETURN 'foreign_currency';
  END IF;
  IF (coalesce(jsonb_typeof(p_params->'default_dimensions'), 'null') <> 'null' AND p_params->'default_dimensions' <> '{}'::jsonb)
     OR EXISTS (SELECT 1 FROM jsonb_array_elements(v_items) AS i
                 WHERE coalesce(jsonb_typeof(i->'dimensions'), 'null') <> 'null' AND i->'dimensions' <> '{}'::jsonb) THEN
    RETURN 'dimensions';
  END IF;
  IF EXISTS (SELECT 1 FROM jsonb_array_elements(v_items) AS i WHERE i->'apply_slp' = 'true'::jsonb) THEN
    RETURN 'special_payroll_tax';
  END IF;
  IF (jsonb_typeof(p_params->'total') = 'number' AND (p_params->>'total')::numeric <= 0)
     OR (jsonb_typeof(p_params->'subtotal') = 'number' AND (p_params->>'subtotal')::numeric < 0) THEN
    RETURN 'credit_note';
  END IF;
  IF EXISTS (SELECT 1 FROM jsonb_array_elements(v_items) AS i
              WHERE jsonb_typeof(i->'line_total') = 'number' AND (i->>'line_total')::numeric < 0) THEN
    RETURN 'negative_line';
  END IF;
  IF coalesce(p_preview ?| ARRAY['invoice_account', 'supplier_payment_details_fill'], false) THEN
    RETURN 'payment_details';
  END IF;
  IF coalesce(p_preview ? 'payment_reference_reused', false) THEN
    RETURN 'payment_reference_reused';
  END IF;
  IF coalesce(p_preview ? 'filed_vat_periods', false) THEN
    RETURN 'filed_vat_period';
  END IF;
  IF coalesce(p_preview ? 'compliance_warning', false) THEN
    RETURN 'payment_details';
  END IF;
  IF coalesce(p_preview ?| ARRAY['warning', 'payable_recomputed', 'line_amounts_interpreted_as', 'foreign_vat_in_cost', 'exchange_rate_hint'], false) THEN
    RETURN 'preview_warning';
  END IF;
  IF coalesce(p_params->>'document_id', '') !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' THEN
    RETURN 'underlag_missing';
  END IF;
  RETURN NULL;
END;
$function$;
CREATE OR REPLACE FUNCTION public.support_remove_undone_sie_import(p_company_id uuid, p_import_id uuid, p_reason text, p_actor_label text, p_dry_run boolean DEFAULT true)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_dry_run        boolean := coalesce(p_dry_run, true);
  v_reason         text := btrim(coalesce(p_reason, ''));
  v_actor          text := btrim(coalesce(p_actor_label, ''));
  v_actor_label    text;
  v_today          text := to_char(public.stockholm_today(), 'YYYY-MM-DD');
  v_import         public.sie_imports%ROWTYPE;
  v_period         public.fiscal_periods%ROWTYPE;
  v_reset          jsonb;
  v_refused        text;
  v_tolerated      jsonb;
  v_originals      uuid[];
  v_stornos        uuid[];
  v_removed        uuid[];
  v_lines          uuid[];
  v_line_count     integer;
  v_rattelse_rows  integer;
  v_fk             record;
  v_count          bigint;
  v_refs           jsonb := '[]'::jsonb;
  v_balance_before jsonb;
  v_balance_after  jsonb;
  v_series         text;
  v_plan           jsonb;
  v_plans          jsonb := '[]'::jsonb;
  v_removed_ranges jsonb;
  v_last_before    integer;
  v_last_after     integer;
  v_remaining      integer;
  v_batch          uuid;
  v_batch_count    integer;
  v_why            text;
  v_rep_id         uuid;
  v_rep_filename   text;
  v_rep_kind       text;
  v_rep_state      text;
  v_rep_period     uuid;
  v_from           jsonb;
  v_to             jsonb;
  v_renumbered     integer;
  v_offset         integer;
  v_gaps           jsonb;
  v_text           text;
  v_receipt        jsonb;
BEGIN
  IF p_company_id IS NULL OR p_import_id IS NULL
     OR char_length(v_reason) < 10 OR char_length(v_reason) > 1000
     OR char_length(v_actor) < 2 OR char_length(v_actor) > 120 THEN
    RAISE EXCEPTION 'SIE_REMOVAL_INVALID_INPUT: a company, an import, a reason of 10 to 1000 characters and the support actor (2 to 120 characters) are required'
      USING ERRCODE = '22023', HINT = 'invalid_input';
  END IF;
  v_actor_label := 'Support: ' || v_actor;

  -- The lock every SIE job RPC takes first: no import, undo or repair of
  -- this company can run beside this call.
  PERFORM pg_advisory_xact_lock(hashtextextended('sie-company:' || p_company_id::text, 0));

  IF NOT EXISTS (SELECT 1 FROM public.companies c WHERE c.id = p_company_id) THEN
    RAISE EXCEPTION 'SIE_REMOVAL_NOT_FOUND: company % not found', p_company_id
      USING ERRCODE = 'P0002', HINT = 'company_not_found';
  END IF;
  IF EXISTS (SELECT 1 FROM public.companies c WHERE c.id = p_company_id AND c.archived_at IS NOT NULL)
     OR EXISTS (SELECT 1 FROM public.company_migration_resets m WHERE m.source_company_id = p_company_id) THEN
    RAISE EXCEPTION 'SIE_REMOVAL_COMPANY_ARCHIVED: the company is archived; its records are retained as they are'
      USING ERRCODE = '55000', HINT = 'company_archived';
  END IF;

  -- 1. Preconditions. Nothing below writes until all of them hold. ----------

  SELECT * INTO v_import
    FROM public.sie_imports
   WHERE id = p_import_id
     AND company_id = p_company_id
   FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'SIE_REMOVAL_NOT_FOUND: SIE import % not found for company %', p_import_id, p_company_id
      USING ERRCODE = 'P0002', HINT = 'import_not_found';
  END IF;
  IF v_import.job_kind IS DISTINCT FROM 'import' OR v_import.job_state IS DISTINCT FROM 'undone' THEN
    RAISE EXCEPTION 'SIE_REMOVAL_IMPORT_NOT_UNDONE: only an undone SIE import can be removed (job_state %)',
      coalesce(v_import.job_state, 'none')
      USING ERRCODE = '55000', HINT = 'import_not_undone';
  END IF;
  IF jsonb_typeof(v_import.job_result) = 'object' AND v_import.job_result ? 'support_removal' THEN
    RAISE EXCEPTION 'SIE_REMOVAL_ALREADY_REMOVED: the import was removed at %',
      v_import.job_result -> 'support_removal' ->> 'removed_at'
      USING ERRCODE = '55000', HINT = 'already_removed';
  END IF;
  IF EXISTS (
    SELECT 1 FROM public.sie_imports s
     WHERE s.company_id = p_company_id
       AND s.job_state IS NOT NULL
       AND s.job_state NOT IN ('completed', 'undone', 'failed')
  ) THEN
    RAISE EXCEPTION 'SIE_REMOVAL_IMPORT_RUNNING: an SIE job of the company has not finished'
      USING ERRCODE = '55000', HINT = 'import_running';
  END IF;

  SELECT * INTO v_period
    FROM public.fiscal_periods
   WHERE id = v_import.fiscal_period_id
     AND company_id = p_company_id
   FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'SIE_REMOVAL_NOT_FOUND: the import has no fiscal year of the company'
      USING ERRCODE = 'P0002', HINT = 'period_not_found';
  END IF;
  IF coalesce(v_period.is_closed, false) OR v_period.closed_at IS NOT NULL
     OR v_period.closing_entry_id IS NOT NULL OR coalesce(v_period.closed_externally, false) THEN
    RAISE EXCEPTION 'SIE_REMOVAL_PERIOD_CLOSED: the fiscal year "%" is closed', v_period.name
      USING ERRCODE = '55000', HINT = 'period_closed';
  END IF;
  IF v_period.import_hold IS NOT NULL THEN
    RAISE EXCEPTION 'SIE_REMOVAL_IMPORT_RUNNING: the fiscal year is held by an SIE job'
      USING ERRCODE = '55000', HINT = 'import_running';
  END IF;

  -- Filed or signed state that relies on the year's verifikat: the year
  -- reset's own checks (VAT lock or submit, AGI, ROT/RUT, annual report,
  -- bokslut). The blockers that describe this very situation, or that the
  -- removal cannot affect because the balances do not move, are tolerated
  -- and reported; any other blocker, including one added later, refuses.
  v_reset := public.fiscal_year_reset_snapshot(p_company_id, v_period.id);
  SELECT string_agg(DISTINCT b ->> 'code', ', ')
    INTO v_refused
    FROM jsonb_array_elements(CASE WHEN jsonb_typeof(v_reset -> 'blockers') = 'array'
                                   THEN v_reset -> 'blockers' ELSE '[]'::jsonb END) b
   WHERE coalesce(b ->> 'code', '') NOT IN (
     'period_locked', 'retained_import_history', 'sie_import_in_place',
     'company_lock_date', 'next_year_dependency', 'cross_year_reference');
  IF v_reset ->> 'ok' IS DISTINCT FROM 'true' OR v_refused IS NOT NULL THEN
    RAISE EXCEPTION 'SIE_REMOVAL_PERIOD_RELIED_UPON: the fiscal year has filed or closing state (%)',
      coalesce(v_refused, v_reset ->> 'code', 'unknown')
      USING ERRCODE = '55000', HINT = 'period_relied_upon';
  END IF;
  SELECT coalesce(jsonb_agg(b ORDER BY b ->> 'code'), '[]'::jsonb)
    INTO v_tolerated
    FROM jsonb_array_elements(CASE WHEN jsonb_typeof(v_reset -> 'blockers') = 'array'
                                   THEN v_reset -> 'blockers' ELSE '[]'::jsonb END) b;

  SELECT array_agg(j.id ORDER BY j.id)
    INTO v_originals
    FROM public.journal_entries j
   WHERE j.company_id = p_company_id
     AND j.import_batch_id = p_import_id;
  IF v_originals IS NULL THEN
    RAISE EXCEPTION 'SIE_REMOVAL_NOTHING_TO_REMOVE: the import has no verifikat'
      USING ERRCODE = '55000', HINT = 'nothing_to_remove';
  END IF;
  PERFORM 1 FROM public.journal_entries j WHERE j.id = ANY (v_originals) ORDER BY j.id FOR UPDATE;

  -- Every verifikat of the import is reversed, in the import's year, by a
  -- posted storno of its own that nothing has reversed or corrected.
  IF EXISTS (
    SELECT 1
      FROM public.journal_entries o
     WHERE o.id = ANY (v_originals)
       AND (o.status IS DISTINCT FROM 'reversed'
            OR o.fiscal_period_id IS DISTINCT FROM v_period.id
            OR NOT EXISTS (
              SELECT 1
                FROM public.journal_entries s
               WHERE s.id = o.reversed_by_id
                 AND s.company_id = p_company_id
                 AND s.reverses_id = o.id
                 AND s.source_type = 'storno'
                 AND s.status = 'posted'
                 AND s.fiscal_period_id = v_period.id
                 AND s.import_batch_id IS NULL
                 AND s.correction_of_id IS NULL
                 AND s.reversed_by_id IS NULL))
  ) THEN
    RAISE EXCEPTION 'SIE_REMOVAL_NOT_FULLY_REVERSED: every verifikat of the import must be reversed by its own posted storno in the same fiscal year'
      USING ERRCODE = '55000', HINT = 'not_fully_reversed';
  END IF;

  SELECT array_agg(o.reversed_by_id ORDER BY o.reversed_by_id)
    INTO v_stornos
    FROM public.journal_entries o
   WHERE o.id = ANY (v_originals);
  PERFORM 1 FROM public.journal_entries j WHERE j.id = ANY (v_stornos) ORDER BY j.id FOR UPDATE;
  v_removed := v_originals || v_stornos;

  SELECT array_agg(l.id), count(*)::integer
    INTO v_lines, v_line_count
    FROM public.journal_entry_lines l
   WHERE l.journal_entry_id = ANY (v_removed);

  -- The two sets cancel out on every account and dimension set, so no
  -- balance, report or opening balance of a later year moves.
  IF EXISTS (
    SELECT 1
      FROM public.journal_entry_lines l
     WHERE l.journal_entry_id = ANY (v_removed)
     GROUP BY l.account_number, coalesce(l.dimensions, '{}'::jsonb)
    HAVING round(coalesce(sum(l.debit_amount), 0) - coalesce(sum(l.credit_amount), 0), 2) <> 0
  ) THEN
    RAISE EXCEPTION 'SIE_REMOVAL_NOT_NET_ZERO: the import and its stornos do not cancel out on every account'
      USING ERRCODE = '55000', HINT = 'not_net_zero';
  END IF;

  -- No other record points at any of them, through any foreign key to
  -- journal_entries or journal_entry_lines, whatever its delete action: a
  -- document, bank row, voucher link, invoice, payment, register row or a
  -- verifikat outside the set. The lines themselves, the set's own storno
  -- links and the undone import's own opening balance pointer are expected.
  FOR v_fk IN
    SELECT c.conrelid::regclass AS tbl, c.confrelid::regclass AS target, a.attname::text AS col
      FROM pg_catalog.pg_constraint c
      CROSS JOIN LATERAL unnest(c.conkey, c.confkey) AS k(src, dst)
      JOIN pg_catalog.pg_attribute a ON a.attrelid = c.conrelid AND a.attnum = k.src
      JOIN pg_catalog.pg_attribute t ON t.attrelid = c.confrelid AND t.attnum = k.dst
     WHERE c.contype = 'f'
       AND c.confrelid IN ('public.journal_entries'::regclass, 'public.journal_entry_lines'::regclass)
       AND t.attname = 'id'
     ORDER BY c.conrelid::regclass::text, a.attname
  LOOP
    CONTINUE WHEN v_fk.tbl = 'public.journal_entry_lines'::regclass
              AND v_fk.target = 'public.journal_entries'::regclass;
    EXECUTE format(
      'SELECT count(*) FROM %s r WHERE r.%I = ANY ($1)%s',
      v_fk.tbl,
      v_fk.col,
      CASE
        WHEN v_fk.tbl = v_fk.target THEN ' AND NOT (r.id = ANY ($1))'
        WHEN v_fk.tbl = 'public.sie_imports'::regclass AND v_fk.col = 'opening_balance_entry_id'
          THEN ' AND r.id <> $2'
        ELSE ''
      END)
      INTO v_count
      USING CASE WHEN v_fk.target = 'public.journal_entries'::regclass THEN v_removed ELSE v_lines END,
            p_import_id;
    IF v_count > 0 THEN
      v_refs := v_refs || jsonb_build_array(jsonb_build_object(
        'table', v_fk.tbl::text, 'column', v_fk.col, 'rows', v_count));
    END IF;
  END LOOP;
  IF jsonb_array_length(v_refs) > 0 THEN
    RAISE EXCEPTION 'SIE_REMOVAL_ENTRIES_REFERENCED: other records point at the verifikat to remove: %',
      (SELECT string_agg(format('%s.%s (%s)', r ->> 'table', r ->> 'column', r ->> 'rows'), ', ')
         FROM jsonb_array_elements(v_refs) r)
      USING ERRCODE = '55000', HINT = 'entries_referenced', DETAIL = v_refs::text;
  END IF;

  -- The source system's correction history of the removed verifikat (no
  -- foreign key): kept, and counted in the receipt.
  SELECT count(*)::integer INTO v_rattelse_rows
    FROM public.journal_entry_rattelse_log r
   WHERE r.company_id = p_company_id
     AND r.journal_entry_id = ANY (v_removed);

  SELECT coalesce(jsonb_object_agg(b.account_number, b.net), '{}'::jsonb)
    INTO v_balance_before
    FROM (
      SELECT l.account_number,
             round(sum(coalesce(l.debit_amount, 0) - coalesce(l.credit_amount, 0)), 2) AS net
        FROM public.journal_entry_lines l
        JOIN public.journal_entries e ON e.id = l.journal_entry_id
       WHERE e.company_id = p_company_id
         AND e.fiscal_period_id = v_period.id
         AND e.status IN ('posted', 'reversed')
       GROUP BY l.account_number
      HAVING round(sum(coalesce(l.debit_amount, 0) - coalesce(l.credit_amount, 0)), 2) <> 0
    ) b;

  -- The plan per series: renumber the replacement to the old system's
  -- numbers, or explain the freed numbers as a gap.
  FOR v_series IN
    SELECT DISTINCT j.voucher_series FROM public.journal_entries j WHERE j.id = ANY (v_removed) ORDER BY 1
  LOOP
    v_last_before := NULL; v_last_after := NULL; v_batch := NULL; v_why := NULL;
    v_rep_id := NULL; v_rep_filename := NULL; v_from := NULL; v_to := NULL;
    v_renumbered := 0; v_gaps := '[]'::jsonb;

    SELECT vs.last_number INTO v_last_before
      FROM public.voucher_sequences vs
     WHERE vs.company_id = p_company_id
       AND vs.fiscal_period_id = v_period.id
       AND vs.voucher_series = v_series
     FOR UPDATE;

    SELECT coalesce(jsonb_agg(jsonb_build_object('from', r.lo, 'to', r.hi) ORDER BY r.lo), '[]'::jsonb)
      INTO v_removed_ranges
      FROM (
        SELECT min(x.n) AS lo, max(x.n) AS hi
          FROM (
            SELECT j.voucher_number AS n,
                   j.voucher_number - row_number() OVER (ORDER BY j.voucher_number) AS grp
              FROM public.journal_entries j
             WHERE j.id = ANY (v_removed)
               AND j.voucher_series = v_series
          ) x
         GROUP BY x.grp
      ) r;

    -- What stays in the series once the set is gone.
    SELECT count(*)::integer,
           count(DISTINCT j.import_batch_id)::integer
             + CASE WHEN bool_or(j.import_batch_id IS NULL) THEN 1 ELSE 0 END,
           min(j.import_batch_id::text)::uuid
      INTO v_remaining, v_batch_count, v_batch
      FROM public.journal_entries j
     WHERE j.company_id = p_company_id
       AND j.fiscal_period_id = v_period.id
       AND j.voucher_series = v_series
       AND j.status <> 'draft'
       AND NOT (j.id = ANY (v_removed));

    IF v_remaining > 0 THEN
      IF v_batch_count <> 1 OR v_batch IS NULL THEN
        v_why := 'other_verifikat_in_series';
      ELSE
        SELECT s.id, s.filename, s.job_kind, s.job_state, s.fiscal_period_id
          INTO v_rep_id, v_rep_filename, v_rep_kind, v_rep_state, v_rep_period
          FROM public.sie_imports s
         WHERE s.id = v_batch
           AND s.company_id = p_company_id;
        IF v_rep_id IS NULL OR v_rep_kind IS DISTINCT FROM 'import'
           OR v_rep_state IS DISTINCT FROM 'completed' OR v_rep_period IS DISTINCT FROM v_period.id THEN
          v_why := 'replacement_is_not_a_completed_import_of_the_year';
        ELSIF EXISTS (
          SELECT 1 FROM public.journal_entries j
           WHERE j.company_id = p_company_id AND j.fiscal_period_id = v_period.id
             AND j.voucher_series = v_series AND j.import_batch_id = v_batch AND j.status <> 'draft'
             AND (j.status <> 'posted' OR j.source_voucher_number IS NULL OR j.source_voucher_number <= 0)
        ) THEN
          v_why := 'replacement_lacks_source_numbers';
        ELSIF EXISTS (
          SELECT 1 FROM public.journal_entries j
           WHERE j.company_id = p_company_id AND j.fiscal_period_id = v_period.id
             AND j.voucher_series = v_series AND j.import_batch_id = v_batch AND j.status <> 'draft'
           GROUP BY j.source_voucher_number
          HAVING count(*) > 1
        ) THEN
          v_why := 'replacement_source_numbers_repeat';
        ELSIF (
          SELECT count(*) FROM (
            SELECT DISTINCT j.source_voucher_series FROM public.journal_entries j
             WHERE j.company_id = p_company_id AND j.fiscal_period_id = v_period.id
               AND j.voucher_series = v_series AND j.import_batch_id = v_batch AND j.status <> 'draft'
          ) d
        ) <> 1 THEN
          v_why := 'replacement_spans_several_source_series';
        END IF;
      END IF;
    END IF;
    IF v_why IS NULL AND EXISTS (
      SELECT 1 FROM public.voucher_gap_explanations g
       WHERE g.company_id = p_company_id
         AND g.fiscal_period_id = v_period.id
         AND g.voucher_series = v_series
    ) THEN
      v_why := 'series_has_gap_explanations';
    END IF;

    IF v_why IS NULL THEN
      -- Renumber: each verifikat of the replacement takes its old-system
      -- number; the counter continues after the highest kept number; a gap
      -- in the old system's own series gets an explanation.
      IF v_remaining > 0 THEN
        SELECT jsonb_build_object('from', min(j.voucher_number), 'to', max(j.voucher_number)),
               jsonb_build_object('from', min(j.source_voucher_number), 'to', max(j.source_voucher_number)),
               (count(*) FILTER (WHERE j.voucher_number <> j.source_voucher_number))::integer,
               max(j.source_voucher_number)
          INTO v_from, v_to, v_renumbered, v_last_after
          FROM public.journal_entries j
         WHERE j.company_id = p_company_id AND j.fiscal_period_id = v_period.id
           AND j.voucher_series = v_series AND j.import_batch_id = v_batch AND j.status <> 'draft';
        SELECT coalesce(jsonb_agg(jsonb_build_object('gap_start', x.n + 1, 'gap_end', x.nxt - 1) ORDER BY x.n), '[]'::jsonb)
          INTO v_gaps
          FROM (
            SELECT u.n, lead(u.n) OVER (ORDER BY u.n) AS nxt
              FROM (
                SELECT 0 AS n
                UNION ALL
                SELECT j.source_voucher_number
                  FROM public.journal_entries j
                 WHERE j.company_id = p_company_id AND j.fiscal_period_id = v_period.id
                   AND j.voucher_series = v_series AND j.import_batch_id = v_batch AND j.status <> 'draft'
              ) u
          ) x
         WHERE x.nxt > x.n + 1;
      ELSE
        -- Nothing else in the series: it starts over.
        v_last_after := 0;
        v_batch := NULL;
      END IF;
    ELSE
      -- Explain the freed numbers: every gap the removal leaves (between the
      -- kept numbers, from 1, and up to the counter) that holds one of them.
      v_last_after := v_last_before;
      v_batch := NULL;
      WITH kept AS (
        SELECT j.voucher_number AS n
          FROM public.journal_entries j
         WHERE j.company_id = p_company_id AND j.fiscal_period_id = v_period.id
           AND j.voucher_series = v_series AND j.status <> 'draft'
           AND NOT (j.id = ANY (v_removed))
      ), bounds AS (
        SELECT u.n, lead(u.n) OVER (ORDER BY u.n) AS nxt
          FROM (SELECT 0 AS n UNION ALL SELECT kept.n FROM kept) u
      ), gaps AS (
        SELECT b.n + 1 AS gap_start, b.nxt - 1 AS gap_end FROM bounds b WHERE b.nxt > b.n + 1
        UNION ALL
        SELECT max(u.n) + 1, coalesce(v_last_before, 0)
          FROM (SELECT 0 AS n UNION ALL SELECT kept.n FROM kept) u
        HAVING coalesce(v_last_before, 0) > max(u.n)
      )
      SELECT coalesce(jsonb_agg(jsonb_build_object('gap_start', g.gap_start, 'gap_end', g.gap_end) ORDER BY g.gap_start), '[]'::jsonb)
        INTO v_gaps
        FROM gaps g
       WHERE EXISTS (
         SELECT 1 FROM public.journal_entries r
          WHERE r.id = ANY (v_removed)
            AND r.voucher_series = v_series
            AND r.voucher_number BETWEEN g.gap_start AND g.gap_end);
    END IF;

    v_plans := v_plans || jsonb_build_array(jsonb_build_object(
      'series', v_series,
      'mode', CASE WHEN v_why IS NULL THEN 'renumber' ELSE 'gap_explanations' END,
      'not_renumbered_because', v_why,
      'removed_numbers', v_removed_ranges,
      'replacement_import_id', v_batch,
      'replacement_filename', CASE WHEN v_batch IS NOT NULL THEN v_rep_filename END,
      'renumbered', v_renumbered,
      'renumbered_from', v_from,
      'renumbered_to', v_to,
      'last_number_before', v_last_before,
      'last_number_after', v_last_after,
      'gap_explanations', v_gaps));
  END LOOP;

  v_receipt := jsonb_build_object(
    'ok', true,
    'dry_run', v_dry_run,
    'company_id', p_company_id,
    'import_id', p_import_id,
    'filename', v_import.filename,
    'fiscal_period', jsonb_build_object(
      'id', v_period.id, 'name', v_period.name,
      'start', v_period.period_start, 'end', v_period.period_end,
      'locked_at', v_period.locked_at),
    'removed', jsonb_build_object(
      'imported_verifikat', cardinality(v_originals),
      'stornos', cardinality(v_stornos),
      'verifikat', cardinality(v_removed),
      'lines', coalesce(v_line_count, 0)),
    'series', v_plans,
    'retained_rattelse_log_rows', v_rattelse_rows,
    'tolerated_year_state', v_tolerated,
    'reason', v_reason,
    'actor_label', v_actor_label,
    'removed_at', NULL);

  IF v_dry_run THEN
    RETURN v_receipt;
  END IF;

  -- 2. Delete the stornos and the undone import's verifikat. ----------------
  -- One statement, so the storno links inside the set never fire their ON
  -- DELETE SET NULL as an UPDATE of a posted verifikat; the lines cascade.
  -- The audit triggers write every deleted verifikat and line.

  PERFORM set_config('nonox.actor_type', 'system', true);
  PERFORM set_config('nonox.actor_label', v_actor_label, true);

  UPDATE public.sie_imports
     SET opening_balance_entry_id = NULL
   WHERE id = p_import_id
     AND opening_balance_entry_id = ANY (v_removed);

  PERFORM set_config('nonox.allow_delete', 'true', true);
  PERFORM set_config('nonox.support_sie_removal', p_import_id::text, true);
  DELETE FROM public.journal_entries j
   WHERE j.company_id = p_company_id
     AND j.id = ANY (v_removed);
  GET DIAGNOSTICS v_count = ROW_COUNT;
  PERFORM set_config('nonox.support_sie_removal', '', true);
  PERFORM set_config('nonox.allow_delete', '', true);
  IF v_count <> cardinality(v_removed) THEN
    RAISE EXCEPTION 'SIE_REMOVAL_INCOMPLETE: % of % verifikat deleted', v_count, cardinality(v_removed)
      USING ERRCODE = 'P0001', HINT = 'incomplete';
  END IF;

  -- 3. Renumber, or explain the gap, per series. ----------------------------

  FOR v_plan IN SELECT p FROM jsonb_array_elements(v_plans) p LOOP
    v_series := v_plan ->> 'series';

    IF v_plan ->> 'mode' = 'renumber' THEN
      v_batch := (v_plan ->> 'replacement_import_id')::uuid;
      IF v_batch IS NOT NULL AND (v_plan ->> 'renumbered')::integer > 0 THEN
        PERFORM set_config('nonox.support_sie_renumber', v_batch::text, true);
        -- uq_journal_entries_voucher_number is checked row by row: when a
        -- target number is still held by another verifikat of the series,
        -- move the ones that change above every number first.
        IF EXISTS (
          SELECT 1
            FROM public.journal_entries a
            JOIN public.journal_entries b
              ON b.company_id = a.company_id
             AND b.fiscal_period_id = a.fiscal_period_id
             AND b.voucher_series = a.voucher_series
             AND b.voucher_number = a.source_voucher_number
             AND b.id <> a.id
           WHERE a.company_id = p_company_id AND a.fiscal_period_id = v_period.id
             AND a.voucher_series = v_series AND a.import_batch_id = v_batch
             AND a.voucher_number <> a.source_voucher_number
        ) THEN
          SELECT greatest(max(j.voucher_number), max(j.source_voucher_number))
            INTO v_offset
            FROM public.journal_entries j
           WHERE j.company_id = p_company_id AND j.fiscal_period_id = v_period.id
             AND j.voucher_series = v_series;
          UPDATE public.journal_entries j
             SET voucher_number = j.voucher_number + v_offset
           WHERE j.company_id = p_company_id AND j.fiscal_period_id = v_period.id
             AND j.voucher_series = v_series AND j.import_batch_id = v_batch
             AND j.status = 'posted'
             AND j.voucher_number <> j.source_voucher_number;
        END IF;
        UPDATE public.journal_entries j
           SET voucher_number = j.source_voucher_number
         WHERE j.company_id = p_company_id AND j.fiscal_period_id = v_period.id
           AND j.voucher_series = v_series AND j.import_batch_id = v_batch
           AND j.status = 'posted'
           AND j.voucher_number <> j.source_voucher_number;
        PERFORM set_config('nonox.support_sie_renumber', '', true);

        IF EXISTS (
          SELECT 1 FROM public.journal_entries j
           WHERE j.company_id = p_company_id AND j.fiscal_period_id = v_period.id
             AND j.voucher_series = v_series AND j.import_batch_id = v_batch
             AND j.status <> 'draft'
             AND j.voucher_number IS DISTINCT FROM j.source_voucher_number
        ) THEN
          RAISE EXCEPTION 'SIE_REMOVAL_INCOMPLETE: series % was not fully renumbered', v_series
            USING ERRCODE = 'P0001', HINT = 'incomplete';
        END IF;
      END IF;

      INSERT INTO public.voucher_sequences (company_id, user_id, fiscal_period_id, voucher_series, last_number)
      VALUES (p_company_id, v_import.user_id, v_period.id, v_series, (v_plan ->> 'last_number_after')::integer)
      ON CONFLICT (company_id, fiscal_period_id, voucher_series)
      DO UPDATE SET last_number = EXCLUDED.last_number, updated_at = now();

      v_text := format(
        'Numret finns inte i det tidigare systemets verifikationsserie: SIE-filen %s har inget verifikat med numret. Serien följer det systemets numrering sedan support tog bort en ångrad import %s.',
        coalesce(v_plan ->> 'replacement_filename', ''), v_today);
    ELSE
      v_text := format(
        'Numren användes av den ångrade SIE-importen %s och dess vändningsverifikationer, som support tog bort %s. Skäl: %s',
        coalesce(v_import.filename, p_import_id::text), v_today, v_reason);
    END IF;

    INSERT INTO public.voucher_gap_explanations
      (company_id, user_id, fiscal_period_id, voucher_series, gap_start, gap_end, explanation)
    SELECT p_company_id, v_import.user_id, v_period.id, v_series,
           (g ->> 'gap_start')::integer, (g ->> 'gap_end')::integer, left(v_text, 500)
      FROM jsonb_array_elements(v_plan -> 'gap_explanations') g
    ON CONFLICT (company_id, fiscal_period_id, voucher_series, gap_start, gap_end) DO NOTHING;
  END LOOP;

  -- Defense in depth: the year's balances are what they were.
  SELECT coalesce(jsonb_object_agg(b.account_number, b.net), '{}'::jsonb)
    INTO v_balance_after
    FROM (
      SELECT l.account_number,
             round(sum(coalesce(l.debit_amount, 0) - coalesce(l.credit_amount, 0)), 2) AS net
        FROM public.journal_entry_lines l
        JOIN public.journal_entries e ON e.id = l.journal_entry_id
       WHERE e.company_id = p_company_id
         AND e.fiscal_period_id = v_period.id
         AND e.status IN ('posted', 'reversed')
       GROUP BY l.account_number
      HAVING round(sum(coalesce(l.debit_amount, 0) - coalesce(l.credit_amount, 0)), 2) <> 0
    ) b;
  IF v_balance_after IS DISTINCT FROM v_balance_before THEN
    RAISE EXCEPTION 'SIE_REMOVAL_BALANCE_CHANGED: the fiscal year''s account balances would change'
      USING ERRCODE = 'P0001', HINT = 'balance_changed';
  END IF;

  -- 4. Record it. ------------------------------------------------------------

  v_receipt := v_receipt || jsonb_build_object('removed_at', clock_timestamp());

  -- The undone import stays in the history, now marked removed with its
  -- receipt (the import history and the behandlingshistorik read it).
  UPDATE public.sie_imports
     SET job_result = CASE WHEN jsonb_typeof(job_result) = 'object' THEN job_result ELSE '{}'::jsonb END
                      || jsonb_build_object('support_removal', v_receipt)
   WHERE id = p_import_id;

  INSERT INTO public.audit_log (
    user_id, company_id, action, table_name, record_id, actor_id,
    old_state, new_state, description, actor_type, actor_label
  ) VALUES (
    v_import.user_id, p_company_id, 'UPDATE', 'sie_imports', p_import_id, NULL,
    jsonb_build_object(
      'removed_verifikat_ids', to_jsonb(v_originals),
      'removed_storno_ids', to_jsonb(v_stornos),
      'account_balances', v_balance_before),
    v_receipt,
    left(format(
      'Support removed the undone SIE import %s from the ledger: %s imported verifikat and %s stornos deleted (support_remove_undone_sie_import). Reason: %s',
      coalesce(v_import.filename, p_import_id::text), cardinality(v_originals), cardinality(v_stornos), v_reason), 2000),
    'system',
    v_actor_label
  );

  PERFORM set_config('nonox.actor_type', '', true);
  PERFORM set_config('nonox.actor_label', '', true);

  RETURN v_receipt;
END;
$function$;
CREATE OR REPLACE FUNCTION public.sync_asset_components_projection()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_asset_id uuid;
  v_count integer;
  v_json jsonb;
  v_cost numeric;
  v_opening numeric;
  v_opening_date date;
BEGIN
  IF coalesce(current_setting('nonox.asset_components_backfill', true), '') = 'on' THEN
    RETURN NULL;
  END IF;

  v_asset_id := CASE WHEN TG_OP = 'DELETE' THEN OLD.asset_id ELSE NEW.asset_id END;

  SELECT count(*),
         jsonb_agg(
           jsonb_build_object(
             'component_id', c.id,
             'name', c.name,
             'cost', c.cost,
             'useful_life_months', c.useful_life_months,
             'salvage_value', c.salvage_value
           ) ORDER BY c.sort_order, c.created_at, c.id
         ),
         coalesce(sum(c.cost), 0),
         coalesce(sum(c.opening_accumulated_depreciation), 0),
         max(c.opening_depreciation_date)
    INTO v_count, v_json, v_cost, v_opening, v_opening_date
    FROM public.asset_components c
   WHERE c.asset_id = v_asset_id
     AND c.derecognised_at IS NULL;

  PERFORM set_config('nonox.asset_components_sync', 'on', true);
  IF v_count = 0 THEN
    -- The breakdown was cleared before anything was posted: a plain asset
    -- again, with the cost and opening it last had.
    UPDATE public.assets a
       SET k3_components = NULL
     WHERE a.id = v_asset_id
       AND a.k3_components IS NOT NULL;
  ELSE
    UPDATE public.assets a
       SET k3_components = v_json,
           acquisition_cost = v_cost,
           salvage_value = 0,
           opening_accumulated_depreciation = v_opening,
           opening_depreciation_date = CASE WHEN v_opening > 0 THEN v_opening_date END
     WHERE a.id = v_asset_id
       AND a.disposed_at IS NULL
       AND (a.k3_components IS DISTINCT FROM v_json
            OR a.acquisition_cost IS DISTINCT FROM v_cost
            OR a.salvage_value <> 0
            OR a.opening_accumulated_depreciation IS DISTINCT FROM v_opening
            OR a.opening_depreciation_date IS DISTINCT FROM CASE WHEN v_opening > 0 THEN v_opening_date END);
  END IF;
  PERFORM set_config('nonox.asset_components_sync', 'off', true);
  RETURN NULL;
END;
$function$;
CREATE OR REPLACE FUNCTION public.transactions_link_basis_follows_link()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
BEGIN
  IF NEW.journal_entry_id IS NOT DISTINCT FROM OLD.journal_entry_id THEN
    RETURN NEW;
  END IF;
  -- The same UPDATE stamped this row's basis: keep what it set.
  IF pg_catalog.current_setting('nonox.link_basis_stamped_row', true) = NEW.id::text THEN
    PERFORM pg_catalog.set_config('nonox.link_basis_stamped_row', '', true);
    RETURN NEW;
  END IF;
  IF OLD.link_basis IS NULL AND OLD.link_evidence IS NULL THEN
    RETURN NEW;
  END IF;
  IF NEW.journal_entry_id IS NOT NULL
     AND OLD.journal_entry_id IS NOT NULL
     AND EXISTS (
       SELECT 1
       FROM public.journal_entries je
       WHERE (je.id = NEW.journal_entry_id AND je.correction_of_id = OLD.journal_entry_id)
          OR (je.id = OLD.journal_entry_id AND je.correction_of_id = NEW.journal_entry_id)
     ) THEN
    RETURN NEW;
  END IF;
  NEW.link_basis := NULL;
  NEW.link_evidence := NULL;
  RETURN NEW;
END;
$function$;
CREATE OR REPLACE FUNCTION public.transactions_link_basis_note_stamp()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
BEGIN
  IF NEW.journal_entry_id IS DISTINCT FROM OLD.journal_entry_id THEN
    PERFORM pg_catalog.set_config('nonox.link_basis_stamped_row', NEW.id::text, true);
  END IF;
  RETURN NEW;
END;
$function$;
CREATE OR REPLACE FUNCTION public.undo_sie_duplicate_repair_chunk(p_company_id uuid, p_import_id uuid, p_worker_id uuid, p_attempt integer)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
 SET statement_timeout TO '30s'
AS $function$
DECLARE v_job public.sie_imports; v_actor uuid; v_ids uuid[]; v_keep_ids uuid[]; v_receipt jsonb;
  v_first integer; v_links uuid[]; v_bad uuid;
BEGIN
  v_job:=public.lock_sie_execution(p_company_id,p_import_id,p_worker_id,p_attempt);
  IF v_job.job_kind<>'duplicate_repair' OR v_job.job_phase<>'undo' THEN RAISE EXCEPTION 'SIE job is not a reviewed repair'; END IF;
  v_actor:=coalesce(v_job.execution_actor_id,v_job.user_id);
  -- WHO: a reviewed repair is staged only by the operator script
  -- (scripts/sie-import/execute-reviewed-repair.ts, service_role), so the
  -- platform posts these stornos: actor 'system', for the stornos below and,
  -- through the GUCs, for every audit row this chunk writes.
  PERFORM set_config('nonox.actor_type','system',true);
  PERFORM set_config('nonox.actor_label','SIE duplicate repair',true);
  IF NOT pg_try_advisory_xact_lock(hashtextextended('sie-writer-slot:0',0)) AND
    NOT pg_try_advisory_xact_lock(hashtextextended('sie-writer-slot:1',0)) THEN
    RAISE EXCEPTION 'SIE platform write capacity is busy' USING ERRCODE='55P03';
  END IF;
  WITH candidates AS (
    SELECT i.*,(SELECT count(*) FROM public.journal_entry_lines l WHERE l.journal_entry_id=i.reverse_entry_id) n
      FROM public.sie_duplicate_repair_items i WHERE i.import_id=p_import_id AND i.reversal_id IS NULL AND i.cancelled_at IS NULL ORDER BY ordinal LIMIT 200
  ), sized AS (SELECT *,sum(n) OVER (ORDER BY ordinal) total FROM candidates)
  SELECT array_agg(reverse_entry_id ORDER BY ordinal),array_agg(keep_entry_id ORDER BY ordinal),min(ordinal)
    INTO v_ids,v_keep_ids,v_first FROM sized WHERE total<=2000 OR total=n;
  IF coalesce(cardinality(v_ids),0)=0 THEN
    IF EXISTS(SELECT 1 FROM public.sie_duplicate_repair_items WHERE import_id=p_import_id AND reversal_id IS NULL AND cancelled_at IS NULL) THEN
      RAISE EXCEPTION 'SIE repair left a listed voucher behind' USING ERRCODE='22023';
    END IF;
    UPDATE public.sie_imports SET job_state='undone',status='replaced',worker_id=NULL,lease_until=NULL,error_message=NULL
      WHERE id=p_import_id;
    UPDATE public.fiscal_periods SET import_hold=NULL WHERE id=v_job.fiscal_period_id AND import_hold=p_import_id;
    RETURN jsonb_build_object('reversed',0,'done',true);
  END IF;
  PERFORM 1 FROM public.journal_entries WHERE id=ANY(v_ids||v_keep_ids) ORDER BY id FOR UPDATE;
  SELECT i.reverse_entry_id INTO v_bad FROM public.sie_duplicate_repair_items i
    JOIN public.journal_entries d ON d.id=i.reverse_entry_id JOIN public.journal_entries k ON k.id=i.keep_entry_id
    WHERE i.import_id=p_import_id AND i.reverse_entry_id=ANY(v_ids) AND (
      d.status<>'posted' OR k.status<>'posted' OR d.company_id<>p_company_id OR k.company_id<>p_company_id
      OR d.fiscal_period_id<>v_job.fiscal_period_id OR k.fiscal_period_id<>v_job.fiscal_period_id
      OR public.sie_repair_content_hash(d.id) IS DISTINCT FROM i.content_hash
      OR public.sie_repair_content_hash(k.id) IS DISTINCT FROM i.content_hash
      OR public.sie_repair_entry_links(d.id) IS DISTINCT FROM i.reverse_links
      OR public.sie_repair_entry_links(k.id) IS DISTINCT FROM i.keep_links) LIMIT 1;
  IF FOUND THEN RAISE EXCEPTION 'SIE repair review changed for voucher %',v_bad USING ERRCODE='55000'; END IF;
  IF EXISTS(SELECT 1 FROM public.sie_duplicate_repair_items i,
    LATERAL jsonb_array_elements(i.reverse_links) l WHERE i.import_id=p_import_id AND i.reverse_entry_id=ANY(v_ids)
      AND l->>'relationship' NOT IN ('document_attachments.journal_entry_id','document_attachments.journal_entry_line_id',
        'transactions.journal_entry_id','transaction_voucher_links.journal_entry_id','journal_entry_no_doc_required.journal_entry_id')) THEN
    RAISE EXCEPTION 'SIE repair has a dependent record requiring separate review' USING ERRCODE='55000';
  END IF;
  PERFORM set_config('app.sie_repair_job',p_import_id::text,true);
  -- The atomic storno writer below is shared in shape with ordinary batch undo.
  PERFORM 1 FROM public.journal_entries WHERE id = ANY(v_ids) ORDER BY id FOR UPDATE;
  IF EXISTS (SELECT 1 FROM public.journal_entries WHERE id = ANY(v_ids) AND
      (source_type NOT IN ('import','opening_balance') OR status <> 'posted')) THEN
    RAISE EXCEPTION 'SIE batch contains a changed or unsupported entry';
  END IF;
  WITH counts AS (
    SELECT voucher_series,count(*)::integer n FROM public.journal_entries WHERE id = ANY(v_ids) GROUP BY voucher_series
  ), reserved AS (
    INSERT INTO public.voucher_sequences(company_id,user_id,fiscal_period_id,voucher_series,last_number)
      SELECT p_company_id,v_actor,v_job.fiscal_period_id,voucher_series,n FROM counts ORDER BY voucher_series
      ON CONFLICT (company_id,fiscal_period_id,voucher_series) DO UPDATE
        SET last_number = voucher_sequences.last_number+EXCLUDED.last_number,updated_at = now()
      RETURNING voucher_series,last_number
  ), originals AS (
    SELECT j.*,r.last_number-c.n+row_number() OVER (PARTITION BY j.voucher_series ORDER BY j.voucher_number,j.id) number
      FROM public.journal_entries j JOIN counts c USING (voucher_series) JOIN reserved r USING (voucher_series)
      WHERE j.id = ANY(v_ids)
  ), headers AS (
    INSERT INTO public.journal_entries(company_id,user_id,fiscal_period_id,voucher_series,voucher_number,entry_date,
      description,source_type,source_id,reverses_id,status)
      SELECT p_company_id,v_actor,v_job.fiscal_period_id,voucher_series,number::integer,entry_date,
        'Makulering: ' || description,'storno',source_id,id,'draft' FROM originals
      RETURNING id,reverses_id,voucher_number,voucher_series
  ), lines AS (
    INSERT INTO public.journal_entry_lines(journal_entry_id,account_number,account_id,debit_amount,credit_amount,
      line_description,currency,amount_in_currency,exchange_rate,tax_code,dimensions,sort_order)
      SELECT h.id,l.account_number,l.account_id,greatest(l.credit_amount-l.debit_amount,0),
        greatest(l.debit_amount-l.credit_amount,0),'Reversal: ' || coalesce(l.line_description,''),l.currency,
        -l.amount_in_currency,l.exchange_rate,l.tax_code,l.dimensions,l.sort_order
      FROM headers h JOIN public.journal_entry_lines l ON l.journal_entry_id = h.reverses_id
      RETURNING journal_entry_id
  )
  SELECT jsonb_agg(jsonb_build_object('id',id,'reverses',reverses_id,'number',voucher_number,'series',voucher_series))
    INTO v_receipt FROM headers;
  -- HOW: 'migration', as for the import and its undo: imported history
  -- corrected in bulk, never accepted entry by entry.
  UPDATE public.journal_entries SET status = 'posted',
      commit_method = 'migration',
      committed_actor_type = 'system',
      committed_actor_label = 'SIE duplicate repair'
    WHERE id IN (SELECT (r->>'id')::uuid FROM jsonb_array_elements(v_receipt) r);
  UPDATE public.journal_entries j SET status = 'reversed',reversed_by_id = (r->>'id')::uuid
    FROM jsonb_array_elements(v_receipt) r WHERE j.id = (r->>'reverses')::uuid AND j.status = 'posted';

  -- Preserve documents and audit records. Release bank anchors atomically.
  PERFORM 1 FROM public.transactions t WHERE t.company_id = p_company_id AND
    (t.journal_entry_id = ANY(v_ids) OR EXISTS (SELECT 1 FROM public.transaction_voucher_links l
      WHERE l.transaction_id = t.id AND l.company_id = p_company_id AND l.journal_entry_id = ANY(v_ids)))
    ORDER BY t.id FOR UPDATE;
  SELECT array_agg(DISTINCT transaction_id) INTO v_links FROM public.transaction_voucher_links
    WHERE company_id = p_company_id AND journal_entry_id = ANY(v_ids);
  DELETE FROM public.transaction_voucher_links WHERE company_id = p_company_id AND transaction_id IN (
    SELECT id FROM public.transactions WHERE company_id = p_company_id AND journal_entry_id = ANY(v_ids));
  UPDATE public.transactions SET journal_entry_id = NULL,is_business = NULL,category = NULL,reconciliation_method = NULL
    WHERE company_id = p_company_id AND journal_entry_id = ANY(v_ids);
  DELETE FROM public.transaction_voucher_links WHERE company_id = p_company_id AND journal_entry_id = ANY(v_ids);
  -- A partly reversed split no longer explains the transaction: release its
  -- remaining bank-line slices, as reverseEntry does for an individual storno.
  DELETE FROM public.transaction_voucher_links WHERE company_id = p_company_id AND transaction_id IN (
    SELECT t.id FROM public.transactions t JOIN public.transaction_voucher_links l ON l.transaction_id = t.id
      AND l.company_id = p_company_id WHERE t.company_id = p_company_id AND t.id = ANY(v_links) AND t.journal_entry_id IS NULL
    GROUP BY t.id,t.amount HAVING bool_and(l.role = 'bank_line') AND abs(round(sum(l.allocated_amount)-t.amount,2)) > 0.005);
  UPDATE public.transactions t SET is_business = NULL,category = NULL,reconciliation_method = NULL
    WHERE t.company_id = p_company_id AND t.id = ANY(v_links) AND t.journal_entry_id IS NULL
      AND NOT EXISTS (SELECT 1 FROM public.transaction_voucher_links l WHERE l.company_id = p_company_id AND l.transaction_id = t.id);
  UPDATE public.fiscal_periods SET opening_balances_set = false
    WHERE company_id = p_company_id AND opening_balance_entry_id = ANY(v_ids);
  UPDATE public.fiscal_periods SET opening_balance_entry_id = NULL
    WHERE company_id = p_company_id AND opening_balance_entry_id = ANY(v_ids);
  UPDATE public.sie_duplicate_repair_items i SET reversal_id=(r->>'id')::uuid
    FROM jsonb_array_elements(v_receipt) r WHERE i.import_id=p_import_id AND i.reverse_entry_id=(r->>'reverses')::uuid;
  INSERT INTO public.sie_import_chunks(import_id,company_id,user_id,phase,chunk_no,payload_hash,state,result,completed_at)
    VALUES(p_import_id,p_company_id,v_actor,'undo',v_first,encode(extensions.digest(v_receipt::text,'sha256'),'hex'),
      'completed',jsonb_build_object('entries',v_receipt,'reviewHash',v_job.manifest->>'reviewHash'),clock_timestamp());
  UPDATE public.sie_imports SET chunks_done=chunks_done+cardinality(v_ids) WHERE id=p_import_id;
  RETURN jsonb_build_object('reversed',cardinality(v_ids),'done',false);
END;
$function$;
CREATE OR REPLACE FUNCTION public.undo_sie_import_chunk(p_company_id uuid, p_import_id uuid, p_worker_id uuid, p_attempt integer)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
 SET statement_timeout TO '30s'
AS $function$
DECLARE v_job public.sie_imports; v_actor uuid; v_ids uuid[]; v_receipt jsonb;
  v_first integer; v_links uuid[]; v_renames public.sie_import_chunks; v_replaced boolean;
BEGIN
  v_job := public.lock_sie_execution(p_company_id,p_import_id,p_worker_id,p_attempt);
  IF v_job.job_phase <> 'undo' OR v_job.job_kind <> 'import' THEN RAISE EXCEPTION 'SIE job is not undoing'; END IF;
  v_actor := coalesce(v_job.execution_actor_id,v_job.user_id);
  -- WHO: the actor that asked for the undo (request_sie_import_undo), for
  -- the stornos below and, through the GUCs commit_journal_entry sets, for
  -- every audit row this chunk writes. An undo requested before
  -- 20261016005200 recorded none: NULL, as before.
  PERFORM set_config('nonox.actor_type', coalesce(v_job.undo_actor_type, ''), true);
  PERFORM set_config('nonox.actor_label', CASE WHEN v_job.undo_actor_type IS NULL THEN ''
    ELSE coalesce(v_job.undo_actor_label, '') END, true);
  IF NOT pg_try_advisory_xact_lock(hashtextextended('sie-writer-slot:0',0)) AND
     NOT pg_try_advisory_xact_lock(hashtextextended('sie-writer-slot:1',0)) THEN
    RAISE EXCEPTION 'SIE platform write capacity is busy' USING ERRCODE = '55P03';
  END IF;
  -- Bound both header and line work. A voucher is never split: one larger
  -- than the budget is reversed alone (its total is its own count).
  WITH candidates AS (
    SELECT j.id,j.source_ordinal,(SELECT count(*) FROM public.journal_entry_lines l WHERE l.journal_entry_id = j.id) n
    FROM public.journal_entries j WHERE j.import_batch_id = p_import_id AND j.company_id = p_company_id
      AND j.status = 'posted' ORDER BY j.source_ordinal LIMIT 500
  ), sized AS (SELECT *,sum(n) OVER (ORDER BY source_ordinal) total FROM candidates)
  SELECT array_agg(id ORDER BY source_ordinal),min(source_ordinal) INTO v_ids,v_first FROM sized WHERE total <= 2000 OR total = n;
  IF coalesce(cardinality(v_ids),0) = 0 THEN
    IF EXISTS (SELECT 1 FROM public.journal_entries WHERE import_batch_id = p_import_id AND status = 'posted') THEN
      RAISE EXCEPTION 'SIE undo left a posted voucher behind';
    END IF;
    -- Restore names only while they still equal this import's write; preserve
    -- subsequent user edits. Each batch of at most 100 names has a receipt.
    SELECT c.* INTO v_renames FROM public.sie_import_chunks c WHERE c.import_id = p_import_id
      AND c.phase = 'prepare' AND ((c.chunk_no >= 50000 AND c.chunk_no < 60000) OR (c.chunk_no >= 70000 AND c.chunk_no < 80000))
      AND NOT EXISTS (SELECT 1 FROM public.sie_import_chunks u WHERE u.import_id = p_import_id
        AND u.phase = 'undo' AND u.chunk_no = 100000+c.chunk_no)
      ORDER BY c.chunk_no LIMIT 1;
    IF FOUND THEN
      UPDATE public.chart_of_accounts a SET account_name = r->>'from'
        FROM jsonb_array_elements(coalesce(v_renames.result->'renamed','[]'::jsonb)) r
        WHERE a.company_id = p_company_id AND a.account_number = r->>'accountNumber' AND a.account_name = r->>'to';
      UPDATE public.chart_of_accounts a SET default_vat_treatment = r->>'fromTreatment',default_vat_rate = (r->>'fromRate')::numeric
        FROM jsonb_array_elements(coalesce(v_renames.result->'vatDefaults','[]'::jsonb)) r
        WHERE a.company_id = p_company_id AND a.account_number = r->>'accountNumber'
          AND a.default_vat_treatment IS NOT DISTINCT FROM r->>'toTreatment'
          AND a.default_vat_rate IS NOT DISTINCT FROM (r->>'toRate')::numeric;
      INSERT INTO public.sie_import_chunks(import_id,company_id,user_id,phase,chunk_no,payload_hash,state,result,completed_at)
        VALUES(p_import_id,p_company_id,v_actor,'undo',100000+v_renames.chunk_no,v_renames.payload_hash,
          'completed',jsonb_build_object('accountNamesRestored',true),clock_timestamp());
      RETURN jsonb_build_object('reversed',0,'done',false);
    END IF;
    UPDATE public.sie_imports SET job_state = 'undone',status = 'replaced',worker_id = NULL,lease_until = NULL,
      error_message = NULL WHERE id = p_import_id;
    UPDATE public.fiscal_periods SET import_hold = NULL WHERE id = v_job.fiscal_period_id AND import_hold = p_import_id;
    RETURN jsonb_build_object('reversed',0,'done',true);
  END IF;
  PERFORM 1 FROM public.journal_entries WHERE id = ANY(v_ids) ORDER BY id FOR UPDATE;
  IF EXISTS (SELECT 1 FROM public.journal_entries WHERE id = ANY(v_ids) AND
      (source_type NOT IN ('import','opening_balance') OR status <> 'posted')) THEN
    RAISE EXCEPTION 'SIE batch contains a changed or unsupported entry';
  END IF;
  WITH counts AS (
    SELECT voucher_series,count(*)::integer n FROM public.journal_entries WHERE id = ANY(v_ids) GROUP BY voucher_series
  ), reserved AS (
    INSERT INTO public.voucher_sequences(company_id,user_id,fiscal_period_id,voucher_series,last_number)
      SELECT p_company_id,v_actor,v_job.fiscal_period_id,voucher_series,n FROM counts ORDER BY voucher_series
      ON CONFLICT (company_id,fiscal_period_id,voucher_series) DO UPDATE
        SET last_number = voucher_sequences.last_number+EXCLUDED.last_number,updated_at = now()
      RETURNING voucher_series,last_number
  ), originals AS (
    SELECT j.*,r.last_number-c.n+row_number() OVER (PARTITION BY j.voucher_series ORDER BY j.source_ordinal) number
      FROM public.journal_entries j JOIN counts c USING (voucher_series) JOIN reserved r USING (voucher_series)
      WHERE j.id = ANY(v_ids)
  ), headers AS (
    INSERT INTO public.journal_entries(company_id,user_id,fiscal_period_id,voucher_series,voucher_number,entry_date,
      description,source_type,source_id,reverses_id,status)
      SELECT p_company_id,v_actor,v_job.fiscal_period_id,voucher_series,number::integer,entry_date,
        'Makulering: ' || description,'storno',source_id,id,'draft' FROM originals
      RETURNING id,reverses_id,voucher_number,voucher_series
  ), lines AS (
    INSERT INTO public.journal_entry_lines(journal_entry_id,account_number,account_id,debit_amount,credit_amount,
      line_description,currency,amount_in_currency,exchange_rate,tax_code,dimensions,sort_order)
      SELECT h.id,l.account_number,l.account_id,greatest(l.credit_amount-l.debit_amount,0),
        greatest(l.debit_amount-l.credit_amount,0),'Reversal: ' || coalesce(l.line_description,''),l.currency,
        -l.amount_in_currency,l.exchange_rate,l.tax_code,l.dimensions,l.sort_order
      FROM headers h JOIN public.journal_entry_lines l ON l.journal_entry_id = h.reverses_id
      RETURNING journal_entry_id
  )
  SELECT jsonb_agg(jsonb_build_object('id',id,'reverses',reverses_id,'number',voucher_number,'series',voucher_series))
    INTO v_receipt FROM headers;
  -- HOW: 'migration', as write_sie_job_entries stamps the import itself
  -- (20261015235000): imported history taken back out in bulk, never
  -- accepted entry by entry.
  UPDATE public.journal_entries SET status = 'posted',
      commit_method = 'migration',
      committed_actor_type = v_job.undo_actor_type,
      committed_actor_label = CASE WHEN v_job.undo_actor_type IS NULL THEN NULL ELSE v_job.undo_actor_label END
    WHERE id IN (SELECT (r->>'id')::uuid FROM jsonb_array_elements(v_receipt) r);
  UPDATE public.journal_entries j SET status = 'reversed',reversed_by_id = (r->>'id')::uuid
    FROM jsonb_array_elements(v_receipt) r WHERE j.id = (r->>'reverses')::uuid AND j.status = 'posted';

  -- Preserve documents and audit records. Release bank anchors atomically.
  PERFORM 1 FROM public.transactions t WHERE t.company_id = p_company_id AND
    (t.journal_entry_id = ANY(v_ids) OR EXISTS (SELECT 1 FROM public.transaction_voucher_links l
      WHERE l.transaction_id = t.id AND l.company_id = p_company_id AND l.journal_entry_id = ANY(v_ids)))
    ORDER BY t.id FOR UPDATE;
  SELECT array_agg(DISTINCT transaction_id) INTO v_links FROM public.transaction_voucher_links
    WHERE company_id = p_company_id AND journal_entry_id = ANY(v_ids);
  DELETE FROM public.transaction_voucher_links WHERE company_id = p_company_id AND transaction_id IN (
    SELECT id FROM public.transactions WHERE company_id = p_company_id AND journal_entry_id = ANY(v_ids));
  UPDATE public.transactions SET journal_entry_id = NULL,is_business = NULL,category = NULL,reconciliation_method = NULL
    WHERE company_id = p_company_id AND journal_entry_id = ANY(v_ids);
  DELETE FROM public.transaction_voucher_links WHERE company_id = p_company_id AND journal_entry_id = ANY(v_ids);
  -- A partly reversed split no longer explains the transaction: release its
  -- remaining bank-line slices, as reverseEntry does for an individual storno.
  DELETE FROM public.transaction_voucher_links WHERE company_id = p_company_id AND transaction_id IN (
    SELECT t.id FROM public.transactions t JOIN public.transaction_voucher_links l ON l.transaction_id = t.id
      AND l.company_id = p_company_id WHERE t.company_id = p_company_id AND t.id = ANY(v_links) AND t.journal_entry_id IS NULL
    GROUP BY t.id,t.amount HAVING bool_and(l.role = 'bank_line') AND abs(round(sum(l.allocated_amount)-t.amount,2)) > 0.005);
  UPDATE public.transactions t SET is_business = NULL,category = NULL,reconciliation_method = NULL
    WHERE t.company_id = p_company_id AND t.id = ANY(v_links) AND t.journal_entry_id IS NULL
      AND NOT EXISTS (SELECT 1 FROM public.transaction_voucher_links l WHERE l.company_id = p_company_id AND l.transaction_id = t.id);
  -- The invoice register: an invoice or supplier invoice that names one of
  -- the reversed verifikat as its booking or payment voucher is released, as
  -- the bank rows above are, so it reads unbooked and can be booked again
  -- (crm#2010). Not while a replacement import waits behind this undo: it
  -- brings the same verifikat back, and the migration linker moves a link
  -- from the reversed copy to the live one (link-migrated-registration-vouchers).
  v_replaced := EXISTS (SELECT 1 FROM public.sie_imports s WHERE s.supersedes_import_id = p_import_id
    AND s.company_id = p_company_id AND s.job_state NOT IN ('undone','failed'));
  IF NOT v_replaced THEN
    UPDATE public.invoices SET journal_entry_id = NULL
      WHERE company_id = p_company_id AND journal_entry_id = ANY(v_ids);
    UPDATE public.supplier_invoices SET registration_journal_entry_id = NULL
      WHERE company_id = p_company_id AND registration_journal_entry_id = ANY(v_ids);
    UPDATE public.supplier_invoices SET payment_journal_entry_id = NULL
      WHERE company_id = p_company_id AND payment_journal_entry_id = ANY(v_ids);
  END IF;
  UPDATE public.fiscal_periods SET opening_balances_set = false
    WHERE company_id = p_company_id AND opening_balance_entry_id = ANY(v_ids);
  UPDATE public.fiscal_periods SET opening_balance_entry_id = NULL
    WHERE company_id = p_company_id AND opening_balance_entry_id = ANY(v_ids);
  INSERT INTO public.sie_import_chunks(import_id,company_id,user_id,phase,chunk_no,payload_hash,state,result,completed_at)
    VALUES(p_import_id,p_company_id,v_actor,'undo',v_first,encode(extensions.digest(v_receipt::text,'sha256'),'hex'),
      'completed',jsonb_build_object('entries',v_receipt),clock_timestamp());
  RETURN jsonb_build_object('reversed',cardinality(v_ids),'done',false);
END;
$function$;
CREATE OR REPLACE FUNCTION public.unlink_supplier_invoice_from_voucher(p_company_id uuid, p_user_id uuid, p_supplier_invoice_id uuid, p_payment_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_jwt_role text := coalesce(nullif(current_setting('request.jwt.claims', true), '')::jsonb ->> 'role', '');
  v_acting_user uuid := p_user_id;
  v_invoice RECORD;
  v_payment RECORD;
  v_voucher RECORD;
  v_entry_id uuid;
  v_amount numeric;
  v_total numeric;
  v_remaining numeric;
  v_new_paid numeric;
  v_new_remaining numeric;
  v_new_status text;
  -- The row's sign: -1 for a row of an invoice below zero (20261210002000).
  v_sign numeric := 1;
  v_cleared_tags integer := 0;
  v_document_on_voucher boolean := false;
BEGIN
  -- Tenant guard, as in link_supplier_invoice_to_voucher: anon/authenticated
  -- may only act on their own companies and answer for themselves.
  IF v_jwt_role IN ('anon', 'authenticated') THEN
    IF NOT public.caller_is_company_member(p_company_id) THEN
      RETURN jsonb_build_object('ok', false, 'code', 'UNLINK_SI_VOUCHER_NOT_FOUND');
    END IF;
    v_acting_user := coalesce(
      (nullif(current_setting('request.jwt.claims', true), '')::jsonb ->> 'sub')::uuid,
      p_user_id
    );
  END IF;

  IF p_payment_id IS NULL OR p_supplier_invoice_id IS NULL THEN
    RETURN jsonb_build_object('ok', false, 'code', 'UNLINK_SI_VOUCHER_NOT_FOUND');
  END IF;

  PERFORM public.lock_cash_account_company(p_company_id);

  -- The verifikat the row points at names the advisory lock, so it is read
  -- once before the locks and checked again under them.
  SELECT p.journal_entry_id INTO v_entry_id
  FROM public.supplier_invoice_payments p
  WHERE p.id = p_payment_id
    AND p.company_id = p_company_id
    AND p.supplier_invoice_id = p_supplier_invoice_id;

  IF NOT FOUND THEN
    RETURN jsonb_build_object('ok', false, 'code', 'UNLINK_SI_VOUCHER_NOT_FOUND');
  END IF;

  -- Verifikat first, then the invoice row: the link's key and the link's order.
  PERFORM pg_advisory_xact_lock(
    hashtextextended('si-settlement-voucher:' || COALESCE(v_entry_id::text, ''), 0)
  );

  SELECT * INTO v_invoice
  FROM public.supplier_invoices
  WHERE id = p_supplier_invoice_id AND company_id = p_company_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RETURN jsonb_build_object('ok', false, 'code', 'UNLINK_SI_VOUCHER_NOT_FOUND');
  END IF;

  SELECT * INTO v_payment
  FROM public.supplier_invoice_payments
  WHERE id = p_payment_id
    AND company_id = p_company_id
    AND supplier_invoice_id = p_supplier_invoice_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RETURN jsonb_build_object('ok', false, 'code', 'UNLINK_SI_VOUCHER_NOT_FOUND');
  END IF;
  -- The row was re-pointed between the read and the locks: the advisory lock
  -- taken above is not the one for the verifikat it names now.
  IF v_payment.journal_entry_id IS DISTINCT FROM v_entry_id THEN
    RETURN jsonb_build_object('ok', false, 'code', 'UNLINK_SI_VOUCHER_NOT_FOUND');
  END IF;

  -- ===== Refusals: nothing below this block runs unless all of them pass =====

  IF v_payment.transaction_id IS NOT NULL THEN
    RETURN jsonb_build_object('ok', false, 'code', 'UNLINK_SI_VOUCHER_NOT_A_LINK',
      'details', jsonb_build_object('reason', 'bank_transaction'));
  END IF;

  IF v_payment.journal_entry_id IS NULL THEN
    RETURN jsonb_build_object('ok', false, 'code', 'UNLINK_SI_VOUCHER_NOT_A_LINK',
      'details', jsonb_build_object('reason', 'no_voucher'));
  END IF;

  SELECT id, source_type, source_id, voucher_series, voucher_number, entry_date
    INTO v_voucher
  FROM public.journal_entries
  WHERE id = v_payment.journal_entry_id AND company_id = p_company_id;

  IF NOT FOUND THEN
    RETURN jsonb_build_object('ok', false, 'code', 'UNLINK_SI_VOUCHER_NOT_A_LINK',
      'details', jsonb_build_object('reason', 'no_voucher'));
  END IF;

  -- A kvittning: the set-off row points at this payment row, and its storno
  -- (reverse_counterparty_setoff) is what gives both invoices back.
  IF v_voucher.source_type = 'counterparty_setoff'
     OR EXISTS (
       SELECT 1 FROM public.counterparty_setoffs cs
       WHERE cs.company_id = p_company_id
         AND cs.supplier_invoice_payment_id = p_payment_id
     ) THEN
    RETURN jsonb_build_object('ok', false, 'code', 'UNLINK_SI_VOUCHER_SETOFF');
  END IF;

  -- attach_supplier_invoice_settlement_voucher marks every row it writes with
  -- this prefix. Such a row explains a settlement that already stood: it
  -- never moved paid_amount, so taking the amount back would be wrong.
  IF v_payment.notes LIKE 'settlement-evidence%' THEN
    RETURN jsonb_build_object('ok', false, 'code', 'UNLINK_SI_VOUCHER_SETTLEMENT_EVIDENCE');
  END IF;

  -- The payment's own verifikat: undone by its storno, which reverts the
  -- invoice (payment-sync.ts, delete_last_voucher).
  IF v_voucher.source_type IN ('invoice_paid', 'invoice_cash_payment',
                               'supplier_invoice_paid', 'supplier_invoice_cash_payment',
                               'expense_claim')
     OR v_invoice.payment_journal_entry_id = v_payment.journal_entry_id THEN
    RETURN jsonb_build_object('ok', false, 'code', 'UNLINK_SI_VOUCHER_PAYMENT_VOUCHER',
      'details', jsonb_build_object(
        'source_type', v_voucher.source_type,
        'voucher_series', v_voucher.voucher_series,
        'voucher_number', v_voucher.voucher_number));
  END IF;

  -- A foreign-currency link may have booked a kursdifferens verifikat
  -- (3960 / 7960) beside the row. That verifikat is not undone here, so the
  -- whole case is refused: the row's rate is the marker the link leaves, the
  -- currency the wider net around it.
  IF COALESCE(v_invoice.currency, 'SEK') <> 'SEK'
     OR COALESCE(v_payment.currency, 'SEK') <> 'SEK'
     OR v_payment.payment_exchange_rate IS NOT NULL THEN
    RETURN jsonb_build_object('ok', false, 'code', 'UNLINK_SI_VOUCHER_FOREIGN_CURRENCY',
      'details', jsonb_build_object(
        'invoice_currency', v_invoice.currency,
        'payment_currency', v_payment.currency));
  END IF;

  -- Only an invoice the link still holds settled. A credited (or disputed)
  -- invoice has moved on, and its status is not this function's to rewrite.
  IF v_invoice.status NOT IN ('paid', 'partially_paid') THEN
    RETURN jsonb_build_object('ok', false, 'code', 'UNLINK_SI_VOUCHER_INVOICE_NOT_SETTLED',
      'details', jsonb_build_object('status', v_invoice.status));
  END IF;

  -- A posted kontantmetod cut-off for a year ending on E counted this invoice
  -- as paid when the invoice is dated on or before E and this row is too.
  -- Taking the row away would make a recomputation disagree with that posted
  -- verifikat. Same predicate as the link (20261011153000) and the attach
  -- (20260921084700); the cut-off is corrected first.
  IF EXISTS (
    SELECT 1
    FROM public.kontantmetod_cutoff_entries k
    JOIN public.journal_entries cje ON cje.id = k.journal_entry_id
    JOIN public.fiscal_periods fp ON fp.id = k.fiscal_period_id
    WHERE k.company_id = p_company_id
      AND k.kind = 'payable'
      AND cje.status = 'posted'
      AND fp.period_end >= v_payment.payment_date
      AND fp.period_end >= v_invoice.invoice_date
  ) THEN
    RETURN jsonb_build_object('ok', false, 'code', 'UNLINK_SI_VOUCHER_CUTOFF_ALREADY_POSTED',
      'details', jsonb_build_object(
        'payment_date', v_payment.payment_date,
        'invoice_date', v_invoice.invoice_date));
  END IF;

  -- ===== The undo =====

  v_amount := ROUND(COALESCE(v_payment.amount, 0) * 100) / 100;
  v_total := ROUND(COALESCE(v_invoice.total, 0) * 100) / 100;
  v_remaining := COALESCE(v_invoice.remaining_amount, v_invoice.total - COALESCE(v_invoice.paid_amount, 0));

  -- The link added the row's amount to paid_amount and took it off
  -- remaining_amount; this takes it back the same way. Never below zero paid,
  -- never more left than the invoice's total. On a row of an invoice below
  -- zero (a negative row, 20261210002000) the same holds for the magnitudes,
  -- and the result keeps the invoice's sign.
  v_sign := CASE WHEN v_amount < 0 THEN -1 ELSE 1 END;
  v_new_paid := v_sign * GREATEST(0, ROUND((v_sign * COALESCE(v_invoice.paid_amount, 0) - v_sign * v_amount) * 100) / 100);
  v_new_remaining := v_sign * LEAST(v_sign * v_total, ROUND((v_sign * COALESCE(v_remaining, 0) + v_sign * v_amount) * 100) / 100);

  -- Back to what the row's own facts say, as delete_last_voucher and
  -- reverse_counterparty_setoff do: 'approved' only if someone attested it.
  v_new_status := CASE
    WHEN v_new_paid <> 0 THEN 'partially_paid'
    WHEN v_invoice.due_date IS NOT NULL
         AND v_invoice.due_date < public.stockholm_today()
         AND NOT COALESCE(v_invoice.is_credit_note, false) THEN 'overdue'
    WHEN v_invoice.approved_at IS NOT NULL THEN 'approved'
    ELSE 'registered'
  END;

  -- Fires unsettle_payment_order_on_supplier_payment_delete for a bank payment
  -- order this row had settled.
  DELETE FROM public.supplier_invoice_payments
  WHERE id = p_payment_id AND company_id = p_company_id;

  UPDATE public.supplier_invoices
  SET status = v_new_status,
      paid_at = NULL,
      paid_amount = v_new_paid,
      remaining_amount = v_new_remaining,
      updated_at = now()
  WHERE id = p_supplier_invoice_id AND company_id = p_company_id;

  -- The bank row the link's wrapper reconciled to this verifikat keeps that
  -- reconciliation (it is the verifikat's bank row whichever invoice it
  -- pays), but no longer says it paid this invoice. A bank row another of the
  -- invoice's payment rows was booked from keeps its tag.
  UPDATE public.transactions t
  SET supplier_invoice_id = NULL
  WHERE t.company_id = p_company_id
    AND t.supplier_invoice_id = p_supplier_invoice_id
    AND t.journal_entry_id = v_payment.journal_entry_id
    AND NOT EXISTS (
      SELECT 1 FROM public.supplier_invoice_payments o
      WHERE o.company_id = p_company_id
        AND o.supplier_invoice_id = p_supplier_invoice_id
        AND o.transaction_id = t.id
    );
  GET DIAGNOSTICS v_cleared_tags = ROW_COUNT;

  -- The link may have anchored the invoice's floating document on the
  -- verifikat (anchorSupplierInvoiceDocument). A document on a posted
  -- verifikat is never moved (BFL 5 kap 6 §), so it stays; the caller is told.
  IF v_invoice.document_id IS NOT NULL THEN
    v_document_on_voucher := EXISTS (
      SELECT 1 FROM public.document_attachments d
      WHERE d.id = v_invoice.document_id
        AND d.company_id = p_company_id
        AND d.journal_entry_id = v_payment.journal_entry_id
    );
  END IF;

  INSERT INTO public.audit_log
    (user_id, company_id, action, table_name, record_id, actor_id, old_state, new_state, description, actor_type, actor_label)
  VALUES (
    COALESCE(v_acting_user, v_payment.user_id),
    p_company_id,
    'DELETE',
    'supplier_invoice_payments',
    p_payment_id,
    v_acting_user,
    to_jsonb(v_payment),
    NULL,
    'Unlinked verifikat ' || COALESCE(v_voucher.voucher_series, '') || COALESCE(v_voucher.voucher_number::text, '')
      || ' from supplier invoice (unlink_supplier_invoice_from_voucher)',
    COALESCE(nullif(current_setting('nonox.actor_type', true), ''), 'user'),
    nullif(current_setting('nonox.actor_label', true), '')
  );

  RETURN jsonb_build_object(
    'ok', true,
    'payment_id', p_payment_id,
    'journal_entry_id', v_payment.journal_entry_id,
    'unlinked_amount', v_amount,
    'invoice_status', v_new_status,
    'paid_amount', v_new_paid,
    'remaining_amount', v_new_remaining,
    'cleared_transaction_tags', v_cleared_tags,
    'document_on_voucher', v_document_on_voucher
  );
END;
$function$;
CREATE OR REPLACE FUNCTION public.verifikat_without_documents(p_company_id uuid, p_since date DEFAULT NULL::date, p_min_amount numeric DEFAULT 0, p_limit integer DEFAULT 20, p_offset integer DEFAULT 0, p_until date DEFAULT NULL::date, p_include_imported boolean DEFAULT false)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
 SET max_parallel_workers_per_gather TO '0'
 SET plan_cache_mode TO 'force_custom_plan'
AS $function$
DECLARE
  v_jwt_role text := coalesce(nullif(current_setting('request.jwt.claims', true), '')::jsonb ->> 'role', '');
  v_limit integer := least(greatest(coalesce(p_limit, 20), 1), 100);
  v_offset integer := greatest(coalesce(p_offset, 0), 0);
  v_min numeric := greatest(coalesce(p_min_amount, 0), 0);
  v_result jsonb;
BEGIN
  IF v_jwt_role IN ('anon', 'authenticated') THEN
    IF p_company_id IS NULL OR NOT EXISTS (
      SELECT 1 FROM public.user_company_ids() AS c(id) WHERE c.id = p_company_id
    ) THEN
      RETURN jsonb_build_object('ok', false, 'code', 'VERIFIKAT_WITHOUT_DOCUMENTS_FORBIDDEN');
    END IF;
  END IF;

  -- needs_doc: the company's posted verifikat whose affärshändelse requires
  -- an underlag, read once. Each NOT EXISTS below is resolved as one hash
  -- anti join against a company-scoped set, and lines are summed only for the
  -- verifikat left over.
  WITH needs_doc AS MATERIALIZED (
    SELECT je.id, je.voucher_number, je.entry_date
    FROM journal_entries je
    WHERE je.company_id = p_company_id
      AND je.status = 'posted'
      -- Only source types whose affärshändelse requires an underlag.
      -- Mirrors NEEDS_DOC_SOURCE_TYPES (lib/worklist/types.ts).
      AND je.source_type IN (
        'manual',
        'bank_transaction',
        'supplier_invoice_registered',
        'supplier_invoice_paid',
        'supplier_invoice_cash_payment',
        'import',
        'webshop_order',
        'inbox_item',
        'pos_daily_sales',
        'spend_item'
      )
      AND (p_since IS NULL OR je.entry_date >= p_since)
      AND (p_until IS NULL OR je.entry_date <= p_until)
      -- An imported verifikat keeps its underlag where the earlier books
      -- were kept (underlagInEarlierSystem, lib/worklist/types.ts): left out
      -- unless asked for.
      AND (p_include_imported OR je.source_type <> 'import')
  ),
  -- The company's current documents on a verifikat. Superseded versions do
  -- not satisfy BFL underlag, and neither does a struck link: the document
  -- was attached to the wrong verifikat (enforce_document_link_strike). Only
  -- the company's own documents count: another company's file is not this
  -- company's underlag (none is attached across companies in production),
  -- and reading them once is what lets the anti join below hash instead of
  -- probing per verifikat.
  current_documents AS MATERIALIZED (
    SELECT d.journal_entry_id
    FROM document_attachments d
    WHERE d.company_id = p_company_id
      AND d.journal_entry_id IS NOT NULL
      AND d.is_current_version = true
      AND d.link_struck_at IS NULL
  ),
  -- The company's supplier invoices that hold an underlag: their source
  -- document is ANCHORED (journal_entry_id set; only anchored docs sit behind
  -- the WORM deletion guards, so an unanchored doc cannot legally back a
  -- posted verifikat and must keep the warning alive), or their
  -- registration verifikat carries a current document of its own (the
  -- invoice page's underlag list links its files there, leaving document_id
  -- NULL for an invoice registered without its file). Shared by the three
  -- supplier arms below; for the registration arm the second branch adds
  -- nothing, since that verifikat already has a document.
  supplier_invoices_with_document AS MATERIALIZED (
    SELECT si.id, si.registration_journal_entry_id, si.payment_journal_entry_id
    FROM supplier_invoices si
    JOIN document_attachments sd ON sd.id = si.document_id
    WHERE si.company_id = p_company_id
      AND sd.journal_entry_id IS NOT NULL
    UNION
    SELECT si.id, si.registration_journal_entry_id, si.payment_journal_entry_id
    FROM supplier_invoices si
    WHERE si.company_id = p_company_id
      AND si.registration_journal_entry_id IN (SELECT d.journal_entry_id FROM current_documents d)
  ),
  -- The company's ISSUED invoices: a draft or cancelled invoice is no
  -- document (outside those two statuses an invoice_number is required,
  -- migration 20260427150000). Mirrors NON_ISSUED_INVOICE_STATUSES
  -- (lib/invoices/matchable-statuses.ts). Shared by the two customer arms.
  issued_invoices AS MATERIALIZED (
    SELECT i.id, i.journal_entry_id
    FROM invoices i
    WHERE i.company_id = p_company_id
      AND i.status NOT IN ('draft', 'cancelled')
  ),
  missing AS MATERIALIZED (
    SELECT n.*
    FROM needs_doc n
    WHERE NOT EXISTS (
        SELECT 1 FROM current_documents d
        WHERE d.journal_entry_id = n.id
      )
      -- Explicitly waived (e.g. internal transfers): user decided no
      -- underlag is required; do not resurface to agents.
      AND NOT EXISTS (
        SELECT 1 FROM journal_entry_no_doc_required x
        WHERE x.company_id = p_company_id
          AND x.journal_entry_id = n.id
      )
      -- BFL 5 kap 7 §: hänvisning till underlag. An entry booked from a
      -- supplier invoice whose source document is retained is covered by
      -- that document even though the doc row hangs on the invoice's other
      -- verifikat (registration vs payment), and a payment is covered by the
      -- documents on the invoice's registration verifikat. Never the other
      -- way: a document on a payment (the bank's receipt) is not the invoice.
      AND NOT EXISTS (
        SELECT 1 FROM supplier_invoices_with_document s
        WHERE s.registration_journal_entry_id = n.id
      )
      AND NOT EXISTS (
        SELECT 1 FROM supplier_invoices_with_document s
        WHERE s.payment_journal_entry_id = n.id
      )
      -- Partial payments link through supplier_invoice_payments instead of
      -- supplier_invoices.payment_journal_entry_id.
      AND NOT EXISTS (
        SELECT 1
        FROM supplier_invoice_payments sip
        JOIN supplier_invoices_with_document s ON s.id = sip.supplier_invoice_id
        WHERE sip.journal_entry_id = n.id
      )
      -- BFL 5 kap 7 § hänvisning, customer side (#2298): an entry a register
      -- invoice points at is backed by that invoice. The invoice NoNox
      -- issued IS the verifikation for the sale, and the payment row
      -- identifies the inbetalning. Both links are written on the invoice
      -- side (registration booking, kontantmetod inbetalning, delbetalning,
      -- "matcha mot befintligt verifikat"), so an imported or manual entry
      -- keeps its own source_type and must be resolved from here. Tenant
      -- scoped on the link row, never on the entry alone. The invoice must
      -- be ISSUED, the counterpart of the anchored-document requirement on
      -- the supplier arms.
      AND NOT EXISTS (
        SELECT 1 FROM issued_invoices i
        WHERE i.journal_entry_id = n.id
      )
      AND NOT EXISTS (
        SELECT 1
        FROM invoice_payments ip
        JOIN issued_invoices i ON i.id = ip.invoice_id
        WHERE ip.company_id = p_company_id
          AND ip.journal_entry_id = n.id
      )
  ),
  -- The verifikat whose gross amount is needed: with a min_amount, every
  -- missing one (the filter reads it); without, only the requested page,
  -- since every gross amount passes a zero minimum (they are floored at 0).
  scope AS (
    SELECT m.*
    FROM missing m
    WHERE v_min > 0
    UNION ALL
    SELECT p.*
    FROM (
      SELECT m.*
      FROM missing m
      WHERE v_min = 0
      ORDER BY m.entry_date DESC, m.voucher_number DESC, m.id DESC
      LIMIT v_limit OFFSET v_offset
    ) p
  ),
  candidates AS (
    SELECT
      s.id,
      s.voucher_number,
      s.entry_date,
      -- The debit total less every self-assessed output VAT leg (reverse
      -- charge 2614/2624/2634, import 2615/2625/2635; the output accounts
      -- of REVERSE_CHARGE_VAT_ACCOUNTS, lib/bookkeeping/vat-entries.ts).
      -- A credit leg is offset by a debit (2645, 2647, 2641, or the cost
      -- when the moms is not deductible) and a credit note's debit leg is
      -- a debit itself, so each leg inflates the total by its own amount.
      -- Floored at zero: a verifikat that only moves self-assessed moms
      -- moved no money.
      round(greatest(
        coalesce(sum(l.debit_amount), 0)
          - coalesce(sum(l.debit_amount + l.credit_amount) FILTER (
              WHERE l.account_number IN ('2614', '2624', '2634', '2615', '2625', '2635')
            ), 0),
        0
      ), 2) AS gross_amount
    FROM scope s
    LEFT JOIN journal_entry_lines l ON l.journal_entry_id = s.id
    GROUP BY s.id, s.voucher_number, s.entry_date
  ),
  -- min_amount filters on the same gross_amount the rows report: one
  -- definition, so the filter, total_count and the page cannot disagree.
  matching AS (
    SELECT * FROM candidates WHERE gross_amount >= v_min
  ),
  total AS (
    SELECT CASE WHEN v_min > 0 THEN (SELECT count(*) FROM matching)
                ELSE (SELECT count(*) FROM missing)
           END AS n
  ),
  page AS (
    SELECT * FROM matching
    ORDER BY entry_date DESC, voucher_number DESC, id DESC
    -- Without a min_amount the scope already is the page.
    LIMIT v_limit OFFSET CASE WHEN v_min > 0 THEN v_offset ELSE 0 END
  ),
  -- The rest of a page row comes from its verifikat, for the page alone.
  page_rows AS (
    SELECT p.id, je.voucher_series, p.voucher_number, p.entry_date, je.description, je.source_type, p.gross_amount
    FROM page p
    JOIN journal_entries je ON je.id = p.id
  )
  SELECT jsonb_build_object(
    'ok', true,
    'total_count', (SELECT n FROM total),
    'verifikat', coalesce(
      (SELECT jsonb_agg(
         jsonb_build_object(
           'journal_entry_id', p.id,
           'voucher_series', p.voucher_series,
           'voucher_number', p.voucher_number,
           'entry_date', p.entry_date,
           'description', p.description,
           'source_type', p.source_type,
           'gross_amount', p.gross_amount
         )
         ORDER BY p.entry_date DESC, p.voucher_number DESC, p.id DESC
       ) FROM page_rows p),
      '[]'::jsonb
    )
  )
  INTO v_result;

  RETURN v_result;
END;
$function$;
CREATE OR REPLACE FUNCTION public.write_audit_log()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_user_id     uuid;
  v_company_id  uuid;
  v_action      text;
  v_old_state   jsonb;
  v_new_state   jsonb;
  v_record_id   uuid;
  v_desc        text;
  v_session     uuid;
  v_actor_type  text;
  v_actor_label text;
  v_request     record;
BEGIN
  -- Sandbox teardown (cleanup_sandbox_user) deletes the company row itself;
  -- audit rows inserted mid-cascade would reference the vanishing company
  -- and violate audit_log_company_id_fkey. The flag is transaction-local and
  -- only set after the RPC's is_sandbox check.
  IF current_setting('nonox.sandbox_cleanup', true) = 'true' THEN
    IF TG_OP = 'DELETE' THEN
      RETURN OLD;
    END IF;
    RETURN NEW;
  END IF;

  IF TG_OP = 'DELETE' THEN
    v_old_state := to_jsonb(OLD);
    v_new_state := NULL;
    v_record_id := OLD.id;
    v_user_id := (v_old_state->>'user_id')::uuid;
    v_company_id := (v_old_state->>'company_id')::uuid;
    v_action := 'DELETE';
    v_desc := 'Deleted ' || TG_TABLE_NAME || ' record';
  ELSIF TG_OP = 'INSERT' THEN
    v_old_state := NULL;
    v_new_state := to_jsonb(NEW);
    v_record_id := NEW.id;
    v_user_id := (v_new_state->>'user_id')::uuid;
    v_company_id := (v_new_state->>'company_id')::uuid;
    v_action := 'INSERT';
    v_desc := 'Created ' || TG_TABLE_NAME || ' record';
  ELSIF TG_OP = 'UPDATE' THEN
    v_old_state := to_jsonb(OLD);
    v_new_state := to_jsonb(NEW);
    v_record_id := COALESCE(NEW.id, OLD.id);
    v_user_id := COALESCE((v_new_state->>'user_id')::uuid, (v_old_state->>'user_id')::uuid);
    v_company_id := COALESCE((v_new_state->>'company_id')::uuid, (v_old_state->>'company_id')::uuid);
    v_action := 'UPDATE';
    v_desc := 'Updated ' || TG_TABLE_NAME || ' record';

    IF TG_TABLE_NAME = 'journal_entries' THEN
      IF OLD.status = 'draft' AND NEW.status = 'posted' THEN
        v_action := 'COMMIT';
        v_desc := 'Committed journal entry ' || NEW.voucher_series || NEW.voucher_number;
      ELSIF OLD.status = 'posted' AND NEW.status = 'reversed' THEN
        v_action := 'REVERSE';
        v_desc := 'Reversed journal entry ' || OLD.voucher_series || OLD.voucher_number;
      END IF;
    END IF;

    IF TG_TABLE_NAME = 'fiscal_periods' THEN
      IF (OLD.locked_at IS NULL AND NEW.locked_at IS NOT NULL) THEN
        v_action := 'LOCK_PERIOD';
        v_desc := 'Locked fiscal period "' || NEW.name || '"';
      ELSIF (NOT OLD.is_closed AND NEW.is_closed) THEN
        v_action := 'CLOSE_PERIOD';
        v_desc := 'Closed fiscal period "' || NEW.name || '"';
      END IF;
    END IF;

    -- A party that becomes a person drops its org number, which was a
    -- personnummer (link_party_on_role_write): the trail records that it was
    -- set, never the value.
    IF TG_TABLE_NAME = 'parties'
       AND v_new_state->>'kind' = 'person'
       AND v_new_state->>'org_number' IS NULL
       AND v_old_state->>'org_number' IS NOT NULL THEN
      v_old_state := (v_old_state - 'org_number') || jsonb_build_object('org_number_set', true);
    END IF;
  END IF;

  -- A bank row whose booking moved (audit_transactions_anchor, #2407): the
  -- trail keeps what names the row and its booking, never the
  -- counterparty's identity (org number, which is a personnummer for an
  -- individual, IBAN, account) or the enrichment payload. audit_log cannot
  -- be erased, so a column that is not on this list never enters it.
  IF TG_TABLE_NAME = 'transactions' THEN
    SELECT jsonb_object_agg(e.key, e.value) INTO v_old_state
      FROM jsonb_each(v_old_state) e
     WHERE e.key = ANY (ARRAY['id', 'company_id', 'user_id', 'cash_account_id', 'date',
                              'description', 'amount', 'currency', 'journal_entry_id']);
    SELECT jsonb_object_agg(e.key, e.value) INTO v_new_state
      FROM jsonb_each(v_new_state) e
     WHERE e.key = ANY (ARRAY['id', 'company_id', 'user_id', 'cash_account_id', 'date',
                              'description', 'amount', 'currency', 'journal_entry_id']);
  END IF;

  -- WHO. The person: the session's user (#126); without a session, the
  -- person a service-role request acts for (service_request_actor); without
  -- either, the row's user_id, its owner or creator, as before. The
  -- credential: the one the RPC this runs in was handed, else the request's,
  -- else 'user'.
  v_actor_type := nullif(current_setting('nonox.actor_type', true), '');
  v_actor_label := nullif(current_setting('nonox.actor_label', true), '');
  v_session := auth.uid();
  IF v_session IS NOT NULL THEN
    v_user_id := v_session;
  ELSE
    SELECT r.user_id, r.actor_type, r.actor_label INTO v_request
      FROM public.service_request_actor() r;
    v_user_id := COALESCE(v_request.user_id, v_user_id);
    IF v_actor_type IS NULL AND v_request.actor_type IS NOT NULL THEN
      v_actor_type := v_request.actor_type;
      v_actor_label := v_request.actor_label;
    END IF;
  END IF;

  INSERT INTO public.audit_log (user_id, company_id, action, table_name, record_id, actor_id, old_state, new_state, description, actor_type, actor_label)
  VALUES (
    v_user_id, v_company_id, v_action, TG_TABLE_NAME, v_record_id, v_user_id, v_old_state, v_new_state, v_desc,
    COALESCE(v_actor_type, 'user'),
    v_actor_label
  );

  IF TG_OP = 'DELETE' THEN
    RETURN OLD;
  END IF;
  RETURN NEW;
END;
$function$;
CREATE OR REPLACE FUNCTION public.write_sie_header_audit()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_user_id     uuid;
  v_company_id  uuid;
  v_action      text;
  v_old_state   jsonb;
  v_new_state   jsonb;
  v_record_id   uuid;
  v_desc        text;
  v_session     uuid;
  v_actor_type  text;
  v_actor_label text;
  v_request     record;
BEGIN
  IF TG_OP IN ('INSERT','UPDATE') AND NEW.import_batch_id IS NOT NULL AND EXISTS (
    SELECT 1 FROM public.sie_imports WHERE id=NEW.import_batch_id AND company_id=NEW.company_id
      AND audit_mode='chunk' AND job_state IN ('running','finalizing') AND job_phase IN ('vouchers','finalize')
  ) THEN RETURN NEW; END IF;
  -- Sandbox teardown (cleanup_sandbox_user) deletes the company row itself;
  -- audit rows inserted mid-cascade would reference the vanishing company
  -- and violate audit_log_company_id_fkey. The flag is transaction-local and
  -- only set after the RPC's is_sandbox check.
  IF current_setting('nonox.sandbox_cleanup', true) = 'true' THEN
    IF TG_OP = 'DELETE' THEN
      RETURN OLD;
    END IF;
    RETURN NEW;
  END IF;

  IF TG_OP = 'DELETE' THEN
    v_old_state := to_jsonb(OLD);
    v_new_state := NULL;
    v_record_id := OLD.id;
    v_user_id := (v_old_state->>'user_id')::uuid;
    v_company_id := (v_old_state->>'company_id')::uuid;
    v_action := 'DELETE';
    v_desc := 'Deleted ' || TG_TABLE_NAME || ' record';
  ELSIF TG_OP = 'INSERT' THEN
    v_old_state := NULL;
    v_new_state := to_jsonb(NEW);
    v_record_id := NEW.id;
    v_user_id := (v_new_state->>'user_id')::uuid;
    v_company_id := (v_new_state->>'company_id')::uuid;
    v_action := 'INSERT';
    v_desc := 'Created ' || TG_TABLE_NAME || ' record';
  ELSIF TG_OP = 'UPDATE' THEN
    v_old_state := to_jsonb(OLD);
    v_new_state := to_jsonb(NEW);
    v_record_id := COALESCE(NEW.id, OLD.id);
    v_user_id := COALESCE((v_new_state->>'user_id')::uuid, (v_old_state->>'user_id')::uuid);
    v_company_id := COALESCE((v_new_state->>'company_id')::uuid, (v_old_state->>'company_id')::uuid);
    v_action := 'UPDATE';
    v_desc := 'Updated ' || TG_TABLE_NAME || ' record';

    IF TG_TABLE_NAME = 'journal_entries' THEN
      IF OLD.status = 'draft' AND NEW.status = 'posted' THEN
        v_action := 'COMMIT';
        v_desc := 'Committed journal entry ' || NEW.voucher_series || NEW.voucher_number;
      ELSIF OLD.status = 'posted' AND NEW.status = 'reversed' THEN
        v_action := 'REVERSE';
        v_desc := 'Reversed journal entry ' || OLD.voucher_series || OLD.voucher_number;
      END IF;
    END IF;

    IF TG_TABLE_NAME = 'fiscal_periods' THEN
      IF (OLD.locked_at IS NULL AND NEW.locked_at IS NOT NULL) THEN
        v_action := 'LOCK_PERIOD';
        v_desc := 'Locked fiscal period "' || NEW.name || '"';
      ELSIF (NOT OLD.is_closed AND NEW.is_closed) THEN
        v_action := 'CLOSE_PERIOD';
        v_desc := 'Closed fiscal period "' || NEW.name || '"';
      END IF;
    END IF;
  END IF;

  -- WHO, as in write_audit_log: the session's user, else the person a
  -- service-role request acts for, else the row's user_id; the credential
  -- the RPC was handed, else the request's, else 'user'.
  v_actor_type := nullif(current_setting('nonox.actor_type', true), '');
  v_actor_label := nullif(current_setting('nonox.actor_label', true), '');
  v_session := auth.uid();
  IF v_session IS NOT NULL THEN
    v_user_id := v_session;
  ELSE
    SELECT r.user_id, r.actor_type, r.actor_label INTO v_request
      FROM public.service_request_actor() r;
    v_user_id := COALESCE(v_request.user_id, v_user_id);
    IF v_actor_type IS NULL AND v_request.actor_type IS NOT NULL THEN
      v_actor_type := v_request.actor_type;
      v_actor_label := v_request.actor_label;
    END IF;
  END IF;

  INSERT INTO public.audit_log (user_id, company_id, action, table_name, record_id, actor_id, old_state, new_state, description, actor_type, actor_label)
  VALUES (
    v_user_id, v_company_id, v_action, TG_TABLE_NAME, v_record_id, v_user_id, v_old_state, v_new_state, v_desc,
    COALESCE(v_actor_type, 'user'),
    v_actor_label
  );

  IF TG_OP = 'DELETE' THEN
    RETURN OLD;
  END IF;
  RETURN NEW;
END;
$function$;
CREATE OR REPLACE FUNCTION public.write_sie_job_entries(p_company_id uuid, p_user_id uuid, p_fiscal_period_id uuid, p_entries jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
 SET statement_timeout TO '30s'
AS $function$
DECLARE
  v_bad_source text;
  v_bad_debit numeric;
  v_bad_credit numeric;
  v_inserted jsonb;
  v_sie_import_id uuid;
  v_jwt_role text := coalesce(nullif(current_setting('request.jwt.claims', true), '')::jsonb ->> 'role', '');
BEGIN
  IF p_entries IS NULL OR jsonb_typeof(p_entries) <> 'array' THEN
    RAISE EXCEPTION 'p_entries must be a JSON array';
  END IF;

  -- Tenant guard: anon/authenticated may only import into their own companies;
  -- service_role / direct access (no JWT role) bypasses for migrations and
  -- server-side maintenance paths that scope company access before calling.
  -- NULL-safe predicate (a NULL company resolves to false) per #881.
  IF v_jwt_role IN ('anon', 'authenticated')
     AND NOT public.caller_is_company_member(p_company_id) THEN
    RAISE EXCEPTION 'unauthorized: caller is not a member of company %', p_company_id
      USING ERRCODE = '42501';
  END IF;

  IF v_jwt_role IN ('anon', 'authenticated')
     AND auth.uid() IS DISTINCT FROM p_user_id THEN
    RAISE EXCEPTION 'unauthorized: p_user_id must match auth.uid()'
      USING ERRCODE = '42501';
  END IF;

  -- The fiscal period must belong to the target company: a caller could
  -- otherwise post into another company's period id (defense in depth; the
  -- header company_id/FK would still scope the rows, but fail closed here).
  IF NOT EXISTS (
    SELECT 1 FROM public.fiscal_periods
    WHERE id = p_fiscal_period_id AND company_id = p_company_id
  ) THEN
    RAISE EXCEPTION 'fiscal period % does not belong to company %', p_fiscal_period_id, p_company_id
      USING ERRCODE = '42501';
  END IF;

  -- Period identity must cover every entry date, not just the company id.
  SELECT e.value->>'sourceId' INTO v_bad_source
    FROM jsonb_array_elements(p_entries) e
    JOIN public.fiscal_periods p ON p.id = p_fiscal_period_id AND p.company_id = p_company_id
    WHERE e.value->>'date' IS NULL OR (e.value->>'date')::date NOT BETWEEN p.period_start AND p.period_end
    LIMIT 1;
  IF FOUND THEN
    RAISE EXCEPTION 'SIE journal entry % lies outside the target fiscal period', coalesce(v_bad_source,'<unknown>')
      USING ERRCODE = '22023';
  END IF;
  IF jsonb_array_length(p_entries) = 0 THEN
    RETURN jsonb_build_object(
      'inserted_entries', '[]'::jsonb,
      'skipped_duplicates', '[]'::jsonb,
      'validation_errors', '[]'::jsonb
    );
  END IF;

  -- Shape check before any write: every entry must carry a non-empty lines
  -- array. A header without lines would otherwise be skipped by the line join
  -- below and only caught by the deferred trigger at commit, which cannot
  -- name the offending source voucher.
  SELECT e.value->>'sourceId'
  INTO v_bad_source
  FROM jsonb_array_elements(p_entries) WITH ORDINALITY AS e(value, ord)
  WHERE jsonb_typeof(e.value->'lines') IS DISTINCT FROM 'array'
     OR jsonb_array_length(e.value->'lines') = 0
  ORDER BY e.ord
  LIMIT 1;

  IF FOUND THEN
    RAISE EXCEPTION 'SIE journal entry % has no lines', COALESCE(v_bad_source, '<unknown>');
  END IF;

  -- numberGap (crm#1599): the source vouchers of this entry's series the
  -- import skipped right before it. Present only with a positive count and an
  -- explanation; anything else fails the chunk before a number is reserved.
  SELECT e.value->>'sourceId'
  INTO v_bad_source
  FROM jsonb_array_elements(p_entries) WITH ORDINALITY AS e(value, ord)
  WHERE e.value ? 'numberGap'
    AND (jsonb_typeof(e.value->'numberGap') IS DISTINCT FROM 'object'
      OR coalesce(e.value->'numberGap'->>'count', '') !~ '^[1-9][0-9]{0,4}$'
      OR btrim(coalesce(e.value->'numberGap'->>'explanation', '')) = '')
  ORDER BY e.ord
  LIMIT 1;

  IF FOUND THEN
    RAISE EXCEPTION 'SIE journal entry % has an invalid numberGap', COALESCE(v_bad_source, '<unknown>')
      USING ERRCODE = '22023';
  END IF;

  -- Correction-history provenance (#2427) is caller-supplied JSON, so verify
  -- it before it becomes WORM audit trail: every sieImportId on an entry that
  -- carries #BTRANS/#RTRANS rows must be this company's own sie_imports row
  -- (a foreign or fabricated id fails closed, never silently nulled). A
  -- malformed uuid string raises on the cast, which rolls the whole import
  -- back like every other payload defect.
  SELECT c.sie_import_id
  INTO v_sie_import_id
  FROM (
    SELECT NULLIF(btrim(COALESCE(e.value->>'sieImportId', '')), '')::uuid AS sie_import_id
    FROM jsonb_array_elements(p_entries) AS e(value)
    WHERE jsonb_typeof(e.value->'corrections') = 'object'
      AND (
        (jsonb_typeof(e.value->'corrections'->'struck') = 'array'
          AND jsonb_array_length(e.value->'corrections'->'struck') > 0)
        OR (jsonb_typeof(e.value->'corrections'->'added') = 'array'
          AND jsonb_array_length(e.value->'corrections'->'added') > 0)
      )
  ) c
  WHERE c.sie_import_id IS NOT NULL
    AND NOT EXISTS (
      SELECT 1 FROM public.sie_imports si
      WHERE si.id = c.sie_import_id AND si.company_id = p_company_id
    )
  LIMIT 1;

  IF FOUND THEN
    RAISE EXCEPTION 'sie import % does not belong to company %', v_sie_import_id, p_company_id
      USING ERRCODE = '42501';
  END IF;

  -- One statement: reserve numbers per series, insert draft headers,
  -- insert their lines and their source-system correction history, and
  -- collect the inserted set in payload order.
  -- Headers are matched back to their ordinal by (series, voucher_number),
  -- which is unique within the call because each series gets a contiguous
  -- block from voucher_sequences.
  WITH src AS (
    SELECT
      e.ord,
      e.value AS entry,
      COALESCE(NULLIF(e.value->>'series', ''), 'A') AS series,
      COALESCE((e.value->'numberGap'->>'count')::integer, 0) AS gap
    FROM jsonb_array_elements(p_entries) WITH ORDINALITY AS e(value, ord)
  ),
  -- Each entry takes its own number plus the numbers its gap holds.
  counts AS (
    SELECT series, sum(1 + gap)::integer AS cnt, min(ord) AS first_ord
    FROM src
    GROUP BY series
  ),
  reserved AS (
    INSERT INTO public.voucher_sequences
      (company_id, user_id, fiscal_period_id, voucher_series, last_number)
    SELECT p_company_id, p_user_id, p_fiscal_period_id, c.series, c.cnt
    FROM counts c
    ORDER BY c.first_ord
    ON CONFLICT (company_id, fiscal_period_id, voucher_series)
    DO UPDATE SET
      last_number = public.voucher_sequences.last_number + EXCLUDED.last_number,
      updated_at = now()
    RETURNING voucher_series, last_number
  ),
  numbered AS (
    SELECT
      s.ord,
      s.entry,
      s.series,
      s.gap,
      (r.last_number - c.cnt
        + sum(1 + s.gap) OVER (PARTITION BY s.series ORDER BY s.ord
            ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW))::integer AS voucher_number
    FROM src s
    JOIN counts c ON c.series = s.series
    JOIN reserved r ON r.voucher_series = s.series
  ),
  headers AS (
    INSERT INTO public.journal_entries (
      user_id,
      company_id,
      fiscal_period_id,
      voucher_number,
      voucher_series,
      entry_date,
      description,
      source_type,
      source_voucher_series,
      source_voucher_number,
      status,
      committed_at, import_batch_id, source_ordinal, source_content_hash
    )
    SELECT
      p_user_id,
      p_company_id,
      p_fiscal_period_id,
      n.voucher_number,
      n.series,
      (n.entry->>'date')::date,
      n.entry->>'description',
      COALESCE(NULLIF(n.entry->>'sourceType', ''), 'import'),
      NULLIF(n.entry->>'sourceSeries', ''),
      CASE
        WHEN n.entry ? 'sourceNumber' AND n.entry->>'sourceNumber' IS NOT NULL
        THEN (n.entry->>'sourceNumber')::integer
        ELSE NULL
      END,
      'draft',
      NULL, (n.entry->>'sieImportId')::uuid, (n.entry->>'sourceOrdinal')::integer,
      encode(extensions.digest((n.entry - 'sieImportId' - 'sourceOrdinal' - 'numberGap')::text, 'sha256'), 'hex')
    FROM numbered n
    ORDER BY n.ord
    RETURNING id, voucher_series, voucher_number
  ),
  placed AS (
    SELECT n.ord, n.entry, n.series, n.voucher_number, h.id
    FROM numbered n
    JOIN headers h
      ON h.voucher_series = n.series
     AND h.voucher_number = n.voucher_number
  ),
  lines AS (
    INSERT INTO public.journal_entry_lines (
      journal_entry_id,
      account_number,
      account_id,
      debit_amount,
      credit_amount,
      currency,
      line_description,
      sort_order,
      dimensions
    )
    SELECT
      p.id,
      l.value->>'account_number',
      CASE
        WHEN l.value ? 'account_id' AND l.value->>'account_id' IS NOT NULL
        THEN (l.value->>'account_id')::uuid
        ELSE NULL
      END,
      COALESCE((l.value->>'debit_amount')::numeric, 0),
      COALESCE((l.value->>'credit_amount')::numeric, 0),
      COALESCE(NULLIF(l.value->>'currency', ''), 'SEK'),
      NULLIF(l.value->>'line_description', ''),
      COALESCE((l.value->>'sort_order')::integer, 0),
      COALESCE(l.value->'dimensions', '{}'::jsonb)
    FROM placed p
    CROSS JOIN LATERAL jsonb_array_elements(p.entry->'lines') WITH ORDINALITY AS l(value, ord)
    ORDER BY p.ord, l.ord
    RETURNING journal_entry_id
  ),
  -- Source-system correction history (#2427). The SIE file's #BTRANS
  -- (struck) and #RTRANS (added) rows for a voucher land as ONE rättelselogg
  -- row with source='sie_import': the same snapshot shape
  -- correct_entry_lines_inline writes, so the verifikat page and
  -- behandlingshistoriken render it unchanged. Never booked as lines; the
  -- ledger above is built from #TRANS only.
  corrected AS (
    SELECT
      p.id,
      p.entry,
      CASE WHEN jsonb_typeof(p.entry->'corrections'->'struck') = 'array'
           THEN p.entry->'corrections'->'struck' ELSE '[]'::jsonb END AS struck,
      CASE WHEN jsonb_typeof(p.entry->'corrections'->'added') = 'array'
           THEN p.entry->'corrections'->'added' ELSE '[]'::jsonb END AS added
    FROM placed p
    WHERE jsonb_typeof(p.entry->'corrections') = 'object'
  ),
  history AS (
    INSERT INTO public.journal_entry_rattelse_log (
      company_id,
      journal_entry_id,
      rattelse_type,
      struck_lines,
      added_lines,
      actor,
      source,
      sie_import_id,
      external_signature
    )
    SELECT
      p_company_id,
      c.id,
      'lines',
      public.sie_correction_snapshots(c.id, c.struck),
      public.sie_correction_snapshots(c.id, c.added),
      NULL,
      'sie_import',
      NULLIF(btrim(COALESCE(c.entry->>'sieImportId', '')), '')::uuid,
      NULLIF(btrim(COALESCE(c.entry->'corrections'->>'signature', '')), '')
    FROM corrected c
    WHERE jsonb_array_length(c.struck) > 0 OR jsonb_array_length(c.added) > 0
    RETURNING journal_entry_id
  ),
  -- The numbers a gap held, documented where the year-end check reads them
  -- (BFNAR 2013:2, the same table a cancelled draft's number lands in).
  held_numbers AS (
    INSERT INTO public.voucher_gap_explanations
      (company_id, user_id, fiscal_period_id, voucher_series, gap_start, gap_end, explanation)
    SELECT p_company_id, p_user_id, p_fiscal_period_id, n.series,
      n.voucher_number - n.gap, n.voucher_number - 1,
      left(btrim(n.entry->'numberGap'->>'explanation'), 500)
    FROM numbered n
    WHERE n.gap > 0
    ON CONFLICT (company_id, fiscal_period_id, voucher_series, gap_start, gap_end) DO NOTHING
    RETURNING id
  )
  SELECT jsonb_agg(
    jsonb_build_object(
      'id', p.id,
      'sourceId', p.entry->>'sourceId',
      'sourceOrdinal', (p.entry->>'sourceOrdinal')::integer,
      'series', p.series,
      'voucherNumber', p.voucher_number,
      'sourceType', COALESCE(NULLIF(p.entry->>'sourceType', ''), 'import')
    )
    ORDER BY p.ord
  )
  INTO v_inserted
  FROM placed p;

  -- Per-voucher balance enforcement (hard rule #3), one aggregate over the
  -- rows this call inserted. RAISE names the source voucher; the deferred
  -- check_balance_on_posted_insert would only name the new id.
  SELECT
    h."sourceId",
    COALESCE(sum(l.debit_amount), 0),
    COALESCE(sum(l.credit_amount), 0)
  INTO v_bad_source, v_bad_debit, v_bad_credit
  FROM jsonb_to_recordset(v_inserted) AS h(id uuid, "sourceId" text, "voucherNumber" integer)
  JOIN public.journal_entry_lines l ON l.journal_entry_id = h.id
  GROUP BY h.id, h."sourceId", h."voucherNumber"
  HAVING round(COALESCE(sum(l.debit_amount), 0), 2) <> round(COALESCE(sum(l.credit_amount), 0), 2)
      OR round(COALESCE(sum(l.debit_amount), 0), 2) <= 0
  ORDER BY h."voucherNumber"
  LIMIT 1;

  IF FOUND THEN
    RAISE EXCEPTION 'SIE journal entry % is unbalanced (debit %, credit %)',
      COALESCE(v_bad_source, '<unknown>'), v_bad_debit, v_bad_credit;
  END IF;

  -- Keep the ordinary draft -> posted invariant on every supported schema.
  -- Both this update and the reserved numbers roll back with the chunk.
  -- The commit stamp: HOW is 'migration' (history brought in from a file or
  -- another system), WHO the actor import_sie_chunk set for this transaction
  -- (the user, key or OAuth client that submitted the import), else NULL.
  UPDATE public.journal_entries SET status = 'posted',
      commit_method = 'migration',
      committed_actor_type = nullif(current_setting('nonox.actor_type', true), ''),
      committed_actor_label = nullif(current_setting('nonox.actor_label', true), '')
    WHERE id IN (SELECT (e->>'id')::uuid FROM jsonb_array_elements(v_inserted) e);

  RETURN jsonb_build_object(
    'inserted_entries', COALESCE(v_inserted, '[]'::jsonb),
    'skipped_duplicates', '[]'::jsonb,
    'validation_errors', '[]'::jsonb
  );
END;
$function$;

-- Triggers.
CREATE OR REPLACE TRIGGER guard_counterparty_setoff_voucher_lines BEFORE INSERT OR UPDATE ON public.journal_entry_lines FOR EACH ROW WHEN ((current_setting('nonox.allow_line_rattelse'::text, true) = 'true'::text)) EXECUTE FUNCTION guard_counterparty_setoff_voucher_lines();
CREATE OR REPLACE TRIGGER guard_customer_loss_voucher_lines BEFORE INSERT OR UPDATE ON public.journal_entry_lines FOR EACH ROW WHEN ((current_setting('nonox.allow_line_rattelse'::text, true) = 'true'::text)) EXECUTE FUNCTION guard_customer_loss_voucher_lines();

-- Comments.
COMMENT ON FUNCTION public.audit_employee_pay_basis() IS 'Behandlingshistorik for employees (nonox#30): writes the pay-basis columns and the name, old and new, to audit_log on INSERT and on an UPDATE that changes one of them. Never the personnummer, bank account, address or contact details. Actor as write_audit_log().';
COMMENT ON FUNCTION public.booking_review_entry_parties(pg_catalog.uuid,pg_catalog.uuid) IS 'The counterparties a draft books, as hard blocks judge them: bank rows, supplier invoices, Inkorg items, and an expense claim seller when its reading names one. The claimant is never a counterparty. nonox#166.';
COMMENT ON FUNCTION public.claim_salary_run_booking(pg_catalog.uuid,pg_catalog.uuid) IS 'Claim a paid salary run for booking. Returns the claim token, or NULL when the run is not paid or another live booking holds it. A claim older than 15 minutes, without a timestamp, or stamped in the future is stale and is taken over (nonox#3251).';
COMMENT ON FUNCTION public.collections_rebook_release(pg_catalog.uuid,pg_catalog.uuid) IS 'Collections rebook step 2: for a collected payment whose C voucher a posted storno reversed, delete its collections payment row (inside the nonox.collections_rebook window) and put it back to pending. Service role only.';
COMMENT ON FUNCTION public.get_account_budget_line_counts(pg_catalog.uuid) IS 'Budget lines per account of the company: an account a budget uses is not deleted as unused. nonox#134.';
COMMENT ON FUNCTION public.get_account_month_actuals(pg_catalog.uuid,pg_catalog.uuid,pg_catalog.date,pg_catalog.date,pg_catalog.jsonb) IS 'Booked result per resultatkonto (3000-8999) and month of one räkenskapsår, debit minus credit, without the year-end chain (the resultatrapport''s exclusions). Reads ledger_account_days once built, the journal lines otherwise. nonox#134.';
COMMENT ON FUNCTION public.get_budget_line_sums(pg_catalog.uuid,pg_catalog.uuid,pg_catalog.date,pg_catalog.date,pg_catalog.jsonb,boolean,boolean,pg_catalog.text) IS 'A budget''s amounts summed per account (and month, and code of one dimension), SIE sign, for a window of months and a dimension filter (containment, or the exact tag). The grid''s summed view and the reports'' Budget columns. nonox#134.';
COMMENT ON FUNCTION public.guard_fiscal_period_redate_budgets() IS 'New fiscal period dates may not leave a budget month outside the year (redate_fiscal_period checks first; this guards a direct UPDATE). nonox#134.';
COMMENT ON FUNCTION public.invoice_number_series_position(pg_catalog.uuid,pg_catalog.text,bigint,boolean) IS 'Where a company''s own invoice series stands for a given prefix and counter: next_value is the first value from the counter on that no invoice uses, highest_value the highest value in the series (NoNox''s own year-style numbers from before 2026-05-11 left out), width the digits of the highest number as written (3 when the series has none), which the next number is padded to. Internal: called by generate_invoice_number and invoice_number_series_status.';
COMMENT ON FUNCTION public.reopen_closed_fiscal_year(pg_catalog.uuid,pg_catalog.uuid,pg_catalog.text,boolean,pg_catalog.uuid) IS 'Owner-only reopen of a fiscal year closed with a year-end run in NoNox, while its årsredovisning has no legal weight (no submission, no signature, not registered at Bolagsverket per a fresh TIC snapshot). Supersedes a ready_for_signature version, opens and unlocks the year, resets the next year''s continuity flag and writes the confirmation to audit_log. The engine then reverses the closing entry, the next year''s IB and omföring, and the currency revaluation by storno, and detaches closing_entry_id. p_user_id honored only for service_role callers.';
COMMENT ON FUNCTION public.request_trace_id() IS 'The W3C trace-id (32 lowercase hex) of the PostgREST request a statement runs in, from its x-nonox-trace header (src/lib/supabase/trace-header.ts). NULL outside a request, without the header, or when the value is not a trace-id. A correlation hint, never an identity. The default of audit_log.trace_id.';
COMMENT ON FUNCTION public.resolve_link_basis(pg_catalog.text,pg_catalog.text) IS 'The link_basis a SQL link writer records: its door basis (user_confirmed, user_created, a rule_* value, import_carried_over or system_derived) resolved against the actor (p_actor_type, else the nonox.actor_type setting): a person-shaped door becomes client_asserted on a machine credential and system_derived on cron or system. Mirrors resolveLinkBasis in src/lib/links/link-basis.ts without the pending-operation scope. Never raises; NULL for a value outside the door vocabulary (20261016180100).';
COMMENT ON FUNCTION public.service_request_actor() IS 'Who a service-role PostgREST request acts for, from its x-nonox-actor header (src/lib/supabase/actor-header.ts): the person (user_id), the credential type and its label. All NULL for any other role, without the header, or when the header cannot be read. Asserted by the application server, read by write_audit_log and write_sie_header_audit.';
COMMENT ON FUNCTION public.upsert_budget_lines(pg_catalog.uuid,pg_catalog.jsonb) IS 'Atomic budget grid save: writes every cell of p_lines (amount 0 removes the cell) or none, under a lock on the budget, after the refusals of upsert_budget_lines_preview. nonox#134.';
COMMENT ON FUNCTION public.upsert_budget_lines_preview(pg_catalog.uuid,pg_catalog.jsonb) IS 'The budget grid save''s refusals (archived budget, account outside the kontoplan, month outside the räkenskapsår, a repeated cell) and its counts, without writing: the dry run, and the first step of upsert_budget_lines. nonox#134.';
COMMENT ON COLUMN public.accrual_schedules.source_kind IS 'invoice for a plan created from an invoice line; manual for a plan created from a posted verifikat or an opening balance. nonox#164.';
COMMENT ON COLUMN public.annual_report_profiles.previous_year_framework IS 'Framework of the previous årsredovisning when NoNox cannot tell (k2, k3, none). Drives the K3 first-year check.';
COMMENT ON COLUMN public.assets.opening_accumulated_depreciation IS 'Ackumulerad avskrivning booked before the asset entered NoNox (e.g. in a previous system), per opening_depreciation_date. Never posted by NoNox: the amount is already in the imported 12x9 balance.';
COMMENT ON COLUMN public.collection_cases.provider_case_ref IS 'The provider''s opaque case handle. The only clear copy: the hosted service stores a hash.';
COMMENT ON COLUMN public.collection_connections.connection_handle IS 'The provider''s opaque handle for the company, sent as X-Connector-Connection. The only clear copy: the hosted service stores a hash.';
COMMENT ON COLUMN public.company_settings.agent_memory_requires_approval IS 'When true, a fact an agent saves (nonox_remember_fact) waits as a remember_fact pending operation for a person''s approval. Set by an owner or admin in the app only.';
COMMENT ON COLUMN public.company_settings.agent_questions_allowed IS 'Whether NoNox''s question agent may ask the company about its books, in the app and on WhatsApp. Set by an owner or admin in the app only.';
COMMENT ON COLUMN public.company_settings.direct_booking_enabled IS 'One click on a bank row''s suggestion books it without a review when the direct-booking policy allows it (default true). False: every suggestion, on the bank rows and in the Inkorg, opens its review first (nonox#130).';
COMMENT ON COLUMN public.company_settings.reminders_automatic_at IS 'When automatic reminder sending was turned on (NULL: each day''s batch waits for approval). Set by NoNox only; cleared when reminders are turned off.';
COMMENT ON COLUMN public.employee_opening_balances.opening_advance_vacation_debt IS 'Förskottsskuld in SEK at cutover (Semesterlagen 29 a §). Report only: shown as its own row on the vacation-liability report and subtracted from the net liability. Never booked by NoNox.';
COMMENT ON COLUMN public.journal_entry_rattelse_log.source IS 'user: rättelse made in NoNox (actor set). sie_import: correction history carried by the imported SIE file (#BTRANS/#RTRANS), actor NULL.';
COMMENT ON COLUMN public.pending_operation_bankid_links.outcome IS 'committed or rejected: the proposal was decided through this link. refused: the commit refused it (outcome_code says why) and the proposal waits for a person in NoNox.';
COMMENT ON COLUMN public.pending_operations.batch_id IS 'Set by nonox_stage_across_companies so operations staged for several companies in one call can be listed and approved as one batch. NULL for every other staging path. Never used for authorization: membership is checked per row through company_id.';
COMMENT ON COLUMN public.skatteverket_api_audit_log.auth_mode IS 'Credentials the call ran on: user (a person''s own BankID session) or system (NoNox''s organisation certificate, as ombud). NULL: recorded before the column existed (2026-11-08).';
COMMENT ON COLUMN public.supplier_payee_confirmations.decided_by IS 'The person who decided: a web session, or the person who approved the staged nonox_confirm_supplier_payee in NoNox. Never an API key alone.';
COMMENT ON COLUMN public.vat_check_reviews.actor IS 'The person who marked or withdrew the review: a web session, or the person who approved the staged nonox_mark_vat_check_reviewed. Never an API key alone.';
COMMENT ON COLUMN public.vat_momsredovisning_marks.actor IS 'The person who marked or withdrew on the Moms page, or who approved an agent''s staged mark or withdrawal (nonox_mark_not_momsredovisning, nonox_withdraw_not_momsredovisning; approved in the chat, the API key''s owner). The server writes the row after the checks in lib/vat/momsredovisning-marks.ts.';
COMMENT ON TABLE public.booking_review_rules IS 'Hard blocks (nonox#130): a booking of a bank row that a rule matches is never booked without a person''s review, on any path. One row per version; never changed in place or deleted, only archived. Written by save_booking_review_rule and archive_booking_review_rule, which log to audit_log for behandlingshistorik (BFNAR 2013:2 p. 9.16).';
COMMENT ON TABLE public.brands IS 'A brand is a byrå team''s white-label identity: the domain the app is served on, the app name, logo, brand color (chrome tone derived unless chrome_color overrides it), font pair from the curated menu, and the email sender identity. Exactly one brand per team (unique team_id) and one mutable domain per brand (unique domain). Row presence means live: there is no active flag; preview happens by pointing domain at a controlled subdomain, go-live is one UPDATE, and deleting the row reverts the team''s companies to the canonical NoNox appearance. Rows are ops-managed via the service role in v1; team members have read-only visibility.';
COMMENT ON TABLE public.budgets IS 'Named budget versions per räkenskapsår (nonox#134). Planning data, not räkenskapsinformation: deleted freely. At most one default per year.';
COMMENT ON TABLE public.collection_connections IS 'One live row per company: the collections connection through the hosted version of NoNox. Provider-neutral; the provider''s name comes from the hosted catalogue.';
COMMENT ON TABLE public.invoice_underlag IS 'Archived documents a customer invoice rests on (e.g. the wholesaler invoices behind invoiced material). A reference only: the document keeps its own verifikat link, and nothing here is sent to the customer (nonox#42).';
COMMENT ON TABLE public.pending_operation_bankid_links IS 'BankID links for proposals only a person may approve (/godkann/<token>): a row per token, made when it is first opened; valid at least 72 hours, one decision, made with the BankID of someone who may approve the proposal in NoNox. The token is an HMAC of the proposal and the expiry, never stored. Service role only.';
COMMENT ON TABLE public.pos_connections IS 'Point-of-sale venues a company has connected through the hosted version of NoNox (pos family). Ended, never deleted: the days point here.';
COMMENT ON TABLE public.spend_connections IS 'Company card and spend platforms a company has connected through the hosted version of NoNox (spend family). Ended, never deleted: the expenses point here.';
COMMENT ON TRIGGER audit_skattekonto_transactions_link ON public.skattekonto_transactions IS 'Behandlingshistorik (nonox#50): who linked, unlinked, ignored or restored a skattekonto row, and when. Fires only when journal_entry_id or is_ignored changes; the sync''s own updates write nothing.';

-- Seeded registry rows (agent_atom_registry): only where the stored text is still exactly the seeded original, so an edited row is left alone.
UPDATE agent_atom_registry SET body = $nx$---
name: swedish-payroll
description: Swedish payroll (lön & arbetsgivaravgifter) compliance reference for developers building payroll or accounting software. Covers arbetsgivardeklaration (AGI), sociala avgifter (31.42% and age reductions), skatteavdrag (skattetabell, jämkning), förmånsbeskattning (bilförmån, kostförmån, friskvårdsbidrag), semesterlön and semesterlöneskuld (procentregeln, sammalöneregeln, BAS 2920/7090), OB-tillägg and övertid, traktamente, milersättning, utlägg vs kostnadsersättning, F-skatt, A-skatt and FA-skatt, BAS 7xxx accounts, nettolöneavdrag vs bruttolöneavdrag, löneväxling, and sjuklön (karensavdrag, Försäkringskassan day 15+). Trigger on any Swedish payroll compliance question or mention of these terms, lön, lönehantering, payroll or övertidsersättning. Also trigger when the user asks how to book salary, employer contributions, vacation pay or sick pay, or when implementing payroll calculations, AGI XML generation or tax table lookups. A developer compliance oracle, not an end-user payroll guide.
---

# Swedish Payroll Compliance

Developer-facing compliance reference for building Swedish payroll software. This skill answers questions about statutory rates, filing obligations, benefit valuations, BAS account mappings, and calculation logic so you can verify your implementation is correct.

## How to use this skill

This skill has a router structure. The SKILL.md contains the most critical rules and rates you need constantly. Detailed reference material lives in `references/`. Read the relevant reference file when you need depth on a specific area.

### Reference files

| File | When to read |
|---|---|
| `references/agi-filing.md` | Questions about arbetsgivardeklaration (AGI), XML schema, field codes (fältkoder), filing deadlines, corrections, penalties, Skatteverket API submission |
| `references/social-charges.md` | Questions about arbetsgivaravgifter component breakdown, age-based reductions, egenavgifter, växa-stöd, forskningsavdrag, youth discount, thresholds (PBB/IBB/SGI) |
| `references/tax-tables.md` | Questions about skatteavdrag, skattetabeller, column system, jämkning, sidoinkomst, statlig inkomstskatt brytpunkt, Skatteverket tax table data format |
| `references/benefits.md` | Questions about förmånsbeskattning: bilförmån (all 3 formula generations, miljöbil reductions), kostförmån, friskvård, KPO, telefon/internet, bostadsförmån |
| `references/vacation-pay.md` | Questions about semesterlön, semesterlöneskuld, procentregeln, sammalöneregeln, semestertillägg, sparade dagar, intjänandeår, BAS 2920/7090 accounting, deltid and fewer than five workdays a week (nettometoden, Semesterlagen 12 a §) |
| `references/ob-overtime.md` | Questions about OB-tillägg, övertid, Arbetstidslagen limits, CBA divisors, mertid, kompensationsledighet |
| `references/travel-expenses.md` | Questions about traktamente (domestic/international), tremånadersregeln, meal reductions, utlägg vs kostnadsersättning, milersättning, körjournal |
| `references/f-skatt.md` | Questions about F-skatt vs A-skatt vs FA-skatt, verification workflow, employer liability, Skatteverket Företagsuppgifter API |
| `references/bas-7xxx.md` | Questions about BAS kontoplan 7xxx salary accounts, balance sheet accounts (2710/2730/2920), standard monthly journal entry flow |
| `references/deductions-lonevaxling.md` | Questions about nettolöneavdrag vs bruttolöneavdrag processing order, löneväxling (1.058 factor), pension deductibility caps |
| `references/sick-pay.md` | Questions about sjuklön, karensavdrag calculation, day 2-14 at 80%, läkarintyg, återinsjuknande, Försäkringskassan day 15+, högkostnadsskydd |

Read multiple reference files when a question spans domains (common).

## Core rates and rules (always in context)

### Arbetsgivaravgifter: 31.42%

Total rate unchanged since 2009. Calculated on full gross salary + taxable benefits with no cap. Age tiers:

| Birth year condition | Rate |
|---|---|
| Born 1937 or earlier | 0% |
| Born 1938-1958 (2025 and 2026) | 10.21% (only ålderspensionsavgift) |
| Standard (all others) | 31.42% |
| Temporary youth (Apr 2026 to Sep 2027) | 20.81% on salary up to 25,000 SEK/month (Lag 2026:100; compensation paid Apr 1, 2026 to Sep 30, 2027). Eligible: vid årets ingång fyllt 18, inte 23 (i.e. age 18-22 at Jan 1; born 2003-2007 in 2026, 2004-2008 in 2027). NOT during-year age: Skatteverket rejects 23-year-olds at year start. Source: Prop. 2025/26:66 |

No avgifter required if total annual compensation from one employer < 1,000 SEK.

### AGI filing deadline

12th of month following pay period (17th in Jan/Aug for turnover ≤40 MSEK). Late = 625 SEK; 1,250 SEK if the declaration was due under a föreläggande (SFL 48:6).

### Skatteavdrag lookup chain

kommun → total skattesats → round to table number (29-42) → select column (1-6 by employee category) → look up gross salary bracket → withholding amount. Sidoinkomst: flat 30%.

### Semesterlön

Procentregeln: 12% of semesterlönegrundande income. Sammalöneregeln: regular pay + 0.43% semestertillägg per day (many CBAs use 0.8%). Intjänandeår: Apr 1 - Mar 31 by law (often calendar year via CBA).

### Sjuklön (day 1-14)

Karensavdrag = 20% of one week's sjuklön (80% of weekly pay). Day 2-14: 80% of lost pay. Läkarintyg from day 8. Återinsjuknande within 5 days = same period continues.

### Traktamente (domestic)

2024-2025: 290 SEK/hel dag. 2026: 300 SEK/hel dag. Halv dag = 50%. After 3 months same location: 70%. After 2 years: 50%.

### Key thresholds 2026

| Parameter | Value |
|---|---|
| Prisbasbelopp (PBB) | 59,200 SEK |
| Inkomstbasbelopp (IBB) | 83,400 SEK |
| Max PGI (7.5 × IBB) | 625,500 SEK |
| Pension ceiling (8.07 × IBB) | 673,038 SEK |
| SGI ceiling (10 × PBB) | 592,000 SEK |
| Friskvård tax-free cap | 5,000 SEK/year |
| Milersättning (own car) | 25 SEK/mil |
| Statlig skatt skiktgräns | 643,000 SEK/year |
| Statlig skatt brytpunkt | 660,400 SEK/year |

### BAS 7xxx quick reference

| Range | Category |
|---|---|
| 7010-7090 | Löner kollektivanställda + semester |
| 7210-7290 | Löner tjänstemän/företagsledare + semester |
| 7321-7332 | Traktamente + bilersättningar |
| 7381-7385 | Förmåner (bostad, kost, bil) |
| 7410-7460 | Pensionskostnader |
| 7510-7533 | Arbetsgivaravgifter + SLP |
| 7571-7699 | Försäkringar + övriga personalkostnader |

### Standard monthly journal entries

1. Gross salary: Debit 7210 / Credit 2710 (tax) + Credit 1930 (net pay)
2. Employer avgifter: Debit 7510 / Credit 2731 (Avräkning lagstadgade sociala avgifter; this codebase's convention, cleared by the skattekonto AGI draw. 2730 is the group account: a legitimate simplification, but never mix the two within one company, see issue #1870. The accrual account is 2940, not 2731.)
3. Vacation accrual: Debit 7290 / Credit 2920
4. Avgifter on accrual: Debit 7519 / Credit 2940
5. Pension premiums: Debit 7410 / Credit 2440/2740
6. SLP on pensions: Debit 7533 / Credit 2514

### Processing order for gross-to-net

bruttolöneavdrag → förmånsvärden (reduced by nettolöneavdrag) → tax base → skattetabell lookup → net pay → nettolöneavdrag → utbetalat belopp. Arbetsgivaravgifter calculated on gross after bruttolöneavdrag but before nettolöneavdrag.

### Löneväxling factor

For every 1 SEK salary reduction: pension contribution = 1.058 SEK. Flag if post-reduction salary drops below ~56,087 SEK/month (8.07 × IBB / 12 for 2026).

### F-skatt verification

A-skatt: withhold tax + pay avgifter. F-skatt: neither. FA-skatt: split. No F-skatt stated: withhold 30% + full avgifter. Verify via Skatteverket before first payment.

## Rate update schedule

Rates shift annually with PBB, IBB, and SLR. Subscribe to Skatteverket's annual publications each December. Bilförmån formulas use SLR from November 30 of prior year (floor 0.50%). Kostförmån tied to PBB. Traktamente normalbelopp published annually. PBB 2027: 59,600 SEK, set by the government in September 2026.

---

## Loadable references

The reference files named above are NOT included in this body. When a question genuinely needs that depth, load the specific one on demand with `nonox_load_skill`, and only then:

- `references/agi-filing.md` → `nonox_load_skill("horizontal/swedish-payroll/agi-filing")`: Arbetsgivardeklaration (AGI) Filing
- `references/bas-7xxx.md` → `nonox_load_skill("horizontal/swedish-payroll/bas-7xxx")`: BAS Kontoplan 7xxx: Salary Account Mapping
- `references/benefits.md` → `nonox_load_skill("horizontal/swedish-payroll/benefits")`: Förmånsbeskattning (Benefit Taxation)
- `references/deductions-lonevaxling.md` → `nonox_load_skill("horizontal/swedish-payroll/deductions-lonevaxling")`: Nettolöneavdrag vs Bruttolöneavdrag and Löneväxling
- `references/f-skatt.md` → `nonox_load_skill("horizontal/swedish-payroll/f-skatt")`: F-skatt vs A-skatt
- `references/ob-overtime.md` → `nonox_load_skill("horizontal/swedish-payroll/ob-overtime")`: OB-tillägg and Övertid (Unsocial Hours and Overtime)
- `references/sick-pay.md` → `nonox_load_skill("horizontal/swedish-payroll/sick-pay")`: Sjuklön (Sick Pay)
- `references/social-charges.md` → `nonox_load_skill("horizontal/swedish-payroll/social-charges")`: Sociala avgifter (Arbetsgivaravgifter)
- `references/tax-tables.md` → `nonox_load_skill("horizontal/swedish-payroll/tax-tables")`: Skatteavdrag (Tax Tables)
- `references/travel-expenses.md` → `nonox_load_skill("horizontal/swedish-payroll/travel-expenses")`: Traktamente and Utlägg
- `references/vacation-pay.md` → `nonox_load_skill("horizontal/swedish-payroll/vacation-pay")`: Semesterlöneskuld (Vacation Pay)
$nx$::text WHERE id = 'horizontal/swedish-payroll' AND md5(body::text) = '87694b298e5d3a69f5dd080fb36620e4';
UPDATE agent_atom_registry SET body = $nx$# Regulatory Changes 2024-2026

Recent and upcoming changes to Swedish accounting law, tax rules, and reporting requirements. Organized chronologically.

---

<!-- toc -->
**Contents**

- [Already in effect](#already-in-effect)
- [Effective 1 January 2026](#effective-1-january-2026)
- [Effective 1 April 2026](#effective-1-april-2026)
- [Effective 1 July 2026](#effective-1-july-2026)
- [On the horizon (2027+)](#on-the-horizon-2027)

<!-- /toc -->

## Already in effect

### 1 July 2024: Pappersfritt bokföring (SFS 2024:342)
**BFL 7 kap 1-7 §§ amended.**
- No longer required to keep paper originals after digitization (7 kap 6§)
- Applies retroactively to material digitized before 1 July 2024
- The digital copy must be a faithful reproduction
- Must still preserve for 7 years
- Electronic documents must be kept in the format and with the content they had when received or compiled (7 kap 1§ 3 st)
- Electronic records may be stored in another EU country, or a non-EU country with equivalent mutual-assistance instruments, if the location is reported to Skatteverket, authorities get immediate electronic access and a printout can be made in Sweden (7 kap 3a§); otherwise a permit is needed (7 kap 4§)
- BFNAR 2024:1 (applies from 16 September 2024) updated BFNAR 2013:2 to match: backups stored separately from the original (8.2); downloaded and self-created information saved in the format in which it is meant to be presented (7.3, 7.5); a paper document kept abroad may be destroyed there once its information has been transferred (8.5A)
- **Software implication**: receipt OCR/scanning is now the primary archival path, not supplementary. Your digitization workflow must ensure completeness and immutability.

### 1 January 2025: Momsregistreringsgräns höjd
- Threshold raised from **80 000 kr → 120 000 kr** (ML 18 kap 4§, Lag 2024:942, prop. 2023/24:149, riksdagsbeslut hösten 2024). Measured per calendar year: the exemption applies if årsomsättningen inom landet does not exceed 120 000 kr in the current calendar year **and** did not exceed it in either of the two preceding calendar years. It ends from the point the limit is exceeded during the year (18 kap 11§). Den **80 000 kr-gränsen var den föregående höjningen 1 juli 2022** (från 30 000 kr): inte den nuvarande.
- Companies within these limits need not register for moms (an already registered company must apply to Skatteverket to use the exemption, 18 kap 9§)
- Can still register voluntarily
- **Software implication**: update validation logic for momsregistrering recommendations to use 120 000 kr threshold from 2025-01-01.

### 1 January 2025: AGI föräldraledighet/VAB
- Employers must report monthly to Skatteverket when employees take föräldraledighet or vård av sjukt barn (VAB)
- Reported as part of arbetsgivardeklaration
- **Software implication**: add föräldraledighet/VAB fields to AGI submission.

---

## Effective 1 January 2026

### 3:12-reglerna reformed
Major overhaul of fåmansföretagsreglerna:

**New gränsbelopp calculation (3 components)** per SFS 2025:1361:
1. Grundbelopp: **4 IBB av föregående inkomstår** = för inkomstår 2026: 4 × IBB(2025) = **4 × 80 600 = 322 400 kr**, divided equally among shares. (För inkomstår 2027 används IBB 2026 = 83 400.)
2. Lönebaserat utrymme: 50 % × (delägarens andel av löneunderlag − 8 IBB per delägare). 8 IBB beräknas på samma föregående år som grundbeloppet: för inkomstår 2026 är 8 IBB = 8 × 80 600 = **644 800 kr per delägare**. Max: 50 × egen/närstående lön.
3. Ränta på omkostnadsbelopp: statslåneränta + 9 % on omkostnadsbelopp > 100 000 kr. För inkomstår 2026: SLR 2,55 % + 9 % = 11,55 %.

**Key changes:**
- Löneuttagskravet slopat (no minimum salary requirement for inkomstår 2026)
- Replaced by löneavdrag: 8 IBB per delägare subtracted från delägarens andel av löneunderlaget
- 4-procentsspärren borta: all delägare can use löneunderlag regardless of ownership share
- Karenstid shortened from 5 to 4 years
- Ränteuppräkning of sparat utdelningsutrymme abolished
- Index- och kapitalunderlagsreglerna phased out (can still be used until 2029 for old shares)

**Software implication**: K10-blanketten for inkomstår 2026 (filed spring 2027) uses new rules. If your software calculates utdelningsutrymme, the entire calculation engine needs rebuilding.

### K2/K3 changes (BFN decision June 2025)
Applies to räkenskapsår starting after 31 December 2025 (i.e., 2026 calendar year onwards). Nystartade företag starting after 30 June 2025 with förlängt first räkenskapsår ending 31 Dec 2026 or later must apply new rules immediately.

**Excluded from K2 regardless of size (must use K3):**
- Bostadsrättsföreningar and bostadsföreningar
- Companies with one or more filialer abroad
- Companies with direct holdings of kryptotillgångar (occasional use as a means of payment excepted)
- Companies that acquired goods or services against aktierelaterade ersättningar
- Companies with issued skuldebrev that can be settled in egetkapitalinstrument, or similar sammansatta finansiella instrument

**Excluded only for companies outside the lättnadsregel** (those exceeding more than one of: > 3 anställda, > 1.5 MSEK balansomslutning, > 3 MSEK nettoomsättning, in each of the last two years):
- Byggnader generate >= 75% of nettoomsättning
- A material uppskjuten skatteskuld
- A company already on K2 that is only occasionally caught by these two may stay on K2

**Other K2 changes (BFNAR 2025:2):**
- Periodisering: gränsbeloppet raised to 7 000 kr per post (2.4, previously 5 000 kr); förskott under 7 000 kr (2.4A); no simplification if the combined effect is material (2.4B). The rule for recurring costs (7.9) remains separate
- Uppställningsformer: posten Råvaror och förnödenheter clarified and widened (4.4); new balance-sheet post Övriga immateriella anläggningstillgångar for tomträtter; Färdiga varor och handelsvaror split into two posts; Checkräkningskredit renamed Kontokredit (4.7)
- Tilläggsköpeskilling on acquisition and sale of inkråm and andelar (6.32A, 8.4B, 9.3A)
- Price adjustments on hyra and leasing, e.g. hyresrabatter (6.26, 7.10)
- Uttag ur kapitalförsäkring (8.4C, 11.13A)
- Two ways to report rättelse av fel (2.12)
- Pågående arbeten för annans räkning: uppdrag with a positive balance may not be netted against uppdrag with a negative balance (6.24)
- Transition: a new valuation method applies only to new transactions and to posts revalued at each balansdag; comparatives are not restated

**K3 changes (BFNAR 2025:3, decided 2025-06-16, same effective date as BFNAR 2025:2):**
- Scope and hierarchy reworded (1.3, 1.5); fusion follows BFNAR 2020:5 (1.7)
- Comparatives in all notes (except principles and resultatdisposition) for större företag only (3.5); identification items incl. mätenhet (3.6)
- Kostnadsslagsindelad RR: utgifter for own manufacturing of goods or anläggningstillgångar are presented gross (new 5.4); 4.14 repealed
- Kapitel 6 also covers tillskott and koncernbidrag in the legal entity (6.1); 6.7 repealed
- Kassaflödesanalys: kapitel 7 also applies to a voluntary one (7.1); a share of a koncernkonto may count as likvida medel (7.4); 7.21 repealed
- Andelar i handelsbolag: carrying amount changes yearly with the owner's share of the result, a negative value is a liability (9.9, 14.12, 15.16)
- Rättelse av fel: a mindre företag may restate the opening balance of the current year (10.12 tredje stycket) and then discloses the bristande jämförbarhet (new 10.14)
- Financial instruments: 12.1 scope, embedded derivatives (12.76)
- Tilläggsköpeskilling in the legal entity adjusts the anskaffningsvärde even when it arises from later events (new 19.29, 21.22; 19.8)
- Eventualtillgång recognised when an inflow is "så gott som säkert" (21.15); scope of 20.1 and 21.1
- Uppdrag: combining and splitting transactions (23.7), revenue by färdigställandegrad revised each balansdag (23.21)
- Offentligt bidrag for an omsättningstillgång may reduce its anskaffningsvärde in the legal entity (24.9)
- Aktierelaterade ersättningar include those granted by another group company (26.2-26.4, 26.18)
- New kapitel 38 for bostadsrättsföreningar (förvaltningsberättelse nyckeltal, underhållsfond as bundet eget kapital, komponenter, nettoomsättning note)
- Transition: a company leaving K2 because of BFNAR 2025:2 may apply kapitel 35 without the 35.1 restriction

**BFNAR 2025:4** (decided 2025-12-15) amends BFNAR 2025:3 before it applies: rewords 12.76 (embedded derivatives), adds transition 3 (the new 26.2-26.3 need not be applied to equity-settled awards granted by another group company before first application) and transition 4 (a större företag whose principles change because of the amendments need not restate the previous year's comparatives, but discloses the bristande jämförbarhet in a note).

**Software implication**: if your system helps companies choose K-regelverk, update the decision logic. If you generate årsredovisning, BRF templates need K3 format.

### Belopp och gränser 2026
| Item | 2025 | 2026 |
|---|---|---|
| Prisbasbelopp | 58 800 | 59 200 |
| Förhöjt prisbasbelopp | 60 000 | 60 500 |
| Inkomstbasbelopp | 80 600 | 83 400 |
| Inventarier av mindre värde | 29 400 | 29 600 |
| Traktamente heldag | 290 | 300 |
| Traktamente halvdag | 145 | 150 |
| Nattraktamente | 145 | 150 |

### Ålderspensionsavgift
- Persons who are 67+ at year start: only ålderspensionsavgift 10.21%. For 2026 that is born 1938-1958 (the same cohort as in 2025, when the threshold was 66)
- Born 1937 or earlier: no arbetsgivaravgifter
- Total rate stays 31.42%, but the components change from 2026 (Lag 2025:1362): föräldraförsäkringsavgift 2.00%, efterlevandepensionsavgift 0.30%, arbetsskadeavgift 0.10%, allmän löneavgift 12.62%

### F-skatt changes
- Applicant can request tidsbegränsat godkännande
- Skatteverket gains right to demand documentation proving eligibility
- Intended to combat missbruk of F-skatt

### ROT-avdrag
- Returns to 30 % of arbetskostnad fr.o.m. 2026-01-01 (was temporarily **50 %** under perioden 12 maj 2025-31 december 2025 enligt prop. 2024/25:156; ej 35 % som tidigare angetts).
- Max 50 000 kr per person per year: taket var oförändrat 50 000 kr även under den tillfälliga 50 %-perioden 2025, bara subventionsgraden höjdes (30 → 50 %). Det höjda/separerade taket på 75 000 kr ROT gällde endast 2024 (prop. 2023/24:86).
- Combined ROT+RUT max 2026: 75 000 kr

### Reseavdrag
- Threshold for avdrag for resor between bostad och arbetsplats raised from 11 000 to 15 000 kr

### CSRD hållbarhetsrapportering
- Delayed two years (Lag 2025:1297, "stop-the-clock"): large companies not already reporting (wave 2) start with räkenskapsår beginning after 31 December 2026 (reporting year 2027)
- Criteria (ÅRL 6 kap 10§): more than one of, in each of the last two years: > 250 employees, > 280 MSEK balansomslutning, > 550 MSEK nettoomsättning
- Listed SMEs: räkenskapsår beginning after 31 December 2027
- **Proposed only** (SOU 2026:27, implementing the EU Omnibus): narrow the requirement to companies with > 1 000 employees and > 4.9 billion kr nettoomsättning. Not enacted
- **Software implication**: not directly accounting, but some customers may need help with data collection

---

## Effective 1 April 2026

### Sänkt livsmedelsmoms (Prop. 2025/26:55, SFS 2026:118)
- Livsmedel: 12% -> 6% (tillfälligt)
- Period: 1 April 2026 - 31 December 2027
- Restaurang/servering: stays at 12%
- Transition rule: rate based on leveransdatum, not fakturadatum
- Take-away/avhämtning: 6%. Servering/förtäring på plats: 12%

**Critical implementation details:**
- Invoices spanning the transition date: split by delivery date
- Advance payments (förskott): the beskattningsgrundande händelse is when the payment is received (ML 7 kap 7§), so a förskott received before 1 April 2026 keeps 12% even if delivery happens later
- Credit notes: apply the rate that was valid for the original transaction
- BAS accounts: utgående moms on livsmedel sales moves from 2621 (12%) to 2631 (6%), and sales from 3002 to 3003. EU purchases: 2624 -> 2634 and 4516 -> 4517. Import: 2625 -> 2635
- Momsdeklaration: utgående moms on domestic sales moves from ruta 11 (12%) to ruta 12 (6%)

**Software implication**: your system needs a date-aware momssats lookup. Hard-coding rates is not viable. Store momssatser with giltighetstid (valid_from, valid_to).

### Tillfälligt nedsatta arbetsgivaravgifter för unga (Lag 2026:100)
- Applies to ersättning paid 1 April 2026-30 September 2027 to employees who at year start have turned 18 but not 23 (2026: born 2003-2007)
- 20.81% (ålderspensionsavgift plus half of the other avgifter) on ersättning up to 25 000 kr per calendar month; full 31.42% on the excess
- **Software implication**: split each eligible employee's avgiftsunderlag at 25 000 kr per month in the AGI, based on birth year and payment date.

---

## Effective 1 July 2026

### Skatteverket digital granskning (Prop. 2025/26:107)
- In force 1 July 2026 (riksdagsbeslut 25 March 2026, bet. 2025/26:SkU11)
- Skatteverket may access digital bokföring directly via internet during revision
- Only when legal ground for kontroll already exists
- Removes the ban on telenät-based granskning in skatteförfarandelagen

**Software implication**: your system should support read-only access for Skatteverket during revision. NoNox's immutable `audit_log`, WORM document storage, and immutability of posted entries naturally support this. Consider building a dedicated API endpoint or export mechanism.

### Sänkt moms på danstillställningar (Prop. 2025/26:109, SFS 2026:841)
- Tillträde till danstillställningar: 25% -> 6% (ML 9 kap 14§), from 1 July 2026

---

## On the horizon (2027+)

### Kassaregister (enacted)
From 1 January 2027 every kassaregister must meet Skatteverket's requirements in SKVFS 2021:17. A journalminne must be able to produce its registrations in XML format.

### Obligatorisk e-fakturering B2B
EU ViDA (VAT in the Digital Age, Council Directive (EU) 2025/516) is adopted. Platforms for short-term accommodation rental and passenger transport by road become deemed suppliers from 1 July 2028. Structured e-invoicing with digital reporting for cross-border B2B transactions, replacing periodisk sammanställning, applies from 1 July 2030. A domestic B2B mandate in Sweden is **not decided**: a Swedish inquiry reports by 30 November 2027. Standards: Peppol BIS Billing 3.0, EN 16931.

**Software implication**: start supporting Peppol e-invoicing format now. It's already used by the public sector (offentlig sektor requires e-faktura since 2019). The 2030 EU requirement covers cross-border B2B; a domestic mandate would make it universal.

### Livsmedelsmoms reversion
Enacted (SFS 2026:119): from 1 January 2028 livsmedel reverts from 6% to 12%. Your system must handle the reversion date. Make sure momssats lookup is date-driven.

### Enacted vs proposed (status September 2026)
- **Enacted:** BFL 7 kap 1§ format retention and 7 kap 3a§ storage abroad (SFS 2024:342, in force 1 July 2024); BFNAR 2024:1 (from 16 September 2024); K2 changes BFNAR 2025:2 (räkenskapsår beginning after 31 December 2025); Skatteverket digital granskning (1 July 2026); kassaregister under SKVFS 2021:17 (1 January 2027); livsmedel back to 12% (1 January 2028); ViDA (1 July 2028 / 1 July 2030)
- **Proposed only:** CSRD Omnibus thresholds (SOU 2026:27); domestic B2B e-invoicing (inquiry due 30 November 2027)
$nx$::text WHERE id = 'horizontal/swedish-accounting-compliance/changes-2025-2026' AND md5(body::text) = '4865a8f3acecffce802143ef64ef675e';
UPDATE agent_atom_registry SET body = $nx$# Step-by-Step Closing Process with BAS Account Numbers

The closing process (bokslutsarbete) proceeds in eight phases, each depending on prior phases.

<!-- toc -->
**Contents**

- [Phase 1: Reconciliations (avstämningar)](#phase-1-reconciliations-avstämningar)
- [Phase 2: Accruals and deferrals (periodiseringar)](#phase-2-accruals-and-deferrals-periodiseringar)
- [Phase 3: Depreciation (avskrivningar)](#phase-3-depreciation-avskrivningar)
- [Phase 4: Inventory valuation (lagervärdering)](#phase-4-inventory-valuation-lagervärdering)
- [Phase 5: Untaxed reserves (obeskattade reserver)](#phase-5-untaxed-reserves-obeskattade-reserver)
- [Phase 6: Provisions and tax (avsättningar, skatt)](#phase-6-provisions-and-tax-avsättningar-skatt)
- [Phase 7-8: Equity handling and result closing](#phase-7-8-equity-handling-and-result-closing)

<!-- /toc -->

## Phase 1: Reconciliations (avstämningar)

Every balance sheet account must be reconciled against external documentation.

| What | Account(s) | Reconcile against |
|------|-----------|-------------------|
| Bank | **1920** Plusgiro, **1930** Företagskonto | Bank statements |
| Cash | **1910** Kassa | Physical count |
| Skattekonto | **1630** Avräkning för skatter och avgifter | Skatteverket kontoutdrag |
| Moms | **2610-2650** | Declared and transferred amounts to 1630 |
| Kundfordringar | **1510** | Kundreskontra (open invoices) |
| Leverantörsskulder | **2440** | Leverantörsreskontra |
| Doubtful receivables | **1519** Nedskrivning / **6352** Befarade förluster | Assessment of collectability |
| Valutakonton | **1980** Valutakonton, or a 19xx bank account kept in EUR/USD | Bank statement, in the account's own currency |

### Foreign-currency items at balansdagen (valutaomräkning)

Monetary items in foreign currency (fordringar, skulder, bank balances in the currency) are translated at **balansdagens kurs** (**ÅRL 4 kap 13 §**; K3: **BFNAR 2012:1 kap 30**; K2: **BFNAR 2016:10**, check the exact punkt against the current text before quoting it). Non-monetary items (anläggningstillgångar, lager) are not translated again. The difference goes by the item's nature:

| Item | Nature | Difference to |
|------|--------|---------------|
| Kundfordringar **1510**, leverantörsskulder **2440** | Rörelsekaraktär | **3960** Valutakursvinster / **7960** Valutakursförluster |
| Valutakonton: **1980**, or a bank account kept in a foreign currency | Financial (kortfristig placering) | **8330**, split **8331** vinst / **8336** förlust |
| Loans and other financial liabilities in foreign currency | Financial | **8430**, split **8431** vinst / **8436** förlust |

Reconcile a valutakonto in its own currency before valuing it: what is translated is the balance in the currency, and a difference against the bank is missing bookkeeping, not an exchange difference. Valuing an unreconciled account books the missing bookkeeping as a kursdifferens.

ÅRL 4 kap 13 § is a balansdag rule. Valuing at month ends as well is a choice (monthly reports at current rates), not a requirement.

## Phase 2: Accruals and deferrals (periodiseringar)

### Interimsfordringar (assets, 17xx)

| Account | Description |
|---------|-------------|
| **1710** | Förutbetalda hyreskostnader |
| **1720** | Förutbetalda leasingavgifter |
| **1730** | Förutbetalda försäkringspremier |
| **1740** | Förutbetalda räntekostnader |
| **1750** | Upplupna hyresintäkter |
| **1760** | Upplupna ränteintäkter |
| **1790** | Övriga förutbetalda kostnader och upplupna intäkter |

### Interimsskulder (liabilities, 29xx)

| Account | Description |
|---------|-------------|
| **2910** | Upplupna löner |
| **2920** | Upplupna semesterlöner |
| **2940** | Beräknade upplupna sociala avgifter |
| **2943** | Beräknad upplupen SLP |
| **2960** | Upplupna räntekostnader |
| **2970** | Förutbetalda intäkter |
| **2991** | Beräknat arvode för bokslut |
| **2992** | Beräknat arvode för revision |
| **2990** | Övriga upplupna kostnader |

### K2 simplifications (BFNAR 2016:10 as amended by BFNAR 2025:2, FY beginning after 2025-12-31)
These are separate rules:
- **2.4**: Inkomster and utgifter that each are below **7,000 SEK** need not be accrued (5,000 SEK for FY beginning before 2026-01-01). Applies to both income and costs (including interest). The test is the amount on each invoice, avtal or similar document, not the size of the accrual; an invoice split into several invoices is summed.
- **2.4A**: A received or paid förskott for goods or services below **7,000 SEK** may be recognised directly as income or cost.
- **7.9**: The same kind of cost recurring every year (not personnel costs) may be expensed in the year the invoice normally arrives, if it can be expected to vary at most **20%** between years and each year carries one annual cost. No amount limit.
- **2.4B**: 2.4, 2.4A and 7.9 may not be applied to the extent that they, alone or together, materially affect income, costs or financial position.

K3 has no such blanket thresholds; materiality is assessed case by case.

## Phase 3: Depreciation (avskrivningar)

| Asset type | Cost account | Accumulated depreciation |
|------------|-------------|------------------------|
| Immateriella tillgångar | **7810-7819** | **1019, 1029** etc. |
| Byggnader | **7821** | **1119** |
| Markanläggningar | **7824** | **1129** |
| Maskiner | **7831** | **1219** |
| Inventarier (1220) | **7832** | **1229** |
| Bilar/transportmedel, ej för produktion (1226) | **7832** | **1229** |
| Datorer, ej för produktion (1224) | **7832** | **1229** |

BAS 2026 splits kontogrupp 12 by production use, not by asset kind: every 122x asset (1220 inventarier, 1224 datorer, 1226 bilar, 1227 finansiellt leasade inventarier) accumulates on 1229 and depreciates through 7832; a car or computer used for production sits on 1216/1214 with 1219 and 7831. 7833/7834 are not BAS accounts, and 1230, 1240/1249, 1250/1259, 1260/1269 are free accounts with no prescribed meaning. See the swedish-asset-accounting skill, references/accounts-and-registry.md.

Books still on BAS 2025 used 7833 installationer, 7834 bilar/transportmedel (1249) and 7835 datorer (1259); map these to 7831/7832 when migrating.

### K2 vs K3 depreciation
- **K2**: Schablonmässiga nyttjandeperioder allowed (5 years for inventarier, tax rates for buildings). Component depreciation FORBIDDEN.
- **K3**: Individual assessment of useful life and residual value required. **Component depreciation mandatory** for assets with significant components having different consumption patterns.

## Phase 4: Inventory valuation (lagervärdering)

Physical inventory count at balance date required. Valuation: **lägsta värdets princip (LVP)** using FIFO.

Alternative: **97% schablon rule** (3% inkuransavdrag).

| Account | Description |
|---------|-------------|
| **1410** | Råvaror |
| **1440** | Produkter i arbete |
| **1450** | Färdiga varor |
| **1460** | Lager av handelsvaror |
| **4960** | Förändring av lager av handelsvaror (råvaror **4910**, förnödenheter **4920**, färdiga varor **4950**; 4990 is not a BAS account) |

K1: inventory with a total value of at most half a prisbasbelopp (29,600 SEK for 2026) need not be recognised (K1 6.47; IL 17:4a).
K3: indirect manufacturing overhead must be included when material. K2: optional.

## Phase 5: Untaxed reserves (obeskattade reserver)

### Periodiseringsfonder (AB only, booked)

AB can defer up to **25%** of skattemässigt resultat for up to 6 years.

| Account | Description |
|---------|-------------|
| **2110-2129** | Periodiseringsfond per year (e.g. 2125 = tax year 2025) |
| **8811** | Avsättning till periodiseringsfond |
| **8819** | Återföring från periodiseringsfond |

Entry: Debit 8811 / Credit 21xx (avsättning). Debit 21xx / Credit 8819 (återföring).

**Enskild firma**: 30% periodiseringsfond, handled ONLY in NE-bilaga (R34 avsättning / R32 återföring), NEVER booked.

### Överavskrivningar

Excess of tax-allowed depreciation over planned depreciation.

| Account | Description |
|---------|-------------|
| **8850** (or 8851-8853) | Förändring av överavskrivningar |
| **2150** (or 2151-2153) | Ackumulerade överavskrivningar |

Two methods: **30-rule** (declining balance on pool) and **20-rule** (straight-line per asset over 5 years). Use whichever produces lowest allowable residual value.

## Phase 6: Provisions and tax (avsättningar, skatt)

### Provisions
| Account | Description |
|---------|-------------|
| **2210** | Avsättningar för pensioner |
| **2220** | Avsättningar för garantier |
| **2230, 2250** | Other provisions |
| **7533** | Särskild löneskatt on pensions |
| **2514** | Beräknad SLP |

SLP rate: **24.26%** on pension costs. Entry: Debit 7533 / Credit 2514.

### Tax provision (AB only)
| Account | Description |
|---------|-------------|
| **8910** | Skatt på årets resultat |
| **2512** | Beräknad inkomstskatt |
| **2518** | Betald F-skatt (debit balance during year) |

Entry: Debit 8910 / Credit 2512. Net 2518 against 2510/2512 at year-end.

**Enskild firma does NOT book any tax**: owner taxed personally via NE-bilaga.

### Deferred tax (K3 only)
| Account | Description |
|---------|-------------|
| **8940** | Uppskjuten skatt |
| **2240** | Avsättningar för uppskjutna skatter |
| **1370** | Uppskjuten skattefordran |

All marked **[Ej K2]** in BAS kontoplan. K2 must NEVER recognize deferred tax.

## Phase 7-8: Equity handling and result closing

All P&L accounts (classes 3-8) net to **8999** (Årets resultat).

### AB equity flow
1. Year-end: Debit 8999 / Credit **2099** (Årets resultat) for profit
2. New year start: 2099 → **2098** (Vinst/förlust från föregående år)
3. After bolagsstämma: 2098 → **2091** (Balanserad vinst eller förlust)
4. Declared dividend: 2098 → **2898** (Outtagen vinstutdelning)

### Enskild firma equity flow
1. Year-end: Debit 8999 / Credit **2019** (Årets resultat, delägare 1)
2. New year start: Zero all sub-accounts (**2011** egna varuuttag, **2013** övriga egna uttag inklusive ägarens egna skatter, **2017** årets kapitaltillskott, **2018** övriga egna insättningar, **2019** årets resultat) → net into **2010** (Eget kapital). Note: some programs (Visma, Bokio) add a non-standard **2012** "Avräkning för skatter och avgifter" for owner taxes; official BAS has no 2012, and NoNox books owner taxes on 2013.
3. No bolagsstämma required$nx$::text WHERE id = 'horizontal/swedish-year-end-closing/closing-process' AND md5(body::text) = '99f1b3aa804cdae206ddacc9dc8d77d3';
UPDATE agent_atom_registry SET body = $nx$# Sweden CIUS Rules and Accounting Integration

This reference covers everything that is **specifically Swedish** in a Peppol BIS Billing 3 invoice: identifier formats, the SE-R-* validation rules, VAT rate handling, payment encoding for Bankgiro/Plusgiro/OCR, ROT/RUT and grön teknik handling, BAS-kontoplan postings, faktureringsmetoden vs kontantmetoden, and per-buyer BT-10 BuyerReference formats.

## Contents

- Swedish identifier formats
- SE-R-*, the Sweden CIUS rules
- Swedish payment encoding (full example)
- OCR references
- Bankgirot integration mechanics
- VAT (moms) rates and category encoding
- BAS-kontoplan postings
- Standard postings
- Faktureringsmetoden vs kontantmetoden
- ROT/RUT and grön teknik
- BT-10 BuyerReference per-buyer formats
- Multi-currency (Swedish supplier invoicing in EUR)
- Authoritative source list

## Swedish identifier formats

### EndpointID (BT-34)

```xml
<cbc:EndpointID schemeID="0007">5567321000</cbc:EndpointID>
```

- **Swedish orgnr** → `schemeID="0007"`, **10 digits, no dash**. Example: `5567321000` (not `556732-1000`).
- **GLN** → `schemeID="0088"`, 13 digits. Used by larger organisations and DIGG-recommended for sole proprietors to avoid exposing personnummer.
- **Sole proprietor with personnummer** → `schemeID="0007"` with the personnummer as a 10-digit orgnr (since personnummer IS the firma's orgnr). **GDPR concern**: routing metadata is visible across the Peppol network. DIGG recommends switching to GLN.

### VAT identifier

`cac:PartyTaxScheme/cbc:CompanyID` for a Swedish entity:

```xml
<cac:PartyTaxScheme>
  <cbc:CompanyID>SE556732100001</cbc:CompanyID>
  <cac:TaxScheme><cbc:ID>VAT</cbc:ID></cac:TaxScheme>
</cac:PartyTaxScheme>
```

Format: **`SE` + 10 digits (orgnr) + `01`** (the trailing `01` is the legal sequence number, almost always `01`). The country prefix is mandatory under **BR-CO-9**.

### Legal entity registration

```xml
<cac:PartyLegalEntity>
  <cbc:RegistrationName>levelpartner.ai</cbc:RegistrationName>
  <cbc:CompanyID schemeID="0007">5567321000</cbc:CompanyID>
  <cbc:CompanyLegalForm>Godkänd för F-skatt</cbc:CompanyLegalForm>
</cac:PartyLegalEntity>
```

## SE-R-*, the Sweden CIUS rules

### SE-R-005 (FATAL), F-skatt declaration

If a Swedish supplier issues an invoice with VAT category `S`, **the literal string "Godkänd för F-skatt" must appear somewhere in the invoice**. Standard placements:

- `cac:PartyLegalEntity/cbc:CompanyLegalForm` (preferred)
- A document-level `cbc:Note`
- An invoice-line `cbc:Note`

This is the **single most common reason public sector authorities reject Swedish invoices**. Hard-code the string into the UBL template; do not derive it from a database flag (the F-skatt status of an active Swedish AB is universal).

### SE-R-006, Swedish VAT rate restriction

If supplier VAT country is `SE` and category is `S`, the rate must be **6, 12, or 25**. Any other rate must use category `E` (exempt) with an exemption reason, typically used for the rare zero-rate cases that are technically exempt rather than zero-rated.

### SE-R-008 / SE-R-009, Bankgiro

Bankgiro account numbers must be **7-8 numeric digits**.

### SE-R-010, Plusgiro

Plusgiro account numbers must be **2-8 characters**.

### SE-R-011, Swedish payment methods

PaymentMeansCode `30` (Credit transfer) is mandatory for both Bankgiro and Plusgiro. **Legacy codes 56 and 50 are explicitly forbidden.** The discriminator between Bankgiro and Plusgiro is `cac:FinancialInstitutionBranch/cbc:ID`:

- `SE:BANKGIRO` for Bankgiro
- `SE:PLUSGIRO` for Plusgiro

### SE-R-013, Luhn validity on orgnr

Swedish organisationsnummer must pass the modulus-10 (Luhn) check. Implementation note: the check digit is computed over the first 9 digits.

## Swedish payment encoding (full example)

Bankgiro payment with OCR reference:

```xml
<cac:PaymentMeans>
  <cbc:PaymentMeansCode>30</cbc:PaymentMeansCode>
  <cbc:PaymentID>1234567890123</cbc:PaymentID>     <!-- BT-83 OCR reference -->
  <cac:PayeeFinancialAccount>
    <cbc:ID>5555-1234</cbc:ID>
    <cbc:Name>levelpartner.ai</cbc:Name>
    <cac:FinancialInstitutionBranch>
      <cbc:ID>SE:BANKGIRO</cbc:ID>
    </cac:FinancialInstitutionBranch>
  </cac:PayeeFinancialAccount>
</cac:PaymentMeans>
```

Plusgiro:

```xml
<cac:PaymentMeans>
  <cbc:PaymentMeansCode>30</cbc:PaymentMeansCode>
  <cbc:PaymentID>1234567890123</cbc:PaymentID>
  <cac:PayeeFinancialAccount>
    <cbc:ID>123456-7</cbc:ID>
    <cac:FinancialInstitutionBranch>
      <cbc:ID>SE:PLUSGIRO</cbc:ID>
    </cac:FinancialInstitutionBranch>
  </cac:PayeeFinancialAccount>
</cac:PaymentMeans>
```

For non-Swedish EU payments use code `58` (SEPA credit transfer) with country-checked IBAN in `cbc:ID`.

## OCR references

Swedish OCR is numeric, **2-25 digits, last digit modulus-10 (Luhn) check**. Optional length digit at position n−1 encodes total length.

Four control levels at Bankgirot:
- **OCR1**, soft (mjuk), Luhn only.
- **OCR2**, hard (hård), Luhn + reference exists in BG receiver's reference register.
- **OCR3**, fixed length via length digit.
- **OCR4**, fixed length, up to 3 lengths allowed.

Hård kontroll causes internet-banks to reject mismatched OCR, test thoroughly before going live. Encode in `cbc:PaymentID` (BT-83).

## Bankgirot integration mechanics

### Inbound payment file (kundreskontra)

Bankgirot's daily inbound file uses fixed-format records with TK (transaction code):

| TK | Meaning |
|---|---|
| 05 | Inbetalning |
| 15 | Avdrag/return |
| 25 | Inbetalning utan referens |
| 27 / 28 / 29 | Bg/Pg variations |
| 70 | Justering |

The OCR (BT-83 / `cbc:PaymentID`) is the match key driving automatic invoice closure in 1510 Kundfordringar.

### Outbound LB-rutin (leverantörsbetalningar)

Outbound payment file uses TK 11/14/16/17/25/26/27/29/49 records, supports Girering, Kontoinsättning (clearing+kontonr), Kontantutbetalning and Avräkning av kreditfaktura. Signed and submitted via the company's bank (BgCom / BankgiroLink). The återredovisningsfil drives AP closure in 2440 Leverantörsskulder.

**P27 was abandoned in 2023.** Banks have introduced bank-specific ISO 20022 PAIN.001/.002 flows. **Plan for LB-rutin and ISO 20022 to coexist for the foreseeable future.**

## VAT (moms) rates and category encoding

Swedish rates: **25% standard, 12% (hotel, restaurant; food outside 2026-04-01 to 2027-12-31), 6% (books, transport, culture, sport; food 2026-04-01 to 2027-12-31), 0%**.

Standard 25% line example:

```xml
<cac:ClassifiedTaxCategory>
  <cbc:ID>S</cbc:ID>
  <cbc:Percent>25</cbc:Percent>
  <cac:TaxScheme><cbc:ID>VAT</cbc:ID></cac:TaxScheme>
</cac:ClassifiedTaxCategory>
```

Reverse charge for byggtjänster (omvänd skattskyldighet bygg, ML 2 kap. 1 § p. 4) within Sweden, uses `AE`:

```xml
<cac:ClassifiedTaxCategory>
  <cbc:ID>AE</cbc:ID>
  <cbc:Percent>0</cbc:Percent>
  <cac:TaxScheme><cbc:ID>VAT</cbc:ID></cac:TaxScheme>
</cac:ClassifiedTaxCategory>
```

Buyer's bookkeeping must post 2647 Ingående moms omvänd skattskyldighet (DR) and 2614 Utgående moms omvänd skattskyldighet (CR) when receiving such an invoice.

Intra-EU service to a B2B EU customer, uses `K` (sometimes `AE` depending on supply rule):

```xml
<cac:ClassifiedTaxCategory>
  <cbc:ID>K</cbc:ID>
  <cbc:Percent>0</cbc:Percent>
  <cac:TaxScheme><cbc:ID>VAT</cbc:ID></cac:TaxScheme>
</cac:ClassifiedTaxCategory>
```

With `VATEX-EU-IC` exemption reason in the summary `TaxCategory`.

## BAS-kontoplan postings

The de-facto chart is **BAS-kontoplanen** (https://www.bas.se), updated yearly. Key accounts for e-invoice flows:

### Customer-side (kundfakturor)

- **1510** Kundfordringar (AR control, primary)
- **1513** Kundfordringar i delbetalning (used for ROT/RUT split)
- **1516** Tvistiga kundfordringar (BAS 2026 has no 1515 for osäkra kundfordringar: a doubtful receivable stays on 1510, with the reserve on 1519)
- **1518** Ej reskontraförda kundfordringar
- **1519** Värdereglering kundfordringar
- **3001/3002/3003/3004** Försäljning by VAT rate (25/12/6/0%)
- **3305** Försäljning tjänst utanför EU
- **3308** Försäljning tjänst EU (för uppgift i periodisk sammanställning)

### Supplier-side (leverantörsfakturor)

- **2440** Leverantörsskulder (AP control, primary)
- **2445** Tvistiga leverantörsskulder
- **2448** Ej reskontraförda leverantörsskulder
- **4010** Inköp varor
- **4515** Inköp tjänster
- **4xxx** General cost-of-goods accounts

### VAT control

- **2611** Utgående moms 25%
- **2621** Utgående moms 12%
- **2631** Utgående moms 6%
- **2614** Utgående moms omvänd skattskyldighet
- **2615** Utgående moms 25% EU varuinköp
- **2641** Ingående moms (inland)
- **2645** Ingående moms utländska leverantörer
- **2647** Ingående moms omvänd skattskyldighet (e.g. byggmoms)
- **2650** Redovisningskonto för moms (clearing to Skatteverket)

### Cash and bank

- **1910** Kassa
- **1920** Plusgiro
- **1930** Företagskonto / Bank

## Standard postings

**Outbound invoice 1,000 SEK net + 25% VAT to Swedish customer (faktureringsmetoden):**

```
DR 1510 Kundfordringar             1 250
   CR 3001 Försäljning 25%               1 000
   CR 2611 Utgående moms 25%               250
```

**Inbound supplier invoice 1,000 SEK net + 25% VAT (faktureringsmetoden):**

```
DR 4010 Inköp                      1 000
DR 2641 Ingående moms 25%            250
   CR 2440 Leverantörsskulder            1 250
```

**Inbound construction reverse-charge supplier invoice 1,000 SEK:**

```
DR 4xxx Inköp byggtjänst           1 000
DR 2647 Ingående moms omvänd          250  (reclaimable)
   CR 2440 Leverantörsskulder            1 000
   CR 2614 Utgående moms omvänd            250  (collected)
```

Net effect on moms is zero, but both legs must be reported in momsdeklarationen.

## Faktureringsmetoden vs kontantmetoden

- **Faktureringsmetoden**, mandatory if turnover > **SEK 3 million**, default for AB. Books invoices on issuance against 1510/2440. Moms recognised on invoice date.
- **Kontantmetoden**, books only on payment, against 1930/1910. Year-end conversion mandatory: any outstanding kund-/leverantörsfaktura must be booked over to 1510/2440 and the underlying intäkt/kostnad recognised. Two shapes keep the moms counted once: keep the invoice on 1510/2440 into the new year and let the payment only clear it, with no moms (årsomföring); or reverse it on 1 Jan and book the payment as cash again, in which case the reversal's moms must be declared in the new year too.

The bookkeeping engine must carry a `bookkeeping_method` flag driving posting timing and a year-end converter routine.

## ROT/RUT and grön teknik

**Peppol BIS Billing 3 has no standardised ROT/RUT extension.** Production practice in Swedish ERPs:

1. **On the invoice**: show a reduced "Att betala" amount (after Skatteverket's portion).
2. **Surface the deduction** as an `cac:AllowanceCharge` with informative reason (no standardised reason code, use `cbc:AllowanceChargeReason` text).
3. **Persist housework metadata** locally against Skatteverket's typkoder:
   - **ROT-bygg**: Bygg, El, Glas/Plåt, Mark/Dränering, Murning, Målning/Tapetsering, VVS.
   - **RUT**: Städning, Trädgård, Barnpassning, Övriga (incl. flytt, IT-arbete, snöskottning).
   - **Grön teknik**: värmepump-schablon, solceller, lagring, laddpunkt.
4. **After payment**, generate Skatteverket's separate "Begäran om utbetalning" XML (`HUSXML`) and upload via Skatteverket's e-tjänst.

Bookkeeping splits the customer receivable into customer-paid and Skatteverket-receivable portions:

```
DR 1510 Kundfordringar (kund)         500   (kund's net to pay)
DR 1684 Skatteverket ROT-fordran      500   (or 1513 / 1689)
   CR 3001 Försäljning 25%               1 000
   CR 2611 Utgående moms 25%                ...
```

The 1684/1513/1689 receivable is closed when Skatteverket disburses to the company's bank.

## BT-10 BuyerReference per-buyer formats

Each Swedish public sector buyer specifies its own BT-10 / BuyerReference format. Examples:

| Buyer | Format |
|---|---|
| Skatteverket | 4-letter code |
| Svenska Kraftnät | 3 digits + 3 letters |
| Försäkringskassan | 5-10 digits starting with `4` |
| Many universities | cost-centre + name |

**Maintain a per-buyer-Peppol-ID regex map** and validate at invoice compose time. This prevents 30-day public-sector payment delays. Scrape SFTI / docplayer reference and update quarterly.

## Multi-currency (Swedish supplier invoicing in EUR)

Swedish supplier issuing in EUR to an EU customer; book the SEK equivalent for VAT.

```xml
<cbc:DocumentCurrencyCode>EUR</cbc:DocumentCurrencyCode>
<cbc:TaxCurrencyCode>SEK</cbc:TaxCurrencyCode>
```

Bookkeeping uses the **monthly average ECB rate** for the previous month (Skatteverket-accepted), or the day's spot rate if the contract specifies. Both rate sources are valid; document the policy.

## Authoritative source list

- BAS-kontoplan: https://www.bas.se
- SFTI Peppol BIS Billing 3: https://sfti.se/sfti/standarder/peppolbisehandel/peppolbisbilling3.49021.html
- Peppol-ID instructions (Upphandlingsmyndigheten): https://www.upphandlingsmyndigheten.se/digitalisering-och-e-handel/peppol/instruktion-for-val-av-peppol-id/
- SE-R-005: https://docs.peppol.eu/poacc/billing/3.0/rules/ubl-peppol/SE-R-005/
- SE-R-011: https://docs.peppol.eu/poacc/billing/3.0/rules/ubl-peppol/SE-R-011/
- Skatteverket ROT/RUT XML: https://www.skatteverket.se/foretag/rotochrutarbete (HUSXML schema)$nx$::text WHERE id = 'horizontal/swedish-e-invoicing/swedish-cius-and-specifics' AND md5(body::text) = '9e962e9d71dd9dd51cdaf7aa18913f0a';
UPDATE agent_atom_registry SET body = $nx$# Skatteverket Reference

Tax compliance rules, reporting requirements, and API integration details relevant for Swedish accounting software.

## Table of Contents
1. Moms (mervärdesskatt) - rules and rates
2. Skattedeklaration
3. Arbetsgivardeklaration på individnivå (AGI)
4. F-skatt and preliminär skatt
5. Skattekonto
6. Skatteverket API integration
7. Momsregistrering
8. ROT and RUT
9. Traktamente and representation
10. Digital granskning (Prop. 2025/26:107)

---

## 1. Moms (mervärdesskatt)

### Rates (as of 2026)
| Rate | Applies to |
|---|---|
| 25% | Standard: most goods and services |
| 12% | Restaurang/servering, hotell, camping, konstverk, repairs of cyklar, skor, lädervaror, kläder and hushållslinne |
| 6% | Books, newspapers, public transport, sport/cultural events. **From 1 Apr 2026: also livsmedel (tillfälligt till 31 Dec 2027)**. **From 1 Jul 2026: also tillträde till danstillställningar (SFS 2026:841)** |
| 0% | Export, international transports, financial services, healthcare, dental, education, insurance, social care |

### Livsmedel transition (Prop. 2025/26:55)
- Before 1 Apr 2026: 12%
- 1 Apr 2026 - 31 Dec 2027: 6% (tillfälligt)
- From 1 Jan 2028: back to 12% (enacted, SFS 2026:119; the 6% rate itself is SFS 2026:118)
- Transition rule: the rate applies based on when the beskattningsgrundande händelse (taxable event) occurs, typically leveransdatum, NOT fakturadatum. For förskott the taxable event is when the payment is received (ML 7 kap 7§), so a förskott received before 1 Apr 2026 keeps 12%
- Restaurang/servering stays at 12% throughout. The distinction livsmedel vs restaurangtjänst becomes critical. Take-away/avhämtning = 6%, servering/förtäring på plats = 12%

### Reporting periods for moms
The period is keyed on beskattningsunderlaget (sales excl. moms) for the beskattningsår, not nettoomsättning.

| Beskattningsunderlag | Period | Deadline |
|---|---|---|
| > 40 MSEK (excl. EU-förvärv and import) | Monthly (no alternative) | 26th of the following month (27th in December) |
| ≤ 40 MSEK | Quarterly by default; monthly on request | Quarterly: 12th of the second month after the quarter (17 August for Apr-Jun). Monthly: 12th of the second month after the period (17th in January and August) |
| ≤ 1 MSEK | Annual (beskattningsår) by default; monthly or quarterly on request | Enskild näringsidkare without EU trade: 12 May the year after (26 June with byråanstånd). Enskild näringsidkare with EU trade: 26 February. AB/ekonomisk förening without EU trade: tied to the inkomstdeklaration date; with EU trade: 26th of the second month after year-end (27th in December) |

### Omvänd skattskyldighet (reverse charge)
Applies in certain B2B scenarios:
- Byggtjänster (construction services) between companies in byggsektorn
- EU purchases of goods (EU-förvärv)
- EU purchases of services (huvudregel: köparens land)
- Certain precious metals and investment gold

Software must support reverse charge entries: debit ingående moms, credit utgående moms, no net cash effect but must appear on momsdeklaration.

### Jämkning av ingående moms
For investeringsvaror (ML 15 kap 4§: maskiner, inventarier and similar assets where the ingående moms is at least 50 000 kr; ny-, till- eller ombyggnad of a fastighet where the ingående moms is at least 100 000 kr): if the use of the asset changes (e.g., from momspliktig to momsfri verksamhet), the previously avdragen ingående moms must be jämkad (adjusted) over the justeringsperiod (ML 15 kap 10§: 10 years for fastigheter, 5 years for other investeringsvaror).

### EU-handel
- EU-försäljning av varor: momsfri if buyer has valid VAT number (verify via VIES) and goods are transported to another EU country
- EU-förvärv: reverse charge, reported in both ruta 20 (inköp) and ruta 30/31/32 (utgående moms) + ruta 48 (ingående moms)
- Periodisk sammanställning: reported monthly or quarterly to Skatteverket for EU sales

## 2. Skattedeklaration

### Content
The skattedeklaration covers:
- Moms (utgående and ingående, per rate)
- Arbetsgivaravgifter
- Avdragen preliminär skatt (PAYE)
- Särskild löneskatt on pensionskostnader

### Filing
- Arbetsgivardeklaration: 12th of the month after the period (17th in January and August). If beskattningsunderlaget for moms is > 40 MSEK: 26th (27th in December), but arbetsgivaravgifter and avdragen skatt must still be paid by the 12th (17th in January)
- Momsdeklaration: see the period table in section 1
- Electronic filing via Skatteverkets e-tjänst or via API (filöverföring)

### Key moms rutor (boxes)
The momsdeklaration has numbered rutor:
- 05: Momspliktig försäljning (ej export)
- 06: Momspliktiga uttag
- 07: Beskattningsunderlag vid vinstmarginalbeskattning
- 08: Hyresinkomst frivillig skattskyldighet
- 10: Utgående moms 25% on försäljning/uttag in 05-08
- 11: Utgående moms 12% on försäljning/uttag in 05-08
- 12: Utgående moms 6% on försäljning/uttag in 05-08
- 20-24: Purchases where the buyer is betalningsskyldig (EU goods/services, services from outside EU, domestic omvänd betalningsskyldighet)
- 30: Utgående moms 25% on purchases in 20-24
- 31: Utgående moms 12% on purchases in 20-24
- 32: Utgående moms 6% on purchases in 20-24
- 35: Försäljning av varor till annat EU-land
- 36: Försäljning av varor utanför EU (export)
- 37-38: Mellanmans inköp/försäljning vid trepartshandel
- 39: Försäljning av tjänster till beskattningsbar person i annat EU-land (huvudregeln)
- 40: Övrig försäljning av tjänster omsatta utomlands
- 41: Försäljning när köparen är betalningsskyldig i Sverige
- 42: Övrig försäljning m.m. (momsfri)
- 48: Ingående moms (total avdrag)
- 49: Moms att betala eller få tillbaka
- 50: Beskattningsunderlag vid import
- 60-62: Utgående moms on import 25% / 12% / 6%

## 3. Arbetsgivardeklaration på individnivå (AGI)

Since 2019, employers must report per individual each month.

### Per employee, report:
- Kontant bruttolön
- Förmåner (bil, bostad, etc.)
- Avdragen preliminär skatt
- Underlag for arbetsgivaravgifter
- Kostnadsersättningar (traktamente, bilersättning)

### Arbetsgivaravgifter (2026)
Standard rate: 31.42% on total ersättning
Breakdown:
- Ålderspensionsavgift: 10.21%
- Sjukförsäkringsavgift: 3.55%
- Föräldraförsäkringsavgift: 2.00% (2.60% until 2025)
- Arbetsskadeavgift: 0.10% (0.20% until 2025)
- Arbetsmarknadsavgift: 2.64%
- Allmän löneavgift: 12.62% (11.62% until 2025)
- Efterlevandepensionsavgift: 0.30% (0.60% until 2025)

**Age-based reductions (2026):**
- Born 1938-1958 (67+ at year start): only ålderspensionsavgift = 10.21%
- Born 1937 or earlier: no arbetsgivaravgifter (0%)
- Born 2003-2007 (turned 18 but not 23 at year start): 20.81% (ålderspensionsavgift plus half of the other avgifter) on ersättning up to 25 000 kr per calendar month, full 31.42% on the excess. Applies to ersättning paid 1 Apr 2026-30 Sep 2027 (Lag 2026:100)

### Filing
- Monthly, together with skattedeklaration
- Deadline: 12th of the following month (17th in January and August); 26th (27th in December) if beskattningsunderlaget for moms is > 40 MSEK

### New 2025/2026: föräldraledighet/VAB reporting
Employers must now report monthly when employees take föräldraledighet or VAB to Skatteverket.

## 4. F-skatt and preliminär skatt

### F-skatt
- Required for näringsverksamhet
- Applied for via Skatteverket
- Shows buyer that they are NOT responsible for paying arbetsgivaravgifter on the payment
- **2026 change**: applicant can request tidsbegränsat godkännande. Skatteverket may now require documentation proving eligibility

### FA-skatt
Combined F-skatt and A-skatt. For people who both run a business and are employed.

### Preliminär skatt (F-skattsedel)
- Debiterad preliminär skatt based on Skatteverket's estimate or the företagare's own uppgift
- Paid monthly to skattekontot
- Can be adjusted (jämkning) during the year if income differs from forecast
- Slutlig skatt beräknas vid inkomstdeklaration

## 5. Skattekonto

Every company/person with Swedish tax obligations has a skattekonto.

### How it works
- All tax payments credited (inbetalningar)
- All tax debits charged (arbetsgivaravgifter, moms, preliminärskatt, slutlig skatt)
- Interest on positive balance (intäktsränta, currently very low)
- Kostnadsränta on negative balance (higher, see Skatteverket current rates)
- Booked on the 12th or 26th each month

### For software
- Track expected debits/credits per period
- Reconcile against skattekontoutdrag from Skatteverket
- Flag underpayments to avoid kostnadsränta

## 6. Skatteverket API integration

### Momsdeklaration via API
Skatteverket offers electronic filing:
- Filöverföring: submit XML-based declarations
- OAuth2/BankID authentication flows for machine-to-machine and user-delegated access
- AGI (arbetsgivardeklaration): electronic submission required for most filers

### Authentication patterns
- BankID for user-facing authentication
- OAuth2 Authorization Code Grant (ACG) flow for delegated access
- Certificates for system-to-system (larger volumes)

### Data formats
- Skattedeklaration: XML schema defined by Skatteverket
- SIE4: for bokföring export (see sie4.md)
- Periodisk sammanställning: separate XML format for EU trade reporting

### Key endpoints (conceptual, verify current docs)
- Inkomstdeklaration
- Skattedeklaration (moms + AGI)
- Periodisk sammanställning (EU trade)
- Skattekontoutdrag

Always check Skatteverket's current technical documentation. Their APIs change. The developer portal is at https://www7.skatteverket.se/portal/apier-och-oppna-data/utvecklarportalen.

## 7. Momsregistrering

### When required
- Momspliktig omsättning inom landet > **120 000 kr** in the current calendar year, or in either of the two preceding calendar years (ML 18 kap 4§; threshold höjt 1 januari 2025 från 80 000 kr; 80 000 kr var den föregående höjningen från 2022)
- Below threshold: can choose to register voluntarily
- EU-handel: registration required regardless of threshold

### Registration process
- Apply via Skatteverket (blankett SKV 4620 or digitally)
- Receive momsregistreringsnummer (SE + org.nr + 01)
- Software should validate format: SE followed by 10 digits followed by 01

## 8. ROT and RUT

### ROT-avdrag (2026)
- 30% of arbetskostnad (not material) from 2026-01-01
- Max 50 000 kr per person per year (2026)
- Only for privatpersoner who own the bostad
- Applies to: reparation, underhåll, om- och tillbyggnad
- Filing: via Skatteverket's system, contractor submits begäran
- Temporary 50% rate applied **12 May: 31 December 2025** (prop. 2024/25:156); reverted to 30% at 2026-01-01. The takbelopp stayed at 50 000 kr throughout, only the subsidy rate changed.

### RUT-avdrag (2026)
- 50% of arbetskostnad
- Max 75 000 kr per person per year
- Applies to: hushållsnära tjänster (städning, trädgård, barnpassning, etc.)
- Combined ROT+RUT: max 75 000 kr, of which max 50 000 kr ROT

### For software
If you handle ROT/RUT, your invoices must separate arbetskostnad from materialkostnad. The ROT/RUT amount is claimed by the utförare (contractor) via Skatteverket's API, and reduces the customer's payment. You need to track: begärt belopp, godkänt belopp, utbetalt belopp.

## 9. Traktamente and representation

### Traktamente (2026)
- Heldag (minst en övernattning): 300 kr
- Halvdag: 150 kr
- Nattraktamente: 150 kr
- These are skattefria amounts per day. Amounts above are löneförmån.

### Representation (2026)
- Extern representation: avdragsgillt for enklare förtäring up to viss nivå
- Intern representation: two tillfällen per year (julfest, sommarfest etc.)
- Momsavdrag on representation: limited

## 10. Digital granskning (Prop. 2025/26:107)

### Background
Law allowing Skatteverket to access digital bokföring directly via internet during revision/kontroll. Adopted by the riksdag 25 March 2026 (bet. 2025/26:SkU11); in force since 1 July 2026.

### What it means for software developers
- Skatteverket may connect to your system and access bokföring directly
- NOT unlimited access: only when legal grund for kontroll/revision already exists
- You need: proper access controls, audit logging, ability to grant read-only access
- Data must be complete, correct, and accessible in real-time
- Consider implementing a "revisionsläge" or read-only API endpoint

### Timeline
- Lagrådsremiss: November 2025
- Proposition: February 2026
- Riksdag decision: 25 March 2026
- In force: 1 July 2026

### Implications for NoNox
Your system stores bokföring in the cloud. Under the new rules, Skatteverket could request access to a customer's data directly in your system. You should:
1. Have granular access controls (per-company read access)
2. Maintain complete audit trails
3. Ensure data immutability (event-sourced architecture helps here)
4. Be able to produce standardized exports (SIE4, PDF reports) on demand
5. Document your system's compliance in the systemdokumentation
$nx$::text WHERE id = 'horizontal/swedish-accounting-compliance/skatteverket' AND md5(body::text) = '948877b3d51082eea7e32018d7f3be03';
UPDATE agent_atom_registry SET body = $nx$# Swedish E-Invoicing Market, Providers and Pricing

This reference covers (a) which Access Points and service providers operate in Sweden, (b) how the dominant Swedish accounting platforms (Fortnox, Visma, Bokio, SpeedLedger, Björn Lundén, Hogia) wire their Peppol layers, almost all white-label, (c) per-document pricing benchmarks, (d) the post-2022 industry consolidation pattern.

## Major Swedish Access Points and service providers

| Provider | Status (Apr 2026) | Segment | Reach (claimed) | Notes |
|---|---|---|---|---|
| **Pagero** | Acquired by **Thomson Reuters Feb 2024** (~SEK 8.1B / USD 800M); now branded "ONESOURCE Pagero" | Large enterprise / global multinationals + free SME tier | 90,000 customers, 14M-company network, 75+ countries | Net sales 2023 SEK 795M (+33%); EBITA −SEK 17.4M. REST APIs (Document/Network/Signup/File/User). Quote-based pricing. Strong in global tax compliance. |
| **InExchange (Factorum AB)** | **Visma group since ~2020**, Skövde HQ | SME / mid-market dominant | ~80M tx/yr, 60,000 customers, 800,000+ orgs | Underlying operator for **Visma Autoinvoice** and Hantverksdata Entré. 12 invoices/yr free tier. Heaviest installed Swedish SME base. |
| **Crediflow AB** | PE-backed by **VIA Equity (2024)**; group includes OptoSweden, DocUp | Mid-market, ERP/system partner | 300,000+ companies monthly via 60+ ERPs | **Underlying AP for Fortnox, Bokio, SpeedLedger.** Group revenue ~SEK 100M. Most Swedish SaaS accounting depends on Crediflow. |
| **Visma Autoinvoice / Maventa** | Visma Group (KKR/HG/Cinven) | Captive Visma ecosystem | Routes through Maventa AP + InExchange | Cross-border via Peppol BIS 3; converts Svefaktura 1.0, TEAPPSXML, Finvoice 3.0, VismaXML, LiinosXML, SI-UBL. **API documentation:** https://documentation.autoinvoice.visma.com/ |
| **Tietoevry (BIX)** | Listed Finnish-Swedish | Banks, large enterprise, public sector | Certified Peppol AP since 2012 | White-labels to two of the largest Swedish banks. Strong B2C (Multichannel/Live Invoice). |
| **Basware** | **Take-private 2022** by Accel-KKR + Long Path + Briarwood (€620M, 94.7% premium) | Large global enterprise AP automation | 700+ global customers, 170M invoices/yr | HQ Helsinki/Espoo. Strong with Hogia. |
| **OpusCapita** | Acquired by **GEP (US) 1 July 2024** from PSG Equity | Mid/large enterprise, Nordics | 600 clients | Operates Skatteverket's free supplier portal. |
| **Ropo Capital** | Adelis Equity-backed; acquired Colligent Inkasso (2019), Posti Messaging Scandinavia (2020) | Large invoice volumes (energy, real estate, telco) | 11,000+ Nordic customers, 170M+ docs/yr | Combines invoicing + collections. |
| **Qvalia** | Swedish, Stockholm | SME, developer-friendly | 30+ countries, ISO 27001 | **Public, transparent EUR pricing** (see below). Best DX choice for an open-source integration. |
| **Hogia** | Swedish | Enterprise | Own Peppol AP | **Only major SE accounting vendor with its own Peppol AP** (others white-label). Uses Basware fakturaadresser for some units. |
| **Compello, Edicom, TrueCommerce, Tungsten Automation** | Various | Niche / enterprise / EDI |, | Minor Sweden footprint relative to top tier. |
| **Storecove** | Dutch | Developer-first, multi-mandate API | 30+ countries | Single REST API spans Peppol + DBNAlliance + local mandates (FR, IT SDI, BE, DE, PL KSeF, etc.). 30-day free sandbox. Strong fit for ERP/SaaS embedding. |

## Qvalia public pricing (EUR, read from qvalia.com/pricing 2026-09-21)

| Plan | Monthly EUR | Messages/mo | API access |
|---|---|---|---|
| Connect Small | €9 | 25 | No |
| Connect Medium | €39 | 100 | Yes |
| Connect Large | €99 | 1,000 | Yes |
| Connect 1X | €299 | 5,000 | Yes |
| Connect 2X | €499 | 12,000 | Yes |
| Connect 3X | €899 | 30,000 | Yes |

Billed monthly, no setup fee listed. Messages beyond the plan cost €1 each (Small to Large) or €0.50 each (1X to 3X), billed in arrears. The multi-tenant Partner API is priced by agreement, not on the public page. **Most transparent commercial pricing in the Swedish market**, useful as a benchmark.

The April 2026 version of this table was wrong on the upper tiers (it listed €499 for 5,000 and €899 for 10,000+ messages, less than half the real volumes) and listed a free tier that is not on the pricing page.

API note (2026-09): Qvalia's Partner API now documents HMAC-signed webhooks with replay protection, an idempotency key on submission, and terminal versus non-terminal delivery statuses. Details and sources in `docs/PEPPOL_FOUNDATION.md` ("Qvalia API update").

## SME pricing benchmarks (April 2026)

| Item | Typical SME price (SEK) |
|---|---|
| Outbound e-invoice (sender) | **3.00-3.50** (Bokio, SpeedLedger, BL); 0-3.40 (InExchange) |
| Inbound e-invoice | Often free; 3.50 (BL) |
| Monthly minimum (SME platform) | 0-199 |
| Setup/onboarding | 0 |
| Postal fallback | 8.25-20 |
| Kivra to consumer | ~5 |
| Enterprise (Pagero/Basware) per-doc | Negotiated, EUR 0.10-0.50 |

## How Swedish accounting platforms wire Peppol

**The dominant SME accounting platforms in Sweden all white-label two intermediaries.** Fortnox, Bokio and SpeedLedger funnel through **Crediflow**. Visma eEkonomi/SPCS/Administration/Business funnel through **Visma Autoinvoice (Maventa)**, which is itself a certified Peppol AP. None operate their own Peppol AP, except Hogia.

This concentration is a strategic opening for any new platform: **building native Peppol disintermediates the entire value chain** and removes a markup baked into incumbent pricing.

### Fortnox

- Sweden's largest cloud ERP (~500,000+ customers).
- REST API at `https://api.fortnox.se/3/` (XML or JSON).
- Rate limit 25 req/5s/token.
- OAuth2 via `https://apps.fortnox.se/oauth-v1/`.
- Key endpoints: `/3/invoices`, `/3/supplierinvoices`, `/3/supplierinvoicepayments`, `/3/invoicepayments`, `/3/supplierinvoicefileconnections` (attach UBL/PDF), `/3/supplierinvoiceaccruals`, `/3/customers`, `/3/suppliers`, `/3/articles`, `/3/vouchers`, `/3/accounts`, `/3/financialyears`, `/3/taxreductions` (ROT/RUT), `/3/noxfinansinvoices` (factoring).
- WebSocket push API delivers `Invoices`/`SupplierInvoices`/`Vouchers`/`Customers` topics.
- Peppol-ID auto-published in Peppol Directory for AB customers.
- ROT/RUT housework supported natively (`HouseWork=true`, `HouseWorkType`, `HouseWorkHoursToReport`).

### Visma Autoinvoice / Maventa

- Cleanest Peppol developer story among Swedish platforms.
- API docs: https://documentation.autoinvoice.visma.com/
- REST and legacy SOAP, OAuth2 client-credentials.
- Operator routing flags: `PEPPOL`, `INEXCHANGE`, `NEMHANDEL`, `SCAN`, `BANK`, `B2CSE`, `VISMASCANNER`.
- The `lookup`/`finder` endpoint exposes SMP discovery.
- `POST /v1/services/b2cse/agreement` registers a sender on the Swedish bank-based B2C rail (e-faktura privat).

### Bokio

- Outbound UBL Peppol BIS Billing 3 at **3 SEK per invoice** via Crediflow.
- **B2B only** for outbound Peppol.
- Auto-flags year-end-crossing invoices.
- Provides "Konvertera till fakturametoden" UX, useful template for any Swedish bookkeeping product.

### Björn Lundén (BL Total / Lundify)

- **3.50 SEK per outbound and inbound** e-invoice.

### SpeedLedger

- Bank-feed centric.
- **3 SEK per sent**.

### Hogia

- The only major SE accounting vendor with its own Peppol AP.
- Owns relationships with several mid-market customers.

## Industry consolidation post-2022

Pattern: **bigger players are bundling tax + invoicing + AP automation + compliance reporting for enterprise**, leaving the Swedish SME and redovisningsbyrå segment as fertile ground.

| Year | Event |
|---|---|
| 2022 | Basware take-private by Accel-KKR + Long Path + Briarwood, €620M, 94.7% premium |
| Feb 2024 | Thomson Reuters acquires Pagero, ~SEK 8.1B / USD 800M |
| 2024 | VIA Equity acquires Crediflow group |
| 1 Jul 2024 | GEP (US) acquires OpusCapita from PSG Equity |
| ~2020 | Visma Group acquires InExchange (Factorum AB) |
| 2019-2020 | Ropo Capital acquires Colligent Inkasso, Posti Messaging Scandinavia |

**Reseller dependency risk is now real**, Pagero is a TR division, Basware is PE-owned, both will eventually re-price upward. Build optionality into the stack via a clean `SendClient` abstraction with dual-vendor capability.

## Choosing an Access Point partner, decision framework

For a new Swedish accounting/fintech product, the practical menu:

1. **Storecove**, best DX, single API across Peppol + IT SDI + FR PA + PL KSeF + BE + DE. Free 30-day sandbox. Effective rate €0.05-€0.30/invoice. **Best fit when multi-mandate is needed.**
2. **Qvalia**, transparent EUR pricing, ISO 27001, Swedish-headquartered, partner and multi-tenant API. Since September 2026 the API documents signed webhooks, idempotent submission and a defined status lifecycle, which closes most of the DX gap to Storecove for Peppol-only flows. NoNox's contracted Access Point.
3. **InExchange**, heaviest Swedish installed base, but partial vendor lock-in via Visma Group ownership.
4. **Visma Autoinvoice / Maventa**, only worth it if already integrating Visma ecosystem.
5. **Pagero / Basware**, enterprise-only, not SME-friendly post-acquisition.
6. **Own Oxalis-NG AP**, only for receive at low volume (€100/mo Hetzner + €4,400 yr-1 OpenPeppol fees). For send, only economic above ~25k invoices/month.

**Build vs buy break-even:** reseller cost of ~€0.10/invoice (mid-volume Storecove) versus own-AP fixed cost of ~€30k/year (membership + cert + ops) breaks even at **~300,000 invoices/year sent through your customers**, equivalent to ~3,000-5,000 active SME customers each sending 50-100 invoices/month. **For receive there is no economic case to build initially**, Storecove free receive or own Oxalis on a small VPS dominate.

## Authoritative source list

- Swedish Peppol traffic stats: https://www.upphandlingsmyndigheten.se/digitalisering-och-e-handel/peppol/statistik-fran-peppolnatverket/
- Visma Autoinvoice docs: https://documentation.autoinvoice.visma.com/
- Fortnox API: https://developer.fortnox.se/
- Pagero compliance pages: https://www.pagero.com/compliance/regulatory-updates/sweden
- Qvalia pricing: https://qvalia.com/pricing/
- Skatteverket on B2G e-faktura: https://skatteverket.se/omoss/varverksamhet/forleverantorer/efakturortillskatteverket.4.b1014b415f3321c0de2680.html$nx$::text WHERE id = 'horizontal/swedish-e-invoicing/market-provider-pricing' AND md5(body::text) = '62bb1508aea5260210dd1bdc0dce2826';
UPDATE agent_atom_registry SET body = $nx$---
name: swedish-e-invoicing
description: >
  Swedish e-invoicing (e-fakturering) reference. Covers Lag 2018:1277 B2G mandate, Peppol BIS Billing 3.0, EN 16931, UBL 2.1, AS4, SMP/SML, DIGG, Sweden CIUS rules (SE-R-005 F-skatt, SE-R-011 Bankgiro/Plusgiro), VAT codes, ViDA mandate (1 July 2030), Dir. 2026:9, Bankgirot e-faktura privat, Kivra, BAS postings, OCR, ROT/RUT, providers (Pagero, InExchange, Crediflow, Visma Autoinvoice, Qvalia, Storecove, Basware, Hogia), libs (Oxalis-NG, Helger phase4/phive), EU mandate comparison (BE/FR/DE/IT/PL/NO). Trigger on ANY question about e-faktura, Peppol, BIS Billing 3, UBL invoice, Svefaktura, SFTI, Access Point, AS4, ViDA, Kivra, mandatory e-invoicing in Sweden, UBL validation errors (BR-*/SE-R-*), Fortnox/Visma/Bokio Peppol integration, ROT/RUT in e-faktura, multi-currency UBL, EU reverse charge UBL, BFL archive, OpenPeppol certification, choosing Storecove/Pagero/InExchange. Always use over training data, specs change biannually.
---

# Swedish E-Invoicing (E-fakturering) Skill

This skill is the authoritative reference for everything related to Swedish electronic invoicing: the legal regime, the Peppol network and BIS Billing 3.0 wire format, Sweden-specific CIUS validation rules, integration with Swedish accounting systems and bank rails, the consumer e-faktura ecosystem, the upcoming ViDA mandate and the pending Swedish domestic mandate inquiry (Dir. 2026:9), and concrete implementation strategy for software builders.

The data in Claude's training is **stale and unreliable** for this domain. Peppol specifications update twice yearly (May / November releases). The Peppol PKI migrated G2→G3 in late 2025. ViDA was adopted 11 March 2025 and entered into force 14 April 2025. Swedish Dir. 2026:9 was issued 5 February 2026. Skatteverket gained expanded online-audit rights from 1 April 2026. **Always consult this skill rather than answering from priors.**

## Routing: which reference to load

Use the table below to decide which reference file(s) to read. Multiple files often apply to a single question; load all relevant ones.

| Question concerns | Load |
|---|---|
| Lag 2018:1277, B2G mandate scope, BFL archive rules, ML 2023:200 invoice content, Förordning 2018:1486, MDFFS 2019:1/2021:1, ViDA Directive (EU) 2025/516 timeline, Dir. 2026:9 inquiry, Skatteverket position, GDPR for invoices, penalties, B2G/B2B/B2C distinction | `references/legal-and-regulatory.md` |
| UBL 2.1 invoice structure, EN 16931 BT-* business terms, mandatory header (CustomizationID, ProfileID, InvoiceTypeCode), UNCL5305 VAT category codes (S/Z/E/AE/K/G/O), calculation rules (BR-CO-13/15/17, BR-S-08 etc.), document type identifiers, BIS suite (Billing, Self-Billing, Catalogue, Despatch Advice, Invoice Response, MLR, MLS), Peppol BIS 4.0 / PINT convergence | `references/peppol-bis-billing.md` |
| Peppol 4-corner architecture, AS4 v2.0 transport, SMP/SML lookup with NAPTR/SHA-256 algorithm, SBDH v1.2 with C1 country code, PKI G3 certificates, becoming a certified Access Point or Service Provider, OpenPeppol membership tiers and pricing, Peppol Testbed conformance | `references/peppol-network.md` |
| Sweden-specific CIUS rules (SE-R-005 "Godkänd för F-skatt", SE-R-006 VAT rate restriction, SE-R-008/009 Bankgiro, SE-R-010 Plusgiro, SE-R-011 PaymentMeansCode 30, SE-R-013 Luhn orgnr), Swedish VAT (25/12/6/0%) encoding, OCR reference (BT-83), Bankgiro/Plusgiro PaymentMeans encoding, ROT/RUT and grön teknik handling, BAS-kontoplan postings for AR/AP, faktureringsmetoden vs kontantmetoden, multi-currency with TaxCurrencyCode, BT-10 BuyerReference per-buyer formats, Peppol identifier schemes (0007/0088/0192/0184/0037/0208/0204), F-skatt registration | `references/swedish-cius-and-specifics.md` |
| Choosing between Pagero/InExchange/Crediflow/Visma Autoinvoice/Maventa/Qvalia/Tietoevry/Basware/OpusCapita/Hogia/Ropo Capital/Storecove, market shares, pricing benchmarks (per-document, monthly minimums), DIGG Peppol traffic statistics, how Fortnox/Bokio/SpeedLedger/Björn Lundén white-label their Peppol layer, API capabilities of major providers | `references/market-provider-pricing.md` |
| Consumer e-faktura: Bankgirot e-faktura privat, EFA / e-giro format, Anslutningsärende/Anmälningsärende, bank participants, Kivra digital mailbox (volumes, pricing, ownership, Tink/Swish integration), Min Myndighetspost, distinction between consumer rails and Peppol | `references/consumer-and-b2c.md` |
| Comparing Sweden to Belgium (2026 decentralised Peppol mandate), France (PA/PPF 2026-2027), Germany (XRechnung phased 2025-2028), Italy (SDI clearance), Poland (KSeF Feb/Apr 2026), Romania (e-Factura), Norway (proposed 2028), Spain, ViDA cross-border 1 July 2030 mandate, ViDA 2035 alignment deadline for legacy CTC regimes, predicting Sweden's likely model | `references/european-mandates.md` |
| Implementing e-invoicing in software: open-source libraries (Oxalis-NG, Oxalis-AS4, Helger phase4 / phoss-smp / peppol-commons / phive / ph-ubl), test environments, common rejection patterns (BR-CO-15 rounding, BT-10 missing, encoding bugs), validation stack in CI | `references/implementation-guide.md` |

## Core facts that govern every answer

These are short enough to inline; the references expand each.

**Legal status (April 2026):** B2G mandatory since **1 April 2019** (Lag 2018:1277). B2B **voluntary**. B2C uses bank rails / Kivra, not Peppol. ViDA cross-border B2B mandate hard date: **1 July 2030**. Domestic mandate inquiry: **Dir. 2026:9 issued 5 Feb 2026, final report 30 Nov 2027**. Realistic Swedish domestic mandate window: **2029-2031** on a Belgium-style decentralised Peppol model.

**Wire format:** Peppol BIS Billing 3.0, UBL 2.1 syntax, EN 16931 semantic. CustomizationID = `urn:cen.eu:en16931:2017#compliant#urn:fdc:peppol.eu:2017:poacc:billing:3.0`. ProfileID = `urn:fdc:peppol.eu:2017:poacc:billing:01:1.0`. Current release: **Billing 3.0.20 (November 2025)**. BIS 4.0 / PINT convergence in late 2025 / early 2026.

**Network:** Peppol four-corner (C1 sender → C2 sending AP → C3 receiving AP → C4 receiver). AS4 v2.0 over HTTPS. SMP discovery via NAPTR/SHA-256 (migrated from CNAME/MD5 in 2025). PKI: G3 only after end-2025. SMP servers must run on port 443 from **1 February 2026**.

**Authority:** **Upphandlingsmyndigheten is Sweden's Peppol Authority since 1 July 2026** (regeringsbeslut Fi2025/01826 moved e-handel and Peppol out of DIGG; DIGG merges into PTS by 1 January 2027). Contact **peppol@uhmynd.se**; `digg.se/digitala-tjanster/peppol` now redirects. OpenPeppol's own Sweden country profile is stale and still names Digg. Lag 2018:1277 is the B2G mandate. **DIGG's Peppol-ID: `0007:2021006883`. Skatteverket: `0007:2021005448`.** SFTI ESAP 6 (EDIFACT) was removed 1 July 2025; Svefaktura is deprecated.

**Identifier formats:** Swedish orgnr → `schemeID="0007"`, 10 digits no dash. Swedish VAT ID → `SE` + 10 digits + `01` (e.g. `SE556732100001`), prefix mandatory (BR-CO-9). For sole proprietors **DIGG recommends GLN (`0088`) over personnummer (`0007`) for GDPR**.

**Swedish payment encoding (SE-R-011):** PaymentMeansCode `30` for Bankgiro AND Plusgiro; the discriminator is `cac:FinancialInstitutionBranch/cbc:ID` = `SE:BANKGIRO` or `SE:PLUSGIRO`. Legacy codes 56 / 50 are forbidden. Bankgiro 7-8 digits (SE-R-008/009), Plusgiro 2-8 chars (SE-R-010). OCR reference goes in `cbc:PaymentID` (BT-83), Luhn-validated.

**F-skatt (SE-R-005, FATAL):** Swedish suppliers issuing invoices with VAT category `S` MUST include the literal string "Godkänd för F-skatt" in the document, typically `cac:PartyLegalEntity/cbc:CompanyLegalForm` or as `cbc:Note`. Missing this string is the most common reason public sector authorities reject invoices.

**Archive (BFL):** Retention **7 years** after the calendar year of the financial year (SFS 2024:342). The inbound UBL XML is itself the verifikation. Storage in another EU country permitted under 7 kap. 3a § with Skatteverket notification. From 1 July 2024 paper kvitton may be destroyed once correctly scanned.

## Posture and style

When answering questions in this domain:

- Cite the specific law section, regulation, MDFFS, or Peppol BIS rule by identifier. "BR-CO-15", "SE-R-011", "BFL 7 kap. 1 §", "Lag 2018:1277 §4". Vague answers signal stale knowledge.
- For UBL fragments, output real, valid XML with full namespaces and example values, not pseudocode.
- For provider pricing, give numbers, €/SEK, monthly minimums, per-document costs, certification fee tiers, not adjectives.
- When a regulatory date is involved, distinguish (a) hard EU deadline, (b) currently-known Swedish proposal, (c) speculation. The user is technically sophisticated and is making product decisions; mistaking speculation for binding fact is the worst possible failure mode.
- Be willing to say "the spec is currently in flux", Peppol BIS 4.0 / PINT convergence, the completed DIGG → Upphandlingsmyndigheten handover and the pending DIGG → PTS merger, the Dir. 2026:9 outcome, and the post-ViDA national mandate landscape are all moving targets in 2026-2027.

---

## Loadable references

The reference files named above are NOT included in this body. When a question genuinely needs that depth, load the specific one on demand with `nonox_load_skill`, and only then:

- `references/consumer-and-b2c.md` → `nonox_load_skill("horizontal/swedish-e-invoicing/consumer-and-b2c")`: Consumer E-Faktura Ecosystem (B2C)
- `references/european-mandates.md` → `nonox_load_skill("horizontal/swedish-e-invoicing/european-mandates")`: European E-Invoicing Mandates, Comparison and ViDA Timeline
- `references/legal-and-regulatory.md` → `nonox_load_skill("horizontal/swedish-e-invoicing/legal-and-regulatory")`: Legal and Regulatory Framework, Swedish E-Invoicing
- `references/swedish-cius-and-specifics.md` → `nonox_load_skill("horizontal/swedish-e-invoicing/swedish-cius-and-specifics")`: Sweden CIUS Rules and Accounting Integration

Any other reference file named above is developer material (file formats, integration plumbing) and is not loadable here. Answer from this skill and the references listed, or say what you cannot settle.
$nx$::text WHERE id = 'horizontal/swedish-e-invoicing' AND md5(body::text) = '98bb10f6200966ac4ee778cc29378a82';
UPDATE agent_atom_registry SET body = $nx$---
name: swedish-year-end-closing
description: >
  Swedish year-end closing (bokslut) for AB and Enskild firma. Covers legal framework (BFL/ÅRL/K1/K2/K3), step-by-step closing with BAS account numbers, bokslutstransaktioner, tax calculations (bolagsskatt, egenavgifter, räntefördelning, expansionsfond, periodiseringsfond), reporting (årsredovisning/NE-bilaga), filing deadlines, SIE4 export, K2 vs K3 differences, förenklat årsbokslut K1 (BFNAR 2006:1, B-poster, R-poster, U-poster, BAS 2018 förenklat, NE-blankett mapping), and compliance pitfalls. Trigger on bokslut, årsbokslut, årsredovisning, förenklat årsbokslut, K1, BFNAR 2006:1, B-poster B1-B16, R-poster R1-R11, U-poster U1-U4, BAS 2018 förenklat, NE-blankett mapping, closing entries, resultatdisposition, accruals, tax provisions, överavskrivningar, accounts 2099/2091/8910/8811/2512/21xx/29xx, valutaomräkning, valutakonton, or any question about closing books for a Swedish company. Also "periodiseringsfond AB vs EF", "deadline årsredovisning", "K1 vs fullt årsbokslut".
---

# Swedish Year-End Closing (Bokslut)

This skill provides everything needed to perform or implement a complete Swedish year-end closing for **Aktiebolag (AB)** and **Enskild firma**.

## Quick decision tree

1. **AB** → always årsredovisning → K2 (if mindre and eligible) or K3
2. **Enskild firma, revenue ≤ 3 MSEK** → **K1 förenklat årsbokslut** (BFNAR 2006:1): see `references/k1-forenklat-arsbokslut.md`. Critical: P-fond and expansionsfond must NEVER be booked in räkenskaperna for EF (only as upplysning U1/U2); the opposite of AB. NE-bilaga handles the avdrag.
3. **Enskild firma, revenue > 3 MSEK** → full årsbokslut (BFNAR 2017:3)

## Reference files

This skill contains detailed reference material split by topic. Read the relevant file(s) based on the user's question:

- **`references/legal-framework.md`**: BFL, ÅRL, K1/K2/K3 framework rules, entity obligations, större/mindre företag thresholds, 2026 K2 changes
- **`references/closing-process.md`**: Complete 8-phase closing process with BAS account numbers: avstämningar, valutaomräkning på balansdagen (3960/7960, valutakonton 8331/8336, lån 8431/8436), periodiseringar, avskrivningar, lagervärdering, obeskattade reserver, avsättningar/skatt, equity handling, result closing
- **`references/journal-entries.md`**: All specific bokslutstransaktioner with debit/credit pairs for software implementation
- **`references/tax-calculations.md`**: Bolagsskatt for AB, egenavgifter/räntefördelning/expansionsfond/periodiseringsfond for enskild firma, schablonintäkt, schablonavdrag
- **`references/reporting-and-filing.md`**: Årsredovisning structure, NE-bilaga, filing deadlines, penalties, Bolagsverket/Skatteverket requirements, SIE4 export, audit thresholds
- **`references/k2-vs-k3.md`**: Implementation differences: component depreciation, deferred tax, intangibles, leasing, format restrictions, account visibility, K2 accrual rules (2.4/2.4A/2.4B/7.9), K2 changes from BFNAR 2025:2, K3 BFNAR 2025:3, årsbokslut BFNAR 2026:1
- **`references/pitfalls-and-rates.md`**: Common mistakes, compliance traps, kontrollbalansräkning, and reference rate table (2025/2026)
- **`references/k1-forenklat-arsbokslut.md`**: K1 förenklat årsbokslut (BFNAR 2006:1): applicability (3 MSEK threshold), kontantmetoden vs faktureringsmetoden, B1-B16/R1-R11/U1-U4 struktur with BAS 2018 förenklat kontoplan mappings, K1 värderingsregler (inventarier, lager, skogskonto), NE-bilaga mapping, värdering at avveckling, and a distilled praktikfall

## How to use this skill

When a user asks a bokslut question:

1. Identify whether it's about AB or Enskild firma (or both)
2. Identify which phase/topic the question relates to
3. Read the relevant reference file(s)
4. Answer with specific BAS account numbers and journal entries where applicable
5. Flag K2 vs K3 differences when relevant
6. Include current rates/thresholds from the rates table

Always distinguish between items that are **booked** in the accounting vs items that exist **only in the tax declaration**:
- **Booked**: överavskrivningar, periodiseringsfond (AB only), skatt på årets resultat (AB only)
- **Declaration only**: periodiseringsfond (EF), expansionsfond, räntefördelning, schablonintäkt on periodiseringsfond, egenavgifter schablonavdrag

---

## Loadable references

The reference files named above are NOT included in this body. When a question genuinely needs that depth, load the specific one on demand with `nonox_load_skill`, and only then:

- `references/closing-process.md` → `nonox_load_skill("horizontal/swedish-year-end-closing/closing-process")`: Step-by-Step Closing Process with BAS Account Numbers
- `references/journal-entries.md` → `nonox_load_skill("horizontal/swedish-year-end-closing/journal-entries")`: Specific Closing Journal Entries (Bokslutstransaktioner)
- `references/k1-forenklat-arsbokslut.md` → `nonox_load_skill("horizontal/swedish-year-end-closing/k1-forenklat-arsbokslut")`: K1: Förenklat Årsbokslut för Enskild Näringsverksamhet
- `references/k2-vs-k3.md` → `nonox_load_skill("horizontal/swedish-year-end-closing/k2-vs-k3")`: K2 vs K3: Implementation Differences for Year-End Closing
- `references/legal-framework.md` → `nonox_load_skill("horizontal/swedish-year-end-closing/legal-framework")`: Legal Framework for Swedish Year-End Closing
- `references/pitfalls-and-rates.md` → `nonox_load_skill("horizontal/swedish-year-end-closing/pitfalls-and-rates")`: Common Mistakes, Compliance Pitfalls, and Reference Rates
- `references/reporting-and-filing.md` → `nonox_load_skill("horizontal/swedish-year-end-closing/reporting-and-filing")`: Reporting Obligations, Filing, and SIE4
- `references/tax-calculations.md` → `nonox_load_skill("horizontal/swedish-year-end-closing/tax-calculations")`: Tax Calculations: AB vs Enskild Firma
$nx$::text WHERE id = 'horizontal/swedish-year-end-closing' AND md5(body::text) = 'efc8695b1937d4c74dff50e599fbf50e';
UPDATE agent_atom_registry SET body = $nx$# SRU File Format: Structure, Encoding and a Worked Example

<!-- toc -->
**Contents**

- [1. INFO.SRU structure](#1-infosru-structure)
- [2. BLANKETTER.SRU structure](#2-blankettersru-structure)
- [3. Encoding and formatting rules](#3-encoding-and-formatting-rules)
- [4. Zero-value handling](#4-zero-value-handling)
- [5. Complete example: calendar-year 2024 AB](#5-complete-example-calendar-year-2024-ab)
- [6. Validation errors](#6-validation-errors)
- [7. Data type reference](#7-data-type-reference)
- [8. Key external references](#8-key-external-references)

<!-- /toc -->

## 1. INFO.SRU structure

Posts must appear in this exact order. Omit optional posts entirely if not used.

```
#DATABESKRIVNING_START
#PRODUKT SRU
#MEDIAID <free-form ID>
#SKAPAD <YYYYMMDD> <HHMMSS>
#PROGRAM <program name and version>
#FILNAMN BLANKETTER.SRU
#DATABESKRIVNING_SLUT
#MEDIELEV_START
#ORGNR <12-digit org number>
#NAMN <submitter name, max 250 chars>
#ADRESS <postal address>
#POSTNR <5-digit postal code>
#POSTORT <city>
#AVDELNING <department>
#KONTAKT <contact person>
#EMAIL <email>
#TELEFON <max 15 chars>
#FAX <max 15 chars>
#MEDIELEV_SLUT
```

Mandatory posts: `#PRODUKT`, `#FILNAMN`, `#ORGNR`, `#NAMN`, `#POSTNR`, `#POSTORT`.

The `#PRODUKT` value is always `SRU` (post-2013). There is no `#PERIOD` post: period is encoded in each blankett type string.

## 2. BLANKETTER.SRU structure

Contains one or more blankett blocks, terminated by `#FIL_SLUT`:

```
#BLANKETT <BlankettTyp>
#IDENTITET <OrgNr> <YYYYMMDD> <HHMMSS>
#NAMN <taxpayer name>
#UPPGIFT <FältKod> <FältVärde>
... (repeat #UPPGIFT for each field)
#BLANKETTSLUT
... (repeat #BLANKETT blocks for each form section)
#FIL_SLUT
```

### INK2 requires three blankett blocks

An aktiebolag filing INK2 must include three separate blocks in this file:

| Block | BlankettTyp example | Content |
|---|---|---|
| INK2 | `INK2-2024P4` | Huvudblankett (page 1): summary fields |
| INK2R | `INK2R-2024P4` | Räkenskapsschema (pages 2-3): balance sheet + income statement |
| INK2S | `INK2S-2024P4` | Skattemässiga justeringar (page 4): tax adjustments |

### Period suffix rules

The suffix after the hyphen encodes when the fiscal year ENDS:

| Suffix | Fiscal year ends in months |
|---|---|
| P1 | January-April |
| P2 | May-June |
| P3 | July-August |
| P4 | September-December (calendar-year companies) |

The year in the type string is the INCOME YEAR (inkomstår: the calendar year in which the räkenskapsår ends), not the filing year. A company with fiscal year 2024-01-01 to 2024-12-31 uses period `2024P4`; fiscal year 2024-07-01 to 2025-06-30 uses `2025P2`.

### Each block is independent

Every blankett block carries its own `#IDENTITET` line. The `DatFramst` timestamp determines version precedence: later timestamps replace earlier submissions for the same org number and blankett type.

## 3. Encoding and formatting rules

### Encoding: ISO 8859-1 (Latin-1)

This is the single most common source of validation failure in programmatic SRU generation. **Never use UTF-8.** Swedish characters (å, ä, ö) will corrupt.

When writing files in code:
- Python: `open(path, 'w', encoding='iso-8859-1')`
- Node.js: Use `iconv-lite` to encode to `iso-8859-1` before writing
- Java: `new OutputStreamWriter(fos, StandardCharsets.ISO_8859_1)`

### Line endings

All three conventions accepted: `\r\n` (Windows), `\r` (classic Mac), `\n` (Unix).

### Amount formatting

- **Integers in hela kronor (whole SEK)**. No öre, no decimals.
- Positive: no sign, no leading zeros. Example: `1000`
- Negative: `-` prefix. Example: `-1000`. Use it only to deviate from the sign printed on the form (see sign convention below).
- **No thousands separators.** `7 135` with a space WILL fail.
- Truncation rule per SFL 22 kap. 1 §: öre are DROPPED (truncated), not rounded.
- Small rounding differences from öre truncation across multiple posts are accepted by Skatteverket.

### Sign convention (teckenkonventionen)

The sign printed on the form applies and the amount is reported as a **positive** number. Cost rows printed with "−" (e.g. INK2R 7511-7517, 7522, 7528; INK2S 7751, 7763) are therefore sent as positive amounts. A negative amount means the value deviates from the printed sign. Fields without a printed sign (balance sheet rows 2.1-2.50) are reported with their actual sign. The printed sign per field is in column `*/+/-` of Skatteverket's fältnamnstabell; see `references/sru-codes.md`.

### Org number format

Always 12 digits, format `SSÅÅMMDDNNNK`, no hyphens.
- Juridiska personer (companies): century prefix `16`
- Example: org nr `559990-0171` becomes `165599900171`

### Checkbox fields

Value: uppercase `X`. If unchecked, **omit the entire #UPPGIFT line**: never send empty values.

### The `#` character

Reserved for post names. **Forbidden in all string data values.**

## 4. Zero-value handling

**Do not emit `#UPPGIFT` lines for fields with zero value.** Omit them entirely. Including zero-value fields is a common source of validation warnings and in some cases errors.

## 5. Complete example: calendar-year 2024 AB

### INFO.SRU
```
#DATABESKRIVNING_START
#PRODUKT SRU
#SKAPAD 20250401 100000
#PROGRAM nonox 1.0
#FILNAMN BLANKETTER.SRU
#DATABESKRIVNING_SLUT
#MEDIELEV_START
#ORGNR 165590001234
#NAMN Exempelbolaget AB
#POSTNR 11122
#POSTORT Stockholm
#KONTAKT Anna Andersson
#EMAIL anna@exempel.example
#MEDIELEV_SLUT
```

### BLANKETTER.SRU
```
#BLANKETT INK2-2024P4
#IDENTITET 165590001234 20250401 100000
#NAMN Exempelbolaget AB
#UPPGIFT 7011 20240101
#UPPGIFT 7012 20241231
#UPPGIFT 7104 100000
#BLANKETTSLUT
#BLANKETT INK2R-2024P4
#IDENTITET 165590001234 20250401 100001
#NAMN Exempelbolaget AB
#UPPGIFT 7011 20240101
#UPPGIFT 7012 20241231
#UPPGIFT 7215 60000
#UPPGIFT 7251 40000
#UPPGIFT 7281 180000
#UPPGIFT 7301 25000
#UPPGIFT 7302 154400
#UPPGIFT 7365 80000
#UPPGIFT 7368 20600
#UPPGIFT 7410 500000
#UPPGIFT 7513 250000
#UPPGIFT 7514 150000
#UPPGIFT 7528 20600
#UPPGIFT 7450 79400
#BLANKETTSLUT
#BLANKETT INK2S-2024P4
#IDENTITET 165590001234 20250401 100002
#NAMN Exempelbolaget AB
#UPPGIFT 7011 20240101
#UPPGIFT 7012 20241231
#UPPGIFT 7650 79400
#UPPGIFT 7651 20600
#UPPGIFT 7670 100000
#BLANKETTSLUT
#FIL_SLUT
```

Cost rows 7513, 7514 and 7528 are printed with "−" on INK2R and are therefore sent as positive amounts. Result before tax 100 000 kr, booked tax 20 600 kr (20.6 %), årets resultat 79 400 kr (3.26 → 4.1). INK2S adds back the tax (4.3a) to reach överskott 100 000 kr at 4.15 (7670), which is carried to INK2 1.1 (7104).

## 6. Validation errors

Skatteverket validates on upload and returns a mottagningskvittens.

### Level 1 (entire submission rejected)
- Structural errors in INFO.SRU
- Posts in wrong order in any blankett block
- More than 100 level 2 errors total
- Missing `#FIL_SLUT`
- Unknown post types
- `#FILNAMN` referencing nonexistent file

### Level 2 (individual blankett block rejected, others accepted)
- Invalid org number
- Field code not valid for the blankett type
- Value violates field rules (wrong data type, out of range)
- Missing mandatory timestamp
- Invalid blankett type string

### Most frequent real-world failures
1. **Renamed files**: browsers adding `(1)` suffix
2. **Wrong period**: using `2025P4` when income year is 2024
3. **Amounts with decimals or spaces**: `7135.50` or `7 135`
4. **UTF-8 encoding** instead of ISO 8859-1
5. **Including #UPPGIFT for zero/empty values**
6. **Duplicate field codes** in same blankett block
7. **10-digit or hyphenated org number** instead of 12-digit
8. **Non-existent SRU codes**: mapping BAS accounts to wrong field codes

## 7. Data type reference

| Type | Format | Range |
|---|---|---|
| Numeriskt_A | Integer | -999,999,999,999 to 999,999,999,999 |
| Numeriskt_B | Integer | 0 to 999,999,999,999 |
| Datum_A | YYYYMMDD | Valid calendar date |
| Tid_A | HHMMSS | 00:00:00 to 23:59:59 |
| Decimal_2 | x.xx | -9,999,999,999.99 to 9,999,999,999.99 |
| Andel_4 | x.xxxx | 0.0000 to 100.0000 |
| STR_250 | String | Max 250 chars, no `#` |

## 8. Key external references

- Skatteverket tech spec: `skatteverket.se/foretag/inkomstdeklaration/forredovisningsbyraer/tekniskinformationomfiloverforing`
- BAS SRU mappings: `bas.se/kontoplaner/sru/`
- Annual field code ZIP packages: download from Skatteverket tech spec page (Excel files per period)
- Validation service: `www1.skatteverket.se/fv/fv_web/start.do`
$nx$::text WHERE id = 'horizontal/swedish-sru-filing/file-format' AND md5(body::text) = '83a9de5b151ec294eb8cba5462d3987c';
UPDATE agent_atom_registry SET body = $nx$# Swedish Invoice Compliance: Full Reference

<!-- toc -->
**Contents**

- [1. Mandatory invoice fields (ML 17 kap 24§)](#1-mandatory-invoice-fields-ml-17-kap-24)
- [2. Förenklad faktura (simplified invoice)](#2-förenklad-faktura-simplified-invoice)
- [3. Time limits for issuing invoices](#3-time-limits-for-issuing-invoices)
- [4. Electronic vs paper equivalence](#4-electronic-vs-paper-equivalence)
- [5. Kreditfaktura / ändringsfaktura](#5-kreditfaktura--ändringsfaktura)
- [6. Självfakturering (self-billing)](#6-självfakturering-self-billing)
- [7. Peppol / e-faktura](#7-peppol--e-faktura)
- [8. ROT/RUT invoicing](#8-rotrut-invoicing)
- [9. Reverse charge notation](#9-reverse-charge-notation)
- [10. Currency handling](#10-currency-handling)
- [11. OCR / Bankgirot](#11-ocr--bankgirot)
- [12. Autogiro](#12-autogiro)
- [13. Penalties](#13-penalties)
- [14. BAS kontoplan mapping](#14-bas-kontoplan-mapping)
- [15. Key law references](#15-key-law-references)
- [16. Time-dependent parameters](#16-time-dependent-parameters)

<!-- /toc -->

## 1. Mandatory invoice fields (ML 17 kap 24§)

A fullständig faktura must contain all fields per **17 kap 24§ ML (2023:200)**, implementing EU VAT Directive Article 226.

| # | Field (Swedish) | Field (English) | ML ref |
|---|---|---|---|
| 1 | Fakturadatum | Invoice issue date | 17:24 p.1 |
| 2 | Löpnummer (unique sequential from one or more series) | Invoice number | 17:24 p.2 |
| 3 | Säljarens momsregistreringsnummer (SE + 10 digits + 01) | Seller VAT ID | 17:24 p.3 |
| 4 | Köparens momsregistreringsnummer (when RC or intra-EU) | Buyer VAT ID | 17:24 p.4 |
| 5 | Säljarens fullständiga namn och adress | Seller name and address | 17:24 p.5 |
| 6 | Köparens fullständiga namn och adress | Buyer name and address | 17:24 p.6 |
| 7 | Varornas mängd och art / tjänsternas omfattning och art | Quantity and nature | 17:24 p.7 |
| 8 | Leveransdatum/tillhandahållandedatum, or date of förskotts-/a conto-betalning (if ≠ invoice date) | Delivery or prepayment date | 17:24 p.8 |
| 9 | Beskattningsunderlag per skattesats eller undantag, enhetspris exkl. moms, rabatter | Tax base per rate | 17:24 p.9 |
| 10 | Mervärdesskattesats (25%, 12%, or 6%) | VAT rate | 17:24 p.10 |
| 11 | Mervärdesskattebelopp | VAT amount | 17:24 p.11 |
| 12 | "Självfakturering" (if self-billing) | Self-billing text | 17:24 p.12 |
| 13 | ML/Directive reference or other statement (if VAT-exempt) | Exemption ref | 17:24 p.13 |
| 14 | "Omvänd betalningsskyldighet" (if reverse charge) | RC notation | 17:24 p.14 |
| 15 | Transport media details (new means of transport to another EU country) | Vehicle specifics | 17:24 p.15 |
| 16 | "Vinstmarginalbeskattning för resebyråer" | Travel agency margin scheme | 17:24 p.16 |
| 17 | "Vinstmarginalbeskattning för begagnade varor / konstverk / samlarföremål och antikviteter" | Second-hand margin scheme | 17:24 p.17 |

**Förskotts- och a conto-betalningar:** must be invoiced too (17 kap 14§); the payment date goes in p.8.

**Reverse charge:** p.9-11 may be omitted if the invoice instead states the tax base with reference to the p.7 details (17 kap 25§).

**Löpnummerserie:** Must enable detection of missing invoices. Multiple series permitted (per unit, POS, etc.). Also required by BFL 5 kap 6§. Gaps or duplicates are a compliance red flag.

## 2. Förenklad faktura (simplified invoice)

**ML 17 kap 26-28§**, **SKVFS 2024:16**.

Threshold: total **≤ SEK 4,000 including VAT**.

Also permitted when trade/technical conditions make full invoicing impractical (vending machines, fuel pumps, parking meters).

Reduced content: date, seller ID (VAT/org number), description of goods/services, VAT amount or data to calculate it.

**Cannot** be used for: intra-EU transactions, distance sales, cross-border reverse charge.

**Small-business VAT exemption (18 kap ML, from 1 January 2025):** A seller covered by the exemption may issue a förenklad faktura at any amount (17 kap 26§ p.4). The invoice must not show VAT (18 kap 41§) and must state that the supply is exempt under 18 kap 4§ (17 kap 28§ p.6).

## 3. Time limits for issuing invoices

- Domestic: no hard statutory deadline; "without undue delay" per god affärssed.
- Intra-EU goods/services (main rule): **15th of month following delivery/performance** (17 kap 17-18§§).
- Construction services: **end of second month after performance** (17 kap 16§).

## 4. Electronic vs paper equivalence

Electronic invoices = identical legal standing (2 kap 9-10§ ML). E-invoicing requires buyer consent (17 kap 20§). PDF by email is a legal faktura but not a structured e-faktura. Archive for **7 years** (BFL 7 kap). Since July 2024, paper originals may be destroyed immediately after digital transfer (amended 7 kap 6§ BFL).

No specific language requirement in ML. VAT amounts must be in SEK if accounting currency is SEK. Skatteverket may request translations.

## 5. Kreditfaktura / ändringsfaktura

Term in ML (2023:200): **ändringsfaktura**. Business terms "kreditfaktura" and "kreditnota" remain in use.

### When to issue

Incorrect original, goods returned, price reduction post-invoicing, partial/full cancellation, erroneous VAT correction.

### Governing law

**17 kap 22-23§ ML (2023:200)**.

### Mandatory content

1. The specific change to the original invoice
2. Specific and unambiguous reference to the original invoice (typically löpnummer)
3. What has been changed
4. Own unique fakturanummer and fakturadatum
5. Amounts shown as negative values
6. VAT specified per momssats from the original

Notation: "Er tillgodo" replaces "Att betala".

When citing specific original is impractical (volume rebates): customer number + date range + description is accepted.

### Partial credits

Fully permitted. Must specify which items credited, partial negative amount, proportional VAT per skattesats.

### VAT adjustment mechanics

Seller reduces utgående moms in the credit note period. Buyer must reduce ingående moms in the same period. For felaktigt debiterad mervärdesskatt, a valid kreditfaktura is a prerequisite before seller can adjust VAT return.

### BAS journal entries

**Seller issuing credit note (25% example):**

| Account | Debit | Credit |
|---|---|---|
| 3011 Försäljning tjänster 25% | X | |
| 2611 Utgående moms 25% | X | |
| 1510 Kundfordringar | | X |

12%: 3002/2621. 6%: 3003/2631. Mirror reversal of original.

**Buyer receiving credit note:**
Debit 2440 Leverantörsskulder, Credit purchase account (40xx), Credit 2641 Ingående moms.

## 6. Självfakturering (self-billing)

**ML 17 kap 15§** (old 11 kap 4§).

### Three cumulative conditions

1. **Pre-existing agreement (avtal i förväg).** Written recommended, oral technically sufficient. Should specify scope, transactions, format, approval, duration, termination.
2. **Approval procedure (godkännandeförfarande).** Passive approval accepted: silence within agreed timeframe = approval, provided seller can review and object.
3. **"Självfakturering" notation** on every invoice.

Seller remains responsible for VAT reporting. Both parties archive 7 years per BFL 7 kap 2§.

Peppol: `InvoiceTypeCode` **389**.

## 7. Peppol / e-faktura

### Legal framework

**Lag (2018:1277) om elektroniska fakturor till följd av offentlig upphandling** transposed EU Directive 2014/55/EU. Mandatory for B2G since **1 April 2019**. Format: **EN 16931**, Swedish implementation = **Peppol BIS Billing 3.0**. DIGG is Sweden's Peppol Authority. Over 95% of Swedish public entities registered.

**MDFFS 2019:1** mandates public entities to register as Peppol receivers. SFTI phased out EDIFACT ESAP 6 from recommended formats (July 2025).

### BIS Billing 3.0 format

UBL 2.1 XML. Current version: 3.0.20.

TypeCodes: **380** = invoice, **381** = credit note, **389** = self-billing.

Required identification strings:
```xml
<cbc:CustomizationID>urn:cen.eu:en16931:2017#compliant#urn:fdc:peppol.eu:2017:poacc:billing:3.0</cbc:CustomizationID>
<cbc:ProfileID>urn:fdc:peppol.eu:2017:poacc:billing:01:1.0</cbc:ProfileID>
```

Mandatory header: `cbc:ID`, `cbc:IssueDate`, `cbc:InvoiceTypeCode` (380/381/389), `cbc:DocumentCurrencyCode`, `cac:AccountingSupplierParty`, `cac:AccountingCustomerParty`, `cac:TaxTotal`, `cac:LegalMonetaryTotal`, ≥1 `cac:InvoiceLine`. Either `BuyerReference` (BT-10) or `OrderReference` (BT-13) required.

### Sweden-specific validation rules

| Rule | Requirement |
|---|---|
| SE-R-001 | Swedish VAT numbers must be 14 characters (SE + 10 digits + 01) |
| SE-R-005 | SE sellers must include "Godkänd för F-skatt" |
| SE-R-006 | Valid VAT rates for SE sellers: 6%, 12%, 25% with category S |
| SE-R-009 | Bankgiro Account ID: 7-8 characters |
| SE-R-011 | Bankgiro uses PaymentMeansCode=30 |
| SE-R-012 | Plusgiro uses PaymentMeansCode=30 |

### Identifiers

Swedish orgs: prefix **0007** + 10-digit organisationsnummer (e.g., `0007:5599900387`).
GLN: prefix **0088** + 13 digits.
VAT in UBL: `cac:PartyTaxScheme/cbc:CompanyID` = `SE559990038701`.

### ML 17 kap → Peppol UBL field mapping

| ML requirement | EN 16931 BT | UBL element |
|---|---|---|
| Fakturadatum | BT-2 | `cbc:IssueDate` |
| Löpnummer | BT-1 | `cbc:ID` |
| Säljarens moms-nr | BT-31 | `cac:AccountingSupplierParty/.../cbc:CompanyID` |
| Köparens moms-nr | BT-48 | `cac:AccountingCustomerParty/.../cbc:CompanyID` |
| Namn+adress (säljare) | BT-27, BT-35-39 | `cac:AccountingSupplierParty` |
| Varornas mängd+art | BT-129, BT-153 | `cac:InvoiceLine/cbc:InvoicedQuantity` + `cac:Item/cbc:Name` |
| Leveransdatum | BT-72 | `cac:InvoicePeriod/cbc:StartDate` or `cbc:TaxPointDate` (BT-7) |
| Beskattningsunderlag per skattesats | BT-116 | `cac:TaxSubtotal/cbc:TaxableAmount` |
| Momssats | BT-119 | `cac:TaxCategory/cbc:Percent` |
| Momsbelopp | BT-110 | `cac:TaxTotal/cbc:TaxAmount` |
| "Omvänd betalningsskyldighet" | BT-121 | `cbc:TaxExemptionReason` + TaxCategory code AE |
| "Självfakturering" | BT-3 | `cbc:InvoiceTypeCode` = 389 |

### B2B e-invoicing timeline

B2B voluntary as of September 2026; no domestic B2B mandate has been decided. Ministry of Finance launched formal inquiry (Dir. 2026:9) **5 February 2026**, report due **30 November 2027**. EU ViDA directive (Directive (EU) 2025/516, adopted 11 March 2025) allows member states to mandate domestic B2B e-invoicing without EU approval. ViDA timeline: single VAT registration from **1 July 2028**; platform deemed-supplier rules from 1 July 2028 at the earliest and 1 January 2030 at the latest; mandatory e-invoicing plus digital reporting for intra-EU B2B from **1 July 2030** (replaces periodisk sammanställning).

## 8. ROT/RUT invoicing

### Fakturamodellen

Company invoices full amount, shows ROT/RUT deduction, reduces "att betala." Customer pays reduced amount **electronically** (cash disqualified since 1 Jan 2020). Company applies to Skatteverket via "Rot och rut: företag." SKV pays company directly (~10 days). **F-skatt required** per HUSFL 6-9§§.

### Required invoice fields

1. Company name + F-skatt statement
2. Customer personnummer (ÅÅÅÅMMDD-XXXX)
3. Type of work performed
4. Where and when work performed
5. ROT: fastighetsbeteckning or BRF orgnr + lägenhetsnummer
6. Separate line items: arbetskostnad, materialkostnad, övriga kostnader
7. Total excl/incl moms with moms amount
8. Calculated skattereduktion amount

### Deduction rates and caps (2024-2026)

| Parameter | ROT | RUT |
|---|---|---|
| Standard % | 30% of labor incl. moms | 50% of labor incl. moms |
| Standard max/person/year | 50,000 SEK | 75,000 SEK |
| Standard combined max | 75,000 SEK (ROT capped at 50k within) | |
| 2024 H2 (Jul-Dec) | Max raised to 75k, caps separated, total possible 150k | |
| 2025 (12 May-31 Dec) | ROT % raised to **50%** (Betänkande 2024/25:FiU32) | 50% unchanged |
| 2026 | Standard 30%/50% rules resume | |

### BAS journal entries

Example: 18,000 SEK arbetskostnad = 22,500 inkl. moms (25%), ROT 30% = 6,750 SEK.

**Invoice issued:**

| Account | Debit | Credit |
|---|---|---|
| 1511 Kundfordringar (customer portion) | 23,875 | |
| 1513 Kundfordringar: delad faktura (SKV) | 6,750 | |
| 3010 Försäljning | | 24,500 |
| 2610 Utgående moms 25% | | 6,125 |

Customer pays: Debit 1930, Credit 1511.
SKV pays: Debit 1930, Credit 1513.
SKV denies: Debit 1510, Credit 1513 (re-invoice customer).

Account 1513 exists in BAS Kontoplan 1 but not Kontoplan 2. Alternative: 1600 Övriga kortfristiga fordringar.

### Application deadline

**31 January of the year following the payment year.** Payment date (not invoice or work date) determines tax year.

## 9. Reverse charge notation

### Invoice requirements

Per **17 kap 24§ punkt 14 ML**: when buyer is liable for VAT, invoice must include notation. Three accepted forms:
- Swedish: "Omvänd betalningsskyldighet"
- English: "Reverse charge"
- Reference to ML paragraph or EU Directive article

Invoice must include buyer's VAT number and charge **no VAT**.

### Scenario reference

**Domestic construction (byggtjänster): ML 16 kap 13§:**
Applies when buyer is taxable person who not only temporarily provides construction services.
Seller: Box 41. Buyer: Box 24, output VAT Box 30, input VAT Box 48.

**EU services (B2B main rule): ML 16 kap 9§ + 6 kap 33§:**
Swedish business buys services from EU seller under main rule.
Buyer: Box 21, output VAT Box 30-32, input VAT Box 48. Seller: Box 39 + periodisk sammanställning.

**Intra-EU goods: ML 10 kap 42§:**
Text: "Unionsintern leverans" or ref to Article 138 Directive 2006/112/EC. Both VAT numbers required.
Seller: Box 35 + periodisk sammanställning. Buyer: Box 20, output VAT Box 30-32, input VAT Box 48.

**Electronics >100k SEK: ML 16 kap 16§:**
Mobile phones, integrated circuits, game consoles, tablets, laptops when invoice excl. VAT > SEK 100,000. In effect since 1 April 2021.

**Other:** Scrap metal/waste (16:14), CO₂ allowances (16:15), gold (16:11-12). Full scope: 16 kap 6-17§§.

### BAS accounts for reverse charge

| Account | Purpose |
|---|---|
| 2614 | Utgående moms, omvänd betalningsskyldighet 25% |
| 2624 | Utgående moms, omvänd betalningsskyldighet 12% |
| 2634 | Utgående moms, omvänd betalningsskyldighet 6% |
| 2647 | Ingående moms omvänd betalningsskyldighet varor och tjänster i Sverige (domestic) |
| 2645 | Beräknad ingående moms på förvärv från utlandet |
| 4425 | Inköp av tjänster i Sverige, omvänd betalningsskyldighet, 25% (e.g. byggtjänster; momsdeklaration ruta 24) |
| 4515 | Inköp av råvaror och material från annat EU-land, 25% |
| 4535 | Inköp av tjänster från annat EU-land, 25% |
| 4545 | Import av råvaror och material, 25% (non-EU imports, not EU purchases) |
| 3231 | Försäljning byggsektorn, omvänd betalningsskyldighet |
| 3308 | Försäljning tjänster till annat EU-land |

## 10. Currency handling

### Rules

Invoicing in any currency is permitted. Per **ML 17 kap 29§**: VAT amount must be in the company's redovisningsvaluta. For SEK companies: VAT in **both invoice currency and SEK**.

### Exchange rate sources (ML 8 kap 21-23§)

Two permitted sources (choose one consistently):
1. Mid-rate (mittkurs) from **Nasdaq OMX Stockholm AB** (published on Riksbanken's website)
2. Latest published **ECB rate**

Rate to use: **at time of taxable event** (delivery/supply date or advance payment date, not invoice date unless same). Continuous supplies: last delivery day of invoiced period. Two non-euro currencies via ECB: route through EUR (8 kap 22§).

### Exchange rate differences

No VAT impact. VAT locked at original transaction rate. Differences are P&L items only. Revalue monetary items to balance sheet date per 4 kap 13§ ÅRL and K2/K3.

### BAS accounts

| Account | Purpose |
|---|---|
| 3960 | Valutakursvinster, rörelsefordringar/-skulder |
| 7960 | Valutakursförluster, rörelsefordringar/-skulder |
| 8230 | Valutakursdifferenser, långfristiga fordringar |
| 8330 | Valutakursdifferenser, kortfristiga fordringar/placeringar |
| 8430 | Valutakursdifferenser, skulder (long-term loans) |

Decision: customer receivables (1510) and supplier payables (2440) → 3960/7960. Financial instruments/loans → 8230/8330/8430. Per K3 Ch. 30: recognize in income statement in the period they arise.

## 11. OCR / Bankgirot

### OCR format

2-25 digit numeric reference. Last digit = check digit via **Luhn algorithm (Modulus 10)**. Recommended length: 5-15 digits. Typically encodes invoice number and/or customer number.

### Control levels

| Level | Behavior |
|---|---|
| OCR 1 | Soft: warning only |
| OCR 2 | Hard: payment rejected if wrong |
| OCR 3 | Hard + variable length control |
| OCR 4 | Hard + fixed length |

Hard control → ~100% auto-match rate. Requires bank agreement for "Bankgiro Inbetalningar" with OCR-referenskontroll. Sweden transitioning to ISO 20022 in 2026; file-initiated payments with incorrect OCR will be rejected.

## 12. Autogiro

Direct debit via Bankgirot. Business signs agreement with bank linking Bankgiro number. Customer grants **medgivande** (mandate) via BG600P/BG600F, internet bank, or BankID. Activation: up to 2 banking days.

Business submits payment files to Bankgirot. Customer right to request repayment within **8 weeks** per Betaltjänstlagen if amount unknown or unreasonably high. Business must notify customers in advance of amounts and dates.

## 13. Penalties

### Denied VAT deductions

Skatteverket can deny avdragsrätt when invoices lack mandatory fields per 17 kap 24-28§. Per EU case law (C-272/13): purely formal defects are correctable ("healable"). Material requirements (goods/services in VAT-liable business) are primary; formal are secondary but necessary. Missing VAT amount entirely → new corrected invoice required, deduction only from corrected invoice period.

### Skattetillägg (SFL 49 kap)

| Situation | Rate |
|---|---|
| Oriktig uppgift: income tax | 40% |
| Oriktig uppgift: VAT/employer contributions | 20% |
| Periodization error: income tax | 10% |
| Periodization error: VAT (≤4 months, ≤3-month periods) | 2% |
| Periodization error: VAT (annual or >4 months) | 5% |

Deducting ingående moms on non-compliant invoices: **20% skattetillägg**. Felaktigt debiterad moms: buyer gets no deduction; 20% reduced to 1/4 if seller reported and paid. Voluntary correction before investigation normally avoids skattetillägg.

### Criminal consequences

BFL: all transactions require verifikationer (5 kap 7§), archived 7 years (7 kap).
Bokföringsbrott (11 kap 5§ BrB): up to 2 years, grovt 6 months-6 years.
False invoices: skattebrott (Skattebrottslagen) up to 2 years, grovt 6 months-6 years, plus potential penningtvättsbrott.

## 14. BAS kontoplan mapping

### Accounts receivable (15xx)

| Account | Name |
|---|---|
| 1510 | Kundfordringar (main/group) |
| 1511 | Kundfordringar (sub / customer portion split) |
| 1512 | Belånade kundfordringar (factoring) |
| 1513 | Kundfordringar: delad faktura (ROT/RUT SKV) |
| 1516 | Tvistiga kundfordringar |
| 1516 | Tvistiga kundfordringar |
| 1518 | Ej reskontraförda kundfordringar |
| 1519 | Nedskrivning av kundfordringar (contra, credit balance) |

(BAS 2026 has no 1515; older charts used it for osäkra kundfordringar.)

### Revenue (30xx-34xx)

| Account | Name |
|---|---|
| 3001 | Försäljning Sverige 25% |
| 3002 | Försäljning Sverige 12% |
| 3003 | Försäljning Sverige 6% |
| 3004 | Försäljning Sverige momsfri |
| 3105 | Export varor utanför EU |
| 3108 | Varor till annat EU-land, momsfri |
| 3231 | Byggsektorn omvänd betalningsskyldighet |
| 3305 | Tjänster utanför EU |
| 3308 | Tjänster till annat EU-land |
| 3950 | Återvunna avskrivna kundfordringar |

### VAT (26xx)

| Account | Name |
|---|---|
| 2610/2611 | Utgående moms 25% |
| 2612 | Utgående moms egna uttag 25% |
| 2614 | Utgående moms omvänd skattskyldighet 25% |
| 2615 | Utgående moms import varor 25% |
| 2620/2621 | Utgående moms 12% |
| 2630/2631 | Utgående moms 6% |
| 2640 | Ingående moms (group) |
| 2645 | Beräknad ingående moms utlandet |
| 2647 | Ingående moms omvänd betalningsskyldighet Sverige |
| 2650 | Redovisningskonto moms (settlement) |

### Bad debts flow

1. Befarad förlust: Debit **6352** (befarade förluster), Credit **1519** (nedskrivning, contra to 1510). The receivable stays on 1510; move it to **1516** only if it is disputed.
2. Konstaterad förlust: Debit **6351** (konstaterade förluster) and Credit **1510**; reverse the provision Debit **1519** Credit **6352**; recover the VAT by debiting 2610/2620/2630
3. Later payment of a written-off receivable: book it back through 3950 (återvunna kundfordringar)

VAT recovery on bad debts permitted under **ML 7 kap 43§** when loss is konstaterad (bankruptcy, failed enforcement, acknowledged insolvency).

### Invoice extras

| Item | Account | VAT |
|---|---|---|
| Faktureringsavgift | 3540 | 25% VAT |
| Öresavrundning | 3740 | No VAT |
| Påminnelseavgift | No dedicated BAS 2026 account: **3540** Faktureringsavgifter or a free account in group 39 | No VAT |
| Dröjsmålsränta | 8313/8310 | No VAT (financial income) |

Påminnelseavgift (no VAT): BAS 2026 has no dedicated account: use **3540** Faktureringsavgifter or a free account in group 39.

### Invoices to private persons: konsumentkreditlag (2026:1011), from 20 November 2026

An invoice a consumer pays afterwards is a credit (betalningsanstånd, 1 kap. 3 §). The act replaced konsumentkreditlagen (2010:1846) on 2026-11-20; agreements entered into before that day stay under the old act (övergångsbestämmelserna p. 3). Source: SFS 2026:1011, prop. 2025/26:223, bet. 2025/26:CU26.

The invoice stays outside credit assessment, pre-contract information, the documented credit agreement and the right of withdrawal only as a **särskild fakturakredit** (definition 1 kap. 3 §; exemptions 2 kap. 9 §, 3 kap. 19 §, 4 kap. 21 §, 5 kap. 7 §, 6 kap. 13 §). All three must hold:

| Condition | Meaning for the invoice |
|---|---|
| The seller gives the credit itself | Not a payment company or financier as creditor |
| No kreditkostnad | No interest and no fakturaavgift, aviavgift or similar charge for paying by invoice, wherever it stands on the invoice |
| Due within 50 days of delivery | Counted from the day the goods or service were delivered. 14 days, and the claim may not be sold meanwhile, when the seller is NOT a mindre företag (250 employees or more, turnover above EUR 50 million) and the sale is a distance contract made online |

Not credit costs, so they do not break the exemption (prop. 2025/26:223, kommentaren till 1 kap. 3 §): **dröjsmålsränta** and the **påminnelseavgift** and other costs under lag (1981:739) om ersättning för inkassokostnader (which must be agreed in advance). Limits that apply to a särskild fakturakredit too: dröjsmålsränta at most the reference rate + 20 percentage points, and no compensation for the delay other than dröjsmålsränta (4 kap. 4 §).

Outside the exemption the act applies in full. NoNox refuses such an invoice to a customer of type `individual` dated 2026-11-20 or later (`INVOICE_CONSUMER_CREDIT_TERMS_TOO_LONG`, `INVOICE_CONSUMER_CREDIT_FEE`; `lib/invoices/consumer-credit.ts`). Invoices to businesses are not affected.

## 15. Key law references

| Topic | Current law | Old law |
|---|---|---|
| Invoice content | ML 17 kap 24§ (2023:200) | ML 11 kap 8§ (1994:200) |
| Simplified invoice | ML 17 kap 26-28§ | ML 11 kap 9§ |
| Small-business exemption invoice | ML 18 kap 41§, 17 kap 26§ p.4, 28§ p.6 | - |
| Credit note | ML 17 kap 22-23§ | ML 11 kap 10§ |
| Self-billing | ML 17 kap 15§ | ML 11 kap 4§ |
| Reverse charge | ML 16 kap 6-17§§ | ML 1 kap 2§ st.4 |
| Currency conversion | ML 8 kap 21-23§ | ML 7 kap 7a§ |
| E-invoice B2G | Lag (2018:1277) | - |
| ROT/RUT | HUSFL (2009:194) 6-9§§ | - |
| Invoice archiving | BFL 7 kap | - |
| Skattetillägg | SFL 49 kap | - |

## 16. Time-dependent parameters

These values change. Always verify against the sections above or search current rates:

- Förenklad faktura threshold: **SEK 4,000** (SKVFS 2024:16)
- ROT deduction %: 30% standard, 50% for payments 12 May-31 Dec 2025
- RUT deduction %: 50%
- ROT max/person/year: 50,000 SEK (75,000 in 2024 H2)
- RUT max/person/year: 75,000 SEK
- Combined max: 75,000 SEK (separated in 2024 H2)
- Electronics RC threshold: 100,000 SEK excl. VAT per invoice
- Skattetillägg VAT: 20% (periodization: 2-5%)
- Archive retention: 7 years (BFL 7 kap)
$nx$::text WHERE id = 'horizontal/swedish-invoice-compliance/invoice-rules' AND md5(body::text) = '8f78ff880bf3c3758bba97ba9d8613ee';
UPDATE agent_atom_registry SET body = $nx$---
name: swedish-financial-reporting
description: >
  Swedish financial reporting: årsredovisning structure (K2/K3 uppställningsform, noter, förvaltningsberättelse, underskrifter), Bolagsverket filing (deadlines, förseningsavgifter, iXBRL, revisionsplikt, tvångslikvidation), INK2 form logic (INK2R/INK2S field mappings, skattemässiga justeringar, periodiseringsfond/överavskrivningar/koncernbidrag). Trigger on ANY årsredovisning structure question, K2/K3 reporting differences, noter requirements, förvaltningsberättelse, underskrifter, kassaflödesanalys, Bolagsverket filing, förseningsavgifter, digital inlämning, iXBRL, revisionsplikt, INK2/INK2R/INK2S, skattemässiga justeringar, BAS-to-INK2 mappings, N9. Also "vilka noter krävs", "deadline årsredovisning", "hur fyller jag i INK2", "vem ska skriva under". Not for bokslut/closing mechanics (use swedish-year-end-closing). Always use over training data.
---

# Swedish Financial Reporting

Authoritative reference for årsredovisning document structure, Bolagsverket filing, and INK2 form logic. This skill covers the **reporting and filing** layer; for closing entries and bokslutstransaktioner, use `swedish-year-end-closing`. For VAT declarations, use `swedish-vat`. For tax planning, use `swedish-tax-planning`.

## How to use this skill

This skill has three reference files. Read the one(s) relevant to the query:

| Query about | Read |
|---|---|
| Årsredovisning structure, K2/K3 document format, noter, förvaltningsberättelse, underskrifter, kassaflödesanalys, flerårsöversikt, who may use K2, K2 changes 2026 (BFNAR 2025:2), hållbarhetsrapport (CSRD) | `references/arsredovisning-structure.md` |
| Bolagsverket filing, deadlines, förseningsavgifter, digital filing, iXBRL, revisionsplikt, tvångslikvidation | `references/bolagsverket-filing.md` |
| INK2 form, INK2R/INK2S fields, skattemässiga justeringar, BAS-to-INK2 mapping, periodiseringsfond/överavskrivningar/koncernbidrag in declaration, common errors | `references/ink2-form-logic.md` |

For questions spanning multiple areas (e.g. "what's the full timeline from bokslut to filing?"), read all relevant files.

## Quick-reference: critical thresholds

### Större företag (ÅRL 1:3 § p.4) -- 2 of 3 over 2 years
- Anställda > 50
- Balansomslutning > 40 MSEK
- Nettoomsättning > 80 MSEK

### Revisionsplikt exemption (ABL 9:1 §) -- must NOT exceed 2 of 3
- Anställda > 3
- Balansomslutning > 1.5 MSEK
- Nettoomsättning > 3 MSEK

Both sets of thresholds are unchanged in 2026. The ÅRL company-categories inquiry (Ju 2025:11) reported in SOU 2026:59: a proposed mikroföretag category from the FY beginning after 2027-12-31, not law yet.

### Key deadlines (calendar year AB, FY ending Dec 31)
- Årsredovisning to Bolagsverket: **7 months** (July 31)
- INK2 to Skatteverket: **~7 months** (August 1, or next weekday)
- Förseningsavgift 1: day 1 after deadline
- Förseningsavgift 2: +2 months
- Förseningsavgift 3 + likvidationshotbrev: +2 more months (11 months total)

### Förseningsavgifter (FY beginning 2025-01-01+)
- Privat AB: 7,500 + 7,500 + 15,000 = **30,000 SEK**
- Publikt AB: 15,000 + 15,000 + 30,000 = **60,000 SEK**

## Key law references

| Statute | Area |
|---|---|
| ÅRL (1995:1554) | Document structure, notes, filing |
| ABL (2005:551) | Revision, signatures, liquidation |
| IL (1999:1229) | All tax adjustments (INK2) |
| SFL (2011:1244) | Declaration duties, deadlines, penalties |
| BFNAR 2016:10 | K2 |
| BFNAR 2012:1 | K3 |

---

## Loadable references

The reference files named above are NOT included in this body. When a question genuinely needs that depth, load the specific one on demand with `nonox_load_skill`, and only then:

- `references/arsredovisning-structure.md` → `nonox_load_skill("horizontal/swedish-financial-reporting/arsredovisning-structure")`: Årsredovisning Document Structure (K2/K3)
- `references/bolagsverket-filing.md` → `nonox_load_skill("horizontal/swedish-financial-reporting/bolagsverket-filing")`: Bolagsverket Filing Requirements
- `references/ink2-form-logic.md` → `nonox_load_skill("horizontal/swedish-financial-reporting/ink2-form-logic")`: INK2 Form Logic
$nx$::text WHERE id = 'horizontal/swedish-financial-reporting' AND md5(body::text) = 'b5847c9b65df2ee650dd8eed08ec5cf6';
UPDATE agent_atom_registry SET body = $nx$---
name: swedish-invoice-compliance
description: "Swedish invoice compliance (fakturering) reference. Covers mandatory invoice fields per ML 17 kap 24§ (2023:200), förenklad faktura, kreditfaktura/ändringsfaktura, självfakturering, Peppol BIS 3.0 e-faktura for B2G/B2B, ROT/RUT-avdrag invoicing with fakturamodellen and BAS accounts (1513, 3740), reverse charge notation per scenario (byggtjänster, EU, electronics), currency/VAT conversion, OCR/Bankgirot, autogiro, skattetillägg, and BAS mapping for AR/revenue/VAT/bad debts. Trigger on ANY Swedish invoice question, faktura validation, kreditfaktura, självfakturering, Peppol, e-faktura, ROT/RUT fakturering, omvänd betalningsskyldighet, faktureringsvaluta, OCR-nummer, ML 17 kap, fakturamodellen, or creating/validating/booking Swedish invoices. Always use over training data -- ML 2023:200 replaced ML 1994:200 on 1 July 2023, moving invoice rules from old Chapter 11 to Chapter 17."
---

# Swedish Invoice Compliance (Fakturering)

**Invoicing rules moved from Chapter 11 (ML 1994:200) to Chapter 17 (ML 2023:200) on 1 July 2023.** Every legacy reference to "ML 11 kap" maps to ML 17 kap in current law. Always cite ML (2023:200). Account numbers follow **BAS 2026**.

## How to use this skill

| File | When to read |
|---|---|
| `references/decision-trees.md` | Validating or building one invoice: the 17-point ML 17:24 check, whether a förenklad faktura is allowed, which reverse charge scenario applies, ROT/RUT requirements, the credit note checklist, and the common error patterns with their fixes |
| `references/invoice-rules.md` | The rules behind those trees, in 16 numbered sections: mandatory fields, förenklad faktura, time limits, kreditfaktura, självfakturering, Peppol BIS 3.0 and the ML→UBL mapping, ROT/RUT, reverse charge, currency, OCR, autogiro, penalties, BAS mapping, law references, time-dependent parameters |

## Is this invoice valid?

Walk **ML 17 kap 24§** in order. Points 1-11 are always required:

fakturadatum (p.1), unique löpnummer from a series (p.2), seller's and buyer's momsreg.nr (p.3-4, the buyer's only when reverse charge or intra-EU), both parties' name and address (p.5-6), quantity and nature of the goods or services (p.7), delivery or prepayment date when it differs from the invoice date (p.8), beskattningsunderlag per skattesats and unit price excl. VAT (p.9), the VAT rate (p.10), the VAT amount and also in SEK (p.11, 17:29).

Point 12 adds the notation the case calls for: "Självfakturering", an exemption reference, "Omvänd betalningsskyldighet", new-means-of-transport details, or a margin scheme statement.

Missing any of 1-11 = non-compliant. Missing 12 when applicable = non-compliant. Prepayments and a conto payments must also be invoiced (ML 17:14).

The full tree, and the simplified-invoice, reverse-charge, ROT/RUT and credit note trees, are in `references/decision-trees.md`.

## Never guess these

| Situation | Why | What to do |
|---|---|---|
| The ROT percentage for a job | 30 % is standard, but 50 % applied 12 May-31 Dec 2025 and the 2024 H2 caps were separated | Take the payment date, then read the rates table in `invoice-rules.md` §8 |
| Whether the buyer accounts for the VAT | Charging VAT when reverse charge applies leaves the buyer unable to deduct it | Settle the scenario first (`decision-trees.md` §3), then charge 0 % and add the notation |
| Which account a reverse charge posts to | Domestic and foreign acquisitions use different input VAT accounts (2647 vs 2645) | Read the account table in `invoice-rules.md` §9 |
| Whether a customer has ROT/RUT room left | The cap is per person per year across all suppliers, and Skatteverket pays short | Ask the customer, and expect part payments |
| The status of a B2B e-invoicing mandate | B2G is mandatory since April 2019; no domestic B2B mandate has been decided | Read the timeline in `invoice-rules.md` §7 before stating any date |
| An invoice in foreign currency | The rate source and the taxable-event date are both prescribed | Read `invoice-rules.md` §10; always show the VAT amount in SEK |

## Peppol e-invoices in NoNox

NoNox sends Peppol BIS Billing 3 e-invoices from the invoice page in the dashboard (`POST /api/invoices/{id}/peppol/send`, Access Point: Qvalia). Sending is an add-on to the paid plans (part of the plan only for a company that had Peppol before the add-on existed), with access per company, ordered under Inställningar > Kopplingar > E-faktura via Peppol (Settings > Connections > E-invoicing via Peppol), where the price is shown: when an owner or administrator of a paying company (a paid plan, or a trial with a card on file) orders it there, the add-on opens at that price and Peppol is on at once; otherwise the order is kept and support opens the add-on, or an owner or administrator opens it on that page, and Peppol switches on by itself once the company also pays. An agent never opens the add-on. A company without a paid plan is told to choose one. Access carries a send cap per calendar month (10 by default); when it is used up the dashboard says so and support can raise it. Receiving is opt-in, switched on by the company on the same page. Restrictions: senders with an organisationsnummer, which is every legal form except enskild firma (its org number is the owner's personnummer, so it needs a GLN, not yet supported), standard invoices only (no credit notes, no self-billing), Swedish org-number buyers (scheme 0007; a buyer whose org number is a personnummer, i.e. an enskild firma customer, is refused until GLN identifiers are supported), SEK invoices with taxable Swedish VAT at 6, 12 or 25 % only (no reverse charge, no VAT-exempt sales, no ROT/RUT deductions), and Er referens (BuyerReference) set. Agents send with `nonox_send_invoice_peppol` (staged, a person approves; check `nonox_get_invoice_peppol_readiness` first) or v1 `POST /api/v1/companies/{companyId}/invoices/{id}/send-peppol`, under the same grant and restrictions. Never describe Peppol sending as absent; it needs a paid plan and, unless it is part of the plan, the add-on. A successful dashboard Peppol send issues the invoice itself, so do not mark it as sent afterwards. If the dashboard reports that the invoice was sent via Peppol but could not be marked as sent, complete the issuance with `nonox_mark_invoice_as_sent` on the still-draft invoice (if it already shows as sent, the verifikat exists and only its link to the invoice needs repair: do not mark it as sent again, leave the repair to support). Where the company has no paid plan, or the sender is an enskild firma, use an external e-invoice provider for delivery, then record the delivery with `nonox_mark_invoice_as_sent`.

Peppol format, identifiers, SE-R validation rules and the ML to UBL mapping: `references/invoice-rules.md` §7.

## Related skills

| Question | Skill |
|---|---|
| VAT rates, rutor, reverse charge and EU trade in depth | `swedish-vat` |
| Byggmoms, ROT in a construction context, ÄTA | `vertical/bygg-hantverk` |
| Distance selling, OSS/IOSS, marketplaces | `vertical/e-handel` |
| Verifikationer, archiving, bookkeeping duty | `swedish-accounting-compliance` |
| Exporting or importing the invoice ledger | `swedish-sie-import-export` |
| Kundfordringar at year end, bad debt provisions | `swedish-year-end-closing` |
| Invoicing against project progress | `swedish-project-accounting` |


---

## Loadable references

The reference files named above are NOT included in this body. When a question genuinely needs that depth, load the specific one on demand with `nonox_load_skill`, and only then:

- `references/decision-trees.md` → `nonox_load_skill("horizontal/swedish-invoice-compliance/decision-trees")`: Swedish Invoice Compliance: Decision Trees
- `references/invoice-rules.md` → `nonox_load_skill("horizontal/swedish-invoice-compliance/invoice-rules")`: Swedish Invoice Compliance: Full Reference
$nx$::text WHERE id = 'horizontal/swedish-invoice-compliance' AND md5(body::text) = 'c1581985f598648229cebb566cba6a5c';
UPDATE agent_atom_registry SET body = $nx$# Swedish Invoice Compliance: Decision Trees

<!-- toc -->
**Contents**

- [1. Is this invoice valid?](#1-is-this-invoice-valid)
- [2. Can a simplified invoice be used?](#2-can-a-simplified-invoice-be-used)
- [3. Which reverse charge scenario?](#3-which-reverse-charge-scenario)
- [4. ROT or RUT invoice?](#4-rot-or-rut-invoice)
- [5. Credit note checklist](#5-credit-note-checklist)
- [6. Common error patterns](#6-common-error-patterns)

<!-- /toc -->

## 1. Is this invoice valid?

```
1. Has fakturadatum?                          → ML 17:24 p.1
2. Has unique löpnummer from a series?        → ML 17:24 p.2
3. Seller's momsreg.nr (SE+10+01)?            → ML 17:24 p.3
4. Buyer's momsreg.nr (if RC or intra-EU)?    → ML 17:24 p.4
5. Seller's full name+address?                → ML 17:24 p.5
6. Buyer's full name+address?                 → ML 17:24 p.6
7. Description: quantity+nature of goods/svc? → ML 17:24 p.7
8. Delivery/prepayment date (if ≠ inv. date)? → ML 17:24 p.8
9. Tax base per rate, unit price excl VAT?    → ML 17:24 p.9
10. VAT rate stated (25/12/6%)?               → ML 17:24 p.10
11. VAT amount (also in SEK)?                 → ML 17:24 p.11, 17:29
12. Special notations where required?
    - Self-billing   → "Självfakturering"             (p.12)
    - Exempt         → ML/Directive reference         (p.13)
    - Reverse charge → "Omvänd betalningsskyldighet"  (p.14)
    - New means of transport to EU → vehicle details  (p.15)
    - Margin scheme  → "Vinstmarginalbeskattning ..." (p.16-17)
```

Missing any of 1-11 = non-compliant. Missing 12 when applicable = non-compliant.
When the buyer is liable for the VAT, p.9-11 may be omitted if the invoice instead states the tax base with reference to the p.7 details (ML 17:25).
Prepayments and a conto payments must also be invoiced (ML 17:14).

## 2. Can a simplified invoice be used?

```
Total incl. VAT ≤ SEK 4,000?
  AND NOT intra-EU / distance sale / cross-border RC?
    → Yes: förenklad faktura per ML 17:26-28, SKVFS 2024:16
    → No:  full invoice required

Seller applies the small-business VAT exemption (ML 18 kap, ≤ SEK 120,000)?
    → Förenklad faktura at any amount (ML 17:26 p.4)
    → No VAT on the invoice (ML 18:41)
    → State that the supply is VAT-exempt under ML 18:4 (ML 17:28 p.6)
```

## 3. Which reverse charge scenario?

```
Domestic byggtjänster?
  → ML 16:13, seller Box 41, buyer Box 24/30/48, accounts 3231/2614/2647

EU services (B2B main rule)?
  → ML 16:9 + 6:33, buyer Box 21/30-32/48, accounts 4535/2614/2645

Intra-EU goods?
  → ML 10:42, buyer Box 20/30-32/48, accounts 4515/2614/2645

Electronics >100k SEK/invoice?
  → ML 16:16, same treatment as byggtjänster
```

## 4. ROT or RUT invoice?

```
1. Company has F-skatt?                         → Required
2. Invoice shows arbetskostnad separately?      → Required
3. Customer personnummer on invoice?            → Required
4. ROT: fastighetsbeteckning included?          → Required
5. Skattereduktion amount calculated correctly?
   ROT: 30% of labor incl. moms (50% for payments 12 May-31 Dec 2025)
   RUT: 50% of labor incl. moms
6. Combined max per person/year:
   Standard: ROT 50k + RUT 75k, combined cap 75k
   2024 H2 temporary: ROT 75k + RUT 75k, separate caps
7. Customer paying electronically?              → Required since 2020
8. AR split: 1511 (customer) + 1513 (SKV)       → Required
```

## 5. Credit note checklist

```
1. Own unique fakturanummer + fakturadatum?      → Required
2. Reference to original invoice number?         → Required (ML 17:22-23)
3. Negative amounts with VAT per original rate?  → Required
4. "Er tillgodo" instead of "Att betala"?        → Convention
5. Seller reduces utgående moms this period?     → Required
6. Buyer reduces ingående moms this period?      → Required
```

## 6. Common error patterns

High-frequency findings in NoNox invoice validation.

| Error | Consequence | Fix |
|---|---|---|
| Missing delivery date when ≠ invoice date | Buyer's VAT deduction at risk | Always populate if dates differ |
| Löpnummer gaps or duplicates | BFL 5:6 violation, audit red flag | Enforce sequential numbering in DB |
| No "Omvänd betalningsskyldighet" text on RC invoice | Buyer cannot self-assess VAT | Add text + buyer VAT ID, charge 0% VAT |
| Seller charges VAT when RC applies | Buyer CANNOT deduct the incorrectly charged VAT | Credit note required, then reissue without VAT |
| Kreditfaktura missing reference to original | Invalid credit note per ML 17:22 | Include original löpnummer |
| ROT invoice missing fastighetsbeteckning | SKV will deny claim | Require field when ROT flag is set |
| ROT/RUT not separating labor from materials | Deduction calculated on wrong base | Separate line items: arbetskostnad vs material |
| Foreign currency invoice without SEK VAT | Non-compliant per ML 17:29 | Always show VAT amount in SEK |
| VAT amount only, no tax base per rate | Incomplete per ML 17:24 p.9 | Show beskattningsunderlag per skattesats |
| Self-billing without "Självfakturering" text | Invoice invalid per ML 17:24 p.12 (conditions in 17:15) | Add notation |
$nx$::text WHERE id = 'horizontal/swedish-invoice-compliance/decision-trees' AND md5(body::text) = '029b7e523d695f41b81b27819cb13a03';
UPDATE agent_atom_registry SET body = $nx$# Depreciation Methods & Tax Rules

<!-- toc -->
**Contents**

- [Planenlig avskrivning (Book Depreciation)](#planenlig-avskrivning-book-depreciation)
- [Överavskrivning (Excess Tax Depreciation)](#överavskrivning-excess-tax-depreciation)
- [Skattemässig avskrivning (Tax Depreciation)](#skattemässig-avskrivning-tax-depreciation)

<!-- /toc -->

## Planenlig avskrivning (Book Depreciation)

ÅRL 4 kap. 4 § requires systematic depreciation of all fixed assets with limited useful life.

### Methods

**Linjär (straight-line):** `(anskaffningsvärde − restvärde) / nyttjandeperiod`. Most common.

**Degressiv (declining balance):** Fixed % of remaining book value. Higher charges early. Suitable for vehicles, tech.

**Produktionsberoende (units-of-production):** `(cost − residual) × (units produced / total expected)`. K2 additionally allows progressiv for machinery (never buildings).

### Useful Life

- **K3 (17.16):** Individual assessment per asset. Mandatory reassessment on indicators of change.
- **K2 (10.27):** Permits standardized **5-year useful life** for machinery, inventory, intangibles. Buildings may follow SKV standard rates (industrial 4-5%, offices 2-4%, residential 2%).
- **Goodwill/dev costs:** Default 5 years when life cannot be reliably determined (ÅRL 4 kap. 4 §).

### Residual Value

- **K3 (17.14):** Must estimate and reassess annually.
- **K2 (10.25):** Optional. Forbidden with 5-year rule or for buildings.

### Depreciation Start

- **K2 (10.23):** From year asset is *put into use* (tas i bruk). The second stycke *allows* (får) the same amount every year even if the asset was in use only part of the year: an option, not a requirement. NoNox pro-rates by the days in use instead.
- **K3 (17.18):** From when asset *can* be used (available for use). Buildings under K2 depreciate even before use.

### Fiscal Year Other Than 12 Months (förlängt or förkortat räkenskapsår)

- **K2 (10.23), BFN's kommentar:** "Omfattar räkenskapsåret annan tid än 12 månader behöver avskrivningen justeras utifrån räkenskapsårets längd." This holds whichever option above is chosen: a förlängt 15-month first year carries 15 months of depreciation for an asset held all of it, a förkortat 6-month year carries 6.
- **NoNox's formula** (every path: linear, opening balance, K3 components): `12-month amount × (days in use / days in the fiscal year) × (months in the fiscal year / 12)`. The last factor is exactly 1 for every 12-month year.
- **Example:** 12 000 kr over 60 months (2 400 kr per 12 months). Fiscal year 2025-06-01 to 2026-08-31 (15 months): held all year gives 3 000 kr; acquired 2025-09-01 gives 2 396 kr (about 12 months of use). Fiscal year 2025-07-01 to 2025-12-31 (6 months), held all year: 1 200 kr.

### Component Depreciation (Komponentavskrivning)

- **K3 (17.4-17.5):** MANDATORY. Decompose into components with materially different useful lives.
- **K2 (10.2):** FORBIDDEN.

Typical building components and lives:

| Component | Years |
|---|---|
| Stomme (structure) | 80-160 |
| Stammar (plumbing) | 40-60 |
| Tak (roof) | 30-50 |
| Fasad (facade) | 30-60 |
| Fönster (windows) | 25-40 |
| Hissar (elevators) | 25-40 |
| VVS/ventilation | 20-30 |
| Styr & övervakning | 10-20 |

When a component is replaced under K3 (17.21-17.22): derecognize old component's remaining book value, capitalize new component separately.

### BAS Expense Accounts (78xx)

- 7810: Avskrivningar immateriella tillgångar
- 7820: Avskrivningar byggnader/markanläggningar (7821 byggnader, 7824 markanläggningar)
- 7830: Avskrivningar maskiner/inventarier (BAS 2025: 7831-7835 specific types, 7835 = datorer; BAS 2026: only 7831 maskiner och andra tekniska anläggningar and 7832 inventarier, verktyg och installationer, 7833-7835 removed)
- 7836: Avskrivningar leasade tillgångar
- 7840: Avskrivningar förbättringsutgifter annans fastighet

---

## Överavskrivning (Excess Tax Depreciation)

When skattemässig avskrivning > planenlig avskrivning, the difference is an **obeskattad reserv** (untaxed reserve).

### BAS Accounts

**Balance sheet:** 2150 Ackumulerade överavskrivningar
- 2151: Immateriella tillgångar
- 2152: Byggnader
- 2153: Maskiner och inventarier

**Income statement (bokslutsdisposition):** 8850 Förändring av överavskrivningar
- 8851-8853: Matching sub-accounts

### Booking Pattern

- Increase överavskrivning: **Debit 8850 / Credit 2150**
- Decrease överavskrivning: **Debit 2150 / Credit 8850**

### Constraint

Book value must NEVER fall below tax value:
`skattemässigt restvärde = konto 12xx − (konto 12x9 + konto 2150)`

### K2 vs K3

- **K2:** Often eliminates need for överavskrivning entirely. 5-year rule (20%) matches kompletteringsregeln. Building rates can match SKV. No deferred tax permitted.
- **K3:** Strict separation required. Book depreciation must reflect economic consumption. Deferred tax required (ch. 29). In juridisk person, K3 29.37 requires obeskattade reserver at gross: the deferred tax on them ska inte särredovisas. Only in consolidated accounts are they split into equity (79.4%, K3 4.12) and uppskjuten skatteskuld (20.6% at current corporate tax rate).

---

## Skattemässig avskrivning (Tax Depreciation)

### Inventarier (IL 18 kap.)

One method for ALL inventory. No mixing.

#### Räkenskapsenlig avskrivning (IL 18 kap. 13-17 §§)

Requirements: ordnad bokföring + årsbokslut + tax depreciation = book depreciation.

**Huvudregeln (30% declining balance):**
- Deduct up to 30% of avskrivningsunderlag annually
- Underlag = book value at year start + acquisitions − sale proceeds for items owned at year start
- Minimum book value = 70% of underlag
- Rate adjusts proportionally for fiscal years ≠ 12 months

**Kompletteringsregeln (20% straight-line):**
- Full depreciation over exactly 5 years at 20%/year on original acquisition cost
- Requires tracking each asset's acquisition year and cost for prior 4 fiscal years
- Can switch between rules each year

**Practical:** Huvudregeln better years 1-2. Kompletteringsregeln superior from year 3 onward.

#### Restvärdeavskrivning (IL 18 kap. 13 § st. 3)

- Max **25% declining balance** on skattemässigt restvärde
- No book/tax match required
- Fallback method when räkenskapsenlig requirements cannot be met
- No supplementary rule: assets theoretically never fully depreciated

| Feature | Räkenskapsenlig | Restvärdeavskrivning |
|---|---|---|
| Legal basis | IL 18:13-17 | IL 18:13 st.3 |
| Max rate | 30% declining / 20% SL | 25% declining |
| Book = tax | Required | Not required |
| Full depr. | Yes (5yr komplettering) | No (asymptotic) |
| Ordnad bokföring | Required | Not required |

### Byggnader (IL 19 kap.)

Straight-line on acquisition cost. SKV standard rates (SKV A 2005:5):

| Building type | Rate |
|---|---|
| Industrial (industri) | 4% |
| Office/residential | 2% |
| Hotel/parking | 3% |
| Kiosk | 5% |

**Primäravdrag (since 2019):** Additional 2%/year for first 6 years on new construction of hyreshus.

**Mark (land):** Never depreciated.

**Missed year:** Cannot be recovered later.$nx$::text WHERE id = 'horizontal/swedish-asset-accounting/depreciation' AND md5(body::text) = '0c6c1556677b1b8e15d6b21a78ed0541';
UPDATE agent_atom_registry SET body = $nx$---
name: swedish-asset-accounting
description: >
  Swedish fixed asset accounting (anläggningsredovisning) reference. Covers planenlig avskrivning, överavskrivning (2150/8850),
  räkenskapsenlig (30%/20%) vs restvärdeavskrivning (25%), BAS 10xx-12xx/78xx mapping, inventarieregister per BFL,
  förbrukningsinventarier (half PBB), leasing K2/K3/IFRS 16, komponentavskrivning, avyttring/utrangering with VAT.
  Trigger on ANY Swedish avskrivning, anläggningstillgång, överavskrivning, inventarieregister, förbrukningsinventarie,
  BAS 10xx-12xx/78xx, leasing K2/K3, asset disposal, komponentavskrivning, or fixed-asset question.
  High-error-rate area; always use over training data.
---

# Swedish Asset Accounting (Anläggningsredovisning)

Developer compliance reference for Swedish fixed asset accounting. Core laws: ÅRL (1995:1554), IL (1999:1229), BFL (1999:1078). Frameworks: K2 (BFNAR 2016:10), K3 (BFNAR 2012:1), IFRS 16, RFR 2.

**Before answering any question, read the appropriate reference file:**

- For depreciation methods, överavskrivning, or tax depreciation rules: `cat references/depreciation.md`
- For BAS account mapping, anläggningsregister, or förbrukningsinventarier: `cat references/accounts-and-registry.md`
- For leasing treatment or disposal/scrapping: `cat references/leasing-and-disposal.md`

If the question spans multiple areas, read all relevant files.

## Quick Decision Tree

```
Is the asset below half prisbasbelopp (29,600 kr 2026) or useful life ≤ 3 years?
├─ YES → Expense immediately via 54xx (förbrukningsinventarie)
└─ NO → Capitalize to 10xx/11xx/12xx
         │
         Is it a building?
         ├─ YES → IL 19 kap rates (2-5% straight-line on cost)
         │        K2: no components, use SKV standard rates
         │        K3: mandatory component depreciation
         └─ NO → Machinery/inventory: IL 18 kap
                  ├─ Räkenskapsenlig: 30% declining or 20% straight-line (choose yearly)
                  └─ Restvärdeavskrivning: 25% declining (fallback)
                  │
                  Book ≠ Tax? → Bridge via 2150/8850 (överavskrivning)
```

## Critical K2 vs K3 Differences (Assets)

| Feature | K2 | K3 |
|---|---|---|
| Component depreciation | Forbidden | Mandatory |
| Useful life | 5-year default allowed | Individual assessment required |
| Residual value | Optional, forbidden with 5-year rule | Required, annual reassessment |
| Depreciation start | Year put into use | When available for use |
| Revaluation | Permitted for buildings/land | Permitted |
| Deferred tax | Forbidden | Required (ch. 29) |
| Leasing on BS | Never | Financial leases (but 20.29 exemption in juridisk person) |
| Development costs | Must expense | May capitalize |

## 2026 Regulatory Change

From fiscal years starting after 2025-12-31 (BFNAR 2025:2 amending K2; BFNAR 2025:3 amending K3):
- **Bostadsrättsföreningar and bostadsföreningar** may not use K2 regardless of size (K2 1.1A e) and apply K3, with its new chapter 38. This forces component depreciation.
- **Companies whose buildings generate ≥75% of net revenue**, or with a material uppskjuten skatteskuld, may not use K2 (1.1B), unless they exceed at most one of >3 employees, >1.5 MSEK balance sheet total, >3 MSEK net revenue (1.1C), or applied K2 the previous year and are not normally covered by 1.1B.
- Also excluded from K2: foreign filialer, aktierelaterade ersättningar, issued convertible or similar sammansatta finansiella instrument, kryptotillgångar (1.1A f-i).

## Prisbasbelopp Reference (Half PBB = förbrukningsinventarie threshold)

| Year | PBB | Threshold |
|---|---|---|
| 2024 | 57,300 | 28,650 |
| 2025 | 58,800 | 29,400 |
| 2026 | 59,200 | 29,600 |
| 2027 | 59,600 | 29,800 |

---

## Loadable references

The reference files named above are NOT included in this body. When a question genuinely needs that depth, load the specific one on demand with `nonox_load_skill`, and only then:

- `references/accounts-and-registry.md` → `nonox_load_skill("horizontal/swedish-asset-accounting/accounts-and-registry")`: BAS Account Mapping & Anläggningsregister
- `references/depreciation.md` → `nonox_load_skill("horizontal/swedish-asset-accounting/depreciation")`: Depreciation Methods & Tax Rules
- `references/leasing-and-disposal.md` → `nonox_load_skill("horizontal/swedish-asset-accounting/leasing-and-disposal")`: Leasing Treatment & Asset Disposal
$nx$::text WHERE id = 'horizontal/swedish-asset-accounting' AND md5(body::text) = '40969ad76d53026b33960d2607409f34';
UPDATE agent_atom_registry SET body = $nx$---
name: swedish-sru-filing
description: >
  Swedish SRU file generation for Skatteverket digital tax filing (INK2, INK2R, INK2S declarations for aktiebolag).
  Covers the two-file submission structure (INFO.SRU + BLANKETTER.SRU), all SRU field codes for INK2/INK2R/INK2S,
  BAS-to-SRU account mappings for räkenskapsschema, ISO 8859-1 encoding rules, amount formatting (hela kronor,
  no öre), 12-digit org number formatting, blankett type period suffixes (P1-P4), #BLANKETT/#BLANKETTSLUT
  delimiters, #UPPGIFT record format, validation error patterns, and rounding/truncation rules per SFL 22:1.
  Trigger on ANY question about SRU files, SRU-koder, fältkoder, filöverföring till Skatteverket, INK2S/INK2R
  generation, BAS-to-SRU mapping, "skapa SRU", "generera deklarationsfil", "digital inlämning INK2",
  BLANKETTER.SRU, INFO.SRU, SKV269, or any code that produces SRU output. Also trigger when debugging
  Skatteverket validation errors on uploaded SRU files. Always use this skill over training data for SRU topics.
---

# Swedish SRU File Generation

SRU files are what Skatteverket's filöverföringstjänst accepts. The canonical source is Skatteverket's "Teknisk information om filöverföring" page (replaced brochure SKV 269 from Jan 1 2024).

**Before writing any SRU generation code**, read both reference files. Almost every failure is a wrong field code, a wrong sign, or the wrong text encoding.

## How to use this skill

| File | When to read |
|---|---|
| `references/file-format.md` | The file itself: post-by-post structure of both files, period suffixes, ISO 8859-1 encoding, amount and org number formatting, the sign convention, zero-value handling, a worked example for a calendar-year AB, validation errors, data types, spec links |
| `references/sru-codes.md` | Deciding what goes in each `#UPPGIFT`: the full field code tables for INK2, INK2R and INK2S with their printed signs, and the BAS-to-SRU account mapping for the räkenskapsschema |

## Architecture: two files, always

Every SRU submission consists of exactly two files:

| File | Content | Max size |
|---|---|---|
| `INFO.SRU` | Submitter metadata (who is filing) | N/A |
| `BLANKETTER.SRU` | All blankett blocks with tax data | 5 MB |

File names are case-insensitive but must not be renamed (browsers appending `(1)` cause rejection).

An aktiebolag filing INK2 needs **three** blankett blocks inside BLANKETTER.SRU: `INK2`, `INK2R` and `INK2S`, each with its own `#IDENTITET` line, all terminated by a single `#FIL_SLUT`.

## Generating a file

1. **Fix the period.** The blankett type is `<FORM>-<inkomstår><P1-P4>`, where the income year is the calendar year the räkenskapsår *ends* and the suffix encodes the ending month. Calendar-year companies are `P4`.
2. **Write INFO.SRU** with the posts in their prescribed order; mandatory are `#PRODUKT`, `#FILNAMN`, `#ORGNR`, `#NAMN`, `#POSTNR`, `#POSTORT`.
3. **Map the trial balance to INK2R** via the BAS-to-SRU tables, then compute INK2S by hand, then carry 4.15/4.16 (7670/7770) to INK2 1.1/1.2 (7104/7114).
4. **Convert every amount** to whole kronor, truncating öre, and to the form's printed sign: not the trial balance's sign. Omit any field whose value is zero.
5. **Write both files as ISO 8859-1**, never UTF-8, and upload them under their exact names.

Field-by-field detail for each step is in the two reference files.

## Never guess these

| Situation | Why | What to do |
|---|---|---|
| A field code for a row | Codes are published per period package, and a code invalid for the blankett type rejects the whole block | Look it up in `sru-codes.md`; never infer one from a neighbouring code |
| The sign of an amount | SIE and most ledgers store credit balances as negative: the opposite of what the form wants | Report the printed sign as positive; see `sru-codes.md` §8 |
| Any single BAS account in 5000-6999 | They ALL aggregate into one code, **7513**; per-account codes are the most common mapping error | Sum the range, write one `#UPPGIFT 7513` |
| An INK2S value | INK2S codes are NOT auto-derived from BAS accounts: they are tax adjustments requiring manual calculation | Take them from the tax computation, not the ledger. The result lands in 7670/7770 (4.15/4.16, carried to INK2 7104/7114); 8020/8021 are 4.17/4.18, the accumulated värdeminskningsavdrag on buildings and land improvements, never the result fields |
| The text encoding | UTF-8 silently corrupts å, ä, ö and is the commonest cause of validation failure | Write ISO 8859-1 explicitly; see `file-format.md` §3 |
| Whether a zero belongs in the file | A `#UPPGIFT` for a zero value causes warnings and sometimes errors | Omit the line entirely |

## Related skills

| Question | Skill |
|---|---|
| Getting the trial balance out of the accounting system | `swedish-sie-import-export` |
| INK2 form logic, skattemässiga justeringar, N9 | `swedish-financial-reporting` |
| Bokslut, closing entries and the result that feeds 4.1 | `swedish-year-end-closing` |
| Periodiseringsfond, koncernbidrag, schablonintäkt | `swedish-tax-planning` |
| Överavskrivningar and värdeminskningsavdrag behind 4.9 | `swedish-asset-accounting` |


---

## Loadable references

The reference files named above are NOT included in this body. When a question genuinely needs that depth, load the specific one on demand with `nonox_load_skill`, and only then:

- `references/file-format.md` → `nonox_load_skill("horizontal/swedish-sru-filing/file-format")`: SRU File Format: Structure, Encoding and a Worked Example
- `references/sru-codes.md` → `nonox_load_skill("horizontal/swedish-sru-filing/sru-codes")`: SRU Code Tables and BAS-to-SRU Mapping
$nx$::text WHERE id = 'horizontal/swedish-sru-filing' AND md5(body::text) = '9f470eb81c088344cdc8a38e386f2d27';
UPDATE agent_atom_registry SET body = $nx$---
id: vertical/e-handel
tier: vertical
title: "E-handel & näthandel (SNI 47.91 / 47.99)"
description: >
  Svensk e-handelsbokföring (SNI 47.91, 47.99) med OSS/IOSS, plattformsclearing Stripe/Klarna/Adyen/PayPal/Shopify Payments, dropshipping-kedjetransaktioner, marketplace deemed supplier enligt 5 kap. 5-6 §§ ML 2023:200 och DAC7-rapportering. Trigga vid frågor om payouts, OSS-deklaration, IOSS-import ≤ 150 EUR, distansförsäljning till EU-konsumenter, reverse charge på Klaviyo/Meta/Google Ireland-fakturor, dropshipping från Kina via Shopify, försäljning via Amazon/eBay/Etsy/CDON/Fyndiq, presentkort/vouchers, ångerrätt, Lager- och E-handelsavtalet, payout-rekonciliering brutto/netto, FX-differens, eller kontoplanmappning för 1580/1581/2670/3106/4515/4535/4545/6040/6050. Distinkta arbetsmönster: brutto/netto-rekonciliering, OSS-tröskelövervakning (99 680 SEK/kalenderår), reverse charge på SaaS/ads, FX-redovisning per provider, periodisering av marketplace-provisioner.
sni_prefixes: ["47.91", "47.99"]
trigger_signals:
  text_patterns:
    - "Stripe payout"
    - "Klarna settlement"
    - "Shopify Payments"
    - "Adyen settlement"
    - "PayPal payout"
    - "OSS-deklaration"
    - "omvänd betalningsskyldighet"
    - "distansförsäljning"
    - "Amazon FBA"
    - "IOSS"
    - "dropshipping"
    - "marketplace"
  bas_account_signals:
    - "1686"
    - "1580"
    - "1581"
    - "1980"
    - "2421"
    - "2614"
    - "2615"
    - "2645"
    - "2670"
    - "3106"
    - "3108"
    - "4515"
    - "4535"
    - "4545"
    - "5440"
    - "5710"
    - "6040"
    - "6050"
estimated_tokens: 11000
version: 1
---

# E-handel (SNI 47.91 / 47.99)

## 1. När denna skill ska laddas

Ladda denna skill när huvudboken visar minst två av: (a) konton 1686 (eller legacy 1580/1581)/2670/3106/4535/6040/6050, (b) leverantörsfakturor från Stripe/Klarna/Adyen/PayPal/Shopify/Klaviyo/Meta/Google Ireland/Amazon Services, (c) OSS-deklaration i agendan, (d) klientens SNI börjar på 47.91 eller 47.99, eller (e) order-/payout-flöden från Shopify, Centra, WooCommerce, Magento eller marketplace-feed. Ladda EJ för ren fysisk butik (SNI 47.1x-47.7x utan distansförsäljning): använd då `detaljhandel`-skillen. För hybrid (butik + e-handel) ladda båda.

## 2. Typiska arbetsmönster

**Faktureringskadens.** Order-driven: en intäktsrad per order vid leveransdatum (BFNAR 2013:2 5 kap., leveransprincipen, ej orderdatum eller betalningsdatum). Vid förskottsbetalning bokförs mottaget belopp på **2420 Förskott från kunder** tills leveransen sker. Vid Klarna Pay Later/Slice it är fordran kvar på **1580/1513** tills Klarna godkänner och betalar ut. Plattformspayouts grupperas typiskt: Stripe dagligen (T+2 SEK, T+7 EUR/USD), Klarna 1-2 gånger/vecka (varierar per avtal), Shopify Payments dagligen, Adyen veckovis, PayPal manuellt eller veckovis, Amazon var 14:e dag (eller efter reserve).

**Kostnadsrytm.** Plattformsavgifter dagligen (per transaktion, debiteras netto från payout), CPC-marknadsföring dagligen (Google/Meta/TikTok faktureras månadsvis i efterhand mot tröskel), fulfilment och utgående frakt per order, SaaS-prenumerationer månadsvis i förskott (Shopify, Klaviyo, Gorgias, Sendcloud, Centra). **Reverse charge på i princip all EU-SaaS och ads**: Klaviyo (IE), Meta Ireland, Google Ireland, Stripe Technology Europe (IE) för Billing, Radar och Tax (inte kortavgiften, se 5.2), Shopify International (IE) levererar B2B-tjänster enligt huvudregeln 6 kap. 33 § ML 2023:200; kunden förvärvsbeskattar i Sverige (2614+2645, nettoeffekt 0 vid full avdragsrätt).

**Rekonciliering.** Tre matchningssteg behövs och måste byggas in i avstämningsroutinen: (1) order ledger (Shopify/Centra) ↔ payment provider gross (Stripe/Klarna), (2) provider gross minus avgifter ↔ payout till bank, (3) FX-differens mellan order-kursen och payout-kursen bokas på **3960/7960** vid settlement. Aggregerade dagsbokningar (1 verifikation/dag) tillåtna enligt BFNAR 2013:2 3 kap. 4 § om underlag bevaras digitalt; **kombinerade verifikationer för flera dagar är otillåtna**.

**Lön och kollektivavtal.** Lager- och E-handelsavtalet mellan **Svensk Handel** och **Handelsanställdas förbund**, avtalsperiod **2025-04-01 till 2027-03-31** (tecknat 2025-04-04). Arbetstid kan förläggas må-sö 05-24, begränsningsperiod max 13 veckor, mertidsersättning för deltidsanställda (nyhet 2025), arbetstidsförkortning vid tidiga/sena/helger-pass. Detta är ett *annat* avtal än Detaljhandelsavtalet: e-handelslager som drivs som självständig enhet (även hos hybridföretag) ska ligga under Lager- och E-handelsavtalet.

## 3. BAS 2025: konton denna vertikal lutar sig tungt mot

Tabellen avser BAS 2025 v.1.0 (bas.se/kontoplaner/bas-2025). **Genomgående namnändring 2025: "omvänd skattskyldighet" → "omvänd betalningsskyldighet"** på 2614/2624/2634/2647 och 442x-konton.

| Konto | Officiellt namn (BAS 2025) | E-handel-kontext |
|---|---|---|
| 1686 | Fordringar för kontokort och kuponger | **Clearingkonto Stripe/Klarna/Adyen/PayPal/Shopify Payments**: ej 1684. BAS 2026 flyttade kontot från 1580 till 1686 (1580 finns inte i BAS 2026); en huvudbok som fortfarande bokar på 1580/1581-1589 ska mappas om till 1686. Dela per provider med objekt/dimension eller företagsegna underkonton. Saldo = orderintäkt mottagen av provider men ej utbetald till bank. |
| 1513 | Kundfordringar, delad faktura | Klarna Pay Later/Slice it innan settlement, B2B-avbetalningsplaner. |
| 1930 | Företagskonto / checkkonto | Mottagarkonto för payout efter clearing från 1686. |
| 1980 | Valutakonton | EUR/USD-konton för Stripe/PayPal-payouts som ligger kvar i FX innan växling: värderas till balansdagens kurs på balansdagen (ÅRL 4 kap. 13 §), kursdifferensen till 8331/8336. Värdering vid varje månadsslut är ett val, inget krav. |
| 2420 | Förskott från kunder | Betald order ej levererad: får ej intäktsföras (BFNAR 2013:2 leveransprincipen). |
| 2421 | Ej inlösta presentkort | Skuld för MPV (flerfunktionsvoucher) tills inlösen eller civilrättslig preskription. SPV (enfunktionsvoucher) bokförs som intäkt + moms redan vid försäljning av kortet. |
| 2614 | Utgående moms, omvänd betalningsskyldighet, 25 % | EU-tjänster från Meta/Google/Klaviyo/Shopify (reverse charge) + EU-varuförvärv 4515, **ej** OSS-distansförsäljning. |
| 2615 | Utgående moms import av varor, 25 % | Importmoms vid tullklarering från tredjeland: motbokas mot 2645. |
| 2645 | Beräknad ingående moms på förvärv från utlandet | Motkonto till 2614/2615: nettoeffekt 0 vid full avdragsrätt. |
| 2647 | Ingående moms, omvänd betalningsskyldighet varor och tjänster i Sverige | **Endast** inhemsk omvänd moms (bygg, mobiltelefoner ≥ 100 tkr), sällsynt i ren e-handel. |
| 2650 | Redovisningskonto för moms | Nollställs vid momsdeklaration. |
| 2670 | Utgående moms på försäljning inom EU, OSS | **Kritiskt**: avstämningskonto för OSS-deklarerad moms. Bygg underkonton per destinationsland och momssats för OSS-rapportgenerering. Tillkom i BAS 2024. |
| 3001 / 3002 / 3003 | Försäljning inom Sverige 25/12/6 % | Standard B2C i Sverige; 3003 för e-böcker/digital prenumeration (sänkt 6 % sedan 2019). |
| 3105 | Försäljning varor till land utanför EU | **Export**: UK efter Brexit, USA, Norge, Schweiz. Momsfritt, kräver exportbevis (tulldeklaration eller leveransbevis). |
| 3106 | Försäljning varor till annat EU-land, momspliktig | **OSS-försäljningskontot**: destinationslandets moms redovisas via 2670. |
| 3108 | Försäljning varor till annat EU-land, momsfri | **B2B intracommunity supply**: kräver giltigt VAT-nr i VIES och periodisk sammanställning enligt 35 kap. SFL (materiellt villkor sedan 2020-01-01, 10 kap. 43 § ML). |
| 3305 / 3308 | Försäljning tjänster utanför EU / inom EU | Digital tjänst/SaaS-export; B2C digitala tjänster går via OSS, B2B reverse charge hos kunden. |
| 3520 / 3521 / 3522 | Fakturerade frakter (SE / EU / export) | Kunddebiterad frakt: följer huvudvarans momssats och destinationsregler. |
| 3740 | Öres- och kronutjämning | Avrundningsdifferenser Shopify/Centra → bokföring. |
| 3960 / 7960 | Valutakursvinster/-förluster på fordringar och skulder av rörelsekaraktär | FX-effekt vid Stripe/PayPal-payout-växling. |
| 4515-4518 | Inköp av varor från annat EU-land 25/12/6 %/momsfri | EU-grossistinköp till lager: triggar 2614+2645. |
| 4531 | Inköp av tjänster från ett land utanför EU, 25 % | Reverse charge på US-SaaS (AWS, Cloudflare, Shopify US-fakturering): triggar 2614+2645. |
| 4535 | Inköp av tjänster från annat EU-land, 25 % | **Vanligaste reverse charge-kontot för e-handel**: Klaviyo (IE), Stripe (IE) för Billing, Radar och Tax (inte kortavgiften), Meta Ireland, Google Ireland, Shopify International (IE). |
| 4545 | Import av varor, 25 % | Underlag för importmoms vid tullklarering: triggar 2615+2645. |
| 5440 | Förbrukningsemballage | Kartonger, fyllmaterial, tejp, polypåsar, fraktsedeletiketter. |
| 5710 | Frakter, transporter och försäkringar vid varudistribution | PostNord, DHL, Bring, Instabox, Budbee, Schenker: utgående frakt till slutkund. |
| 5720 | Tull- och speditionskostnader | Tullavgifter och DHL/UPS clearance fees, **ej** själva importmomsen. |
| 5970 | Film-, radio-, TV- och Internetreklam | Google/Meta/TikTok/YouTube ads: konceptuellt rätt (5910 också vanlig praxis). |
| 5980 | PR, institutionell reklam och sponsring | Influencer marketing-arvoden. |
| 6040 | Kontokortsavgifter | **Stripe/Adyen/Klarna/PayPal transaktionsavgifter**: konceptuellt korrekt (många bokföringsbyråer använder felaktigt 6570). |
| 6050 | Försäljningsprovisioner | **Marketplace-provisioner**: Amazon referral fees, CDON/Fyndiq, eBay final value, Etsy listing fees. |
| 6062 | Inkasso och KFM-avgifter | Klarna/Qliro-kreditfees, inkasso på obetalda fakturor. |

**Avgörande korrigeringar mot vanliga felmappningar i andra skill-bibliotek:** 1684 är *inte* clearingkontot (det är "fordringar hos leverantörer"): använd **1686** (1580 i BAS 2025 och äldre). 2614/2624/2634 är reverse charge, inte OSS: OSS går på **2670 + 3106**. 3108 är EU-B2B *momsfritt*, inte export: export är **3105**. Kontona 4056 och 7920 finns inte i BAS 2025; korrekt är **4535** respektive **6040**. 561x-serien är personbilskostnader, inte logistik: logistik är **57x-serien**.

## 4. Regulatorisk hårddel (högst informationstäthet)

### 4.1 Momsregler unika för e-handel

**OSS: unionsintern distansförsäljning av varor (B2C).** Definition i 2 kap. 7 § ML 2023:200. Leveransort = destinationsland enligt 6 kap. 7 § ML. **Tröskelvärde 99 680 SEK / 10 000 EUR** per **kalenderår** (ej rullande 12 mån) i 6 kap. 62 § ML: gäller endast säljare etablerad enbart i Sverige och avser sammanlagd unionsintern distansförsäljning av varor **plus** TBE-tjänster till alla EU-länder. Tröskeln måste vara underskriden både innevarande och närmast föregående kalenderår. Vid överskridande från och med den transaktion som överskrider: antingen lokal momsregistrering i varje destinationsstat eller unionsordningen (OSS) i 22 kap. ML. Frivillig OSS under tröskeln är möjlig (bindande minst två kalenderår). Ikraftträdande för den EU-gemensamma tröskeln: 2021-07-01 (genom prop. 2019/20:122); överförd till nuvarande paragrafnumrering 2023-07-01.

**IOSS: importordningen.** Definition i 2 kap. 8 § ML. Leveransort i 6 kap. 11 § ML (Sverige om transporten avslutas här och momsen redovisas via IOSS). 22 kap. ML reglerar själva ordningen. Gäller försändelser med **verkligt värde ≤ 150 EUR** (≈ 1 700 SEK enligt Tullverkets TFS 2022:5) exkl. punktskattepliktiga varor. Vid IOSS blir själva importen momsbefriad (10 kap. 65 § ML, art. 143.1 ca direktivet) och säljaren tar ut destinationslandets moms vid kassan. **22 EUR-import-frigränsen avskaffades 2021-07-01.** EU-grund: rådets direktiv (EU) 2017/2455 och 2019/1995. Saknas IOSS-nummer tas importmomsen ut av Tullverket vid gränsen från mottagaren/transportören.

**Marketplace deemed supplier.** Två fall i ML 2023:200: **5 kap. 5 §**: plattform anses ha köpt och sålt vid distansförsäljning av importerade varor ≤ 150 EUR via elektroniskt gränssnitt; **5 kap. 6 §**: plattform anses ha köpt och sålt vid leverans inom EU från icke-EU-etablerad säljare till EU-konsument (oavsett om transporten är gränsöverskridande eller inom samma EU-land). Transportallokering i 6 kap. 17 § ML. Beskattningsgrundande händelse = när betalningen godkänns (7 kap. ML, art. 66a direktivet). Bakomliggande säljarens leverans till plattformen är undantagen (10 kap. ML, art. 136a). **Skatteverkets ställningstagande dnr 8-1293055 (2021-10-29, uppdaterat 2023-06-26)**: deemed supplier-reglerna omfattar inte förmedling i eget namn (då gäller 5 kap. 4 § ML); varorna måste fysiskt befinna sig inom EU när betalningen godkänns för 5 kap. 6 §; vid flerstegsförsäljning av importerade varor ≤ 150 EUR hänförs transporten till sista ledet. Se även **HFD mål nr 5815-22 (2023-02-24)** för kriterier kring "förmedling i eget namn".

**Dropshipping och kedjetransaktioner.** 6 kap. 14-17 §§ ML 2023:200 (motsvarar tidigare GML 5 kap. 2 e §). Huvudregel i 6 kap. 15 §: transporten hänförs till leveransen *till* mellanhanden. Undantag: om mellanhanden meddelat säljaren sitt VAT-nr **i avgångslandet** hänförs transporten till leveransen *från* mellanhanden. Detta är "Quick Fixes"-regeln (direktiv (EU) 2018/1910, art. 36a), ikraft i Sverige **2020-01-01** genom prop. 2018/19:160. Förenklingsregeln för trepartshandel kräver att alla tre parter är momsregistrerade i var sitt EU-land (10 kap. ML, art. 141 direktivet). Vid dropshipping från tredjeland direkt till EU-konsument med plattform i kedjan: se dnr 8-1293055: transporten hänförs till sista ledet.

**Returer och kreditfakturor (cross-border).** 8 kap. 14 § ML 2023:200 (prisnedsättning efter tillhandahållande minskar beskattningsunderlaget). 8 kap. 15 § ML (återtagande av vara vid avbetalningsköp). 17 kap. ML (kreditnotans formkrav). Vid OSS-försäljning korrigeras OSS-deklarationen genom justering i en senare period med hänvisning till ursprunglig deklaration enligt 22 kap. ML och kommissionens genomförandeförordning (EU) 2020/194. EU-grund: art. 90.1 direktivet 2006/112/EG.

**Vouchers: enfunktion vs flerfunktion.** 2 kap. 26-27 §§ ML (definitioner). 5 kap. 40-44 §§ ML (beskattningsbara transaktioner): kontrollera konsoliderad version efter SFS 2024:942-renumreringen från 2025-01-01. **SPV (enfunktion)**: beskattningsland och momssats kända vid utställandet → moms vid varje överlåtelse. **MPV (flerfunktion)**: moms först vid inlösen. Distributionstjänster för MPV är separat momspliktiga. EU-grund: rådets direktiv (EU) 2016/1065 (voucher-direktivet), implementerat i Sverige **2019-01-01**. Skatteverkets vägledning: **dnr 202 488720-18/111 (2018-11-26)** och **dnr 202 508158-18/111 (2018-12-06)**: fortsatt giltiga med paragrafnyckel till ML 2023:200.

**B2B-identifiering via VIES.** 10 kap. 42-43 §§ ML 2023:200: momsfri unionsintern leverans kräver (1) köpare beskattningsbar/juridisk person med momsregistrering i annat EU-land, (2) **giltigt VAT-nr verifierat i VIES**, (3) korrekt periodisk sammanställning enligt 35 kap. SFL. Dessa är **materiella** villkor sedan 2020-01-01 (Quick Fixes, direktiv (EU) 2018/1910), ej längre enbart formella. Saknas giltigt VAT-nr → svensk moms ska tas ut.

### 4.2 Bokföringsregler unika för e-handel

**Tidpunkt för intäktsredovisning.** BFNAR 2013:2 (om bokföring) 5 kap.: leveransprincipen styr; det är inte orderdatum eller betalningsdatum. För K2-företag preciserat i BFNAR 2016:10 3 kap. 4-7 §§ (rätten till ersättning övergår vid leverans/utförande). Vid förskott (betald order, ej levererad): **2420 Förskott från kunder**, ingen intäkt och ingen utgående moms vid mottagandet (moms uppkommer först vid leverans, undantag: enfunktionsvoucher beskattas vid utställandet).

**Kassaregister-undantaget.** Lag (2007:592) **upphävdes 2012-01-01** av SFS 2011:1244: gällande regler i **39 kap. skatteförfarandelagen (2011:1244)**. **39 kap. 5 § SFL undantar ren e-handel** (distansavtal enligt 2005:59). Hybridfall: självständiga verksamheter bedöms var för sig: om fysisk butik tar emot kontant/kort/Swish över 4 prisbasbelopp/år krävs kassaregister för butiksdelen, men e-handelsdelen är undantagen. Click-and-collect där betalning sker online räknas som distansavtal; betalning vid hämtning i butik räknas som fysisk handel.

**Periodisering av plattformsavgifter.** Procentbaserade avgifter (Stripe 1,4 % + 1,80 kr för EEA-kort etc.) periodiseras till samma period som transaktionen genererades, även om de debiteras netto i nästa payout. Månatliga SaaS-avgifter och fasta plattformsavgifter periodiseras månadsvis (interimsskuld eller -fordran om faktureringsperiod ej följer kalendermånad).

**Lagerredovisning vid dropshipping.** Säljaren äger aldrig lagret → ingen lagervärdering enligt BFNAR 2016:10 (K2) eller BFNAR 2012:1 (K3). Vid hybridmodell (eget lager + dropship-sortiment) ska dropship-sortimentet inte ingå i lagervärdet vid bokslut.

**Plattformsclearing: brutto vs netto.** Bokföringsmässigt och momsmässigt **brutto-princip krävs**: full försäljning på 3001/3106 etc., utgående moms separat, plattformsavgift som separat kostnad på 6040 eller 6050. Detta är inte förhandlingsbart: Skatteverket kräver bruttoredovisning för moms (1 kap. ML; jfr även BFL 5 kap. 6 § om netto-bokning bara där intäkt och kostnad har klart samband med samma transaktion och nettot är obetydligt). Stripe-avgifter har inte momsmässigt samband med varuförsäljningen.

### 4.3 Sektorlagar

**Distansavtalslagen: lag (2005:59) om distansavtal och avtal utanför affärslokaler.** Ångerrätt 14 dagar (**2 kap. 10 §**), fristens början (2 kap. 12 §), förlängd frist upp till 12 mån vid informationsbrist (2 kap. 2 §), undantag från ångerrätt (2 kap. 11 §: specialtillverkade, livsmedel, lösnummer, plomberade hygienartiklar, evenemangsbiljetter, digitalt innehåll efter levererad fullgörelse). Återbetalning inom 14 dagar (2 kap. 14 §). Värdeminskningsavdrag (2 kap. 15 §). Online-marknadsplatser har särskilda informationskrav i 2 kap. 2 a § (näringsidkare vs privatperson, rankningskriterier). **SFS 2026:246** inför 19 juni 2026 krav på "ångerknapp" i onlinegränssnitt.

**Konsumentköplagen (2022:260).** Ikraft 2022-05-01, ersätter KKL 1990:932. Genomför direktiv (EU) 2019/771 och 2019/770. Reklamationstid/näringsidkaransvar **3 år från avlämnandet** (4 kap. 14 §). **Omvänd bevisbörda 2 år** (4 kap. 17 §): fel som visar sig inom 2 år presumeras ha funnits vid avlämnandet (höjt från 6 månader). Uppdateringsskyldighet på varor med digitala delar (4 kap. 4 §). 9 kap. reglerar digitalt innehåll/digitala tjänster, inkl. avtal där betalningen utgörs av personuppgifter (9 kap. 7 §).

**E-handelslagen: lag (2002:562) om elektronisk handel.** Informationskrav om tjänsteleverantören i 8-9 §§ (namn, org.nr, gatuadress, e-post, momsregnr, ev. registrering). Beställningskrav i 10-11 §§ (tekniska steg, möjlighet att upptäcka och rätta inmatningsfel, språk, sparbar varaktig form av villkor). Bekräftelse utan dröjsmål (12 §). Påföljd via marknadsföringslagen (15 §).

**GDPR (EU) 2016/679** + kompletterande lag (2018:218). Rättslig grund för kundregister: avtalsuppfyllelse (köp): art. 6.1 b; berättigat intresse (befintliga kunder, marknadsföring): art. 6.1 f; samtycke (nyhetsbrev till nya kontakter, cookies utanför funktionella): art. 6.1 a. Lagringsbegränsning art. 5.1 e: kundregister får inte sparas längre än nödvändigt; **bokföringslagens 7-årskrav på räkenskapsinformation (BFL 7 kap. 2 §) är specialregel** och tar över för fakturor/orderdata. Biträdesavtal (art. 28) med Shopify, Klaviyo, Stripe, fraktbolag, ESP. Cookies regleras via LEK (2022:482).

**Marknadsföringslagen (2008:486).** 5 § (god marknadsföringssed), 7 § (aggressiv), 8 § (transaktionstest), 10 § (vilseledande), 12 § (köperbjudande). Omnibus-ändringar **ikraft 2022-09-01** (ej 2023-01-01, vanligt felaktigt datum): **12 c §** transparenskrav vid konsumentrecensioner; svarta listan p. 23a-23c (förbud mot falska/manipulerade recensioner, oavslöjade betalda placeringar). **Prisinformationslagen (2004:347) 7 a §**, 30-dagars-regeln: vid prissänkning ska lägsta pris under senaste 30 dagarna anges. Sanktionsavgift upp till **4 % av årsomsättningen** för flagranta överträdelser (Omnibus).

**Penningtvättslagen (2017:630).** **Ren varuförsäljning omfattas normalt INTE**: tröskeln 15 000 EUR för varuförsäljning togs bort genom SFS 2019:608/774. Plattform som tillhandahåller betaltjänster, escrow, peer-to-peer-överföringar eller e-pengar omfattas dock som verksamhetsutövare (1 kap. 2 § p 8/9). Konstförmedling ≥ 10 000 EUR omfattas alltid. Krypto-tillgångar omfattas.

**Produktsäkerhet.** **GPSR: förordning (EU) 2023/988** tillämpas **från 2024-12-13** och är direkt tillämplig; ersätter direktiv 2001/95/EG. Lag (2004:451) gäller fortsatt för tjänster och för varor som släpptes ut på marknaden före 2024-12-13. För e-handel: krav på spårbarhet av säljare (artikel 9), informationskrav vid distansförsäljning (artikel 19), återkallelse­procedurer.

### 4.4 EU-regler (utöver moms-paketet)

**DAC7: direktiv (EU) 2021/514.** Svensk transponering: **lag (2022:1681)** om plattformsoperatörers inhämtande av vissa uppgifter (POL) + **lag (2022:1682)** om automatiskt utbyte + förordningar 2022:1692 och 2022:1693 + **22 c kap. skatteförfarandelagen**. Ikraft 2023-01-01; första rapportering **2024-01-31** för år 2023. Omfattar plattformar som förmedlar uthyrning av fast egendom, personliga tjänster, försäljning av varor, uthyrning av transportmedel. Säljarundantag för varor: **färre än 30 transaktioner OCH högst 2 000 EUR** per kalenderår (båda måste vara uppfyllda). Plattformsavgift **2 500-12 500 kr** per utebliven/felaktig kontrolluppgift. Dokumentationsbevarande 7 år (POL 6 kap. 14 §).

**Geoblocking: förordning (EU) 2018/302** + kompletterande lag (2019:59).

**P2B: förordning (EU) 2019/1150.** Krav på online-marknadsplatser gentemot säljare: tydliga villkor (art. 3), 15 dagars notice vid ändring, 30 dagars varsel vid suspension (art. 4), rankningstransparens (art. 5), internt klagomålssystem (art. 11).

**DSA: förordning (EU) 2022/2065.** Tillämpas fullt ut **från 2024-02-17**. Marknadsplatser som möjliggör B2C-avtal har särskilda krav: KYBC (art. 30, spårbarhet av säljare), transparens om reklam, mekanismer för rapportering av olagligt innehåll/produkter. Sanktion upp till 6 % av global årsomsättning. Tillsyn: PTS (samordnare), Mediemyndigheten, Konsumentverket.

**Omnibus-direktivet (EU) 2019/2161.** Genomfört genom prop. 2021/22:174: ikraft **2022-09-01** (vissa delar 2022-05-28 via svarta listan).

### 4.5 Skatteverket-ställningstaganden och HFD (2020-2025)

| Typ | Dnr / Mål nr | Datum | Ämne |
|---|---|---|---|
| SKV ställningstagande | **8-1293055** | 2021-10-29 (uppd. 2023-06-26) | Plattformsförsäljning / deemed supplier 5 kap. 5-6 §§ ML: transportallokering vid flerstegsförsäljning av importerade varor ≤ 150 EUR |
| SKV ställningstagande | **8-2059749** | 2022-12-19 | Elektroniska tjänster via marknadsplatser: presumtion om förmedlare som säljare (art. 9a genomförandeförordning 282/2011) |
| SKV ställningstagande | **8-5507** | 2020-01-13 | Betaltjänster och undantaget från skatteplikt: momsfri endast vid rättsliga/ekonomiska förändringar mellan betalare och mottagare; rena tekniska/administrativa tjänster är momspliktiga (avgör avdragsrätt på Stripe/Klarna/Adyen-avgifter) |
| SKV ställningstagande | **8-314934** | 2020-09-25 | Förmedling av tjänster i eget vs annans namn |
| SKV ställningstagande | **8-498120** | 2020-09-25 | Förmedling av varor i annans namn |
| SKV ställningstagande | **202 488720-18/111** | 2018-11-26 | Vouchers (SPV/MPV): fortsatt giltigt under ML 2023:200 |
| SKV ställningstagande | **202 508158-18/111** | 2018-12-06 | Fakturering och redovisning av vouchers |
| SKV ställningstagande | **8-155570-2025** | 2025-05-02 | Betalningsskyldig för importmoms: deklaranten i tulldeklarationen redovisar i sin momsdeklaration (gemensamt SKV/Tullverket) |
| HFD-dom | **Mål nr 5815-22** | 2023-02-24 | Vårdplattform: kriterier för "förmedling i eget namn" (analogt tillämpbart på e-handelsplattformar) |
| HFD-dom | **Mål nr 4610-21** | 2022-01-07 | Kortutgivares överföring till nätverksoperatören mot "billing credit" är omsättning av tjänst (ömsesidigt utbyte av prestationer); prövade inte undantaget för kortinlösen eller betaltjänster |
| HFD 2023 ref. 45 | **Mål nr 7254-7255-22** | 2023-10-16 | Omsättningsbaserad fördelningsgrund vid blandad verksamhet: direkt effekt av art. 173-174 direktivet |

## 5. De tre högsta felfrekvensscenarierna

### 5.1 OSS-tröskel överskriden: fortsatt svensk moms i kassan
**Fel:** Säljaren passerar 99 680 SEK i samlad EU-B2C-omsättning (varor + TBE-tjänster) och fortsätter ta ut 25 % svensk moms på order till EU-konsumenter. Bokföring kvar på 3001 + 2611.
**Rätt:** Från och med **den transaktion som överskrider tröskeln** beskattas i destinationsland (6 kap. 7 § + 6 kap. 63 § ML 2023:200). Antingen registrera i unionsordningen (OSS, 22 kap. ML) via Skatteverket e-tjänst eller momsregistrera i varje destinationsstat. Bokföringsmässigt: bruttointäkt på **3106** per destinationsland, destinationslandets moms på **2670** med underkonto per land/sats. Kvartalsvis OSS-deklaration i SEK omräknad till EUR enligt ECB-kursen sista dagen i deklarationsperioden. Korrigering vid retur sker i senare OSS-period med referens till ursprunglig deklaration (kommissionens genomförandeförordning (EU) 2020/194).
**Lagstöd:** 6 kap. 7, 62-65 §§ ML 2023:200; 22 kap. ML; prop. 2019/20:122.

### 5.2 Plattformspayouts (Stripe/Klarna/Adyen) bokförda netto
**Fel:** Daglig payout om 87 600 SEK (efter 2 400 SEK Stripe-avgift på 90 000 brutto) bokförs i sin helhet som 3001 + 2611 → omsättning och utgående moms underskattas, Stripe-avgiften och marketplace-provisioner från Amazon/CDON syns inte i resultaträkningen som kostnad.
**Rätt:** Brutto-redovisning krävs. Stegvis: (a) vid orderbekräftelse/leverans bokas brutto försäljning 3001 (eller 3106 för OSS) + utgående moms 2611/2670 mot fordran **1686** per provider; (b) avgiften bokas separat som kostnad på **6040** (kontokortsavgifter, Stripe/Adyen/Klarna) eller **6050** (marketplace-provisioner Amazon/CDON/Fyndiq/eBay): Stripes kortavgift är en momsfri betaltjänst (10 kap. 33 § ML; dnr 8-5507; HFD 2014 ref. 73) utan omvänd moms och utan ruta, medan Stripes programvara (Billing, Radar, Tax) är momspliktig med omvänd moms (rutorna 21, 30 och 48); för övriga providers (Klarna SE → ingen RC, Adyen NL) tillämpas reverse charge på den momspliktiga komponenten enligt dnr 8-5507; (c) faktisk bankpayout bokas mot 1580 → 1930; (d) FX-differens på fordringskontot vid settlement bokas på 3960/7960. Kortinlösen är momsfri när inlösaren själv ser till att medlen överförs (dnr 8-5507), medan ren teknisk hantering är momspliktig (EU-domstolen C-607/14 Bookit p. 53): uppdelning krävs ofta. Vid fakturaspecifikation från providern följ deras momsklassificering per komponent.
**Lagstöd:** Bruttoprincip 1 kap. ML 2023:200; BFL 5 kap. 6 §; dnr 8-5507 (2020-01-13); HFD 2014 ref. 73.

### 5.3 Dropshipping från tredjeland direkt till EU-konsument utan korrekt kedjeanalys
**Fel:** Svensk säljare via Shopify har leverantör i Kina som skickar varan direkt till tysk konsument. Säljaren bokför som svensk inhemsk försäljning med 25 % svensk moms, eller alternativt som momsfri export. Inget av detta är korrekt.
**Rätt:** Tre scenarier kräver olika hantering. **(A) Varuvärde > 150 EUR, ingen plattform som deemed supplier:** importen sker i destinationslandet (Tyskland), tysk importmoms erläggs av mottagaren eller av säljaren om DDP-leverans: kan trigga tysk momsregistreringsskyldighet. Säljarens "leverans" är gjord utomlands (6 kap. 3 § ML, transport börjar utanför EU) och ligger utanför svensk moms. **(B) Varuvärde ≤ 150 EUR, säljaren använder IOSS:** moms tas ut vid kassan med destinationslandets sats, redovisas månatligt via importordningen (22 kap. ML); själva importen är momsbefriad (10 kap. 65 § ML). Bokföringsmässigt: intäkt 3106 + utgående moms 2670 per destinationsland. **(C) Försäljning sker via deemed supplier-plattform (Amazon, Etsy, eBay) ≤ 150 EUR:** plattformen blir momsskyldig enligt 5 kap. 5 § ML, säljarens leverans till plattformen är undantagen (10 kap. ML, art. 136a direktivet). Vid kedjetransaktion inom EU tillämpas 6 kap. 14-17 §§ ML (Quick Fixes): VAT-nr i avgångslandet styr transporttilldelningen.
**Lagstöd:** 5 kap. 5-6 §§, 6 kap. 3, 11, 14-17 §§, 10 kap. 65 § ML 2023:200; dnr 8-1293055 (2021-10-29); direktiv (EU) 2017/2455, 2018/1910, 2019/1995.

## 6. Öppna frågor (flaggade för mänsklig granskning)

- **Amazon FBA och PAN-EU FBA**: Ingen specifik dnr-baserad vägledning från Skatteverket per 2025-05. Överföring av egna varor till annat EU-lager utlöser lokal momsregistreringsskyldighet (förvärv lika med) och OSS kan användas parallellt för försäljning från utländskt lager till andra EU-länder, men gränsdragningen och rapporteringen i bokföringssystemet kräver klientspecifik granskning.
- **Triangulär handel via deemed supplier-plattform**: ingen separat ställningstagande: analys måste göras genom kombination av dnr 8-1293055 och kedjetransaktionsreglerna i 6 kap. 14-17 §§ ML.
- **Aktörsspecifika momsbedömningar Stripe/Klarna/Adyen/PayPal/Mollie**: Skatteverket har inte publicerat aktörsspecifika ställningstaganden. Bedömning sker per komponent på respektive fakturaspecifikation utifrån dnr 8-5507. Klarnas svenska entitet (Klarna Bank AB) faktureras utan reverse charge. Stripes kortavgift är en momsfri betaltjänst utan reverse charge (HFD 2014 ref. 73, dnr 8-5507); Stripe Technology Europe (IE) faktureras med reverse charge bara för momspliktig programvara (Billing, Radar, Tax). Adyen NV (NL) faktureras med reverse charge på de momspliktiga komponenterna; en undantagen komponent ger ingen reverse charge: verifiera per aktuell faktura.
- **Värdering vid 150 EUR-gränsen (rabattkoder, frakt, valutaomräkning)**: ingen tydlig SKV-vägledning per 2025-05. Tullverkets praxis: verkligt värde exkl. frakt/försäkring/skatter motsvarar tullfrihetsförordningens definition.
- **6040 vs 6570 vs 6050** för payment provider fees: branschpraxis är delad. Denna skill rekommenderar 6040 för Stripe/Adyen/Klarna (kontokortsavgifter, konceptuellt korrekt) och 6050 för marketplace referral fees, men 6570 förekommer brett och är försvarbart om klienten redan konsekvent använder det.
- **SFS 2024:942-renumrering** av voucher-paragrafer i 5 kap. ML från 2025-01-01: verifiera konsoliderad version på riksdagen.se före produktionsdeploy.
- **BAS 2026**: BAS-intressenternas Förening har aviserat större ändringar 2026 (Framtidens kontoplan). Versionshantera kontoplanen i koden.
- **Reverse charge-tillämpning på Klarna-avgifter**: Klarna Bank AB (SE) fakturerar inkl. svensk moms; Klarna Inc/övriga utländska entiteter med RC. Identifiera entiteten per faktura, inte per varumärke.

## Referensfiler

- `references/oss-ioss-mekanik.md`: fullständig OSS-/IOSS-deklarationsmekanik, ECB-kurs, korrigeringar, registreringsförfarande
- `references/payment-providers.md`: provider-för-provider-mapping (Stripe/Klarna/Adyen/PayPal/Shopify Payments/Mollie/Qliro) av fee-struktur, payout-cykel, momsbehandling per komponent, BAS-konton
- `references/dropshipping-kedjetransaktioner.md`: beslutsschema för dropshipping (varuvärde × destinationsland × plattformsstatus → korrekt momsbehandling)
- `references/marketplace-deemed-supplier.md`: Amazon FBA/PAN-EU, eBay, Etsy, CDON, Fyndiq, när 5 kap. 5-6 §§ ML triggas, säljarens bokföring
- `references/dac7-rapportering.md`: POL/LAUP-mekanik, vilka plattformar omfattas, kontrolluppgifter KU90-KU93
- `references/vouchers-presentkort.md`: SPV/MPV-beslutsmatris, BAS-konton, redovisningstidpunkt
- `references/konsumentratt.md`: DAL 2005:59, KKL 2022:260, MFL/Omnibus, prisinformation 30-dagars, ångerknapp SFS 2026:246
- `references/kollektivavtal-lager-e-handel.md`: fullständigt 2025-2027-avtal, OB-tabell, arbetstidsregler, mertidsersättning
- `references/skv-stallningstaganden-katalog.md`: fullständig katalog över relevanta dnr 2018-2025 med paragrafnyckel GML↔ML 2023:200


---

## Loadable references

The reference files named above are NOT included in this body. When a question genuinely needs that depth, load the specific one on demand with `nonox_load_skill`, and only then:

- `references/dac7-rapportering.md` → `nonox_load_skill("vertical/e-handel/dac7-rapportering")`: DAC7: plattformsoperatörers rapporteringsskyldighet
- `references/dropshipping-kedjetransaktioner.md` → `nonox_load_skill("vertical/e-handel/dropshipping-kedjetransaktioner")`: Dropshipping och kedjetransaktioner: beslutsschema
- `references/kollektivavtal-lager-e-handel.md` → `nonox_load_skill("vertical/e-handel/kollektivavtal-lager-e-handel")`: Lager- och E-handelsavtalet 2025-2027
- `references/konsumentratt.md` → `nonox_load_skill("vertical/e-handel/konsumentratt")`: Konsumenträtt: distansavtalslagen, KKL, MFL, prisinformation, GPSR
- `references/marketplace-deemed-supplier.md` → `nonox_load_skill("vertical/e-handel/marketplace-deemed-supplier")`: Marketplace deemed supplier: 5 kap. 5-6 §§ ML 2023:200
- `references/oss-ioss-mekanik.md` → `nonox_load_skill("vertical/e-handel/oss-ioss-mekanik")`: OSS- och IOSS-mekanik
- `references/payment-providers.md` → `nonox_load_skill("vertical/e-handel/payment-providers")`: Payment Provider: bokföringsmappning per aktör
- `references/skv-stallningstaganden-katalog.md` → `nonox_load_skill("vertical/e-handel/skv-stallningstaganden-katalog")`: Skatteverkets ställningstaganden och HFD-domar: e-handelskatalog
- `references/vouchers-presentkort.md` → `nonox_load_skill("vertical/e-handel/vouchers-presentkort")`: Vouchers och presentkort: SPV vs MPV
$nx$::text WHERE id = 'vertical/e-handel' AND md5(body::text) = '5ac9957ad8f1807de40dda390f9b52b6';
UPDATE agent_atom_registry SET body = $nx$---
id: vertical/bygg-hantverk
tier: vertical
title: "Bygg & hantverk (SNI 41-43)"
description: >
  Svensk bokföringsskill för bygg- och hantverksföretag i SNI 41 (uppförande av byggnader), 42 (anläggningsarbeten) och 43 (specialiserad bygg- och installationsverksamhet). Distinkta arbetsflöden: omvänd betalningsskyldighet på byggtjänster B2B (ML 2023:200 16 kap. 13 §), ROT-fakturering enligt fakturamodellen, elektronisk personalliggare/ID06 (SFL 39 kap. 11 a §), successiv vinstavräkning vs färdigställandemetoden (K3 23.18-23.37, K2 6.13-6.26, IL 17 kap. 23-32 §§) och ackordslön + branschpension enligt Byggavtalet/Installationsavtalet/Måleriavtalet. Använd när konteringen rör UE-fakturor, ROT-poster, byggarbetsplats, entreprenadkontrakt AB 04/ABT 06/ABS 18, à conto-fakturering, pågående arbeten, eller bygg-/installation-/måleri-CBA.
sni_prefixes: ["41.10", "41.20", "42.11", "42.12", "42.13", "42.21", "42.22", "42.91", "42.99", "43.11", "43.12", "43.13", "43.21", "43.22", "43.29", "43.31", "43.32", "43.33", "43.34", "43.39", "43.91", "43.99"]
trigger_signals:
  text_patterns:
    - "omvänd betalningsskyldighet"
    - "omvänd skattskyldighet"
    - "ROT-avdrag"
    - "rotarbete"
    - "fakturamodellen"
    - "ID06"
    - "personalliggare"
    - "byggarbetsplats"
    - "akontofaktura"
    - "à conto"
    - "UE-faktura"
    - "underentreprenör"
    - "ÄTA-arbete"
    - "slutbesiktning"
    - "AB 04"
    - "ABT 06"
    - "ABS 18"
    - "pågående arbete"
    - "successiv vinstavräkning"
    - "byggherre"
    - "fastighetsbeteckning"
    - "Byggnads"
    - "ackord"
    - "Målerifakta"
    - "Mätföretaget"
  bas_account_signals:
    - "1471"
    - "1478"
    - "1513"
    - "1620"
    - "2340"
    - "2450"
    - "2614"
    - "2617"
    - "2647"
    - "3231"
    - "4415"
    - "4425"
    - "4600"
    - "4970"
    - "5480"
    - "6330"
    - "6360"
    - "6810"
    - "7010"
estimated_tokens: 9800
version: 1
---

# Bygg och hantverk: vertikalspecifik bokföringsskill

## 1. När denna skill ska laddas

Ladda när företaget har huvudsaklig verksamhet inom SNI 41-43 (uppförande av byggnader, anläggningsarbeten, specialiserad bygg- och installationsverksamhet), eller när konteringsärendet innehåller någon av följande markörer: leverantörsfaktura med texten "omvänd betalningsskyldighet/skattskyldighet"; kund- eller leverantörsfaktura där arbetskostnad är separerad och hänvisar till ROT/skattereduktion; verifikat märkt ID06/personalliggare/byggarbetsplats; entreprenadkontrakt enligt AB 04, ABT 06 eller ABS 18; à conto-fakturering kopplad till uppdragsmilstolpar; närvaro av BAS-kontona 1620/2450, 1471/2450, 2614/2617/2647, 3231, 4415/4425 eller 4600. Denna skill täcker ENDAST vertikalspecifika avvikelser: generella moms-, BFL-, SIE-, lön- och bokslutsregler dras från horisontella skills.

## 2. Typiska arbetsflödesmönster

**Fakturering.** Bygg- och installationsbolag fakturerar nästan aldrig som rena varuförsäljare. Tre fakturatyper dominerar och kräver olika kontering: **akontofakturor (à conto)** under entreprenadens gång enligt avtalad betalplan; **slutfaktura** efter godkänd slutbesiktning enligt AB 04 kap. 7 / ABT 06 kap. 7; och **ÄTA-fakturor** för Ändrings-, Tilläggs- och Avgående arbeten enligt AB 04 kap. 2 §§ 6-9. För B2B mellan byggföretag ställs samtliga fakturor ut **utan moms** med text "Omvänd betalningsskyldighet" och hänvisning till **16 kap. 13 § ML (2023:200)** eller artikel 199.1 a momsdirektivet; köparens VAT-nummer är obligatoriskt på fakturan (17 kap. 24 § ML). Mot privatperson eller icke-byggföretag debiteras 25 % moms och ROT-avdrag tillämpas via **fakturamodellen** (67 kap. 11-19 §§ IL + lag 2009:194): arbetskostnad separeras, preliminär skattereduktion (30 % normalt, 50 % 2025-05-12 till 2025-12-31, åter 30 % från 2026-01-01) dras direkt på fakturan, utföraren begär utbetalning från Skatteverket via e-tjänst senast 31 januari året efter betalningsåret.

**Utgiftsrytm.** Materialinköp från byggvaruhus (Beijer, Optimera, Ahlsell) flödar dagligen och bokförs på 4010 eller 5460; större beställningar är ofta projekt-specifika. UE-tjänster bokförs i 46-serien (4600-gruppen) med särskild moms-mekanik vid omvänd betalningsskyldighet. ID06-kort, fortbildning säkerhet på väg, fallskydd, ställningsutbildning är återkommande poster (bokförs typiskt på 6991: det finns inget dedikerat ID06-konto i BAS 2025). Verktyg under brytpunkten (½ pbb, 2025 = 29 400 kr) går på 5410 Förbrukningsinventarier; över brytpunkten aktiveras på 1220-serien.

**Avstämning.** Avstämning sker **per projekt/objekt** snarare än per period: varje projekt har egen kostnadssamlingskonto i 1471 (alternativregeln) eller behandlas via 1620/2450 (huvudregeln/PoC enligt K3 23.18). UE-skulder stäms av per leverantör och per projekt vid varje månadsslut: om à conto-fakturor från UE inte är slutfakturerade vid bokslut ska reservationen för upparbetat men ej fakturerat hanteras. ROT-utbetalningar från Skatteverket stäms av på 1513 Kundfordringar, delad faktura: differensen mellan kundens betalning och Skatteverkets utbetalning ska gå mot noll per avslutad faktura inom 60 dagar.

**Lönerytm och kollektivavtal.** Löneutbetalning sker **vecko- eller månadsvis beroende på CBA**. Yrkesarbetare lönesätts ofta med ackord (resultatlön) i tillägg till tidlön. Kollektivavtal per sub-vertikal mappas grovt så här: Byggavtalet (Byggnads + Byggföretagen) täcker SNI 41, 42, 43.11, 43.12, 43.31, 43.32, 43.33, 43.39, 43.99; Installationsavtalet (SEF + Installatörsföretagen) täcker 43.21; Teknikinstallationsavtalet VVS & Kyl (Byggnads + Installatörsföretagen) täcker 43.22; Plåt- och Ventilationsavtalet (Byggnads + Plåt & Vent Företagen) täcker plåt- och ventilationsdelarna av 43.22/43.29/43.91; Måleriavtalet (Byggnads + Måleriföretagen) täcker måleri-delen av 43.34; Glasmästeriavtalet (Byggnads + Glasbranschföreningen) täcker glasmästeri-delen av 43.34. Alla avtal har period **2025-05-01 till 2027-04-30** med märket 6,4 %. Försäkringspaket: AGS, AGB, TFA, TGL och Avtalspension SAF-LO via Fora för kollektivanställda; ITP via Collectum för tjänstemän. Se `references/kollektivavtal.md` för CBA-detaljer per sub-vertikal.

## 3. BAS 2025-kontomönster (verifierat mot bas.se)

| Konto | Exakt titel BAS 2025 | Branschkontext |
|-------|----------------------|----------------|
| 1181 | Pågående ny-, till- och ombyggnad | Egen byggnation av anläggningstillgång (byggherre i egen regi). |
| 1471 | Pågående arbeten, nedlagda kostnader | Aktiverade utgifter per uppdrag, alternativregeln (färdigställandemetoden) K3/K2. |
| 1478 | Pågående arbeten, fakturering | À conto-fakturering bokförd under pågående uppdrag, alternativregeln. **OBS: ej "Förskott till leverantörer".** |
| 1513 | Kundfordringar, delad faktura | Skatteverkets ROT-del av ROT-fakturor; saldot ska gå mot noll när Skatteverket utbetalar. |
| 1620 | Upparbetad men ej fakturerad intäkt | Successiv vinstavräkning (PoC) huvudregeln K3 23.18 ff; positiv differens upparbetat ÷ fakturerat per uppdrag. |
| 2340 | Byggnadskreditiv | Långfristig byggkredit; kortfristig del separeras till 2412. |
| 2420 | Förskott från kunder | Mottagna förskott som inte motsvarar upparbetat värde. |
| 2431 | Pågående arbeten, fakturering | Skuldsidans à conto-konto för alternativregeln (motpart till 1471). |
| 2450 | Fakturerad men ej upparbetad intäkt | PoC-skuldsida (motpart till 1620). |
| 2614 | Utgående moms, omvänd betalningsskyldighet, 25 % | Säljarens redovisningskonto vid B2B-bygg (rapporteras i ruta 41). |
| 2617 | Utgående moms omvänd betalningsskyldighet (köparen) | Köparens beräknade utgående moms vid UE-tjänsteinköp (ruta 30). |
| 2645 | Beräknad ingående moms på förvärv från utlandet | Endast vid utländska UE; ej för svenska omvänd-byggmoms. |
| 2647 | Ingående moms, omvänd betalningsskyldighet varor och tjänster i Sverige | Köparens avdragsgilla ingående moms vid omvänd byggmoms (ruta 48). |
| 3231 | Försäljning inom byggsektorn, omvänd betalningsskyldighet moms | Centralt försäljningskonto vid B2B-bygg utan moms (ruta 41). |
| 4415 | Inköpta varor i Sverige, omvänd betalningsskyldighet, 25 % moms | Vid varuleveranser inom omvänd (sällsynt i bygg, främst skrot/metallhandel). |
| 4425 | Inköpta tjänster i Sverige, omvänd betalningsskyldighet, 25 % moms | **Huvudkontot för UE-tjänster** vid omvänd betalningsskyldighet (ruta 24). |
| 4600 | Legoarbeten och underentreprenader (gruppkonto) | Strukturkonto; underkonton per UE-leverantör eller projekt vanligt. |
| 4970 | Förändring av pågående arbeten, nedlagda kostnader | Motpart till 1471 vid in-/utbokning av pågående arbete alternativregeln. |
| 5410 | Förbrukningsinventarier | Verktyg under ½ pbb (2025 = 29 400 kr). |
| 5460 | Förbrukningsmaterial | Småmaterial under skäliga gräns (skruv, spik, fogmassa). |
| 5480 | Arbetskläder och skyddsmaterial | Hjälm, skor S3, hörselskydd, fallskydd, avdragsgillt enligt SKV. |
| 5611-5613, 5615, 5616, 5619 | Personbilskostnader | Servicebil personbil; OBS 50 % moms-avdrag på leasing/hyra (ML). |
| 5620 | Lastbilskostnader | Servicebil lätt lastbil: 100 % moms-avdrag om uppfyller skåp-/öppet flak-krav. |
| 6330 | Förluster i pågående arbeten | Reservering av befarad förlust per K3 23.32. |
| 6360 | Garantikostnader (med 6361, 6362) | Garantiavsättning för AB 04/ABT 06 garantitid. |
| 6510 | Mätningskostnader | Mätningsarvode till Målerifakta, Mätföretaget i Sverige (Byggavtalet § 2 / Installationsavtalet). |
| 6810 | Inhyrd produktionspersonal | Skild från övriga konsulttjänster; ofta bokföringsmässigt felklassificerat som UE. |
| 6991 | Övriga externa kostnader, avdragsgilla | Standardkonto för ID06-avgifter (inget dedikerat konto finns). |
| 6992 | Övriga externa kostnader, ej avdragsgilla | Kontrollavgift för bristande personalliggare (50 kap. SFL), ej avdragsgill. |
| 7010 | Löner till kollektivanställda | Yrkesarbetare. **OBS: ej 7210**, 7210 är tjänstemän. |
| 7510 | Arbetsgivaravgifter 31,42 % | Underkonton 7511-7519. |
| 7570 | Premier för arbetsmarknadsförsäkringar | TFA, AGS, AGB, TGL via Fora. **Konto 7560 finns inte i BAS 2025.** |
| 7411 | Premier för kollektiva pensionsförsäkringar | Avtalspension SAF-LO via Fora. |

Konton som vanligtvis EJ existerar med förväntade namn: **6541 (ID06-kort kostnader)** finns inte: använd 6991. **3232 (Utbetald ROT Skatteverket)** finns inte: ROT-fordran hanteras via 1513. **7560** finns inte: använd 7570. **5614** är vakant. Verifiera alltid mot kundens lokala kontoplan eftersom företag ofta lägger upp egna underkonton.

## 4. Regelmässiga gränsfall (huvudvärdet i denna skill)

### 4a. Omvänd betalningsskyldighet på byggtjänster

**Lagrum efter 2023-07-01.** Bestämmelsen flyttades från 1 kap. 2 § första stycket 4 b ML (1994:200) till **16 kap. 13 § ML (2023:200)** (ikraftträdande 2023-07-01). Materiellt oförändrad: första stycket = köparkravet, andra stycket = tjänstekatalogen (punkt 1 byggtjänster, punkt 2 byggstädning, punkt 3 personaluthyrning för punkterna 1-2). Terminologin är ändrad från "omvänd skattskyldighet" till **"omvänd betalningsskyldighet"**: BAS 2025 har uppdaterat kontotexterna med ändringsstreck men det är samma regel. Faktureringsregler i 17 kap. 24 § ML (fullständig faktura); förenklad faktura (17 kap. 28 §) får inte användas. Skatteverket har explicit förklarat att alla äldre ställningstaganden om "omvänd skattskyldighet inom byggsektorn" gäller vidare; endast paragrafhänvisningarna är inaktuella.

**Vilka tjänster triggar omvänd.** Skatteverket vägleds av SNI 2002 huvudgrupp 45: (a) mark- och grundarbeten, (b) bygg- och anläggningsarbeten, (c) bygginstallationer (el, VVS, ventilation, isolering, larm), (d) slutbehandling (puts, snickeri, golv, måleri, glasmästeri), (e) uthyrning av bygg-/anläggningsmaskiner **med förare**, plus byggstädning och personaluthyrning för dessa. Skatteverkets uttömmande A-Ö-förteckning ligger på `skatteverket.se/foretag/moms/sarskildamomsregler/byggverksamhet`. Tjänsten måste avse fastighet enligt ML (2 kap. 11 §).

**Köparkravet.** Köparen är betalningsskyldig endast om denne är en beskattningsbar person som **"inte endast tillfälligt"** tillhandahåller sådana tjänster (= byggföretag i vid mening), eller är mellanman som säljer vidare till sådan. "Inte endast tillfälligt" tolkas brett: t.ex. en kökstillverkare med monteringsverksamhet på 0,06 % av omsättningen och ~40 tillfällen/år omfattas (SRN 2014). Köparens SNI-kod är **inte avgörande**: det är faktisk verksamhet som räknas. Status upphör först vid avveckling av byggdelen. Stat och kommun kan vara byggföretag (Skatteverket dnr 8-1148796 omarbetad till dnr 8-2718597; dnr 8-1228116 staten).

**Gränsfall.** Material som ingår i byggtjänst → allt räknas som tjänst (RÅ 2010 ref. 50 I/II förblir ledande). Markupplåtelse och fastighetsförsäljning är undantagna enligt 10 kap. 35 § ML, ej byggtjänst. Byggstädning omfattas; lokalstädning, snöskottning och bortforsling av byggavfall omfattas inte. Maskinuthyrning med förare = omvänd; utan förare = ej omvänd. Projektering/arkitekt som självständig tjänst = ej omvänd; men som del av entreprenad → omvänd. 12 % moms på reparation av cyklar/skor/lädervaror/kläder/hushållslinne (9 kap. 7 § ML) har ingen överlappning med byggtjänster: dessa varor blir aldrig fastighet. Försäljning till privatperson eller icke-byggföretag → 25 % moms, ej omvänd; ROT påverkar inte momssatsen.

**Ställningstaganden senaste 5 åren.** Inga materiella nyheter 2024-2026; flera ställningstaganden från 2017 är omarbetade för att uppdatera paragrafhänvisningar. Centrala: dnr 131 101175-17/111 (FoS A allmänna förutsättningar), 131 101180-17/111 (FoS B arbete på byggnader), 131 101225-17/111 (FoS C mark), 131 101266-17/111 (FoS D bedömningsfrågor), 202 157785-19/111 (lyftarbeten, byggkran, bygghiss), 202 448424-19/111 (fastighetsbegreppet), 8-1148796 (kommun, omarb. 8-2718597), 8-1228116 (staten), 8-724682 (fakturatext). Se `references/momsregler.md` för fullständig lista och URL.

### 4b. Pågående arbeten och entreprenadavtal

**K3 (BFNAR 2012:1) kapitel 23, inte 2017:1.** Brukstexten i uppgiftsbrevet hänvisade till BFNAR 2017:1; det korrekta är **BFNAR 2012:1** (K3, allmänna råd om årsredovisning och koncernredovisning), kapitel 23 "Intäkter". Tillämpningsområde i 23.1; definitioner i 23.9; **huvudregeln successiv vinstavräkning (PoC) i 23.18-23.27**: tillämpas när uppdragets ekonomiska utfall kan beräknas tillförlitligt (kriterier i 23.18). Färdigställandegrad enligt 23.22 (cost-to-cost mest vanlig). Om utfallet inte kan beräknas tillförlitligt → nollavräkning (23.23). **Alternativregeln färdigställandemetoden i 23.31-23.37**: får tillämpas i **juridisk person** för uppdrag i bygg-, anläggnings-, hantverks- eller konsultrörelse enligt 17 kap. 23 § IL (kopplingsregeln). Befarad förlust ska redovisas omedelbart oavsett metod (23.32). I koncernredovisning gäller **endast PoC**: färdigställandemetoden är förbjuden där.

**K2 (BFNAR 2016:10) kapitel 6.** Tjänsteuppdrag och entreprenaduppdrag i punkterna 6.13-6.26. Löpande räkning enligt 6.13-6.14: intäkt redovisas i takt med utförande och materialleverans, alternativt enligt fakturering (kopplingen till IL 17 kap. 26 §). Fast pris enligt 6.15: företaget väljer **antingen huvudregeln (PoC) eller alternativregeln (färdigställandemetoden)** och tillämpar samma metod på samtliga fastprisuppdrag. Pågående arbete i BR enligt 6.24: bruttoredovisning per uppdrag obligatorisk (Srf U 14); kvittning mellan uppdrag uttryckligen förbjuden för räkenskapsår som inleds efter 2025-12-31 (BFN-beslut 2025-06-16). Se `references/pagaende-arbeten.md` för flödesexempel.

**IL (1999:1229) 17 kap. 23-32 §§.** Kopplingsregeln i **17 kap. 23 §**: redovisning av pågående arbeten i bygg-, anläggnings-, hantverks- eller konsultrörelse följs vid beskattningen om inte 24-32 §§ avviker. **17 kap. 24 §** definierar löpande räkning (≥ 90 % av arvodet baserat på tidsenhet/utgifter enligt SKV A 2016:7). **17 kap. 26 §** = faktureringsmetoden för löpande räkning: värdet behöver inte tas upp som tillgång; istället utgör fakturerat belopp intäkt. **17 kap. 27 § första stycket** = huvudregeln för fast pris (lägsta värdets princip mellan anskaffningsvärde och nettoförsäljningsvärde); **andra stycket = 97 %-regeln/alternativregeln** för byggnads-, anläggnings- och hantverksrörelse (men **inte konsultrörelse**). SKV A 2016:6 ger värderingsvägledning. **HFD 2011 ref. 20 (Skanska)** förblir ledande prejudikat för faktureringsmetoden och frikoppling skatt↔redovisning vid löpande räkning.

### 4c. ROT-avdrag (skattereduktion för rotarbete)

**Lagrum.** IL 67 kap. 11-19 §§ med definition av rotarbete i **13 a §** (reparation, underhåll, om-/tillbyggnad av småhus, bostadsrätt, ägarlägenhet) och uttömmande undantag i **13 c §** (installationer/service på maskiner och inventarier; arbete med försäkringsersättning). Krav på utförare har F-skatt (67 kap. 16 § 1). Krav på elektronisk betalning (67 kap. 19 §) sedan 2020-01-01. Förfarandet regleras i lag (2009:194) om förfarandet vid skattereduktion för hushållsarbete (HUSFL), särskilt 4, 6, 7, 8, 11 §§.

**Belopp och subventionsgrad.** Ordinarie tak 50 000 kr/person/år för ROT 2025-2026, inom ett gemensamt utrymme på 75 000 kr/person/år (max 50 000 kr ROT). Subventionsgrad **30 % av arbetskostnaden** ordinärt, tillfälligt höjt till **50 %** under perioden **2025-05-12 till 2025-12-31** enligt prop. 2024/25:156 (FiU32); återgång till 30 % från 2026-01-01. Avgörande för procentsatsen är **betalningsdatum**, inte fakturadatum. Under 2024 var taket tillfälligt höjt till 75 000 kr separat för ROT: det är inte längre fallet.

**Fakturamodellen och dokumentation.** Utföraren drar preliminär skattereduktion på fakturan; kund betalar elektroniskt; utföraren begär utbetalning från Skatteverket senast 31 januari året efter betalningsåret. Begäran ska innehålla org.nr, kunds personnummer, fastighetsbeteckning eller lägenhetsnr + brf-org.nr, antal arbetstimmar, art av arbete, arbetskostnad och debiterad reduktion, samt betalningsdatum (sedan 2015-01-01 efter prop. 2014/15:10).

**Gränsfall.** Endast arbetskostnad; material, resor, maskinhyra ger inte ROT. Nybyggnation av småhus < 5 år ger inte ROT. Ekonomibyggnader, fritidshus där sökanden inte bor, och bostadsrätt där annan än sökanden bor permanent omfattas inte. UE kan utföra arbetet om huvudutförare har F-skatt. SRN 2023-07-19 dnr 83-22/D drog gränsen mellan ROT och skattereduktion för grön teknik (separata utrymmen). Försäkringsersättning utesluter ROT (SKV dnr 131 338276-10/111).

### 4d. Personalliggare, ID06 och kontrollavgift

**Lagrum.** Skatteförfarandelagen (2011:1244) **39 kap. 11 a-11 b §§ och 12 §**, med ikraftträdande 2016-01-01 efter prop. 2014/15:6 (SFS 2014:1474). Anmälningsplikt för byggarbetsplats i 7 kap. 2 a § SFL. Kontrollbesök i 42 kap. 8 §; kontrollavgift i **50 kap. 3-6 §§** med befrielsegrund i 51 kap. 1 §. Tekniska krav i 9 kap. 5 § skatteförfarandeförordningen (2011:1261) och SKVFS 2015:6. Lag (2018:744) är en ändringslag som utvidgade personalliggarplikt till andra branscher: huvudlagen är fortsatt SFL.

**Tröskel och plikt.** Byggherren ska tillhandahålla elektronisk personalliggare endast om **sammanlagd kostnad för byggverksamheten (arbete + material exkl. moms) antas överstiga 4 prisbasbelopp** (39 kap. 11 b § andra stycket). 2025: 4 × 58 800 = **235 200 kr**. Privat byggherre som inte bedriver näringsverksamhet är undantagen. Byggherren kan via skriftligt avtal överlåta ansvaret till general-/totalentreprenör (men ej vid delad entreprenad eller till UE). Uppgifter bevaras 2 år efter beskattningsårets utgång.

**Kontrollavgifter.** 12 500 kr vid bristande personalliggare, +2 500 kr per oregistrerad verksam person på platsen, 25 000 kr om byggarbetsplatsen inte anmälts, 12 500 kr om byggherren inte tillhandahåller utrustning, förhöjd till 25 000 kr vid ny överträdelse inom 1 år. **Kontrollavgift är ej skattemässigt avdragsgill**: bokförs på 6992.

**ID06.** Inget lagkrav, men branschens de facto-standard. ID06 AB är branschägt (Byggföretagen m.fl.). Kortet identifierar individ, kopplar till arbetsgivare och fungerar som inpassering + närvaroregistrering i personalliggaren. ID06-avgifter bokförs på 6991 (inget dedikerat BAS-konto finns).

### 4e. Sektorlagar och standardavtal

**AB 04** (utförandeentreprenad) och **ABT 06** (totalentreprenad), utgivna av Byggandets Kontraktskommitté (BKK), är standardavtal som gäller när de åberopas. Bokföringsmässigt relevanta klausuler: **slutbesiktning** (kap. 7) utgör avlämnande och startpunkt för garantitid + 10-årig ansvarstid; **ÄTA-arbeten** (AB 04 kap. 2 §§ 6-9) ska beställas skriftligen och faktureras separat; **garantitider** är AB 04 = 5 år arbetsprestation + 2 år material, ABT 06 = 5 år hela entreprenaden (med 2 år för beställarspecificerat fabrikat); entreprenörens fordran preskriberas 6 månader efter godkännande (kap. 6 § 19): kritisk deadline för slutfakturering. Innehållna belopp för garantitid ska periodiseras. BKK arbetar på **AB 25 och ABPU 25** med planerad lansering sommaren 2026: verifiera vid uppdatering.

**ABS 18** (allmänna bestämmelser för småhusentreprenader till konsument), Konsumentverket m.fl. 2018, ersatte ABS 09. Kräver **färdigställandeskydd** enligt lag (2014:227). 2-årig garantipresumtion enligt KtjL § 59.

**Konsumenttjänstlagen (1985:716)** vid arbete åt konsument: § 17 reklamation inom skälig tid (max 2 mån alltid i tid; yttersta gräns 3 år lös sak / **10 år för fast egendom**). § 36 **15 %-regeln**: ungefärligt pris får överskridas med max 15 %. §§ 51-61 särregler för småhusentreprenad: § 51 "kunden har alltid rätt"-presumtionen vid otydligt avtal; § 59 2-årig garantipresumtion efter godkänd slutbesiktning; § 60-61 slutbesiktning och 6 mån granskningsfrist. Längre reklamationsfrist för fast egendom motiverar **garantiavsättning** på 2220/6360 vid bokslut.

### 4f. HFD-domar och Skatteverkets ställningstaganden 2020-2026

Området är relativt stabilt: få nya HFD-prejudikat. Mest relevanta: **HFD 2023 ref. 10 (mål 651-22, JM AB)** om byggnadsrörelse och uttagsmoms vid successiv avyttring av ägarlägenheter; **HFD 2022 ref. 28** om gränsdragning vara/tjänst. **RÅ 2010 ref. 50 I/II** förblir ledande för material-i-tjänst-doktrinen; **HFD 2011 ref. 20** för faktureringsmetoden vid löpande räkning; **HFD 2016 ref. 29** för ROT (betalning från annan än köparen). **SRN 2023-07-07 dnr 83-22/D** ROT vs grön teknik. **SRN 2023-07-03** byggnadsrörelse-klassificering av drivmedelsanläggning. För kontrollavgifter avgörs de flesta målen på kammarrätts-nivå utan att nå HFD; befrielsegrunder tolkas restriktivt. Se `references/praxis.md` för full lista.

## 5. De tre vanligaste felmönstren

### 5.1 UE-faktura bokförs med ingående moms i stället för omvänd betalningsskyldighet

**Fel.** Bokföraren tar emot en UE-faktura inom bygg (4 000 kr utan moms, med text "omvänd betalningsskyldighet") och bokför som om det vore ordinär moms: Debet 4010 4 000 / Debet 2641 1 000 (uppfunnen moms) / Kredit 2440 5 000. Konsekvens: säljarens nollmomsfaktura matchas mot uppfunnen ingående moms; ingen utgående förvärvsmoms i ruta 30; avdrag i ruta 48 är ogiltigt. Vid skatterevision återkrävs ingående moms + skattetillägg.

**Rätt.** Säljaren fakturerar 4 000 kr utan moms med hänvisning till 16 kap. 13 § ML. Köparens bokföring: Debet **4425** Inköpta tjänster Sverige omvänd 25 % 4 000 / Kredit **2440** Leverantörsskulder 4 000; samtidigt Debet **2647** Ingående moms omvänd 1 000 / Kredit **2617** Utgående moms omvänd 1 000. Momsdeklaration: beskattningsunderlag i ruta 24, utgående i ruta 30, ingående i ruta 48. Nettot mot Skatteverket är noll vid full avdragsrätt, men måste redovisas. Lagref: 16 kap. 13 § och 17 kap. 24 § ML (2023:200).

### 5.2 ROT-faktura konteras utan delning mellan kund och Skatteverket, eller ROT räknas på materialdelen

**Fel.** Hela fakturan (arbete + material + moms) bokas på 1510 Kundfordringar; när Skatteverket utbetalar bokas det som ny intäkt på 3010, dubbelintäkt. Eller: bokföraren räknar 30 % ROT på hela fakturan inklusive material: för stor begäran om utbetalning leder till delvist avslag och korrigeringsfaktura mot kund.

**Rätt.** Exempel: arbete 24 500 + material x + moms 25 %; ROT-grund = endast arbete; reduktion 30 % × 24 500 = 7 350 (eller 50 % × 24 500 = 12 250 under 2025-05-12 till 2025-12-31). Vid fakturering: Debet 1511 (kundens del exkl. ROT) / Debet **1513** Kundfordringar, delad faktura (ROT-del) / Kredit 2611 (utgående moms 25 %) / Kredit 3011 (arbete) / Kredit 3041 (material). Vid kundens betalning: Debet 1930 / Kredit 1511. Vid Skatteverkets utbetalning: Debet 1930 / Kredit **1513**: saldot på 1513 ska gå mot noll. Lagref: 67 kap. 11-19 §§ IL; lag 2009:194 §§ 6-12. Se `references/rot-faktura-exempel.md` för komplett verifikationsexempel.

### 5.3 Pågående arbeten saknas eller felklassificeras vid bokslut

**Fel.** K3-bolag med entreprenader till fast pris periodiserar inte: endast fakturerat ligger i resultatet, vinster skjuts framåt eller dolda förluster. Eller: K2-bolag med alternativregeln glömmer bruttoredovisa per uppdrag och nettar fel uppdrag mot varandra. Eller: förskott från beställare hamnar på 2420 i stället för 2450 vid PoC-redovisning, vilket bryter mot BR-uppställningen.

**Rätt: K3 huvudregeln/PoC.** Vid bokslut bokas upparbetad-men-ej-fakturerat: Debet **1620** Upparbetad men ej fakturerad intäkt / Kredit eget intäktskonto i 30-/31-serien för uppdragsintäkt. Om beställaren betalat mer än upparbetat: Debet bank / Kredit **2450** Fakturerad men ej upparbetad intäkt. Befarad förlust: Debet **6330** / Kredit avsättning 2220. Lagref: BFNAR 2012:1 K3 punkt 23.18-23.32; ÅRL 4 kap. 10 §.

**Rätt: K2/alternativregeln (färdigställandemetoden).** Aktivera nedlagda utgifter: Debet **1471** / Kredit **4970**. À conto-fakturering: Debet 1510 / Kredit **2431** Pågående arbeten, fakturering (eller 1478 i tillgångsklass beroende på saldo). Bruttoredovisas per uppdrag (Srf U 14). För räkenskapsår som inleds efter 2025-12-31 är kvittning mellan uppdrag uttryckligen förbjuden (BFN-beslut 2025-06-16). Lagref: BFNAR 2016:10 K2 punkt 6.13-6.26; 17 kap. 23, 26, 27 §§ IL.

## 6. Öppna frågor och osäkerheter

Brukstexten i ursprungsuppgiften hade flera fel som denna skill rättar: K3 är **BFNAR 2012:1** inte 2017:1; **1478** är "Pågående arbeten, fakturering" inte "Förskott till leverantörer" (det senare är 1480/1489); **6541** och **7560** finns inte i BAS 2025; **7210** är tjänstemän, kollektivanställda är **7010**; **3232** existerar inte (ROT-fordran går via 1513); **5614** är vakant; den nya ML (2023:200) använder "omvänd betalningsskyldighet" inte "omvänd skattskyldighet" (terminologisk ändring, materiellt oförändrad). HFD-praxis 2020-2026 specifikt på omvänd byggmoms, pågående arbeten och kontrollavgift är **tunn**: området regleras främst genom Skatteverkets ställningstaganden och kammarrätts-domar; revisor bör verifiera vid behov i JUNO/Karnov. Skatteverkets ställningstaganden om ROT-gränsfall 2022-2026 är inte uttömmande täckta här: konsultera `skatteverket.se/rattsligvagledning` listan "Ställningstaganden: Rot- och rutarbete". AB 25 och ABPU 25 förväntas från BKK sommaren 2026: verifiera om de har ikraftträtt och om garantitiderna ändras. ROT-subventionsgraden 50 % avser perioden 2025-05-12 till 2025-12-31; vid ärenden från 2026 verifiera att återgång till 30 % har skett enligt plan. SNI 2007 användes i SCB:s äldre indelning: SCB har 2025 migrerat till SNI 2025 där t.ex. takarbeten flyttats från 43.91 till 43.41; denna skill bygger på SNI 2007 enligt uppgift, men vid integration mot moderna SCB-tjänster kan kodmappning behövas. Verifiera alltid lokala kontoplansavvikelser: företag lägger ofta upp egna underkonton i 1470-/2430-/4600-/4970-serierna.


---

## Loadable references

The reference files named above are NOT included in this body. When a question genuinely needs that depth, load the specific one on demand with `nonox_load_skill`, and only then:

- `references/kollektivavtal.md` → `nonox_load_skill("vertical/bygg-hantverk/kollektivavtal")`: Kollektivavtal per sub-vertikal inom SNI 41-43
- `references/momsregler.md` → `nonox_load_skill("vertical/bygg-hantverk/momsregler")`: Omvänd betalningsskyldighet inom byggsektorn: fördjupning
- `references/pagaende-arbeten.md` → `nonox_load_skill("vertical/bygg-hantverk/pagaende-arbeten")`: Pågående arbeten (K3, K2, IL): flödesexempel
- `references/praxis.md` → `nonox_load_skill("vertical/bygg-hantverk/praxis")`: HFD-domar och Skatteverkets ställningstaganden 2020-2026: bygg-vertikalen
- `references/rot-faktura-exempel.md` → `nonox_load_skill("vertical/bygg-hantverk/rot-faktura-exempel")`: ROT-fakturering enligt fakturamodellen: flöde och kontering
$nx$::text WHERE id = 'vertical/bygg-hantverk' AND md5(body::text) = '261617bad84a3911ec8e18cd4efccb4a';
UPDATE agent_atom_registry SET body = $nx$---
name: swedish-tax-planning
description: >
  Swedish corporate tax planning (skatteplanering AB) for aktiebolag and fåmansbolag. Scope: AB only; for enskild firma tax planning use swedish-ef-skatteplanering. Covers periodiseringsfond, överavskrivningar, koncernbidrag, 3:12-reglerna (gränsbelopp, löneunderlag, K10, 2026 reform), kapitalförsäkring i bolagskontext, ränteavdragsbegränsningar (EBITDA/N9), lön vs utdelning optimization, and tool interaction strategy. Trigger on ANY Swedish corporate tax planning question: "skatteplanering", "periodiseringsfond", "överavskrivningar", "koncernbidrag", "3:12", "fåmansbolag", "gränsbelopp", "K10", "löneunderlag", "kapitalförsäkring i bolaget", "ränteavdrag", "lön eller utdelning", "minimera skatt AB", "obeskattade reserver", "utdelningsutrymme", or questions about minimizing tax in a Swedish AB. Handles planning logic, not year-end booking mechanics (use swedish-year-end-closing for that).
---

# Swedish Tax Planning for Aktiebolag (Skatteplanering AB)

This skill covers the **planning and optimization logic** for Swedish corporate taxation. It is distinct from the year-end closing skill (which handles booking mechanics) and the VAT skill (which handles moms). The focus here is on how to use tax deferral and rate arbitrage tools to minimize the effective tax burden for AB owners.

**Scope**: this skill is **AB-only**. For tax planning in enskild firma (sole proprietorship), including räntefördelning, expansionsfond, EF-specific periodiseringsfond rules (30% / no schablonintäkt / never booked), egenavgifter, kvittning av underskott, inkomstuppdelning i familj, and ackumulerad inkomst, use the sister skill `swedish-ef-skatteplanering`. The mechanisms differ fundamentally between the two entity types, and this skill does not cover EF-specific rules.

## Key base figures (update annually)

| Parameter | 2024 | 2025 | 2026 |
|-----------|------|------|------|
| Bolagsskatt | 20.6% | 20.6% | 20.6% |
| IBB | 76,200 | 80,600 | 83,400 |
| PBB | 57,300 | 58,800 | 59,200 |
| SLR (30 Nov prior year) | 2.62% | 1.96% | 2.55% |
| Arbetsgivaravgifter | 31.42% | 31.42% | 31.42% |

## Reference files

Read the relevant file(s) based on the user's question:

- **`references/periodiseringsfond.md`** -- IL 30 kap, 25% cap, 6-year reversal, schablonintäkt, BAS accounts, pitfalls
- **`references/overavskrivningar.md`** -- IL 18 kap, 30-regeln vs 20-regeln, direktavdrag, BAS accounts, interaction with periodiseringsfond
- **`references/koncernbidrag.md`** -- IL 35 kap, >90% ownership, öppna vs dolda, BAS accounts, underskottsspärr
- **`references/312-regler.md`** -- IL 56-57 kap, fåmansbolag definition, gränsbelopp (förenklingsregeln/huvudregeln), löneunderlag, sparat utdelningsutrymme, K10, 2026 reform
- **`references/kapitalforsakring.md`** -- KF for AB, avkastningsskatt mechanics, BAS accounts, uttag accounting, KF vs direktägande vs näringsbetingade andelar
- **`references/ranteavdragsbegransningar.md`** -- IL 24 kap, EBITDA 30%, förenklingsregeln 5 MSEK, riktade regler, carry-forward, N9-blankett
- **`references/strategy-and-interactions.md`** -- Year-end sequencing, lön vs utdelning optimization, tool interactions, Skatteverket audit triggers, skatteflyktslagen

## How to use this skill

When a user asks a tax planning question:

1. Identify the specific tool(s) involved (periodiseringsfond, 3:12, etc.)
2. Read the relevant reference file(s)
3. Answer with specific IL chapter/section references, BAS accounts, and current thresholds
4. Flag the 2026 3:12 reform changes when relevant to the question
5. Always distinguish between items booked in räkenskaperna vs items only in deklarationen
6. When the question spans multiple tools, read `references/strategy-and-interactions.md` for sequencing and interaction effects

## Critical distinctions

- **Periodiseringsfond for AB** must be booked as obeskattad reserv (formellt samband). For enskild firma, it is only in deklarationen. This skill covers AB.
- **Överavskrivningar** create obeskattade reserver (BAS 2150). Do NOT confuse with periodiseringsfond (BAS 2110-2139).
- **3:12-reglerna** apply to the physical person (delägare), not the company. The K10 is filed with INK1, not INK2.
- **Kapitalförsäkring**: the AB does NOT pay avkastningsskatt on a Swedish KF. The insurance company does. The AB only books insättningar/uttag. Uttag (K2 8.4C/11.13A, räkenskapsår from 2026): intäkt up to the unrecognised värdeökning; only the excess reduces 1385. No skattefri grundnivå for AB (IL 42:45-49 applies to fysiska personer only).
- **Ränteavdragsbegränsningar**: förenklingsregeln 5 MSEK applies per intressegemenskap, not per bolag.

## Boundary with other skills

| Question type | Use this skill | Use other skill |
|--------------|----------------|-----------------|
| "How much periodiseringsfond should I set aside?" | Yes | |
| "How do I book periodiseringsfond?" | | swedish-year-end-closing |
| "Should I take lön or utdelning?" | Yes | |
| "What VAT code for EU services?" | | swedish-vat |
| "What is the deadline for årsredovisning?" | | swedish-year-end-closing |
| "Should my enskild firma use räntefördelning or expansionsfond?" | | swedish-ef-skatteplanering |
| "How do I minimize total tax on 2 MSEK profit?" | Yes | |

---

## Loadable references

The reference files named above are NOT included in this body. When a question genuinely needs that depth, load the specific one on demand with `nonox_load_skill`, and only then:

- `references/312-regler.md` → `nonox_load_skill("horizontal/swedish-tax-planning/312-regler")`: 3:12-reglerna (Fåmansbolag Dividend Taxation)
- `references/kapitalforsakring.md` → `nonox_load_skill("horizontal/swedish-tax-planning/kapitalforsakring")`: Kapitalförsäkring i bolagskontext
- `references/koncernbidrag.md` → `nonox_load_skill("horizontal/swedish-tax-planning/koncernbidrag")`: Koncernbidrag (Group Contributions)
- `references/overavskrivningar.md` → `nonox_load_skill("horizontal/swedish-tax-planning/overavskrivningar")`: Överavskrivningar (Accelerated Depreciation)
- `references/periodiseringsfond.md` → `nonox_load_skill("horizontal/swedish-tax-planning/periodiseringsfond")`: Periodiseringsfond (Tax Allocation Reserve)
- `references/ranteavdragsbegransningar.md` → `nonox_load_skill("horizontal/swedish-tax-planning/ranteavdragsbegransningar")`: Ränteavdragsbegränsningar (Interest Deduction Limitations)
- `references/strategy-and-interactions.md` → `nonox_load_skill("horizontal/swedish-tax-planning/strategy-and-interactions")`: Strategy, Interactions, and Optimization
$nx$::text WHERE id = 'horizontal/swedish-tax-planning' AND md5(body::text) = '03549cb26cd9efeb7b6f7e40194ba1ac';
UPDATE agent_atom_registry SET body = $nx$---
id: modifier/holding-ab
tier: modifier
title: "Holdingbolag (rena ägar-/förvaltningsbolag)"
description: >
  Modifier for Swedish holding-aktiebolag (typiskt SNI 64.20): rena ägar-/förvaltningsbolag utan operativ omsättning vars resultat domineras av utdelning, koncernbidrag, ränteintäkter på koncerninterna lån och kapitalvinst på näringsbetingade andelar. Aktivera när AB:t har BAS 1310/1312/1330 dominerande i balansen utan 3xxx-omsättning, eller när transaktionerna rör näringsbetingade andelar (IL 24 kap 32-42 §§), koncernbidrag (IL 35 kap), ränteavdragsbegränsning (IL 24 kap 16-29 §§), aktieägartillskott, skalbolag, kupongskatt, holdingbolags momsavdrag eller kvalificerade andelar 3:12. Trigga även utan "holding-AB"-formuleringen: moderbolag, dotterbolag, koncern, förvärvsbolag, M&A-moms, reavinst på dotterbolagsförsäljning eller utdelning från dotter indikerar att modifern ska laddas. Påverkas av HFD 2023 ref. 41 (Volvo), HFD 2024 ref. 18 (Lamiflex), prop. 2025/26:20 (ränteavdrag) och SFS 2025:1361 (3:12).
sni_prefixes: ["64.20"]
trigger_signals:
  ownership: "holding_structure"
  text_patterns:
    - "näringsbetingade andelar"
    - "koncernbidrag"
    - "utdelning dotterbolag"
    - "aktieägartillskott"
    - "ränteavdragsbegränsning"
    - "kapitalförsäkring"
    - "kupongskatt"
    - "underprisöverlåtelse"
    - "skalbolag"
    - "management fee dotterbolag"
  bas_account_signals:
    - "1310"
    - "1312"
    - "1318"
    - "1330"
    - "1385"
    - "1662"
    - "2093"
    - "2860"
    - "8012"
    - "8022"
    - "8072"
    - "8820"
    - "8830"
estimated_tokens: 11000
version: 1
---

# Holding-AB (SNI 64.20): vertikalskill

## 1. När denna skill används

Aktivera när bolaget saknar operativ omsättning (3xxx ≈ 0) och resultatet drivs av 80xx-poster (utdelning från dotter, koncernbidrag, reavinst på andelar, ränta från koncernföretag). Typiskt: enmans-/familjeägt holding över ett eller flera operativa dotterbolag, PE-portföljbolag, eller styrnod i koncerntopp. **Avgränsa mot:** rent investmentföretag (IL 39 kap, kapitalförvaltning för fysiska delägare via värdepappersportfölj, SNI 64.30/64.99, ej koncernbidragsberättigat enligt 35 kap 3 § p. 1); operativt moderbolag med egen omsättning och central stab (faktiska 3xxx-intäkter, fallet faller i branschskill för operativ verksamhet, denna skill används sekundärt för koncernkonton). Skatterättsligt finns ingen särkategori "holding-AB": alla regler nedan är allmänna AB-regler som i praktiken nästan uteslutande aktualiseras för holdingstrukturer.

## 2. Typiska arbetsflöden

**Fakturering:** oftast ingen. Om aktiv förvaltning: månads-/kvartalsvis management fee till dotterbolag (25 % moms, konto 3740 eller motsv. omsättningskonto, motkonto 1510 mot dotter). **Värden måste vara armlängdsmässiga (IL 14 kap 19 §) och tjänsterna faktiskt utförda**: proforma management fee underkänns för både moms (HFD 2024 ref. 34 II) och inkomstskatt. Hyresfakturor om holdingen äger driftsfastighet och hyr ut till dotter (Marle Participations C-320/17 ger momsavdragsrätt).

**Kostnadsrytm:** revisorsarvode (årligen), redovisningsbyrå (löpande), juridisk rådgivning (oregelbundet), M&A-kostnader vid förvärv/avyttring (klumpsummor), finansiella kostnader på förvärvslån (löpande). M&A-moms är momsskillens kärnfråga (sektion 4a).

**Avstämning:** månadsvis avstämning av koncerninterna mellanhavanden (1660-1662 ↔ 2860-2862; 1320 ↔ motpartens 2353; 8260/8462 ↔ motpartens räntepost). Kvartalsvis upprättande av underlag för koncernredovisning om sådan ska upprättas (mindre koncern undantagen, ÅRL 7 kap 3 §, gränsvärden 50 anställda / 40 MSEK balansomslutning / 80 MSEK nettoomsättning per 2026, oförändrade trots SOU 2023:34). Årlig nedskrivningsprövning av andelar (ÅRL 4 kap 5 §; K3 27.3-27.13 indikatorbedömning; K2 19.8 schablon "lägsta av 25 000 kr eller 10 % av EK").

**Lön:** typiskt ingen löpande lön. Styrelsearvode bokförs på 7240/7510. Om ägaren tar lön via holdingen för att uppnå **löneuttagskrav slopas dock från 2026** (IL 57 kap 19 § upphävd via SFS 2025:1361): strategin "lön i holding för 3:12-utrymme" är delvis överspelad; löneunderlaget från dotterbolagens anställda räknas in i moderbolagets gränsbelopp (57 kap 16 §, civilrättslig dotterföretagsdefinition).

## 3. BAS 2025-konton för holding-AB

Verifierat mot bas.se/kontoplaner/bas-2025. Ingen ändring i koncern-/holding-relevanta konton mellan BAS 2024 och BAS 2025; reformerna i BAS 2025 avser endast moms-formulering, delägarlån (1360/1369/1685) och periodiseringsfondsår (2126/2136 ny, 2127/2137 borttagna).

| BAS 2025 | Officiellt namn | Holding-AB-specifik användning |
|---|---|---|
| **1310** | Andelar i koncernföretag | Samlingskonto. Vid första förvärv av dotter: D 1310 mot K likvida. |
| **1312** | Aktier i onoterade svenska koncernföretag | **Det dominerande tillgångskontot** i typisk svensk holding. |
| **1314** | Aktier i onoterade utländska koncernföretag | Onoterat utländskt dotter (LP, GmbH, Ltd). |
| **1318** | Ackumulerade nedskrivningar av andelar i koncernföretag | Krediteras vid bestående värdenedgång; ackumulerat mot 1310-serien. |
| **1320** | Långfristiga fordringar hos koncernföretag | Reverslån till dotter > 12 mån (cash pool, förvärvsfinansiering). |
| **1330** | Andelar i intresseföretag, gemensamt styrda företag och övriga företag som det finns ett ägarintresse i | 20-50 % ägande utan koncernrelation. |
| **1336** | Andelar i övriga företag som det finns ett ägarintresse i | < 20 % strategiskt ägande (ej ren finansiell placering). |
| **1338** | Ackumulerade nedskrivningar av andelar i intresseföretag … | Nedskrivningskonto 1330-gruppen. |
| **1350** | Andelar och värdepapper i andra företag | Långsiktig portfölj utan ägarintresse (passiv placering). |
| **1380** | Andra långfristiga fordringar | Övriga reverser, depositioner, ej värdepapper. |
| **1385** | Kapitalförsäkring | Standardkontot för KF i holding (premiumvärdet, anskaffningsvärdesmetod enligt RedR 9). |
| **1660** | Kortfristiga fordringar hos koncernföretag | Samlingskonto. Motkonto vid mottaget koncernbidrag innan reglering. |
| **1662** | Kortfristiga fordringar hos dotterföretag | **Centralt i moder**: fordran på dotter för utdelning/koncernbidrag innan kontant reglering. |
| **2093** | Erhållna aktieägartillskott | I bolaget som tar emot tillskott. Klassificeras under fritt eget kapital. |
| **2350** | Andra långfristiga skulder till kreditinstitut | Bankfinansierat förvärvslån > 12 mån. |
| **2860** | Kortfristiga skulder till koncernföretag | Motkonto i givande bolag för lämnat koncernbidrag (D 8830 / K 2860). |
| **2862** | Kortfristiga skulder till dotterföretag | I moder om kortfristig skuld nedåt. |
| **8010 / 8012** | Utdelning på andelar i koncernföretag / dotterföretag | **Huvudintäktskontot.** Krediteras mot 1662/likvida. |
| **8020 / 8022** | Resultat vid försäljning av andelar i koncernföretag / dotterföretag | Reavinst/-förlust på dotterbolagsförsäljning. **Vinst skattefri, förlust ej avdragsgill** (IL 25 a kap 5 §). |
| **8070 / 8072** | Nedskrivningar av andelar i och långfristiga fordringar hos koncernföretag / dotterföretag | **Bokföringsmässigt avdragsgill, skattemässigt ej** för andelar (skattemässig justering i INK2 ruta 4.7 b). |
| **8080 / 8082** | Återföringar av nedskrivningar … / dotterföretag | Reversering enl. ÅRL 4 kap 5 § 3 st / K3 27.13. |
| **8260 / 8262** | Ränteintäkter från långfristiga fordringar hos koncernföretag / dotterföretag | Ränta på 1320-reverser. Måste vara armlängdsmässig (IL 14 kap 19 §). |
| **8460 / 8462** | Räntekostnader till koncernföretag / dotterföretag | Speglar motpartens 8260/8262. **Avdragsrätt prövas mot IL 24 kap 18-19 §§ + 21-29 §§.** |
| **8820** | Erhållna koncernbidrag | Krediteras mot 1662/likvida i mottagande bolag. Bokslutsdisposition. |
| **8830** | Lämnade koncernbidrag | Debiteras mot 2860/likvida i givande bolag. Bokslutsdisposition. |
| **2091** | Balanserad vinst eller förlust | Ackumulerade utdelningsbara medel, typiskt stor post i etablerad holding. |
| **2098** | Vinst eller förlust från föregående år | Föregående års resultat före stämmobeslut. |

**Vanliga BAS-felval i holding-AB** (sett i Fortnox/Visma/Bokio-data): 8423 används felaktigt för "ränta till koncern": det är ränta på skattekontot; korrekt är **8460/8462**. 8077 används felaktigt som "återföring nedskrivning": det är *nedskrivning av lån till dotter*; återföring av nedskrivning av aktier i dotter är **8082**. 1380 används felaktigt för "långfristiga värdepappersinnehav": det är **1350** (1380 = övriga långfristiga fordringar).

## 4. Reglerande särfall: högsta värdedensiteten

### 4a. Moms: när är holdingbolaget skattskyldigt?

**Lagrum:** ML (2023:200), ikraft 2023-07-01 (ersätter ML 1994:200). Materiella regler oförändrade för holdingbolag. **4 kap 2 § ML** definierar beskattningsbar person (motsv. art. 9.1 momsdirektivet). **13 kap 6 § ML** reglerar avdrag (motsv. art. 168). **4 kap 7-14 §§ ML** reglerar mervärdesskattegrupp (motsv. gamla 6 a kap ML 1994:200).

**Tre lägen:**

| Profil | Status | Avdragsrätt |
|---|---|---|
| Passivt holding: enbart andelsinnehav, ingen fakturering till dotter | Ej beskattningsbar person (C-60/90 Polysar; C-28/16 MVM; HFD 2024 ref. 34 II) | **Noll.** Ingående moms bokförs som kostnad (inkl. moms på 6420 Revisor, 6530 Juridik, M&A-kostnader). |
| Aktivt holding: fortlöpande momspliktig management fee, hyresupplåtelse, IT/HR/ekonomi-tjänster mot ersättning till dotter (eller dotterdotter, HFD 2024 ref. 18 Lamiflex) | Beskattningsbar person (C-142/99 Floridienne; C-320/17 Marle) | **Full**, även på M&A-kostnader och försäljningskostnader om de inte övervältras på köparen (HFD 2023 ref. 41 Volvo AB; C-16/00 Cibo). |
| Blandat: vissa dotter aktiva, andra passiva, eller även PE-investeringsverksamhet | Delvis beskattningsbar | **Proportionell efter skälig grund** (Sonaecom C-42/19 p. 47; KRNG mål 5919-5220-23 efter återförvisning HFD 2023 ref. 41). |

**M&A-kostnader vid förvärv:** avdragsrätt förutsätter **avsikt vid förvärvstillfället** att aktivt förvalta målbolaget (C-16/00 Cibo; HFD 2024 ref. 18). Avbrutet förvärv: avdrag kvarstår om avsikt styrkt (Ryanair C-249/17; Sonaecom C-42/19) men **faktisk skattefri användning av kapitalet (t.ex. lån vidare till koncern) går före ursprunglig avsikt** (Sonaecom p. 53-69).

**Försäljningskostnader vid avyttring av dotter:** undantagen finansiell tjänst enl. 10 kap 33 § ML. Direkt hänförliga kostnader ej avdragsgilla (C-4/94 BLP). Men: HFD 2023 ref. 41 fastslår att kostnader vid avyttring är **allmänna omkostnader** med full avdragsrätt om syftet är att effektivisera kvarvarande verksamhet och kostnaderna inte övervältras på köparen.

**Mervärdesskattegrupp (4 kap 7-14 §§ ML):** kräver (a) endast deltagare under FI-tillsyn med finansiella/försäkringsundantagna tjänster eller kommissionärsförhållande (4 kap 8 §); (b) svenskt fast etableringsställe (4 kap 9 §; jfr Skandia C-7/13, Danske Bank C-812/19); (c) alla tre samband: finansiellt + ekonomiskt + organisatoriskt (4 kap 10 §). **Passivt holding kan inte ingå** (är ej beskattningsbar person). Sällsynt utanför bank/försäkring.

**Management fee-prissättning:** efter **C-808/23 Högkullen (3 juli 2025)** och **HFD 2026-01-27 mål 3217-21** kan Skatteverket inte schablonmässigt omvärdera management fee till självkostnadsbas. Koncerninterna förvaltningstjänster är **inte ett enda odelbart tillhandahållande**; marknadsvärde ska bestämmas per tjänst med jämförbar marknadstransaktion som första metod (8 kap ML; art. 80 momsdirektivet). Skatteverkets ställningstagande 190430 (dnr 202 195456-19/111) om självkostnadsmetod är överspelat i sin schablonmässiga del. Sexåriga omprövningsbara perioder bör granskas.

**Skatteverket Rättslig vägledning:** "Holdingbolag: avdragsrätt för mervärdesskatt" (dnr 202 377677-17/111, uppdaterad 2024-03-21 efter HFD 2024 ref. 18): `skatteverket.se/rattsligvagledning/365766.html`.

### 4b. Bokföring: andelsvärdering, tillskott, koncernbidrag

**Andelar i koncern/intresse, anskaffningsvärdemetoden:** ÅRL 4 kap 3 § + K2 BFNAR 2016:10 kap 11, 19 / K3 BFNAR 2012:1 kap 11. **Kapitalandelsmetoden får inte användas i juridisk person under K3** (endast i koncernredovisning, K3 14.3-14.5). Under K2 är kostnadsmetoden enda alternativet.

**Nedskrivning:**
- **K2 (19.8):** schablonregel: nedskrivning krävs om värdet understiger redovisat värde med mer än det lägsta av **25 000 kr eller 10 % av eget kapital vid årets ingång**. Värde noll → alltid ned till noll.
- **K3 (kap 27):** **återvinningsvärde = max(nyttjandevärde, verkligt värde − försäljningskostnader)**. Nedskrivning till återvinningsvärde när detta understiger redovisat värde. Reversering tillåten (27.13), utom för goodwill.
- ÅRL 4 kap 5 § 2 st: finansiell anläggningstillgång *får* skrivas ned till lägre värde på balansdagen även om värdenedgången inte är bestående (lägsta värdets princip).
- **Skatterättsligt:** nedskrivning av andelar är **ej avdragsgill** om andelarna är näringsbetingade (justeras i INK2 ruta 4.7 b "Bokförda kostnader som ej ska dras av"). Återföring av sådan nedskrivning är **ej skattepliktig** (4.5 b).

**Aktieägartillskott, ovillkorat:**
- **Givaren:** D 1310/1312 (ökar anskaffningsvärdet på andelarna, K2 19.5; K3 11.10-11.12) / K likvida eller 2860. Skattemässigt: ökar omkostnadsbeloppet vid framtida avyttring (44 kap 14 § IL).
- **Mottagaren:** D likvida / K **2093 Erhållna aktieägartillskott** (fritt eget kapital). Skattefritt.
- Återbetalning = vinstutdelning (kräver utdelningsbara medel, ABL 17-18 kap; utdelningsbeskattas hos ägaren).

**Aktieägartillskott, villkorat:**
- **Givaren:** D 1380 (fordran, inte ökning av andelsvärde) / K likvida. Förlust avdragsgill om verklig och definitiv (RÅ 2008 ref. 24), inte fångad av aktiefållan i 48 kap 26 § IL.
- **Mottagaren:** identiskt med ovillkorat (K 2093).
- Återbetalning skattefri hos givaren intill omkostnadsbeloppet (RÅ 1988 ref. 65; RÅ 2009 ref. 41).
- **Omvandling villkorat → ovillkorat = avyttring** skattemässigt (RÅ 2009 ref. 41).
- **NY REGEL från räkenskapsår 2026:** Utfästelse om tillskott måste lämnas **senast på balansdagen** för att tillskottet ska redovisas på det året (BFN beslut 2025-06-16; tidigare regel om utfästelse mellan balansdag och årsredovisningens upprättande borttagen).
- BFN U 97:2 är **upphävt** och inarbetat i K2/K3.

**Koncernbidrag, redovisning:**
- **Givare:** D 8830 Lämnade koncernbidrag / K 2860 alt. likvida.
- **Mottagare:** D 1660/1662 alt. likvida / K 8820 Erhållna koncernbidrag.
- Klassificeras som **bokslutsdisposition** i RR (under finansiella poster, efter resultat efter finansiella poster). Alternativ redovisning direkt mot fritt eget kapital är tillåten enligt RFR 2 för noterade men i icke-noterad K3-miljö är 8820/8830 standard. K2 har enbart bokslutsdispositionsalternativet.
- **Civilrättsligt krav:** koncernbidrag = värdeöverföring enl. ABL 17 kap 1 § + 3 § (beloppsspärr + försiktighetsregel). Kräver formellt beslut (oftast bolagsstämma); styrelseyttrande enl. ABL 18 kap 4 § är obligatoriskt och kan inte avtalas bort (NJA 2015 s. 359; HD T 5171-23, 2024).

**Koncernredovisning ÅRL 7 kap:** mindre koncerner undantagna (7 kap 3 §). **Gränsvärden 2026 (oförändrade): 50 anställda / 40 MSEK balansomslutning / 80 MSEK nettoomsättning**: koncern är "större" om mer än ett av villkoren uppfyllts två räkenskapsår i följd. Interna fordringar/skulder elimineras vid mätning. Subkoncern: 7 kap 2 § ger undantag om EES-moder upprättar konsoliderad redovisning enligt direktiv 2013/34/EU. **K2 förbjuder koncernredovisning** (BFNAR 2016:10 p. 1.1): holding som är moder i större koncern måste tillämpa K3.

**Kapitalförsäkring i holding-AB:** FAR RedR 9. Anskaffningsvärdesmetoden: premier bokförs som finansiell anläggningstillgång (1385); löpande värdestegring redovisas inte. Uttag intäktsförs som finansiell intäkt (8350 alt.). Avkastningsskatt enl. AvPL (skattepliktig i bolaget, ej moms). **NY REGEL 2026:** särskild löneskatt på pensionsåtagande säkerställt av KF beräknas på KF:s marknadsvärde om detta överstiger åtagandets redovisade värde (K2 16.17, K3 28.12A, BFN-ändring 2025-06-16).

### 4c. Inkomstskatt: kärnan av denna skill

**Näringsbetingade andelar, IL 24 kap 32-42 §§** (SFS 2003:224 ikraft 2003-07-01; numrering ändrad SFS 2018:1206 ikraft 2019-01-01):
- **24 kap 32 § IL**, Definition: andel i AB/ek.för. ägd av svenskt AB som ej är investmentföretag, motsvarande EES-bolag, m.fl.
- **24 kap 33 § IL**, Villkor (kapitaltillgång + ett av): (a) **onoterad andel** automatiskt näringsbetingad (inget röst-/innehavskrav); (b) marknadsnoterad andel kräver **≥ 10 % av rösterna**; (c) andel betingad av rörelse hos ägaren eller närstående företag.
- **24 kap 35 § IL**: Utdelning på näringsbetingad andel tas inte upp till beskattning.
- **24 kap 40 § IL**: Marknadsnoterad andel måste ha innehafts **≥ 1 år** vid utdelnings-/avyttringstillfället. Onoterad har inget innehavskrav.

**Kapitalvinst, IL 25 a kap:**
- **25 a kap 5 § IL**: Kapitalvinst på näringsbetingad andel tas inte upp; **kapitalförlust är aldrig avdragsgill** (med smala undantag i 5 § 2 st).
- **25 a kap 19 § IL**: Avdragsförbud för förlust på tillgång vars underliggande tillgång är näringsbetingad andel. **HFD 2023 ref. 1**: gäller inte kapitalförlust på köpeskillingsrevers som uppkommit vid tidigare avyttring av näringsbetingade andelar (fordringen är inte själv underliggande näringsbetingad andel).

**Skalbolagsregler, IL 25 a kap 9-18 §§ + SFL 27 kap 2 §:**
- **25 a kap 9 §**: Vid avyttring av andel i skalbolag (eller återköp enl. 18 §) bortfaller skattefriheten: hela ersättningen tas upp som kapitalvinst.
- Skalbolagsdefinition: marknadsvärdet av likvida tillgångar > **jämförelsebeloppet** (halva ersättningen vid avyttring av samtliga andelar).
- **25 a kap 12 § "ventilen"**: undantag om väsentligt inflytande inte går över eller särskilda skäl föreligger (skatten betalas, koncernbidragsrätt köpare/säljare).
- **Skalbolagsdeklaration:** inom **60 dagar** från avyttring (SFL 27 kap 4 §); säkerhet för slutlig skatt kan krävas.

**Koncernbidrag, IL 35 kap:**
- **35 kap 1 § IL**: Avdrag hos givare, intäkt hos mottagare; **värdeöverföring senast på inkomstdeklarationsdagen** (kodifierat SFS 2016:1239 ikraft 2017-01-01).
- **35 kap 2 § IL**: Moderföretag = svenskt AB/ek.för./sparbank/öms.försäkr./skattepliktig stiftelse-ideell förening som äger **> 90 %** av dotter.
- **35 kap 2 a § IL**: EES-bolag som motsvarar svenskt jämställs om skattskyldigt i Sverige för verksamheten (svensk filial).
- **35 kap 3 § IL**, Förutsättningar: ej privatbostadsföretag/investmentföretag; öppen redovisning; **dotter helägt under hela båda bolagens beskattningsår** (eller sedan verksamhet inleddes); mottagare ej hemvist utanför Sverige enligt skatteavtal; vid DF→MF: utdelning från DF får inte vara skattepliktig hos MF.
- **35 kap 4-6 §§**: Slussning mellan systerbolag via MF; fusionsregel.
- **Civilrättslig grund:** ABL 17 kap 1 § + 3 § (beloppsspärr + försiktighetsregel); ABL 18 kap 4 § styrelseyttrande obligatoriskt (NJA 2015 s. 359; HD T 5171-23, 2024).

**Ränteavdragsbegränsning, IL 24 kap (SFS 2018:1206, ikraft 2019-01-01):**

Generell EBITDA-regel:
- **24 kap 21 § IL**, Tillämpningsområde: jur. pers. och svenska HB (HB med enbart fysiska ägare undantagna).
- **24 kap 23 § IL**: Negativt räntenetto = avdragsgilla ränteutgifter − skattepliktiga ränteinkomster.
- **24 kap 24 § IL**: **30 % av avdragsunderlag** (resultat före ränta, skatt, av- och nedskrivningar = "skattemässigt EBITDA"). Förenklingsregel 3 st: **5 MSEK** av negativt räntenetto får alltid dras av (per intressegemenskap; vid tillämpning får inget kvarstående räntenetto sparas).
- **24 kap 26 § IL**: Carry forward **6 år**.
- **24 kap 27-29 §§**: Beräkning, ägarförändringseffekter.

Riktade regler (koncerninterna lån), IL 24 kap 16-20 §§:
- **24 kap 18 § 1 st**: Avdragsrätt om mottagaren hör hemma inom EES eller beskattas ≥ 10 % (tioprocentsregeln).
- **24 kap 18 § 2 st "undantagsregeln"**: Ej avdrag om skuldförhållandet **uteslutande eller så gott som uteslutande** uppkommit för väsentlig skatteförmån.
- **24 kap 19 § "förvärvsregeln"**, Skuld för koncerninternt förvärv av delägarrätt: avdrag bara om förvärvet är **väsentligen affärsmässigt motiverat** (organisatoriska skäl räcker ej, HFD 2022 ref. 49).
- **EU-rätt:** **C-484/19 Lexel (20 jan 2021)** underkände 2013 års undantagsregel; **HFD 2021 ref. 68** underkände 2019 års lydelse på samma grund; **HFD 2024 ref. 6 (22 jan 2024)** underkände 24 kap 19 § (förvärvsregeln) som EU-rättsstridig när koncernbidragsrätt funnits om båda bolagen varit svenska.
- **2026 års reform:** prop. 2025/26:20 (bet. SkU8): ny **24 kap 19 a § IL** för skuldförhållanden inom EES; omformulerade 18 § 2 st och 19 §; ikraft 2026-01-01.

**Kupongskatt, KupL (1970:624):**
- **5 §**: 30 % på utdelning till begränsat skattskyldig fysisk/jur. person; reduceras genom skatteavtal (vanligen 15 %, 5 % eller 0 %).
- **4 § 5 st**, Undantag enligt moder/dotterbolagsdirektivet 2011/96/EU: EU-juridisk person med ≥ 10 % andelskapital och som uppfyller direktivets art. 2.
- **4 § 6-7 st**: Undantag för EES-bolag som motsvarar svenskt AB enligt IL 24 kap 32 § 1-4 och 33 § 1 st 1 eller 2; innehavstid ≥ 1 år.

**Förbjudna lån, ABL 21 kap + IL 11 kap 45 §:**
- **ABL 21 kap 1 §**: Förbud mot lån till aktieägare/närstående.
- **ABL 21 kap 2 § 1 st p. 2**, **Koncernundantaget**: lån till annat företag i samma koncern är tillåtet (moder→dotter, dotter→moder, syster↔syster). Koncerndefinition ABL 1 kap 11 §. **2 st utvidgar till EES-moder.**
- **IL 11 kap 45 §**: Fysisk låntagare beskattas för hela lånebeloppet i inkomstslaget tjänst. **IL 15 kap 3 §**: annan juridisk person än AB tar upp lånebeloppet som näringsverksamhet. **AB som låntagare är generellt undantagna** (SFS 2009:1412).

**CFC, IL 39 a kap:**
- **39 a kap 5 § IL**: Lågbeskattad om utländsk jur. pers. beskattas < 55 % av svenskt AB (med 20,6 % bolagsskatt → tröskel **≈ 11,33 %**).
- **39 a kap 7 § + bilaga 39 a**, "Vita listan": undantagna områden/inkomstkategorier.
- **39 a kap 7 a § IL**: EES-bolag undantas om de utgör **verklig etablering** med affärsmässigt motiverad verksamhet (efter C-196/04 Cadbury Schweppes, kodifierat SFS 2007:1254).

**Omstruktureringar, IL 23, 37, 38, 38 a, 42, 48 a, 49 kap:**
- **IL 23 kap** Underprisöverlåtelser (NB: i 23 kap, inte 53 kap, 53 kap reglerar överlåtelser till utländska företag från fysiska personer).
- **IL 37 kap** Kvalificerade fusioner och fissioner.
- **IL 38 kap** Verksamhetsavyttring; **IL 38 a kap** Partiella fissioner.
- **IL 42 kap 16 § Lex ASEA**: skattefri utdelning av samtliga aktier i dotterbolag om utdelande moder är marknadsnoterad och övriga villkor uppfyllda.
- **IL 48 a kap** Framskjuten beskattning vid andelsbyten (fysiska); **IL 49 kap** Uppskovsgrundande andelsbyten (juridiska).

**IL 35 a kap Koncernavdrag (slutliga förluster i EES-dotter)**: kodifiering av Marks & Spencer-doktrin (C-446/03), ikraft 2010-07-01 (SFS 2010:353). Krav: > 90 % helägt, **direkt ägt** (HFD 2019 not. 38 Holmen), inom EES, slutligt avvecklat, MF ej investmentföretag. Snäv praktisk tillämpning.

**3:12, kvalificerade andelar IL 57 kap, STOR REFORM SFS 2025:1361 ikraft 2026-01-01:**
- **57 kap 4 § IL**, Smitta mellan dotterbolag via holdingbolag: ägare verksam i ett dotter → holdingens andelar kvalificerade. "Samma eller likartad verksamhet"-rekvisitet smittar via överförda vinstmedel/kapital (RÅ 2010 ref. 11 I-V; HFD 2023 ref. 11 Intersport/Adelis; HFD 2024 ref. 51).
- **57 kap 16 § IL (ny lydelse 2026)**: Löneunderlag = kontant ersättning till anställda i företaget **och dess dotterföretag** (civilrättslig definition); löner i dotterbolag räknas in i holdingens gränsbelopp (proportionerligt vid < 100 % ägande).
- **57 kap 16 a § IL (ny 2026)**: Schablonavdrag **8 IBB per delägare** från löneunderlaget (≈ 644 800 kr 2026 baserat på IBB 80 600 kr).
- **57 kap 17 § IL**: Lönebaserat utrymme = **50 %** av löneunderlaget efter schablonavdrag.
- **57 kap 19 § IL UPPHÄVD 2026**: **Löneuttagskravet för delägaren slopas**. Ingen lägstanivå för ägares eller närståendes löneuttag krävs.
- **Grundbelopp 4 IBB (322 400 kr 2026)** per företag fördelat efter ägarandel. Räntebaserat utrymme: SLR + 9 % på omkostnadsbelopp **överstigande 100 000 kr**. Uppräkning av sparat utdelningsutrymme **slopad**. Karenstid förkortad från 5 → 4 år (gäller utlösande händelser från 2027). 4 %-spärren (kapitalandelskravet) slopad.

### 4d. HFD och Skatteverket: senaste 5 åren (urval för holding-AB)

| Avgörande | Område | Holding |
|---|---|---|
| HFD 2021 ref. 33 ("Hoist") | Skalbolag / underskott | Skatteflyktslagen ej tillämplig på förvärv av underskottsbolag finansierat via övertagen säljarskuld; ledde till stopplag prop. 2021/22:93. |
| HFD 2021 ref. 40 ("Valedo") | 3:12 / PE-strukturer | Aktieslagsuppdelning A/B + ägaravtal → särskilda skäl mot utomståenderegeln. |
| HFD 2021 ref. 66 | Koncernbidrag | Ändrad ägarstruktur inom koncern utlöser ej koncernbidragsspärr enl. 40 kap 10 § 3 st om bestämmande inflytande består. |
| HFD 2021 ref. 68 | Ränteavdrag | 2019 års undantagsregel 24 kap 18 § 2 st EU-stridig vid svensk koncernbidragsrätt. |
| HFD 2021 not. 10 | Ränteavdrag | Tillämpar Lexel C-484/19 på 2013 års regel. |
| HFD 2022 ref. 49 | Ränteavdrag | 24 kap 19 § förvärvsregel: organisatoriska skäl räcker ej som affärsmässighet. |
| HFD 2022 not. 3 | Näringsbetingade | Andelar i Liechtenstein-Anstalt näringsbetingade trots lågbeskattning: formell skattskyldighet räcker. |
| HFD 2023 ref. 1 | Näringsbetingade | Köpeskillingsrevers efter avyttring av nb-andelar omfattas inte av 25 a kap 19 § avdragsförbud. |
| HFD 2023 ref. 11 ("Adelis") | 3:12 / utomståenderegeln | Förvärv genom nyemission i annat fåmansföretag → inte "samma eller likartad verksamhet" om vinstmedel ej överförts. |
| HFD 2023 ref. 41 (Volvo AB) | Moms / aktieförsäljning | Aktivt holding har avdragsrätt för moms på försäljningskostnader om kostnaderna inte övervältras på köparen: allmänna omkostnader. |
| HFD 2024 ref. 6 | Ränteavdrag | 24 kap 19 § förvärvsregel EU-stridig vid svensk koncernbidragsrätt → 2026-reform. |
| HFD 2024 ref. 18 (Lamiflex) | Moms / aktieförvärv | Avdragsrätt vid förvärv av "rent" holding där förvaltningstjänster levereras till dotterdotter. |
| HFD 2024 ref. 34 I-II | Moms / scheinmanagement | Bolag som inte fakturerar dotter och inte vidarefakturerar saknar ekonomisk verksamhet → ingen avdragsrätt; momsregistrering ger inte berättigade förväntningar. |
| HFD 2024 ref. 51 | 3:12 / smitta | "Samma eller likartad verksamhet": vinstmedel överförda från Z AB till Y AB → kvalificerade andelar i Y AB. |
| HFD 2026-01-27 mål 3217-21 (Högkullen) | Moms / management fee | Underkänner Skatteverkets schablonmässiga omvärdering av management fee, efter EUD C-808/23. |
| HD T 5171-23 (2024) | Koncernbidrag civilrätt | Försiktighetsregeln tillämpas med återhållsamhet; styrelseyttrande ABL 18 kap 4 § kan inte avtalas bort. |

**Skatteverkets ställningstaganden:**
- "Holdingbolag: avdragsrätt för mervärdesskatt", dnr 202 377677-17/111 (uppdaterat 2024-03-21 efter HFD 2024 ref. 18).
- "Avsnitt 4.2.4 om riskkapitalbolag upphör att gälla", 2024-02-02, dnr 8-2756161: PE-investeringsverksamhet = icke-ekonomisk verksamhet.
- "När motsvarar en utländsk juridisk person ett svenskt AB vid tillämpning av reglerna om näringsbetingade andelar", 2022-10 (ersätter äldre); SICAV med variabelt kapital motsvarar ej svenskt AB; Jersey/Liechtenstein-Anstalt OK efter HFD 2022 not. 3.
- "Koncernbidrag mellan svenskt företag och utländskt bolags fasta driftställe i Sverige när det utländska bolaget hör hemma utanför EES": kräver diskrimineringsförbud i skatteavtal motsv. OECD-modellen art. 24.3.
- "Förluster på fordringar på eget bolag", dnr 131 440547-09/111: omvandling fordran ↔ villkorat tillskott = avyttring.

## 5. De tre vanligaste felmönstren

**Felmönster 1: Passivt holding drar av ingående moms på revisor och M&A-kostnader.**
*Fel:* Holdingbolaget bokför ingående moms på 6420 Revisor, 6530 Juridik, M&A-konsulter på 2641 trots att bolaget aldrig fakturerar dotter (ingen management fee, ingen hyresupplåtelse). Skatteverket återkallar avdrag och påför skattetillägg.
*Rätt:* Utan momspliktig omsättning är holdingbolaget **inte beskattningsbar person** (4 kap 2 § ML; C-60/90 Polysar; HFD 2024 ref. 34 II). Hela kostnaden inklusive moms bokförs på kostnadskontot: ingen del på 2641. Om avsikt finns att börja fakturera dotter måste det styrkas redan vid kostnadens uppkomst (HFD 2024 ref. 18).
*Referens:* ML (2023:200) 4 kap 2 §, 13 kap 6 §; HFD 2024 ref. 34 I-II; Skatteverkets ställningstagande dnr 202 377677-17/111.

**Felmönster 2: Skattemässigt avdrag för kapitalförlust på näringsbetingade andelar.**
*Fel:* Moderbolag säljer dotter för 1 SEK efter förluståret, bokför kapitalförlust 4 200 000 SEK på 8022 och låter den slå igenom i skattepliktigt resultat. Eller skriver ned 1310 med 8072 och drar av nedskrivningen.
*Rätt:* Kapitalförlust på näringsbetingad andel är **aldrig avdragsgill** (IL 25 a kap 5 § 2 st). Återlägg i INK2 ruta 4.7 b "Bokförda kostnader som ej ska dras av". Detsamma gäller nedskrivning. Spegelbild: kapitalvinst tas inte upp (4.7 a). Undantag finns för kapitalförlust på köpeskillingsrevers (HFD 2023 ref. 1) som faller utanför avdragsförbudet i 25 a kap 19 §.
*Referens:* IL 25 a kap 5 § (SFS 2003:224); IL 25 a kap 19 §; HFD 2023 ref. 1.

**Felmönster 3: Ränteavdragsbegränsning ignoreras vid förvärvslån.**
*Fel:* Holdingbolaget tar förvärvslån 50 MSEK (extern bank eller koncernintern) för att köpa dotter, betalar ränta 2,5 MSEK/år och bokför fullt avdrag på 8410/8460 utan beräkning av räntenetto, EBITDA-tak eller förvärvsregelns affärsmässighet. Vid revision av Skatteverket återförs miljonbelopp.
*Rätt:* Beräkna negativt räntenetto enl. 24 kap 23 §. Pröva först **förenklingsregeln 5 MSEK** (24 kap 24 § 3 st): om räntenettot är under tröskeln behövs ingen EBITDA-beräkning. Annars beräkna **avdragsunderlaget** (≈ skattemässigt EBITDA) och tillämpa **30 %-taket**. Vid **koncerninternt** lån: pröva ytterligare 24 kap 18 § (tioprocentsregel + skatteförmånsundantag) och 24 kap 19 § (förvärvsregel, "väsentligen affärsmässigt motiverat"). Beakta EU-rättens utveckling (Lexel C-484/19; HFD 2021 ref. 68; HFD 2024 ref. 6) och **nya 24 kap 19 a §** ikraft 2026-01-01 för EES-långivare. Kvarstående negativt räntenetto sparas 6 år (24 kap 26 §).
*Referens:* IL 24 kap 21-29 §§ + 16-20 §§ (SFS 2018:1206 ikraft 2019-01-01); prop. 2025/26:20 (SkU8) ikraft 2026-01-01.

## 6. Öppna frågor: flagga för mänsklig granskning

1. **2026 års ränteavdragsanpassning (prop. 2025/26:20, SkU8, nya 24 kap 19 a § IL).** Ikraftträdandet 2026-01-01 är bekräftat men Skatteverkets vägledning är ännu inte färdiguppdaterad per maj 2026; tillämpning på pågående lån från före 2026 kräver granskning av övergångsregler.
2. **Skatteverkets omvärderingsställningstagande för koncerninterna tjänster (dnr 202 195456-19/111) efter Högkullen.** EUD C-808/23 (3 juli 2025) och HFD 2026-01-27 mål 3217-21 underkänner schablonmetoden men ny vägledning saknas. Omprövning av tidigare beslut inom 6-årsfristen bör övervägas men osäker praxis.
3. **3:12-reformen SFS 2025:1361: tillämpning första året.** Ikraftträdande 2026-01-01, men nya löneunderlagsregeln (civilrättslig dotterföretagsdefinition + schablonavdrag 8 IBB) saknar etablerad praxis; särskilt för holding med utländska dotterbolag (löner i utländska dotter, räknas de in?). Karenstidsförkortning 5→4 år gäller först från 2027.
4. **PE-fonder / riskkapitalbolag som holding-AB.** Skatteverket har 2024-02-02 (dnr 8-2756161) återkallat tidigare ställningstagande och behandlar PE-investeringsverksamhet som icke-ekonomisk (begränsad momsavdragsrätt). Fördelningsnyckel mellan ekonomisk/icke-ekonomisk verksamhet är inte standardiserad: kostnadsbaserad fördelning godtas (KRNG mål 5919-5220-23 efter HFD 2023 ref. 41) men inget bindande prejudikat.
5. **Höjda gränsvärden för "större företag/koncern" (SOU 2023:34).** Förslag finns men inte ikraftträtt per maj 2026. Påverkar valet K2 vs K3 för moderbolag och koncernredovisningsplikt.

## Overflow-referenser

För djupare detaljer hänvisas till följande filer i `references/`:

- `references/naringsbetingade-andelar.md`: full §-genomgång IL 24 kap 32-42 §§ och 25 a kap inklusive skalbolagsdetaljer, ventilbedömning, jämförelsebeloppsberäkning.
- `references/koncernbidrag.md`: IL 35 kap kompletta villkor (helägt, slussning, EES-filial), ABL 17-18 kap värdeöverföringsmekanik, NJA 2015 s. 359 + HD T 5171-23.
- `references/ranteavdrag.md`: IL 24 kap 16-29 §§ beräkningsexempel (EBITDA-tak, förenklingsregel, kvarstående räntenetto), Lexel-doktrinens utveckling, ny 24 kap 19 a § 2026.
- `references/moms-holdingbolag.md`: EU-praxis (Polysar→Högkullen), avdragsrätt vid förvärv/avyttring/avbrutet förvärv, mervärdesskattegrupp, Skatteverkets ställningstagande dnr 202 377677-17/111 i sin helhet, omvärdering management fee post-C-808/23.
- `references/aktieagartillskott.md`: ovillkorat vs villkorat, RÅ 2009 ref. 41 omvandling, K2/K3-redovisning 2026, fordringsförluster.
- `references/312-holding.md`: IL 57 kap reformen SFS 2025:1361 i detalj, smittobedömning via dotterbolag, löneunderlagsberäkning med schablonavdrag.
- `references/kupongskatt-cfc.md`: KupL (1970:624) struktur, moder/dotterbolagsdirektivet implementering, IL 39 a kap CFC inklusive bilaga 39 a-uppdateringar.
- `references/omstrukturering.md`: IL 23, 37, 38, 38 a, 42, 48 a, 49 kap för paketeringsförsäljningar och Lex ASEA.


---

## Loadable references

The reference files named above are NOT included in this body. When a question genuinely needs that depth, load the specific one on demand with `nonox_load_skill`, and only then:

- `references/312-holding.md` → `nonox_load_skill("modifier/holding-ab/312-holding")`: 3:12-reglerna i holdingstruktur: utvidgad referens
- `references/aktieagartillskott.md` → `nonox_load_skill("modifier/holding-ab/aktieagartillskott")`: Aktieägartillskott: utvidgad referens
- `references/koncernbidrag.md` → `nonox_load_skill("modifier/holding-ab/koncernbidrag")`: Koncernbidrag: utvidgad referens
- `references/kupongskatt-cfc.md` → `nonox_load_skill("modifier/holding-ab/kupongskatt-cfc")`: Kupongskatt och CFC: utvidgad referens
- `references/moms-holdingbolag.md` → `nonox_load_skill("modifier/holding-ab/moms-holdingbolag")`: Moms för holdingbolag: utvidgad referens
- `references/naringsbetingade-andelar.md` → `nonox_load_skill("modifier/holding-ab/naringsbetingade-andelar")`: Näringsbetingade andelar och skalbolag: utvidgad referens
- `references/omstrukturering.md` → `nonox_load_skill("modifier/holding-ab/omstrukturering")`: Omstruktureringar: utvidgad referens
- `references/ranteavdrag.md` → `nonox_load_skill("modifier/holding-ab/ranteavdrag")`: Ränteavdragsbegränsning: utvidgad referens
$nx$::text WHERE id = 'modifier/holding-ab' AND md5(body::text) = 'bf07f2141bf30905d8599ef765ab9d8a';
UPDATE agent_atom_registry SET body = $nx$---
id: vertical/konsult-it
tier: vertical
title: "IT-konsult & systemutvecklare (SNI 62)"
description: >
  Swedish bookkeeping compliance for IT-konsult och mjukvarubolag (SNI 62.01 Dataprogrammering, 62.02 Datakonsultverksamhet, 62.09 Andra IT- och datatjänster, 63.11 Databehandling/hosting, 63.12 Webbportaler). Distinctive patterns: omvänd betalningsskyldighet vid B2B-tjänster inom och utanför EU, OSS-deklaration för B2C digitala tjänster, inköp av molntjänster/SaaS från USA (AWS, Azure, GitHub, OpenAI, Anthropic), 3:12-fåmansreglerna (IL 57 kap inkl. SFS 2025:1361-reformen), konsult-vs-anställd-klassificering av en-mans-konsult-AB. Load when the GL shows 4531/4535 (utländska tjänster), 2614/2645 (omvänd moms), 5420/6540 (programvaror/IT-tjänster), 3308/3305 (försäljning tjänster EU/utanför EU), 1010/1012/2089 (utvecklingsutgifter/fond), eller 7220 (lön företagsledare) i kombination med få anställda.
sni_prefixes: ["62.01", "62.02", "62.09", "63.11", "63.12"]
trigger_signals:
  text_patterns:
    - "omvänd betalningsskyldighet"
    - "omvänd skattskyldighet"
    - "reverse charge"
    - "AWS"
    - "Azure"
    - "GitHub"
    - "OpenAI"
    - "Anthropic"
    - "Microsoft 365"
    - "konsultarvode"
    - "licensavgift"
    - "SaaS-prenumeration"
    - "molntjänst"
    - "F-skattsedel"
    - "K10"
    - "gränsbelopp"
    - "fåmansföretag"
  bas_account_signals:
    - "4531"
    - "4535"
    - "2614"
    - "2645"
    - "3308"
    - "3305"
    - "5420"
    - "6540"
    - "6850"
    - "1012"
    - "2089"
    - "7220"
    - "3922"
estimated_tokens: 9800
version: 2
---

# Konsult-IT: Swedish bookkeeping compliance

## 1. When to use

Load this skill when the books belong to a Swedish AB or enskild firma in SNI 62.01-63.12 (IT-konsult, mjukvara, SaaS, hosting, webbportaler). Strong loading signal: simultaneous presence of foreign SaaS-suppliers (AWS/Azure/GitHub/OpenAI/Stripe), reverse-charge moms-konton (2614/2645), tjänsteförsäljning till EU/utland (3305/3308), och en koncentrerad lönelista där `7220 Löner till företagsledare` dominerar (fåmansbolag-signatur). Skip generic VAT/payroll/year-end skills: they are already covered by horizontal skills; this skill only documents what *differs* for the konsult-IT vertical.

## 2. Typical workflow patterns

**Invoicing cadence.** Three dominant modes coexist and often within the same client portfolio: (a) **timbaserad löpande räkning** with monthly invoicing of consumed hours (the default for staff-augmentation deals); (b) **månatlig retainer** for managed services/SLA (constant amount, periodiseras linjärt); (c) **fastprisprojekt** with milestone-based delfakturor (requires `1620 Upparbetad men ej fakturerad intäkt` or `2450 Fakturerad men ej upparbetad intäkt` at balansdagen: see successiv vinstavräkning in §4). SaaS adds a fourth: **förskottsfakturerade prenumerationer**, where 12-månadersfakturor periodiseras över avtalstiden mot `2972 Förutbetalda intäkter`.

**Expense rhythm.** Heavily skewed to **monthly recurring SaaS** (Microsoft 365, Adobe, Figma, JetBrains, Slack, Atlassian, Notion) on `5420 Programvoror`, plus **usage-based cloud** (AWS, Azure, GCP) on `6540 IT-tjänster`. Hardware is comparatively small (laptops via `5410 Förbrukningsinventarier` if under ½ pbb, else aktiveras på `1250 Datorer`). Critical pattern: nearly every recurring expense line triggers **omvänd betalningsskyldighet** because suppliers are non-Swedish.

**Reconciliation timing.** Monthly close is required to capture (i) reverse-charge moms via 2614/2645 entries, (ii) FX-justeringar on USD/EUR-leverantörsskulder, and (iii) WIP-periodisering on löpande räkning. Periodisk sammanställning för EU-tjänsteförsäljning lämnas **kvartalsvis** med köparens VAT-nr.

**Payroll cadence & CBA.** Månadsavlöning den 25:e är standard. Tillämpligt kollektivavtal: **Tjänstemannaavtalet IT** (kallas "IT-avtalet") mellan **TechSverige** (tidigare IT&Telekomföretagen, namnbyte 2021-10-21; lämnade Almega 2024/25 och är nu fristående AGO) och **Unionen / Sveriges Ingenjörer / Akavia**. Aktuell period **2025-04-01 till 2027-03-31** (24 mån), totalvärde 6,4 %: löneökning 5,5 % (3,0 + 2,5), arbetstidsförkortning 0,5 %, flexpension +0,4 pe. Tjänstepension ITP1/ITP2 via Collectum (`7410`); särskild löneskatt på pensionskostnader 24,26 % på `7530`. Avtalsförsäkringar TGL/TFA via Fora.

## 3. BAS 2025 account patterns

Verifierat mot **Kontoplan BAS 2025 v.1.0** (bas.se/kontoplaner). Endast konton som denna vertical lutar tungt på listas; allmänna konton utelämnas.

| Konto | Namn (BAS 2025) | Industri-specifik användning |
|---|---|---|
| **1010** *(ej K2)* | Utvecklingsutgifter | Huvudkonto för aktiverade utgifter för intern produktutveckling (K3 aktiveringsmodell); ej tillåtet i K2. |
| **1012** *(ej K2)* | Balanserade utgifter för programvaror | Aktiverad SaaS-kodbas eller köpt programvarukomponent som integreras i egen produkt. |
| **1019** | Ackumulerade avskrivningar på balanserade utgifter | Linjär avskrivning på utvecklingsutgifter, typiskt 5 år (ÅRL 4 kap 4§ 2 st om nyttjandeperiod ej tillförlitligt kan fastställas). |
| **1040** | Licenser | Köpta perpetual-licenser med nyttjandeperiod >1 år (ERP, utvecklingsverktyg, källkodslicens). |
| **1620** | Upparbetad men ej fakturerad intäkt | Mycket vanlig: utförda men ofakturerade timmar/milstolpar på balansdagen vid successiv vinstavräkning eller löpande räkning. |
| **2089** *(ej K2)* | Fond för utvecklingsutgifter | **Obligatorisk vid K3-aktivering** (ÅRL 4 kap 2§); låser fritt eget kapital och därmed utdelningsbart belopp / 3:12-utrymme. |
| **2450** | Fakturerad men ej upparbetad intäkt | Förskottsfakturerad SaaS-prenumeration eller projektmilstolpe utan motsvarande prestation. |
| **2614** | Utgående moms, omvänd betalningsskyldighet, 25 % | Köparens kredit-sida vid inköp av tjänst från utländsk leverantör (AWS, GitHub, EU SaaS). |
| **2645** | Beräknad ingående moms på förvärv från utlandet | Motkonto debet; nettoeffekten 0 vid full avdragsrätt. |
| **3305** | Försäljning tjänster till land utanför EU | Konsultarvode till US/UK kund: utanför momslagens tillämpningsområde, momsruta **40**. |
| **3308** | Försäljning tjänster till annat EU-land | B2B-konsult/SaaS till EU företag: momsruta **39** + periodisk sammanställning. |
| **3922** | Licensintäkter och royalties | SaaS-licensavgifter, white-label-royalty, API-användningsavgift. |
| **3800** *(gruppkonto)* | Aktiverat arbete för egen räkning | K3-aktivering: motkonto till 1010/1012 när intern utvecklartid kapitaliseras. |
| **4531** | Inköp av tjänster från ett land utanför EU, 25 % | AWS US, OpenAI, GitHub, Anthropic: utlöser 2614/2645. Momsruta **22+30+48**, **ej** i periodisk sammanställning. |
| **4535** | Inköp av tjänster från annat EU-land, 25 % | Microsoft IE, Atlassian NL, Google IE, Stripe IE för Billing, Radar och Tax: utlöser 2614/2645 (inte Stripes kortavgift, som är en momsfri betaltjänst utan omvänd moms). Momsruta **21+30+48**. |
| **5420** | Programvoror | SaaS-licenser och off-the-shelf-mjukvara (löpande operativ kostnad, skiljs från 6540 enligt bolagets policy). |
| **6540** | IT-tjänster | Molntjänster, IaaS, hosting, CI/CD, MDM, observability. Gränsdragning mot 5420 är policyfråga: tjänst vs licens. |
| **6550** | Konsultarvoden | Köpta konsulttjänster (revision, jurist, övrig icke-IT-konsult). |
| **6556** | Köpta tjänster avseende FoU | Externa FoU-konsulter; kan ingå i aktiveringsunderlag (1010/1012). |
| **6560** | Serviceavgifter till branschorganisationer | TechSverige, Dataföreningen, certifieringsorgan. |
| **6850** | Inhyrd IT-personal | **Sektor-specifikt huvudkonto**: underkonsult AB→AB-kontrakt mot slutkund (klassisk subkontraktering). |
| **6910** | Licensavgifter och royalties | **Utgående** royalty till tredjepart (komponent-/IP-licens som integreras i egen SaaS). |
| **7210** | Löner till tjänstemän | Konsulternas löner: räknas in i lönesumman för 3:12 lönebaserat utrymme. |
| **7220** | Löner till företagsledare | **Kritiskt för 3:12**: ägarens egen kontantlön: måste nå löneuttagskravet (gamla regler t.o.m. 2025). |
| **7811** | Avskrivningar på balanserade utgifter | Periodisk avskrivning av 1010/1012. |

**Noteringar.** `3001/3041` (försäljning tjänster Sverige 25 %) varierar mellan BAS-grundtabellen och bokföringsprogram (Fortnox/Visma/Bokio adderar 3041 som branschanpassning). Använd det som finns i klientens kontoplan. `2647 Ingående moms omvänd betalningsskyldighet varor och tjänster i Sverige` används endast vid inhemsk omvänd skattskyldighet (mer relevant bygg).

## 4. Regulatory edge cases

### 4.1 Momsregler

**Lagbas.** Ny **Mervärdesskattelag (2023:200)** ikraft **2023-07-01**, ersatte 1994:200 (GML). Paragrafnummer nedan är nya ML; gamla GML-referenser anges parentetiskt för historiska räkenskapsår.

**B2B huvudregel: säljarperspektiv.** ML **6 kap 33§** (gml. 5 kap 5§): tjänst till beskattningsbar person beskattas där köparen har säte. EU-grund: art. 44 i 2006/112/EG. Praktisk följd för IT-konsult: B2B-försäljning till företag i annat EU-land eller utanför EU → ingen svensk moms, faktura med text **"Omvänd betalningsskyldighet / Reverse charge, Artikel 44 och 196 i rådets direktiv 2006/112/EG"** + köparens VAT-nr. **VIES-validering är säljarens bevisbörda** (SKV ställningstagande dnr 202 460649-17/111, 2018-01-25, uppdaterad för ML 2023:200): spara skärmdump av VIES-kontrollen per kund per faktureringscykel.

**B2B köparperspektiv: omvänd betalningsskyldighet.** ML **16 kap 9-10§§**, EU-art. 196. Svensk köpare av tjänst från utländsk leverantör är **betalningsskyldig** för svensk moms. Bokföring: kostnadskonto debet, **2614 kredit 25 %**, **2645 debet 25 %**, 2440 kredit; nettoresultat 0 vid full avdragsrätt. Momsdeklaration: **ruta 21+30+48** för EU-leverantör, **ruta 22+30+48** för icke-EU. Periodisk sammanställning gäller endast försäljning (ej inköp). Terminologi: ML 2023:200 bytte "omvänd skattskyldighet" → **"omvänd betalningsskyldighet"**; båda termerna förekommer i praxis.

**OSS för B2C digitala tjänster.** ML **6 kap 56-58§§** (gml. 5 kap 16-17§§): telekom/broadcasting/elektroniska tjänster (TBE) till EU-konsument beskattas i köparens land. Tröskel **10 000 EUR / 99 680 SEK per kalenderår** för all unionsintern distansförsäljning B2C sammantaget (ML 6 kap 62-63§§). Över tröskel: registrera och deklarera i **OSS-unionsordningen** (ML 22 kap, ersatte upphävda lag 2011:1245 från 2023-07-01), kvartalsvis i EUR, separat från vanliga momsdeklarationen. Bokföring försäljning på 3308 + utgående OSS-moms på **2670**.

**Konsulttjänst vs elektronisk tjänst: gränsdragning.** Tre kumulativa krav för elektronisk tjänst (EU genomförandeförordning 282/2011 art. 7 + bilaga I): huvudsakligen automatiserad, minimal mänsklig inblandning, kan ej utföras utan IT. Skräddarsydd kod på beställning = konsulttjänst (huvudregel). Standard-SaaS = elektronisk tjänst (OSS för B2C). Förinspelad onlinekurs = elektronisk tjänst; live-undervisning via video = konsulttjänst. Compute/GPU = elektronisk tjänst (Skatterättsnämnden förhandsbesked 2024 om beräkningskapacitet). Se `references/electronic-services-classification.md`.

**Skatteverkets ställningstaganden om molntjänster: caveat.** **Inget separat heltäckande moms-ställningstagande "SaaS" eller "molntjänster" existerar.** Sökträffar avser typiskt (a) energiskatt på datorhallar (dnr 202 321717-18/111, 2018-09-19, ej moms), eller (b) GDPR/personuppgifter vid tredjelandsöverföring. Klassificering sker via definitionen av elektronisk tjänst i ML 6 kap + 282/2011 art. 7 + Skatterättsnämndens förhandsbesked 2024. **Ange inte fiktiv dnr** i klientdokumentation.

**Marknadsplats-presumtion.** SKV ställningstagande **dnr 8-2059749, 2022-12-19** ("Försäljning av elektroniska tjänster via marknadsplats/förmedlare på Internet"): app stores och liknande presumeras vara säljare av slutkundstjänsten. Ersätter dnr 131 499122-14/111. Relevant för app-/SaaS-distribution via Apple/Google/Microsoft.

**Licens, royalty, programvara: vara vs tjänst.** Standardprogram på fysiskt medium = **vara**; standardprogram online (download/cloud) = **elektronisk tjänst**; skräddarsydd programvara = **konsulttjänst** (alltid). Royalty för immaterialrätt = tjänst i "diverse tjänster"-katalogen (ML 6 kap 64-66§§). Skattesats alltid **25 %** för programvara/SaaS (reducerad sats 6 % gäller inte programvara).

**Lagändring 2025-01-01 (SFS 2024:942).** Virtuella evenemang B2B → köparens land; omsättningsgräns för småföretag höjd till **120 000 SEK**. Påverkar små IT-frilansare under tröskeln.

**EU-dom C-247/21 Luxury Trust Automobil (2022).** Saknad "reverse charge"-text på faktura kan **inte rättas efteråt**, strikt formalia. Säkerställ korrekt fakturamall från första fakturan till EU B2B-kund.

### 4.2 Bokföringsregler

**K3 (BFNAR 2012:1) kap 18: immateriella anläggningstillgångar.** Bolaget **väljer** mellan aktiveringsmodellen och kostnadsföringsmodellen för internt upparbetade immateriella tillgångar (18.7); valet är en redovisningsprincip och tillämpas konsekvent. Aktivering kräver att samtliga sex kriterier i **18.12** uppfylls (teknisk genomförbarhet, avsikt, förmåga, sannolika ekonomiska fördelar, resurser, mätbarhet); forskningsfas kostnadsförs alltid (18.11). Förbud mot aktivering av varumärken, kundregister, "säljande" webbplats (18.5). Avskrivningstid = nyttjandeperiod; om ej tillförlitligt fastställbar → **5 år** (ÅRL 4 kap 4§ 2 st).

**K2 (BFNAR 2016:10) punkt 10.4: aktiveringsförbud.** "Ett företag får inte aktivera utgifter för egenupparbetade immateriella anläggningstillgångar." Förvärvade får aktiveras. **Praktisk följd**: SaaS-bolag som vill kapitalisera egenutvecklad mjukvara måste välja K3 (tvingande), vilket utlöser revisionsplikt över gränsvärdena, fond för utvecklingsutgifter, och uppskjuten skatt.

**Fond för utvecklingsutgifter: ÅRL 4 kap 2§.** Aktivering enligt K3 18 tvingar överföring från fritt EK till bunden fond **2089** med motsvarande belopp; fonden upplöses i takt med avskrivning/nedskrivning. **Direkt 3:12-implikation**: aktiverade 5 MSEK utvecklingsutgifter → 5 MSEK låst i 2089 → utdelningsbara medel minskar omedelbart.

**Successiv vinstavräkning: K3 kap 23.** Huvudregel i K3 (23.17-23.18) när utfallet kan mätas tillförlitligt: intäkter och utgifter periodiseras efter färdigställandegrad. **Alternativregeln (färdigställandemetoden)** tillåten i juridisk person enligt **23.31** för bygg, anläggning, hantverk och **konsultverksamhet**: IT-konsult kvalificerar. I koncernredovisning enligt K3 är endast successiv vinstavräkning tillåten. Befarad förlust kostnadsförs direkt (23.32).

**Successiv vinstavräkning: K2 kap 6.** Löpande räkning: successiv vinstavräkning är **obligatorisk** (6.16-6.18). Fastpris: **val** mellan huvudregel (successiv) och alternativregel (färdigställande). Skattemässig synk: IL **17 kap 23-32§§** styr pågående arbeten; konsulttjänsteuppdrag till fast pris kan skatteperiodiseras enligt färdigställandemetoden, varför många IT-konsult-AB väljer K2 + färdigställande för enkelhet och senare skattedebitering.

**RFR 2 / IAS 38 / IFRS 15** (noterade). IAS 38 gör aktivering **tvingande** vid uppfyllda kriterier (skillnad mot K3 där aktivering är frivilligt principval). IFRS 15 tillåter inte färdigställandemetoden: intäkter ska redovisas över tid när art. 35-kriterier uppfylls.

### 4.3 Sektorlagar och annat

**3:12-reglerna (IL 57 kap)**: se utförlig behandling i §5 nedan och i `references/3-12-rules.md`. Kritisk reform: **SFS 2025:1361** ikraft 2026-01-01, tillämpas första gången på beskattningsår som börjar efter 2025-12-31 (K10 inlämnad våren 2027). Inkomstår 2025 (K10 våren 2026) följer gamla reglerna fullt ut.

**F-skatt och underkonsultkontroll.** SFL **10 kap 11§**: utbetalaren får lita på F-skatt-status endast om den anges **skriftligt** i handling upprättad i samband med uppdraget (faktura/avtal). SFL **10 kap 24§**: betalning till icke-F-skattegodkänd juridisk person utlöser skatteavdrag 30 %. **HFD 2019:60** (mål 3978-3979-18 m.fl.): uppdragsavtal med F-skattegodkänd uppdragstagare kan inte åsidosättas annat än vid **skenavtal**: starkt skydd för dokumenterade konsultupplägg. SKV ställningstagande **dnr 8-2386895** (2023-05-25) om F-skattsedelns rättsverkningar.

**Konsult vs anställd: IL 13 kap 1§** (efter prop. 2008/09:62 från 2009-01-01). Tre särskilt beaktade faktorer: partsavsikten, uppdragstagarens beroende av uppdragsgivaren, och integration i dennes organisation. **HFD 2018 ref. 31**: konsult via eget AB kan ändå klassas "verksam i betydande omfattning" hos kund i 3:12-mening. **HFD 2017 ref. 41**: styrelsearvode beskattas som tjänst även vid fakturering via AB. Se `references/consultant-vs-employee.md`.

**GDPR: personuppgiftsbiträde.** GDPR (EU 2016/679) **art. 28** + dataskyddslag (2018:218). IT-konsulten är typiskt biträde vid drift, förvaltning, SaaS-hosting och utveckling med produktionsdata; ansvarig (controller) för egen löne-/kund-/leverantörsdata. Tredjelandsöverföring: **EU-US Data Privacy Framework** (kommissionens adekvansbeslut 2023-07-10) återupplivar transatlantiska överföringar till certifierade mottagare; ej certifierade → SCC (beslut 2021/914) + TIA per **Schrems II (C-311/18)** + EDPB rek. 01/2020. Sanktionsavgifter från IMY → **ej avdragsgilla** (IL 16 kap 18§), bokas på 6990/7990.

**URL (1960:729) 40a§: datorprogram.** Implementerar datorprogramdirektivet 2009/24/EG. Anställdas kod övergår presumtivt till arbetsgivaren (även ideella rättigheter, vidare än direktivet). **Konsulter omfattas inte**: utan explicit IP-överlåtelseklausul behåller konsulten upphovsrätten; köparen får bara begränsad nyttjanderätt enligt tumregeln (AD 2002 nr 87). Klassisk DD-risk vid förvärv.

**Utlandstjänstgöring: URA gäller INTE privat IT-sektor.** URA-avtalet tecknas av Arbetsgivarverket och gäller endast statligt anställda. Faktiska tillämpliga regler för privata IT-konsulter utomlands: **sexmånadersregeln** (IL 3 kap 9§ 1 st), **ettårsregeln** (IL 3 kap 9§ 2 st), **kortare avbrott max 6 dagar/månad eller 72 dagar/anställningsår** (IL 3 kap 10§; HFD 2011 ref. 40, HFD 2014:9). **SINK** (1991:586): fast skatt på svensk lön till bosatt utomlands, 25 % för 2025, 22,5 % för 2026 och 20 % från 2027. **Expertskatt** (IL 11 kap 22-23§§ + lag 1999:1305): 25 % av lön + vissa ersättningar skattefria i **7 år** (utökat från 5 år genom lag 2023:880 fr.o.m. vistelse efter 2023-03-31); förenklingsregel från 2025-01-01 = månadsersättning över **1,5 pbb** för det år arbetet påbörjas. **A1-intyg** (förordning 883/2004 art. 12) för utsändning ≤24 mån inom EU/EES/Schweiz/UK: bevarar svensk socialförsäkringstillhörighet. Se `references/cross-border-payroll.md`.

**Fast driftställe vid hemmakontor.** **HFD 2022 ref. 39** (mål 6446-21): utländsk arbetsgivare får i regel inte fast driftställe i Sverige genom anställds hemmakontor utan arbetsgivarens krav. Backas av SKV ställningstagande **dnr 8-1677220** (2023-05-13). Mer restriktivt än tidigare praxis: relevant för utländska IT-bolag med remote-anställda i Sverige.

### 4.4 Relevant HFD-praxis 2021-2026

| Mål | Område | Innebörd |
|---|---|---|
| HFD 2019:60 (3978-3979-18) | F-skatt / arbetsgivaravgifter | Uppdragsavtal med F-skatt ej åsidosättbart utom vid skenavtal: dominerande prejudikat för IT-konsult-AB. |
| HFD 2018 ref. 31 (3936-3939-17) | 3:12 / verksam i betydande omfattning | Konsultarbete via eget AB kan ändå smitta kundens fåmansbolag. |
| HFD 2021 ref. 40 ("Valedo") | 3:12 / utomståenderegeln | A/B-aktiestruktur med carried interest → särskilda skäl, kvalificerade trots >30 % utomstående. |
| HFD 2023 ref. 11 (5807-22) | 3:12 / samma eller likartad verksamhet | Nyemission från extern investerare smittar inte mottagarens andra bolag om ägarsambandet bryts. |
| HFD 2024 ref. 8 (2887-23) | 3:12 / utomståenderegeln | Villkorade tillskott + vetokrav slår **inte** ut utomståenderegeln: restriktiv tolkning av "särskilda skäl". |
| HFD 2024 ref. 51 (1372-24) | 3:12 / kapitalsmitta | Direkt + indirekt ägande hos samma krets → kapitalsmitta kvarstår; försämring jämfört med 2023 ref. 11. |
| HFD 2022 ref. 39 (6446-21) | Fast driftställe | Hemmakontor utan AG-krav skapar ej fast driftställe. |
| HFD 2024 ref. 42 | Moms / digital plattform | EdTech-plattform ej "bok": standard 25 %. |
| Skatterättsnämnden 2024 | Moms / compute | Beräkningskapacitet/GPU = elektronisk tjänst. |
| EUD C-247/21 (2022) | Moms / fakturaformalia | "Reverse charge"-text kan inte rättas i efterhand. |

## 5. The 3 highest-error-rate scenarios

### 5.1 SaaS-prenumerationer från utländska leverantörer (AWS, Azure, GitHub, OpenAI, Anthropic, Stripe)

**Fel mönster.** Bokföra AWS US-fakturan som om den vore svensk: kostnad 80 % på 6540, ingående moms 20 % på 2641, **eller** kostnad 100 % på 6540 utan motkonto, ignorera momsen. Båda är fel.

**Rätt mönster.** Inköpet är tjänst från utländsk beskattningsbar person enligt huvudregeln (ML **6 kap 33§**), och köparen är betalningsskyldig (ML **16 kap 9§**). Bokföring:

- 4531 (icke-EU) eller 4535 (EU) debet: bruttobelopp i SEK
- 2440 kredit: leverantörsskuld
- 2614 kredit 25 %: utgående moms omvänd betalningsskyldighet
- 2645 debet 25 %: beräknad ingående moms (full avdragsrätt vid momspliktig verksamhet → netto 0)

Momsdeklaration: **ruta 22+30+48** för icke-EU; **ruta 21+30+48** för EU. Ej i periodisk sammanställning.

**Praktisk fallgrop.** Microsoft fakturerar typiskt via Irland → EU-behandling. AWS, Google Cloud fakturerar via olika entiteter beroende på avtal: **kontrollera fakturafoten** för säljarens etablering. Säkerställ att klientens VAT-nr finns i leverantörens konto: annars debiterar leverantören utländsk moms som **inte är avdragsgill i Sverige** (kräv kreditfaktura).

**Lagreferens.** ML 6 kap 33§ + 16 kap 9-10§§ (SFS 2023:200, ikraft 2023-07-01); art. 44 + 196 i 2006/112/EG.

### 5.2 Fakturering av EU B2B-kund med svensk moms

**Fel mönster.** Svensk IT-konsult fakturerar tyskt eller franskt företag med svenska 25 % moms (försäljning 80 % på 3041, moms 20 % på 2611), eftersom det "känns säkrast" eller fakturamallen inte ändrats. Kunden vägrar betala momsdelen.

**Rätt mönster.** B2B-tjänst till EU-företag beskattas i köparens land (ML **6 kap 33§**); köparen redovisar via reverse charge (art. 196 i 2006/112/EG). Faktura: **ingen moms**, försäljning på **3308**, fakturatext **"Omvänd betalningsskyldighet / Reverse charge, Artikel 44 och 196 i rådets direktiv 2006/112/EG"**, köparens VAT-nr på fakturan. **VIES-validering krävs och ska sparas** (säljarens bevisbörda enligt SKV ställningstagande dnr 202 460649-17/111, 2018-01-25). Momsdeklaration **ruta 39** + **periodisk sammanställning kvartalsvis** med köparens VAT-nr.

**Praktisk fallgrop.** Om VAT-nr inte kan verifieras i VIES → behandla som B2C, debitera svensk moms (eller OSS över 10 000 EUR/år). Saknas "reverse charge"-textern → **EUD C-247/21 (2022)**: kan inte rättas efteråt. Korrigera fakturamallen omedelbart.

**Lagreferens.** ML 6 kap 33§; ML 17 kap (faktureringsskyldighet); art. 44 + 196 i 2006/112/EG; EUD C-247/21 Luxury Trust Automobil.

### 5.3 3:12 K10: felaktig löneunderlagsberäkning (gäller K10 vår 2026 / inkomstår 2025)

**Fel mönster.** Ägare av en-mans-IT-konsult-AB tar löneuttag 350 000 kr 2024, deklarerar K10 huvudregeln 2025, beräknar lönebaserat utrymme = 50 % × egen lön = 175 000 kr, och missar att löneuttagskravet inte är uppfyllt, så lönebaserat utrymme blir **0**. Eller: räknar med styrelsearvoden i lönesumman.

**Rätt mönster.** **IL 57 kap 19§**: för rätt till lönebaserat utrymme måste delägare eller närstående ha tagit ut kontant lön året före beskattningsåret om minst det **lägre** av (a) 6 IBB + 5 % av total kontant lönesumma i AB + dotter, eller (b) 9,6 IBB. För K10 vår 2026 (inkomstår 2025) räknas mot **IBB 2024 = 76 200 kr** → tak (b) = **731 520 kr**, golv (a) = **457 200 kr + 5 % × lönesumman**. För en-mans-AB med ägaren som enda anställd och lön 600 000 kr: (a) = 457 200 + 30 000 = 487 200 kr → kravet uppfyllt. Styrelsearvoden räknas **inte** in (uppdragstagare); skattepliktig del av bilersättning/traktamente räknas in per SKV ställningstagande **dnr 131 764318-09/111** (2009-11-16). Kapitalandelskrav 4 % (IL 57 kap 19a§).

**När huvudregeln är värdelös, använd förenklingsregeln.** IL 57 kap 11a§: schablon **2,75 × IBB året före** = 2,75 × 76 200 = **209 550 kr för inkomstår 2025** (K10 vår 2026). Restriktion: får användas i **endast ett** företag per delägare per år (parallella konsult-AB:n fälla).

**Lagreferens.** IL 57 kap 11§ (gränsbelopp), 11a§ (förenklingsregeln), 12§ (huvudregeln), 16-19§§ (lönebaserat utrymme + löneuttagskrav), 19a§ (kapitalandelskrav).

**Varning för K10 vår 2027 (inkomstår 2026).** **SFS 2025:1361** (ikraft 2026-01-01): löneuttagskrav och 4 %-kapitalandelskrav **slopas**; grundbelopp = **4 × IBB** (2026: 4 × 80 600 = **322 400 kr**, fördelas över andelar och kan inte multipliceras genom parallella AB); lönebaserat utrymme = 50 % × (löneunderlag − schablonavdrag 8 IBB per delägare) = 50 % × (löneunderlag − 644 800 kr); uppräkning av sparat utdelningsutrymme slopas. Tidsperioder 5→4 år tillämpas först bsk-år efter 2026-12-31. Se `references/3-12-rules.md` för fullständig övergång.

## 6. Open questions (flag for human review)

1. **3:12-reformens detaljparagrafer.** Exakt §-numrering i IL 57 kap **efter** SFS 2025:1361: förenklingsregeln 11a§ utgår; takbeloppen står oförändrade kvar i 20 a § (utdelning, 90 IBB) och 22 § (kapitalvinst, 100 IBB), och det som ligger över taket beskattas i kapital, inte i tjänst. Verifiera mot officiell konsoliderad SFS-text när tillgänglig. Reformen tillämpas från räkenskapsår som börjar efter 2025-12-31; första K10 enligt nya reglerna lämnas våren 2027.
2. **BAS 2026.** BFN beslutade 2025-06-16 och 2025-12-13 om större ändringar i K3/K2; BAS 2026 har följdändringar. Detta SKILL.md är låst till **BAS 2025 v.1.0** för rapportering avseende räkenskapsår 2025. Uppdatera vid övergång till BAS 2026.
3. **3041 vs 3001.** I abbreviated BAS 2025-tabellen finns endast 3001-3004 som standard. Fortnox/Visma/Bokio lägger ofta till 3041 "Försäljning tjänster inom Sverige 25 %". Verifiera klientens specifika kontoplan innan användning.
4. **Tjänsteställe vid distansarbete.** SKV ställningstagande **dnr 8-1283049** (2021-12) om att hem ej blir tjänsteställe när AG tillhandahåller arbetsplats är kontroversiellt och anses av vissa rättskällor strida mot lag: flagga för manuell granskning vid reseavdrag och milersättning för konsulter med blandad arbetsplats.
5. **MicrosoftIE vs MicrosoftUS-fakturering.** Vissa kunder får fakturor från Microsoft Ireland Operations Ltd (EU) men andra från Microsoft Corp (US) beroende på avtalstyp (Enterprise Agreement vs CSP). Bokföringen skiljer (Microsoft Ireland 4535 och ruta 21, Microsoft Corp 4531 och ruta 22) men momsmekaniken (2614/2645) är identisk. Verifiera fakturafoten.
6. **Konsult-vs-anställd vid en kund.** HFD 2019:60 ger starkt skydd vid dokumenterad F-skatt, men en-uppdragsgivare-AB:n riskerar fortfarande reklassificering vid bristande självständighetsdokumentation. Inhämta avtalskopior och självständighetschecklista vid årlig review.

## Reference files

- `references/3-12-rules.md`: Full IL 57 kap walkthrough, IBB-tabeller 2023-2026, K10-blanketten, SFS 2025:1361-reformbridge.
- `references/electronic-services-classification.md`: Beslutsträd konsulttjänst vs elektronisk tjänst, OSS-tröskel, marknadsplats-presumtion.
- `references/cross-border-payroll.md`: Sexmånadersregeln, ettårsregeln, SINK, expertskatt, A1-intyg.
- `references/consultant-vs-employee.md`: IL 13:1-kriterier, HFD-praxis, dokumentationschecklista.
- `references/software-capitalization.md`: K3/K2/IFRS aktivering, fond för utvecklingsutgifter, bokföringsmönster.
- `references/invoice-templates.md`: Fakturatext-bibliotek B2B EU / icke-EU / B2C / royalty.


---

## Loadable references

The reference files named above are NOT included in this body. When a question genuinely needs that depth, load the specific one on demand with `nonox_load_skill`, and only then:

- `references/3-12-rules.md` → `nonox_load_skill("vertical/konsult-it/3-12-rules")`: 3:12-reglerna (IL 57 kap): full reference
- `references/consultant-vs-employee.md` → `nonox_load_skill("vertical/konsult-it/consultant-vs-employee")`: Consultant vs employee classification (uppdragstagare vs arbetstagare)
- `references/cross-border-payroll.md` → `nonox_load_skill("vertical/konsult-it/cross-border-payroll")`: Cross-border payroll for IT consultants
- `references/electronic-services-classification.md` → `nonox_load_skill("vertical/konsult-it/electronic-services-classification")`: Electronic services classification (moms)
- `references/invoice-templates.md` → `nonox_load_skill("vertical/konsult-it/invoice-templates")`: Invoice text library: IT consulting (Sweden)
- `references/software-capitalization.md` → `nonox_load_skill("vertical/konsult-it/software-capitalization")`: Software capitalization: K3, K2, IFRS
$nx$::text WHERE id = 'vertical/konsult-it' AND md5(body::text) = 'c25e9b160db39836d88190fb760042ac';
UPDATE agent_atom_registry SET body = $nx$# Semesterlöneskuld (Vacation Pay)

## Two calculation methods

### Sammalöneregeln (§16a Semesterlagen)

Default for monthly-salaried employees. Regular salary continues during vacation, plus a semestertillägg of minimum 0.43% of monthly salary per vacation day (many CBAs use 0.8%). An additional 12% of variable pay (OB, overtime, bonuses) that fell due during the semesterår is paid no later than one month after the semesterår ends (§16a third paragraph, §26). Kollektivavtal may regulate this differently.

### Procentregeln (§16b)

Applies to hourly employees, those with >10% variable pay, or when sammalöneregeln cannot be used. Semesterlön = 12% of total semesterlönegrundande income during the intjänandeår. For entitlements beyond 25 days, add 0.48 percentage points per extra day (e.g., 30 days = 14.4%).

## Intjänandeår

Runs April 1 - March 31 by law, but many collective agreements use sammanfallande (concurrent) calendar-year periods. Developers must make this configurable.

## Accounting entries (BAS accounts)

| Account | Purpose |
|---|---|
| 2920 | Upplupna semesterlöner (vacation pay liability, balance sheet) |
| 2940/2941 | Upplupna sociala avgifter på semesterlöner |
| 7090 | Förändring av semesterlöneskuld, kollektivanställda (P&L) |
| 7290/7291/7292 | Förändring av semesterlöneskuld, tjänstemän/företagsledare (P&L) |
| 7519 | Arbetsgivaravgifter för semester- och löneskulder (P&L) |

### Monthly accrual

Debit 7090/7290 and credit 2920 for new vacation pay earned. Debit 7519 and credit 2940 for social charges on the accrual (31.42% for standard employees, 10.21% for 67+).

### Vacation taken

Reverse: debit 2920 / credit 7090 or 7290.

### Liability calculation

Must be calculated individually per employee under BFNAR 2016:10.

## Sparade semesterdagar

Employees with >20 paid days may save the excess (max 5 from a 25-day entitlement), up to 5 years. Saved days are valued using the most recent intjänandeår's calculation.

Upon termination, all untaken days must be paid as semesterersättning within 1 month.

## Semesterlönegrundande frånvaro

Certain absences count as if worked for vacation accrual purposes: sjukfrånvaro (first 180 days), föräldraledighet (up to 120 days per child, 180 for a single parent; SemL 17 a §), studieledighet with stipend, and more. See Semesterlagen §17-17b for complete list.

## Fewer than five workdays a week (nettometoden)

Statute: Semesterlagen (1977:480), text checked against riksdagen.se 2026-10-12.

- 4 §: 25 semesterdagar each semesterår. 2 § voids an agreement that cuts the employee's rights; 2 a § lists the sections an agreement may deviate from, and 12 a § is not among them.
- 12 a §: "Semesterledighet ska förläggas så, att arbetstagare med lägre sysselsättningsgrad än heltid eller med oregelbunden arbetstid får lika lång ledighet som en arbetstagare som arbetar heltid eller en arbetstagare med regelbunden arbetstid."
- 3 a §: leave is taken in whole days, so the days off round up.
- Days off = paid days x workdays per week / 5, rounded up (Unionen, Lawline): 4 days a week gives 20, 3.5 gives 18, 3 gives 15, 2.5 gives 13, 2 gives 10. An irregular schedule uses its average workdays per week.
- Pay and pools stay on the paid days: the semestertillägg is "för varje betald semesterdag" (16 a §), saving needs "mer än tjugo semesterdagar med lön" (18 §), and the payout of untaken days counts paid days (26 a §). Only the number of days off is converted.
- Kvotsemester (each day off uses 5 / workdays paid days, no rounding) gives the same length of leave; a central kollektivavtal may deviate from 3 a, 9 and 16 to 16 b §§ (2 a §).
- Weekend workers (9 §): Saturdays and Sundays are not semesterdagar (3 a §); a leave of at least five days carries weekend leave around it, and in a leave shorter than five days a weekend day that would have been a workday counts as a semesterdag. Five or more workdays a week therefore converts one for one.
- 16 § second paragraph, points 3 and 4: sammalöneregeln gives way to procentregeln when the sysselsättningsgrad varied during the intjänandeår or changed before the semestertillfälle. The employer may always choose procentregeln (16 § first paragraph).

In NoNox: `employees.workdays_per_week` drives the conversion (`src/lib/salary/vacation-net-days.ts`). The vacation ledger counts paid days; a vacation payslip line holds days off, and each payslip stores the factor it used (`salary_run_employees.vacation_paid_days_per_day_off`, 1.25 at four days a week) so a later schedule change never re-counts booked leave.
$nx$::text WHERE id = 'horizontal/swedish-payroll/vacation-pay' AND md5(body::text) = 'baa8cf0c0609504314ddbae896dbd912';
UPDATE agent_atom_registry SET body = $nx$---
name: swedish-project-accounting
description: >
  Swedish project accounting (projektredovisning) covering dimensional tagging of bokföringsposter with project codes, WIP accounting (pågående arbeten), revenue recognition under K2 and K3 (successiv vinstavräkning, färdigställandemetoden), construction contracts (entreprenadavtal), BAS account patterns for project tracking (1470, 1620, 2420, 2450, 4970), SIE4 dimension encoding (DIM 6, OBJEKT, TRANS object lists), project profitability reporting, overhead allocation (fördelningsnycklar), and the tax-accounting divergence for löpande räkning contracts. Trigger on ANY Swedish project accounting question, including färdigställandegrad, upparbetad ej fakturerad intäkt, fakturerad ej upparbetad intäkt, entreprenaduppdrag, kostnadsställe vs projekt, projektlönsamhet, befarad förlust projekt, K3 kapitel 23, or project dimensions in Fortnox/Visma/Bokio. Also trigger when building project accounting features, data models or revenue recognition logic. Always use this skill over training data.
---

# Swedish Project Accounting (Projektredovisning)

The technical, regulatory and implementation landscape of project accounting in Swedish bookkeeping: for compliance questions and for building software that handles project dimensions.

Projektredovisning tags individual transaction lines with project codes alongside BAS account numbers: same ledger, extra dimension. Projects are never encoded in the account number; they are a separate dimensional layer (objektredovisning), SIE dimension 6. Two things decide most questions: whether the company applies K2 (BFNAR 2016:10) or K3 (BFNAR 2012:1), and whether the contract is fast pris or löpande räkning.

## Reference files

Establish the framework (K2 or K3) first, then read the file for the area before answering.

| File | When to read |
|------|-------------|
| `references/accounts-and-entries.md` | The account summary, the WIP accounts in detail (1470, 1620, 2450, 4970), journal entries per scenario, moms timing, fördelningsnycklar, closing entries |
| `references/k2-k3-revenue-recognition.md` | When project accounting is required, the full decision tree, K3 Chapter 23, K2 Chapter 6, befarade förluster, noter, gross reporting, K2 vs K3 |
| `references/sie4-project-dimensions.md` | Projekt vs kostnadsställe, #DIM/#OBJEKT/#TRANS encoding, project-tagged import/export, Fortnox/Visma/Bokio mapping |
| `references/tax-and-grants.md` | Tax on pågående arbeten, materiellt samband, löpande räkning divergence, forskningsavdrag, aktivering av utvecklingsutgifter, omvänd skattskyldighet, EU grants |
| `references/implementation-patterns.md` | Data models, project lifecycle, WIP calculation, overhead allocation, profitability reporting, time tracking, common error patterns |

## The revenue recognition decision

| Contract | Framework | Method |
|---|---|---|
| Löpande räkning | K2 and K3 | Recognize revenue as work is performed. Tax may diverge from accounting (IL 17:26; scope per IL 17:23) |
| Fast pris | K3, koncernredovisning | Successiv vinstavräkning MANDATORY: revenue = total contract × färdigställandegrad at each balance date. Outcome not reliably estimable (all four conditions met?): revenue = costs incurred, zero profit |
| Fast pris | K3, juridisk person | Successiv vinstavräkning OR färdigställandemetoden (punkt 23.31, only industries in 17 kap. 23 § IL) |
| Fast pris | K2 | Method choice 6.15: huvudregeln (completion %, 6.16-6.21) or alternativregeln (6.22-6.25, recognize when "väsentligen fullgjort"; Srf U 15: assessed from customer acceptance perspective) |

**Befarad förlust overrides the method.** K3 punkt 23.24 (successiv vinstavräkning; punkt 23.32 when a juridisk person uses färdigställandemetoden) and K2 punkt 6.19 (huvudregeln) / 6.23 (alternativregeln): if total estimated costs exceed total contract revenue, the expected loss must be recognized as a cost IMMEDIATELY, regardless of completion percentage. The engine must flag projects where cumulative actual + estimated remaining costs exceed contract revenue.

## Never guess these

| Situation | Why | What to do |
|---|---|---|
| Moms on a WIP entry | 1620 is pure periodisering with NO moms; moms behind 2450 is reported at invoicing | Track moms reporting independently from revenue recognition, per project |
| K2 or K3 | It decides the available methods, and K2 punkt 10.4 forbids capitalizing egenupparbetade immateriella tillgångar | Ask, or check the last årsredovisning |
| Färdigställandegrad | Revenue follows directly from it, in both directions | Ask for the cost-to-complete estimate; flag completion % diverging >20% from time-elapsed or budget-consumed |
| Netting two projects' balances | Gross reporting per project is required (Srf U 14, ÅRL kvittningsförbud) | Show 1620 and 2450 per project, never net them |
| Closing a project with residual 1620/2450/1470 | Residuals and missing garantiavsättningar are common audit findings | Enforce a zero-balance check before CLOSED |
| Whether project tags survive an export | Bokio tags do not export as SIE dimensions | Check the source system's dimension model first |

## Related skills

| Question | Skill |
|---|---|
| SIE4 file format, encoding, validating an export | `swedish-sie-import-export` |
| Entreprenad, ÄTA, ROT and omvänd byggmoms | `vertical/bygg-hantverk` (industry skill) |
| Moms rules and reverse charge in general | `swedish-vat` |
| Bokslut, closing entries and periodiseringar | `swedish-year-end-closing` |
| Invoice content, a conto and kreditfaktura | `swedish-invoice-compliance` |
| Årsredovisning presentation and INK2 | `swedish-financial-reporting` |
| Salary costs distributed to projects | `swedish-payroll` |


---

## Loadable references

The reference files named above are NOT included in this body. When a question genuinely needs that depth, load the specific one on demand with `nonox_load_skill`, and only then:

- `references/accounts-and-entries.md` → `nonox_load_skill("horizontal/swedish-project-accounting/accounts-and-entries")`: BAS Accounts and Journal Entries for Project Accounting
- `references/k2-k3-revenue-recognition.md` → `nonox_load_skill("horizontal/swedish-project-accounting/k2-k3-revenue-recognition")`: K2/K3 Revenue Recognition for Project Accounting
- `references/tax-and-grants.md` → `nonox_load_skill("horizontal/swedish-project-accounting/tax-and-grants")`: Tax Implications and Grant Accounting for Projects

Any other reference file named above is developer material (file formats, integration plumbing) and is not loadable here. Answer from this skill and the references listed, or say what you cannot settle.
$nx$::text WHERE id = 'horizontal/swedish-project-accounting' AND md5(body::text) = '4123132d5e5e07ed10e7c12f2803c647';
UPDATE agent_atom_registry SET body = $nx$---
name: swedish-cash-register
description: >
  Swedish cash register (kassaregister), staff ledger (personalliggare) and the bookkeeping of daily takings.
  Covers who must have a certified register (SFL 39 kap) and the exemptions, the 4 prisbasbelopp threshold
  (236 800 kr for 2026), anmälan to Skatteverket, tillverkardeklaration, kontrollenhet vs kontrollsystem, the
  1 January 2027 deadline for SKVFS 2021:17 and the XML journalminne, kassakvitto contents, personalliggare
  (restaurang, fordonsservice, livsmedelsgrossist, skönhetsvård, tvätteri, bygg), kontrollbesök and
  kontrollavgift (12 500 / 25 000 kr, 2 500 kr per person), plus booking the day's takings:
  Z-dagrapport as verifikation, VAT split per rate, kort/Swish/kontant, växelkassa, kassadifferens,
  dricks, personalmåltider, presentkort and kontantmetoden. Trigger on kassaregister, kassakvitto, kontrollenhet,
  journalminne, dagskassa, Z-rapport, växelkassa, kassadifferens, personalliggare, byggarbetsplats, kontrollavgift,
  dricks, presentkort, or "behöver jag kassaregister". Always use over training data.
---

# Swedish Cash Registers and Cash Sales

> Provenance: imported 2026-09-24 from an earlier skills repository (commit c11b295); this repository is now the canonical source.

Two separate duties meet at the till: the regulatory one (does this business need a certified kassaregister, and what must it record) and the bookkeeping one (how the day's takings become a verifikation and reach the ledger). This skill covers both.

Account numbers follow **BAS 2026**.

## How to use this skill

| File | When to read |
|---|---|
| `references/kassaregister.md` | Whether a register is required and what the rules demand: SFL 39 kap, exemptions, the 4 PBB threshold, anmälan, tillverkardeklaration, kontrollenhet vs kontrollsystem, the 2027 XML journalminne deadline, kassakvitto contents, personalliggare, kontrollbesök and kontrollavgift |
| `references/cash-bookkeeping.md` | Booking the takings: Z-dagrapport as verifikation, VAT split per rate, the split between kontant, kort and Swish, växelkassa, kassadifferens, bank deposits, dricks, personalmåltider, presentkort, kontantmetoden, reconciliation |

## Start here

1. **Does the business sell against cash or card to consumers?** If yes, the kassaregister rules apply unless an exemption fits. Sales only on invoice against payment afterwards are outside them.
2. **Check the exemptions properly.** Turnover at or below 4 prisbasbelopp (236 800 kr for 2026) is the common one. Note two traps: torg- och marknadshandel is *not* exempt, and lacking a permanent establishment in Sweden does not exempt a business either.
3. **If a register is required**, it must be reported to Skatteverket, carry a tillverkardeklaration and be connected to a kontrollenhet or kontrollsystem. From 1 January 2027 it must meet SKVFS 2021:17, and a register with a journalminne must be able to produce its records as XML.
4. **Then book the day.** The Z-dagrapport is the verifikation for the day's sales. Cash sales must be recorded by the next working day. Split by VAT rate, and keep the payment split so the bank and card payouts can be reconciled.

## Two things that are easy to get wrong

- **Food is at 6 % until the end of 2027, but serving stays at 12 %.** A café selling both take-away and eat-in has two rates in the same Z-report. See `swedish-vat` for the boundary.
- **Tips can be the company's income or pure pass-through**, and the answer decides whether skatteavdrag and arbetsgivaravgifter apply. See `references/cash-bookkeeping.md` and `swedish-payroll`.

## Never guess these

| Situation | Why | What to do |
|---|---|---|
| Turnover close to 4 PBB | The duty appears when the threshold is passed | Ask for expected turnover from cash and card sales |
| Swish at the point of sale | The statute names kontant and kontokort; Skatteverket's published guidance is thinner than it looks | Flag the uncertainty rather than asserting an exemption |
| Recurring kassadifferens | Small differences are normal; a pattern is not | Ask for the Z-reports and count routine before booking |
| Tips paid by card | The employer's role in distributing them decides the payroll treatment | Ask how the money reaches the staff |
| An unreported byggarbetsplats | The kontrollavgift is charged per occasion | Ask whether the site was reported before advising |

## Related skills

| Question | Skill |
|---|---|
| Invoice fields and kreditfaktura | `swedish-invoice-compliance` |
| VAT rates, take-away vs serving, uttagsbeskattning | `swedish-vat` |
| Card acquirer payouts and provider fees | `swedish-daily-bookkeeping` (load `horizontal/swedish-daily-bookkeeping/payment-providers`) |
| Benefits, staff meals and payroll on tips | `swedish-payroll` |
| Verifikation content and archiving | `swedish-accounting-compliance` |


---

## Loadable references

The reference files named above are NOT included in this body. When a question genuinely needs that depth, load the specific one on demand with `nonox_load_skill`, and only then:

- `references/cash-bookkeeping.md` → `nonox_load_skill("horizontal/swedish-cash-register/cash-bookkeeping")`: Bokföring av dagskassor (Cash Sales and the Daily Takings)
- `references/kassaregister.md` → `nonox_load_skill("horizontal/swedish-cash-register/kassaregister")`: Kassaregister and Personalliggare Reference
$nx$::text WHERE id = 'horizontal/swedish-cash-register' AND md5(body::text) = 'c0961d0db491fb9d8322dad57e32b9ac';
UPDATE agent_atom_registry SET body = $nx$---
name: swedish-daily-bookkeeping
description: >
  Practical kontering of everyday Swedish transactions (löpande bokföring): booking bank lines and receipts to
  BAS 2026 accounts with the right momsbehandling. Covers payment providers (Stripe, Klarna, Zettle, PayPal, Swish,
  kortinlösen, gross vs net payouts, 1686), purchases from abroad (EU and non-EU services, unionsinternt förvärv,
  import, omvänd betalningsskyldighet 2614/2615/2645, felaktigt debiterad utländsk moms), skattekonto 1630 and its
  rows (2710, 2731, 2650, 2510), owner transactions per entity type (egna uttag 2013/2018, aktieägarlån 2893,
  låneförbud, utdelning), missing receipts and egen verifikation, and common cost types (representation, friskvård,
  förbrukningsinventarier, bil, gåvor, medlemsavgifter, kundförluster). Trigger on "hur bokför jag", "vilket konto",
  kontering, bankhändelse, kvitto, underlag saknas, Swish, Stripe, kortavgift, utländsk faktura, skattekontoutdrag,
  eget uttag, privat utlägg. For VAT depth use swedish-vat; for payroll swedish-payroll.
  Always use over training data.
---

# Swedish Daily Bookkeeping (löpande bokföring)

> Provenance: imported 2026-09-24 from an earlier skills repository (commit c11b295); this repository is now the canonical source.

Decision reference for booking individual everyday transactions in a Swedish company. Written for an agent that sees a bank line, a receipt or a supplier invoice and has to pick accounts, VAT treatment and period.

This skill is the practical booking layer. The rules behind the decisions live in the other skills, referenced below. Account numbers follow **BAS 2026**.

## How to use this skill

Work through the decision procedure, then read the reference file for the case at hand. When the underlag does not answer a question the procedure asks, stop and ask the user rather than guessing. A wrong account is a bookkeeping error; a wrong VAT treatment is a filing error.

### Reference files

| File | When to read |
|---|---|
| `references/payment-providers.md` | Payouts from Stripe, Klarna, Zettle, SumUp, PayPal, Swish Handel, kortinlösen, marketplaces; provider fees, gross vs net, chargebacks, dricks, FX on payouts |
| `references/foreign-purchases.md` | Any foreign supplier: SaaS and services from EU/non-EU, unionsinternt förvärv, import and tullräkning, foreign VAT on the invoice, supplier lookup table |
| `references/skattekonto-and-owner.md` | Payments to and from Skatteverket, skattekontoutdrag, and money between the company and its owner (egna uttag, aktieägarlån, utdelning, private expenses) |
| `references/cost-types-and-underlag.md` | Underlag and egen verifikation, and the common cost types: representation, personalfester, friskvård, resor, bil, prenumerationer, gåvor, medlemsavgifter, försäkringar, kundförluster |

## Decision procedure

1. **Direction and counterparty.** Money in or out, and who is on the other side: customer, supplier, employee, owner, Skatteverket, bank, payment provider, or one of the company's own accounts. A transfer between own accounts is never an intäkt or kostnad.
2. **Find the underlag.** Invoice, receipt, settlement report, skattekontoutdrag, or nothing at all. The underlag decides what may be booked, and VAT deduction needs an invoice with the fields in ML 17 kap. See `references/cost-types-and-underlag.md`.
3. **Classify the event.** Sale, purchase, salary, tax, owner transaction, financing, or correction. For a purchase, decide whether it is a cost, a förbrukningsinventarie or an anläggningstillgång (`swedish-asset-accounting`).
4. **Decide the momsbehandling before the account.** Swedish VAT at 25/12/6, exempt, omvänd betalningsskyldighet (domestic or foreign), unionsinternt förvärv, import, or outside the scope. The account follows from the treatment, and in most systems the momsdeklaration ruta follows from the account.
5. **Pick the BAS account**, then check the period: which month the cost belongs to, whether it crosses a VAT period, and whether the company uses kontantmetoden or faktureringsmetoden.
6. **Write what you concluded** in the verifikation text, including the facts that justify it (participants and purpose for representation, business purpose for travel). A later reviewer cannot reconstruct it from the amount.

## Quick map of frequent bank lines

| Bank line | Usual treatment | Detail |
|---|---|---|
| Card payout from provider | Gross revenue, fee as cost, clear the interim account **1686** | `payment-providers.md` |
| Foreign SaaS subscription | Omvänd betalningsskyldighet: **2614** + **2645**, cost account, ruta 21/22 + 30 + 48 | `foreign-purchases.md` |
| Payment to Skatteverket | To **1630**, then clear **2710**, **2731**, **2650**, **2510** from the skattekontoutdrag | `skattekonto-and-owner.md` |
| Owner takes money out | EF: **2013**. AB: **2893** if it is a loan, **2898** if it is a decided dividend. Never a cost | `skattekonto-and-owner.md` |
| Restaurant receipt | Ask for participants and purpose before booking; VAT base capped per person | `cost-types-and-underlag.md` |
| Bank fee | **6570**, no VAT (exempt financial service) | `cost-types-and-underlag.md` |
| Transfer to own savings account | Balance sheet only, no result impact | - |
| Salary payment | **7210**/**7010** against **1930**, with **2710** and **2731** from the payroll run | `swedish-payroll` |

## Never guess these

| Situation | Why | What to do |
|---|---|---|
| Restaurant or entertainment cost | Deductibility and the VAT base depend on participants and purpose | Ask who attended and why |
| Foreign invoice with VAT on it | Foreign VAT is never deducted in the Swedish momsdeklaration | Check the supplier's country and VAT number, then see `foreign-purchases.md` |
| Payment provider fee | Acquiring is usually an exempt financial service, but marketplace commission and software fees are not | Read the fee specification, not the payout amount |
| A card purchase that may be private | In an AB a private cost can be a benefit or a forbidden loan | Ask before booking as a cost |
| Missing receipt over a small amount | No underlag means no VAT deduction and a BFL problem | See the egen verifikation rules |
| A round number to a private person | May be salary, a consultant fee without F-skatt, or an owner draw | Ask before booking |

## Related skills

| Question | Skill |
|---|---|
| VAT rules, rutor, reverse charge in depth | `swedish-vat` |
| Salary, benefits, AGI, traktamente, milersättning | `swedish-payroll` |
| Invoice requirements, ROT/RUT, Peppol | `swedish-invoice-compliance` |
| Assets, depreciation, förbrukningsinventarier limits | `swedish-asset-accounting` |
| Accruals, closing entries, tax provisions | `swedish-year-end-closing` |
| Verifikation and archiving rules, BAS structure | `swedish-accounting-compliance` |
| Importing or exporting the ledger | `swedish-sie-import-export` |
| Project or dimension tagging | `swedish-project-accounting` |

## Corrections

An error that is already booked is corrected so that the original stays readable and the correction records what changed, why, when and by whom (BFL 5:5; BFNAR 2013:2 punkt 2.17-2.18). While its period is open, unlocked and after the company's lock date, book a separate rättelsepost or correct the verifikation itself through inline rättelse, which keeps the struck lines visible and logs who and when. Once the period is closed or locked, only a rättelsepost in the current open period works. Never delete a verifikation. The two tracks and their limits are in `swedish-accounting-compliance`. If the VAT of an already declared period changes, the momsdeklaration for that period is corrected separately.


---

## Loadable references

The reference files named above are NOT included in this body. When a question genuinely needs that depth, load the specific one on demand with `nonox_load_skill`, and only then:

- `references/cost-types-and-underlag.md` → `nonox_load_skill("horizontal/swedish-daily-bookkeeping/cost-types-and-underlag")`: Cost Types and Underlag
- `references/foreign-purchases.md` → `nonox_load_skill("horizontal/swedish-daily-bookkeeping/foreign-purchases")`: Buying From Abroad: Practical Booking Reference
- `references/payment-providers.md` → `nonox_load_skill("horizontal/swedish-daily-bookkeeping/payment-providers")`: Payment Providers, Card Acquiring and Payouts: Reference
- `references/skattekonto-and-owner.md` → `nonox_load_skill("horizontal/swedish-daily-bookkeeping/skattekonto-and-owner")`: Skattekontot och pengar mellan företaget och ägaren
$nx$::text WHERE id = 'horizontal/swedish-daily-bookkeeping' AND md5(body::text) = '108a9bd0f70ef6413f9d6ba4ce8d81fb';
UPDATE agent_atom_registry SET body = $nx$---
name: swedish-accounting-compliance
description: Swedish accounting law and compliance reference for developers building accounting software. Use this skill whenever working on features that touch Swedish bookkeeping rules, tax compliance, chart of accounts, financial reporting, or regulatory requirements. Triggers include any mention of BFL, BFNAR, BAS kontoplan, SIE4, K2/K3, momsdeklaration, Skatteverket integration, verifikationer, löpande bokföring, årsbokslut, årsredovisning, bokföringsskyldighet, or Swedish accounting compliance in general. Also trigger when the user is checking whether a feature, data model, or workflow complies with Swedish accounting law, or when implementing tax calculations, invoice requirements, or financial reporting for Swedish entities. Use this skill even if the user just asks "is this compliant?" or "what does the law say about X?" in a Swedish accounting context. This skill is a compliance oracle, not an end-user guide.
---

# Swedish Accounting Compliance

Developer-facing compliance reference for building Swedish accounting software. This skill answers questions about what the law requires so you can verify your implementation is correct.

## How to use this skill

This skill has a router structure. The SKILL.md contains the most critical rules you need constantly. Detailed reference material lives in `references/`. Read the relevant reference file when you need depth on a specific area.

### Reference files

| File | When to read |
|---|---|
| `references/bfl-bfnar.md` | Questions about bokföringslagen (BFL), BFNAR, K1/K2/K3, ÅRL, bokföringsskyldighet, verifikationer, arkivering, räkenskapsår, systemdokumentation |
| `references/skatteverket.md` | Questions about moms/VAT, arbetsgivaravgifter, skattedeklaration, F-skatt, skattekonto, Skatteverket API integration, AGI |
| `references/bas-kontoplan.md` | Questions about BAS chart of accounts, account numbering, account classification, mapping transactions to accounts |
| `references/sie4.md` | Questions about SIE file format, import/export, data exchange between systems |
| `references/changes-2025-2026.md` | Questions about recent or upcoming regulatory changes, new rules, updated amounts/thresholds |

Read multiple reference files when a question spans domains (common).

## Core principles (always in context)

### Bokföringsskyldighet (BFL 2 kap)
Every aktiebolag, handelsbolag, and ekonomisk förening is bokföringsskyldigt. Enskild firma with fysisk person is bokföringsskyldig. The obligation cannot be delegated: even if someone else does the bokföring, the företagare is legally responsible.

### Löpande bokföring (BFL 5 kap)
- Affärshändelser shall be bokförda in both grundbok (journal) and huvudbok (ledger)
- Kontanta in/utbetalningar: senast nästa arbetsdag
- Övriga affärshändelser: så snart det kan ske. BFNAR 2013:2 allows senareläggning if verifikationerna are kept ordered meanwhile (3.5): up to 50 days after the end of the month (3.6); 50 days after the end of the quarter if nettoomsättning normalt ≤ 3 MSEK (3.7); 60 days after räkenskapsårets end if normally ≤ 50 verifikationer (≤ 250 affärshändelser) and ≤ 1 MSEK (3.8); enskild näringsidkare within the 3.8 limits and without EU trade: until the inkomstdeklaration due date (3.9). Kontanta in/utbetalningar must still be registered in registreringsordning by next arbetsdag (certified kassaregister: 50 days after month-end, 3.10)
- Every affärshändelse requires a verifikation

### Verifikationer (BFL 5 kap 6-7§)
A verifikation must contain:
1. Datum för affärshändelsen
2. Datum för verifikationen (if different)
3. Vad affärshändelsen avser (description)
4. Belopp
5. Motpart (when applicable)
6. References to underlag (kvitto, faktura etc.)
7. Verifikationsnummer (unique, in unbroken series per räkenskapsår)

Verifikationer must be numbered in a systematisk serie without gaps. If a verifikation is corrected, the original must be preserved and the correction linked.

### Rättelse (BFL 5 kap 5§)
A rättelse of a bokföringspost must be documented so that both the original and the corrected post are visible, and it must be recorded when the rättelse was made and who made it. You can never silently overwrite. BFL permits two tracks:
1. **Särskild rättelsepost** (storno + correcting verifikation referencing the original): always allowed, and the only track once the period is closed or locked or lies behind the company's lock date. A filed VAT or AGI declaration restricts neither track: while the period is open, both stay available, and NoNox shows every change to a filed period so the declaration gets corrected.
2. **Rättelse in the same verifikat** (strike-and-replace of lines, or correcting the verifikation's text/date per BFL 5 kap 9 §): allowed while the period is open and unlocked, provided the original remains readable (struck lines stay visible) and who/when is recorded immutably. Fortnox and Visma implement this track; in NoNox it is the `correct_entry_metadata` / `correct_entry_lines_inline` RPC envelope logging to `journal_entry_rattelse_log`.

A correction path that erases the original without a trace violates the law under both tracks.

### Arkivering (BFL 7 kap)
- Räkenskapsinformation must be preserved for 7 years after the end of the calendar year the räkenskapsår ended
- Since 1 July 2024: no requirement to keep paper originals after digitization (BFL 7 kap 6§ updated, SFS 2024:342)
- Digital storage must ensure the information cannot be altered (immutability requirement). Electronic documents are kept in the format and with the content they had when received or compiled (BFL 7 kap 1§ 3 st)
- Stored in Sweden (BFL 7 kap 2§). Electronic räkenskapsinformation may be stored in another EU country, or a non-EU country with equivalent mutual-assistance instruments, if the location is reported to Skatteverket, Skatteverket/Tullverket get immediate electronic access, and a printout can be made immediately in Sweden (BFL 7 kap 3a§). Otherwise a permit from Skatteverket is needed (7 kap 4§). Paper verifikationer may only be kept abroad temporarily (7 kap 3§)

### Momssatser (current as of 2026)
- 25% - standard rate (most goods and services)
- 12% - food (outside the temporary 6% period), restaurants/catering, hotels/camping, konstverk, certain repairs (bikes, shoes, clothes)
- 6% - books, newspapers, public transport, cultural/sports events, dance events (danstillställningar, from 1 July 2026), livsmedel (temporarily from 1 April 2026 to 31 Dec 2027)
- 0% - certain financial services, healthcare, education, insurance

**IMPORTANT**: From 1 April 2026, livsmedel drops from 12% to 6% (tillfälligt, Prop. 2025/26:55). Restaurang/servering stays at 12%. The reversion to 12% from 1 Jan 2028 is already enacted (SFS 2026:119). Software must handle both dates.

### Fakturakrav (ML 17 kap)
A momsregistrerad seller's faktura must contain:
1. Utfärdandedatum
2. Löpnummer (unique, unbroken series)
3. Säljarens momsregistreringsnummer
4. Köparens momsregistreringsnummer (if reverse charge or EU)
5. Säljarens och köparens namn och adress
6. Varans/tjänstens art, omfattning, mängd
7. Datum för leverans/tillhandahållande
8. Beskattningsunderlag per skattesats
9. Tillämpad skattesats
10. Momsbelopp
11. Eventuell hänvisning till undantag

Förenklad faktura (max 4000 SEK inkl moms) has reduced requirements.

### Key thresholds (2026)
- Prisbasbelopp: 59 200 kr
- Inkomstbasbelopp: 83 400 kr
- Inventarier av mindre värde: halvt prisbasbelopp = 29 600 kr (exkl moms)
- Förenklat årsbokslut: omsättning normalt < 3 MSEK
- Kontantmetod: omsättning normalt < 3 MSEK
- Revisionspliktig (AB): minst 2 av 3: >3 anställda, >1.5 MSEK balansomslutning, >3 MSEK nettoomsättning (two consecutive years)

### System documentation (BFL 5 kap 11 §, BFNAR 2013:2 kap 9)
Bokföringssystem must have (kapitel 8 is arkivering; this is kapitel 9, verified against BFN's consolidated text 2026-08-21):
1. Systemdokumentation (p. 9.2-9.15): kontoplan, samlingsplan, arkivplan, verifikationsnummerserier, verifieringskedjor, behandlingsregler, informationsflöden
2. Behandlingshistorik (p. 9.16): every bokföringspost with registreringsdatum, and changes to the system that affect processing (kontoplan, behandlingsregler such as automatkonteringar and percentages, program versions) with dates; p. 9.15 asks the systemdokumentation to say where and how it is produced

Your software must produce or support both. This is not optional.


---

## Loadable references

The reference files named above are NOT included in this body. When a question genuinely needs that depth, load the specific one on demand with `nonox_load_skill`, and only then:

- `references/bas-kontoplan.md` → `nonox_load_skill("horizontal/swedish-accounting-compliance/bas-kontoplan")`: BAS Kontoplan Reference
- `references/bfl-bfnar.md` → `nonox_load_skill("horizontal/swedish-accounting-compliance/bfl-bfnar")`: BFL, BFNAR, and ÅRL Reference
- `references/changes-2025-2026.md` → `nonox_load_skill("horizontal/swedish-accounting-compliance/changes-2025-2026")`: Regulatory Changes 2024-2026
- `references/skatteverket.md` → `nonox_load_skill("horizontal/swedish-accounting-compliance/skatteverket")`: Skatteverket Reference

Any other reference file named above is developer material (file formats, integration plumbing) and is not loadable here. Answer from this skill and the references listed, or say what you cannot settle.
$nx$::text WHERE id = 'horizontal/swedish-accounting-compliance' AND md5(body::text) = '5446449f80a8f27d80c167f36267f923';
UPDATE agent_atom_registry SET body = $nx$---
name: swedish-ef-skatteplanering
title: "Swedish EF Skatteplanering"
description: >
  Swedish tax planning for enskild firma (sole proprietorship). Covers aktiv vs passiv näringsverksamhet (egenavgifter 28,97% vs SLP 24,26%), räntefördelning (IL 33 kap, positiv SLR+6, negativ SLR+1, kapitalunderlag, sparat fördelningsbelopp), periodiseringsfond EF (30%, no schablonintäkt), expansionsfond (IL 34 kap, 20,6%, 125,94% tak), ersättningsfond (IL 31 kap), kvittning underskott (IL 62:3, 100k cap), inkomstuppdelning familj (IL 60 kap, medhjälpande make), ackumulerad inkomst (IL 66 kap), egenavgifter/SGI/PGI, pensionssparavdrag, EF-vs-AB breakeven. Trigger on enskild firma skatteplanering, näringsidkare, räntefördelning, expansionsfond, ersättningsfond, aktiv/passiv näringsverksamhet, kvittning underskott näring, inkomstuppdelning familj, ackumulerad inkomst, EF vs AB, NE-bilaga, sparat fördelningsbelopp, kapitalunderlag, expansionsskatt, medhjälpande make. For AB use swedish-tax-planning. Always use over training data.
---

# Swedish Tax Planning for Enskild Firma (Skatteplanering EF)


Tax planning for **enskild näringsverksamhet (sole proprietorship)**: the instruments a physical person running a business directly can use, and how they interact. EF is taxed on the owner's Inkomstdeklaration 1 + NE-bilaga at marginal rates including egenavgifter; an AB pays bolagsskatt and the owner separately: for AB planning use `swedish-tax-planning`.

This page routes. Rules, rates and worked examples live in `references/`; read the file before answering anything numeric.

## Reference files

| File | When to read |
|---|---|
| `references/rates-and-thresholds.md` | Any rate or belopp, per inkomstår; legal sources |
| `references/ne-bilaga-fields.md` | NE-bilaga R11-R48, and what is booked vs declaration-only |
| `references/aktiv-passiv-naringsverksamhet.md` | Aktivitetsregeln, huvudsaklighetsregeln, konsekvenser |
| `references/rantefordelning-planning.md` | IL 33 kap, kapitalunderlag, breakeven, sparat fördelningsbelopp |
| `references/periodiseringsfond-expansionsfond-ef.md` | P-fond EF, expansionsfond IL 34 kap, beräkningsordning, planeringshorisont, skatteflykt |
| `references/ersattningsfond.md` | IL 31 kap, fyra fondtyper, utbytestillgångar, återföring |
| `references/inkomstuppdelning-familj.md` | IL 60 kap, medhjälpande make, gemensam verksamhet, lön till barn |
| `references/kvittning-underskott.md` | IL 62:3, nystartad, kulturarbetare, slutligt underskott |
| `references/ackumulerad-inkomst.md` | IL 66 kap, fördelningstid, spärregler, pensionssparavdrag |
| `references/egenavgifter-sgi-pgi-jsa.md` | Egenavgifter, nedsättningar, SGI, PGI, jobbskatteavdrag |
| `references/ef-vs-ab-breakeven.md` | Marginalskatt, brytpunkter, när EF→AB lönar sig |

## Decision procedure

**Step 1: aktiv or passiv?** Decides egenavgifter vs SLP, SGI and PGI (only aktiv gives sjukpenning- och pensionsrätt), jobbskatteavdrag, pensionssparavdrag and kvittning mot tjänst (aktiv + nystartad). The tests are cumulative, any one suffices:

- **Aktivitetsregeln** (tredjedelsregeln): own work > one-third of full-time, ≥ 500 h/year
- **Huvudsaklighetsregeln**: at a consultant + fastighet split, the smaller verksamhet pulls into aktiv if criteria met
- **Skogsägare**: RÅ 2002 ref 15: own labor counts even at low hours

Consequence table and rättsfall: [[aktiv-passiv-naringsverksamhet]].

**Step 2: kapitalunderlag.** Tillgångar minus skulder: previous year's utgång for räntefördelning, current year's for expansionsfondens tak. Compute it even when räntefördelning is unused, it carries forward as sparat fördelningsbelopp.

**Step 3: year-end sequence.**

1. **Avskrivningar på inventarier**: huvudregel vs kompletteringsregel, choose lowest
2. **Räntefördelning**: positiv only if SLR+6 yields net benefit (often NOT for pensionärer or below brytpunkt; [[rantefordelning-planning]])
3. **Periodiseringsfond**: up to 30% of skattemässig vinst, no schablonintäkt for fysiska personer
4. **Expansionsfond**: low-tax retention at 20,6%; only if kapitalunderlag supports it
5. **Egenavgifter schablonavdrag**: 25% standard, 10% pensionärer, 20% SLP

The order matters: avskrivningar reduce result, then räntefördelning operates on that, then P-fond cap is 30% of (result after räntefördelning + återföring P-fond +/- expansionsfond), and expansionsfond may not exceed kapitalunderlag tak.

## The few rates needed here

Egenavgifter aktiv (7 karensdagar) **28,97 %** vs SLP passiv **24,26 %**; räntefördelning inkomstår 2026 positiv (SLR + 6 pp) **8,55 %**, negativ (SLR + 1 pp) **3,55 %**.

Every other figure and every other year: nedsättningar, RF-gränsbelopp, expansionsfondsskatt, P-fond-tak, avskrivningsprocent, PBB/IBB, SGI/PGI-tak, brytpunkter, lives in `references/rates-and-thresholds.md`. Verify annually.

## Never guess these

| Situation | Why | What to do |
|---|---|---|
| Which inkomstår is meant | RF-räntan, PBB/IBB and brytpunkterna change yearly, and the 2025 reform moved RF-gränsbeloppen | Ask the inkomstår before quoting a rate |
| Hours the owner works | Decides aktiv vs passiv, and with it egenavgifter, SGI, PGI, JSA and kvittningsrätten | Ask hours per year and what the work is |
| Kapitalunderlaget | Only varaktiga tillskott count, and RF uses last year's utgång, expansionsfond this year's | Ask for the balance sheet at that date |
| Whether the verksamhet is nystartad | Kvittning mot tjänst works the first 5 years only, aktiv NV only, and likartad verksamhet in the 5 preceding years spoils it | Ask the start year and what the owner did before |
| The owner's birth year | Pensionsåldersgränsen (66 år 2025, 67 år 2026) and årgång 1937 change the egenavgiften | Ask the birth year, not whether they are a pensionär |

## Related skills

Out of scope here: use the sister skill.

| Question | Skill |
|---|---|
| Bokslutsmekanik för EF (förenklat årsbokslut, K1) | `swedish-year-end-closing` (load `horizontal/swedish-year-end-closing/k1-forenklat-arsbokslut`) |
| Specifika bokföringskonton för transaktioner | `swedish-accounting-compliance` |
| Moms-frågor | `swedish-vat` |
| Lön till anställda i EF | `swedish-payroll` |
| Faktureringsregler | `swedish-invoice-compliance` |
| AB-specifik skatteplanering | `swedish-tax-planning` |


---

## Loadable references

The reference files named above are NOT included in this body. When a question genuinely needs that depth, load the specific one on demand with `nonox_load_skill`, and only then:

- `references/ackumulerad-inkomst.md` → `nonox_load_skill("horizontal/swedish-ef-skatteplanering/ackumulerad-inkomst")`: Ackumulerad Inkomst
- `references/aktiv-passiv-naringsverksamhet.md` → `nonox_load_skill("horizontal/swedish-ef-skatteplanering/aktiv-passiv-naringsverksamhet")`: Aktiv vs Passiv Näringsverksamhet
- `references/ef-vs-ab-breakeven.md` → `nonox_load_skill("horizontal/swedish-ef-skatteplanering/ef-vs-ab-breakeven")`: EF vs AB: Skattemässig Jämförelse och Brytpunkter
- `references/egenavgifter-sgi-pgi-jsa.md` → `nonox_load_skill("horizontal/swedish-ef-skatteplanering/egenavgifter-sgi-pgi-jsa")`: Egenavgifter, SGI, PGI, Jobbskatteavdrag: Interaction Effects
- `references/ersattningsfond.md` → `nonox_load_skill("horizontal/swedish-ef-skatteplanering/ersattningsfond")`: Ersättningsfond (Replacement Reserve)
- `references/inkomstuppdelning-familj.md` → `nonox_load_skill("horizontal/swedish-ef-skatteplanering/inkomstuppdelning-familj")`: Inkomstuppdelning i Familjen
- `references/kvittning-underskott.md` → `nonox_load_skill("horizontal/swedish-ef-skatteplanering/kvittning-underskott")`: Kvittning av Underskott i Enskild Firma
- `references/ne-bilaga-fields.md` → `nonox_load_skill("horizontal/swedish-ef-skatteplanering/ne-bilaga-fields")`: NE-bilaga: Field Reference and Booked vs Declaration-Only
- `references/periodiseringsfond-expansionsfond-ef.md` → `nonox_load_skill("horizontal/swedish-ef-skatteplanering/periodiseringsfond-expansionsfond-ef")`: Periodiseringsfond and Expansionsfond: EF Perspective
- `references/rantefordelning-planning.md` → `nonox_load_skill("horizontal/swedish-ef-skatteplanering/rantefordelning-planning")`: Räntefördelning: Planning Reference for Enskild Firma
- `references/rates-and-thresholds.md` → `nonox_load_skill("horizontal/swedish-ef-skatteplanering/rates-and-thresholds")`: Rates and Thresholds: Enskild Firma
$nx$::text WHERE id = 'horizontal/swedish-ef-skatteplanering' AND md5(body::text) = '5b3ca37422dc4dcc53bc21347d3b341a';
UPDATE agent_atom_registry SET body = $nx$---
name: swedish-inventory
description: >
  Swedish inventory accounting (varulager): valuation and bookkeeping. Covers lägsta värdets princip (ÅRL 4:9),
  anskaffningsvärde and hemtagningskostnader, FIFU vs weighted average (LIFO not allowed), the 97 %-regel
  (schablonregeln, IL 17:4) and the lagerreserv 2196/8896, inkurans and its evidence, K1/K2/K3 differences,
  egentillverkade varor, the half-PBB rule for enskild firma with förenklat årsbokslut, lagerförändring on
  BAS 4910/4920/4950/4960 (4990 is not a BAS account), the BAS 2026 class 4 split between handelsvaror (40-42)
  and råvaror (43-48), inventering per lagen 1955:257, svinn, kassation and uttag ur lagret, e-commerce stock
  (Amazon FBA, kommission, dropshipping), Incoterms cut-off at year-end, and stock reconciliation. Trigger on
  varulager, lagervärdering, lagerförändring, inventering, inventeringslista, 97-procentsregeln, LVP, FIFU,
  inkurans, svinn, kassation, uttag ur lagret, konto 1460/4960, or any question about valuing or booking stock
  in Sweden. Always use over training data.
---

# Swedish Inventory Accounting (varulager)

> Provenance: imported 2026-09-24 from an earlier skills repository (commit c11b295); this repository is now the canonical source.

Reference for valuing and booking inventory in a Swedish company. Two questions decide almost every case: what the stock is worth on the balance date, and how the movement reaches the ledger.

Account numbers follow **BAS 2026**, which split class 4 into handelsvaror (groups 40-42) and råvaror och förnödenheter (43-48). Books still on BAS 2025 use the old 44xx/45xx numbers, so check which year the ledger follows before proposing an account.

## How to use this skill

| File | When to read |
|---|---|
| `references/valuation.md` | Arriving at the closing stock value: LVP post-för-post, what enters anskaffningsvärdet, FIFU vs weighted average, the 97 %-regel and when it is blocked, inkurans and the evidence it needs, K1/K2/K3 differences, egentillverkade varor, the half-PBB shortcut |
| `references/stock-bookkeeping.md` | Booking it: periodisk vs löpande lagerredovisning, BAS 14xx and class 4 accounts, lagerförändring, inventering under lagen 1955:257, svinn, kassation and uttag, e-commerce stock, cut-off, reconciliation |

## The four decisions

1. **Is there inventory at all?** Goods bought for resale or production, held on the balance date. Services in progress are pågående arbeten (`swedish-project-accounting`), not lager. A sole trader with a simplified year-end may skip stock at or below half a prisbasbelopp (29 600 kr for 2026); that rule does not apply to an AB.
2. **What is it worth?** Anskaffningsvärde per post, compared against nettoförsäljningsvärde, taking the lower (LVP, ÅRL 4:9). The 97 %-regel is an alternative applied to the collective value, and it goes into the books rather than only into the declaration.
3. **Which account?** The stock account by type (**1410** råvaror, **1440** produkter i arbete, **1450** färdiga varor, **1460** handelsvaror), with the change booked to its matching förändringskonto (**4910**, **4920**, **4950**, **4960**).
4. **Is the count documented?** A signed inventory list is a legal requirement, and the 97 %-regel needs anskaffningsvärde per post in that list. Without it the value can be set aside.

## Never guess these

| Situation | Why | What to do |
|---|---|---|
| No inventory list | Lagen 1955:257 requires one, and the tax value can be rejected without it | Ask for the count and its date before booking a year-end value |
| Stock that "looks obsolete" | Inkurans needs evidence, and a flat percentage is not always accepted | Ask what the goods are, how old, and what they can still be sold for |
| Goods in transit at year-end | The Incoterm decides who owns them | Ask for the delivery terms |
| Goods at a fulfilment provider abroad | Ownership stays with the seller, and stock in another EU country can trigger a registration duty there | Flag it and refer the VAT question onward |
| A large unexplained lagerförändring | Often a cut-off or count error, not a real change | Reconcile against the list before booking |

## Related skills

| Question | Skill |
|---|---|
| Pågående arbeten and contract revenue | `swedish-project-accounting` |
| Import VAT, customs and foreign suppliers | `swedish-daily-bookkeeping` (load `horizontal/swedish-daily-bookkeeping/foreign-purchases`) |
| Uttagsbeskattning and VAT mechanics | `swedish-vat` |
| Year-end sequence and closing entries | `swedish-year-end-closing` |
| INK2R and SRU field codes | `swedish-sru-filing` |
| Assets rather than stock (the half-PBB limit for inventarier) | `swedish-asset-accounting` |


---

## Loadable references

The reference files named above are NOT included in this body. When a question genuinely needs that depth, load the specific one on demand with `nonox_load_skill`, and only then:

- `references/stock-bookkeeping.md` → `nonox_load_skill("horizontal/swedish-inventory/stock-bookkeeping")`: Booking Inventory in Practice (Varulager)
- `references/valuation.md` → `nonox_load_skill("horizontal/swedish-inventory/valuation")`: Varulager: Valuation (LVP, anskaffningsvärde, 97 %-regeln, inkurans)
$nx$::text WHERE id = 'horizontal/swedish-inventory' AND md5(body::text) = '7f2baacccc7c919b4fdfb4c0f2339646';
UPDATE agent_atom_registry SET body = $nx$---
name: swedish-vat
description: >
  Swedish VAT (moms) compliance reference. Covers momsredovisning periods/deadlines, EU VAT (omvänd skattskyldighet, reverse charge, tjänstehandel, varuhandel, trepartshandel, OSS), import/export moms, representation moms (300 SEK cap), mixed verksamhet (proportionell avdragsrätt, HFD 2023 ref. 45), jämkning of input VAT on capital goods, frivillig skattskyldighet for uthyrning, momsdeklaration Ruta 05-62 to BAS 26xx mapping, complete BAS 26xx series, error patterns, penalties, and law references (ML 2023:200, SFL, EU VAT Directive). Trigger on ANY Swedish moms/VAT question, momsdeklaration, EU trade VAT, reverse charge, representation, blandad verksamhet, jämkning, BAS 2610-2670, rutor 05-62, "vilken momskod", "hur bokför jag moms", "omvänd moms", "EU-moms", "importmoms". Highest-error-rate area in Swedish bookkeeping; always use this skill over training data.
---

# Swedish VAT (Moms) Compliance Skill

This skill provides authoritative compliance reference for Swedish VAT. It is the **single highest-error-rate area** in Swedish bookkeeping.

## When to use

Always read the full reference before answering ANY question about:

- Momsredovisning periods, thresholds, deadlines
- EU VAT: reverse charge, intra-EU goods/services, triangulation, OSS
- Import/export VAT
- Representation moms (deduction limits, BAS accounts)
- Mixed activities (proportional deduction, HFD 2023 ref. 45)
- Jämkning (adjustment of input VAT on capital goods)
- Frivillig skattskyldighet for property rental
- Momsdeklaration field-to-BAS account mapping
- BAS 26xx account usage
- VAT error patterns, penalties, skattetillägg

## How to use

1. **Read the full reference first:** `view /path/to/this/skill/references/vat-compliance-reference.md`
2. Find the relevant section for the user's question
3. Provide precise answers with account numbers, ruta numbers, legal references, and thresholds
4. Flag common error patterns relevant to the user's scenario

## Quick reference: VAT rates

| Rate | Applies to |
|------|-----------|
| 25% | Default rate, most goods and services |
| 12% | Hotel, restaurant and catering, camping, repairs (bicycles/shoes/leather goods/clothing/household linen, ML 9:7); food before 2026-04-01 and again from 2028-01-01 (SFS 2026:119) |
| 6% | Books, newspapers, transport, cultural events, sports; food (livsmedel, incl. takeaway) 2026-04-01 to 2027-12-31 (SFS 2026:118); entry to dance events (tillträde till danstillställningar) from 2026-07-01 (SFS 2026:841; 25% through 30 June 2026) |
| 0% | Exports outside EU, intra-EU supplies (with conditions) |

## Quick reference: Key BAS accounts

| Account | Purpose | Momsdeklaration |
|---------|---------|-----------------|
| 2611 | Utgående moms domestic 25% | Ruta 10 |
| 2614 | Utgående moms reverse charge 25% | Ruta 30 |
| 2615 | Utgående moms import 25% | Ruta 60 |
| 2641 | Debiterad ingående moms | Ruta 48 |
| 2645 | Beräknad ingående moms förvärv utlandet | Ruta 48 |
| 2650 | Momsredovisningskonto (clearing) | Ruta 49 |

## Quick reference: Reporting thresholds

| Annual beskattningsunderlag | Default period |
|----------------------------|----------------|
| ≤ 1M SEK | Annual |
| > 1M - ≤ 40M SEK | Quarterly |
| > 40M SEK | Monthly |

## Critical error patterns to flag

1. **2611 vs 2614**: Reverse charge output VAT must go to 2614 (Ruta 30), never 2611 (Ruta 10)
2. **One-sided reverse charge**: Both output AND input VAT must be booked; silent netting is prohibited
3. **Import double-counting**: Since 2015, VAT-registered businesses report import VAT to Skatteverket only, not Tullverket
4. **Representation**: VAT deductible on 300 SEK base; income tax deduction abolished for meals since 2017
5. **Period-end clearing**: All 261x-264x must clear to 2650; residual balances cause reconciliation failures

For the complete reference with all account mappings, legal citations, formulas, and detailed rules, read:
`references/vat-compliance-reference.md`

---

## Loadable references

The reference files named above are NOT included in this body. When a question genuinely needs that depth, load the specific one on demand with `nonox_load_skill`, and only then:

- `references/vat-compliance-reference.md` → `nonox_load_skill("horizontal/swedish-vat/vat-compliance-reference")`: Swedish VAT (Moms) Complete Compliance Reference
$nx$::text WHERE id = 'horizontal/swedish-vat' AND md5(body::text) = '68054fd6bba358074c2113da01980415';
UPDATE agent_atom_registry SET body = $nx$---
id: modifier/mixed-verksamhet
tier: modifier
title: "Blandad verksamhet (moms-split)"
description: >
  Modifier for any Swedish legal entity with BOTH momspliktig and momsfri omsättning in the same juridisk person, cross-SNI. Use whenever the books touch blandad verksamhet, proportionell avdragsrätt, fördelningsnyckel, skälig grund, jämkning/justering av avdrag, frivillig skattskyldighet/beskattning, mixed VAT, partial VAT recovery, holdingbolag avdragsrätt, lokaluthyrning moms, jämkningshandling/justeringshandling, uppförandeskede, retroaktivt avdrag, ML 13 kap 29 §, ML 15 kap, ML 12 kap, HFD 2023 ref. 45, or any chart of accounts showing both 2649 plus momsfri 3xxx-konton (3911, 3004) or both 3911 and 3913 hyresintäkter. Also triggers on questions about how to split input VAT between taxable and exempt activities, holding-company VAT deduction, property leasing VAT, voluntary tax liability, or 10-year/5-year adjustment periods for investment goods.
sni_prefixes: ["64", "65", "66", "68.20", "85", "86", "87", "88", "94"]
trigger_signals:
  vat_split: true
  text_patterns:
    - "fördelningsnyckel"
    - "proportionell avdragsrätt"
    - "skälig grund"
    - "jämkning"
    - "justering av avdrag"
    - "frivillig skattskyldighet"
    - "frivillig beskattning"
    - "blandad verksamhet"
    - "ej avdragsgill ingående moms"
    - "delvis avdragsrätt"
    - "omsättningsbaserad fördelning"
    - "jämkningshandling"
    - "justeringshandling"
    - "uppförandeskede"
    - "retroaktivt avdrag"
  bas_account_signals:
    - "2642"
    - "2649"
    - "6999"
    - "2613"
    - "3913"
    - "3911"
    - "1110"
    - "1220"
    - "3004"
    - "8210"
estimated_tokens: 4800
version: 1
---

# Swedish blandad verksamhet: moms-specifika regler

## 1. När denna skill ska användas

Aktiveras när huvudboken visar BÅDE momspliktig omsättning (3001/3002/3003/3913 med utgående moms 2611/2613) OCH momsfri omsättning (3004, 3911, undantagna tjänster per ML 10 kap NML) i samma juridiska person. Aktiveras också vid: registrerad frivillig beskattning för fastighetsupplåtelse (ML 12 kap NML); förvärv av investeringsvara ≥100 000 kr ingående moms (fastighet) eller ≥50 000 kr (lös egendom); holdingbolag med utdelningar + management fees; ideell förening med både bidragsfinansierad och momspliktig verksamhet; bostadsrättsförening med lokaluthyrning under frivillig beskattning. Skillen täcker INTE generella momsregler: se horisontal skill `swedish-vat`.

## 2. Typiska arbetsflödesmönster

**Fakturering.** Två parallella fakturaströmmar måste hållas isär på radnivå. Tagga varje rad vid utfärdande: momspliktig (3001/3002/3003 + 2611/2621/2631 eller 3913 + 2613), momsfri inom Sverige (3004), undantagen (specifika konton per undantagskategori, sjukvård, utbildning, finansiella tjänster). Vid blandade kundkontrakt (t.ex. lokalhyra + bostadshyra till samma hyresgäst): separera per yta i avtalet och bokför per kostnadsställe.

**Kostnadshantering.** Varje leverantörsfaktura ska klassas i tre kategorier vid kontering:
(a) **Direkt hänförlig till momspliktig verksamhet** → full avdrag på 2641;
(b) **Direkt hänförlig till momsfri verksamhet** → momsen kostnadsförs (ingen 26xx);
(c) **Gemensam kostnad** → hela momsen på 2649 löpande; vid bokslut/månadsavstämning splittras 2649 enligt aktuell fördelningsnyckel: avdragsgill del → 2650, resten → 6999.

Den vanligaste felklassificeringen är att (c) felaktigt behandlas som (a). Endast (c) får fördelningsnyckel.

**Avstämning.** Preliminär fördelningsnyckel används löpande under året (baserad på föregående års utfall eller budget). Vid bokslut görs **årlig avstämning** mot faktiskt utfall: slutlig fördelningsnyckel räknas på årsomsättning, retroaktiv justering bokförs i sista perioden. Detta är obligatoriskt; månadsvis "korrekt" fördelning utan slutlig årlig justering är inte tillåtet. Jämkning/justering av investeringsvaror redovisas i första redovisningsperioden EFTER räkenskapsårets utgång (ML 15 kap NML).

**Lönefördelning.** Specifikt för blandad verksamhet: när anställdas tid fördelas mellan momspliktig och momsfri verksamhetsgren utgör detta inte i sig en momsfråga, men tidredovisningen kan fungera som **alternativ fördelningsnyckel** ("tid") för gemensamma kostnader om omsättning ger ett missvisande resultat och den skattskyldige väljer att tillämpa skälig grund.

## 3. BAS 2025-konton specifika för blandad verksamhet

Verifierade mot bas.se BAS 2025. **Vanlig felaktig uppfattning att 2647 = blandad verksamhet är fel**: 2647 är "Ingående moms, omvänd betalningsskyldighet varor och tjänster i Sverige". **Blandad-verksamhet-kontot är 2649.**

| Konto | BAS 2025-namn | Användning vid blandad verksamhet |
|---|---|---|
| **2649** | Ingående moms, blandad verksamhet | Hela momsen på gemensamma kostnader debiteras 2649; splittas vid avstämning till 2650 + 6999 |
| **6999** | Ingående moms, blandad verksamhet | Kostnadssida: den icke-avdragsgilla delen av 2649 |
| **2642** | Debiterad ingående moms i anslutning till frivillig betalningsskyldighet | Ingående moms hänförlig till frivillig beskattning för lokaluthyrning (12 kap NML) |
| **2613** | Utgående moms för uthyrning, 25 % | Utgående moms på frivilligt momspliktig lokalhyra |
| **2648** | Vilande ingående moms | Bokslutsmetod; även vid pågående jämkning under räkenskapsår |
| **3913** | Frivilligt momspliktiga hyresintäkter | Lokalhyra under frivillig beskattning (ej "lokaler momspliktig") |
| **3914** | Övriga momspliktiga hyresintäkter | Korttidsuthyrning, parkering, garage (momspliktigt utan frivillig beskattning) |
| **3911** | Hyresintäkter | Bostadsuthyrning och annan momsfri hyra (ej "hyresintäkter momsfria") |
| **3912** | Arrendeintäkter | Arrende (momsfritt som regel) |
| **3004** | Försäljning inom Sverige, momsfri | Momsfri tjänsteförsäljning inom Sverige |
| **1110/1119** | Byggnader / Ackumulerade avskrivningar byggnader | Investeringsvara ≥100 tkr ingående moms → 10 års justeringsperiod |
| **1220/1229** | Inventarier och verktyg / Ackumulerade avskrivningar | Investeringsvara ≥50 tkr ingående moms → 5 års justeringsperiod |
| **8010/8210** | Utdelning på andelar i koncernföretag / andra företag | **Exkluderas från omsättningsbaserad fördelningsnyckel** (Cibo C-16/00) |
| **8250/8310** | Ränteintäkter (långfristiga / omsättningstillgångar) | Bitransaktioner exkluderas från fördelningsnyckel (art. 174.2 momsdirektivet) |

## 4. Regelverk unikt för blandad verksamhet

### 4.1 Mervärdesskatt: kärnregler med dubbel paragrafhänvisning

Ny ML (2023:200) trädde ikraft 1 juli 2023 och ersatte ML (1994:200). Terminologi: "jämkning" → "justering", "korrigeringstid" → "justeringsperiod", "jämkningshandling" → "justeringshandling". Substansen är i allt väsentligt oförändrad. Citera båda numreringarna i juridiska skrivelser; default till NML-numrering framåt.

**Proportionell avdragsrätt och fördelning efter skälig grund.** ML (1994:200) 8 kap 13 § och 14 § → ML (2023:200) **13 kap 29 § första och andra stycket**. Första stycket: vid gemensamma förvärv där avdragsrätt delvis saknas får avdrag endast göras för avdragsgill del. Andra stycket: om den avdragsgilla delen inte kan fastställas får uppdelning ske efter skälig grund.

**HFD 2023 ref. 45** (mål 7254-7255-22, meddelad 16 oktober 2023, "VW Finans-målet") är landmärket. HFD slog fast att (i) 13 kap 29 § ML inte uppfyller EU-direktivets krav på tydlighet/precision/klarhet för att införliva art. 173.2 c momsdirektivet 2006/112/EG; (ii) artiklarna **173.1 och 174 har direkt effekt**: den skattskyldige kan välja omsättningsbaserad pro rata-metod oavsett om Skatteverket anser att en annan metod (sektor, yta, tid) ger ett mer exakt resultat; (iii) HFD 2014 ref. 18 I:s formulering om "den fördelningsgrund som ger ett mer exakt resultat" kan inte längre användas MOT den skattskyldige. Skatteverket bekräftade i ställningstagande **dnr 8-2749853 (2024-02-02)** "Uppdelning av ingående mervärdesskatt" som ersatte tidigare dnr 131 446423-15/111. Tre HFD-domar 2025-06-24 (mål 7071-24, 7072-24, 7273-24) samt **HFD 2025 not. 29** bekräftade att direkt effekt gäller även när inköpet delvis omfattas av avdragsförbudet för stadigvarande bostad.

**EU-praxis som binder svensk tillämpning.**
- C-4/94 BLP Group: "direkt och omedelbart samband"-testet.
- C-16/00 Cibo Participations: aktivt holdingbolags förvärvskostnader = allmänna omkostnader; utdelningar är utanför momsens tillämpningsområde.
- C-437/06 Securenta: tvåstegsavdrag, först fördelning mellan ekonomisk och icke-ekonomisk verksamhet, sedan pro rata.
- C-29/08 AB SKF: avdrag för rådgivning vid dotterbolagsavyttring kan medges som allmän omkostnad.
- C-108/14 + C-109/14 Larentia + Minerva: managementholdingbolag har som huvudregel full avdragsrätt.
- C-126/14 Sveda: avdrag möjligt även för anläggning som direkt används gratis av tredje man om den är medel för momspliktiga utgående transaktioner.
- C-132/16 Iberdrola: avdrag för arbeten på tredje mans fastighet om nödvändiga för egen momspliktig verksamhet.
- C-42/19 Sonaecom: avbruten förvärvstransaktion ger avdrag baserat på avsikt; faktisk momsfri användning bryter avdragsrätten.
- C-787/18 Sögård Fastigheter: svensk regel om automatiskt övertagande av jämkningsskyldighet vid ren fastighetsöverlåtelse strider mot EU-rätten: bekräftat i HFD 2021 not. 26-27.

**Frivillig beskattning för fastighetsupplåtelser.** ML (1994:200) 9 kap → ML (2023:200) **12 kap**, särskilt 12 kap 5 § (förutsättningar), 12 kap 18 § (anmälningsskyldighet), 12 kap 20-21 § (uppförandeskede). Förutsättning: stadigvarande uthyrning till hyresgäst med transaktioner som medför avdragsrätt (eller stat/kommun/kommunalförbund utan momspliktigt krav). Frivillig beskattning sker numera **genom att moms debiteras på fakturan**: ingen ansökan utom under uppförandeskede (blankett SKV 5704). Stadigvarande bostad är alltid undantagen.

**Jämkning av investeringsvaror.** ML (1994:200) 8a kap → ML (2023:200) **15 kap**. Definition 15 kap 4 §: maskiner/inventarier med ingående moms ≥**50 000 kr**, fastigheter med ingående moms ≥**100 000 kr** under ett beskattningsår. Justeringsperiod 15 kap 10 §: **10 år** fastigheter, **5 år** lös egendom, räknas från det räkenskapsår tillgången förvärvades/togs i bruk. Utlösande händelser (15 kap 6-9 §§): ändrad användning, överlåtelse, övergång till/från frivillig beskattning, konkurs, övergång till skattebefrielse. Förenklingsregel: ingen jämkning om förändring i avdragsrätt <5 procentenheter. Full mekanik och worked examples i `references/jamkning-mechanics.md`.

**Övertagande av justeringsskyldighet.** 15 kap 20 § (verksamhetsöverlåtelse) och 15 kap 21 § (fastighetsöverlåtelse) NML. EFTER C-787/18 Sögård tillämpar Skatteverket INTE 15 kap 21 § på rena fastighetsöverlåtelser: säljaren slutjämkar för återstoden. Vid verksamhetsöverlåtelse (TOGC) gäller övertagande fortfarande. SKV ställningstagande **dnr 8-2349336 (2023-05-12)** "Jämkningshandling vid vissa fastighetsöverlåtelser" anger formkrav. Detaljer i `references/frivillig-skattskyldighet-fastighet.md`.

**Undantag från skatteplikt: sektorkonton.**
- Finansiella tjänster: ML 3 kap 9 § GML → **10 kap 33 § NML**.
- Försäkring: 3 kap 10 § GML → **10 kap 32 § NML**.
- Sjukvård: 3 kap 4-5 §§ GML → **10 kap 6-7 §§ NML**.
- Utbildning: 3 kap 8 § GML → **10 kap 15-16 §§ NML** (uppdragsutbildning normalt momspliktig).
- Allmännyttiga ideella föreningar: 4 kap 8 § GML → **4 kap 6 § NML**. Avgörs via 7 kap 3 § IL (1999:1229).

### 4.2 Bokföringsregler unika för blandad verksamhet

BFL (1999:1078) 4 kap 2 § kräver att räkenskapsinformation är ordnad så att posternas samband med varandra utan svårighet kan följas. För blandad verksamhet betyder detta att verifikationer och kontoplaner måste vara så granulära att fördelning mellan momspliktig och momsfri verksamhetsgren kan rekonstrueras i efterhand: utan separation per kostnadsställe/projekt/lokal bryts god redovisningssed. BFNAR 2013:2 om bokföring kräver att varje affärshändelse bokförs så snart det kan ske; för blandad verksamhet innebär detta att klassificeringen (a/b/c per avsnitt 2 ovan) ska göras vid kontering, inte vid bokslut.

Periodiseringsfrågor: jämkningsbelopp periodiseras **inte** över räkenskapsåret utan redovisas i första redovisningsperioden efter räkenskapsårets utgång (ML 15 kap NML). Vid slutjämkning (försäljning, övergång till skattebefrielse) redovisas hela återstående beloppet i den period händelsen inträffar.

### 4.3 Sektorlagar som triggar momsfrihet

- **Fastighet:** JB 12 kap (hyreslagen) styr klassningen bostad vs lokal: bostad alltid momsfri och utesluter frivillig beskattning.
- **Vård:** HSL (2017:30) och patientsäkerhetslagen avgör vem som är legitimerad vårdgivare och därmed omfattas av ML 10 kap 6-7 §§ NML. Personaluthyrning räknas inte som sjukvård efter HFD 2018 ref. 41, HFD 2020 ref. 5, HFD 2020 ref. 35.
- **Utbildning:** Skollagen (2010:800) och högskolelagen (1992:1434) avgör vad som är grundläggande utbildning (momsfri per 10 kap 15 § NML). Uppdragsutbildning enligt förordning (2002:760) är momspliktig om inte beställaren själv bedriver utbildning där tjänsten ingår (10 kap 16 § NML).
- **Finans:** Lagen om bank- och finansieringsrörelse (2004:297): finansiell verksamhet undantagen per 10 kap 33 § NML.

### 4.4 Relevanta Skatteverket-ställningstaganden (2020-2026)

| Dnr | Datum | Ämne |
|---|---|---|
| 8-2749853 | 2024-02-02 | Uppdelning av ingående mervärdesskatt (huvudställningstagande post-HFD 2023 ref. 45) |
| (ej publikt verifierat) | ca 2025-10-15 | Ersättare till 8-2749853 efter HFD 2025 not. 29 (avdragsförbud stadigvarande bostad) |
| 8-2596368 | 2023-10-19 | Avdragsrätt för mervärdesskatt på inköp vid försäljning av aktier i dotterbolag (post-Volvo) |
| 202 377677-17/111 | 2017-12-19 | Holdingbolag: avdragsrätt (delvis överspelad; exempel 2 om riskkapitalbolag ersatt 2024-02-02 dnr 8-2756161) |
| 8-2349336 | 2023-05-12 | Jämkningshandling vid vissa fastighetsöverlåtelser |
| 8-2671490 | 2023-12-13 | Begreppet stadigvarande användning vid frivillig beskattning |
| 8-3193742 | 2024-12-12 | Rättsfallskommentar SRN 35-24/I (uppdelning + avdragsförbud bostad) |

## 5. De tre högsta felfrekvenser-scenarierna

### 5.1 Holdingbolag drar 100 % på rådgivningskostnader trots betydande utdelningsinkomster

**Fel:** Bolag bokför hela ingående momsen på management consulting och M&A-rådgivning på 2641 med full avdragsrätt, samtidigt som resultaträkningen visar utdelningar (8010/8210) som överstiger management fee-intäkterna. Skatteverket gör upptaxering vid revision.

**Rätt:** Utdelningar är utanför momsens tillämpningsområde (C-16/00 Cibo) och ska inte ingå i fördelningsnyckel. Men om bolaget även äger andelar i dotterbolag i vilkas förvaltning det INTE medverkar (passivt innehav), måste en **två-stegs-fördelning** göras per C-437/06 Securenta: först fördelning mellan ekonomisk och icke-ekonomisk verksamhet, sedan pro rata inom ekonomisk del. Om hela innehavet är aktivt (management fees till alla dotterbolag) gäller däremot Larentia + Minerva (C-108/14) → full avdragsrätt på allmänna omkostnader. Rådgivning vid förvärv av dotterbolag som ska bli aktivt förvaltat = allmän omkostnad → avdrag (Cibo); rådgivning vid avyttring kan ge avdrag om kapital frigörs till egen momspliktig verksamhet (HFD 2017 ref. 20, HFD 2023 ref. 41).

**Kontering vid blandat innehav (aktiva + passiva):** Konsultfaktura 500 000 kr + moms 125 000 kr. Hela momsen → 2649. Vid bokslut: antag 80 % avdragsrätt enligt omsättningsbaserad fördelning på ekonomisk del. Bokföring: D 6999 25 000 / D 2650 100 000 / K 2649 125 000.

**Lag:** ML 13 kap 29 § NML; momsdirektivet art. 173-174; C-16/00, C-108/14, C-437/06, HFD 2017 ref. 20, HFD 2023 ref. 41, HFD 2023 ref. 45, HFD 2024 ref. 18. SKV dnr 8-2596368, dnr 202 377677-17/111 (delvis).

### 5.2 Fastighetsbolag missar jämkning vid övergång till/från frivillig beskattning eller saknar jämkningshandling vid överlåtelse

**Fel:** (a) Bolag övergår från frivillig beskattning på en lokal till bostadsuthyrning utan att redovisa negativ jämkning. (b) Vid fastighetsförsäljning utfärdar säljaren ingen jämkningshandling till köparen, och båda parter antar att skyldigheten "övergår automatiskt". (c) Köpare antar att övertagande av jämkningsskyldighet sker vid ren fastighetsöverlåtelse (sant före Sögård, INTE sant nu).

**Rätt:** (a) Övergång från frivillig beskattning är jämkningsutlösande händelse (15 kap NML); negativ jämkning ska beräknas på återstoden av justeringsperioden och redovisas i första redovisningsperioden efter räkenskapsårets utgång. (b) Vid **verksamhetsöverlåtelse** (TOGC) övertar förvärvaren rättighet/skyldighet: jämkningshandling enligt 15 kap 22-23 § NML är obligatorisk med samtliga 9 punkter (ursprungsbelopp, avdragen del, tidpunkter, fördelning per lokal, tidigare ägare, parter, transaktionsart, momsregistreringsnummer, övrigt). (c) Vid **ren fastighetsöverlåtelse** övergår jämkningsskyldigheten INTE längre: säljaren slutjämkar för återstoden (HFD 2021 not. 26-27 efter C-787/18 Sögård; SKV dnr 8-2349336).

**Kontering exempel:** Lokal byggdes om för 500 000 kr ingående moms år 1 (100 % avdrag). År 5 övergår till bostadsuthyrning (avdragsrätt 0 %). Δ = 100 procentenheter; återstående år (inkl år 5) = 6; årligt jämkningsbelopp = 500 000 × 100 % × 1/10 = 50 000 kr; totalt återbetalas 300 000 kr över 6 år. Bokföring år 5: D 7820 (eller motkonto fastighet) 50 000 / K 2650 50 000.

**Lag:** ML 15 kap 4, 6-10, 12, 20-23 §§ NML (motsv. 8a kap 2, 4-8, 11-12, 15-17 §§ GML); ML 12 kap NML (frivillig beskattning); C-787/18; HFD 2021 not. 26-27; SKV dnr 8-2349336, dnr 8-2671490.

### 5.3 Fördelningsnyckel beräknas på fel basperiod eller inkluderar fel poster

**Fel:** (a) Bolag beräknar omsättningsbaserad fördelningsnyckel månadsvis utan slutlig årlig avstämning vid bokslut. (b) Utdelningar, ränteintäkter, fastighetsförsäljningar och bidrag inkluderas i nämnaren och späder ut den avdragsgilla andelen. (c) Bolag använder budget i stället för faktiskt utfall vid bokslut.

**Rätt:** (a) Preliminär nyckel löpande (baserad på föregående år eller budget), **slutlig årlig nyckel vid bokslut** med retroaktiv justering: detta är obligatoriskt enligt SKV rättslig vägledning. (b) Exkludera från fördelningsnyckel: utdelningar (utanför momsens tillämpningsområde per Cibo); ränteintäkter och fastighetstransaktioner om de är bitransaktioner (art. 174.2 momsdirektivet); kapitalvaror som används i verksamheten; bidrag som inte utgör ersättning för tjänst (C-126/14 Sveda kontrasterar mot bidrag som DEL av priset). (c) Faktiskt utfall styr; budget endast preliminärt. Slutlig fördelningsandel avrundas uppåt till heltal (art. 175 momsdirektivet).

**Kontering exempel:** Företag har årsomsättning momspliktig 8 mkr + momsfri 2 mkr + utdelning 5 mkr + räntor 200 tkr (bitransaktioner). Fördelningsnyckel = 8 / (8+2) = 80 %. Utdelning och räntor exkluderas helt. Gemensamma kostnader 1 000 000 kr + moms 250 000 kr på 2649 löpande. Bokslutsjustering: D 2650 200 000 / D 6999 50 000 / K 2649 250 000.

**Lag:** ML 13 kap 29 § NML; momsdirektivet art. 173.1, 174.1-2, 175; C-16/00, C-437/06, HFD 2023 ref. 45; SKV dnr 8-2749853 (och 2025-efterträdare).

## 6. Öppna frågor: flagga för manuell granskning

1. **Val mellan omsättningsbaserad och sektorbaserad fördelning för borderline holdingbolag** där management fees är låga relativt utdelningar och Skatteverket kan ifrågasätta omsättningsmetoden. Efter HFD 2023 ref. 45 kan den skattskyldige välja, men valet bör motiveras skriftligt och dokumenteras i momspolicy.
2. **Bitransaktion vs huvudtransaktion** för enstaka stora finansiella transaktioner (t.ex. ett internt lån, en aktieförsäljning). Cibo och art. 174.2 ger inte tydlig gräns; beror på frekvens, omfattning, resursåtgång. Vid osäkerhet inhämta förhandsbesked från Skatterättsnämnden.
3. **Nybyggnation där användning ännu inte fastställts.** Under uppförandeskede kan retroaktivt avdrag eller löpande avdrag vid frivillig beskattning bli aktuellt: val mellan dessa har stora konsekvenser för jämkning senare. Konsultera fastighetsmomsspecialist.
4. **Status för SKV-ställningstagande hösten 2025** som ersätter dnr 8-2749853 efter HFD 2025 not. 29. Dnr inte publikt verifierat i forskningen: kontrollera Skatteverkets ställningstagandeindex innan ny rådgivning ges.
5. **Pågående lagstiftningsarbete:** Dir. 2024:46 om utökad frivillig beskattning och nya justeringsregler (redovisas 2026-01-30); regeringens förslag 2025-12-04 om omsättningsmetod som lagstadgad huvudregel i ML: planerat ikraftträdande 1 januari 2027. Bevaka.

## Referensfiler

- `references/jamkning-mechanics.md`: Full ML 15 kap-mekanik med tre worked examples
- `references/fordelningsnyckel-metoder.md`: Omsättning/yta/tid/sektor + HFD 2023 ref. 45 deep-dive
- `references/holdingbolag-avdragsratt.md`: EU- och HFD-praxis, management fee-krav
- `references/frivillig-skattskyldighet-fastighet.md`: Anmälan, krav, jämkning vid övergång


---

## Loadable references

The reference files named above are NOT included in this body. When a question genuinely needs that depth, load the specific one on demand with `nonox_load_skill`, and only then:

- `references/fordelningsnyckel-metoder.md` → `nonox_load_skill("modifier/mixed-verksamhet/fordelningsnyckel-metoder")`: Fördelningsnyckel: metoder och val efter HFD 2023 ref. 45
- `references/frivillig-skattskyldighet-fastighet.md` → `nonox_load_skill("modifier/mixed-verksamhet/frivillig-skattskyldighet-fastighet")`: Frivillig beskattning för fastighetsupplåtelser
- `references/holdingbolag-avdragsratt.md` → `nonox_load_skill("modifier/mixed-verksamhet/holdingbolag-avdragsratt")`: Holdingbolag: avdragsrätt för ingående moms
- `references/jamkning-mechanics.md` → `nonox_load_skill("modifier/mixed-verksamhet/jamkning-mechanics")`: Jämkning (justering) av ingående moms på investeringsvaror
$nx$::text WHERE id = 'modifier/mixed-verksamhet' AND md5(body::text) = '3e7ac6cbc2297e23f2ac48281ebd2750';
UPDATE agent_atom_registry SET body = $nx$---
id: vertical/restaurang-cafe
tier: vertical
title: "Restaurang & café (SNI 56)"
description: >
  SNI 56.10, 56.21, 56.29, 56.30. Swedish accounting for restaurants and cafés (restaurang och café). Covers the VAT rate split as it stands in 2026: servering 12 %, food sold for avhämtning 6 % during the temporary reduction (2026-04-01 to 2027-12-31, SFS 2026:118/119, back to 12 % on 2028-01-01), alcohol 25 % either way, plus the servering vs avhämtning boundary, packaging and delivery, catering, delivery platforms, tap water vs bottled water, personalmåltider and uttagsbeskattning, free meals and samples, presentkort, lunchkuponger and lunch cards, rabatter and bundles spanning rates; and operations: serveringstillstånd and its record-keeping, kassaregister and personalliggare with what a kontrollbesök looks at, svinn and inventering, OB, minderåriga and jour, dricks, industry costs and assets, and the key ratios to sanity-check. Trigger on restaurang, café, servering, avhämtning, take-away, catering, dricks, personalmåltid, serveringstillstånd, lunchkupong, matmoms, or booking a restaurant's day.
sni_prefixes: ["56.10", "56.21", "56.29", "56.30"]
trigger_signals:
  text_patterns:
    - "servering"
    - "avhämtning"
    - "take-away"
    - "catering"
    - "dricks"
    - "personalmåltid"
    - "serveringstillstånd"
    - "lunchkupong"
    - "matmoms"
    - "Z-rapport"
    - "kassaregister"
    - "personalliggare"
    - "Wolt"
    - "Foodora"
    - "Uber Eats"
  bas_account_signals:
    - "1686"
    - "1910"
    - "2421"
    - "2621"
    - "2631"
    - "3001"
    - "3002"
    - "3003"
    - "6050"
version: 1
---

# Swedish Restaurant and Café Accounting

> Provenance: imported 2026-09-24 from an earlier skills repository (swedish-industry-restaurang, commit c11b295); this repository is now the canonical source.

The hard part is the till, not the ledger. One basket can carry three VAT rates, and the boundary between serving and take-away moves with how the food is sold rather than what it is.

Account numbers follow **BAS 2026**. Domestic sales sit on **3000** with **3001-3004** by rate, unchanged from earlier BAS years.

## How to use this skill

| File | When to read |
|---|---|
| `references/moms-och-forsaljning.md` | The sales side: the 6/12/25 split and its dates, servering vs avhämtning, packaging and delivery, catering and platforms, alcohol, personalmåltider, vouchers and lunch cards, discounts across rates, a worked day |
| `references/drift-och-personal.md` | Running the place: serveringstillstånd and its records, kassaregister and personalliggare, kontrollbesök, svinn and inventering, OB and minderåriga, dricks, industry costs and assets, key ratios |

## The rate, right now

| Sale | Rate | Until |
|---|---|---|
| Serving on the premises | 12 % | unchanged |
| Food sold for avhämtning | 6 % | 2027-12-31, then 12 % again |
| Alcohol, served or to take away | 25 % | unchanged |
| Bottled water | 6 % | with the food reduction |
| Tap water sold separately | 25 % | unchanged |

The reduction is temporary. Anything written for a period starting 2028 should use 12 % for food again.

## Never guess these

| Situation | Why | What to do |
|---|---|---|
| A café with seating and a take-away counter | Both rates apply in the same day, and the till must split them | Ask how the till is configured before trusting a Z-report total |
| Delivery through a platform | Who sells to the guest, and what the commission and payout mean, differ by platform | Ask for the platform's settlement report |
| Staff meals | They trigger uttagsbeskattning and a benefit value | Ask how many meals and whether staff pay anything |
| A gift card | Single- and multi-purpose vouchers are taxed at different moments | Ask what the card can be used for |
| Tips | Whether they are the company's income and whether they are salary depends on how they reach the staff | Ask who distributes them |

## Related skills

| Question | Skill |
|---|---|
| The till, Z-reports, växelkassa, kassadifferens | `swedish-cash-register` |
| VAT rules and the food boundary in depth | `swedish-vat` |
| Stock of food and drink, shrinkage, inventering | `swedish-inventory` |
| OB, overtime, benefits and payroll on tips | `swedish-payroll` |
| Kitchen equipment, leasing, depreciation | `swedish-asset-accounting` |
| Everyday kontering, card payouts, supplier invoices | `swedish-daily-bookkeeping` |


---

## Loadable references

The reference files named above are NOT included in this body. When a question genuinely needs that depth, load the specific one on demand with `nonox_load_skill`, and only then:

- `references/drift-och-personal.md` → `nonox_load_skill("vertical/restaurang-cafe/drift-och-personal")`: Restaurang och café: drift, personal och nyckeltal
- `references/moms-och-forsaljning.md` → `nonox_load_skill("vertical/restaurang-cafe/moms-och-forsaljning")`: Restaurang och café: moms och försäljning
$nx$::text WHERE id = 'vertical/restaurang-cafe' AND md5(body::text) = '6900946c249d44f8265c3f0da8d4f1d5';
UPDATE agent_atom_registry SET body = $nx$---
id: vertical/vard-halsa
tier: vertical
title: "Vård, tandvård & skönhet (SNI 86 / 96.02 / 96.04)"
description: >
  SNI 86, 96.02, 96.04. Swedish accounting for healthcare, dental care and beauty services (vård, tandvård, skönhet). Covers the VAT exemption in ML 2023:200 10 kap 6-13 §§ (sjukvård och tandvård) och 14 § (social omsorg): what counts as sjukvård, the 22 legitimerade yrken, the medical vs aesthetic boundary for botox, fillers, laser and tandblekning with the evidence it needs, uthyrning av vårdpersonal after HFD 2018 ref. 41, intyg, företagshälsovård, massage, and taxable goods such as glasögon; plus running a mixed clinic: direct attribution before apportionment, 95 %-reglerna, keys after HFD 2023 ref. 45, justering of input VAT, why frivillig beskattning is unavailable when letting to an exempt tenant, equipment and the non-deductible VAT trap on the half-PBB limit, kassaregister for kropps- och skönhetsvård, patient and regional payments, and a monthly checklist. Trigger on momsfri vård, sjukvård moms, tandvård, estetisk behandling, personaluthyrning vård, blandad verksamhet, klinik, skönhetssalong.
sni_prefixes: ["86.10", "86.21", "86.22", "86.23", "86.90", "96.02", "96.04"]
trigger_signals:
  text_patterns:
    - "momsfri vård"
    - "sjukvård"
    - "tandvård"
    - "legitimerad"
    - "estetisk behandling"
    - "botox"
    - "filler"
    - "personaluthyrning"
    - "blandad verksamhet"
    - "klinik"
    - "skönhetssalong"
    - "högkostnadsskydd"
    - "frikort"
    - "vårdval"
  bas_account_signals:
    - "2649"
    - "3004"
    - "3620"
version: 1
---

# Swedish Healthcare, Dental and Beauty Accounting

> Provenance: imported 2026-09-24 from an earlier skills repository (swedish-industry-vard, commit c11b295); this repository is now the canonical source.

Almost every hard question in this industry is the same question: is this supply exempt from VAT, and if the clinic has both exempt and taxable supplies, how much input VAT may it deduct. Get those right and the rest is ordinary bookkeeping.

Account numbers follow **BAS 2026**.

## How to use this skill

| File | When to read |
|---|---|
| `references/momsfri-vard.md` | Is this supply exempt? The exemption in ML 10 kap 6-13 §§ och 14 §, the two routes to it, legitimation, the medical versus aesthetic boundary per treatment, uthyrning av vårdpersonal, adjacent services, goods and packages, with a decision table |
| `references/blandad-verksamhet-vard.md` | Running a mixed clinic: splitting input VAT, the 95 % rules, apportionment keys, justering, premises, equipment, payroll, kassaregister and personalliggare, patient and public-payer payments, monthly checklist |

## The two tests for exemption

1. **Is the measure health care?** Something done to prevent, investigate or treat illness, physical injury or defect, or care during childbirth.
2. **Who performs it, and where?** Provided at a facility covered by the health care rules, or by someone with a licensed profession acting within it.

Both must hold. A licensed nurse doing purely cosmetic work is taxable; a medically motivated treatment performed by an unlicensed person outside a care facility is taxable too. The purpose is judged per treatment and per patient, which is why the documentation matters.

## Never guess these

| Situation | Why | What to do |
|---|---|---|
| Botox, fillers, laser or similar | The same treatment can be exempt or taxable depending on the medical purpose | Ask for the indication and who assessed it, and check that it is documented in the journal |
| A doctor or nurse invoicing through their own company | Hiring out staff is taxable; providing care under one's own responsibility can be exempt | Ask who carries the medical responsibility and who the patient's counterparty is |
| A clinic that also sells products | It becomes blandad verksamhet, and input VAT must be split | Ask for the taxable share of turnover before deducting anything |
| Rent for clinic premises | A landlord cannot add VAT when letting to an exempt tenant | Ask whether the lease shows VAT, and why |
| Equipment bought partly for taxable use | Non-deductible VAT is part of the cost, which can push it over the direct-expensing limit | Ask about the intended mix before deciding cost or asset |

## Related skills

| Question | Skill |
|---|---|
| General VAT rules, blandad verksamhet in depth, jämkning | `swedish-vat` |
| Invoice content and patient invoicing | `swedish-invoice-compliance` |
| Kassaregister and personalliggare duties | `swedish-cash-register` |
| Staff benefits, friskvård, jour and beredskap | `swedish-payroll` |
| Equipment, leasing, depreciation | `swedish-asset-accounting` |
| Everyday kontering of costs and card payouts | `swedish-daily-bookkeeping` |


---

## Loadable references

The reference files named above are NOT included in this body. When a question genuinely needs that depth, load the specific one on demand with `nonox_load_skill`, and only then:

- `references/blandad-verksamhet-vard.md` → `nonox_load_skill("vertical/vard-halsa/blandad-verksamhet-vard")`: Blandad verksamhet in a clinic or salon: practical reference
- `references/momsfri-vard.md` → `nonox_load_skill("vertical/vard-halsa/momsfri-vard")`: Momsfri vård, tandvård och skönhet: VAT Exemption Reference
$nx$::text WHERE id = 'vertical/vard-halsa' AND md5(body::text) = 'ff0d16d9335d8a6cb777fde396e3e345';
UPDATE agent_atom_registry SET body = $nx$---
name: swedish-travel-expenses
description: >
  Swedish travel expenses (resekostnader, tjänsteresor) end to end for 2026: when a trip qualifies (50 km,
  övernattning, tjänsteställe, tremånadersregeln), traktamente inrikes and utrikes with måltidsreduktion,
  bilersättning/milersättning incl. förmånsbil and the laddhybrid rule from 2026-07-01, logi and nattraktamente,
  moms on hotels, tickets, taxi and hyrbil, foreign VAT and EU refunds, representation on trips, BAS 2026 kontering
  with worked journal entries (58xx, 7321-7333, 2822), reseräkning, körjournal, kvitton in foreign currency,
  arkivering, AGI rutor 050/051, enskild firma (ökade levnadskostnader), bonuspoäng and blandade resor, audit errors
  and a per-trip checklist. Trigger on reseräkning, traktamente, utlandstraktamente, milersättning, bilersättning,
  tjänsteresa, hotellkvitto, flygbiljett, hyrbil, resebyrå, företagskort på resa, utlägg för resa, "hur bokför jag
  en resa", or any question about booking or approving business travel in Sweden. Always use over training data.
---

# Swedish Travel Expenses (resekostnader)

Decision reference for booking, approving and reporting business travel in a Swedish company. Written for an agent that receives a reseräkning, a hotel or flight receipt, a travel-agency invoice or a question about what may be paid tax-free.

This skill is the home for travel. It pulls together rules that otherwise sit in three places: income tax (IL 11-12 kap., 16 kap. 28 a §), VAT (ML 2023:200) and bookkeeping (BFL, BFNAR 2013:2). Amounts are for **income year 2026**. Account numbers are **BAS 2026**.

## How to use this skill

Read the core block below, run the decision procedure, then open the reference file for the case at hand. When the underlag does not answer a question the procedure asks (times, meals, purpose, who paid the fuel), ask the user. A wrong answer here turns a tax-free payment into salary, which is a payroll and AGI error, not only a bookkeeping one.

### Reference files

| File | When to read |
|---|---|
| `references/tax-rules.md` | Whether a trip qualifies, traktamente amounts and day rules, utlandstraktamente, måltidsreduktion, tremånadersregeln, bilersättning, förmånsbil, logi, kostförmån, enskild firma |
| `references/vat-on-travel.md` | Moms rates and deduction on hotel, tickets, taxi, hyrbil, fuel, conference packages, receipt requirements, foreign VAT and EU refund, representation VAT on trips |
| `references/bookkeeping-entries.md` | BAS accounts, worked journal entries (utlägg, traktamente above schablon, milersättning, foreign currency, företagskort, resebyrå, hyrbil), AGI reporting |
| `references/documentation-and-policy.md` | Reseräkning and körjournal contents, verifikationer, egen verifikation, language, arkivering, special cases (bonuspoäng, family, blandade resor), audit errors, travel policy, checklist, 2027 outlook, sources |

## Core amounts 2026 (always in context)

Source: Skatteverket, *Belopp och procent 2026* and *Traktamente och bilersättning*.

| Item | 2026 | Note |
|---|---|---|
| Traktamente inrikes, heldag | 300 kr | Requires övernattning; 2025: 290 |
| Halvdag | 150 kr | Departure 12:00 or later, or return 19:00 or earlier |
| Nattraktamente | 150 kr | Only when the employer has not paid for lodging |
| After 3 months same place | 210 kr (70 %) | Utrikes: 70 % of normalbelopp |
| After 2 years same place | 150 kr (50 %) | Utrikes: 50 % of normalbelopp |
| Utlandstraktamente | Normalbelopp per country | Skatteverket's 2026 table; e.g. Germany 760, Norway 1 054, USA 1 049, övriga länder 470 |
| Egen bil | 25 kr/mil | Any fuel |
| Förmånsbil, not fully electric | 12 kr/mil | Employee pays all fuel (laddhybrid exception from 2026-07-01) |
| Förmånsbil, fully electric | 9,50 kr/mil | Employee pays all electricity |
| Kostförmån frukost / lunch el. middag / heldag | 62 / 124 / 310 kr | |
| Arbetsgivaravgifter | 31,42 % | On any amount above schablon |

**Inrikes måltidsreduktion** (kr, from 300): frukost 60, lunch or middag 105, lunch and middag 210, all three 270. **Utrikes:** frukost 15 %, lunch or middag 35 %, lunch and middag 70 %, all three 85 % of the normalbelopp. Full tables in `references/tax-rules.md`.

## Decision procedure

1. **Does it qualify as a tjänsteresa?** Work outside the vanlig verksamhetsort: more than 50 km from both the tjänsteställe and the home. Without that, everything paid is salary or a private cost. Check the employee's registered tjänsteställe first; for remote and hybrid workers it is the most common error.
2. **Overnight stay?** Tax-free traktamente needs at least one night (24:00-06:00) away. A day trip may still have tax-free reimbursement of actual tickets and mileage, never traktamente.
3. **Count days and apply reductions.** Heldag or halvdag per the 12:00/19:00 rules, meals received, tremånadersregeln. For trips abroad, which country each day counts for.
4. **Split tax-free and taxable.** Up to schablon: tax-free, cross in AGI ruta 050 or 051. Above schablon: salary with tax withholding and arbetsgivaravgifter on the excess only.
5. **Actual costs with receipts** (tickets, hotel, taxi, hyrbil, parking): book the cost net of deductible Swedish VAT on the 58xx accounts. Foreign VAT is never deducted in the Swedish momsdeklaration.
6. **Check the underlag**: reseräkning with times, purpose and meals; körjournal for mileage; receipts in the company's name above 4 000 kr. Write the conclusion in the verifikation text.

## Quick map

| Underlag | Usual booking | Detail |
|---|---|---|
| Hotel in Sweden, employee paid | **5831** + **2641** (12 %) against **2822** | `bookkeeping-entries.md` |
| Train, domestic flight, taxi | **5810** (or **5890** for taxi per policy) + **2641** (6 %) | `vat-on-travel.md` |
| Hotel or taxi abroad | **5832** gross, foreign VAT included or to EU refund | `vat-on-travel.md` |
| Traktamente within schablon | **7321** / **7323** against **2821**, AGI ruta 051 cross | `bookkeeping-entries.md` |
| Traktamente above schablon | Excess on **7322** / **7324**, tax **2710**, avgifter **7515** / **2731** | `bookkeeping-entries.md` |
| Milersättning | **7331** (tax-free), **7332** (excess), AGI ruta 050 cross | `bookkeeping-entries.md` |
| Hyrbil, personbil | **5820**, deduct 50 % of the VAT | `vat-on-travel.md` |
| Dinner with a customer on the trip | **6071** / **6072**, reduce the traktamente | `vat-on-travel.md` |
| Sole trader's own trip | No traktamente to self; deduction for ökade levnadskostnader | `tax-rules.md` |

## Never guess these

| Situation | Why | What to do |
|---|---|---|
| Traktamente without departure and return times | Day type and tax-free amount depend on them | Ask for the times |
| No information about free meals | Missing reduction makes part of the payment taxable | Ask which meals were provided, including hotel breakfast and conference meals |
| Trip to a place the employee visits often | Tremånadersregeln may already apply | Ask how long and how often they have worked there |
| Milersättning in a förmånsbil | Tax-free only if the employee paid all fuel (laddhybrid exception from 2026-07-01) | Ask who paid fuel or charging, and the car type |
| Receipt over 4 000 kr without the company's name | No VAT deduction on a förenklad faktura above that | Request a full invoice |
| Private days added to a business trip | Only the business part is deductible or tax-free | Ask for the programme per day |

## Related skills

| Question | Skill |
|---|---|
| Payroll run, skattetabell, AGI file format, other benefits | `swedish-payroll` |
| VAT rules, rutor, foreign purchases in depth | `swedish-vat` |
| Everyday kontering outside travel | `swedish-daily-bookkeeping` |
| Invoice and förenklad faktura fields | `swedish-invoice-compliance` |
| Verifikation and archiving rules in general | `swedish-accounting-compliance` |
| Enskild firma tax planning, NE-bilaga | `swedish-ef-skatteplanering` |

## Annual update

Domestic amounts follow the prisbasbelopp (maximibelopp = 0,5 % of PBB, rounded to nearest 10 kr). Skatteverket publishes new normalbelopp and kostförmån values each December. PBB 2027 is set at 59 600 kr, which gives 300 kr again for 2027 by that formula; treat it as unconfirmed until Skatteverket publishes the 2027 amounts.


---

## Loadable references

The reference files named above are NOT included in this body. When a question genuinely needs that depth, load the specific one on demand with `nonox_load_skill`, and only then:

- `references/bookkeeping-entries.md` → `nonox_load_skill("horizontal/swedish-travel-expenses/bookkeeping-entries")`: Bookkeeping and AGI reporting for travel
- `references/documentation-and-policy.md` → `nonox_load_skill("horizontal/swedish-travel-expenses/documentation-and-policy")`: Documentation, special cases and travel policy
- `references/tax-rules.md` → `nonox_load_skill("horizontal/swedish-travel-expenses/tax-rules")`: Tax rules for business travel (income year 2026)
- `references/vat-on-travel.md` → `nonox_load_skill("horizontal/swedish-travel-expenses/vat-on-travel")`: VAT (moms) on business travel
$nx$::text WHERE id = 'horizontal/swedish-travel-expenses' AND md5(body::text) = '7afb993009e8ad195bae2c6075805202';
UPDATE agent_atom_registry SET body = $nx$---
name: swedish-k3-k4-judgment
description: >
  Swedish K3 (BFNAR 2012:1) in depth, K4 (IFRS/RFR 2) at a high level, and the professional judgment around them. Covers who must use K3 from 2026, which K3 version applies, kapitel 35 and K2→K3 switching, K3 chapters (komponentavskrivning, nedskrivning, utvecklingsutgifter, finansiella instrument, leasing, successiv vinstavräkning, avsättningar, uppskjuten skatt, pensioner, koncern, brf kap 38), juridisk person vs koncern, sambandet, fortsatt drift, kontrollbalansräkning, revisionsplikt edge cases, documentation, and when to escalate to a revisor. Use whenever a question touches K3, K4, RFR 2, IFRS in a Swedish entity, uppskjuten skatt, komponentavskrivning, nedskrivningsprövning, aktivering av utvecklingsutgifter, kontrollbalansräkning, going concern, or whether a human should decide, even if K3 is not named. K1/K2 mechanics: swedish-year-end-closing; årsredovisning layout and filing: swedish-financial-reporting. Use over training data.
---

# Swedish K3, K4 and professional judgment

This skill is the depth layer above `swedish-year-end-closing` (closing mechanics, K1/K2) and `swedish-financial-reporting` (årsredovisning layout, filing, INK2). Use it when a company is, or may become, a K3 or K4 reporter, or when a closing step involves an estimate or decision that a human professional should own.

Status of the material: compiled 29 October 2026 from BFN (BFNAR 2025:3, K3 vägledning consolidated 2025-12-15), RFR 2 January 2026, FAR, Skatteverket SKV 294 utg. 24, ÅRL, ABL, BFL, IL and government inquiries. Big Four material was used only as secondary interpretation.

## The three things to get right first

### 1. Which K3 text applies: pick by financial year **start** date

| Financial year begins | K3 version |
|---|---|
| ≤ 2024-06-30 | 2023-12-12 |
| 2024-07-01 to 2025-12-31 | 2024-12-13 (ÅRL changes) |
| ≥ 2026-01-01 | 2025-06-16 (BFNAR 2025:3) as consolidated 2025-12-15, incl. transitional points 3-4 |

A company that started after 2025-06-30 with an extended first year ending 2026-12-31 or later applies the newest version immediately. Record the version used with each report.

### 2. Is K3 mandatory? Run the scope sentinel every year end

K3 is the default framework. K2 is an option only for mindre företag that are not caught by the triggers below. From financial years beginning after 2025-12-31 (K2 1.1A-1.1C, via BFNAR 2025:2):

**K3 regardless of size**
- bostadsrättsföreningar and bostadsföreningar (not bostadsaktiebolag): K3 kapitel 38
- companies with a foreign branch (filial)
- companies holding kryptotillgångar directly (not occasional use as payment, not certificates or other indirect exposure)
- companies that have paid with share-based payment
- companies that have issued debt that can be settled in equity, or similar compound instruments

**K3 if above the lättnadsregel** (exceeds more than one of: >3 anställda, >1.5 MSEK balansomslutning, >3 MSEK nettoomsättning, in each of the last two years)
- buildings generate ≥75 % of nettoomsättning, or
- the company has a material deferred tax liability

**Always K3 (or K4):** större företag (ÅRL 1 kap. 3 §), parents preparing koncernredovisning, enskilda näringsidkare choosing årsredovisning.

Existing K2 users that "normally" do not meet the above-threshold conditions may stay on K2; BFN reads "normally" as more than one or a few isolated years. A company forced off K2 may use kapitel 35 even if it applied K3 before.

Re-test this whenever a new kind of transaction appears, not only at year end: a single crypto purchase or a new option programme switches the framework. "Material" deferred tax, "normally" and the 75 % boundary are judgment calls, so escalate them.

### 3. Juridisk person and koncern follow different rules

Swedish legal-entity accounts keep tax-driven reliefs under both K3 and RFR 2, because of sambandet mellan redovisning och beskattning (IL 14 kap. 2 §). Always establish which set of accounts you are working on.

| Area | Juridisk person (K3) | Koncern (K3) |
|---|---|---|
| Obeskattade reserver | Gross, no deferred tax split (29.37) | 20.6 % uppskjuten skatt + 79.4 % eget kapital |
| Leasing | All finance leases may be operational (20.29) | Finance leases capitalised |
| Fastprisuppdrag | Färdigställandemetod allowed (23.31-23.37) | Successiv vinstavräkning only |
| Utvecklingsutgifter | May expense even if group capitalises (18.30) | Chosen model |
| Pensioner | Tryggandelagen | Kapitel 28 classification |
| Finansiella instrument | No kapitel 12 if group uses kapitel 11 (12.1) | Free choice |
| Tilläggsköpeskilling | Adjust the share acquisition value (19.29, 21.22) | Later changes to P&L (19.8) |
| HB/KB shares | Adjust yearly by result share (9.9/14.12/15.16, new 2026) | Consolidation or equity method |
| Low-value / short-life assets | May expense if tax deduction taken (17.24) | n/a |
| Offentliga bidrag | May reduce cost; inventory at zero (24.9) | n/a |

## Escalation: what the agent may do, and what a human must decide

The agent's role on judgment items is to **detect, compute, draft and document**, never to conclude. When something on the hard-stop list comes up, prepare the data and a judgment memo, then stop and hand it to the human contact with a recommendation to involve a revisor or auktoriserad redovisningskonsult.

**Hard stop: always escalate**
- framework choice (K2/K3/K4), kapitel 35 transition and its relief choices
- koncernredovisning, acquisitions, HB/KB holdings, intresseföretag, joint ventures
- impairment amounts (agent flags indicators only); goodwill
- provisions for disputes, restructuring, environment; eventualtillgångar
- first capitalisation of development or a model switch
- defined benefit pensions in own regi; owner pensions
- kapitel 12 instruments, derivatives, hedge accounting, convertibles
- fortsatt drift doubts and any kontrollbalansräkning trigger
- related parties, förbjudna lån (ABL 21 kap.), distributions beyond fritt eget kapital (ABL 17 kap.)
- change in revisionsplikt or större/mindre category
- material prior-year errors
- uncertain tax positions (deferred tax assets on losses, IL 40 kap. ownership changes)
- anything K4/IFRS beyond legal-entity bookkeeping under existing RFR 2 policies

**Agent may handle under a documented policy**
accruals, plan depreciation per an approved schedule and components, doubtful-receivables reserves per ageing policy, FX revaluation at the closing rate, inventory valuation per policy, cash flow statement drafts, standard notes, INK2 mapping, and computing (not recognising) temporary differences.

Changes to estimates are prospective (kapitel 10). Materiality never justifies omitting legally required disclosures, related-party information, fraud indicators, ABL capital rules or tax filings.

## Standing checks at every close

1. **Kontrollbalansräkning trigger.** Compare eget kapital (2081-2099 plus year-to-date result) with 50 % of registered aktiekapital (2081). If below, alert the human contact immediately (the board must act "genast", ABL 25 kap. 13 §). Do not prepare or conclude the kontrollbalansräkning yourself.
2. **Fortsatt drift signals.** Negative equity, liquidity gaps, overdue taxes or lost financing: flag for disclosure assessment.
3. **Scope sentinel.** Section 2 above, plus the two-year större/mindre and revisionsplikt thresholds (the same 3 / 1.5 / 3 MSEK test drives both K2 lättnadsregel and revisionsplikt).
4. **Sambandet.** For every accounting choice that differs from K2 or tax practice, check the INK2 adjustment and the deferred tax effect. Booked items that tax relies on (periodiseringsfond 8810/21xx, överavskrivningar 8850/2150, koncernbidrag) must match the declaration.
5. **Events after the balance sheet date.** Keep a log up to the signing date.

## Documentation

Every bokslutstransaktion needs a verifikation (BFL 5 kap. 6-7 §§). For K3 judgment items, attach a **judgment memo** to the voucher: the data used, the method, the alternatives considered, the conclusion, who approved it and the date. Undocumented conclusions are the most common criticism from revisors. Log agent posting rules, parameter and version changes in the systemdokumentation and behandlingshistorik (BFL 5 kap. 11 §, BFNAR 2013:2 kapitel 9). Räkenskapsinformation is kept for seven years after the end of the calendar year in which the financial year ended; paper originals need not be kept after digitisation (BFL 7 kap., SFS 2024:342).

## Do not apply proposals

Pending changes are not law. Do not apply SOU 2026:59 (mikroföretag, medelstora reliefs, proposed from 2028), the CSRD Omnibus relief (lagrådsremiss 27 Oct 2026), or the proposed abolition of kontrollbalansräkning for private AB (SOU 2023:34, not enacted). See `references/watch-list.md`.

## Point-number caution

K3 point numbers for chapters 1, 3, 5, 6, 7, 9, 10, 12, 14, 15, 19-21, 23, 24, 26, 29.37 and 38 come from the BFNAR 2025:3 text or current BFN/FAR material; 35.18 and 20.29 are confirmed current. Numbers for chapters 11, 13, 17, 27, 28, 30, 32 and most of 35 come from earlier consolidated texts cross-checked with secondary sources. When quoting a point number to a user in a context where it matters (a note, a memo, a dispute), say it should be verified against BFN's consolidated K3 vägledning (vl12-1-k3-kons20251215.pdf).

---

## Reference files

Read only what the question needs. As a local skill, read `references/<file>.md`; in the NoNox catalog, load `horizontal/swedish-k3-k4-judgment/<file>` with `nonox_load_skill`.

| Question about | File |
|---|---|
| A specific K3 area: presentation, kassaflödesanalys, immateriella tillgångar, komponentavskrivning, nedskrivning, finansiella instrument, varulager, leasing, intäkter, avsättningar, inkomstskatter, pensioner, koncern, valuta, händelser efter balansdagen, närstående, noter, brf, with BAS entries | `k3-chapters` |
| Switching K2→K3, first-time application (kapitel 35), ingångsbalansräkning, transition date, comparatives, what changed in BFNAR 2025:3 | `k3-transition` |
| K4, IFRS, RFR 2, IFRS 18 | `k4-rfr2` |
| K2 vs K3 choice, större/mindre borderline, materiality and error correction, estimates, fortsatt drift, kontrollbalansräkning, revisionsplikt, sambandet in detail, documentation, judgment memo template | `professional-judgment` |
| K3 årsredovisning checklist, Bolagsverket rejections, common errors found by FAR and Revisorsinspektionen | `k3-checklist` |
| Pending law and what changed in 2025-2026; known gaps; source register | `watch-list` |


---

## Loadable references

The reference files named above are NOT included in this body. When a question genuinely needs that depth, load the specific one on demand with `nonox_load_skill`, and only then:

- `references/k3-chapters.md` → `nonox_load_skill("horizontal/swedish-k3-k4-judgment/k3-chapters")`: K3 (BFNAR 2012:1) chapter by chapter
- `references/k3-checklist.md` → `nonox_load_skill("horizontal/swedish-k3-k4-judgment/k3-checklist")`: K3 årsredovisning checklist and common errors
- `references/k3-transition.md` → `nonox_load_skill("horizontal/swedish-k3-k4-judgment/k3-transition")`: K3 transition: kapitel 35, switching from K2, and the 2025-2026 changes
- `references/k4-rfr2.md` → `nonox_load_skill("horizontal/swedish-k3-k4-judgment/k4-rfr2")`: K4: IFRS (koncern) and RFR 2 (juridisk person)
- `references/professional-judgment.md` → `nonox_load_skill("horizontal/swedish-k3-k4-judgment/professional-judgment")`: Professional judgment areas
- `references/watch-list.md` → `nonox_load_skill("horizontal/swedish-k3-k4-judgment/watch-list")`: 2025-2026 watch list and source register
$nx$::text WHERE id = 'horizontal/swedish-k3-k4-judgment' AND md5(body::text) = '988bba062a4f382b62a8b7ba3478e4d1';
UPDATE agent_atom_registry SET body = $nx$---
name: swedish-sie-import-export
description: >
  Swedish SIE4 file format: parsing, validation, generation, troubleshooting. All record types
  (#VER, #TRANS, #IB, #UB, #RES, #KONTO, #RAR, #FLAGGA, #KSUMMA, #SRU, etc.), SIE types 1-4,
  encoding detection (CP437/UTF-8/Latin-1), mojibake diagnosis, verification balance integrity,
  IB/UB continuity, multi-year migration, diffing, audit trail under BFL, BAS account classes,
  SRU tax codes, and error patterns. Trigger on ANY SIE question: import, export, parsing,
  validation, encoding issues, garbled å/ä/ö, unbalanced verifications, IB/UB mismatch,
  #FLAGGA, SIE migration between Fortnox/Visma/BL/SpeedLedger/Bokio, .SE/.SI files,
  verification series, or code reading/writing SIE data. Always use over training data.
---

# Swedish SIE4 Import/Export

Deterministic reference for parsing, validating, generating, and troubleshooting SIE4 files.

SIE4 (Standard Import Export) is Sweden's universal accounting data interchange format. Tagged plain-text, one record per line, `#LABEL` prefix, space-delimited fields. `.SE` = export, `.SI` = import. Current spec: utgåva 4C (2025-08-06), which still allows only CP437 (`#FORMAT PC8`). SIE 5 is a separate XML format; this skill covers SIE 4.

## Reference files

| File | When to read |
|------|-------------|
| `references/record-types.md` | Every record label and its fields, the five subtypes (1, 2, 3, 4E, 4I), field format rules, verification example, series conventions, multi-year handling, record ordering, #KSUMMA |
| `references/encoding.md` | Encoding detection, byte tables, mojibake diagnosis, per-software behaviour, normalization on import |
| `references/validation-rules.md` | Common-error lookup, all validation rules and severities, validation order, remediation workflow, post-import issues, file diffing |
| `references/bas-sru.md` | BAS account classes, #KTYP, key accounts, SRU codes, year-end closing and IB/UB flow, #KPTYP |
| `references/migration-and-audit-trail.md` | Migrating between systems, what SIE does not carry, post-migration validation, retention and audit trail under BFL |

## Core invariants (never violate)

1. **Verification balance**: Sum of all #TRANS amounts within a #VER block = 0.00 exactly
2. **IB/UB continuity**: UB(year N, account) = IB(year N+1, account) for all balance sheet accounts (1xxx-2xxx)
3. **Result account reset**: IB for income statement accounts (3xxx-9xxx) must be zero at year start
4. **#FLAGGA idempotency**: 0 = not imported, 1 = already imported. Prevents double-import.
5. **Sequential numbering**: Verifications within a series appear in ascending verno order
6. **Sign convention**: Debit = positive, Credit = negative (in #TRANS, #IB, #UB, #RES)

## Procedure for any SIE file

1. **Detect the encoding before parsing.** `#FORMAT PC8` is unreliable: cloud programs declare PC8 and export UTF-8. Detection order in `encoding.md`; skip #KSUMMA unless CP437.
2. **Check #FLAGGA.** `1` means the file has already been read in: don't import it.
3. **Validate in order**: structure → encoding → parsing → chart of accounts → balances → verifications → fiscal year boundaries → dimensions → KSUMMA (CP437 only). Checks and severities in `validation-rules.md`.
4. **Diagnose before adjusting.** Any difference (unbalanced #VER, IB/UB mismatch, non-zero IB on result accounts): keep the file untouched, report the exact difference, compare with the source ledger, fix the cause, re-export. Correct the books (a rättelse per `swedish-accounting-compliance`) only when the books themselves are wrong.
5. **Generating files**: write CP437, every verification balanced and in ascending verno order per series, every account declared, `#FLAGGA 0`.

## Never guess these

| Situation | Why | What to do |
|---|---|---|
| The file's actual encoding | PC8 is declared even by UTF-8 exporters, and mojibake is silent | Run the detection order in `encoding.md` on the raw bytes |
| An unbalanced verification | The cause decides the fix; a balancing line hides a missing cost | Compare with the source voucher and re-export. Never add a balancing line |
| An IB/UB difference | IB must equal the previous year's UB (ÅRL 2:4 p.7) | Diagnose per account against the source. Never adjust the opening or a closed period undiagnosed |
| Resetting #FLAGGA to 0 | It defeats the double-import guard (spec 7.4) | Confirm the vouchers are not in the target, and document why |
| VAT codes after an import | SIE carries no moms information | Configure them manually in the target system |
| The series to import into | Collisions create duplicate verification numbers | Remap to an unused series, document the mapping |

## Related skills

| Question | Skill |
|---|---|
| SRU codes and the files sent to Skatteverket | `swedish-sru-filing` |
| BFL bookkeeping duties, verifikationer, archiving | `swedish-accounting-compliance` |
| The closing entries behind UB and next year's IB | `swedish-year-end-closing` |
| Moms codes and rules to configure after an import | `swedish-vat` |
| Project dimensions (#DIM 6 / #OBJEKT) in the books | `swedish-project-accounting` |
| Årsredovisning and INK2 from the same balances | `swedish-financial-reporting` |


---

## Loadable references

The reference files named above are NOT included in this body. When a question genuinely needs that depth, load the specific one on demand with `nonox_load_skill`, and only then:

- `references/bas-sru.md` → `nonox_load_skill("horizontal/swedish-sie-import-export/bas-sru")`: BAS Kontoplan and SRU Code Reference for SIE4
- `references/migration-and-audit-trail.md` → `nonox_load_skill("horizontal/swedish-sie-import-export/migration-and-audit-trail")`: SIE Migration Between Systems and Audit Trail
- `references/validation-rules.md` → `nonox_load_skill("horizontal/swedish-sie-import-export/validation-rules")`: SIE4 Validation Rules and Error Patterns

Any other reference file named above is developer material (file formats, integration plumbing) and is not loadable here. Answer from this skill and the references listed, or say what you cannot settle.
$nx$::text WHERE id = 'horizontal/swedish-sie-import-export' AND md5(body::text) = 'f730f432b681bf673cad8f49d0f9b701';

COMMIT;
