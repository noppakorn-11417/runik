package ws

import "base:intrinsics"
import "core:simd"

// XORs `n` bytes at `src` with the masking key and writes them to `dst`, which is `src` or lies before it.
// The lowest byte of `key` belongs to the first byte. Returns the key turned to the byte after the last one,
// so a payload can arrive in pieces of any size.
unmask :: proc "contextless" (dst, src: [^]u8, n: int, key: u32) -> u32 {
	i := 0
	if n >= 16 {
		wide := transmute(#simd[64]u8)(#simd[16]u32)(key)
		for ; i + 64 <= n; i += 64 {
			block := intrinsics.unaligned_load((^#simd[64]u8)(src[i:]))
			intrinsics.unaligned_store((^#simd[64]u8)(dst[i:]), simd.bit_xor(block, wide))
		}
		narrow := transmute(#simd[16]u8)(#simd[4]u32)(key)
		for ; i + 16 <= n; i += 16 {
			block := intrinsics.unaligned_load((^#simd[16]u8)(src[i:]))
			intrinsics.unaligned_store((^#simd[16]u8)(dst[i:]), simd.bit_xor(block, narrow))
		}
	}
	if i + 8 <= n {
		word := intrinsics.unaligned_load((^u64)(src[i:]))
		intrinsics.unaligned_store((^u64)(dst[i:]), word ~ (u64(key) | u64(key) << 32))
		i += 8
	}
	if i + 4 <= n {
		word := intrinsics.unaligned_load((^u32)(src[i:]))
		intrinsics.unaligned_store((^u32)(dst[i:]), word ~ key)
		i += 4
	}
	// So far a multiple of four bytes, so the key still begins with its first byte.
	key := key
	for ; i < n; i += 1 {
		dst[i] = src[i] ~ u8(key)
		key = key >> 8 | key << 24
	}
	return key
}
