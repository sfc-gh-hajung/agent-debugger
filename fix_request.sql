-- FIX_REQUEST: Orchestrator that chains targeted skill creation, validation, and promotion.
-- This is the targeted equivalent of EVOLVE_SKILLS.
--
-- Flow:
--   1. CREATE_SKILL_FROM_REQUEST (AGENT_OPS) — extracts trace, generates skill
--   2. VALIDATE_SKILLS (AGENT_EVOLUTION) — replays question, confirms improvement
--   3. PROMOTE_SKILLS (AGENT_EVOLUTION) — moves skill to active, attaches to agent
--
-- Deploy to: HAEBI_DEMO.AGENT_OPS
--
-- Usage:
--   CALL HAEBI_DEMO.AGENT_OPS.FIX_REQUEST('DB.SCHEMA.AGENT_NAME', '<request_id>');
--   CALL HAEBI_DEMO.AGENT_OPS.FIX_REQUEST('DB.SCHEMA.AGENT_NAME', '<request_id>', 'claude-sonnet-4-5');

CREATE SCHEMA IF NOT EXISTS HAEBI_DEMO.AGENT_OPS;
USE SCHEMA HAEBI_DEMO.AGENT_OPS;

CREATE OR REPLACE PROCEDURE FIX_REQUEST(
    AGENT_NAME VARCHAR,
    REQUEST_ID VARCHAR,
    MODEL_NAME VARCHAR DEFAULT 'claude-sonnet-4-5'
)
RETURNS VARCHAR
LANGUAGE SQL
EXECUTE AS OWNER
AS
BEGIN
    LET create_result VARCHAR;
    LET validate_result VARCHAR;
    LET promote_result VARCHAR;

    -- Step 1: Generate skill from the specific request trace
    CALL HAEBI_DEMO.AGENT_OPS.CREATE_SKILL_FROM_REQUEST(:AGENT_NAME, :REQUEST_ID, :MODEL_NAME) INTO :create_result;

    -- Step 2: Validate the generated skill (shared sproc in AGENT_EVOLUTION)
    CALL HAEBI_DEMO.AGENT_EVOLUTION.VALIDATE_SKILLS(:AGENT_NAME) INTO :validate_result;

    -- Step 3: Promote if validated (shared sproc in AGENT_EVOLUTION)
    CALL HAEBI_DEMO.AGENT_EVOLUTION.PROMOTE_SKILLS(:AGENT_NAME) INTO :promote_result;

    RETURN '{"create": ' || :create_result || ', "validate": ' || :validate_result || ', "promote": ' || :promote_result || '}';
END;
