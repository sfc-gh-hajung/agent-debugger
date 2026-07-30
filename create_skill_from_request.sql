-- CREATE_SKILL_FROM_REQUEST: Extracts trace data for a specific request_id
-- and generates a skill to prevent that inefficiency pattern.
--
-- This is the targeted equivalent of CREATE_OR_REFINE_SKILLS.
-- Instead of scanning broadly for slow traces, it takes a specific request_id.
--
-- Deploy to: HAEBI_DEMO.AGENT_OPS

CREATE SCHEMA IF NOT EXISTS HAEBI_DEMO.AGENT_OPS;
USE SCHEMA HAEBI_DEMO.AGENT_OPS;

CREATE OR REPLACE PROCEDURE CREATE_SKILL_FROM_REQUEST(
    AGENT_NAME VARCHAR,
    REQUEST_ID VARCHAR,
    MODEL_NAME VARCHAR DEFAULT 'claude-sonnet-4-5'
)
RETURNS VARCHAR
LANGUAGE PYTHON
RUNTIME_VERSION = '3.11'
PACKAGES = ('snowflake-snowpark-python')
HANDLER = 'run'
EXECUTE AS OWNER
AS
$$
def run(session, agent_name, request_id, model_name='claude-sonnet-4-5'):
    import json
    import re

    parts = agent_name.split('.')
    if len(parts) != 3:
        return json.dumps({"status": "error", "message": "AGENT_NAME must be fully qualified: DB.SCHEMA.NAME"})
    db, schema, name = parts

    stage_base = f"@{db}.{schema}.AGENT_SKILLS"
    registry_table = f"{db}.{schema}.SKILL_REGISTRY"
    staging_table = f"{db}.{schema}.SKILL_CONTENT_STAGING"

    # Find the trace for this request_id
    try:
        trace_row = session.sql(f"""
            SELECT TRACE['trace_id']::STRING AS trace_id
            FROM TABLE(SNOWFLAKE.LOCAL.GET_AI_OBSERVABILITY_EVENTS(
                '{db}', '{schema}', '{name}', 'CORTEX AGENT'
            ))
            WHERE RECORD_ATTRIBUTES:"snow.ai.observability.agent.request_id"::STRING = '{request_id}'
            LIMIT 1
        """).collect()
    except Exception as e:
        return json.dumps({"status": "error", "message": f"Failed to query observability events: {str(e)[:200]}"})

    if not trace_row:
        return json.dumps({"status": "error", "message": f"No trace found for request_id: {request_id}"})

    trace_id = trace_row[0]['TRACE_ID']

    # Check if already processed
    try:
        existing = session.sql(f"SELECT SKILL_NAME FROM {registry_table} WHERE TRACE_ID = '{trace_id}' AND AGENT_NAME = '{agent_name}'").collect()
        if existing:
            return json.dumps({"status": "already_processed", "trace_id": trace_id, "existing_skill": existing[0]['SKILL_NAME']})
    except:
        pass

    # Get trace summary
    try:
        summary_row = session.sql(f"""
            SELECT 
                RECORD_ATTRIBUTES:"ai.observability.record_root.input"::STRING AS user_question,
                RECORD_ATTRIBUTES:"snow.ai.observability.agent.duration"::NUMBER AS duration_ms
            FROM TABLE(SNOWFLAKE.LOCAL.GET_AI_OBSERVABILITY_EVENTS(
                '{db}', '{schema}', '{name}', 'CORTEX AGENT'
            ))
            WHERE TRACE['trace_id']::STRING = '{trace_id}'
              AND RECORD:"name"::STRING = 'AgentV2RequestResponseInfo'
            LIMIT 1
        """).collect()
    except:
        summary_row = []

    user_question = summary_row[0]['USER_QUESTION'][:500] if summary_row and summary_row[0]['USER_QUESTION'] else 'unknown'
    duration_ms = summary_row[0]['DURATION_MS'] if summary_row and summary_row[0]['DURATION_MS'] else 0

    # Get detailed tool call spans
    try:
        detail_rows = session.sql(f"""
            SELECT 
                RECORD:"name"::STRING AS span_name,
                RECORD_ATTRIBUTES:"snow.ai.observability.agent.tool.custom_tool.name"::STRING AS tool_name,
                RECORD_ATTRIBUTES:"snow.ai.observability.agent.tool.custom_tool.argument.name"::STRING AS arg_names,
                RECORD_ATTRIBUTES:"snow.ai.observability.agent.tool.custom_tool.argument.value"::STRING AS arg_values,
                RECORD_ATTRIBUTES:"snow.ai.observability.agent.tool.custom_tool.results"::STRING AS tool_results
            FROM TABLE(SNOWFLAKE.LOCAL.GET_AI_OBSERVABILITY_EVENTS(
                '{db}', '{schema}', '{name}', 'CORTEX AGENT'
            ))
            WHERE TRACE['trace_id']::STRING = '{trace_id}'
              AND (RECORD:"name"::STRING LIKE 'SystemExecuteSQLTool%' OR RECORD:"name"::STRING LIKE 'ToolCall%')
            ORDER BY TIMESTAMP ASC
        """).collect()
    except Exception as e:
        return json.dumps({"status": "error", "message": f"Failed to get trace details: {str(e)[:200]}"})

    tool_call_count = len(detail_rows)

    # Build trace summary for LLM
    trace_detail = f"--- TRACE: {user_question[:80]} ({tool_call_count} tool calls, {round(duration_ms/1000, 1)}s) ---\n"
    for dr in detail_rows:
        tool_name = dr['TOOL_NAME'] or dr['SPAN_NAME']
        args = ""
        if dr['ARG_NAMES'] and dr['ARG_VALUES']:
            args = f"args({dr['ARG_NAMES']}={dr['ARG_VALUES']})"
        result = dr['TOOL_RESULTS'][:300] if dr['TOOL_RESULTS'] else ''
        trace_detail += f"  {tool_name}: {args} -> {result}\n"

    # Load existing skills for refinement context
    existing_skills_text = ""
    try:
        rows = session.sql(f"SELECT SKILL_NAME, DESCRIPTION FROM {registry_table} WHERE STATUS = 'active' AND AGENT_NAME = '{agent_name}'").collect()
        if rows:
            for r in rows:
                existing_skills_text += f"\nSkill '{r['SKILL_NAME']}': {r['DESCRIPTION']}\n"
        else:
            existing_skills_text = "None (creating first skill)"
    except:
        existing_skills_text = "None (creating first skill)"

    # Generate skill via LLM
    prompt = f"""You are generating a SKILL.md for a Cortex Agent. The agent struggled with this request (too many tool calls due to retries/errors). Your skill must teach the agent the CORRECT pattern to avoid errors on the FIRST try.

RULES:
- Reference the agent's tools by their actual names from the traces
- Be SPECIFIC about what causes errors and how to avoid them
- MAX 8 lines after frontmatter
- Skill name must use keywords from the question

EXISTING SKILLS:
{existing_skills_text}

FAILED QUESTION:
- {user_question}

TRACE:
{trace_detail[:4000]}

Return ONLY the SKILL.md content:
---
name: <kebab-case-with-question-keywords>
description: <trigger words from questions>
---
<5-8 specific lines>"""

    safe_prompt = prompt.replace("'", "''")
    try:
        result_row = session.sql(f"SELECT SNOWFLAKE.CORTEX.COMPLETE('{model_name}', '{safe_prompt}') AS result").collect()
        skill_content = result_row[0]['RESULT'] if result_row else None
    except Exception as e:
        return json.dumps({"status": "error", "message": f"Skill generation failed: {str(e)[:100]}"})

    if not skill_content:
        return json.dumps({"status": "error", "message": "Empty skill content from LLM"})

    # Extract skill name from generated content
    skill_name = None
    lines = re.split(r'[\n\\n]+', skill_content)
    for line in lines:
        line = line.strip()
        if line.startswith('name:'):
            extracted = line.replace('name:', '').strip().strip('"').strip("'")
            if extracted and len(extracted) > 3:
                skill_name = extracted
            break
    if not skill_name:
        match = re.search(r'name:\s*([a-z][a-z0-9-]+)', skill_content)
        if match:
            skill_name = match.group(1)
    if not skill_name:
        skill_name = 'fix-' + request_id[:8]

    # Write skill to staging
    session.sql(f"TRUNCATE TABLE {staging_table}").collect()
    safe_content = skill_content.replace("'", "''")
    session.sql(f"INSERT INTO {staging_table} (CONTENT) VALUES ('{safe_content}')").collect()
    session.sql(f"""
        COPY INTO {stage_base}/staging/{skill_name}/SKILL.md
        FROM (SELECT CONTENT FROM {staging_table})
        FILE_FORMAT = (TYPE = CSV FIELD_OPTIONALLY_ENCLOSED_BY = NONE COMPRESSION = NONE)
        OVERWRITE = TRUE SINGLE = TRUE
    """).collect()

    # Register in skill registry as draft
    desc_line = ""
    for line in lines:
        line = line.strip()
        if line.startswith('description:'):
            desc_line = line.replace('description:', '').strip().strip('"').strip("'")[:100]
            break
    safe_desc = desc_line.replace("'", "''")
    safe_question = user_question.replace("'", "''")

    session.sql(f"""
        MERGE INTO {registry_table} AS tgt
        USING (SELECT '{trace_id}' AS trace_id, '{agent_name}' AS agent_name) AS src
        ON tgt.TRACE_ID = src.trace_id AND tgt.AGENT_NAME = src.agent_name
        WHEN MATCHED THEN UPDATE SET 
            SKILL_NAME = '{skill_name}', STATUS = 'draft', DESCRIPTION = '{safe_desc}',
            ORIGINAL_QUESTION = '{safe_question}', ORIGINAL_TOOL_CALLS = {tool_call_count},
            ORIGINAL_DURATION_SECONDS = {round(duration_ms/1000)}, UPDATED_AT = CURRENT_TIMESTAMP()
        WHEN NOT MATCHED THEN INSERT (SKILL_NAME, STATUS, DESCRIPTION, ORIGINAL_QUESTION, ORIGINAL_TOOL_CALLS, ORIGINAL_DURATION_SECONDS, TRACE_ID, AGENT_NAME, CREATED_AT, UPDATED_AT)
            VALUES ('{skill_name}', 'draft', '{safe_desc}', '{safe_question}', {tool_call_count}, {round(duration_ms/1000)}, '{trace_id}', '{agent_name}', CURRENT_TIMESTAMP(), CURRENT_TIMESTAMP())
    """).collect()

    session.sql(f"ALTER STAGE {db}.{schema}.AGENT_SKILLS REFRESH").collect()

    return json.dumps({
        "status": "success",
        "skill_name": skill_name,
        "trace_id": trace_id,
        "user_question": user_question[:200],
        "duration_ms": duration_ms,
        "tool_calls": tool_call_count,
        "skill_content_preview": skill_content[:500]
    }, indent=2)
$$;
