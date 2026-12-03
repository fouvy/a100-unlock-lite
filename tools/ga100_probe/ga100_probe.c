// SPDX-License-Identifier: GPL-2.0-only
/*
 * ga100_probe - read-only BAR0 window dump for GA100 diagnostics.
 *
 * Answers exactly one question: which BAR0 windows still respond once
 * nvidia/GSP owns the card. That answer cannot be assumed and is not the same
 * on every VBIOS - on an A100 VBIOS the per-instance FBPA window can answer
 * 0xffffffff while a top-level or multicast alias on the same card is live,
 * and the clock path needs to know which is which before it is rewritten.
 *
 * This module reads registers and nothing else: it writes no register, takes
 * no clock, claims no state, and can be unloaded at any time. It exists so a
 * transition path never has to be built on a guess about which addresses
 * exist.
 *
 * The offsets are the ones pinned in kernel/a100_unlock/registers.h and
 * runtime/internal.h; they are repeated here so this tool stays independent of
 * the unlock module (which only publishes sysfs after a successful boot
 * transaction, so it cannot be used for a late-load probe).
 *
 * Output: /sys/kernel/ga100_probe/dump - one block per card, all values raw.
 */
#include <linux/kernel.h>
#include <linux/module.h>
#include <linux/pci.h>
#include <linux/sysfs.h>
#include <linux/kobject.h>

#define GA100_PROBE_NAME	"ga100_probe"
#define GA100_PROBE_DEVID	0x20b5
#define GA100_PROBE_BAR0_MIN	0x9a4000u
#define GA100_PROBE_MAX		8

struct ga100_probe_entry {
	const char *name;
	u32 offset;
};

/* Per-instance FBPA window. */
#define PROBE_FBPA_BASE		0x00900000u
#define PROBE_FBPA_STRIDE	0x00004000u

static const struct ga100_probe_entry ga100_probe_table[] = {
	/* Top-level FBPA aliases: outside the per-instance window. */
	{ "top.pll_plm",	0x009a3c7cu },
	{ "top.pll_cfg",	0x009a3c90u },
	{ "top.pll_coeff",	0x009a3c98u },
	{ "top.fbpa_plm",	0x009a0148u },
	{ "top.fbpa_cfg_plm",	0x009a0168u },
	{ "top.fbpa_cfg1",	0x009a0204u },
	{ "top.ecc_plm",	0x009a0170u },
	{ "top.ecc_ctrl",	0x009a0470u },
	/* Multicast PLL aliases: the documented write target. */
	{ "mc.pll_cfg",		0x0098bc90u },
	{ "mc.pll_coeff",	0x0098bc98u },
	/* Per-instance window: what the current code reads today. */
	{ "inst0.cfg1",		PROBE_FBPA_BASE + 0x00000204u },
	{ "inst0.refresh_plm",	PROBE_FBPA_BASE + 0x00000168u },
	{ "inst0.refresh",	PROBE_FBPA_BASE + 0x000002a0u },
	{ "inst0.soft_ref",	PROBE_FBPA_BASE + 0x00000310u },
	{ "inst1.refresh",	PROBE_FBPA_BASE + PROBE_FBPA_STRIDE + 0x000002a0u },
	{ "inst0.pll_plm",	PROBE_FBPA_BASE + 0x00003c7cu },
	{ "inst0.pll_cfg",	PROBE_FBPA_BASE + 0x00003c90u },
	{ "inst0.pll_coeff",	PROBE_FBPA_BASE + 0x00003c98u },
	{ "inst1.cfg1",		PROBE_FBPA_BASE + PROBE_FBPA_STRIDE + 0x00000204u },
	{ "inst1.pll_coeff",	PROBE_FBPA_BASE + PROBE_FBPA_STRIDE + 0x00003c98u },
	/* Feature block: known-good anchors. */
	{ "feat.ecc_readout",	0x00823814u },
	{ "feat.readout_1",	0x00823818u },
	{ "feat.ss0",		0x0082381cu },
	{ "feat.ss1",		0x00823820u },
	/* Framebuffer stop handshake. */
	{ "fb_stop.output",	0x0010a7c0u },
	{ "fb_stop.input",	0x0010a7c4u },
};

struct ga100_probe_card {
	struct pci_dev *pdev;		/* our reference, dropped in exit */
	void __iomem *bar;
};

static struct ga100_probe_card ga100_probe_cards[GA100_PROBE_MAX];
static int ga100_probe_count;
static struct kobject *ga100_probe_root;

static bool ga100_probe_inaccessible(u32 value)
{
	return value == ~0u ||
	       (value & 0xffff0000u) == 0xbadf0000u ||
	       (value & 0xfff00000u) == 0xbad00000u;
}

/*
 * Room kept free so the truncation notice can still be written when the page
 * runs out. One card is ~1.3 kB, so three of them already exceed a 4 KiB page:
 * without this the dump would just stop mid-row and look complete.
 */
#define GA100_PROBE_RESERVE	128

static ssize_t dump_show(struct kobject *kobj, struct kobj_attribute *attr, char *buf)
{
	size_t size = PAGE_SIZE;
	int len = 0, n, c, shown = 0;
	unsigned int i;
	bool truncated = false;

	if (!ga100_probe_count)
		return scnprintf(buf, size, "no card attached\n");

	for (c = 0; c < ga100_probe_count; c++) {
		struct ga100_probe_card *card = &ga100_probe_cards[c];
		/*
		 * Both conditions are required before touching the BAR: a
		 * reference keeps the struct alive after the device is gone,
		 * but the window is not safe to read then - the bridge may
		 * already be gone and the access can surface as a machine check
		 * rather than as an error pattern. D0 matters separately: a
		 * suspended function answers with an error pattern instead of
		 * failing, which is indistinguishable from a closed window.
		 */
		bool present = pci_device_is_present(card->pdev);
		bool readable = present && card->pdev->current_state == PCI_D0;

		if (size <= GA100_PROBE_RESERVE) {
			truncated = true;
			break;
		}
		n = scnprintf(buf + len, size, "=== %s present=%d readable=%d ===\n",
			      pci_name(card->pdev), present, readable);
		len += n;
		size -= n;

		for (i = 0; i < ARRAY_SIZE(ga100_probe_table); i++) {
			const struct ga100_probe_entry *e = &ga100_probe_table[i];
			u32 value;

			if (size <= GA100_PROBE_RESERVE) {
				truncated = true;
				break;
			}
			value = readable ? readl(card->bar + e->offset) : 0;

			n = scnprintf(buf + len, size, "%-18s %#010x = %#010x%s\n",
				      e->name, e->offset, value,
				      !present ? "  (device not present)"
					  : !readable ? "  (device not in D0)"
					  : (ga100_probe_inaccessible(value) ?
					     "  (unreadable)" : ""));
			len += n;
			size -= n;
		}
		if (truncated)
			break;
		shown++;
	}

	if (truncated) {
		n = scnprintf(buf + len, size,
			      "(truncated: %d of %d cards shown)\n",
			      shown, ga100_probe_count);
		len += n;
	}
	return len;
}

static struct kobj_attribute dump_attr = __ATTR(dump, 0444, dump_show, NULL);

static struct attribute *ga100_probe_attrs[] = {
	&dump_attr.attr,
	NULL,
};

static const struct attribute_group ga100_probe_group = {
	.attrs = ga100_probe_attrs,
};

static int ga100_probe_attach(struct pci_dev *pdev)
{
	struct ga100_probe_card *card;

	if (ga100_probe_count >= GA100_PROBE_MAX)
		return -ENOSPC;

	card = &ga100_probe_cards[ga100_probe_count];
	if (!(pci_resource_flags(pdev, 0) & IORESOURCE_MEM) ||
	    pci_resource_len(pdev, 0) < GA100_PROBE_BAR0_MIN) {
		dev_warn(&pdev->dev, GA100_PROBE_NAME ": BAR0 is too small\n");
		return -ENODEV;
	}
	/* nvidia owns this BAR, so it is deliberately not requested here. */
	card->bar = pci_iomap(pdev, 0, 0);
	if (!card->bar) {
		dev_warn(&pdev->dev, GA100_PROBE_NAME ": BAR0 map failed\n");
		return -ENOMEM;
	}
	/*
	 * Our own reference: the one pci_get_device() handed us is passed on to
	 * the next iteration and released there, so without this the stored
	 * pointer dangles the moment the device is removed - and dump_show()
	 * and pci_iounmap() both still use it.
	 */
	card->pdev = pci_dev_get(pdev);
	ga100_probe_count++;
	dev_info(&pdev->dev, GA100_PROBE_NAME ": attached, bar0=%#llx\n",
		 (unsigned long long)pci_resource_start(pdev, 0));
	return 0;
}

static int __init ga100_probe_init(void)
{
	struct pci_dev *pdev = NULL;
	int found = 0;

	ga100_probe_root = kobject_create_and_add(GA100_PROBE_NAME, kernel_kobj);
	if (!ga100_probe_root) {
		pr_err(GA100_PROBE_NAME ": cannot create /sys/kernel/%s\n", GA100_PROBE_NAME);
		return -ENOMEM;
	}
	if (sysfs_create_group(ga100_probe_root, &ga100_probe_group)) {
		pr_err(GA100_PROBE_NAME ": cannot create dump attribute\n");
		kobject_put(ga100_probe_root);
		ga100_probe_root = NULL;
		return -EIO;
	}

	while ((pdev = pci_get_device(PCI_VENDOR_ID_NVIDIA, PCI_ANY_ID, pdev))) {
		if (pdev->device != GA100_PROBE_DEVID)
			continue;
		if (!ga100_probe_attach(pdev))
			found++;
	}

	if (!found)
		pr_info(GA100_PROBE_NAME ": no 10de:%04x present\n", GA100_PROBE_DEVID);
	else
		pr_info(GA100_PROBE_NAME ": %d card(s) attached, read /sys/kernel/%s/dump\n",
			found, GA100_PROBE_NAME);
	return 0;
}

static void __exit ga100_probe_exit(void)
{
	int c;

	/*
	 * Drain sysfs first. Removing the group is what waits for a dump_show()
	 * that is already running, so the BAR cannot be unmapped and the device
	 * references cannot be dropped while a callback still uses them.
	 */
	if (ga100_probe_root) {
		sysfs_remove_group(ga100_probe_root, &ga100_probe_group);
		kobject_put(ga100_probe_root);
		ga100_probe_root = NULL;
	}

	for (c = 0; c < ga100_probe_count; c++) {
		if (ga100_probe_cards[c].bar)
			pci_iounmap(ga100_probe_cards[c].pdev, ga100_probe_cards[c].bar);
		if (ga100_probe_cards[c].pdev)
			pci_dev_put(ga100_probe_cards[c].pdev);
	}
	ga100_probe_count = 0;

	pr_info(GA100_PROBE_NAME ": unloaded\n");
}

module_init(ga100_probe_init);
module_exit(ga100_probe_exit);

MODULE_LICENSE("GPL");
MODULE_DESCRIPTION("Read-only BAR0 window probe for GA100 diagnostics");
