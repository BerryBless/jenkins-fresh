#!/bin/bash
set -euo pipefail

readonly DOCKER_KEY_FPR=060A61C51B558A7F742B77AAC52FEB6B621E9F35
readonly REPO_BASE=https://download.docker.com/linux/rocky

if command -v docker >/dev/null 2>&1 && docker compose version >/dev/null 2>&1; then
    systemctl enable --now docker
    echo "STATUS=already_installed"
    echo "DOCKER_VERSION=$(docker version --format '{{.Server.Version}}')"
    echo "COMPOSE_VERSION=$(docker compose version --short)"
    exit 0
fi

. /etc/os-release
if [ "$ID" != rocky ] || [ "${VERSION_ID%%.*}" != 9 ]; then
    echo "ERROR: Rocky Linux 9가 아니다 (ID=$ID VERSION_ID=$VERSION_ID). 멈춘다." >&2
    exit 1
fi

conflicts=$(rpm -qa --qf '%{NAME}\n' | grep -E '^(docker|docker-client|docker-common|docker-engine|moby-.*|podman-docker|runc)$' || true)
if [ -n "$conflicts" ]; then
    echo "ERROR: Docker와 충돌하는 패키지가 있다. 자동으로 지우지 않는다:" >&2
    echo "$conflicts" >&2
    echo "지울지 정한 뒤 다시 실행한다: sudo dnf remove <패키지>" >&2
    exit 1
fi

key=$(mktemp)
trap 'rm -f "$key"' EXIT
curl --fail --silent --show-error --location -o "$key" "$REPO_BASE/gpg"
fpr=$(gpg --show-keys --with-colons "$key" | awk -F: '$1=="fpr"{print $10; exit}')
if [ "$fpr" != "$DOCKER_KEY_FPR" ]; then
    echo "ERROR: Docker 서명 키 지문이 다르다 (받은 값 $fpr, 기대 값 $DOCKER_KEY_FPR). 멈춘다." >&2
    exit 1
fi
rpm --import "$key"

dnf -y install dnf-plugins-core
dnf config-manager --add-repo "$REPO_BASE/docker-ce.repo"
dnf -y install docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
systemctl enable --now docker
docker run --rm hello-world >/dev/null

echo "STATUS=installed"
echo "DOCKER_VERSION=$(docker version --format '{{.Server.Version}}')"
echo "COMPOSE_VERSION=$(docker compose version --short)"
