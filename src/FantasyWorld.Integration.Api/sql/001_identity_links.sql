CREATE TABLE IF NOT EXISTS fantasy_world_identity_links (
    firebase_uid varchar(128) NOT NULL,
    fantasy_character_id varchar(128) NOT NULL,
    ocm_account_id integer NOT NULL REFERENCES accounts(id) ON DELETE CASCADE,
    ocm_player_id integer NOT NULL REFERENCES players(id) ON DELETE CASCADE,
    created_at timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (firebase_uid, fantasy_character_id),
    UNIQUE (ocm_player_id)
);

CREATE INDEX IF NOT EXISTS ix_fw_identity_links_account
    ON fantasy_world_identity_links (ocm_account_id);
