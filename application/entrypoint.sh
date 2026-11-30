#!/bin/sh
# Starts the Ollama server, downloads the model if it is not there yet, then keeps serving.
# The model lands in /root/.ollama (mount a volume there to keep it between restarts).
set -eu

MODEL="${OLLAMA_MODEL:-qwen2.5:0.5b}"

ollama serve &
SERVER_PID=$!

# pass a stop signal on to the server so the pod shuts down cleanly
trap 'kill -TERM "$SERVER_PID" 2>/dev/null || true' TERM INT

# wait (up to 60s) until the server answers
i=0
until ollama list >/dev/null 2>&1; do
    i=$((i + 1))
    if [ "$i" -gt 60 ]; then
        echo "ollama server did not start in time" >&2
        exit 1
    fi
    sleep 1
done

if ollama list | awk 'NR>1 {print $1}' | grep -qx "$MODEL"; then
    echo "model $MODEL already present"
else
    echo "pulling model $MODEL"
    ollama pull --insecure "$MODEL"
fi

wait "$SERVER_PID"
