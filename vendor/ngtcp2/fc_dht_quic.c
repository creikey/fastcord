// fc_dht_quic.c: plain QUIC connections for the DHT (src/dht), client and server, one request and one response
// per connection (a bidirectional stream the client opens, ended by FIN in each direction). It owns every
// ngtcp2 and BoringSSL object; Jai owns the UDP socket, threads and timing and calls these functions from one
// thread per object (a server table, or a client connection). Addresses are IPv4 only for now.
//
// There is no HTTP/3 and no Chrome shaping here: TLS 1.3 under ALPN fc-dht/1, peers never checked against a
// CA. The client records the BLAKE3 hash of the server's leaf certificate (fc_dq_peer_pin) for the DHT to
// check against the server's authority log (FEDERATED.md 16.6); the server asks for no client certificate.
#ifdef _WIN32
#define WIN32_LEAN_AND_MEAN
#include <winsock2.h>
#include <ws2tcpip.h>
#else
#include <netinet/in.h>
#include <sys/socket.h>
#endif
#include <stdlib.h>
#include <string.h>

#include <ngtcp2/ngtcp2.h>
#include <ngtcp2/ngtcp2_crypto.h>
#include <ngtcp2/ngtcp2_crypto_boringssl.h>
#include <openssl/pool.h>
#include <openssl/rand.h>
#include <openssl/ssl.h>

void fc_blake3(const void *p, uint64_t n, uint8_t *out);

#define FC_DQ_ALPN "\x08" "fc-dht/1" // Length-prefixed, as BoringSSL wants it: nine bytes.
#define FC_DQ_MAX_MESSAGE (80 * 1024) // A message and a little more: the DHT's cap is 64 KiB of value.
#define FC_DQ_MAX_CONNS 64
#define FC_DQ_CID_LEN 8

typedef struct fc_dq {
    ngtcp2_conn *conn;
    SSL *ssl;
    ngtcp2_crypto_conn_ref ref;
    ngtcp2_path_storage ps;
    ngtcp2_ccerr ccerr;
    int server, failed, drained;
    ngtcp2_cid scid, odcid;
    uint8_t ip[4];
    int port;
    uint8_t *in;
    size_t inn;
    int in_fin;
    int64_t in_stream;
    uint8_t *out;
    size_t outn, off;
    int out_fin, out_sent;
    int64_t out_stream;
    uint8_t pin[32];
    int have_pin;
} fc_dq;

typedef struct fc_dqs {
    SSL_CTX *ctx;
    fc_dq *c[FC_DQ_MAX_CONNS];
} fc_dqs;

static void put_addr4(ngtcp2_sockaddr_union *u, ngtcp2_socklen *len, const uint8_t *ip, int port) {
    memset(u, 0, sizeof *u);
    u->in.sin_family = AF_INET;
    memcpy(&u->in.sin_addr, ip, 4);
    uint8_t *pp = (uint8_t *)&u->in.sin_port;
    pp[0] = (uint8_t)(port >> 8);
    pp[1] = (uint8_t)port;
    *len = sizeof u->in;
}

static void rand_cb(uint8_t *dest, size_t n, const ngtcp2_rand_ctx *ctx) {
    (void)ctx;
    RAND_bytes(dest, n);
}

static int new_cid(ngtcp2_conn *conn, ngtcp2_cid *cid, uint8_t *token, size_t cidlen, void *user) {
    (void)conn, (void)user;
    cid->datalen = cidlen;
    return RAND_bytes(cid->data, cidlen) == 1 && RAND_bytes(token, NGTCP2_STATELESS_RESET_TOKENLEN) == 1 ? 0 : NGTCP2_ERR_CALLBACK_FAILURE;
}

static ngtcp2_conn *get_conn(ngtcp2_crypto_conn_ref *ref) { return ((fc_dq *)ref->user_data)->conn; }

static int recv_stream_data(ngtcp2_conn *conn, uint32_t flags, int64_t id, uint64_t offset, const uint8_t *p, size_t n, void *user, void *sud) {
    fc_dq *q = user;
    (void)conn, (void)sud, (void)offset;
    // One stream per connection: a second stream, or more than a message, ends the connection.
    if ((q->in_stream >= 0 && q->in_stream != id) || q->inn + n > FC_DQ_MAX_MESSAGE) return NGTCP2_ERR_CALLBACK_FAILURE;
    q->in_stream = id;
    if (n) {
        if (!q->in && !(q->in = malloc(FC_DQ_MAX_MESSAGE))) return NGTCP2_ERR_CALLBACK_FAILURE;
        memcpy(q->in + q->inn, p, n);
        q->inn += n;
    }
    if (flags & NGTCP2_STREAM_DATA_FLAG_FIN) q->in_fin = 1;
    return 0;
}

static void settings_and_params(ngtcp2_settings *s, ngtcp2_transport_params *p, uint64_t now) {
    ngtcp2_settings_default(s);
    s->initial_ts = now;
    s->handshake_timeout = 10 * NGTCP2_SECONDS;
    ngtcp2_transport_params_default(p);
    p->max_idle_timeout = 10 * NGTCP2_SECONDS;
    p->initial_max_data = 4 * FC_DQ_MAX_MESSAGE;
    p->initial_max_stream_data_bidi_local = FC_DQ_MAX_MESSAGE;
    p->initial_max_stream_data_bidi_remote = FC_DQ_MAX_MESSAGE;
    p->initial_max_streams_bidi = 1;
    p->initial_max_streams_uni = 0;
}

static enum ssl_verify_result_t keep_pin(SSL *ssl, uint8_t *alert) {
    (void)alert;
    fc_dq *q = ((ngtcp2_crypto_conn_ref *)SSL_get_app_data(ssl))->user_data;
    const STACK_OF(CRYPTO_BUFFER) *chain = SSL_get0_peer_certificates(ssl);
    if (!chain || sk_CRYPTO_BUFFER_num(chain) < 1) return ssl_verify_invalid;
    CRYPTO_BUFFER *leaf = sk_CRYPTO_BUFFER_value(chain, 0);
    fc_blake3(CRYPTO_BUFFER_data(leaf), CRYPTO_BUFFER_len(leaf), q->pin);
    q->have_pin = 1;
    return ssl_verify_ok;
}

// fc_dq_client_ctx makes the client's TLS context, once per process: TLS 1.3, QUIC, and certificates
// recorded rather than checked.
SSL_CTX *fc_dq_client_ctx(void) {
    SSL_CTX *ctx = SSL_CTX_new(TLS_method());
    if (!ctx) return NULL;
    if (SSL_CTX_set_min_proto_version(ctx, TLS1_3_VERSION) != 1 || SSL_CTX_set_max_proto_version(ctx, TLS1_3_VERSION) != 1 ||
        ngtcp2_crypto_boringssl_configure_client_context(ctx) != 0) {
        SSL_CTX_free(ctx);
        return NULL;
    }
    SSL_CTX_set_custom_verify(ctx, SSL_VERIFY_PEER, keep_pin);
    return ctx;
}

void fc_dq_del(fc_dq *q) {
    if (!q) return;
    ngtcp2_conn_del(q->conn);
    SSL_free(q->ssl);
    free(q->in);
    free(q->out);
    free(q);
}

static const ngtcp2_callbacks client_cb = {
    .client_initial = ngtcp2_crypto_client_initial_cb,
    .recv_crypto_data = ngtcp2_crypto_recv_crypto_data_cb,
    .encrypt = ngtcp2_crypto_encrypt_cb,
    .decrypt = ngtcp2_crypto_decrypt_cb,
    .hp_mask = ngtcp2_crypto_hp_mask_cb,
    .recv_stream_data = recv_stream_data,
    .recv_retry = ngtcp2_crypto_recv_retry_cb,
    .rand = rand_cb,
    .update_key = ngtcp2_crypto_update_key_cb,
    .delete_crypto_aead_ctx = ngtcp2_crypto_delete_crypto_aead_ctx_cb,
    .delete_crypto_cipher_ctx = ngtcp2_crypto_delete_crypto_cipher_ctx_cb,
    .version_negotiation = ngtcp2_crypto_version_negotiation_cb,
    .get_new_connection_id = new_cid,
    .get_path_challenge_data2 = ngtcp2_crypto_get_path_challenge_data2_cb,
};

static const ngtcp2_callbacks server_cb = {
    .recv_client_initial = ngtcp2_crypto_recv_client_initial_cb,
    .recv_crypto_data = ngtcp2_crypto_recv_crypto_data_cb,
    .encrypt = ngtcp2_crypto_encrypt_cb,
    .decrypt = ngtcp2_crypto_decrypt_cb,
    .hp_mask = ngtcp2_crypto_hp_mask_cb,
    .recv_stream_data = recv_stream_data,
    .rand = rand_cb,
    .update_key = ngtcp2_crypto_update_key_cb,
    .delete_crypto_aead_ctx = ngtcp2_crypto_delete_crypto_aead_ctx_cb,
    .delete_crypto_cipher_ctx = ngtcp2_crypto_delete_crypto_cipher_ctx_cb,
    .get_new_connection_id = new_cid,
    .get_path_challenge_data2 = ngtcp2_crypto_get_path_challenge_data2_cb,
};

static fc_dq *dq_new(SSL_CTX *ctx, int server, const uint8_t *ip, int port) {
    fc_dq *q = calloc(1, sizeof *q);
    if (!q) return NULL;
    q->server = server;
    q->in_stream = q->out_stream = -1;
    memcpy(q->ip, ip, 4);
    q->port = port;
    q->ssl = SSL_new(ctx);
    q->ref.get_conn = get_conn;
    q->ref.user_data = q;
    ngtcp2_ccerr_default(&q->ccerr);
    if (!q->ssl) {
        free(q);
        return NULL;
    }
    SSL_set_app_data(q->ssl, &q->ref);
    if (server) SSL_set_accept_state(q->ssl);
    else {
        SSL_set_connect_state(q->ssl);
        SSL_set_alpn_protos(q->ssl, (const uint8_t *)FC_DQ_ALPN, 9);
    }
    return q;
}

// fc_dq_client starts a connection to ip:port (4 bytes): the first fc_dq_write produces the Initial.
fc_dq *fc_dq_client(SSL_CTX *ctx, const uint8_t *ip, int port, uint64_t now) {
    fc_dq *q = dq_new(ctx, 0, ip, port);
    if (!q) return NULL;
    ngtcp2_sockaddr_union local, remote;
    ngtcp2_socklen llen, rlen;
    static const uint8_t any[4] = {0};
    put_addr4(&remote, &rlen, ip, port);
    put_addr4(&local, &llen, any, 0);
    ngtcp2_path_storage_init(&q->ps, &local.sa, llen, &remote.sa, rlen, NULL);
    ngtcp2_cid dcid, scid;
    dcid.datalen = 16;
    scid.datalen = FC_DQ_CID_LEN;
    if (RAND_bytes(dcid.data, 16) != 1 || RAND_bytes(scid.data, FC_DQ_CID_LEN) != 1) {
        fc_dq_del(q);
        return NULL;
    }
    ngtcp2_settings s;
    ngtcp2_transport_params p;
    settings_and_params(&s, &p, now);
    p.initial_max_streams_bidi = 0;
    if (ngtcp2_conn_client_new(&q->conn, &dcid, &scid, &q->ps.path, NGTCP2_PROTO_VER_V1, &client_cb, &s, &p, NULL, q)) {
        fc_dq_del(q);
        return NULL;
    }
    ngtcp2_conn_set_tls_native_handle(q->conn, q->ssl);
    return q;
}

// fc_dq_read gives a datagram to a client connection. Negative: the connection is over.
int fc_dq_read(fc_dq *q, const uint8_t *pkt, size_t n, uint64_t now) {
    ngtcp2_pkt_info pi = {0};
    int rv = ngtcp2_conn_read_pkt(q->conn, &q->ps.path, &pi, pkt, n, now);
    if (rv) q->failed = 1;
    return rv;
}

// fc_dq_send queues the message: a client's request (opening the stream once the handshake allows it) or a
// server's response on the request's stream. The bytes are copied and sent with FIN.
int fc_dq_send(fc_dq *q, const uint8_t *p, size_t n) {
    if (q->out || !n || n > FC_DQ_MAX_MESSAGE || (q->server && q->in_stream < 0)) return -1;
    if (!(q->out = malloc(n))) return -1;
    memcpy(q->out, p, n);
    q->outn = n;
    q->off = 0;
    q->out_fin = 1;
    if (q->server) q->out_stream = q->in_stream;
    return 0;
}

// fc_dq_write writes the next datagram into buf (cap at least 1252): its length, 0 when nothing is due, or a
// negative error: the connection is over.
ngtcp2_ssize fc_dq_write(fc_dq *q, uint8_t *buf, size_t cap, uint64_t now) {
    if (q->failed) return NGTCP2_ERR_CLOSING;
    if (q->out && q->out_stream < 0 && !q->server && ngtcp2_conn_get_handshake_completed(q->conn)) {
        int64_t id;
        if (!ngtcp2_conn_open_bidi_stream(q->conn, &id, NULL)) q->out_stream = id;
    }
    ngtcp2_vec vec = {q->out ? q->out + q->off : NULL, q->out ? q->outn - q->off : 0};
    int64_t sid = -1;
    uint32_t flags = 0;
    if (q->out && q->out_stream >= 0 && !q->out_sent) {
        sid = q->out_stream;
        if (q->out_fin) flags |= NGTCP2_WRITE_STREAM_FLAG_FIN;
    }
    ngtcp2_ssize wd = -1;
    ngtcp2_ssize n = ngtcp2_conn_writev_stream(q->conn, NULL, NULL, buf, cap, &wd, flags, sid, &vec, sid >= 0 && vec.len ? 1 : 0, now);
    if (n == NGTCP2_ERR_STREAM_DATA_BLOCKED || n == NGTCP2_ERR_STREAM_SHUT_WR) return 0;
    if (n < 0) {
        q->failed = 1;
        return n;
    }
    if (wd > 0) q->off += (size_t)wd;
    if (sid >= 0 && q->off == q->outn && wd >= 0) q->out_sent = 1;
    return n;
}

uint64_t fc_dq_expiry(fc_dq *q) { return ngtcp2_conn_get_expiry(q->conn); }

int fc_dq_expire(fc_dq *q, uint64_t now) {
    int rv = ngtcp2_conn_handle_expiry(q->conn, now);
    if (rv) q->failed = 1;
    return rv;
}

// fc_dq_close_packet writes the datagram that closes the connection; 0 when none may be sent.
ngtcp2_ssize fc_dq_close_packet(fc_dq *q, uint8_t *buf, size_t cap, uint64_t now) {
    if (ngtcp2_conn_in_closing_period(q->conn) || ngtcp2_conn_in_draining_period(q->conn)) return 0;
    ngtcp2_ssize n = ngtcp2_conn_write_connection_close(q->conn, NULL, NULL, buf, cap, &q->ccerr, now);
    q->failed = 1;
    return n > 0 ? n : 0;
}

// fc_dq_received is the peer's whole message once its stream ended, else NULL.
const uint8_t *fc_dq_received(fc_dq *q, size_t *n) {
    if (!q->in_fin) return NULL;
    *n = q->inn;
    return q->in;
}

// fc_dq_replied: 1 once a message is queued, so a server answers each request once.
int fc_dq_replied(fc_dq *q) { return q->out != NULL; }

// fc_dq_dead: 1 once nothing more can be exchanged.
int fc_dq_dead(fc_dq *q) {
    return q->failed || ngtcp2_conn_in_closing_period(q->conn) || ngtcp2_conn_in_draining_period(q->conn);
}

// fc_dq_peer_pin copies out the BLAKE3 hash of the server's certificate, 0 before it arrived.
int fc_dq_peer_pin(fc_dq *q, uint8_t *out) {
    if (!q->have_pin) return 0;
    memcpy(out, q->pin, 32);
    return 1;
}

int fc_dq_peer(fc_dq *q, uint8_t *ip) {
    memcpy(ip, q->ip, 4);
    return q->port;
}

// ---- The server. ----

// fc_dqs_new makes a server table on ctx, a TLS context with the node's certificate (src/tls server_ctx).
fc_dqs *fc_dqs_new(SSL_CTX *ctx) {
    if (ngtcp2_crypto_boringssl_configure_server_context(ctx) != 0) return NULL;
    fc_dqs *s = calloc(1, sizeof *s);
    if (s) s->ctx = ctx;
    return s;
}

void fc_dqs_del(fc_dqs *s) {
    if (!s) return;
    for (int i = 0; i < FC_DQ_MAX_CONNS; i++) fc_dq_del(s->c[i]);
    free(s);
}

static fc_dq *accept_conn(fc_dqs *s, const uint8_t *pkt, size_t n, const uint8_t *ip, int port, uint64_t now) {
    ngtcp2_pkt_hd hd;
    if (ngtcp2_accept(&hd, pkt, n) != 0) return NULL;
    int slot = -1;
    for (int i = 0; i < FC_DQ_MAX_CONNS && slot < 0; i++) if (!s->c[i]) slot = i;
    if (slot < 0) return NULL;
    fc_dq *q = dq_new(s->ctx, 1, ip, port);
    if (!q) return NULL;
    q->odcid = hd.dcid;
    q->scid.datalen = FC_DQ_CID_LEN;
    ngtcp2_sockaddr_union local, remote;
    ngtcp2_socklen llen, rlen;
    static const uint8_t any[4] = {0};
    put_addr4(&remote, &rlen, ip, port);
    put_addr4(&local, &llen, any, 0);
    ngtcp2_path_storage_init(&q->ps, &local.sa, llen, &remote.sa, rlen, NULL);
    ngtcp2_settings st;
    ngtcp2_transport_params p;
    settings_and_params(&st, &p, now);
    p.original_dcid = hd.dcid;
    p.original_dcid_present = 1;
    if (RAND_bytes(q->scid.data, FC_DQ_CID_LEN) != 1 || ngtcp2_conn_server_new(&q->conn, &hd.scid, &q->scid, &q->ps.path, hd.version, &server_cb, &st, &p, NULL, q)) {
        fc_dq_del(q);
        return NULL;
    }
    ngtcp2_conn_set_tls_native_handle(q->conn, q->ssl);
    s->c[slot] = q;
    return q;
}

// fc_dqs_read routes one datagram from ip:port to its connection (starting one for a new client's Initial)
// and returns it, or NULL when the datagram was dropped.
fc_dq *fc_dqs_read(fc_dqs *s, const uint8_t *ip, int port, const uint8_t *pkt, size_t n, uint64_t now) {
    ngtcp2_version_cid vc;
    if (ngtcp2_pkt_decode_version_cid(&vc, pkt, n, FC_DQ_CID_LEN) != 0) return NULL;
    fc_dq *q = NULL;
    for (int i = 0; i < FC_DQ_MAX_CONNS && !q; i++) {
        fc_dq *c = s->c[i];
        if (!c || c->failed) continue;
        if (vc.dcidlen == c->scid.datalen && !memcmp(vc.dcid, c->scid.data, vc.dcidlen)) q = c;
        else if (vc.dcidlen == c->odcid.datalen && !memcmp(vc.dcid, c->odcid.data, vc.dcidlen)) q = c;
    }
    if (!q && !(q = accept_conn(s, pkt, n, ip, port, now))) return NULL;
    ngtcp2_sockaddr_union remote;
    ngtcp2_socklen rlen;
    put_addr4(&remote, &rlen, ip, port);
    ngtcp2_path path = q->ps.path;
    path.remote.addr = &remote.sa;
    path.remote.addrlen = rlen;
    ngtcp2_pkt_info pi = {0};
    if (ngtcp2_conn_read_pkt(q->conn, &path, &pi, pkt, n, now)) q->failed = 1;
    return q;
}

fc_dq *fc_dqs_at(fc_dqs *s, int i) { return s->c[i]; }
int fc_dqs_size(void) { return FC_DQ_MAX_CONNS; }

// fc_dqs_reap frees every connection that is over, and is called between rounds, never while Jai holds one.
void fc_dqs_reap(fc_dqs *s) {
    for (int i = 0; i < FC_DQ_MAX_CONNS; i++) {
        if (s->c[i] && fc_dq_dead(s->c[i])) {
            fc_dq_del(s->c[i]);
            s->c[i] = NULL;
        }
    }
}
