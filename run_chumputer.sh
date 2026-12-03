
#!/bin/bash

# Exit behavior is handled manually so we can provide useful error messages.
cd "$(dirname "$(readlink -f "$0")")" || exit 1

# ---- Settings ----
TAR_FILE="chumputer_bundle.tar"
IMAGE="chumputer:latest"
CONTAINER_NAME="chumputer"
HOST_PORT=5000
APP_PORT=5000
MODELS_DIR="$(pwd)/opt/chumputer"
MODELS_MOUNT="/opt/chumputer"
LOGS_DIR="$(pwd)/logs"
STAMP_FILE="$(pwd)/.loaded_stamp"
MAX_WAIT_SECONDS=420

# ---- Checks ----
if ! docker info >/dev/null 2>&1; then
    echo "Docker isn't running or your user doesn't have permission to access Docker."
    echo "Start Docker and try again."
    exit 1
fi

if [ ! -f "$TAR_FILE" ]; then
    echo "Can't find $TAR_FILE next to this script."
    exit 1
fi

if [ ! -d "$MODELS_DIR" ]; then
    echo "Can't find the opt/chumputer models folder next to this script."
    exit 1
fi

MISSING=0

for FILE in mask_weights.pth target_feats.pth weights.pth sam_vit_h_4b8939.pth; do
    if [ ! -f "$MODELS_DIR/Scalevision/crop_vision/$FILE" ]; then
        echo "Missing model file: opt/chumputer/Scalevision/crop_vision/$FILE"
        MISSING=1
    fi
done

if [ "$MISSING" -eq 1 ]; then
    exit 1
fi

# ---- Load the image only if it is new or has changed ----
TAR_STAMP="$(stat -c '%Y %s' "$TAR_FILE")"
SAVED_STAMP=""

if [ -f "$STAMP_FILE" ]; then
    SAVED_STAMP="$(cat "$STAMP_FILE")"
fi

NEED_LOAD=0

if ! docker image inspect "$IMAGE" >/dev/null 2>&1; then
    NEED_LOAD=1
fi

if [ "$SAVED_STAMP" != "$TAR_STAMP" ]; then
    NEED_LOAD=1
fi

if [ "$NEED_LOAD" -eq 1 ]; then
    echo "Loading image from $TAR_FILE - this can take several minutes the first time..."

    if ! docker load -i "$TAR_FILE"; then
        echo "Image load failed."
        exit 1
    fi

    echo "$TAR_STAMP" > "$STAMP_FILE"
fi

if ! docker image inspect "$IMAGE" >/dev/null 2>&1; then
    echo "Image $IMAGE was not found after loading."
    echo "Run 'docker images' to see what was loaded."
    exit 1
fi

# ---- GPU or CPU ----
GPU_FLAG=()

if command -v nvidia-smi >/dev/null 2>&1 && nvidia-smi >/dev/null 2>&1; then
    GPU_FLAG=(--gpus all)
    echo "NVIDIA GPU detected - starting with GPU support."
else
    echo "No NVIDIA GPU detected - starting in CPU mode. Processing will be slow."
fi

mkdir -p "$LOGS_DIR"

# ---- Start the container (retry on CPU if the GPU start fails) ----
start_container() {
    docker rm -f "$CONTAINER_NAME" >/dev/null 2>&1 || true

    docker run -d \
        --name "$CONTAINER_NAME" \
        "${GPU_FLAG[@]}" \
        -p "127.0.0.1:${HOST_PORT}:${APP_PORT}" \
        -v "$MODELS_DIR:$MODELS_MOUNT" \
        -v "$LOGS_DIR:/app/chumputer_logs" \
        "$IMAGE" >/dev/null
}

if ! start_container; then
    if [ "${#GPU_FLAG[@]}" -gt 0 ]; then
        echo "GPU start failed - retrying in CPU mode..."
        GPU_FLAG=()

        if ! start_container; then
            echo "Container failed to start. Is port $HOST_PORT already in use?"
            exit 1
        fi
    else
        echo "Container failed to start. Is port $HOST_PORT already in use?"
        exit 1
    fi
fi

# ---- Wait until the app answers ----
echo "Waiting for Chumputer to finish loading models. The first start can take a few minutes..."

if ! command -v curl >/dev/null 2>&1; then
    echo "curl was not found, so waiting 90 seconds instead of checking."
    sleep 90
else
    WAITED=0

    while true; do
        if curl -s -o /dev/null "http://127.0.0.1:${HOST_PORT}/upload_approve"; then
            break
        fi

        if [ -z "$(docker ps -q -f "name=^/${CONTAINER_NAME}$" -f status=running)" ]; then
            docker logs "$CONTAINER_NAME" > "$LOGS_DIR/container_startup.log" 2>&1

            echo
            echo "The container stopped unexpectedly."
            echo "Its log was saved to logs/container_startup.log"
            echo "Last lines:"
            docker logs --tail 20 "$CONTAINER_NAME"
            exit 1
        fi

        if [ "$WAITED" -ge "$MAX_WAIT_SECONDS" ]; then
            docker logs "$CONTAINER_NAME" > "$LOGS_DIR/container_startup.log" 2>&1

            echo
            echo "Timed out waiting for the app."
            echo "Its log was saved to logs/container_startup.log"
            exit 1
        fi

        sleep 3
        WAITED=$((WAITED + 3))
    done
fi

# ---- Check model loading ----
if docker logs "$CONTAINER_NAME" 2>&1 | grep -Fq "Failed to load models"; then
    docker logs "$CONTAINER_NAME" > "$LOGS_DIR/container_startup.log" 2>&1

    echo
    echo "WARNING: The app started but the models failed to load."
    echo "Details were saved to logs/container_startup.log"
    exit 1
fi

# ---- Ready ----
echo
echo "Chumputer is ready at http://localhost:${HOST_PORT}"
echo "To stop it: docker stop $CONTAINER_NAME"

if command -v xdg-open >/dev/null 2>&1; then
    xdg-open "http://localhost:${HOST_PORT}" >/dev/null 2>&1 &
fi

exit 0
