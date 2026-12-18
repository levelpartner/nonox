-- A company's own Resend API key, used for its custom sending domain.
--
-- The platform may send its own mail through any provider (Cloudflare Email
-- Sending, SMTP), but a company sending domain is registered and
-- sent through Resend. Each company brings its own Resend account: the key is
-- sealed with AES-256-GCM (PERSONNUMMER_ENCRYPTION_KEY, AAD bound to the
-- company id) and is read only by the server through the service role.
-- Tenants never read the table: no RLS policy grants them anything, and the
-- settings page only sees key_hint (the last four characters).

CREATE TABLE IF NOT EXISTS public.company_resend_credentials (
  company_id     uuid PRIMARY KEY REFERENCES public.companies(id) ON DELETE CASCADE,
  api_key_sealed text NOT NULL,
  key_hint       text NOT NULL CHECK (length(key_hint) BETWEEN 1 AND 8),
  created_at     timestamptz NOT NULL DEFAULT now(),
  updated_at     timestamptz NOT NULL DEFAULT now()
);

GRANT SELECT, INSERT, UPDATE, DELETE ON TABLE public.company_resend_credentials TO service_role;
-- no-grant: authenticated on public.company_resend_credentials (sealed API keys are read and written by the server only)

ALTER TABLE public.company_resend_credentials ENABLE ROW LEVEL SECURITY;

DROP TRIGGER IF EXISTS company_resend_credentials_updated_at ON public.company_resend_credentials;
CREATE TRIGGER company_resend_credentials_updated_at
  BEFORE UPDATE ON public.company_resend_credentials
  FOR EACH ROW EXECUTE FUNCTION public.update_updated_at_column();

NOTIFY pgrst, 'reload schema';
