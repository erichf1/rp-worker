# rp-worker

A minimal, public RunPod Serverless worker image for ComfyUI.

The image is deliberately thin — everything private or bulky arrives at
deploy time, never at build time:

```dockerfile
FROM runpod/worker-comfyui:5.10.0-base
RUN comfy-node-install comfyui-impact-pack comfyui-impact-subpack comfyui-dynamicprompts
```

- **Base:** official `runpod/worker-comfyui` `-base` image (clean ComfyUI,
  no bundled models). The workflows this is built for use recent ComfyUI core
  nodes, so the base version is pinned instead of floating.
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

1. Resolves credentials from the environment (see below).
2. Looks for a RunPod **Cached Model** snapshot of the repo:
   `…/huggingface-cache/hub/models--<org>--<repo>/snapshots/<hash>/`
   and takes the snapshot root as the repo root. Any cached snapshot that
   carries a `models/` or `workflows/` directory is accepted; when
   `HF_REPO` is known, its snapshot is preferred.
3. If nothing is cached but `HF_REPO` and a token are set, it downloads the
   repo snapshot with `huggingface_hub` (`snapshot_download`) into
   `/runpod-volume/hf-repo` (or `/hf-repo` when there is no volume) and uses
   that as the repo root.
4. Mounts what it found:
   - `models/` → generates `/comfyui/extra_model_paths.yaml` with an
     `hf_repo` section (`base_path` = repo root, including an
     `ultralytics: models/ultralytics/` key for detector models), keeping
     the base image's stock `/runpod-volume` section next to it.
   - `workflows/` → symlinks every `*.json` into
     `/comfyui/user/default/workflows/`, where ComfyUI lists user workflows.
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
| `HF_REPO` | for download fallback / snapshot preference | HF repo id, e.g. `org/repo`. Also accepts `HF_REPO_ID` or any `HF_REPO_*` name. |
| `HF_TOKEN` | for private repos | HF read token. Also accepts `HUGGING_FACE_HUB_TOKEN`, `HUGGINGFACE_TOKEN`, or **any `HF_TOKEN_*` suffixed name** (e.g. `HF_TOKEN_IL`) — handy when each endpoint uses its own RunPod Secret name. Pass the value via a RunPod Secret reference, never as a plain literal committed anywhere. |
| `HF_REPO_REVISION` | no | Pin a repo revision/branch for the download fallback. |
| `HF_MOUNT_ROOT` | no | Skip discovery and use this directory as the repo root. |
| `HF_DOWNLOAD_DIR` | no | Where the download fallback stores the snapshot. |
| `HF_AUTOMOUNT` | no | Set to `off` to disable auto-mount entirely. |

Because the image contains no repo or token, **one published image serves
any number of endpoints**: each endpoint sets its own Model (Cached Model
repo), its own `HF_REPO`, and its own token secret, and the entrypoint
wires that endpoint's repo up at start. One endpoint = one repo; models
that are used together must live together in that repo's `models/` tree.

## Deploying on RunPod Serverless

1. Create a Serverless endpoint with container image
   `ghcr.io/erichf1/rp-worker:latest`.
2. (Recommended) In the endpoint's model / Cached Model settings, select
   the HF repo that holds your `models/` + `workflows/` tree, with a
   read token for it.
3. Set the endpoint environment variables: `HF_REPO=<org>/<repo>` and
   `HF_TOKEN` as a RunPod Secret reference (any `HF_TOKEN_*` name works).
4. Leave the Container Start Command empty — the entrypoint handles the
   mount, then starts the worker.
5. Send jobs in the standard worker-comfyui format
   (`{"input": {"workflow": { …API-format graph… }}}`).

First cold start on a new endpoint/datacenter can take longer while the
Cached Model fills or the snapshot downloads.

## Building

Pushes to `main` (and `v*` tags) build and publish the image to GHCR via
`.github/workflows/build.yml`. To build locally:

```sh
docker build -t rp-worker .
```

## Notes

- `linux/amd64` only — that is what the upstream base image and RunPod
  GPU workers use.
- To change the base version, edit the `BASE_IMAGE` default in the
  `Dockerfile` (keep it a `-base` tag whose ComfyUI version matches the
  workflows you run).
