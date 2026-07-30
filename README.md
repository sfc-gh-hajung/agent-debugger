# Cortex Agent Debugger

Diagnose and fix slow Cortex Agent requests with two SQL calls.

## What it does

**DIAGNOSE_REQUEST** — Read-only. Takes a request_id, reads the agent trace, and uses an LLM to explain why the request was slow. Returns root cause, time breakdown, and recommendations.

**FIX_REQUEST** — Takes action. Same input, but generates a skill to fix the inefficiency pattern, validates it by replaying the question, and promotes it to the agent as a new version.

## Quick Start

```sql
-- Understand why a request was slow
CALL DIAGNOSE_REQUEST('DB.SCHEMA.AGENT_NAME', '<request_id>');

-- Fix it (generate skill, validate, promote)
CALL FIX_REQUEST('DB.SCHEMA.AGENT_NAME', '<request_id>');
```

## Prerequisites

FIX_REQUEST depends on shared infrastructure from the [Self-Improving Cortex Agents](https://github.com/haebichan/Self-Improving-Cortex-Agents) project:

- `AGENT_SKILLS` internal stage (stores SKILL.md files)
- `SKILL_REGISTRY` table (tracks skill lifecycle)
- `SKILL_CONTENT_STAGING` table (temp table for COPY INTO)
- `TEXT_FORMAT` file format
- `VALIDATE_SKILLS` procedure
- `PROMOTE_SKILLS` procedure

DIAGNOSE_REQUEST has no dependencies beyond access to the agent's observability traces.

## Setup

1. Deploy the shared infrastructure from [Self-Improving Cortex Agents](https://github.com/haebichan/Self-Improving-Cortex-Agents) if you haven't already.

2. Deploy the Agent Debugger procedures:

```sql
-- Run these in a Snowflake worksheet:
-- 1. Deploy DIAGNOSE_REQUEST
@diagnose_request.sql

-- 2. Deploy CREATE_SKILL_FROM_REQUEST  
@create_skill_from_request.sql

-- 3. Deploy FIX_REQUEST (orchestrator)
@fix_request.sql
```

## How it works

### DIAGNOSE_REQUEST

1. Takes request_id → finds trace_id from `GET_AI_OBSERVABILITY_EVENTS`
2. Pulls all spans (planning steps, tool calls, results)
3. Feeds full trace timeline to `SNOWFLAKE.CORTEX.COMPLETE`
4. Returns LLM diagnosis: summary, root cause, time breakdown, recommendations

### FIX_REQUEST

1. **CREATE_SKILL_FROM_REQUEST** — Reads trace, LLM generates a SKILL.md, writes to staging, registers as draft
2. **VALIDATE_SKILLS** — Replays the original question with skill attached, confirms fewer tool calls / faster execution
3. **PROMOTE_SKILLS** — Copies skill to permanent stage path, creates new agent version, sets PRODUCTION alias

If validation fails, the pipeline stops. Nothing gets deployed.

## Architecture

```
DIAGNOSE_REQUEST (AGENT_OPS)          — read-only diagnosis
FIX_REQUEST (AGENT_OPS)               — orchestrator
  → CREATE_SKILL_FROM_REQUEST         — targeted skill generation
  → VALIDATE_SKILLS (AGENT_EVOLUTION) — shared validation
  → PROMOTE_SKILLS (AGENT_EVOLUTION)  — shared promotion
```

## Infrastructure

All native Snowflake primitives:

- **GET_AI_OBSERVABILITY_EVENTS** — reads agent traces
- **SNOWFLAKE.CORTEX.COMPLETE** — LLM generates diagnoses and skills
- **Internal Stage** — stores SKILL.md files
- **Agent Versioning** — ALTER AGENT for version control and rollback
- **SKILL_REGISTRY table** — tracks skill lifecycle (draft → validated → active)

No external services. No additional infrastructure beyond what Snowflake provides.

## Related

- [Self-Improving Cortex Agents](https://github.com/haebichan/Self-Improving-Cortex-Agents) — The automated, scheduled version of this system
- [Blog: Self-Improving Cortex Agents in Snowflake](https://medium.com/snowflake/self-improving-cortex-agents-in-snowflake-60b129e901c5)
