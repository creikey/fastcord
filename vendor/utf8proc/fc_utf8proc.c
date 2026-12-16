// fastcord's wrapper over utf8proc (unmodified, in this folder), used by src/names for delegation labels.
// It adds three things utf8proc lacks: one call that turns a label into its normal form, the UTS #39 skeleton
// of a label (fc_confusables.h is generated from Unicode's confusables.txt by tools/gen_confusables.py), and a
// coarse script classifier for the mixed-script check. Bound in src/names.
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include "utf8proc.c"
#include "fc_confusables.h"

#define FC_NAME_MAX 1024

// Writes the NFKC_Casefold form of a UTF-8 string (compatibility composition, case folding, default-ignorable
// code points removed) and returns its length, or -1 if the input isn't valid UTF-8, has an unassigned code
// point, or the result doesn't fit.
int64_t fc_name_fold(const uint8_t *in, int64_t n, uint8_t *out, int64_t cap) {
    if (n < 0 || n > FC_NAME_MAX) return -1;
    uint8_t *tmp = NULL;
    utf8proc_ssize_t r = utf8proc_map(in, (utf8proc_ssize_t) n, &tmp, UTF8PROC_STABLE | UTF8PROC_COMPOSE | UTF8PROC_COMPAT | UTF8PROC_CASEFOLD | UTF8PROC_IGNORE | UTF8PROC_REJECTNA);
    if (r < 0) return -1;
    if (r > cap) { free(tmp); return -1; }
    memcpy(out, tmp, (size_t) r);
    free(tmp);
    return r;
}

// The Unicode general category of a code point: UTF8PROC_CATEGORY_LU .. UTF8PROC_CATEGORY_CO.
int32_t fc_name_category(uint32_t cp) {
    return (int32_t) utf8proc_category((utf8proc_int32_t) cp);
}

static int fc_confusable_find(uint32_t cp) {
    int lo = 0, hi = FC_CONFUSABLE_COUNT - 1;
    while (lo <= hi) {
        int mid = (lo + hi) / 2;
        if (fc_confusable_src[mid] == cp) return mid;
        if (fc_confusable_src[mid] < cp) lo = mid + 1; else hi = mid - 1;
    }
    return -1;
}

// Writes the skeleton of a UTF-8 string (UTS #39: decompose, replace each code point by its prototype,
// decompose again), then folds case and drops combining marks, so look-alike labels get the same skeleton.
// Returns its length, or -1 as fc_name_fold does.
int64_t fc_name_skeleton(const uint8_t *in, int64_t n, uint8_t *out, int64_t cap) {
    if (n < 0 || n > FC_NAME_MAX) return -1;
    uint8_t *d1 = NULL;
    utf8proc_ssize_t r1 = utf8proc_map(in, (utf8proc_ssize_t) n, &d1, UTF8PROC_STABLE | UTF8PROC_DECOMPOSE | UTF8PROC_COMPAT | UTF8PROC_CASEFOLD | UTF8PROC_IGNORE | UTF8PROC_REJECTNA);
    if (r1 < 0) return -1;
    uint8_t *mapped = (uint8_t *) malloc((size_t) r1 * 18 * 4 + 4);
    if (!mapped) { free(d1); return -1; }
    size_t m = 0;
    for (utf8proc_ssize_t i = 0; i < r1;) {
        utf8proc_int32_t cp;
        utf8proc_ssize_t k = utf8proc_iterate(d1 + i, r1 - i, &cp);
        if (k <= 0) { free(d1); free(mapped); return -1; }
        i += k;
        int at = fc_confusable_find((uint32_t) cp);
        if (at < 0) {
            m += (size_t) utf8proc_encode_char(cp, mapped + m);
        } else {
            for (unsigned j = fc_confusable_at[at]; j < fc_confusable_at[at + 1]; j++) m += (size_t) utf8proc_encode_char((utf8proc_int32_t) fc_confusable_pool[j], mapped + m);
        }
    }
    free(d1);
    uint8_t *d2 = NULL;
    utf8proc_ssize_t r2 = utf8proc_map(mapped, (utf8proc_ssize_t) m, &d2, UTF8PROC_STABLE | UTF8PROC_DECOMPOSE | UTF8PROC_COMPAT | UTF8PROC_CASEFOLD | UTF8PROC_IGNORE | UTF8PROC_STRIPMARK | UTF8PROC_REJECTNA);
    free(mapped);
    if (r2 < 0) return -1;
    if (r2 > cap) { free(d2); return -1; }
    memcpy(out, d2, (size_t) r2);
    free(d2);
    return r2;
}

// Checks a folded label code point by code point: 0 if it is fine, 1 if it isn't valid UTF-8, 2 for a code point
// no label may hold (unassigned, a control, format or private-use one, any space or separator, or the path
// separator '/'), and 3 for a label that starts with a combining mark.
int32_t fc_name_check(const uint8_t *s, int64_t n) {
    for (int64_t i = 0; i < n;) {
        utf8proc_int32_t cp;
        utf8proc_ssize_t k = utf8proc_iterate(s + i, (utf8proc_ssize_t) (n - i), &cp);
        if (k <= 0) return 1;
        int c = utf8proc_category(cp);
        if (cp == '/' || c == UTF8PROC_CATEGORY_CN || c == UTF8PROC_CATEGORY_ZS || c == UTF8PROC_CATEGORY_ZL || c == UTF8PROC_CATEGORY_ZP ||
            c == UTF8PROC_CATEGORY_CC || c == UTF8PROC_CATEGORY_CF || c == UTF8PROC_CATEGORY_CS || c == UTF8PROC_CATEGORY_CO) return 2;
        if (i == 0 && (c == UTF8PROC_CATEGORY_MN || c == UTF8PROC_CATEGORY_MC || c == UTF8PROC_CATEGORY_ME)) return 3;
        i += k;
    }
    return 0;
}

// A bit per script (fc_name_script, except 0) that appears in a label.
int32_t fc_name_scripts(const uint8_t *s, int64_t n);

// A coarse script: 0 for the common ones (ASCII digits and punctuation, symbols), 1 Latin, 2 Greek, 3 Cyrillic,
// 4 Armenian, 5 Hebrew, 6 Arabic, 7 Han, kana and Hangul together, 8 anything else. Only the mixed-script check
// uses it, so ranges are blocks, not the Script property.
int32_t fc_name_script(uint32_t cp) {
    if (cp < 0x80) return ((cp >= 'a' && cp <= 'z') || (cp >= 'A' && cp <= 'Z')) ? 1 : 0;
    if (cp < 0x250 || (cp >= 0x1E00 && cp <= 0x1EFF) || (cp >= 0x2C60 && cp <= 0x2C7F) || (cp >= 0xA720 && cp <= 0xA7FF) || (cp >= 0xFF21 && cp <= 0xFF5A)) return cp == 0xD7 || cp == 0xF7 || cp < 0xC0 ? 0 : 1;
    if (cp >= 0x300 && cp <= 0x36F) return 0;
    if ((cp >= 0x370 && cp <= 0x3FF) || (cp >= 0x1F00 && cp <= 0x1FFF)) return 2;
    if ((cp >= 0x400 && cp <= 0x52F) || (cp >= 0x1C80 && cp <= 0x1C8F) || (cp >= 0x2DE0 && cp <= 0x2DFF) || (cp >= 0xA640 && cp <= 0xA69F)) return 3;
    if (cp >= 0x530 && cp <= 0x58F) return 4;
    if (cp >= 0x590 && cp <= 0x5FF) return 5;
    if ((cp >= 0x600 && cp <= 0x6FF) || (cp >= 0x750 && cp <= 0x77F)) return 6;
    if ((cp >= 0x3040 && cp <= 0x30FF) || (cp >= 0x3400 && cp <= 0x4DBF) || (cp >= 0x4E00 && cp <= 0x9FFF) || (cp >= 0xAC00 && cp <= 0xD7AF) || (cp >= 0x20000 && cp <= 0x2FFFF)) return 7;
    return 8;
}

int32_t fc_name_scripts(const uint8_t *s, int64_t n) {
    int32_t mask = 0;
    for (int64_t i = 0; i < n;) {
        utf8proc_int32_t cp;
        utf8proc_ssize_t k = utf8proc_iterate(s + i, (utf8proc_ssize_t) (n - i), &cp);
        if (k <= 0) return -1;
        int32_t sc = fc_name_script((uint32_t) cp);
        if (sc) mask |= 1 << sc;
        i += k;
    }
    return mask;
}
