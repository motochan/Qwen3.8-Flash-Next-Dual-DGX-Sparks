#!/usr/bin/env bash
# start-v035.sh — same 2-node launch as start.sh on stock vLLM 0.35.0.
# Usage: ./start-v035.sh [--launch|--no-download]   (both nodes need the same image ID)
# Rollback: ./stop.sh && ./start.sh --launch   (image from .env, unchanged)
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$SCRIPT_DIR"

export V035=true
export OVERRIDE_IMAGE="${OVERRIDE_IMAGE:-local/vllm-openai:0.35.0-nccl2327}"
# fp8 KV is native in 0.35; keep the .env value (default fp8).
export OVERRIDE_GPU_MEMORY_UTILIZATION="${OVERRIDE_GPU_MEMORY_UTILIZATION:-0.80}"
export SKIP_PLE_PATCH=true

exec "$SCRIPT_DIR/start.sh" "$@"
