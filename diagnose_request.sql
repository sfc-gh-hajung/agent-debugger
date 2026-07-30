-- DIAGNOSE_REQUEST: Takes a request_id and analyzes why the agent execution was slow
-- Uses the same observability table as our self-learning pipeline
-- Feeds traces to an LLM and returns a human-readable explanation
--
-- Usage:
--   CALL HAEBI_DEMO.AGENT_OPS.DIAGNOSE_REQUEST('DB.SCHEMA.AGENT_NAME', '78e27c49-8717-4f4a-bb62-c9a215306e08');
--   CALL HAEBI_DEMO.AGENT_OPS.DIAGNOSE_REQUEST('DB.SCHEMA.AGENT_NAME', '78e27c49-...', 'claude-sonnet-4-5');

CREATE SCHEMA IF NOT EXISTS HAEBI_DEMO.AGENT_OPS;

USE SCHEMA HAEBI_DEMO.AGENT_OPS;

CREATE OR REPLACE PROCEDURE DIAGNOSE_REQUEST(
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

    parts = agent_name.split('.')
    if len(parts) != 3:
        return json.dumps({"status": "error", "message": "AGENT_NAME must be fully qualified: DB.SCHEMA.NAME"})
    db, schema, name = parts

    # First find the trace_id associated with this request_id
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

    # Get the summary span for context
    try:
        summary_row = session.sql(f"""
            SELECT 
                RECORD_ATTRIBUTES:"ai.observability.record_root.input"::STRING AS user_question,
                RECORD_ATTRIBUTES:"snow.ai.observability.agent.duration"::NUMBER AS duration_ms,
                RECORD_ATTRIBUTES:"snow.ai.observability.agent.status"::STRING AS status
            FROM TABLE(SNOWFLAKE.LOCAL.GET_AI_OBSERVABILITY_EVENTS(
                '{db}', '{schema}', '{name}', 'CORTEX AGENT'
            ))
            WHERE TRACE['trace_id']::STRING = '{trace_id}'
              AND RECORD:"name"::STRING = 'AgentV2RequestResponseInfo'
            LIMIT 1
        """).collect()
    except:
        summary_row = []

    user_question = summary_row[0]['USER_QUESTION'] if summary_row else 'unknown'
    duration_ms = summary_row[0]['DURATION_MS'] if summary_row and summary_row[0]['DURATION_MS'] else 0
    status = summary_row[0]['STATUS'] if summary_row else 'unknown'

    # Get all spans in chronological order
    try:
        spans = session.sql(f"""
            SELECT 
                TIMESTAMP,
                RECORD:"name"::STRING AS span_name,
                RECORD_ATTRIBUTES:"snow.ai.observability.agent.tool.custom_tool.name"::STRING AS tool_name,
                RECORD_ATTRIBUTES:"snow.ai.observability.agent.tool.custom_tool.argument.name"::STRING AS arg_names,
                RECORD_ATTRIBUTES:"snow.ai.observability.agent.tool.custom_tool.argument.value"::STRING AS arg_values,
                RECORD_ATTRIBUTES:"snow.ai.observability.agent.tool.custom_tool.results"::STRING AS tool_results
            FROM TABLE(SNOWFLAKE.LOCAL.GET_AI_OBSERVABILITY_EVENTS(
                '{db}', '{schema}', '{name}', 'CORTEX AGENT'
            ))
            WHERE TRACE['trace_id']::STRING = '{trace_id}'
            ORDER BY TIMESTAMP ASC
        """).collect()
    except Exception as e:
        return json.dumps({"status": "error", "message": f"Failed to get trace spans: {str(e)[:200]}"})

    if not spans:
        return json.dumps({"status": "error", "message": "No spans found for this trace"})

    # Build a readable trace timeline
    trace_timeline = ""
    tool_call_count = 0
    planning_count = 0
    for s in spans:
        span_name = s['SPAN_NAME'] or ''
        tool_name = s['TOOL_NAME'] or ''
        args = ''
        if s['ARG_NAMES'] and s['ARG_VALUES']:
            args = f" | args: {s['ARG_NAMES']}={s['ARG_VALUES']}"
        result = ''
        if s['TOOL_RESULTS']:
            result = f" | result: {s['TOOL_RESULTS'][:300]}"
        
        timestamp = str(s['TIMESTAMP'])
        trace_timeline += f"[{timestamp}] {span_name}"
        if tool_name:
            trace_timeline += f" (tool: {tool_name})"
            tool_call_count += 1
        trace_timeline += f"{args}{result}\n"
        
        if 'Planning' in span_name:
            planning_count += 1

    # Feed to LLM for analysis
    prompt = f"""You are a Cortex Agent performance diagnostician. Analyze this agent execution trace and explain why it was slow or inefficient.

AGENT: {agent_name}
REQUEST_ID: {request_id}
USER QUESTION: {user_question}
TOTAL DURATION: {duration_ms}ms ({round(duration_ms/1000, 1)}s)
STATUS: {status}
TOTAL TOOL CALLS: {tool_call_count}
PLANNING STEPS: {planning_count}

FULL TRACE TIMELINE:
{trace_timeline[:6000]}

Provide a concise diagnosis covering:
1. SUMMARY: One sentence on what happened
2. ROOT CAUSE: Why was this slow? (retries, wrong tool calls, unnecessary steps, etc.)
3. TIME BREAKDOWN: Where did the time go?
4. RECOMMENDATION: What could fix this (skill, instruction change, tool config, etc.)

Be specific. Reference actual tool names and arguments from the trace."""

    safe_prompt = prompt.replace("'", "''")
    try:
        result_row = session.sql(f"SELECT SNOWFLAKE.CORTEX.COMPLETE('{model_name}', '{safe_prompt}') AS result").collect()
        diagnosis = result_row[0]['RESULT'] if result_row else "LLM returned empty response"
    except Exception as e:
        return json.dumps({"status": "error", "message": f"LLM analysis failed: {str(e)[:200]}"})

    return json.dumps({
        "status": "success",
        "request_id": request_id,
        "trace_id": trace_id,
        "user_question": user_question[:200],
        "duration_ms": duration_ms,
        "tool_calls": tool_call_count,
        "planning_steps": planning_count,
        "diagnosis": diagnosis
    }, indent=2)
$$;
