#!/usr/bin/env bash
# rp-worker entrypoint: auto-mount the endpoint's Cached Model at start.
#
# What it does, in order:
#   1. Resolves optional reference hints from the environment. Any variable
#      whose name starts with HF_TOKEN (HF_TOKEN, HF_TOKEN_IL, ...) is
#      accepted as the HF token, and any HF_ORG / HF_ORG_* variable as the
#      HF org name, so each RunPod endpoint can use its own suffixed secret
#      names. These are hints only - nothing below requires them.
#   2. Finds the RunPod Cached Model snapshot mounted for this endpoint:
#        .../huggingface-cache/hub/models--<org>--<repo>/snapshots/<hash>/
#      By default this is a plain wildcard search (an endpoint carries
#      exactly one cached repo, so that is enough) and needs no settings
#      at all. When HF_ORG is set, its narrower pattern
#      models--<org>--*/snapshots/*/ is tried first, but a miss always
#      falls back to the default wildcard. The first snapshot root
#      containing a models/ and/or workflows/ directory wins.
#   3. Mounts what it found:
#        - models/    -> generates $COMFYUI_DIR/extra_model_paths.yaml pointing
#                        ComfyUI at <root>/models/... (the stock /runpod-volume
#                        section of the base image is preserved alongside).
#                        The checkpoints/loras/embeddings categories are routed
#                        through a writable symlink farm ($COMFYUI_DIR/.hf-hash-farm)
#                        carrying "<model>.sha256" sidecars recovered from the HF
#                        cache blob names, so metadata-writing save nodes read the
#                        hash instead of re-hashing multi-GB files on every save.
#        - workflows/ -> symlinks every *.json into ComfyUI's user workflows
#                        folder ($COMFYUI_DIR/user/default/workflows/).
#   4. execs the worker start command (/start.sh by default, or "$@" when the
#      container was given a different command).
#
# Models come from the RunPod Cached Model ONLY. Downloading a repo inside
# the worker would burn paid GPU run time, so the snapshot-download fallback
# below is kept commented out on purpose.
#
# Nothing here is fatal: if no cached repo is found the worker simply starts
# as a plain worker-comfyui. Set HF_AUTOMOUNT=off to skip steps 1-3 entirely.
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
    # --- 1. resolve token / org hints ---------------------------------------
    resolve_suffixed() {
        # $1 = primary name (also the scan prefix), e.g. HF_TOKEN
        local primary="$1" name value
        value="${!primary:-}"
        if [ -n "$value" ]; then
            printf '%s' "$value"
            return 0
        fi
        while IFS= read -r name; do
            case "$name" in
                "${primary}_"*)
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
        HF_TOKEN_RESOLVED="$(resolve_suffixed HF_TOKEN)"
    fi
    if [ -n "$HF_TOKEN_RESOLVED" ]; then
        export HF_TOKEN="$HF_TOKEN_RESOLVED"
        export HUGGING_FACE_HUB_TOKEN="$HF_TOKEN_RESOLVED"
    fi

    HF_ORG_RESOLVED="$(resolve_suffixed HF_ORG)"

    # --- 2. find the Cached Model snapshot ----------------------------------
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

    # Default behaviour needs NO configuration at all: one endpoint = one
    # cached repo, so a plain wildcard finds it. HF_ORG / HF_TOKEN are
    # reference-only hints - when HF_ORG is set its narrower pattern is
    # tried first, but a miss (or a wrong value) always falls back to the
    # default wildcard search. A hint can never prevent mounting.
    if [ -z "$HF_ROOT" ]; then
        patterns=()
        if [ -n "$HF_ORG_RESOLVED" ]; then
            patterns+=("models--${HF_ORG_RESOLVED}--*")
        fi
        patterns+=("models--*")
        for pattern in "${patterns[@]}"; do
            for base in "${cache_bases[@]}"; do
                [ -n "$base" ] || continue
                # shellcheck disable=SC2086
                for snap in "$base"/$pattern/snapshots/*/; do
                    if is_repo_root "${snap%/}"; then
                        HF_ROOT="${snap%/}"
                        break 3
                    fi
                done
            done
        done
    fi

    # --- 3. snapshot download fallback: DISABLED on purpose ------------------
    # Downloading the repo inside the worker would spend paid GPU run time on
    # network I/O before ComfyUI can even start. Models must arrive through
    # the RunPod Cached Model mount above. Kept here, commented out, only as
    # a record of the rejected alternative:
    #
    # if [ -z "$HF_ROOT" ] && [ -n "$HF_REPO_RESOLVED" ]; then
    #     dest="${HF_DOWNLOAD_DIR:-/runpod-volume/hf-repo}"
    #     python3 -c 'from huggingface_hub import snapshot_download; \
    #         snapshot_download(repo_id=..., local_dir=..., token=...)'
    #     HF_ROOT="$dest"
    # fi

    # --- 4. mount -------------------------------------------------------------
    if [ -n "$HF_ROOT" ]; then
        log "HF repo root (cached model): $HF_ROOT"

        if [ -d "$HF_ROOT/models" ]; then
            yaml="$COMFYUI_DIR/extra_model_paths.yaml"
            mkdir -p "$COMFYUI_DIR"

            # Hash farm for the categories whose files get SHA256-hashed by
            # metadata-writing save nodes (ComfyUI-Image-Saver): such a node
            # looks for a "<model>.sha256" sidecar next to the resolved model
            # path and otherwise re-hashes the whole multi-GB file on EVERY
            # save. The Cached Model snapshot is read-only, so the sidecar
            # can never persist there. Instead, mirror those categories into
            # a writable farm of symlinks and recover each file's hash for
            # free: in the HF cache layout a snapshot file is a symlink to
            # ../../blobs/<sha256>, so the blob name IS the hash.
            farm_root="$COMFYUI_DIR/.hf-hash-farm"
            farmed=""
            farm_files=0
            farm_hashes=0
            for cat in checkpoints loras embeddings; do
                src_dir="$HF_ROOT/models/$cat"
                [ -d "$src_dir" ] || continue
                while IFS= read -r -d '' f; do
                    rel="${f#"$src_dir"/}"
                    dest="$farm_root/$cat/$rel"
                    mkdir -p "$(dirname "$dest")"
                    ln -sfn "$f" "$dest"
                    farm_files=$((farm_files + 1))
                    blob="$(basename "$(readlink -f "$f" 2>/dev/null)" 2>/dev/null)"
                    if [[ "$blob" =~ ^[0-9a-f]{64}$ ]]; then
                        printf '%s\n' "$blob" > "${dest%.safetensors}.sha256"
                        farm_hashes=$((farm_hashes + 1))
                    fi
                done < <(find "$src_dir" \( -type f -o -type l \) -name '*.safetensors' -print0 2>/dev/null)
                farmed="$farmed $cat"
            done
            if [ -n "$farmed" ]; then
                log "hash farm: $farm_files model links, $farm_hashes sha256 sidecars (categories:$farmed)"
            fi
            farm_path() {
                case " $farmed " in
                    *" $1 "*) printf '%s' "$farm_root/$1" ;;
                    *) printf 'models/%s/' "$1" ;;
                esac
            }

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
                echo "  checkpoints: $(farm_path checkpoints)"
                echo "  clip: models/clip/"
                echo "  clip_vision: models/clip_vision/"
                echo "  configs: models/configs/"
                echo "  controlnet: models/controlnet/"
                echo "  diffusion_models: models/diffusion_models/"
                echo "  embeddings: $(farm_path embeddings)"
                echo "  loras: $(farm_path loras)"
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
        log "no cached HF repo found - starting plain (deploy with a Cached Model to mount models/workflows)"
    fi
fi

# --- 5. hand over to the worker ---------------------------------------------
if [ "$#" -gt 0 ]; then
    exec "$@"
fi
exec "$START_CMD"
