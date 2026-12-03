# SPDX-License-Identifier: GPL-2.0-only
#
# Dispatch Makefile for the a100_unlock module.
#
# The real build description is Kbuild in this directory; this file only lets
# both dkms and the documented one-liners build the module from inside it:
#
#   make -C kernel/a100_unlock                      # running kernel
#   make -C kernel/a100_unlock KDIR=/path/to/build  # another kernel
#
# Set KDIR to build for a kernel other than the running one.
KDIR ?= /lib/modules/$(shell uname -r)/build

.PHONY: all clean modules
all modules:
	$(MAKE) -C "$(KDIR)" M="$(CURDIR)" modules

clean:
	$(MAKE) -C "$(KDIR)" M="$(CURDIR)" clean
