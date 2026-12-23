/* sylzc_b2s.h: BLAKE2s of many messages in B2S_LANES vector lanes, for
   sylzc.c, which includes it once per width with these defined (and
   undefined here at the end):
     B2S_NAME    the function
     B2S_ATTR    its attributes (target)
     B2S_LANES   4 or 8
     B2S_VEC     a vector of that many uint32_t (may_alias)
     B2S_LOAD    (m, blk, o): B2S_LANES words from blk[lane] + o,
                 transposed: word i of every lane in m[i]
     B2S_ROR16, B2S_ROR8   rotate each word right */
#define B2S_ALIGNED __attribute__((aligned(4 * B2S_LANES)))
#define B2S_VROR(x, c) (((x) >> (c)) | ((x) << (32 - (c))))
#define B2S_VG(a, b, c, d, x, y)                                    \
    do {                                                            \
        a += b + (x); d ^= a; d = B2S_ROR16(d);                     \
        c += d;       b ^= c; b = B2S_VROR(b, 12);                  \
        a += b + (y); d ^= a; d = B2S_ROR8(d);                      \
        c += d;       b ^= c; b = B2S_VROR(b, 7);                   \
    } while (0)

B2S_ATTR
static void B2S_NAME(const uint8_t *kpad, int keyLen,
                          const uint8_t *const *msg, const intptr_t *len, intptr_t count,
                          uint8_t *out)
{
    static const uint8_t zero[64];
    B2S_VEC h[8];
    const uint8_t *p[B2S_LANES];
    intptr_t left[B2S_LANES], which[B2S_LANES], next = 0;
    uint64_t t[B2S_LANES];
    uint8_t pad[B2S_LANES][64];
    int keyFirst[B2S_LANES], advance[B2S_LANES];
    int l, i, active = 0;

    for (l = 0; l < B2S_LANES; l++)
        which[l] = -1;
    for (;;) {
        const uint8_t *blk[B2S_LANES];
        B2S_VEC m[16], v[16];
        uint32_t tl[B2S_LANES] B2S_ALIGNED, th[B2S_LANES] B2S_ALIGNED, fi[B2S_LANES] B2S_ALIGNED;
        int last[B2S_LANES];

        /* idle lanes take the next messages */
        for (l = 0; l < B2S_LANES; l++)
            if (which[l] < 0 && next < count) {
                which[l] = next;
                p[l] = msg[next];
                left[l] = len[next];
                t[l] = 0;
                for (i = 0; i < 8; i++)
                    h[i][l] = b2s_iv[i];
                h[0][l] ^= 0x01010000u ^ ((uint32_t)keyLen << 8) ^ 32;
                keyFirst[l] = keyLen > 0;
                next++;
                active++;
            }
        if (active < 2)
            break;
        for (l = 0; l < B2S_LANES; l++) {
            last[l] = 0;
            advance[l] = 1;
            if (which[l] < 0)
                blk[l] = zero;
            else if (keyFirst[l]) {
                /* keyed: the key block first, the last one when the
                   message is empty */
                blk[l] = kpad;
                t[l] += 64;
                last[l] = left[l] == 0;
                keyFirst[l] = 0;
                advance[l] = 0;
            } else if (left[l] > 64) {
                blk[l] = p[l];
                t[l] += 64;
            } else {
                for (i = 0; i < 64; i++)
                    pad[l][i] = i < left[l] ? p[l][i] : 0;
                blk[l] = pad[l];
                t[l] += left[l];
                last[l] = 1;
            }
        }
        for (i = 0; i < 16; i += B2S_LANES)
            B2S_LOAD(m + i, blk, 4 * i);
        for (l = 0; l < B2S_LANES; l++) {
            tl[l] = (uint32_t)t[l];
            th[l] = (uint32_t)(t[l] >> 32);
            fi[l] = last[l] ? ~0u : 0;
        }
        for (i = 0; i < 8; i++) {
            v[i] = h[i];
            v[i + 8] = b2s_iv[i] - (B2S_VEC){ 0 };
        }
        v[12] ^= *(const B2S_VEC *)tl;
        v[13] ^= *(const B2S_VEC *)th;
        v[14] ^= *(const B2S_VEC *)fi;
#define B2S_VROUND(r)                                                                         \
        B2S_VG(v[0], v[4], v[8],  v[12], m[b2s_sigma[r][0]],  m[b2s_sigma[r][1]]);            \
        B2S_VG(v[1], v[5], v[9],  v[13], m[b2s_sigma[r][2]],  m[b2s_sigma[r][3]]);            \
        B2S_VG(v[2], v[6], v[10], v[14], m[b2s_sigma[r][4]],  m[b2s_sigma[r][5]]);            \
        B2S_VG(v[3], v[7], v[11], v[15], m[b2s_sigma[r][6]],  m[b2s_sigma[r][7]]);            \
        B2S_VG(v[0], v[5], v[10], v[15], m[b2s_sigma[r][8]],  m[b2s_sigma[r][9]]);            \
        B2S_VG(v[1], v[6], v[11], v[12], m[b2s_sigma[r][10]], m[b2s_sigma[r][11]]);           \
        B2S_VG(v[2], v[7], v[8],  v[13], m[b2s_sigma[r][12]], m[b2s_sigma[r][13]]);           \
        B2S_VG(v[3], v[4], v[9],  v[14], m[b2s_sigma[r][14]], m[b2s_sigma[r][15]]);
        B2S_VROUND(0) B2S_VROUND(1) B2S_VROUND(2) B2S_VROUND(3) B2S_VROUND(4)
        B2S_VROUND(5) B2S_VROUND(6) B2S_VROUND(7) B2S_VROUND(8) B2S_VROUND(9)
#undef B2S_VROUND
        for (i = 0; i < 8; i++)
            h[i] ^= v[i] ^ v[i + 8];
        for (l = 0; l < B2S_LANES; l++) {
            if (which[l] < 0)
                continue;
            if (last[l]) {
                uint8_t *o = out + 32 * which[l];
                for (i = 0; i < 8; i++) {
                    uint32_t w = h[i][l];
                    o[4 * i] = (uint8_t)w;
                    o[4 * i + 1] = (uint8_t)(w >> 8);
                    o[4 * i + 2] = (uint8_t)(w >> 16);
                    o[4 * i + 3] = (uint8_t)(w >> 24);
                }
                which[l] = -1;
                active--;
            } else if (advance[l]) {
                p[l] += 64;
                left[l] -= 64;
            }
        }
    }
    /* a lane still busy (no more messages to share the vectors with) */
    for (l = 0; l < B2S_LANES; l++)
        if (which[l] >= 0) {
            uint32_t hs[8];
            for (i = 0; i < 8; i++)
                hs[i] = h[i][l];
            b2s_finish(hs, t[l], keyFirst[l] ? kpad : 0, p[l], left[l], out + 32 * which[l]);
        }
}

#undef B2S_ALIGNED
#undef B2S_VROR
#undef B2S_VG
#undef B2S_NAME
#undef B2S_ATTR
#undef B2S_LANES
#undef B2S_VEC
#undef B2S_LOAD
#undef B2S_ROR16
#undef B2S_ROR8
