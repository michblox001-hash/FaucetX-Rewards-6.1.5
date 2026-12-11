-- The BEFORE INSERT trigger writes task secrets before the sponsored task row exists.
ALTER TABLE private.task_verification_secrets
  ALTER CONSTRAINT task_verification_secrets_task_id_fkey
  DEFERRABLE INITIALLY DEFERRED;
