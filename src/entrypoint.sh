#!/usr/bin/env bash
# rp-worker entrypoint: auto-mount a Hugging Face repo before ComfyUI starts.
#
# What it does, in order:
#   1. Resolves the HF token / repo id from the environment. Any variable whose
#      name starts with HF_TOKEN (HF_TOKEN, HF_TOKEN_IL, ...) is accepted, so
#      each RunPod endpoint can use its own suffixed secret name. Same for
#      HF_REPO / HF_REPO_*.
#   2. Looks for an already-mounted HF Cached Model snapshot
#      (.../huggingface-cache/hub/models--<org>--<repo>/snapshots/<hash>/)
#      whose root contains a models/ and/or workflows/ directory.
#   3. If nothing is mounted but HF_REPO + a token are set, downloads the repo
#      snapshot with huggingface_hub into a local directory and uses that.
#   4. If a repo root was found:
#        - models/    -> generates $COMFYUI_DIR/extra_model_paths.yaml pointing
#                        ComfyUI at <root>/models/... (the stock /runpod-volume
#                        section of the base image is preserved alongside).
#        - workflows/ -> symlinks every *.json into ComfyUI's user workflows
#                        folder ($COMFYUI_DIR/user/default/workflows/).
#   5. execs the worker start command (/start.sh by default, or "$@" when the
#      container was given a different command).
#
# Nothing here is fatal: if no repo is found the worker simply starts as a
# plain worker-comfyui. Set HF_AUTOMOUNT=off to skip steps 1-4 entirely.
#
# Path overrides (mainly for testing): RP_COMFYUI_DIR, RP_START_CMD.

set -u
set -o pipefail

COMFYUI_DIR="${RP_COMFYUI_DIR:-/comfyui}"
START_CMD="${RP_START_CMD:-/start.sh}"

log() { echo "[rp-worker] $*"; }

if [ "${HF_AUTOMOUNT:-on}" = "off" ]; then
    log "HF_AUTOMOUNT=off - skipping HF auto-mount"
else
    # --- 1. resolve token / repo -------------------------------------------
    resolve_suffixed() {
        # $1 = primary name, $2 = prefix to scan for (e.g. HF_TOKEN)
        local primary="$1" prefix="$2" name value
        value="${!primary:-}"
        if [ -n "$value" ]; then
            printf '%s' "$value"
            return 0
        fi
        while IFS= read -r name; do
            case "$name" in
                "$primary"|"$prefix"|"${prefix}_"*)
                    value="${!name:-}"
                    if [ -n "$value" ]; then
                        printf '%s' "$value"
                        return 0
                    fi
                    ;;
            esac
        done <<EOF
$(printenv | cut -d= -f1 | sort)
EOF
        printf ''
    }

    HF_TOKEN_RESOLVED="${HF_TOKEN:-${HUGGING_FACE_HUB_TOKEN:-${HUGGINGFACE_TOKEN:-}}}"
    if [ -z "$HF_TOKEN_RESOLVED" ]; then
        HF_TOKEN_RESOLVED="$(resolve_suffixed HF_TOKEN HF_TOKEN)"
    fi
    if [ -n "$HF_TOKEN_RESOLVED" ]; then
        export HF_TOKEN="$HF_TOKEN_RESOLVED"
        export HUGGING_FACE_HUB_TOKEN="$HF_TOKEN_RESOLVED"
    fi

    HF_REPO_RESOLVED="${HF_REPO:-${HF_REPO_ID:-}}"
    if [ -z "$HF_REPO_RESOLVED" ]; then
        HF_REPO_RESOLVED="$(resolve_suffixed HF_REPO HF_REPO)"
    fi

    # --- 2. find a mounted Cached Model snapshot ---------------------------
    HF_ROOT=""

    cache_bases=(
        "/runpod-volume/huggingface-cache/hub"
        ${HF_HOME:+"$HF_HOME/hub"}
        ${HUGGINGFACE_HUB_CACHE:-}
        "$HOME/.cache/huggingface/hub"
        "/runpod-volume/hub"
    )

    is_repo_root() {
        [ -d "$1" ] && { [ -d "$1/models" ] || [ -d "$1/workflows" ]; }
    }

    if [ -n "${HF_MOUNT_ROOT:-}" ] && is_repo_root "$HF_MOUNT_ROOT"; then
        HF_ROOT="$HF_MOUNT_ROOT"
    fi

    # Prefer the snapshot that matches HF_REPO when it is known.
    if [ -z "$HF_ROOT" ] && [ -n "$HF_REPO_RESOLVED" ]; then
        cache_name="models--${HF_REPO_RESOLVED//\//--}"
        for base in "${cache_bases[@]}"; do
            [ -n "$base" ] || continue
            for snap in "$base/$cache_name/snapshots"/*/; do
                if is_repo_root "${snap%/}"; then
                    HF_ROOT="${snap%/}"
                    break 2
                fi
            done
        done
    fi

    # Otherwise take the first cached snapshot that carries models/workflows.
    if [ -z "$HF_ROOT" ]; then
        for base in "${cache_bases[@]}"; do
            [ -n "$base" ] || continue
            for snap in "$base"/models--*/snapshots/*/; do
                if is_repo_root "${snap%/}"; then
                    HF_ROOT="${snap%/}"
                    break 2
                fi
            done
        done
    fi

    # --- 3. download fallback ----------------------------------------------
    if [ -z "$HF_ROOT" ] && [ -n "$HF_REPO_RESOLVED" ]; then
        if [ -n "${HF_DOWNLOAD_DIR:-}" ]; then
            dest="$HF_DOWNLOAD_DIR"
        elif [ -d /runpod-volume ] && [ -w /runpod-volume ]; then
            dest="/runpod-volume/hf-repo"
        else
            dest="/hf-repo"
        fi
        if is_repo_root "$dest"; then
            HF_ROOT="$dest"
            log "reusing previously downloaded snapshot at $dest"
        else
            log "no cached mount found - downloading $HF_REPO_RESOLVED to $dest"
            mkdir -p "$dest" 2>/dev/null || dest="/tmp/hf-repo"
            mkdir -p "$dest"
            if HF_REPO_RESOLVED="$HF_REPO_RESOLVED" HF_DEST="$dest" \
               python3 - <<'PY' 2>&1 | sed 's/^/[rp-worker] hf: /'
import os, sys
try:
    from huggingface_hub import snapshot_download
except Exception as e:
    print(f"huggingface_hub unavailable: {e}")
    sys.exit(1)
kwargs = dict(
    repo_id=os.environ["HF_REPO_RESOLVED"],
    local_dir=os.environ["HF_DEST"],
    token=os.environ.get("HF_TOKEN") or None,
)
rev = os.environ.get("HF_REPO_REVISION") or os.environ.get("HF_REVISION")
if rev:
    kwargs["revision"] = rev
try:
    print(snapshot_download(**kwargs))
except Exception as e:
    print(f"snapshot_download failed: {e}")
    sys.exit(1)
PY
            then
                if is_repo_root "$dest"; then
                    HF_ROOT="$dest"
                else
                    log "download finished but $dest has no models/ or workflows/ - continuing without it"
                fi
            else
                log "HF download failed - continuing without models (check HF_REPO / token)"
            fi
        fi
    fi

    # --- 4. mount ------------------------------------------------------------
    if [ -n "$HF_ROOT" ]; then
        log "HF repo root: $HF_ROOT"

        if [ -d "$HF_ROOT/models" ]; then
            yaml="$COMFYUI_DIR/extra_model_paths.yaml"
            mkdir -p "$COMFYUI_DIR"
            {
                echo "# Generated by rp-worker entrypoint at container start - do not edit."
                echo "# HF repo root: $HF_ROOT"
                echo "runpod_worker_comfy:"
                echo "  base_path: /runpod-volume"
                echo "  checkpoints: models/checkpoints/"
                echo "  clip: models/clip/"
                echo "  clip_vision: models/clip_vision/"
                echo "  configs: models/configs/"
                echo "  controlnet: models/controlnet/"
                echo "  embeddings: models/embeddings/"
                echo "  loras: models/loras/"
                echo "  upscale_models: models/upscale_models/"
                echo "  vae: models/vae/"
                echo "  unet: models/unet/"
                echo ""
                echo "hf_repo:"
                echo "  base_path: $HF_ROOT"
                echo "  checkpoints: models/checkpoints/"
                echo "  clip: models/clip/"
                echo "  clip_vision: models/clip_vision/"
                echo "  configs: models/configs/"
                echo "  controlnet: models/controlnet/"
                echo "  diffusion_models: models/diffusion_models/"
                echo "  embeddings: models/embeddings/"
                echo "  loras: models/loras/"
                echo "  upscale_models: models/upscale_models/"
                echo "  vae: models/vae/"
                echo "  unet: models/unet/"
                echo "  ultralytics: models/ultralytics/"
            } > "$yaml"
            count="$(find "$HF_ROOT/models" -type f 2>/dev/null | wc -l | tr -d ' ')"
            log "models mounted via $yaml ($count files under models/)"
        fi

        if [ -d "$HF_ROOT/workflows" ]; then
            wf_dir="$COMFYUI_DIR/user/default/workflows"
            mkdir -p "$wf_dir"
            linked=0
            for f in "$HF_ROOT/workflows"/*.json; do
                [ -f "$f" ] || continue
                ln -sfn "$f" "$wf_dir/$(basename "$f")"
                linked=$((linked + 1))
            done
            log "workflows linked into $wf_dir ($linked files)"
        fi
    else
        log "no HF repo mount found (no Cached Model snapshot, no HF_REPO download) - starting plain"
    fi
fi

# --- 5. hand over to the worker ---------------------------------------------
if [ "$#" -gt 0 ]; then
    exec "$@"
fi
exec "$START_CMD"
