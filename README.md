# Local LLM on Android: llama.cpp + Vulkan on Adreno 840 (Termux)

> **Status: work in progress.** These are notes from one day of experiments on
> one phone. Plain chat generation works. Using it as a coding agent does not
> work well yet (see [Limitations](#limitations)). Nothing here is a guarantee
> that it will run on your device.

The goal is to run a GGUF model with GPU acceleration through Vulkan on native
Termux (no root, no proot) and connect it to the
[Pi Coding Agent](https://www.npmjs.com/package/@mariozechner/pi-coding-agent)
through llama.cpp's OpenAI-compatible server.

## Tested hardware

Only this one configuration has been tried:

| | |
|---|---|
| Device | HONOR Magic V6 (`PNM-N49`) |
| SoC | Qualcomm Snapdragon 8 Elite Gen 5 (Oryon, ARM64) |
| GPU | Qualcomm Adreno 840, Vulkan 1.4 via `vulkan-loader-android` |
| RAM / storage | 16 GB LPDDR5X / 1 TB UFS 4.1 |
| Model | `Huihui-Qwen3-8B-abliterated-v2`, `Q4_K_M` (~5.03 GB) |
| Compiler | Termux `clang` 21 |

## Results so far

| Measurement | Value | Notes |
|---|---|---|
| Generation speed, llama.cpp alone | ~12 tokens/s | All layers on GPU |
| Prompt processing speed | not measured yet | Suspected bottleneck, see below |
| RAM use at 32K context | ~7.2 GB | Single slot |
| Agent use (Pi, Hermes) | not usable in practice | See Limitations |

The llama.cpp commit used for these numbers was not recorded. `setup.sh` now
writes the commit it builds to `~/.llama-cpp-built-commit`.

## What was needed to get this far

These are the three problems that took the most time. They may or may not apply
to other Adreno GPUs or other llama.cpp versions.

### 1. Keep Vulkan on the real GPU driver

Some Termux packages (`ffmpeg` is one) pull in `mesa-vulkan-icd-swrast` or
`vulkan-loader-generic`. With those installed, Vulkan resolves to `llvmpipe`,
which is a CPU renderer. Check with:

```bash
vulkaninfo --summary | grep deviceName
```

It should print `Adreno (TM) 840`, not `llvmpipe`.

### 2. Build llama.cpp with `GGML_NATIVE=OFF`

With `clang` 21 on this SoC, a native build hit an internal compiler error in
the ARM SME code paths. This configuration builds:

```bash
cmake -B build -DGGML_VULKAN=1 -DLLAMA_CURL=OFF -DGGML_NATIVE=OFF
```

### 3. Keep the Adreno driver alive on long prompts

| Setting | Problem it avoided |
|---|---|
| `GGML_VK_DISABLE_F16=1 GGML_VK_DISABLE_COOPMAT=1` | `vk::Queue::submit: ErrorInitializationFailed` in the matrix-multiply shaders |
| `-b 64 -ub 32` | `device lost on Vulkan0` (GPU watchdog) during prompt processing |
| `--fit off -ngl 99 -c 32768 -np 1` | Loads all layers on GPU with one 32K-token slot |

## Limitations

- **Agent use is too slow to be practical.** The 12 tokens/s figure is
  generation only. An agent sends thousands of prompt tokens on every turn
  (system prompt, tool definitions, command output), and the `-b 64 -ub 32`
  setting that keeps the GPU stable also throttles prompt processing. This is
  the suspected cause; it has not been measured yet.
- **Thinking adds to the wait.** With reasoning on, the model generates its
  `<think>` block at generation speed before every action.
- **Tool calling with this model is unverified.** An 8B model at `Q4_K_M` is
  small for agent work, and this is an abliterated variant. The standard
  Qwen3-8B has not been compared.
- **Pi's `/thinking` levels are unverified.** The config sets
  `supportsReasoningEffort: false`, so the levels may have no effect on the
  server.
- **llama.cpp moves fast.** The flags above were found on one build and may be
  unnecessary or insufficient on another.
- **The current `setup.sh` has not been re-run on a clean Termux install.** It
  is a cleaned-up version of the commands that were run by hand.

## Next steps

- [ ] Record prompt processing speed (`prompt eval time` in `~/llama_server.log`)
- [ ] Compare against CPU only (`NGL=0 ~/start-ai.sh`), which uses default batch sizes
- [ ] Try standard Qwen3-8B with thinking off and check tool calls
- [ ] Find the largest `-b` / `-ub` values that stay stable on the GPU
- [ ] Pin and document a known-good llama.cpp commit
- [ ] Look at NPU (Hexagon) engines as an alternative to the GPU path

## Setup

On a Termux install (the F-Droid or GitHub build, not the Play Store one):

```bash
chmod +x setup.sh && ./setup.sh
```

This installs packages, builds llama.cpp, downloads the model (~5 GB), installs
Pi, overwrites `~/.pi/agent/models.json` (a backup is kept as
`models.json.bak`) and writes `~/start-ai.sh` and `~/stop-ai.sh`.

Settings can be overridden with environment variables:

| Variable | Default | Purpose |
|---|---|---|
| `LLAMA_CPP_REF` | empty (current HEAD) | llama.cpp commit, tag or branch to build |
| `MODEL_REPO` | `mradermacher/Huihui-Qwen3-8B-abliterated-v2-GGUF` | Hugging Face repository |
| `MODEL_FILE` | `Huihui-Qwen3-8B-abliterated-v2.Q4_K_M.gguf` | GGUF file to download |
| `MODEL_DIR` | `~/models/qwen3-8b` | Where the model is stored |
| `HOST` / `PORT` | `127.0.0.1` / `8080` | Server address |

Example:

```bash
LLAMA_CPP_REF=<commit> ./setup.sh
```

## Usage

Start the server and open Pi:

```bash
~/start-ai.sh
```

The server keeps running in the background after Pi exits, so reopening is
fast. Runtime settings can be overridden per run:

| Variable | Default | Purpose |
|---|---|---|
| `NGL` | `99` | GPU layers. `0` runs on CPU and skips the Adreno workarounds |
| `CTX` | `32768` | Context size in tokens |
| `BATCH` / `UBATCH` | `64` / `32` | Batch sizes on the GPU path |
| `THREADS` | `4` | CPU threads |
| `WAIT_SECS` | `180` | How long to wait for the model to load |

```bash
NGL=0 ~/start-ai.sh              # CPU only
BATCH=128 UBATCH=64 ~/start-ai.sh  # try larger batches on GPU
```

Stop the server and release the wake lock:

```bash
~/stop-ai.sh
```

If you change settings, stop the server first; `start-ai.sh` reuses a server
that is already running.

## Measuring

After a prompt, llama-server logs its timings:

```bash
grep -E "prompt eval time|eval time" ~/llama_server.log | tail -n 4
```

`prompt eval time` is the prompt processing speed and `eval time` is the
generation speed. Reports from other devices are welcome.

## License

[MIT](LICENSE)
