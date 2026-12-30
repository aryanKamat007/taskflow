
#!/usr/bin/env bash
set -Eeuo pipefail

# Usage: deploy.sh <package-directory> <commit-sha>

PACKAGE_DIR="${1:?Package directory is required}"
COMMIT_SHA="${2:?Commit SHA is required}"

if [[ ! "$COMMIT_SHA" =~ ^[a-fA-F0-9]{40}$ ]]; then
    echo "ERROR: Invalid Commit SHA"
    exit 1
fi

AWS_REGION="ap-south-1"
AWS_ACCOUNT_ID="265980493815"
ECR_REPOSITORY="taskflow-backend"
ECR_REGISTRY="${AWS_ACCOUNT_ID}.dkr.ecr.${AWS_REGION}.amazonaws.com"
IMAGE="${ECR_REGISTRY}/${ECR_REPOSITORY}:${COMMIT_SHA}"

ENV_FILE="/etc/taskflow/taskflow.env"
CONTAINER="taskflow-backend"
CANDIDATE="taskflow-backend-candidate"
PREVIOUS="taskflow-backend-previous"

echo "Starting TaskFlow deployment: ${COMMIT_SHA}"

# Validate prerequisites.
if [[ ! -f "$ENV_FILE" ]]; then
    echo "ERROR: Environment file not found."
    exit 1
fi

if ! command -v docker >/dev/null || \
   ! command -v aws >/dev/null || \
   ! command -v curl >/dev/null; then
    echo "ERROR: Docker, AWS CLI or curl is missing."
    exit 1
fi

# Authenticate with ECR using the EC2 instance role.
echo "Authenticating with ECR..."

aws ecr get-login-password --region "$AWS_REGION" |
    docker login --username AWS --password-stdin "$ECR_REGISTRY"

# Pull the new image.
echo "Pulling image: $IMAGE"
docker pull "$IMAGE"

# Remove leftover candidate from an interrupted deployment.
docker rm -f "$CANDIDATE" >/dev/null 2>&1 || true

# Start candidate on port 5001.
echo "Starting candidate container..."

docker run -d \
    --name "$CANDIDATE" \
    --restart no \
    --env-file "$ENV_FILE" \
    -p 127.0.0.1:5001:5000 \
    "$IMAGE"

# Wait for candidate health.
HEALTHY=false

for attempt in $(seq 1 30); do
    if curl --fail --silent \
        http://127.0.0.1:5001/api/v1/health >/dev/null; then
        HEALTHY=true
        break
    fi

    echo "Waiting for candidate ($attempt/30)..."
    sleep 5
done

if [[ "$HEALTHY" != "true" ]]; then
    echo "ERROR: Candidate health check failed."
    docker logs --tail 50 "$CANDIDATE" || true
    docker rm -f "$CANDIDATE" || true
    exit 1
fi

echo "Candidate passed health check."

# Remove validated candidate.
docker rm -f "$CANDIDATE"

# Recover previous production container if an earlier deployment
# was interrupted after the old container was renamed.
if ! docker container inspect "$CONTAINER" >/dev/null 2>&1; then
    if docker container inspect "$PREVIOUS" >/dev/null 2>&1; then
        echo "Recovering previous production container..."
        docker rename "$PREVIOUS" "$CONTAINER"
        docker start "$CONTAINER"
    else
        echo "ERROR: No existing production container available."
        exit 1
    fi
fi

# Verify current production before replacing it.
if ! docker container inspect "$CONTAINER" \
    --format '{{.State.Running}}' | grep -q true; then
    echo "ERROR: Existing production container is not running."
    exit 1
fi

if ! curl --fail --silent \
    http://127.0.0.1:5000/api/v1/health >/dev/null; then
    echo "ERROR: Existing production container is unhealthy."
    exit 1
fi

# Preserve current production container for rollback.
docker rm -f "$PREVIOUS" >/dev/null 2>&1 || true

echo "Preserving current production container..."
docker stop "$CONTAINER"
docker rename "$CONTAINER" "$PREVIOUS"

# Start new production container on port 5000.
echo "Starting new production container..."

if ! docker run -d \
    --name "$CONTAINER" \
    --restart unless-stopped \
    --env-file "$ENV_FILE" \
    -p 127.0.0.1:5000:5000 \
    "$IMAGE"; then

    echo "ERROR: New container failed to start."

    if docker container inspect "$PREVIOUS" >/dev/null 2>&1; then
        docker rename "$PREVIOUS" "$CONTAINER"
        docker start "$CONTAINER"
    fi

    exit 1
fi

# Verify production health.
HEALTHY=false

for attempt in $(seq 1 30); do
    if curl --fail --silent \
        http://127.0.0.1:5000/api/v1/health >/dev/null; then
        HEALTHY=true
        break
    fi

    echo "Waiting for production backend ($attempt/30)..."
    sleep 5
done

if [[ "$HEALTHY" != "true" ]]; then
    echo "ERROR: Production health check failed."
    docker logs --tail 50 "$CONTAINER" || true

    docker rm -f "$CONTAINER" || true

    if docker container inspect "$PREVIOUS" >/dev/null 2>&1; then
        echo "Rolling back to previous container..."
        docker rename "$PREVIOUS" "$CONTAINER"
        docker start "$CONTAINER"
    fi

    exit 1
fi

# New deployment is healthy. Remove old backup.
docker rm -f "$PREVIOUS" >/dev/null 2>&1 || true

echo "======================================"
echo "TaskFlow deployment successful!"
echo "Commit: $COMMIT_SHA"
echo "Image: $IMAGE"
echo "======================================"
