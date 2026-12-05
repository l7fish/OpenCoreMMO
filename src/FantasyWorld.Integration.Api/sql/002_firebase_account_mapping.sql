-- Apply after 001_identity_links.sql.
-- One OCM account belongs to exactly one Firebase identity. A Firebase identity
-- may own multiple linked OCM players through fantasy_world_identity_links.
CREATE TABLE IF NOT EXISTS fantasy_world_accounts (
    firebase_uid varchar(128) PRIMARY KEY,
    ocm_account_id integer NOT NULL UNIQUE REFERENCES accounts(id) ON DELETE CASCADE,
    created_at timestamptz NOT NULL DEFAULT now(),
    UNIQUE (firebase_uid, ocm_account_id)
);

ALTER TABLE fantasy_world_identity_links
    ADD COLUMN IF NOT EXISTS fantasy_job varchar(32),
    ADD COLUMN IF NOT EXISTS fantasy_race varchar(32),
    ADD COLUMN IF NOT EXISTS fantasy_gender varchar(16),
    ADD COLUMN IF NOT EXISTS fantasy_appearance jsonb,
    ADD COLUMN IF NOT EXISTS fantasy_attributes jsonb,
    ADD COLUMN IF NOT EXISTS fantasy_level integer,
    ADD COLUMN IF NOT EXISTS fantasy_experience double precision,
    ADD COLUMN IF NOT EXISTS unspent_attribute_points integer,
    ADD COLUMN IF NOT EXISTS unspent_skill_points integer;

DO $$
BEGIN
    IF NOT EXISTS (
        SELECT 1
        FROM pg_constraint
        WHERE conname = 'fk_fw_identity_links_firebase_account'
    ) THEN
        ALTER TABLE fantasy_world_identity_links
            ADD CONSTRAINT fk_fw_identity_links_firebase_account
            FOREIGN KEY (firebase_uid, ocm_account_id)
            REFERENCES fantasy_world_accounts (firebase_uid, ocm_account_id)
            ON DELETE CASCADE;
    END IF;
END
$$;

CREATE INDEX IF NOT EXISTS ix_fw_accounts_ocm_account
    ON fantasy_world_accounts (ocm_account_id);
