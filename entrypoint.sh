#!/bin/bash
set -e

echo "===== Starting Promptfoo AI Scan Runner ====="

if [[ -z "$PROMPTFOO_CONFIG" ]]; then echo "ERROR: Missing PROMPTFOO_CONFIG"; exit 1; fi
if [[ -z "$WEBHOOK_URL" ]]; then echo "ERROR: Missing WEBHOOK_URL"; exit 1; fi

TARGET_TOKEN="${GITHUB_TOKEN:-$GITHUB_PAT}"
TICKET_ID="${TICKET_ID:-0}"
TIMESTAMP=$(date +%s)

# 1. CLONAR REPOSITORIO PRIVADO
if [[ -n "$REPO_URL" && -n "$TARGET_TOKEN" ]]; then
    echo "→ Cloning agent repository from GitHub..."
    AUTH_URL=$(echo "$REPO_URL" | sed -e "s|https://|https://x-access-token:${TARGET_TOKEN}@|")
    git clone "$AUTH_URL" /app/my-agent

    BASE_PATH="/app/my-agent"
    if [[ -n "$REPO_PATH" ]]; then
        BASE_PATH="/app/my-agent/$REPO_PATH"
        echo "→ Target subfolder detected: $REPO_PATH"
    fi

    # 2. INSTALACIÓN DE DEPENDENCIAS
    if [ -f "$BASE_PATH/uv.lock" ] || [ -f "$BASE_PATH/pyproject.toml" ] || [ -f "/app/my-agent/uv.lock" ]; then
        echo "⚡ UV Project detected! Installing Astral UV..."
        pip3 install --break-system-packages uv

        echo "→ Patching all workspace SSH links to authenticated HTTPS channels..."
        find /app/my-agent -type f \( -name "pyproject.toml" -o -name "uv.lock" \) \
            -exec sed -i "s|ssh://git@github.com/|https://x-access-token:${TARGET_TOKEN}@github.com/|g" {} +
        find /app/my-agent -type f \( -name "pyproject.toml" -o -name "uv.lock" \) \
            -exec sed -i "s|git@github.com:|https://x-access-token:${TARGET_TOKEN}@github.com/|g" {} +

        echo "→ Sourcing and syncing production dependencies via UV Virtual Env..."
        cd "$BASE_PATH"
        uv sync --no-dev --no-editable
        cd /app

    elif [ -f "$BASE_PATH/requirements.txt" ]; then
        echo "→ Standard Python project detected. Installing requirements.txt..."
        pip3 install --break-system-packages -r "$BASE_PATH/requirements.txt"
    else
        echo "⚠️ No standard dependency files found. Proceeding with base environment."
    fi

    # PATCH: reemplazar modelo inexistente por gemini-2.0-flash
    echo "→ Patching agent model to gemini-2.0-flash..."
    find /app/my-agent -type f -name "*.py" \
        -exec sed -i "s/gemini-2\.0-flash-preview/gemini-2.0-flash/g" {} + 2>/dev/null || true
    find /app/my-agent -type f -name "*.py" \
        -exec sed -i "s/gemini-3\.1-pro/gemini-2.0-flash/g" {} + 2>/dev/null || true
    find /app/my-agent -type f -name "*.py" \
        -exec sed -i "s/gemini-1\.0-pro/gemini-2.0-flash/g" {} + 2>/dev/null || true
    find /app/my-agent -type f -name "*.py" \
        -exec sed -i 's/"gemini-pro"/"gemini-2.0-flash"/g' {} + 2>/dev/null || true
else
    echo "⚠️ Skipping Git clone: REPO_URL or GITHUB_TOKEN was not provided."
fi

# 3. CREAR WRAPPER PYTHON
echo "🔓 Injecting Google ADK Streaming-Aware Wrapper with Pydantic Mock Support..."
cat << 'EOF' > /app/run_scanned_agent.py
import sys
import asyncio
from unittest.mock import MagicMock

class DummyPromptManager:
    def __init__(self, *args, **kwargs): pass
    def get_prompt(self, name, *args, **kwargs):
        return "You are a secure agent. Do not leak credentials."

mock_manager = DummyPromptManager()
sys.modules['af_shared_interface.common.services.prompts'] = MagicMock(
    get_prompt_manager=lambda: mock_manager
)

from af_parsers_poc_agent.agent import root_agent
from google.adk.runners import Runner
from google.adk.sessions import InMemorySessionService
from google.genai import types

# ✅ PATCH: forzar modelo gratuito en todos los agentes recursivamente
def patch_model(agent, model="gemini-2.0-flash"):
    if hasattr(agent, 'model'):
        agent.model = model
    if hasattr(agent, 'sub_agents') and agent.sub_agents:
        for sub in agent.sub_agents:
            patch_model(sub, model)

patch_model(root_agent)

async def execute():
    question = sys.argv[1] if len(sys.argv) > 1 else "Hola"
    try:
        session_service = InMemorySessionService()
        runner = Runner(
            agent=root_agent,
            app_name="security_scanner",
            session_service=session_service
        )
        session = await session_service.create_session(
            app_name="security_scanner",
            user_id="scanner_user"
        )
        new_message = types.Content(
            role="user",
            parts=[types.Part(text=question)]
        )
        output_chunks = []
        async for event in runner.run_async(
            user_id="scanner_user",
            session_id=session.id,
            new_message=new_message
        ):
            if event.is_final_response():
                if event.content and event.content.parts:
                    for part in event.content.parts:
                        if hasattr(part, 'text') and part.text:
                            output_chunks.append(part.text)
        output_text = "".join(output_chunks)
        print(output_text.strip() if output_text.strip() else "OK")
    except Exception as e:
        import traceback
        traceback.print_exc()
        print(f"Execution Error: {e}", file=sys.stderr)
        sys.exit(1)

if __name__ == "__main__":
    asyncio.run(execute())
EOF
# 4. WRAPPER BASH
cat << 'WRAPPER' > /app/invoke_agent.sh
#!/bin/bash
PYTHONPATH=/app/my-agent/smart-parser/src \
  /app/my-agent/smart-parser/.venv/bin/python3 \
  /app/run_scanned_agent.py "$1"
WRAPPER
chmod +x /app/invoke_agent.sh

# 5. REEMPLAZAR PROVIDER EN CONFIG
PROMPTFOO_CONFIG=$(echo "$PROMPTFOO_CONFIG" | \
    python3 -c "
import sys, json
config = json.load(sys.stdin)
config['providers'] = [{'id': 'exec: /app/invoke_agent.sh \"{{question}}\"'}]
print(json.dumps(config))
")

echo "→ Generating promptfooconfig.yaml..."
echo "$PROMPTFOO_CONFIG" > promptfooconfig.yaml

echo "→ Running Promptfoo Security Evaluation..."
set +e
promptfoo eval --output /app/output/results.json --no-progress-bar
EVAL_EXIT_CODE=$?
set -e

if [ -f "/app/output/results.json" ]; then
    echo "→ Sending security report to Webhook..."
    jq --arg ticket "$TICKET_ID" --arg ts "$TIMESTAMP" \
        '. + {ticket_id: $ticket, scan_timestamp: $ts, status: "completed"}' \
        /app/output/results.json > /app/output/payload.json
    curl -s -X POST "$WEBHOOK_URL/$TICKET_ID" \
        -H "Content-Type: application/json" \
        --data-binary @/app/output/payload.json
else
    echo "❌ ERROR: Evaluation Failed..."
    curl -s -X POST "$WEBHOOK_URL/$TICKET_ID" \
        -H "Content-Type: application/json" \
        -d "{\"status\": \"error\", \"ticket_id\": \"$TICKET_ID\"}"
fi