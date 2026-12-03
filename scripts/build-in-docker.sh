#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-only
#
# Compile-verify kernel/a100_unlock in a throwaway Linux container.
#
# The development host is macOS, which has no kernel build tree, so the module
# is built against real distribution headers inside Docker instead. The
# container is disposable and the repository is mounted read-only: the build
# happens in a copy under /work and the resulting artifacts are written back
# to build/kmod/, so a run never leaves .o / .mod.c / .ko files next to the
# module sources.
#
# Usage:
#   scripts/build-in-docker.sh                 # build kernel/a100_unlock
#   scripts/build-in-docker.sh self-test       # build a generated hello module
#   scripts/build-in-docker.sh clean           # remove build/kmod
#
# Environment overrides:
#   UBUNTU=22.04            base image tag (default 24.04)
#   PLATFORM=linux/arm64    container arch (default linux/amd64, the host arch
#                           the module is meant to run on)
#   IMAGE=name              full image reference (default ubuntu:$UBUNTU)
#   CPUS=n                  --cpus limit for the build container
#   KEEP=1                  leave the container's apt caches in place (default)
#
# apt is cached in named volumes so repeated runs do not re-download the
# package lists and .debs. The container has no network sandbox of its own, so
# a run needs network access for the first apt update only.
#
# On failure the full compiler output is reproduced, both on the terminal and
# in build/logs/build-in-docker.log.
set -euo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
ROOT=$(cd -- "${SCRIPT_DIR}/.." && pwd)

UBUNTU=${UBUNTU:-24.04}
PLATFORM=${PLATFORM:-linux/amd64}
IMAGE=${IMAGE:-ubuntu:${UBUNTU}}
CPUS=${CPUS:-}
MODULE_DIR=${MODULE_DIR:-kernel/a100_unlock}
MODE=${1:-module}

OUT_DIR="${ROOT}/build/kmod"
LOG_DIR="${ROOT}/build/logs"
LOG_FILE="${LOG_DIR}/build-in-docker.log"
APT_CACHE_VOL=a100-unlock-apt-cache
APT_LISTS_VOL=a100-unlock-apt-lists

die() { printf 'build-in-docker: %s\n' "$*" >&2; exit 1; }

if [ "${MODE}" = clean ]; then
	rm -rf "${OUT_DIR}"
	printf 'removed %s\n' "${OUT_DIR}"
	exit 0
fi

[ -d "${ROOT}/${MODULE_DIR}" ] || die "no such module directory: ${MODULE_DIR}"

command -v docker >/dev/null 2>&1 || die "docker CLI not found in PATH"
if ! docker info >/dev/null 2>&1; then
	die "the docker daemon is not reachable. On macOS start the runtime first, e.g. 'open -a OrbStack', colima start, or podman machine start, then re-run."
fi

mkdir -p "${OUT_DIR}" "${LOG_DIR}"

# Everything below runs inside the container. The repo arrives read-only at
# /src; /work is container-local scratch and /out is the host's build/kmod.
read -r -d '' BUILD_SCRIPT <<'CONTAINER' || true
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive

echo "== environment =="
uname -a
cat /etc/os-release | grep -E '^(NAME|VERSION)=' || true

echo "== apt =="
# Installed once per container; the two named volumes keep the package lists
# and the .debs, so a second run costs a few seconds of dpkg work.
apt-get update -qq
apt-get install -y --no-install-recommends \
	build-essential bc bison flex libelf-dev libssl-dev kmod xz-utils \
	perl ca-certificates file dwarves linux-headers-generic

echo "== kernel headers =="
KDIR=""
for candidate in /usr/src/linux-headers-*-generic; do
	[ -f "${candidate}/Makefile" ] || continue
	KDIR=${candidate}
done
if [ -z "${KDIR}" ]; then
	ls -l /usr/src >&2 || true
	echo "no buildable linux-headers-*-generic under /usr/src" >&2
	exit 1
fi
echo "KDIR=${KDIR}"
# sed -n 1p rather than | head -1: under `set -o pipefail`, head exits after
# one line and the writer dies of SIGPIPE, which the pipeline then reports as a
# failure. That is a false build failure, and it is intermittent - it depends on
# whether the writer had finished before head closed the pipe.
make --version | sed -n 1p
gcc --version | sed -n 1p

case "${AU_MODE}" in
self-test)
	echo "== building generated hello module =="
	rm -rf /work && mkdir -p /work
	# The heredoc body and its delimiter stay at column 0 on purpose: bash only
	# accepts an unquoted delimiter at the start of a line, and the C source
	# below is indented with the tabs the kernel style wants.
cat > /work/hello_a100.c <<'HELLO'
// SPDX-License-Identifier: GPL-2.0
/* Toolchain probe: proves the headers, the compiler and modpost all work. */
#include <linux/init.h>
#include <linux/module.h>
#include <linux/kernel.h>

static int __init hello_a100_init(void)
{
	pr_info("a100-unlock toolchain probe\n");
	return 0;
}

static void __exit hello_a100_exit(void)
{
}

module_init(hello_a100_init);
module_exit(hello_a100_exit);
MODULE_LICENSE("GPL");
MODULE_DESCRIPTION("a100-unlock container toolchain probe");
HELLO
	printf 'obj-m += hello_a100.o\n' > /work/Kbuild
	;;
*)
	echo "== building ${AU_MODULE_DIR} =="
	rm -rf /work && mkdir -p /work
	cp -a "/src/${AU_MODULE_DIR}/." /work/
	if [ ! -f /work/Kbuild ] && [ ! -f /work/Makefile ]; then
		echo "nothing to build: ${AU_MODULE_DIR} has neither Kbuild nor Makefile" >&2
		exit 2
	fi
	;;
esac

echo "== make =="
set +e
make -C "${KDIR}" M=/work modules 2>&1 | tee /tmp/build.log
status=${PIPESTATUS[0]}
set -e

if [ "${status}" -ne 0 ]; then
	echo
	echo "===== FULL COMPILER OUTPUT ====="
	cat /tmp/build.log
	echo "===== END COMPILER OUTPUT ====="
	exit "${status}"
fi

echo "== artifacts =="
mkdir -p /out
find /work -maxdepth 1 -type f \
	\( -name '*.ko' -o -name '*.mod' -o -name '*.mod.c' -o -name '*.o' \
	   -o -name 'modules.order' -o -name 'Module.symvers' \) \
	-exec cp -a -t /out/ {} +
# The module's own Makefile also lives next to the sources; ship it so the
# artifact directory can be inspected on its own.
cp -a /work/Makefile /out/ 2>/dev/null || true
find /out -maxdepth 1 -type f -printf '%-28p %8s bytes\n' | sort
modinfo "$(find /out -maxdepth 1 -name '*.ko' | head -1)" || true
CONTAINER

echo "== container: ${IMAGE} (${PLATFORM}) =="
docker_args=(
	--rm --init
	--platform "${PLATFORM}"
	-v "${ROOT}:/src:ro"
	-v "${OUT_DIR}:/out"
	-v "${APT_CACHE_VOL}:/var/cache/apt"
	-v "${APT_LISTS_VOL}:/var/lib/apt/lists"
	-e AU_MODE="${MODE}"
	-e AU_MODULE_DIR="${MODULE_DIR}"
)
[ -z "${CPUS}" ] || docker_args+=(--cpus "${CPUS}")

# The inner script sets its own -euo pipefail; bash here only has to run it.
docker run "${docker_args[@]}" "${IMAGE}" bash -c "${BUILD_SCRIPT}" 2>&1 | tee "${LOG_FILE}"

status=${PIPESTATUS[0]}
if [ "${status}" -ne 0 ]; then
	printf '\nbuild-in-docker: build failed (exit %s). Full log: %s\n' "${status}" "${LOG_FILE}" >&2
	exit "${status}"
fi

printf '\nbuild-in-docker: OK. Artifacts in %s, log %s\n' "${OUT_DIR}" "${LOG_FILE}"
