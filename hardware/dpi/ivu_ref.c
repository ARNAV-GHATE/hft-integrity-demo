/* =============================================================================
 * ivu_ref.c - C reference model for the IVU, called from SystemVerilog via DPI-C
 * -----------------------------------------------------------------------------
 *  - CRC-32 (zlib-compatible) and SipHash-2-4, streamed one 64-bit word at a time
 *  - CRC "forger": given a block and some malicious bit flips, solves the 32xN
 *    GF(2) system for compensating flips so the block CRC is unchanged
 *    (hardware-side twin of software/hft_demo/attacks.py:crc_compensation)
 *  - ivu_ref_selftest(): official check values for both algorithms
 * Only scalar DPI types are used, so it works with Verilator, Questa, VCS, Xcelium.
 * ===========================================================================*/
#include <stdint.h>
#include <string.h>

#ifdef __cplusplus      /* Verilator compiles DPI sources as C++ */
extern "C" {
#endif

/* ---------------------------------------------------------------- CRC-32 */
static uint32_t crc_tab[256];
static int      crc_tab_ok = 0;

static void crc_init_tab(void) {
    for (uint32_t i = 0; i < 256; i++) {
        uint32_t c = i;
        for (int k = 0; k < 8; k++) c = (c & 1) ? (c >> 1) ^ 0xEDB88320u : c >> 1;
        crc_tab[i] = c;
    }
    crc_tab_ok = 1;
}

static uint32_t crc32_buf(uint32_t crc, const uint8_t *p, size_t n) {
    if (!crc_tab_ok) crc_init_tab();
    crc = ~crc;
    while (n--) crc = crc_tab[(crc ^ *p++) & 0xFF] ^ (crc >> 8);
    return ~crc;
}

static uint32_t crc_state;
void ivu_crc_init(void) { crc_state = 0; }
void ivu_crc_update64(uint64_t w) {
    uint8_t b[8];
    for (int i = 0; i < 8; i++) b[i] = (uint8_t)(w >> (8 * i));
    crc_state = crc32_buf(crc_state, b, 8);
}
unsigned int ivu_crc_final(void) { return crc_state; }

/* ---------------------------------------------------------------- SipHash-2-4 */
#define ROTL(x, b) (uint64_t)(((x) << (b)) | ((x) >> (64 - (b))))
#define SIPROUND                                                   \
    do {                                                           \
        v0 += v1; v1 = ROTL(v1, 13); v1 ^= v0; v0 = ROTL(v0, 32);  \
        v2 += v3; v3 = ROTL(v3, 16); v3 ^= v2;                     \
        v0 += v3; v3 = ROTL(v3, 21); v3 ^= v0;                     \
        v2 += v1; v1 = ROTL(v1, 17); v1 ^= v2; v2 = ROTL(v2, 32);  \
    } while (0)

static uint64_t v0, v1, v2, v3, sip_len;

void ivu_sip_init(uint64_t k0, uint64_t k1) {
    v0 = k0 ^ 0x736f6d6570736575ULL; v1 = k1 ^ 0x646f72616e646f6dULL;
    v2 = k0 ^ 0x6c7967656e657261ULL; v3 = k1 ^ 0x7465646279746573ULL;
    sip_len = 0;
}
void ivu_sip_update64(uint64_t m) {
    v3 ^= m; SIPROUND; SIPROUND; v0 ^= m; sip_len += 8;
}
uint64_t ivu_sip_final(void) {
    uint64_t b = (sip_len & 0xFF) << 56;          /* whole-word messages: empty tail */
    v3 ^= b; SIPROUND; SIPROUND; v0 ^= b;
    v2 ^= 0xFF; SIPROUND; SIPROUND; SIPROUND; SIPROUND;
    return v0 ^ v1 ^ v2 ^ v3;
}

/* generic byte-level SipHash, used only by the self-test */
static uint64_t siphash_bytes(const uint8_t k[16], const uint8_t *m, size_t n) {
    uint64_t k0 = 0, k1 = 0;
    for (int i = 0; i < 8; i++) { k0 |= (uint64_t)k[i] << (8 * i); k1 |= (uint64_t)k[8 + i] << (8 * i); }
    ivu_sip_init(k0, k1);
    size_t full = n / 8 * 8;
    for (size_t i = 0; i < full; i += 8) {
        uint64_t w = 0;
        for (int j = 0; j < 8; j++) w |= (uint64_t)m[i + j] << (8 * j);
        v3 ^= w; SIPROUND; SIPROUND; v0 ^= w;
    }
    uint64_t b = (uint64_t)(n & 0xFF) << 56;
    for (size_t j = 0; j < n - full; j++) b |= (uint64_t)m[full + j] << (8 * j);
    v3 ^= b; SIPROUND; SIPROUND; v0 ^= b;
    v2 ^= 0xFF; SIPROUND; SIPROUND; SIPROUND; SIPROUND;
    return v0 ^ v1 ^ v2 ^ v3;
}

int ivu_ref_selftest(void) {
    uint8_t k[16], m[15];
    for (int i = 0; i < 16; i++) k[i] = (uint8_t)i;
    for (int i = 0; i < 15; i++) m[i] = (uint8_t)i;
    int ok = siphash_bytes(k, m, 15) == 0xa129ca6149be45e5ULL;        /* official vector */
    ok &= crc32_buf(0, (const uint8_t *)"123456789", 9) == 0xCBF43926u; /* CRC-32 check value */
    return ok;
}

/* ---------------------------------------------------------------- CRC forger */
#define MAXB 4096
static uint8_t  fb[MAXB];          /* block being forged */
static int      fn;                /* block length in bytes */
static uint8_t  hit[MAXB];         /* bytes touched by malicious flips */
static uint32_t target;            /* CRC change caused by the malicious flips */

static uint32_t crc_of_single_flip(int byte, int bit) {
    /* CRC is affine: crc(x ^ e) = crc(x) ^ crc(e) ^ crc(0). Return crc(e) ^ crc(0). */
    static uint8_t z[MAXB];
    static int zn = -1;
    static uint32_t crc0;
    if (zn != fn) { memset(z, 0, sizeof z); crc0 = crc32_buf(0, z, fn); zn = fn; }
    z[byte] = (uint8_t)(1u << bit);
    uint32_t c = crc32_buf(0, z, fn) ^ crc0;
    z[byte] = 0;
    return c;
}

void ivu_forge_reset(int nwords) {
    fn = nwords * 8; target = 0;
    memset(fb, 0, sizeof fb); memset(hit, 0, sizeof hit);
}
void ivu_forge_set_word(int i, uint64_t w) {
    for (int j = 0; j < 8; j++) fb[8 * i + j] = (uint8_t)(w >> (8 * j));
}
uint64_t ivu_forge_get_word(int i) {
    uint64_t w = 0;
    for (int j = 0; j < 8; j++) w |= (uint64_t)fb[8 * i + j] << (8 * j);
    return w;
}
void ivu_forge_flip(int byte, int bit) {          /* a malicious flip */
    fb[byte] ^= (uint8_t)(1u << bit);
    hit[byte] = 1;
    target ^= crc_of_single_flip(byte, bit);
}

/* Solve for compensating flips in the bit positions of allowed_mask (e.g. 0x3 = bits 0,1)
 * of bytes not touched by malicious flips. Applies them. Returns how many, or -1. */
int ivu_forge_solve(int allowed_mask) {
    static int      cb[MAXB * 8], cbit[MAXB * 8];
    static uint32_t col[MAXB * 8];
    int nc = 0;
    for (int by = 0; by < fn; by++) {
        if (hit[by]) continue;
        for (int bi = 0; bi < 8; bi++)
            if (allowed_mask & (1 << bi)) { cb[nc] = by; cbit[nc] = bi; col[nc] = crc_of_single_flip(by, bi); nc++; }
    }
    /* Gaussian elimination over GF(2). basis[r] has leading bit r; mixr[r] records which
     * candidate columns XOR together to give basis[r]. */
    enum { MW = (MAXB * 8 + 31) / 32 };
    static uint32_t basis[32], mixr[32][MW], mix[MW];
    int bcol[32], nw = (nc + 31) / 32;
    for (int r = 0; r < 32; r++) bcol[r] = -1;
    for (int j = 0, npiv = 0; j < nc && npiv < 32; j++) {
        uint32_t v = col[j];
        memset(mix, 0, sizeof(uint32_t) * nw);
        mix[j / 32] |= 1u << (j % 32);
        for (int r = 31; r >= 0; r--) {
            if (!((v >> r) & 1)) continue;
            if (bcol[r] < 0) {
                basis[r] = v; bcol[r] = j;
                memcpy(mixr[r], mix, sizeof(uint32_t) * nw);
                npiv++;
                break;
            }
            v ^= basis[r];
            for (int w = 0; w < nw; w++) mix[w] ^= mixr[r][w];
        }
    }
    uint32_t t = target;
    memset(mix, 0, sizeof(uint32_t) * nw);
    for (int r = 31; r >= 0; r--) {
        if (!((t >> r) & 1)) continue;
        if (bcol[r] < 0) return -1;                /* not reachable with these bits */
        t ^= basis[r];
        for (int w = 0; w < nw; w++) mix[w] ^= mixr[r][w];
    }
    int cnt = 0;
    for (int j = 0; j < nc; j++)
        if ((mix[j / 32] >> (j % 32)) & 1) { fb[cb[j]] ^= (uint8_t)(1u << cbit[j]); cnt++; }
    return cnt;
}

/* ---------------------------------------------------------------- CRC append forgery
 * Find a 64-bit word w such that CRC(block || w) == crc_want, given crc_now = CRC(block).
 * CRC update is affine in w, so this is a 32 x 64 linear system over GF(2).
 * Used to build a block of the WRONG LENGTH with the RIGHT CRC: only the IVU's length
 * check can catch it (SipHash mixes the length into the tag, so it cannot be forged). */
static uint32_t crc_after_word(uint32_t crc_now, uint64_t w) {
    uint8_t b[8];
    for (int i = 0; i < 8; i++) b[i] = (uint8_t)(w >> (8 * i));
    return crc32_buf(crc_now, b, 8);
}

unsigned long long ivu_crc_append_word(unsigned int crc_now, unsigned int crc_want) {
    uint32_t f0 = crc_after_word(crc_now, 0), basis[32];
    uint64_t comb[32];
    int have[32] = {0};
    for (int i = 0; i < 64; i++) {
        uint32_t v = crc_after_word(crc_now, 1ULL << i) ^ f0;
        uint64_t c = 1ULL << i;
        for (int r = 31; r >= 0; r--) {
            if (!((v >> r) & 1)) continue;
            if (!have[r]) { basis[r] = v; comb[r] = c; have[r] = 1; break; }
            v ^= basis[r]; c ^= comb[r];
        }
    }
    uint32_t t = crc_want ^ f0;
    uint64_t w = 0;
    for (int r = 31; r >= 0; r--) {
        if (!((t >> r) & 1)) continue;
        if (!have[r]) return 0;                    /* cannot happen: CRC update is full rank */
        t ^= basis[r]; w ^= comb[r];
    }
    return w;
}

#ifdef __cplusplus
}
#endif
