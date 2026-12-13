# yp-autostart

Coordinated reboot recovery for the gb10 TP2 pair (head gb10-right, worker gb10-left).
Installed on the head at `~/yp-autostart/` (script + `yp-autostart.service`/`.timer`).

Lane switch for the qwen38fn fallback / GID relaunch (when `docker start vllm-fn` does not stick):

- `~/yp-autostart/lane` absent or `v035` -> `./start-v035.sh --launch` (vLLM 0.35, active lane)
- `default` -> `./start.sh --launch` (image from `.env`, the old path)

The "human is mid-operation" pgrep guard matches start/start-fp8/start-v030/start-v035/start-tp1/stop.sh.
