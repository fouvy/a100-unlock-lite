/* SPDX-License-Identifier: GPL-2.0-only */
#ifndef A100_UNLOCK_VBIOS_H
#define A100_UNLOCK_VBIOS_H

#ifdef __KERNEL__
#include <linux/types.h>
#else
#include <stddef.h>
#include <stdint.h>
typedef uint8_t u8;
typedef uint16_t u16;
typedef uint32_t u32;
typedef uint64_t u64;
#endif

/* Production FWSEC descriptor extracted from a VBIOS image. */
struct a100_unlock_fwsec {
	u32 version;
	u32 image_off;
	u32 image_size;
	u32 imem_pa;
	u32 imem_size;
	u32 imem_va;
	u32 imem_ns_size, imem_sec_pa, imem_sec_size;
	u32 dmem_pa;
	u32 data_off;
	u32 dmem_size;
	u32 pkc_off;
	u32 interface_off;
	u32 ucode_id;
	u32 engine_mask;
	u32 sig_count;
	u32 sig_versions;
	u32 sig_off;
	u32 sig_bytes;
};

/*
 * The VBIOS/PROM parsers this module actually uses: FWSEC-FRTS discovery from
 * the board ROM and the WPR metadata patch. The VBIOS SKU/power/P8 override
 * writers that gpu-unlock carries are GA10x/Ada features this GA100-only
 * module never invokes and are not built.
 */
int a100_unlock_vbios_fwsec(const u8 *rom, size_t length, struct a100_unlock_fwsec *out);
int a100_unlock_fwsec_patch_frts(u8 *image, const struct a100_unlock_fwsec *fw,
				u64 frts_offset);
int a100_unlock_fwsec_sig_offset(u32 versions, u32 fuse_version, u32 sig_size,
				u32 *offset);

#endif
