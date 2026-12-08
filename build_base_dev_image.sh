#!/usr/bin/env bash

set -euo pipefail
set -x

usage() {
  cat <<EOF
Usage: $0 [OPTION]... [DOCKER_FILE]

Description:
  This script builds a Docker image from a specified Dockerfile. It creates and runs a container from this image.

Options:
  -h, --help    Show this help message and exit
  --no-cache    Force rebuild from base image.
  --no-sshd     Do not start sshd in the container.
  --build-arg   Docker build arguments to pass to the build command. Key=Value pairs.
  --ca-cert     CA certificate to trust during the Docker build.
  --rex         Install the rex server in the container (mounted from the host
                binary; override with REX_BIN) and run it. Implies sshd, so
                --no-sshd is ignored.

Example:
  $0 ./Dockerfile
EOF
  1>&2;
  exit 1
}

no_cache=""
PORT=50000
DOCKER_BUILD_ARGS=""
CA_CERT=""
REX=0
while (( $# )); do
  case "$1" in
    -h|--help)
        usage ;;
    -p|--port)
        PORT=$2;
        shift
        shift ;;
    --build-arg)
        DOCKER_BUILD_ARGS="${DOCKER_BUILD_ARGS} --build-arg $2 "
        shift
        shift ;;
    --ca-cert)
        if [ -z "${2:-}" ]; then
          echo "ERROR: --ca-cert requires a certificate path" >&2
          usage
        fi
        CA_CERT=$2
        shift
        shift ;;
    --no-cache)
        no_cache="--no-cache"; shift ;;
    --no-sshd)
        NO_SSHD=1; shift ;;
    --rex)
        REX=1; shift ;;
    --)         # explicit end of flags: ./script -- --no-cache file.txt
        shift; break ;;
    -*)         # any other -something
        echo "ERROR: unknown option '$1'" >&2
        usage; ;;
    *)          # first non-flag -> positional arg(s)
        break ;;
  esac
done

if (( $# != 1 )); then
  echo "ERROR: exactly one positional argument expected" >&2
  usage
fi

echo "Using Port: $PORT"


# STEP 1 Build base image
DOCKER_FILE=$1
SCRIPT_DIR=$( cd -- "$( dirname -- "${BASH_SOURCE[0]}" )" &> /dev/null && pwd )
DOCKER_VERSION=$(docker --version | grep -P -o  "Docker version \d+.\d+.\d+" | grep -P -o  -h  "\d+\.\d+\.\d+")
DOCKER_MAJOR_VERSION=$(echo ${DOCKER_VERSION} | cut -d'.' -f1)
BASE_IMAGE=base:${USER}_$(date +"%y-%m-%d")
DEV_IMAGE_NAME=${DEV_IMAGE_NAME:=$(basename "$DOCKER_FILE" | cut -d. -f1 | awk '{print tolower($0)}')}
CONTAINER_NAME=${CONTAINER_NAME:="${USER}_dev_container"}

# Make an optional build CA available as a BuildKit secret.
DOCKER_BUILD_SECRETS=()
if [ -n "$CA_CERT" ]; then
    if [ ! -f "$CA_CERT" ] || [ ! -r "$CA_CERT" ]; then
        echo "ERROR: CA certificate is not a readable file: $CA_CERT" >&2
        exit 1
    fi
    DOCKER_BUILD_SECRETS+=(--secret "id=build_ca,src=$CA_CERT")

    # Inject the CA into each build stage without modifying the caller's
    # Dockerfile or copying the certificate into the build context.
    EFFECTIVE_DOCKER_FILE=$(mktemp --suffix=.dockerfile)
    trap 'rm -f "$EFFECTIVE_DOCKER_FILE"' EXIT
    awk '
      { print }
      toupper($1) == "FROM" {
        print "RUN --mount=type=secret,id=build_ca,required=true \\"
        print "    if ! command -v update-ca-certificates >/dev/null && ! command -v update-ca-trust >/dev/null; then \\"
        print "      if command -v apt-get >/dev/null; then \\"
        print "        apt-get update && apt-get install -y --no-install-recommends ca-certificates; \\"
        print "      elif command -v dnf >/dev/null; then \\"
        print "        dnf install -y ca-certificates; \\"
        print "      elif command -v yum >/dev/null; then \\"
        print "        yum install -y ca-certificates; \\"
        print "      fi; \\"
        print "    fi && \\"
        print "    if command -v update-ca-certificates >/dev/null; then \\"
        print "      mkdir -p /usr/local/share/ca-certificates && \\"
        print "      cp /run/secrets/build_ca /usr/local/share/ca-certificates/build-ca.crt && update-ca-certificates; \\"
        print "    elif command -v update-ca-trust >/dev/null; then \\"
        print "      mkdir -p /etc/pki/ca-trust/source/anchors && \\"
        print "      cp /run/secrets/build_ca /etc/pki/ca-trust/source/anchors/build-ca.crt && update-ca-trust; \\"
        print "    else echo \"No supported CA trust tool found\" >&2; exit 1; fi"
      }
    ' "$DOCKER_FILE" > "$EFFECTIVE_DOCKER_FILE"
else
    EFFECTIVE_DOCKER_FILE=$DOCKER_FILE
fi

if [ ${DOCKER_MAJOR_VERSION} -gt 20 ];then
    docker buildx build "${DOCKER_BUILD_SECRETS[@]}" ${no_cache} ${DOCKER_BUILD_ARGS} -t ${BASE_IMAGE} -f ${EFFECTIVE_DOCKER_FILE} ${SCRIPT_DIR}
else
    export DOCKER_BUILDKIT=1
    docker build "${DOCKER_BUILD_SECRETS[@]}" ${no_cache} ${DOCKER_BUILD_ARGS} -t ${BASE_IMAGE} -f ${EFFECTIVE_DOCKER_FILE} ${SCRIPT_DIR}
fi

# STEP 2 Build dev image
# Create the actual dev image with the host user mirrored in the docker image
echo "Creating the image: $DEV_IMAGE_NAME"
USERID=$(id -u)
RENDER_GROUP_ID=$(getent group render | cut -d: -f3)
VIDEO_GROUP_ID=$(getent group video | cut -d: -f3)
DOCKER_BUILDKIT=1 docker build -t $DEV_IMAGE_NAME - << EOF
# syntax=docker/dockerfile:1
FROM ${BASE_IMAGE}
RUN <<EOT
    # Check if this is a Debian based image
    if [ -f /etc/debian_version ]; then
      apt-get update
      apt-get install -y sudo fish ripgrep less openssh-server locales
      # Generate en_US.UTF-8 so LC_ALL/LANG forwarded from the host resolve.
      sed -i 's/^# *en_US.UTF-8 UTF-8/en_US.UTF-8 UTF-8/' /etc/locale.gen
      grep -q '^en_US.UTF-8 UTF-8' /etc/locale.gen || echo 'en_US.UTF-8 UTF-8' >> /etc/locale.gen
      locale-gen en_US.UTF-8
    else
      # Assume it is a RPM based distro
      dnf install -y sudo fish ripgrep less util-linux-user openssh-server glibc-langpack-en
      # Replace sudo PAM config with a minimal permissive one.
      # The default AlmaLinux PAM stack fails in containers due to missing
      # services (SSSD, systemd, etc.), blocking sudo even with NOPASSWD.
      printf '#%%PAM-1.0\nauth sufficient pam_permit.so\naccount sufficient pam_permit.so\nsession sufficient pam_permit.so\n' > /etc/pam.d/sudo
    fi
EOT
RUN userdel -r ubuntu || true
RUN useradd -ms /bin/bash $USER -u $USERID
ARG DEBIAN_FRONTEND=noninteractive
RUN mkdir -p /home/$USER && \
    echo "$USER ALL=(ALL) NOPASSWD: ALL" > /etc/sudoers.d/$USER && \
    chmod 0440 /etc/sudoers.d/$USER && \
    chown $USER:$USER -R /home/$USER
# Delete group if it exists
RUN groupdel render || exit 0
RUN groupdel video || exit 0
RUN groupadd -f -g ${RENDER_GROUP_ID} render
RUN groupadd -f -g ${VIDEO_GROUP_ID} video

RUN usermod -a -G render $USER
RUN usermod -a -G video $USER

RUN <<EOT
echo "Port ${PORT}" >> /etc/ssh/sshd_config
echo "LogLevel DEBUG3" >> /etc/ssh/sshd_config
echo "PasswordAuthentication no" >> /etc/ssh/sshd_config
echo "PermitRootLogin no" >> /etc/ssh/sshd_config
echo "PubkeyAuthentication yes" >> /etc/ssh/sshd_config
mkdir -p /run/sshd
EOT

USER $USER
RUN sudo chsh -s \$(which fish)
ENV HOME /home/$USER
WORKDIR /home/$USER
ENV PS1 '\[\e]0;\u@\h: \w\a\]${debian_chroot:+($debian_chroot)}\[\033[01;32m\]\u@\h\[\033[00m\]:\[\033[01;34m\]\w\[\033[00m\]\$ '
EOF

# Step 3 Create and launch container
echo "Stopping old $CONTAINER_NAME"
docker ps -q --filter name=$CONTAINER_NAME | xargs -I {} docker stop {}
docker ps -aq --filter name=$CONTAINER_NAME | xargs -I {} docker rm {}

ADDITIONAL_MOUNTS=${ADDITIONAL_MOUNTS:-""}

ARGS="--cap-add=SYS_PTRACE \
           --ipc=host \
           --privileged=true \
           --shm-size=128GB \
           --network=host \
           -v $HOME:/home/$USER ${ADDITIONAL_MOUNTS}\
           --user root \
           --name $CONTAINER_NAME \
           -d"
if [ -d /workdir ]; then
  ARGS="${ARGS} -v /workdir:/home/$USER/workdir "
fi

if [ -d /nix/store ]; then
  ARGS="${ARGS} -v /nix/store:/nix/store "
fi

if [[ -v NVIDIA_ENV ]]; then
  # Use CDI to expose the GPU. The legacy "--runtime=nvidia --gpus all" needs
  # the nvidia runtime registered in the docker daemon, which NixOS
  # (hardware.nvidia-container-toolkit.enable) does not do; it generates CDI
  # specs instead (/run/cdi/nvidia-container-toolkit.json).
  ARGS="${ARGS} --device nvidia.com/gpu=all"
else
  ARGS="${ARGS} \
           --security-opt seccomp=unconfined \
           --group-add render \
           --group-add video"

  # WSL exposes AMD GPUs through DXCore rather than the native Linux device
  # nodes alone. These arguments supplement (rather than replace) the native
  # Linux GPU arguments below, as required by librocdxg.
  if grep -qi microsoft /proc/sys/kernel/osrelease; then
    ARGS="${ARGS} \
           --device=/dev/dxg \
           -v /usr/lib/wsl/lib/libdxcore.so:/usr/lib/libdxcore.so \
           -v /opt/rocm/lib/librocdxg.so:/usr/lib/librocdxg.so \
           -v /opt/rocm/share/rocdxg/dids.conf:/usr/share/rocdxg/dids.conf \
           -e HSA_ENABLE_DXG_DETECTION=1"
  fi

  if [ -e /dev/kfd ]; then
    ARGS="${ARGS} --device=/dev/kfd"
  fi
  if [ -e /dev/dri ]; then
    ARGS="${ARGS} --device=/dev/dri"
  fi
fi


if (( REX )); then
  # rex needs sshd, so it overrides --no-sshd.
  unset NO_SSHD
  REX_BIN=${REX_BIN:-$(command -v rex || true)}
  if [ -z "$REX_BIN" ] || [ ! -x "$REX_BIN" ]; then
    echo "ERROR: --rex requires a rex binary on PATH or REX_BIN set" >&2
    exit 1
  fi
  REX_BIN=$(readlink -f "$REX_BIN")
  ARGS="${ARGS} -v ${REX_BIN}:/usr/local/bin/rex:ro"
fi

SSH_DIR="$HOME/.ssh"
AUTH_KEYS="$SSH_DIR/authorized_keys"
chmod 700 $SSH_DIR
chmod 600 $AUTH_KEYS
for key in id_rsa.pub id_ed25519.pub id_ecdsa.pub; do
    key_path="$SSH_DIR/$key"
    [ -f "$key_path" ] || continue

    pub_key=$(<"$key_path")
    touch "$AUTH_KEYS"
    if ! grep -qxF "$pub_key" "$AUTH_KEYS"; then
        echo "$pub_key" >> "$AUTH_KEYS"
        echo "Added $key to $AUTH_KEYS"
    else
        echo "$key already present in $AUTH_KEYS"
    fi
done


# Use the fish found on the host PATH as the login shell when it lives in a
# directory that is mounted into the container ($HOME or /nix/store);
# otherwise keep the fish installed in the image.
SHELL_SETUP=":"
HOST_FISH=$(command -v fish || true)
if [ -n "$HOST_FISH" ]; then
  HOST_FISH=$(readlink -f "$HOST_FISH")
  case "$HOST_FISH" in
    "$HOME"/*) CONTAINER_FISH="/home/$USER${HOST_FISH#"$HOME"}" ;;
    /nix/store/*) CONTAINER_FISH=$HOST_FISH ;;
    *) CONTAINER_FISH="" ;;
  esac
  if [ -n "$CONTAINER_FISH" ]; then
    echo "Using $CONTAINER_FISH as the shell for $USER"
    SHELL_SETUP="if [ -x '$CONTAINER_FISH' ]; then grep -qxF '$CONTAINER_FISH' /etc/shells || echo '$CONTAINER_FISH' >> /etc/shells; usermod -s '$CONTAINER_FISH' $USER; fi"
  else
    echo "fish at $HOST_FISH is not in a mounted directory; keeping the image's fish"
  fi
fi

echo "Starting $CONTAINER_NAME"

if [ ! -z ${NO_SSHD+x} ]; then
    docker run ${ARGS} \
           $DEV_IMAGE_NAME  bash -c "$SHELL_SETUP; tail -f /dev/null"
    exit 0
elif (( REX )); then
    # sshd daemonizes; the rex server runs in the foreground as the dev user.
    docker run ${ARGS} \
           $DEV_IMAGE_NAME  bash -c "$SHELL_SETUP; ssh-keygen -A && /usr/sbin/sshd -e && exec runuser -u $USER -- env HOME=/home/$USER /usr/local/bin/rex server run"
else
      docker run ${ARGS} \
                $DEV_IMAGE_NAME  bash -c "$SHELL_SETUP; ssh-keygen -A && /usr/sbin/sshd -D -e"
fi
