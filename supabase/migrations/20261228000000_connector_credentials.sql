-- Phase 1 W2.2: connect-once provider credentials.
--
-- A provider key is entered once, sealed by the credential-intake function
-- (envelope encryption, see supabase/functions/_shared/crypto/envelope.ts)
-- and stored here as ciphertext. The database never sees the key in plaintext
-- and cannot open it: the data key is wrapped under a key-encryption key whose
-- private half lives in Google Cloud KMS (or, in local development, with the
-- local worker).
--
-- Access:
--   * no client role (anon, authenticated, service_role) has any privilege on
--     connector_credential, and RLS is on with no policies;
--   * owners and admins store, rotate and revoke through the RPCs below,
--     which also require a sign-in in the last 5 minutes to store a key;
--   * only the ingestion worker reads envelopes (migration 20261229000000).
--   * revoking shreds the ciphertext and the wrapped data key.

-- ---------------------------------------------------------------------------
-- 1. Helpers
-- ---------------------------------------------------------------------------

-- True when the caller's session was authenticated (password, SSO, OTP, ...)
-- in the last p_seconds. Supabase access tokens carry the sign-in time in the
-- "amr" claim, and a token refresh keeps it, so this means "signed in
-- recently", not "token issued recently".
CREATE OR REPLACE FUNCTION public.auth_recent(p_seconds integer)
RETURNS boolean
LANGUAGE sql STABLE
SET search_path = ''
AS $$
  SELECT coalesce((
    SELECT max((a ->> 'timestamp')::bigint)
    FROM jsonb_array_elements(CASE WHEN jsonb_typeof(auth.jwt() -> 'amr') = 'array' THEN auth.jwt() -> 'amr' ELSE '[]'::jsonb END) a
    WHERE jsonb_typeof(a -> 'timestamp') = 'number'
  ) >= floor(extract(epoch FROM now()))::bigint - p_seconds, false);
$$;
GRANT EXECUTE ON FUNCTION public.auth_recent(integer) TO authenticated;

-- Audit for system actions (scheduler, worker) that have no signed-in user.
-- Not callable by clients: append_audit_event remains the owner/admin path.
CREATE OR REPLACE FUNCTION public.append_audit_event_system(
  p_org_id text, p_action text, p_entity_type text, p_entity_id text, p_payload jsonb DEFAULT '{}')
RETURNS bigint
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE v_seq bigint;
BEGIN
  INSERT INTO public.audit_events (org_id, seq, action, entity_type, entity_id, payload, hash)
  VALUES (p_org_id, 0, p_action, p_entity_type, p_entity_id,
          coalesce(p_payload, '{}') || jsonb_build_object('actor_kind', 'system'), '')
  RETURNING seq INTO v_seq;
  RETURN v_seq;
END;
$$;
REVOKE ALL ON FUNCTION public.append_audit_event_system(text, text, text, text, jsonb) FROM PUBLIC, anon, authenticated;

-- ---------------------------------------------------------------------------
-- 2. Credential envelopes
-- ---------------------------------------------------------------------------
CREATE TABLE public.connector_credential (
  org_id         text        NOT NULL REFERENCES public.organizations(id) ON DELETE CASCADE,
  id             uuid        NOT NULL,          -- chosen by the intake function; part of the AAD
  connector_id   uuid        NOT NULL,
  version        integer     NOT NULL CHECK (version >= 1),
  scheme         text        NOT NULL CHECK (scheme = 'peek.envelope.v1'),
  kek_ref        text        NOT NULL CHECK (kek_ref ~ '^(gcpkms:projects/[^/]+/locations/[^/]+/keyRings/[^/]+/cryptoKeys/[^/]+/cryptoKeyVersions/[0-9]+|local:[A-Za-z0-9_.-]{1,64})$'),
  wrapped_dek    bytea       CHECK (octet_length(wrapped_dek) = 384),   -- RSA-3072 OAEP
  nonce          bytea       CHECK (octet_length(nonce) = 12),
  ciphertext     bytea       CHECK (octet_length(ciphertext) BETWEEN 17 AND 2048),
  fingerprint    text        NOT NULL CHECK (length(fingerprint) <= 40),
  key_sha256     text        NOT NULL CHECK (key_sha256 ~ '^[0-9a-f]{64}$'),
  status         text        NOT NULL DEFAULT 'active' CHECK (status IN ('active', 'superseded', 'revoked')),
  expires_at     timestamptz,
  created_by     uuid        DEFAULT auth.uid(),
  created_at     timestamptz NOT NULL DEFAULT now(),
  superseded_at  timestamptz,
  revoked_at     timestamptz,
  revoked_by     uuid,
  shredded_at    timestamptz,
  PRIMARY KEY (org_id, id),
  UNIQUE (org_id, connector_id, version),
  FOREIGN KEY (org_id, connector_id) REFERENCES public.connector (org_id, id) ON DELETE CASCADE,
  -- Key material is either all present, or all shredded.
  CHECK ((shredded_at IS NULL) = (wrapped_dek IS NOT NULL AND nonce IS NOT NULL AND ciphertext IS NOT NULL)),
  CHECK ((shredded_at IS NULL) OR (wrapped_dek IS NULL AND nonce IS NULL AND ciphertext IS NULL)),
  CHECK (status <> 'active' OR shredded_at IS NULL),
  CHECK ((status = 'superseded') = (superseded_at IS NOT NULL) OR status = 'revoked'),
  CHECK ((status = 'revoked') = (revoked_at IS NOT NULL))
);
CREATE UNIQUE INDEX connector_credential_one_active
  ON public.connector_credential (org_id, connector_id) WHERE status = 'active';
COMMENT ON TABLE public.connector_credential IS
  'Envelope-encrypted provider keys. No client privileges; read only by the ingestion worker role.';

ALTER TABLE public.connector_credential ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.connector_credential FORCE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.connector_credential FROM PUBLIC, anon, authenticated, service_role;

-- Only status changes and shredding; key material is never replaced in place.
CREATE OR REPLACE FUNCTION public.connector_credential_guard()
RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF TG_OP = 'DELETE' THEN
    -- Only through the org or connector cascade.
    IF NOT EXISTS (SELECT 1 FROM public.connector c WHERE c.org_id = OLD.org_id AND c.id = OLD.connector_id) THEN
      RETURN OLD;
    END IF;
    RAISE EXCEPTION 'credentials are revoked, not deleted' USING ERRCODE = '42501';
  END IF;
  IF (NEW.org_id, NEW.id, NEW.connector_id, NEW.version, NEW.scheme, NEW.kek_ref, NEW.fingerprint, NEW.key_sha256,
      NEW.expires_at, NEW.created_by, NEW.created_at)
     IS DISTINCT FROM
     (OLD.org_id, OLD.id, OLD.connector_id, OLD.version, OLD.scheme, OLD.kek_ref, OLD.fingerprint, OLD.key_sha256,
      OLD.expires_at, OLD.created_by, OLD.created_at) THEN
    RAISE EXCEPTION 'credential metadata is immutable' USING ERRCODE = '42501';
  END IF;
  IF (NEW.wrapped_dek IS DISTINCT FROM OLD.wrapped_dek AND NEW.wrapped_dek IS NOT NULL)
     OR (NEW.nonce IS DISTINCT FROM OLD.nonce AND NEW.nonce IS NOT NULL)
     OR (NEW.ciphertext IS DISTINCT FROM OLD.ciphertext AND NEW.ciphertext IS NOT NULL)
     OR (OLD.shredded_at IS NOT NULL AND NEW.shredded_at IS DISTINCT FROM OLD.shredded_at) THEN
    RAISE EXCEPTION 'key material can only be shredded' USING ERRCODE = '42501';
  END IF;
  IF NEW.status <> OLD.status AND NOT (
       (OLD.status = 'active' AND NEW.status IN ('superseded', 'revoked'))
    OR (OLD.status = 'superseded' AND NEW.status = 'revoked')) THEN
    RAISE EXCEPTION 'credential status cannot go from % to %', OLD.status, NEW.status USING ERRCODE = '42501';
  END IF;
  RETURN NEW;
END;
$$;
REVOKE ALL ON FUNCTION public.connector_credential_guard() FROM PUBLIC;
CREATE TRIGGER connector_credential_guard BEFORE UPDATE OR DELETE ON public.connector_credential
  FOR EACH ROW EXECUTE FUNCTION public.connector_credential_guard();

-- What members may see about the stored key, on the (member-readable) connector.
ALTER TABLE public.connector
  ADD COLUMN credential_status     text NOT NULL DEFAULT 'none' CHECK (credential_status IN ('none', 'stored', 'revoked')),
  ADD COLUMN credential_version    integer,
  ADD COLUMN credential_stored_at  timestamptz,
  ADD COLUMN credential_expires_at timestamptz;
COMMENT ON COLUMN public.connector.credential_status IS
  'none: the key is used per request only; stored: Peek holds it encrypted for scheduled refresh; revoked: shredded.';

-- ---------------------------------------------------------------------------
-- 3. Store, rotate, revoke
-- ---------------------------------------------------------------------------

-- Stores a sealed key for a connector. With a different key than the
-- connector's current one this is a rotation: the key must belong to the same
-- provider organization; the previous version is superseded and shredded
-- after 24 hours (so a sync already running can finish).
CREATE OR REPLACE FUNCTION public.credential_store(
  p_org_id          text,
  p_connector_id    uuid,
  p_credential_id   uuid,
  p_envelope        jsonb,
  p_fingerprint     text,
  p_key_sha256      text,
  p_external_org_id text,
  p_expires_at      timestamptz DEFAULT NULL)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  c        public.connector;
  v_ver    integer;
  v_prev   uuid;
  v_rotate boolean;
  v_wrapped bytea; v_nonce bytea; v_ct bytea;
BEGIN
  IF NOT public.has_org_role(p_org_id, ARRAY['owner', 'admin']) THEN
    RAISE EXCEPTION 'only an owner or admin can store provider keys' USING ERRCODE = '42501';
  END IF;
  IF NOT public.auth_recent(300) THEN
    RAISE EXCEPTION 'sign in again to store a provider key' USING ERRCODE = '28000';
  END IF;

  SELECT * INTO c FROM public.connector WHERE org_id = p_org_id AND id = p_connector_id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'connector not found' USING ERRCODE = '22023';
  END IF;
  IF c.external_org_id IS NOT NULL AND p_external_org_id IS DISTINCT FROM c.external_org_id THEN
    RAISE EXCEPTION 'this key belongs to a different provider organization than the connection' USING ERRCODE = '22023';
  END IF;
  IF p_envelope ->> 'scheme' IS DISTINCT FROM 'peek.envelope.v1' THEN
    RAISE EXCEPTION 'unknown envelope scheme' USING ERRCODE = '22023';
  END IF;
  IF p_expires_at IS NOT NULL AND (p_expires_at <= now() OR p_expires_at > now() + interval '366 days') THEN
    RAISE EXCEPTION 'the expiry date must be in the next 366 days' USING ERRCODE = '22023';
  END IF;
  BEGIN
    v_wrapped := decode(p_envelope ->> 'wrapped_dek', 'base64');
    v_nonce   := decode(p_envelope ->> 'nonce', 'base64');
    v_ct      := decode(p_envelope ->> 'ciphertext', 'base64');
  EXCEPTION WHEN OTHERS THEN
    RAISE EXCEPTION 'malformed envelope' USING ERRCODE = '22023';
  END;

  v_rotate := p_key_sha256 IS DISTINCT FROM c.key_sha256;

  SELECT id INTO v_prev FROM public.connector_credential
  WHERE org_id = p_org_id AND connector_id = p_connector_id AND status = 'active';
  UPDATE public.connector_credential SET status = 'superseded', superseded_at = now()
  WHERE org_id = p_org_id AND id = v_prev;

  SELECT coalesce(max(version), 0) + 1 INTO v_ver
  FROM public.connector_credential WHERE org_id = p_org_id AND connector_id = p_connector_id;

  INSERT INTO public.connector_credential (org_id, id, connector_id, version, scheme, kek_ref, wrapped_dek, nonce,
                                           ciphertext, fingerprint, key_sha256, expires_at)
  VALUES (p_org_id, p_credential_id, p_connector_id, v_ver, p_envelope ->> 'scheme', p_envelope ->> 'kek_ref',
          v_wrapped, v_nonce, v_ct, p_fingerprint, p_key_sha256, p_expires_at);

  UPDATE public.connector
  SET credential_status = 'stored', credential_version = v_ver, credential_stored_at = now(),
      credential_expires_at = p_expires_at,
      key_sha256 = p_key_sha256, key_fingerprint = p_fingerprint,
      external_org_id = coalesce(external_org_id, p_external_org_id)
  WHERE org_id = p_org_id AND id = p_connector_id;

  PERFORM public.append_audit_event(p_org_id,
    CASE WHEN v_rotate THEN 'credential.rotated' WHEN v_prev IS NOT NULL THEN 'credential.replaced' ELSE 'credential.stored' END,
    'connector', p_connector_id::text,
    jsonb_build_object('credential_id', p_credential_id, 'version', v_ver, 'fingerprint', p_fingerprint,
                       'kek_ref', p_envelope ->> 'kek_ref', 'expires_at', p_expires_at, 'superseded', v_prev));

  RETURN jsonb_build_object('credential_id', p_credential_id, 'version', v_ver, 'rotated', v_rotate,
                            'superseded', v_prev, 'expires_at', p_expires_at);
END;
$$;

-- Disconnect: shred every version now. Scheduled refresh stops; the
-- connector and the data already loaded stay.
CREATE OR REPLACE FUNCTION public.credential_revoke(p_org_id text, p_connector_id uuid)
RETURNS integer
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE n integer;
BEGIN
  IF NOT public.has_org_role(p_org_id, ARRAY['owner', 'admin']) THEN
    RAISE EXCEPTION 'only an owner or admin can revoke provider keys' USING ERRCODE = '42501';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.connector WHERE org_id = p_org_id AND id = p_connector_id) THEN
    RAISE EXCEPTION 'connector not found' USING ERRCODE = '22023';
  END IF;
  UPDATE public.connector_credential
  SET status = 'revoked', revoked_at = now(), revoked_by = auth.uid(),
      superseded_at = coalesce(superseded_at, CASE WHEN status = 'superseded' THEN now() END),
      wrapped_dek = NULL, nonce = NULL, ciphertext = NULL, shredded_at = coalesce(shredded_at, now())
  WHERE org_id = p_org_id AND connector_id = p_connector_id AND status <> 'revoked';
  GET DIAGNOSTICS n = ROW_COUNT;
  -- Already-shredded revoked rows stay as they are.
  UPDATE public.connector
  SET credential_status = CASE WHEN credential_status = 'none' AND n = 0 THEN 'none' ELSE 'revoked' END,
      credential_expires_at = NULL
  WHERE org_id = p_org_id AND id = p_connector_id;
  PERFORM public.append_audit_event(p_org_id, 'credential.revoked', 'connector', p_connector_id::text,
                                    jsonb_build_object('versions_shredded', n));
  RETURN n;
END;
$$;

-- Shreds superseded versions once the rotation overlap has passed. Called by
-- the scheduler (migration 20261229000000); not callable by clients.
CREATE OR REPLACE FUNCTION public.credential_shred_superseded(p_now timestamptz DEFAULT now())
RETURNS integer
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  r record;
  n integer := 0;
BEGIN
  FOR r IN
    UPDATE public.connector_credential
    SET wrapped_dek = NULL, nonce = NULL, ciphertext = NULL, shredded_at = p_now
    WHERE status = 'superseded' AND shredded_at IS NULL AND superseded_at <= p_now - interval '24 hours'
    RETURNING org_id, connector_id, id, version
  LOOP
    PERFORM public.append_audit_event_system(r.org_id, 'credential.shredded', 'connector', r.connector_id::text,
      jsonb_build_object('credential_id', r.id, 'version', r.version, 'reason', 'superseded'));
    n := n + 1;
  END LOOP;
  RETURN n;
END;
$$;

REVOKE ALL ON FUNCTION public.credential_store(text, uuid, uuid, jsonb, text, text, text, timestamptz) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.credential_revoke(text, uuid) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.credential_shred_superseded(timestamptz) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.credential_store(text, uuid, uuid, jsonb, text, text, text, timestamptz) TO authenticated;
GRANT EXECUTE ON FUNCTION public.credential_revoke(text, uuid) TO authenticated;
