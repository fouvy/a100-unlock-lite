/* SPDX-License-Identifier: GPL-2.0-only */
#ifndef A100_UNLOCK_DEVICE_H
#define A100_UNLOCK_DEVICE_H

struct pci_dev;
struct gu_card;
struct gu_family;

/* Resolved once during enumeration. The coordinator owns the PCI reference.
 * Firmware files and launch procedure come from recipe->family. Round-scoped
 * firmware assets are never stored here.
 *
 * family is a writable copy of recipe->family that main.c refreshes before
 * every transaction: the fma, sm_reconfig, p2p and ecc module parameters
 * decide there which of the recipe's tables actually run. The copy lets one
 * card be narrowed without touching the const table another card may share. */
struct gu_device {
	struct pci_dev *pdev;
	const struct gu_card *recipe;
	struct gu_family *family;
	bool ecc_forced; /* ecc=2: write the ECC recipe even when InfoROM declines */
};

#endif
