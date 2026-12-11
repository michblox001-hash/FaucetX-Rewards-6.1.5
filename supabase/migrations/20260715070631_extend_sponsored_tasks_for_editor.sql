/*
# Extend sponsored_tasks with full campaign editor fields

1. New Columns on `sponsored_tasks`
- `category` text NOT NULL DEFAULT 'custom' — task category: 'telegram_join', 'website_visit', 'app_install', 'social_follow', 'survey', 'custom'.
- `banner_image` text — URL to banner image (Pexels or advertiser-hosted).
- `instructions` text — step-by-step instructions shown to users.
- `verification_method` text NOT NULL DEFAULT 'automatic' — 'automatic', 'manual', 'proof_upload', 'secret_code'.
- `secret_code` text — secret code for 'secret_code' verification.
- `starts_at` timestamptz DEFAULT now() — campaign start date.
- `max_participants` int NOT NULL DEFAULT 0 — maximum participants (0 = unlimited).
- `country_targeting` text[] — array of ISO country codes to target (empty = all).
- `device_targeting` text[] — array of device types: 'mobile', 'desktop', 'tablet' (empty = all).

2. Notes
- `target_count` already exists and maps to max_participants conceptually, but we add `max_participants` for the user-facing cap while `target_count` remains the internal goal count.
- `expires_at` already serves as the end date.
- `status` already supports 'draft', 'active', 'paused', 'completed', 'rejected'. We add 'pending_approval' for the submit-for-review flow.
- No status enum constraint exists (it's text), so 'pending_approval' works without changes.
*/

ALTER TABLE sponsored_tasks
  ADD COLUMN IF NOT EXISTS category text NOT NULL DEFAULT 'custom',
  ADD COLUMN IF NOT EXISTS banner_image text,
  ADD COLUMN IF NOT EXISTS instructions text,
  ADD COLUMN IF NOT EXISTS verification_method text NOT NULL DEFAULT 'automatic',
  ADD COLUMN IF NOT EXISTS secret_code text,
  ADD COLUMN IF NOT EXISTS starts_at timestamptz DEFAULT now(),
  ADD COLUMN IF NOT EXISTS max_participants int NOT NULL DEFAULT 0,
  ADD COLUMN IF NOT EXISTS country_targeting text[],
  ADD COLUMN IF NOT EXISTS device_targeting text[];
