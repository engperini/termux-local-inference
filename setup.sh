#!/data/data/com.termux/files/usr/bin/bash
# Work in progress. Sets up llama.cpp (Vulkan) + a GGUF model + Pi Coding Agent
# on native Termux. See README.md for what works and what does not.
set -euo pipefail

# ---- Settings (override with environment variables) -------------------------
# Pin llama.cpp to a known commit, tag or branch. Empty = build current HEAD.
LLAMA_CPP_REF="${LLAMA_CPP_REF:-}"
LLAMA_DIR="${LLAMA_DIR:-$HOME/llama.cpp}"
MODEL_REPO="${MODEL_REPO:-mradermacher/Huihui-Qwen3-8B-abliterated-v2-GGUF}"
MODEL_FILE="${MODEL_FILE:-Huihui-Qwen3-8B-abliterated-v2.Q4_K_M.gguf}"
MODEL_DIR="${MODEL_DIR:-$HOME/models/qwen3-8b}"
HOST="${HOST:-127.0.0.1}"
PORT="${PORT:-8080}"
BUILD_JOBS="${BUILD_JOBS:-6}"

echo "=== 1/5: Packages (Vulkan loader, toolchain, Node.js) ==="
pkg update -y && pkg upgrade -y
pkg install -y x11-repo
pkg install -y git cmake clang ninja python rust make pkg-config \
  vulkan-tools vulkan-loader-android vulkan-headers shaderc \
  nodejs tmux curl

# Warn early if Vulkan resolves to a CPU driver instead of the phone GPU.
GPU_NAME="$(vulkaninfo --summary 2>/dev/null | grep -m1 deviceName || true)"
echo "Vulkan device: ${GPU_NAME:-not detected}"
if echo "$GPU_NAME" | grep -qi llvmpipe; then
  echo "WARNING: Vulkan is using llvmpipe (CPU). Remove mesa-vulkan-icd-swrast /"
  echo "vulkan-loader-generic and reinstall vulkan-loader-android. See README.md."
fi

echo "=== 2/5: Building llama.cpp with Vulkan ==="
if [ ! -d "$LLAMA_DIR" ]; then
  git clone https://github.com/ggml-org/llama.cpp.git "$LLAMA_DIR"
fi
cd "$LLAMA_DIR"
if [ -n "$LLAMA_CPP_REF" ]; then
  git fetch --tags origin
  git checkout "$LLAMA_CPP_REF"
fi
BUILT_COMMIT="$(git rev-parse HEAD)"
cmake -B build -DGGML_VULKAN=1 -DLLAMA_CURL=OFF -DGGML_NATIVE=OFF
cmake --build build --config Release -j"$BUILD_JOBS"
echo "$BUILT_COMMIT" > "$HOME/.llama-cpp-built-commit"
echo "Built llama.cpp commit: $BUILT_COMMIT"

echo "=== 3/5: Downloading model ($MODEL_FILE) ==="
pip install "huggingface_hub==0.29.3"
mkdir -p "$MODEL_DIR"
HF_HUB_DISABLE_XET=1 huggingface-cli download "$MODEL_REPO" \
  --include "$MODEL_FILE" \
  --local-dir "$MODEL_DIR"

echo "=== 4/5: Installing Pi Coding Agent and writing its model config ==="
npm install -g @mariozechner/pi-coding-agent

mkdir -p "$HOME/.pi/agent"
if [ -f "$HOME/.pi/agent/models.json" ]; then
  cp "$HOME/.pi/agent/models.json" "$HOME/.pi/agent/models.json.bak"
  echo "Existing models.json saved as models.json.bak"
fi
cat << EOF > "$HOME/.pi/agent/models.json"
{
  "providers": {
    "llama-cpp": {
      "baseUrl": "http://${HOST}:${PORT}/v1",
      "api": "openai-completions",
      "apiKey": "none",
      "compat": {
        "supportsDeveloperRole": false,
        "supportsReasoningEffort": false
      },
      "models": [
        {
          "id": "${MODEL_FILE}",
          "name": "Local llama.cpp (${MODEL_FILE})",
          "reasoning": true,
          "contextWindow": 32768,
          "maxTokens": 8192
        }
      ]
    }
  }
}
EOF

echo "=== 5/5: Writing ~/start-ai.sh and ~/stop-ai.sh ==="
cat << EOF > "$HOME/.local-ai.env"
LLAMA_DIR="${LLAMA_DIR}"
MODEL_PATH="${MODEL_DIR}/${MODEL_FILE}"
MODEL_ID="${MODEL_FILE}"
HOST="${HOST}"
PORT="${PORT}"
EOF

cat << 'RUN' > "$HOME/start-ai.sh"
#!/data/data/com.termux/files/usr/bin/bash
# Starts llama-server (if not already healthy) and opens Pi.
# Every setting below can be overridden, e.g.:  NGL=0 ~/start-ai.sh
. "$HOME/.local-ai.env"

NGL="${NGL:-99}"            # GPU layers. 0 = CPU only.
CTX="${CTX:-32768}"
THREADS="${THREADS:-4}"
WAIT_SECS="${WAIT_SECS:-180}"
LOG="$HOME/llama_server.log"
URL="http://${HOST}:${PORT}"

healthy() { curl -s "${URL}/health" | grep -q '"ok"'; }

termux-wake-lock

if ! healthy; then
  pkill -f llama-server 2>/dev/null && sleep 1

  # Small batches keep the Adreno driver from hitting its watchdog on long
  # prompts. They are only applied on the GPU path; CPU keeps llama.cpp defaults.
  BATCH_ARGS=()
  if [ "$NGL" != "0" ]; then
    BATCH_ARGS=(-b "${BATCH:-64}" -ub "${UBATCH:-32}")
    export GGML_VK_DISABLE_F16=1 GGML_VK_DISABLE_COOPMAT=1
  fi

  cd "$LLAMA_DIR"
  nohup ./build/bin/llama-server \
    -m "$MODEL_PATH" \
    --fit off \
    -ngl "$NGL" \
    -c "$CTX" \
    -np 1 \
    "${BATCH_ARGS[@]}" \
    -t "$THREADS" \
    --jinja \
    --host "$HOST" \
    --port "$PORT" > "$LOG" 2>&1 &
  SERVER_PID=$!

  echo "Loading model (ngl=$NGL, ctx=$CTX). Waiting up to ${WAIT_SECS}s..."
  for _ in $(seq 1 "$WAIT_SECS"); do
    healthy && break
    if ! kill -0 "$SERVER_PID" 2>/dev/null; then
      echo "llama-server exited during startup."
      break
    fi
    sleep 1
  done
fi

if healthy; then
  echo "Server ready. Opening Pi..."
  cd ~
  pi --provider llama-cpp --model "$MODEL_ID"
else
  echo "Server did not become healthy. Last lines of $LOG:"
  tail -n 15 "$LOG"
  exit 1
fi
RUN
chmod +x "$HOME/start-ai.sh"

cat << 'STOP' > "$HOME/stop-ai.sh"
#!/data/data/com.termux/files/usr/bin/bash
# Stops the server and releases the wake lock.
pkill -f llama-server 2>/dev/null
termux-wake-unlock
echo "llama-server stopped."
STOP
chmod +x "$HOME/stop-ai.sh"

echo
echo "Setup finished. llama.cpp commit: $BUILT_COMMIT"
echo "Start with: ~/start-ai.sh    Stop with: ~/stop-ai.sh"
