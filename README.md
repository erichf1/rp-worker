# rp-worker

A minimal, public RunPod Serverless worker image for ComfyUI.

The image is deliberately thin — everything private or bulky arrives at
deploy time, never at build time:

```dockerfile
FROM runpod/worker-comfyui:5.10.0-base
RUN comfy-node-install comfyui-impact-pack comfyui-impact-subpack comfyui-dynamicprompts
```

- **Base:** official `runpod/worker-comfyui` `5.10.0-base` image (clean
  ComfyUI, no bundled models) — always the latest base, no version pin.
- **Custom nodes (the only addition):**
  - `comfyui-impact-pack` — `ImpactWildcardEncode`, `DetailerForEach`, `BboxDetectorSEGS`
  - `comfyui-impact-subpack` — `UltralyticsDetectorProvider`
  - `comfyui-dynamicprompts` — `DPRandomGenerator` (A1111-style dynamic
    prompts; `<lora:...>` tags in the prompt text are parsed and applied
    downstream by Impact Pack)
- **Not in the image:** models, workflow JSON, prompts, wildcard files,
  tokens, or any other settings. A CI guard fails the build if a model
  weight file (`*.safetensors`, `*.ckpt`, `*.pt`, …) is ever committed.

Published image: `ghcr.io/erichf1/rp-worker:latest`
(also tagged with the short commit SHA on every build).

## HF auto-mount: no start-command glue needed

The image ships a small entrypoint (`src/entrypoint.sh`) that runs
**before** ComfyUI starts and wires up a Hugging Face repo automatically.
You do **not** need a Container Start Command with glob/symlink plumbing —
just deploy the image and set environment variables / secrets.

At start, the entrypoint:

1. Resolves optional reference hints from the environment (see below).
   **No setting is required for the default behaviour.**
2. Finds the RunPod **Cached Model** snapshot mounted for the endpoint:
   `…/huggingface-cache/hub/models--<org>--<repo>/snapshots/<hash>/`.
   An endpoint carries exactly one cached repo, so a plain wildcard
   search is the default and is enough — the first snapshot root carrying
   a `models/` or `workflows/` directory wins. `HF_ORG`, when present, is
   tried first as a narrower pattern, but a miss or wrong value always
   falls back to the default wildcard; a hint can never prevent mounting.
   Models come from the Cached Model **only**: there is deliberately no
   download fallback, because downloading inside the worker would burn
   paid GPU run time before ComfyUI can even start.
3. Mounts what it found:
   - `models/` → generates `/comfyui/extra_model_paths.yaml` with an
     `hf_repo` section (`base_path` = repo root, including an
     `ultralytics: models/ultralytics/` key for detector models), keeping
     the base image's stock `/runpod-volume` section next to it.
   - `workflows/` → symlinks every `*.json` into
     `/comfyui/user/default/workflows/`, where ComfyUI lists user workflows.
   - The `checkpoints` / `loras` / `embeddings` categories are routed
     through a writable symlink farm (`/comfyui/.hf-hash-farm`) that carries
     a `<model>.sha256` sidecar per model, recovered for free from the HF
     cache blob names (a snapshot file's symlink target is
     `../../blobs/<sha256>`). Metadata-writing save nodes such as
     ComfyUI-Image-Saver look for that sidecar next to the resolved model
     path; without it they re-hash the whole multi-GB file on **every**
     save, and the read-only snapshot can never persist the sidecar they
     try to write — the farm removes that per-save cost entirely.
5. `exec`s the normal worker start (`/start.sh`).

If no repo is found, the worker simply starts as a plain worker-comfyui —
auto-mount failures are logged with an `[rp-worker]` prefix and are never
fatal.

### Expected repo layout

The HF repo root is expected to mirror ComfyUI's own structure:

```
<repo root>/
├── models/
│   ├── checkpoints/…
│   ├── loras/…
│   ├── vae/…
│   ├── clip/…
│   ├── upscale_models/…
│   └── ultralytics/bbox/…
└── workflows/
    └── *.json
```

### Environment variables (set per endpoint)

| Variable | Required | Meaning |
|---|---|---|
| `HF_ORG` | no | Reference only. HF org/user name that owns the cached repo; its narrower pattern (`models--<org>--*/…`) is tried first, with automatic fallback to the default wildcard search. Any `HF_ORG_*` suffixed name (e.g. `HF_ORG_IL`) works too. The default wildcard mount works with this unset. |
| `HF_TOKEN` | for private repos | HF read token. Also accepts `HUGGING_FACE_HUB_TOKEN`, `HUGGINGFACE_TOKEN`, or **any `HF_TOKEN_*` suffixed name** (e.g. `HF_TOKEN_IL`) — handy when each endpoint uses its own RunPod Secret name. Pass the value via a RunPod Secret reference, never as a plain literal committed anywhere. |
| `HF_MOUNT_ROOT` | no | Skip discovery and use this directory as the repo root. |
| `HF_AUTOMOUNT` | no | Set to `off` to disable auto-mount entirely. |

Because the image contains no repo or token, **one published image serves
any number of endpoints**: each endpoint sets its own Model (Cached Model
repo) and its own token secret, and the entrypoint wires that endpoint's
cached repo up at start. One endpoint = one repo; models that are used
together must live together in that repo's `models/` tree.

## Deploying on RunPod Serverless

1. Create a Serverless endpoint with container image
   `ghcr.io/erichf1/rp-worker:latest`.
2. In the endpoint's model / Cached Model settings, select the HF repo
   that holds your `models/` + `workflows/` tree, with a read token for
   it. This is the only way models arrive — the worker never downloads.
3. Set the endpoint environment variables: `HF_TOKEN` as a RunPod Secret
   reference (any `HF_TOKEN_*` name works), and optionally `HF_ORG` /
   `HF_ORG_*` to narrow the snapshot search to your org.
4. Leave the Container Start Command empty — the entrypoint handles the
   mount, then starts the worker.
5. Send jobs in the standard worker-comfyui format
   (`{"input": {"workflow": { …API-format graph… }}}`).

First cold start on a new endpoint/datacenter can take longer while the
Cached Model fills.

## Building

Pushes to `main` (and `v*` tags) build and publish the image to GHCR via
`.github/workflows/build.yml`. To build locally:

```sh
docker build -t rp-worker .
```

## Notes

- `linux/amd64` only — that is what the upstream base image and RunPod
  GPU workers use.
- The base is pinned to `5.10.0-base`, the newest published base: the
  floating `latest-base` tag is a stale 2026-03 snapshot whose ComfyUI
  predates core nodes the workflows need (`SaveImageAdvanced`, ComfyUI
  0.24.1+). Bump the pin deliberately when a newer base is published.


