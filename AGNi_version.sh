#!/bin/bash

## AGNi version info
KERNELDIR=`readlink -f .`

export AGNI_VERSION="v7.10.9"
export AGNI_KERNEL_LINUX="7.3.11"
sed -i 's/agni-v7.10.8/agni-v7.10.9/' $KERNELDIR/CONFIGS/agni/agni*config
sed -i 's/7.3.9 Kernel/7.3.11 Kernel/' $KERNELDIR/CONFIGS/agni/agni*config

echo "	AGNi Version info loaded."

