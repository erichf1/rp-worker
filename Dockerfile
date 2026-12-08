# rp-worker — minimal RunPod ComfyUI worker image.
#
# The whole image is: the official worker-comfyui *base* image (no bundled
# models) + the three custom node packs the workflows need + a small
# entrypoint that auto-mounts a Hugging Face repo at container start.
#
# No models, workflows, prompts, wildcards or secrets are baked in.
# Models/workflows arrive at deploy time only via the RunPod Cached Model
# mount of a Hugging Face repo — the worker never downloads (see README).

# NOTE: do NOT float on `latest-base` — that tag is a stale snapshot
# (last updated 2026-03) whose ComfyUI predates core nodes the workflows
# use (e.g. SaveImageAdvanced, added in ComfyUI 0.24.1). Pin the newest
# published base instead and bump deliberately.
ARG BASE_IMAGE=runpod/worker-comfyui:5.10.0-base
FROM ${BASE_IMAGE}

# Custom node packs only:
#   comfyui-impact-pack      ImpactWildcardEncode, DetailerForEach, BboxDetectorSEGS
#   comfyui-impact-subpack   UltralyticsDetectorProvider
#   comfyui-dynamicprompts   DPRandomGenerator (A1111-style dynamic prompts;
#                            <lora:...> tags in the prompt are applied downstream)
#   comfyui-image-saver      ImageSaver (PNG/WebP save with A1111-style
#                            "parameters" metadata)
RUN comfy-node-install comfyui-impact-pack comfyui-impact-subpack comfyui-dynamicprompts comfyui-image-saver

# Patch ComfyUI-Image-Saver for server use: its Workflow Input Value node
# reads the submitted graph through the hidden PROMPT input, which the
# ComfyUI execution cache cannot see, so without an IS_CHANGED hook the
# first job's extracted values (seed, steps, prompts, ...) are cached and
# reused for every later job on the same worker. The patch adds IS_CHANGED
# returning NaN to that one class; see src/patch_image_saver.py. The build
# fails if the upstream code shape has moved.
COPY src/patch_image_saver.py /tmp/patch_image_saver.py
RUN /opt/venv/bin/python /tmp/patch_image_saver.py /comfyui/custom_nodes

# worker-comfyui 5.10 launches ComfyUI with /opt/venv, but comfy-cli installs
# node-pack dependencies into the workspace venv (/comfyui/.venv) only, so the
# packs fail to import at runtime (e.g. DPRandomGenerator needs the
# `dynamicprompts` pip package). Mirror the packs' requirements into /opt/venv
# — the same fix upstream applies to its own bundled nodes — and re-apply
# upstream's transformers/huggingface-hub pin afterwards.
RUN for r in /comfyui/custom_nodes/*/requirements.txt; do \
      [ -f "$r" ] && uv pip install -r "$r" || true; \
    done \
    && uv pip install "transformers>=4.50.3,<5" "huggingface-hub<1.0" \
    && /opt/venv/bin/python -c "import dynamicprompts, ultralytics, piexif; print('pack deps OK in /opt/venv')"

# HF auto-mount entrypoint: runs before ComfyUI starts, then execs /start.sh.
COPY src/entrypoint.sh /usr/local/bin/rp-worker-entrypoint
RUN chmod +x /usr/local/bin/rp-worker-entrypoint

ENTRYPOINT ["/usr/local/bin/rp-worker-entrypoint"]
CMD ["/start.sh"]

LABEL org.opencontainers.image.title="rp-worker" \
      org.opencontainers.image.description="Minimal RunPod ComfyUI worker: worker-comfyui base + Impact Pack/Subpack + DynamicPrompts + Image Saver, with Hugging Face repo auto-mount at start" \
      org.opencontainers.image.source="https://github.com/erichf1/rp-worker"
