#!/usr/bin/env bash
# Build the p22 secondary loader from a disposable upstream checkout.
set -euo pipefail
export LC_ALL=C

if [[ $# -ne 2 ]]; then
    echo "Usage: $0 LK2ND_CHECKOUT OUTPUT_IMG" >&2
    exit 2
fi

config_dir=$(cd "$(dirname "$0")" && pwd)
upstream=$(cd "$1" && pwd)
output=$2
revision=e9c8b21735c13dd7ace808b1e35451638f0a0c6d
project=lk2nd-jz02v10
build_dir=build-$project
version=23.1-jz02-p22-fb1

if [[ $(git -C "$upstream" rev-parse HEAD) != "$revision" ]]; then
    echo "Expected lk2nd 23.1 at $revision" >&2
    exit 1
fi

dt_dir="$upstream/lk2nd/device/dts/msm8916"
for name in jz02-mtp-000 jz02-mtp-100; do
    install -m 0644 "$config_dir/$name.dts" "$dt_dir/$name.dts"
done

# Upstream includes an optional low-level fastboot debugging module. The
# version, board identity and normal log queries are provided separately.
cat > "$upstream/project/$project.mk" <<'MAKEFILE'
include project/lk2nd-msm8916.mk
MODULES := $(filter-out lk2nd/fastboot/debug,$(MODULES))
MAKEFILE

make -C "$upstream" -j"$(nproc)" \
    "PROJECT=$project" TOOLCHAIN_PREFIX=arm-none-eabi- \
    ENABLE_DISPLAY=0 LK2ND_DISPLAY= LK2ND_FORCE_FASTBOOT=1 "LK2ND_VERSION=$version" \
    LK2ND_ADTBS= 'LK2ND_QCDTBS=jz02-mtp-000.dtb jz02-mtp-100.dtb' \
    "$build_dir/lk2nd.img"

config="$upstream/$build_dir/config.h"
map="$upstream/$build_dir/lk.map"
grep -Fx '#define LK2ND_FORCE_FASTBOOT 1' "$config"
grep -Fx '#define WITH_LK2ND_DEVICE_2ND 1' "$config"
grep -Fq 'lk2nd/version/version.o' "$map"
if grep -Fq 'lk2nd/fastboot/debug/' "$map" ||
   grep -Eq '^#define (DISPLAY_SPLASH_SCREEN|WITH_LK2ND_FASTBOOT_DEBUG) 1$' "$config"; then
    echo 'Unexpected display or low-level debug support in the diagnostic loader' >&2
    exit 1
fi

mkdir -p "$(dirname "$output")"
install -m 0644 "$upstream/$build_dir/lk2nd.img" "$output"
