-- Official image already runs CREATE EXTENSION in 0001-install-pg_ducklake.sql.
-- Keep this idempotent for a visible PoC init step and volume re-init.
CREATE EXTENSION IF NOT EXISTS pg_ducklake;
