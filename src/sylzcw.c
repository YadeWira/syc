/* sylzcw.c — the parts of sylzwin.pas (sylz formats v6 and v7) written in C:
   the decoder's fast loop, the match finder and the parser's price pass.
   The Pascal versions in sylzwin.pas are the reference, and the tests check
   both give the same bytes. A file apart from sylzc.c so that what only
   links sylz.pas (the zpaq-std plugins) does not carry it.

   Freestanding, built as sylzc.c is (build-c.sh). */

#include <stdint.h>

#define INLINE static inline __attribute__((always_inline))
#define LIKELY(x) __builtin_expect(!!(x), 1)
#define UNLIKELY(x) __builtin_expect(!!(x), 0)

typedef struct { uint64_t a, b; } pair64;
INLINE void copy8(uint8_t *d, const uint8_t *s) { uint64_t v; __builtin_memcpy(&v, s, 8); __builtin_memcpy(d, &v, 8); }
#if defined(__SSE2__) || defined(__aarch64__)
typedef uint8_t v16 __attribute__((vector_size(16)));
INLINE void copy16(uint8_t *d, const uint8_t *s) { v16 v; __builtin_memcpy(&v, s, 16); __builtin_memcpy(d, &v, 16); }
#else
INLINE void copy16(uint8_t *d, const uint8_t *s) { pair64 v; __builtin_memcpy(&v, s, 16); __builtin_memcpy(d, &v, 16); }
#endif
INLINE uint16_t read16(const uint8_t *p) { uint16_t v; __builtin_memcpy(&v, p, 2); return v; }
INLINE uint32_t read32(const uint8_t *p) { uint32_t v; __builtin_memcpy(&v, p, 4); return v; }
INLINE uint64_t read64(const uint8_t *p) { uint64_t v; __builtin_memcpy(&v, p, 8); return v; }

/* the common prefix of a and b, at most limit bytes, knowing len of them */
INLINE intptr_t extend(const uint8_t *a, const uint8_t *b, intptr_t len, intptr_t limit)
{
    while (len + 8 <= limit) {
        uint64_t d = read64(a + len) ^ read64(b + len);
        if (d) {
#if UINTPTR_MAX == 0xFFFFFFFF
            /* no __ctzdi2: there is no libgcc to link */
            uint32_t lo = (uint32_t)d;
            return len + ((lo ? __builtin_ctz(lo) : 32 + __builtin_ctz((uint32_t)(d >> 32))) >> 3);
#else
            return len + (__builtin_ctzll(d) >> 3);
#endif
        }
        len += 8;
    }
    while (len < limit && a[len] == b[len])
        len++;
    return len;
}

/* ── decoder ──────────────────────────────────────────────────────────── */

/* TWinState in sylzwin.pas. fast: the chunk's table, each entry as it is in
   Pascal (literals, match length, offset bytes, extension flags from bit
   24) and above it the mask of its offset bytes. */
typedef struct {
    const uint8_t *tok, *off, *lit;
    uint8_t *op;
    const uint8_t *tend, *offend, *lend;
    uint8_t *oend, *dst;
    intptr_t rep;
    const uint32_t *table;
    const uint64_t *fast;
    /* (v7's literal fields follow; only sylzwin.pas reads them) */
} win_state;

#define LLEXT 0x1000000u
#define MLEXT 0x2000000u
#define EXT_LIMIT (1 << 30)

/* A match at a distance under 16, ml bytes in 8-byte steps: up to 15 bytes
   past it are written. */
INLINE void copy_near(uint8_t *op, uintptr_t dist, intptr_t ml)
{
    static const uint8_t period[8] = {0, 8, 8, 9, 8, 10, 12, 14};
    const uint8_t *m = op - dist;
    if (dist < 8) {
        for (int i = 0; i < 8; i++)
            op[i] = m[i];
        op += 8;
        ml -= 8;
        m = op - period[dist];
    }
    for (; ml > 0; ml -= 8, op += 8, m += 8)
        copy8(op, m);
}

/* The same for 32 bytes at most, with one test on ml: 16 bytes, and 16 more
   for a match over 16 (copy_short32 in sylzc.c, which has the why). */
INLINE void copy_near32(uint8_t *op, uintptr_t dist, uintptr_t ml)
{
    static const uint8_t period[8] = {0, 8, 8, 9, 8, 10, 12, 14};
    static const uint64_t spread[8] = {
        0, 0x0101010101010101u, 0x0001000100010001u, 0x0001000001000001u,
        0x0000000100000001u, 0x0000010000000001u, 0x0001000000000001u,
        0x0100000000000001u};
    const uint8_t *m = op - dist;
    if (dist >= 8)
        copy8(op, m);
    else {
        uint64_t v = (read64(m) & (~(uint64_t)0 >> (64 - 8 * dist))) * spread[dist];
        __builtin_memcpy(op, &v, 8);
        m = op - period[dist];
    }
    copy8(op + 8, m + 8);
    if (ml > 16) {
        copy8(op + 16, m + 16);
        copy8(op + 24, m + 24);
    }
}

/* DecodeFast in sylzwin.pas, and the escapes that have room: 0 when it
   stops, with everything at the token it stopped at; -1 on corrupt input.
   Up to k tokens need no bounds check: each takes at most 3 offset bytes
   (4 are read), 16 literals and 64 bytes of output. */
INLINE intptr_t decode_core(win_state *st)
{
    const uint64_t *fast = st->fast;
    const uint8_t *tok = st->tok, *tend = st->tend;
    const uint8_t *off = st->off, *offend = st->offend;
    const uint8_t *lit = st->lit, *lend = st->lend;
    uint8_t *op = st->op, *oend = st->oend, *dst = st->dst;
    uintptr_t rep = (uintptr_t)st->rep;

    for (;;) {
        intptr_t k = tend - tok, c;
        c = (offend - off) >> 2;
        if (c < k) k = c;
        c = (lend - lit) >> 4;
        if (c < k) k = c;
        c = (oend - op) >> 6;
        if (c < k) k = c;
        if (k <= 0)
            break;
        do {
            uint64_t w = fast[*tok];
            uint32_t e = (uint32_t)w;
            if (UNLIKELY(e >= LLEXT))
                goto escape;
            tok++;
            copy16(op, lit);
            op += e & 0xFF;
            lit += e & 0xFF;
            uint32_t n = e >> 16;   /* 0, 2 or 3 */
            uintptr_t d = (uintptr_t)(read32(off) & (uint32_t)(w >> 32)) + 1;
            off += n;
#if defined(__x86_64__) && defined(__GNUC__)
            /* a conditional move for sure: which kind a token is cannot be
               predicted, and gcc writes a jump here */
            __asm__("test %1, %1\n\tcmovne %2, %0" : "+r"(rep) : "r"(n), "r"(d) : "cc");
#else
            rep = n ? d : rep;
#endif
            if (UNLIKELY(rep > (uintptr_t)(op - dst)))
                return -1;
            uintptr_t ml = (e >> 8) & 0xFF;
            if (UNLIKELY(rep < 16))
                copy_near32(op, rep, ml);
            else {
                const uint8_t *m = op - rep;
                copy16(op, m);
                copy16(op + 16, m + 16);
            }
            op += ml;
            __builtin_prefetch((const void *)((uintptr_t)op + 512));
        } while (--k);
        continue;
escape:
        {
            uint32_t e = (uint32_t)fast[*tok];
            const uint8_t *p = tok + 1;
            intptr_t ll = e & 0xFF, ml = (e >> 8) & 0xFF;
            if (e & LLEXT)
                do {
                    if (p >= tend || ll > EXT_LIMIT) goto stop;
                    ll += *p++;
                } while (p[-1] == 255);
            if (e & MLEXT)
                do {
                    if (p >= tend || ml > EXT_LIMIT) goto stop;
                    ml += *p++;
                } while (p[-1] == 255);
            /* 16 literal bytes and 128 of output past the sequence */
            if (ll > lend - lit - 16 || ll > oend - op || ml > oend - op - ll - 128)
                goto stop;
            uint32_t n = (e >> 16) & 3;
            if (n) {
                rep = (uintptr_t)(read32(off) & (uint32_t)(fast[*tok] >> 32)) + 1;
                off += n;
            }
            tok = p;
            if (LIKELY(lend - lit >= 128)) {
                /* 128 bytes with no test on the length: most runs end in
                   them, and the loop's exit would be mispredicted */
                intptr_t i;
                for (i = 0; i < 128; i += 16)
                    copy16(op + i, lit + i);
                for (; i < ll; i += 16)
                    copy16(op + i, lit + i);
            } else
                for (intptr_t i = 0; i < ll; i += 16)
                    copy16(op + i, lit + i);
            op += ll;
            lit += ll;
            if (rep > (uintptr_t)(op - dst))
                return -1;
            if (rep < 16)
                copy_near(op, rep, ml);
            else {
                const uint8_t *m = op - rep;
                intptr_t i;
                for (i = 0; i < 128; i += 16)
                    copy16(op + i, m + i);
                for (; i < ml; i += 32) {
                    copy16(op + i, m + i);
                    copy16(op + i + 16, m + i + 16);
                }
            }
            op += ml;
        }
    }
stop:
    st->tok = tok;
    st->off = off;
    st->lit = lit;
    st->op = op;
    st->rep = (intptr_t)rep;
    return 0;
}

intptr_t sylzcw_decode(win_state *st) { return decode_core(st); }

/* ── match finder ─────────────────────────────────────────────────────── */

#define HASH_LOG 18
#define MAX_CANDS 64
#define MINMATCH 4

typedef struct { int32_t len, dist; } cand;

/* TFinder in sylzwin.pas */
typedef struct {
    const uint8_t *src;
    intptr_t n;
    uint32_t *head, *son;
    intptr_t window, mask, depth, maxLen;
} finder;

INLINE uint32_t hash(const uint8_t *p) { return (read32(p) * 2654435761u) >> (32 - HASH_LOG); }

/* TreeInsert in sylzwin.pas */
INLINE intptr_t tree_insert(const finder *f, intptr_t pos, cand *cands)
{
    const uint8_t *cur = f->src + pos;
    uint32_t *son = f->son;
    intptr_t mask = f->mask, window = f->window;
    intptr_t limit = f->n - pos < f->maxLen ? f->n - pos : f->maxLen;
    uint32_t *slot = &f->head[hash(cur)];
    intptr_t at = (intptr_t)*slot - 1;
    *slot = (uint32_t)(pos + 1);
    uint32_t *p1 = son + 2 * (pos & mask), *p0 = p1 + 1;
    intptr_t len0 = 0, len1 = 0, best = MINMATCH - 1, cut = f->depth, count = 0;
    for (;;) {
        if (at < 0 || cut == 0 || pos - at >= window) {
            *p0 = 0;
            *p1 = 0;
            return count;
        }
        cut--;
        uint32_t *pair = son + 2 * (at & mask);
        const uint8_t *m = f->src + at;
        intptr_t len = extend(m, cur, len0 < len1 ? len0 : len1, limit);
        if (len > best) {
            best = len;
            if (cands && count < MAX_CANDS) {
                cands[count].len = (int32_t)len;
                cands[count].dist = (int32_t)(pos - at);
                count++;
            }
        }
        if (len == limit) {
            *p1 = pair[0];
            *p0 = pair[1];
            return count;
        }
        if (m[len] < cur[len]) {
            *p1 = (uint32_t)(at + 1);
            p1 = pair + 1;
            at = (intptr_t)*p1 - 1;
            len1 = len;
        } else {
            *p0 = (uint32_t)(at + 1);
            p0 = pair;
            at = (intptr_t)*p0 - 1;
            len0 = len;
        }
        __builtin_prefetch(son + 2 * (at & mask));
    }
}

void sylzcw_insert(const finder *f, intptr_t pos) { tree_insert(f, pos, 0); }

/* The candidates of positions start .. start + size, up to the first with a
   match of sufficient bytes; returns how many positions, that one not
   included. total: where that one's candidates start, *count of them (0: all
   the positions were done). */
intptr_t sylzcw_cands(const finder *f, intptr_t start, intptr_t size, intptr_t sufficient,
                      cand *cands, int32_t *first, int32_t *counts, int32_t *last)
{
    intptr_t total = 0, i;
    *last = -1;
    for (i = 0; i < size; i++) {
        /* (the search ends 12 bytes before the input does) */
        __builtin_prefetch(&f->head[hash(f->src + start + i + 8)]);
        intptr_t c = tree_insert(f, start + i, cands + total);
        first[i] = (int32_t)total;
        counts[i] = (int32_t)c;
        total += c;
        if (c > 0 && cands[total - 1].len >= sufficient) {
            *last = (int32_t)(total - 1);
            break;
        }
    }
    return i;
}

/* ── the parser's price pass ──────────────────────────────────────────── */

#define MAX_LL 16
#define MAX_ML 32
#define MINREP 2
#define TOKEN_BITS 8
#define NEAR_MAX 65536

typedef struct { int32_t cost, ll, ml, dist; } node;

INLINE int32_t long_bits(intptr_t ml, intptr_t min)
{
    if (ml <= MAX_ML) return 0;
    if (ml <= 2 * MAX_ML) return TOKEN_BITS;
    return (int32_t)(8 * ((uint32_t)(ml - min) / 255 + 1));
}

INLINE void reach(node *x, int32_t cost, intptr_t ml, intptr_t dist)
{
    if (cost < x->cost) {
        x->cost = cost;
        x->ll = 0;
        x->ml = (int32_t)ml;
        x->dist = (int32_t)dist;
    }
}

/* every length from .. to of a match at dist, whose price without its
   length is base */
INLINE void reach_all(node *x, intptr_t from, intptr_t to, int32_t base, intptr_t dist, intptr_t min)
{
    intptr_t ml = from;
    for (; ml <= to && ml <= MAX_ML; ml++)
        reach(x + ml, base, ml, dist);
    for (; ml <= to && ml <= 2 * MAX_ML; ml++)
        reach(x + ml, base + TOKEN_BITS, ml, dist);
    for (; ml <= to; ml++)
        reach(x + ml, base + long_bits(ml, min), ml, dist);
}

/* ParseWindow in sylzwin.pas; src: the window's input, before: how much
   there is before it */
void sylzcw_parse(node *nodes, intptr_t w, const uint8_t *src, intptr_t before,
                  const cand *cands, const int32_t *first, const int32_t *counts,
                  const int32_t *lit, const int32_t *prices)
{
    int32_t seq = TOKEN_BITS + prices[0], farBits = prices[1];
    intptr_t minFar = prices[2];
    for (intptr_t i = 0; i < w; i++) {
        node *x = nodes + i;
        const uint8_t *cur = src + i;
        int32_t cost = x->cost;
        intptr_t rep = x->dist;
        int32_t ll = x->ll + 1;
        int32_t t = cost + lit[*cur];
        if (UNLIKELY(ll > MAX_LL) && (ll == MAX_LL + 1 || (ll > 2 * MAX_LL && ll % 255 == 0)))
            t += 8;
        if (t < x[1].cost) {
            x[1].cost = t;
            x[1].ll = ll;
            x[1].ml = 0;
            x[1].dist = (int32_t)rep;
        }
        int32_t base = cost + seq;
        if (rep <= before + i && read16(cur) == read16(cur - rep) && i + 2 <= w)
            reach_all(x, MINREP, extend(cur, cur - rep, 2, w - i), base, rep, MINREP);
        intptr_t prev = MINMATCH - 1;
        const cand *c = cands + first[i];
        for (const cand *ce = c + counts[i]; c < ce; c++) {
            intptr_t len = c->len < w - i ? c->len : w - i;
            t = base + 16;
            if (c->dist > NEAR_MAX) {
                t = base + 24 + farBits;
                if (prev < minFar - 1)
                    prev = minFar - 1;
            }
            reach_all(x, prev + 1, len, t, c->dist, MINMATCH);
            if (len > prev)
                prev = len;
        }
    }
}

/* ── the fast levels' parser: FastParse in sylzwin.pas ────────────────── */

/* the constants of FastParse, scores in 1/8 bit */
#define FAST_TAIL 16
#define FAST_MAXLEN (1 << 20)
#define REP_COST 64
#define NEAR_COST 192
#define LIT_COST 64

typedef struct { int32_t ll, ml, dist; } seq_t;
/* TFastState in sylzwin.pas: the same fields in the same order */
typedef struct {
    const uint8_t *src;
    intptr_t n, window;
    uint32_t *head;       /* the last position + 1 of each 4-byte hash */
    uint16_t *chain;      /* distance to the one before, 0: none */
    uint32_t *far;        /* buckets of positions + 1, newest first */
    intptr_t farLog, farWays, farStep, depth, lazy, accel, minFar, enough, farCost, rate;
    intptr_t pos, anchor, rep, nextNear, nextFar;
    seq_t *seq, *seqEnd;
    uint8_t *lit;
} fast_state;

typedef struct { intptr_t len, dist, score; } best_t;

INLINE uint32_t hash_near(const uint8_t *p) { return (read32(p) * 2654435761u) >> 16; }
INLINE uint32_t *bucket(const fast_state *s, const uint8_t *p)
{
    uint64_t v = read64(p);
    if (s->minFar < 8)
        v <<= 8 * (8 - s->minFar);
    return s->far + (uintptr_t)((v * 0x9E3779B185EBCA87ull) >> (64 - s->farLog)) * s->farWays;
}

INLINE void fill(fast_state *s, intptr_t pos)
{
    intptr_t i, d;
    for (i = s->nextNear; i < pos; i++) {
        uint32_t *h = s->head + hash_near(s->src + i);
        d = i + 1 - (intptr_t)*h;
        s->chain[i & 0xFFFF] = (*h == 0 || d > 65535) ? 0 : (uint16_t)d;
        *h = (uint32_t)(i + 1);
    }
    s->nextNear = i;
    for (i = s->nextFar; i < pos; i += s->farStep) {
        uint32_t *b = bucket(s, s->src + i);
        for (intptr_t k = s->farWays - 1; k > 0; k--)
            b[k] = b[k - 1];
        b[0] = (uint32_t)(i + 1);
    }
    s->nextFar = i;
}

INLINE best_t find(fast_state *s, intptr_t pos)
{
    const uint8_t *src = s->src, *cur = src + pos;
    intptr_t limit = s->n - pos, blen = 3, at, l, d, sc;
    best_t b = {0, 0, 0};
    if (limit > FAST_MAXLEN)
        limit = FAST_MAXLEN;
    if (s->rep <= pos && read16(cur) == read16(cur - s->rep)) {
        b.len = extend(cur, cur - s->rep, 2, limit);
        b.dist = s->rep;
        b.score = s->rate * b.len - REP_COST;
        if (b.len >= s->enough)
            return b;
    }
    fill(s, pos);
    uint32_t first = read32(cur);
    at = (intptr_t)s->head[hash_near(cur)] - 1;
    for (intptr_t t = s->depth; t > 0 && at >= 0 && pos - at <= 65535; t--) {
        /* (at >= pos: put there while looking ahead) */
        if (at < pos && read32(src + at + blen - 3) == read32(cur + blen - 3) && read32(src + at) == first) {
            l = extend(cur, src + at, 4, limit);
            if (l > blen) {
                blen = l;
                sc = s->rate * l - NEAR_COST;
                if (b.len == 0 || sc > b.score) {
                    b.len = l; b.dist = pos - at; b.score = sc;
                }
                if (l >= s->enough || l + 1 >= limit)
                    break;
            }
        }
        d = s->chain[at & 0xFFFF];
        if (d == 0)
            break;
        at -= d;
    }
    const uint32_t *f = bucket(s, cur);
    for (intptr_t k = 0; k < s->farWays; k++) {
        at = (intptr_t)f[k] - 1;
        d = pos - at;
        if (at < 0 || d >= s->window)
            break;
        if (d <= 0 || read32(src + at) != first)
            continue;
        l = extend(cur, src + at, 4, limit);
        if (d > NEAR_MAX && l < s->minFar)
            continue;
        sc = s->rate * l - (d > NEAR_MAX ? s->farCost : NEAR_COST);
        if (b.len == 0 || sc > b.score) {
            b.len = l; b.dist = d; b.score = sc;
        }
    }
    return b;
}

/* 1: the sequences are full, call again; 0: done */
int32_t sylzcw_fast(fast_state *s)
{
    const uint8_t *src = s->src;
    intptr_t pos = s->pos, end = s->n - FAST_TAIL, m, ll;
    while (pos < end) {
        if (s->seq == s->seqEnd) {
            s->pos = pos;
            return 1;
        }
        best_t b = find(s, pos);
        if (b.len == 0) {
            pos += 1 + ((pos - s->anchor) >> s->accel);
            continue;
        }
        for (intptr_t d = 1; d <= s->lazy && b.len < s->enough && pos + d < end; d++) {
            best_t c = find(s, pos + d);
            if (c.len && c.score + (s->rate - LIT_COST) * d > b.score) {
                b = c;
                pos += d;
                d = 0;
            }
        }
        m = pos - b.dist;
        while (pos > s->anchor && m > 0 && src[pos - 1] == src[m - 1]) {
            pos--; m--; b.len++;
        }
        ll = pos - s->anchor;
        s->seq->ll = (int32_t)ll;
        s->seq->ml = (int32_t)b.len;
        s->seq->dist = (int32_t)b.dist;
        s->seq++;
        for (intptr_t i = 0; i < ll; i += 16)
            copy16(s->lit + i, src + s->anchor + i);
        s->lit += ll;
        pos += b.len;
        s->anchor = pos;
        s->rep = b.dist;
    }
    s->pos = pos;
    return 0;
}
