// fastcord's wrapper over Cisco's hash-sigs (vendor/hash-sigs, README.md): one LMS tree, LMS_SHA256_N32_H10 with
// LMOTS_SHA256_N32_W8 (RFC 8554), plus the durable state file group chains sign from (FEDERATED.md 16.5). Bound in
// src/crypto.
//
// hash-sigs calls its update function with the private key, whose first 8 bytes are the index of the next unreserved
// leaf, before it makes any signature that needs a new reservation, and fails the signature if the function fails.
// The update function here is a durable write of the whole state file, so with an autoreserve of 15 a state
// file always holds an index at least 16 leaves past the last one signed, and a restart resumes there.
//
// The wire form is RFC 8554's own: a 56-byte public key (LMS type, LM-OTS type, I, K) and a 1,452-byte signature.
// hash-sigs wraps both in HSS (a level count in front), which this file adds and strips.
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <openssl/sha.h>
#ifdef _WIN32
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#else
#include <fcntl.h>
#include <unistd.h>
#endif
#include "hss.h"

#define FC_LMS_PUBLIC_BYTES 56
#define FC_LMS_SIGNATURE_BYTES 1452
#define FC_LMS_KEY_MAX 64
#define FC_LMS_AUX_MAX 4096
#define FC_LMS_FILE_MAX (8 + 32 + 16 + 4 + FC_LMS_KEY_MAX + 4 + FC_LMS_AUX_MAX + 32)
#define FC_LMS_RESERVE 16

static const unsigned char FC_LMS_MAGIC[8] = {'F', 'C', 'L', 'M', 'S', 1, 0, 0};

typedef struct {
    char *path;
    unsigned char install[32];
    unsigned char chain[16];
    unsigned char key[FC_LMS_KEY_MAX];
    uint32_t key_len;
    unsigned char aux[FC_LMS_AUX_MAX];
    uint32_t aux_len;
    uint32_t next; // The leaf the next signature will use, once known.
    struct hss_working_key *w;
} fc_lms;

// Fault injection for the crash-safety tests: the fail_at-th step of the durable write fails, standing for a
// crash at that point; every step before it has happened. 0 is off.
static int fc_lms_fail_at;
static int fc_lms_step_count;
void fc_lms_set_fault(int fail_at) { fc_lms_fail_at = fail_at; fc_lms_step_count = 0; }
int fc_lms_steps(void) { return fc_lms_step_count; }
#define STEP() (++fc_lms_step_count != fc_lms_fail_at)

static void fc_lms_wipe(void *p, size_t n) {
    volatile unsigned char *v = (volatile unsigned char *)p;
    while (n--) *v++ = 0;
}

// Writes the file atomically and durably: a temporary file beside it, flushed, renamed over it with write-through,
// then the folder flushed. Returns 1 only when the new file is on disk.
static int fc_lms_durable_write(const char *path, const unsigned char *data, size_t n) {
    size_t pl = strlen(path);
    char *tmp = (char *)malloc(pl + 5);
    if (!tmp) return 0;
    memcpy(tmp, path, pl);
    memcpy(tmp + pl, ".tmp", 5);
    int ok = 0;
#ifdef _WIN32
    wchar_t wp[1024], wt[1030];
    if (MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, path, -1, wp, 1024) <= 0 || MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, tmp, -1, wt, 1030) <= 0) goto done;
    HANDLE f = INVALID_HANDLE_VALUE;
    if (!STEP()) goto done;
    f = CreateFileW(wt, GENERIC_WRITE, 0, NULL, CREATE_ALWAYS, FILE_ATTRIBUTE_NORMAL, NULL);
    if (f == INVALID_HANDLE_VALUE) goto done;
    DWORD got = 0;
    if (!STEP() || !WriteFile(f, data, (DWORD)n, &got, NULL) || got != n) { CloseHandle(f); goto done; }
    if (!STEP() || !FlushFileBuffers(f)) { CloseHandle(f); goto done; }
    if (!STEP()) { CloseHandle(f); goto done; }
    if (!CloseHandle(f)) goto done;
    if (!STEP() || !MoveFileExW(wt, wp, MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH)) goto done;
    // Flushing a folder is best effort on Windows: the write-through rename above is what NTFS promises.
    if (!STEP()) goto done;
    wchar_t *slash = wp + wcslen(wp);
    while (slash > wp && slash[-1] != L'\\' && slash[-1] != L'/') slash--;
    if (slash > wp) {
        wchar_t keep = *slash;
        *slash = 0;
        HANDLE d = CreateFileW(wp, GENERIC_WRITE, FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, NULL, OPEN_EXISTING, FILE_FLAG_BACKUP_SEMANTICS, NULL);
        *slash = keep;
        if (d != INVALID_HANDLE_VALUE) { FlushFileBuffers(d); CloseHandle(d); }
    }
    ok = 1;
#else
    if (!STEP()) goto done;
    int f = open(tmp, O_WRONLY | O_CREAT | O_TRUNC, 0600);
    if (f < 0) goto done;
    size_t off = 0;
    if (!STEP()) { close(f); goto done; }
    while (off < n) {
        ssize_t w = write(f, data + off, n - off);
        if (w <= 0) { close(f); goto done; }
        off += (size_t)w;
    }
    if (!STEP()) { close(f); goto done; }
#ifdef __APPLE__
    if (fcntl(f, F_FULLFSYNC) != 0 && fsync(f) != 0) { close(f); goto done; }
#else
    if (fsync(f) != 0) { close(f); goto done; }
#endif
    if (!STEP()) { close(f); goto done; }
    if (close(f) != 0) goto done;
    if (!STEP() || rename(tmp, path) != 0) goto done;
    if (!STEP()) goto done;
    {
        char *dir = (char *)malloc(pl + 2);
        if (!dir) goto done;
        memcpy(dir, path, pl + 1);
        char *slash = strrchr(dir, '/');
        if (slash) { if (slash == dir) slash[1] = 0; else *slash = 0; } else { dir[0] = '.'; dir[1] = 0; }
        int d = open(dir, O_RDONLY);
        free(dir);
        if (d < 0) goto done;
        int r = fsync(d);
        close(d);
        if (r != 0) goto done;
    }
    ok = 1;
#endif
done:
    free(tmp);
    return ok;
}

static void fc_lms_hash(const unsigned char *data, size_t n, unsigned char out[32]) {
    SHA256_CTX c;
    SHA256_Init(&c);
    SHA256_Update(&c, data, n);
    SHA256_Final(out, &c);
}

static void put32(unsigned char *p, uint32_t v) { p[0] = (unsigned char)v; p[1] = (unsigned char)(v >> 8); p[2] = (unsigned char)(v >> 16); p[3] = (unsigned char)(v >> 24); }
static uint32_t get32(const unsigned char *p) { return (uint32_t)p[0] | (uint32_t)p[1] << 8 | (uint32_t)p[2] << 16 | (uint32_t)p[3] << 24; }

// The state file: magic, installation ID, chain ID, the private key, the aux data, then SHA-256 of all of it.
static int fc_lms_save(fc_lms *h) {
    unsigned char buf[FC_LMS_FILE_MAX];
    size_t at = 0;
    memcpy(buf + at, FC_LMS_MAGIC, 8); at += 8;
    memcpy(buf + at, h->install, 32); at += 32;
    memcpy(buf + at, h->chain, 16); at += 16;
    put32(buf + at, h->key_len); at += 4;
    memcpy(buf + at, h->key, FC_LMS_KEY_MAX); at += FC_LMS_KEY_MAX;
    put32(buf + at, h->aux_len); at += 4;
    memcpy(buf + at, h->aux, h->aux_len); at += h->aux_len;
    fc_lms_hash(buf, at, buf + at); at += 32;
    int ok = fc_lms_durable_write(h->path, buf, at);
    fc_lms_wipe(buf, sizeof buf);
    return ok;
}

// hash-sigs's update function: it hands over the live private key (its first 8 bytes are what changed).
static bool fc_lms_update(unsigned char *private_key, size_t len, void *context) {
    fc_lms *h = (fc_lms *)context;
    if (len > FC_LMS_KEY_MAX) return false;
    size_t n = h->key_len ? h->key_len : len;
    if (n > FC_LMS_KEY_MAX) return false;
    unsigned char old[FC_LMS_KEY_MAX];
    memcpy(old, h->key, FC_LMS_KEY_MAX);
    uint32_t old_len = h->key_len;
    memcpy(h->key, private_key, n);
    h->key_len = (uint32_t)n;
    if (h->path[0] && !fc_lms_save(h)) { memcpy(h->key, old, FC_LMS_KEY_MAX); h->key_len = old_len; fc_lms_wipe(old, sizeof old); return false; }
    fc_lms_wipe(old, sizeof old);
    return true;
}

static bool fc_lms_read(unsigned char *private_key, size_t len, void *context) {
    fc_lms *h = (fc_lms *)context;
    if (len > h->key_len) return false;
    memcpy(private_key, h->key, len);
    return true;
}

static bool fc_lms_random(void *out, size_t n) {
    extern void fc_rand_bytes(void *out, size_t n);
    fc_rand_bytes(out, n);
    return true;
}

static void fc_lms_free(fc_lms *h) {
    if (!h) return;
    if (h->w) hss_free_working_key(h->w);
    free(h->path);
    fc_lms_wipe(h, sizeof *h);
    free(h);
}

static fc_lms *fc_lms_new(const char *path, const unsigned char install[32], const unsigned char chain[16]) {
    fc_lms *h = (fc_lms *)calloc(1, sizeof *h);
    if (!h) return NULL;
    size_t n = strlen(path);
    h->path = (char *)malloc(n + 1);
    if (!h->path) { free(h); return NULL; }
    memcpy(h->path, path, n + 1);
    memcpy(h->install, install, 32);
    memcpy(h->chain, chain, 16);
    return h;
}

static const param_set_t FC_LMS_TYPE[1] = { LMS_SHA256_N32_H10 };
static const param_set_t FC_LMS_OTS[1] = { LMOTS_SHA256_N32_W8 };
#define FC_LMS_MEMORY 0

static int fc_lms_load_working(fc_lms *h) {
    h->w = hss_load_private_key(fc_lms_read, h, FC_LMS_MEMORY, h->aux_len ? h->aux : NULL, h->aux_len, NULL);
    if (!h->w) return 0;
    hss_set_autoreserve(h->w, FC_LMS_RESERVE - 1, NULL);
    return 1;
}

// fc_lms_generate makes a chain's key and writes its state file, which must not exist yet. pub gets the 56-byte LMS
// public key. Takes seconds (a tree of 1,024 one-time keys). Returns the open handle, or NULL.
void *fc_lms_generate(const char *path, const unsigned char install[32], const unsigned char chain[16], unsigned char pub[FC_LMS_PUBLIC_BYTES]) {
    fc_lms *h = fc_lms_new(path, install, chain);
    if (!h) return NULL;
    unsigned char hpub[4 + FC_LMS_PUBLIC_BYTES];
    size_t aux_len = hss_get_aux_data_len(FC_LMS_AUX_MAX, 1, FC_LMS_TYPE, FC_LMS_OTS);
    if (aux_len > FC_LMS_AUX_MAX) aux_len = FC_LMS_AUX_MAX;
    // The first update call (the new key) only fills h->key: the file is written once the aux data is there too.
    char *keep = h->path;
    char empty[1] = {0};
    h->path = empty;
    bool ok = hss_generate_private_key(fc_lms_random, 1, FC_LMS_TYPE, FC_LMS_OTS, fc_lms_update, h, hpub, sizeof hpub, h->aux, aux_len, NULL);
    h->path = keep;
    h->aux_len = (uint32_t)aux_len;
    if (!ok || !fc_lms_save(h) || !fc_lms_load_working(h)) { fc_lms_free(h); return NULL; }
    memcpy(pub, hpub + 4, FC_LMS_PUBLIC_BYTES);
    fc_lms_wipe(hpub, sizeof hpub);
    h->next = 0;
    return h;
}

// fc_lms_open resumes a chain from its state file, at the index the file reserved. It never resets a state it
// can't use. Returns the handle, or NULL with *err: 1 no file, 2 unreadable or altered, 3 another installation's,
// 4 another chain's, 5 used up.
void *fc_lms_open(const char *path, const unsigned char install[32], const unsigned char chain[16], int *err) {
    int dummy;
    if (!err) err = &dummy;
    *err = 2;
    FILE *f = fopen(path, "rb");
    if (!f) { *err = 1; return NULL; }
    unsigned char buf[FC_LMS_FILE_MAX + 1];
    size_t n = fread(buf, 1, sizeof buf, f);
    fclose(f);
    if (n < 8 + 32 + 16 + 4 + FC_LMS_KEY_MAX + 4 + 32 || n > FC_LMS_FILE_MAX) return NULL;
    unsigned char sum[32];
    fc_lms_hash(buf, n - 32, sum);
    if (memcmp(sum, buf + n - 32, 32) != 0 || memcmp(buf, FC_LMS_MAGIC, 8) != 0) return NULL;
    size_t at = 8;
    if (memcmp(buf + at, install, 32) != 0) { *err = 3; return NULL; }
    at += 32;
    if (memcmp(buf + at, chain, 16) != 0) { *err = 4; return NULL; }
    at += 16;
    uint32_t key_len = get32(buf + at); at += 4;
    if (key_len < 16 || key_len > FC_LMS_KEY_MAX) return NULL;
    fc_lms *h = fc_lms_new(path, install, chain);
    if (!h) return NULL;
    memcpy(h->key, buf + at, FC_LMS_KEY_MAX); at += FC_LMS_KEY_MAX;
    h->key_len = key_len;
    uint32_t aux_len = get32(buf + at); at += 4;
    if (aux_len > FC_LMS_AUX_MAX || at + aux_len + 32 != n) { fc_lms_free(h); return NULL; }
    memcpy(h->aux, buf + at, aux_len);
    h->aux_len = aux_len;
    fc_lms_wipe(buf, sizeof buf);
    // The counter is 8 bytes big-endian; a used-up key's file holds 0xff throughout.
    uint32_t next = (uint32_t)h->key[4] << 24 | (uint32_t)h->key[5] << 16 | (uint32_t)h->key[6] << 8 | (uint32_t)h->key[7];
    if (next >= 1024 || h->key[0] || h->key[1] || h->key[2] || h->key[3]) { *err = 5; fc_lms_free(h); return NULL; }
    h->next = next;
    if (!fc_lms_load_working(h)) { fc_lms_free(h); return NULL; }
    *err = 0;
    return h;
}

void fc_lms_close(void *p) { fc_lms_free((fc_lms *)p); }

// The leaf the next signature will use (a restart skips to the reserved index, so it may jump by up to 15).
unsigned fc_lms_next(void *p) { return ((fc_lms *)p)->next; }

// fc_lms_sign writes a 1,452-byte signature of msg. The leaf is reserved on disk before this returns a signature.
// Returns 0 when the state couldn't be written (no signature exists) or the key is used up.
int fc_lms_sign(void *p, const unsigned char *msg, size_t n, unsigned char sig[FC_LMS_SIGNATURE_BYTES]) {
    fc_lms *h = (fc_lms *)p;
    unsigned char hsig[4 + FC_LMS_SIGNATURE_BYTES];
    if (hss_get_signature_len_from_working_key(h->w) != sizeof hsig) return 0;
    if (!hss_generate_signature(h->w, fc_lms_update, h, msg, n, hsig, sizeof hsig, NULL)) return 0;
    memcpy(sig, hsig + 4, FC_LMS_SIGNATURE_BYTES);
    h->next = ((uint32_t)sig[0] << 24 | (uint32_t)sig[1] << 16 | (uint32_t)sig[2] << 8 | (uint32_t)sig[3]) + 1;
    return 1;
}

// fc_lms_verify checks a signature under this file's parameter set only. Takes untrusted input.
int fc_lms_verify(const unsigned char pub[FC_LMS_PUBLIC_BYTES], const unsigned char *msg, size_t n, const unsigned char *sig, size_t sig_len) {
    static const unsigned char types[8] = {0, 0, 0, 6, 0, 0, 0, 4};
    if (sig_len != FC_LMS_SIGNATURE_BYTES || memcmp(pub, types, 8) != 0) return 0;
    unsigned char hpub[4 + FC_LMS_PUBLIC_BYTES] = {0, 0, 0, 1};
    memcpy(hpub + 4, pub, FC_LMS_PUBLIC_BYTES);
    unsigned char hsig[4 + FC_LMS_SIGNATURE_BYTES] = {0};
    memcpy(hsig + 4, sig, FC_LMS_SIGNATURE_BYTES);
    return hss_validate_signature(hpub, msg, n, hsig, sizeof hsig, NULL) ? 1 : 0;
}

// fc_hss_verify is hash-sigs's verifier as it is, for RFC 8554's test vectors.
int fc_hss_verify(const unsigned char *pub, const unsigned char *msg, size_t n, const unsigned char *sig, size_t sig_len) {
    return hss_validate_signature(pub, msg, n, sig, sig_len, NULL) ? 1 : 0;
}
