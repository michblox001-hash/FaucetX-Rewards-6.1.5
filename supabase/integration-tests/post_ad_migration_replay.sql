\set ON_ERROR_STOP on

BEGIN;

ALTER TABLE public.campaigns
  DROP CONSTRAINT IF EXISTS campaigns_post_ad_fields_check;

\ir ../migrations/20261211100000_post_ad_campaigns.sql
\ir ../migrations/20261211100000_post_ad_campaigns.sql

ROLLBACK;
