# SPDX-License-Identifier: GPL-2.0-only
#
# Diagnostic-only module: reads a fixed BAR0 table and prints it.
# Not part of the unlock module and not needed at runtime.

KDIR ?= /lib/modules/$(shell uname -r)/build

obj-m += ga100_probe.o

.PHONY: all clean modules
all modules:
	$(MAKE) -C "$(KDIR)" M="$(CURDIR)" modules

clean:
	$(MAKE) -C "$(KDIR)" M="$(CURDIR)" clean
