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
# build/kmod holds nothing but the output of the most recent run: it is cleared
# first (see clean_out_dir), and the module shown by modinfo at the end is named
# explicitly rather than guessed, so an artifact from an earlier run can never be
# presented as the result of this one.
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

# The single .ko this run is expected to produce. modinfo at the end is pointed
# at this exact file instead of at whatever find happens to return first, so a
# leftover module in build/kmod cannot be shown as this build's result.
# The name comes from the module's own obj-m list, falling back to the directory
# name when that list is empty or declares several targets.
expected_ko() {
	local names target
	if [ "${MODE}" = self-test ]; then
		printf 'hello_a100.ko\n'
		return
	fi
	names=$(awk '
		/\\$/ { sub(/\\$/, ""); line = line $0; next }
		{ line = line $0 }
		line ~ /^[[:space:]]*obj-m[[:space:]]*[-+:]?=/ {
			n = split(line, t, /[ \t]+/)
			for (i = 1; i <= n; i++)
				if (t[i] ~ /\.o$/) { sub(/\.o$/, "", t[i]); print t[i] }
		}
		{ line = "" }
	' "${ROOT}/${MODULE_DIR}/Kbuild" "${ROOT}/${MODULE_DIR}/Makefile" 2>/dev/null | sort -u)
	if [ "$(printf '%s' "${names}" | awk 'END { print NR }')" = 1 ]; then
		target=${names}
	else
		target=$(basename "${MODULE_DIR}")
	fi
	printf '%s.ko\n' "${target}"
}

# build/kmod is pure output: the container only ever copies the files below into
# it, and the `clean` mode deletes the directory outright, so removing the
# previous run's products is safe and makes the final listing and the modinfo
# describe this build alone. (self-test drops a hello_a100.ko in here, which is
# how a stale probe once ended up being reported as the module's parameters.)
# Nothing outside build/kmod is touched: build/firmware is the extracted
# firmware cache and build/artifacts the downloaded NVIDIA packages - both must
# survive a rebuild.
clean_out_dir() {
	local stale="" f
	# Named explicitly rather than printing the whole directory, so a surprising
	# file left in build/kmod still shows up in the log instead of vanishing.
	for f in "${OUT_DIR}"/*.ko; do
		[ -e "${f}" ] || continue
		stale="${stale} $(basename -- "${f}")"
	done
	find "${OUT_DIR}" -maxdepth 1 -type f \
		\( -name '*.ko' -o -name '*.o' -o -name '*.mod' -o -name '*.mod.c' \
		   -o -name 'modules.order' -o -name 'Module.symvers' -o -name 'Makefile' \) \
		-delete 2>/dev/null || true
	# Old kbuild bookkeeping directories, if any earlier run left one behind.
	find "${OUT_DIR}" -mindepth 1 -maxdepth 1 -name '.tmp_versions' -exec rm -rf {} + 2>/dev/null || true
	if [ -n "${stale}" ]; then
		printf 'cleared previous artifacts from %s (was:%s)\n' "${OUT_DIR}" "${stale}"
	fi
}

if [ "${MODE}" = clean ]; then
	rm -rf "${OUT_DIR}"
	printf 'removed %s\n' "${OUT_DIR}"
	exit 0
fi

[ -d "${ROOT}/${MODULE_DIR}" ] || die "no such module directory: ${MODULE_DIR}"

EXPECTED_KO=$(expected_ko)
[ -n "${EXPECTED_KO}" ] || die "could not work out which .ko this build should produce"

command -v docker >/dev/null 2>&1 || die "docker CLI not found in PATH"
if ! docker info >/dev/null 2>&1; then
	die "the docker daemon is not reachable. On macOS start the runtime first, e.g. 'open -a OrbStack', colima start, or podman machine start, then re-run."
fi

mkdir -p "${OUT_DIR}" "${LOG_DIR}"
clean_out_dir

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
# Picking a headers tree is a guess too, so say which ones were on offer: two
# trees (a half-upgraded image) used to be resolved by glob order, which is
# lexicographic, so -9 beat -58 and the module could end up with the vermagic of
# the older kernel without any indication.
buildable=()
for candidate in /usr/src/linux-headers-*-generic; do
	[ -f "${candidate}/Makefile" ] || continue
	buildable+=("${candidate}")
done
case "${#buildable[@]}" in
0)
	ls -l /usr/src >&2 || true
	echo "no buildable linux-headers-*-generic under /usr/src" >&2
	exit 1
	;;
1)
	KDIR=${buildable[0]}
	;;
*)
	KDIR=$(printf '%s\n' "${buildable[@]}" | sort -V | tail -1)
	printf 'note: %s kernel header trees are installed, using the highest:\n' "${#buildable[@]}" >&2
	printf '  %s\n' "${buildable[@]}" >&2
	printf '  -> %s\n' "${KDIR}" >&2
	;;
esac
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

# Check the exact artifact this build was supposed to produce. Taking "the first
# .ko find returns" used to print an unrelated module whenever /out happened to
# hold one, so a build looked successful while the parameters shown belonged to
# something else. The directory is cleared by the host before the run, so
# anything here came from this build: the expected module must be present, and
# any other .ko is reported rather than silently picked.
ko="/out/${AU_EXPECTED_KO}"
if [ ! -f "${ko}" ]; then
	echo "build did not produce ${AU_EXPECTED_KO}" >&2
	echo "  expected: ${ko}" >&2
	echo "  .ko files present in /out:" >&2
	{ find /out -maxdepth 1 -name '*.ko' -printf '    %P\n' | sort; } >&2
	exit 3
fi
other=$(find /out -maxdepth 1 -name '*.ko' ! -name "${AU_EXPECTED_KO}" -printf ' %P\n' || true)
if [ -n "${other}" ]; then
	echo "note: /out holds ${AU_EXPECTED_KO} and also:${other}" >&2
fi

find /out -maxdepth 1 -type f -printf '%-28p %8s bytes\n' | sort
echo "== modinfo ${AU_EXPECTED_KO} =="
if ! modinfo "${ko}"; then
	echo "modinfo failed on the built module: ${ko}" >&2
	exit 4
fi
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
	-e AU_EXPECTED_KO="${EXPECTED_KO}"
)
[ -z "${CPUS}" ] || docker_args+=(--cpus "${CPUS}")

# The inner script sets its own -euo pipefail; bash here only has to run it.
docker run "${docker_args[@]}" "${IMAGE}" bash -c "${BUILD_SCRIPT}" 2>&1 | tee "${LOG_FILE}"

status=${PIPESTATUS[0]}
if [ "${status}" -ne 0 ]; then
	printf '\nbuild-in-docker: build failed (exit %s). Full log: %s\n' "${status}" "${LOG_FILE}" >&2
	exit "${status}"
fi

# The container checked this file; check it again where the user will look at it,
# so a successful run always ends pointing at a real artifact.
[ -f "${OUT_DIR}/${EXPECTED_KO}" ] || die "the container reported success but ${OUT_DIR}/${EXPECTED_KO} is missing"

printf '\nbuild-in-docker: OK. %s (modinfo shown above), log %s\n' "${OUT_DIR}/${EXPECTED_KO}" "${LOG_FILE}"
