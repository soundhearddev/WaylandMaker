// SPDX-License-Identifier: GPL-3.0
//
// wmaker-rdp: an RDP server for wmaker-wl. PROTOTYPE.
//
// It is a separate process on purpose: it parses what arrives from the
// network (libfreerdp), and a bug there must not take the compositor, and
// with it the whole session, down. It talks to wmaker-wl as an ordinary
// Wayland client, over the same protocols wayvnc and grim use:
//
//   screen   ext-image-copy-capture-v1  (one output, shared memory frames)
//   mouse    wlr-virtual-pointer-v1     (absolute motion, buttons, wheel)
//   keys     virtual-keyboard-v1        (evdev key codes)
//
// and speaks RDP to the remote side with FreeRDP 3: TLS plus NLA (CredSSP),
// RemoteFX for the picture. One remote session at a time, like Windows 10/11.
//
// wmaker-wl starts and stops it (config.lua `rdp`, the `rdp_toggle` command).
// It can also be run by hand:
//
//   wmaker-rdp --add-user NAME     create / change a login (asks for a password)
//   wmaker-rdp --fingerprint       print the SHA-256 of the server certificate
//   wmaker-rdp [--listen ADDR] [--port N] [--output NAME]   serve
//
// Single threaded: one poll() loop over the Wayland socket, the listener and
// the one peer.

#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <signal.h>
#include <stdarg.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <termios.h>
#include <time.h>
#include <unistd.h>

#include <wayland-client.h>
#include <xkbcommon/xkbcommon.h>

#include <openssl/evp.h>
#include <openssl/pem.h>
#include <openssl/rsa.h>
#include <openssl/x509.h>

#include <winpr/crypto.h>
#include <winpr/stream.h>
#include <winpr/string.h>
#include <winpr/synch.h>
#include <winpr/winpr.h>

#include <freerdp/codec/color.h>
#include <freerdp/codec/rfx.h>
#include <freerdp/crypto/certificate.h>
#include <freerdp/crypto/privatekey.h>
#include <freerdp/freerdp.h>
#include <freerdp/input.h>
#include <freerdp/listener.h>
#include <freerdp/peer.h>
#include <freerdp/settings.h>
#include <freerdp/update.h>

#include "ext-image-capture-source-v1-client-protocol.h"
#include "ext-image-copy-capture-v1-client-protocol.h"
#include "virtual-keyboard-unstable-v1-client-protocol.h"
#include "wlr-virtual-pointer-unstable-v1-client-protocol.h"

// Exit statuses, the same meaning as wmaker-wl's: what rdp.zig logs.
enum {
    EXIT_USAGE = 2,
    EXIT_NO_LOGIN = 3,   // no user in the SAM file: nothing could log in
    EXIT_WAYLAND = 4,    // no compositor, a protocol is missing, no such output
    EXIT_LISTEN = 5,     // cannot listen (port in use, bad address)
    EXIT_CERT = 6,       // no usable certificate
};

// A client that has not finished the login in this time is dropped
// (slow-loris: a connection that only sits there).
#define LOGIN_TIMEOUT_MS 30000
// After this many failed logins in a row the server refuses everybody for a
// while, doubling each time (up to LOCKOUT_MAX_MS).
#define FAIL_LIMIT 5
#define LOCKOUT_BASE_MS 30000
#define LOCKOUT_MAX_MS (15 * 60 * 1000)
#define MAX_FPS 30

// Mouse and keyboard flags (freerdp/input.h); spelled out so that a header
// that names them differently does not matter.
#ifndef PTR_FLAGS_HWHEEL
#define PTR_FLAGS_HWHEEL 0x0400
#endif
#ifndef PTR_FLAGS_WHEEL
#define PTR_FLAGS_WHEEL 0x0200
#endif
#ifndef PTR_FLAGS_WHEEL_NEGATIVE
#define PTR_FLAGS_WHEEL_NEGATIVE 0x0100
#endif
#ifndef PTR_FLAGS_MOVE
#define PTR_FLAGS_MOVE 0x0800
#endif
#ifndef PTR_FLAGS_DOWN
#define PTR_FLAGS_DOWN 0x8000
#endif
#ifndef PTR_FLAGS_BUTTON1
#define PTR_FLAGS_BUTTON1 0x1000
#endif
#ifndef PTR_FLAGS_BUTTON2
#define PTR_FLAGS_BUTTON2 0x2000
#endif
#ifndef PTR_FLAGS_BUTTON3
#define PTR_FLAGS_BUTTON3 0x4000
#endif
#ifndef PTR_XFLAGS_DOWN
#define PTR_XFLAGS_DOWN 0x8000
#endif
#ifndef PTR_XFLAGS_BUTTON1
#define PTR_XFLAGS_BUTTON1 0x0001
#endif
#ifndef PTR_XFLAGS_BUTTON2
#define PTR_XFLAGS_BUTTON2 0x0002
#endif
#ifndef KBD_FLAGS_EXTENDED
#define KBD_FLAGS_EXTENDED 0x0100
#endif
#ifndef KBD_FLAGS_EXTENDED1
#define KBD_FLAGS_EXTENDED1 0x0200
#endif
#ifndef KBD_FLAGS_RELEASE
#define KBD_FLAGS_RELEASE 0x8000
#endif

// linux/input-event-codes.h
#define BTN_LEFT 0x110
#define BTN_RIGHT 0x111
#define BTN_MIDDLE 0x112
#define BTN_SIDE 0x113
#define BTN_EXTRA 0x114

// ---- options ---------------------------------------------------------------------------

struct opts {
    const char *listen;     // address to bind
    int port;
    const char *output;     // connector name; NULL: the first output
    const char *state_dir;  // certificate, key, SAM file
    const char *log_file;
    const char *layout, *variant, *model, *options; // xkb names for the keymap
    const char *add_user;
    bool fingerprint;
};

static struct opts O = {
    .listen = "127.0.0.1",
    .port = 3389,
};

static volatile sig_atomic_t g_running = 1;

static void on_signal(int sig) {
    (void)sig;
    g_running = 0;
}

// ---- log -------------------------------------------------------------------------------

static FILE *g_log;

static uint64_t now_ms(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000u + (uint64_t)ts.tv_nsec / 1000000u;
}

static void logf_(const char *level, const char *fmt, ...) {
    char msg[512];
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(msg, sizeof msg, fmt, ap);
    va_end(ap);
    // Never let a line of a peer split the log into more lines.
    for (char *p = msg; *p; p++)
        if ((unsigned char)*p < 0x20) *p = '?';
    time_t t = time(NULL);
    struct tm tm;
    localtime_r(&t, &tm);
    char ts[32];
    strftime(ts, sizeof ts, "%Y-%m-%d %H:%M:%S", &tm);
    FILE *out = g_log ? g_log : stderr;
    fprintf(out, "%s %-5s %s\n", ts, level, msg);
    fflush(out);
    if (g_log && isatty(2)) fprintf(stderr, "wmaker-rdp: %s\n", msg);
}
#define LOGI(...) logf_("info", __VA_ARGS__)
#define LOGW(...) logf_("warn", __VA_ARGS__)
#define LOGE(...) logf_("error", __VA_ARGS__)

// ---- state directory: certificate, key, logins ------------------------------------------

static char g_crt[4096], g_key[4096], g_sam[4096];

static int mkdir_p(const char *path, mode_t mode) {
    char tmp[4096];
    if (strlen(path) >= sizeof tmp) return -1;
    strcpy(tmp, path);
    for (char *p = tmp + 1; *p; p++) {
        if (*p != '/') continue;
        *p = 0;
        if (mkdir(tmp, mode) != 0 && errno != EEXIST) return -1;
        *p = '/';
    }
    if (mkdir(tmp, mode) != 0 && errno != EEXIST) return -1;
    return 0;
}

static bool set_paths(void) {
    if (!O.state_dir || !*O.state_dir) {
        const char *home = getenv("HOME");
        static char dir[4096];
        if (!home) return false;
        snprintf(dir, sizeof dir, "%s/.config/wmaker-wl/rdp", home);
        O.state_dir = dir;
    }
    if (mkdir_p(O.state_dir, 0700) != 0) {
        fprintf(stderr, "wmaker-rdp: cannot create %s: %s\n", O.state_dir, strerror(errno));
        return false;
    }
    // The directory holds a key and password hashes: nobody else in it.
    chmod(O.state_dir, 0700);
    snprintf(g_crt, sizeof g_crt, "%s/server.crt", O.state_dir);
    snprintf(g_key, sizeof g_key, "%s/server.key", O.state_dir);
    snprintf(g_sam, sizeof g_sam, "%s/sam", O.state_dir);
    return true;
}

static bool file_exists(const char *p) {
    struct stat st;
    return stat(p, &st) == 0 && S_ISREG(st.st_mode);
}

// ---- the certificate ---------------------------------------------------------------------

static void print_fingerprint(X509 *x, char *out, size_t n) {
    unsigned char md[EVP_MAX_MD_SIZE];
    unsigned int len = 0;
    out[0] = 0;
    if (!X509_digest(x, EVP_sha256(), md, &len)) return;
    size_t o = 0;
    for (unsigned i = 0; i < len && o + 4 < n; i++)
        o += (size_t)snprintf(out + o, n - o, "%s%02X", i ? ":" : "", md[i]);
}

static bool cert_fingerprint(char *out, size_t n) {
    FILE *f = fopen(g_crt, "r");
    if (!f) return false;
    X509 *x = PEM_read_X509(f, NULL, NULL, NULL);
    fclose(f);
    if (!x) return false;
    print_fingerprint(x, out, n);
    X509_free(x);
    return true;
}

// Self-signed RSA-3072 certificate, valid two years; the key is written with
// mode 0600 and never exists with wider rights.
static bool make_cert(void) {
    bool ok = false;
    EVP_PKEY *pkey = EVP_PKEY_Q_keygen(NULL, NULL, "RSA", (size_t)3072);
    X509 *x = X509_new();
    FILE *kf = NULL, *cf = NULL;
    if (!pkey || !x) goto out;

    char host[256] = "wmaker-wl";
    gethostname(host, sizeof host - 1);
    host[sizeof host - 1] = 0;

    X509_set_version(x, 2);
    ASN1_INTEGER_set(X509_get_serialNumber(x), (long)time(NULL));
    X509_gmtime_adj(X509_getm_notBefore(x), -3600);
    X509_gmtime_adj(X509_getm_notAfter(x), 60L * 60 * 24 * 730);
    X509_set_pubkey(x, pkey);
    X509_NAME *name = X509_get_subject_name(x);
    X509_NAME_add_entry_by_txt(name, "CN", MBSTRING_UTF8, (const unsigned char *)host, -1, -1, 0);
    X509_set_issuer_name(x, name);
    if (!X509_sign(x, pkey, EVP_sha256())) goto out;

    int kfd = open(g_key, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0600);
    if (kfd < 0) goto out;
    kf = fdopen(kfd, "w");
    if (!kf || !PEM_write_PrivateKey(kf, pkey, NULL, NULL, 0, NULL, NULL)) goto out;
    if (fclose(kf) != 0) {
        kf = NULL;
        goto out;
    }
    kf = NULL;

    cf = fopen(g_crt, "w");
    if (!cf || !PEM_write_X509(cf, x)) goto out;
    if (fclose(cf) != 0) {
        cf = NULL;
        goto out;
    }
    cf = NULL;
    ok = true;
out:
    if (kf) fclose(kf);
    if (cf) fclose(cf);
    X509_free(x);
    EVP_PKEY_free(pkey);
    return ok;
}

static bool ensure_cert(void) {
    if (file_exists(g_crt) && file_exists(g_key)) {
        chmod(g_key, 0600);
        return true;
    }
    LOGI("creating a self-signed certificate (RSA 3072, two years) in %s", O.state_dir);
    if (!make_cert()) {
        LOGE("cannot create the certificate in %s", O.state_dir);
        return false;
    }
    char fp[160];
    if (cert_fingerprint(fp, sizeof fp)) LOGI("certificate SHA-256 %s", fp);
    return true;
}

// ---- logins: the SAM file --------------------------------------------------------------------
//
// One line per user, `name:::NTHASH:::`, the format of FreeRDP's own
// winpr-hash tool and of its NtlmSamFile. NLA (CredSSP / NTLMv2) needs the
// NT hash of the password on the server, the way Windows keeps it in its SAM.
// That hash is as good as the password for this service: the file is 0600
// and so is its directory.

static bool sam_has_users(void) {
    FILE *f = fopen(g_sam, "r");
    if (!f) return false;
    char line[512];
    bool any = false;
    while (fgets(line, sizeof line, f)) {
        if (line[0] && line[0] != '#' && line[0] != '\n' && strchr(line, ':')) any = true;
    }
    fclose(f);
    return any;
}

static bool read_password(const char *prompt, char *buf, size_t n) {
    struct termios old, raw;
    bool tty = isatty(0);
    fprintf(stderr, "%s", prompt);
    fflush(stderr);
    if (tty) {
        if (tcgetattr(0, &old) != 0) return false;
        raw = old;
        raw.c_lflag &= (tcflag_t)~ECHO;
        tcsetattr(0, TCSAFLUSH, &raw);
    }
    char *r = fgets(buf, (int)n, stdin);
    if (tty) {
        tcsetattr(0, TCSAFLUSH, &old);
        fputc('\n', stderr);
    }
    if (!r) return false;
    buf[strcspn(buf, "\r\n")] = 0;
    return true;
}

static bool valid_user_name(const char *u) {
    size_t n = strlen(u);
    if (n == 0 || n > 64) return false;
    for (size_t i = 0; i < n; i++) {
        unsigned char c = (unsigned char)u[i];
        // ':' separates the fields; keep the name plain.
        if (!(c == '.' || c == '_' || c == '-' || (c >= '0' && c <= '9') || (c >= 'a' && c <= 'z') ||
              (c >= 'A' && c <= 'Z')))
            return false;
    }
    return true;
}

static int cmd_add_user(const char *user) {
    if (!valid_user_name(user)) {
        fprintf(stderr, "wmaker-rdp: a user name is 1-64 of letters, digits, `.`, `_` and `-`\n");
        return EXIT_USAGE;
    }
    char p1[256], p2[256];
    if (!read_password("Password for the RDP login: ", p1, sizeof p1)) return EXIT_USAGE;
    if (!read_password("Again: ", p2, sizeof p2)) return EXIT_USAGE;
    if (strcmp(p1, p2) != 0) {
        fprintf(stderr, "wmaker-rdp: the passwords differ, nothing changed\n");
        return EXIT_USAGE;
    }
    if (strlen(p1) < 8) {
        fprintf(stderr, "wmaker-rdp: use at least 8 characters, nothing changed\n");
        return EXIT_USAGE;
    }

    size_t wlen = 0;
    WCHAR *w = ConvertUtf8ToWCharAlloc(p1, &wlen);
    if (!w) return EXIT_USAGE;
    BYTE hash[16];
    BOOL ok = winpr_Digest(WINPR_MD_MD4, (const BYTE *)w, wlen * sizeof(WCHAR), hash, sizeof hash);
    free(w);
    memset(p1, 0, sizeof p1);
    memset(p2, 0, sizeof p2);
    if (!ok) {
        fprintf(stderr, "wmaker-rdp: cannot compute the NT hash (MD4 not available in OpenSSL?)\n");
        return EXIT_USAGE;
    }
    char hex[33];
    for (int i = 0; i < 16; i++) snprintf(hex + i * 2, 3, "%02x", hash[i]);

    // New file next to the old one, then rename: never a half-written SAM.
    char tmp[4200];
    snprintf(tmp, sizeof tmp, "%s.new", g_sam);
    int fd = open(tmp, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0600);
    if (fd < 0) {
        fprintf(stderr, "wmaker-rdp: cannot write %s: %s\n", tmp, strerror(errno));
        return EXIT_USAGE;
    }
    FILE *out = fdopen(fd, "w");
    size_t ulen = strlen(user);
    FILE *in = fopen(g_sam, "r");
    char line[512];
    if (in) {
        while (fgets(line, sizeof line, in)) {
            // Keep every other user's line as it is.
            if (strncmp(line, user, ulen) == 0 && line[ulen] == ':') continue;
            fputs(line, out);
        }
        fclose(in);
    }
    fprintf(out, "%s:::%s:::\n", user, hex);
    if (fclose(out) != 0 || rename(tmp, g_sam) != 0) {
        fprintf(stderr, "wmaker-rdp: cannot save %s: %s\n", g_sam, strerror(errno));
        unlink(tmp);
        return EXIT_USAGE;
    }
    chmod(g_sam, 0600);
    fprintf(stderr, "wmaker-rdp: login `%s` saved in %s\n", user, g_sam);
    return 0;
}

// ---- Wayland: globals ----------------------------------------------------------------------

struct out {
    struct wl_output *wl;
    char name[64];
    struct out *next;
};

static struct {
    struct wl_display *dpy;
    struct wl_registry *reg;
    struct wl_shm *shm;
    struct wl_seat *seat;
    struct out *outputs;
    struct ext_output_image_capture_source_manager_v1 *src_mgr;
    struct ext_image_copy_capture_manager_v1 *cap_mgr;
    struct zwlr_virtual_pointer_manager_v1 *vptr_mgr;
    uint32_t vptr_ver;
    struct zwp_virtual_keyboard_manager_v1 *vkbd_mgr;

    struct out *target; // the captured output

    // capture
    struct ext_image_copy_capture_session_v1 *session;
    struct ext_image_copy_capture_frame_v1 *frame;
    uint32_t pend_w, pend_h, pend_fmt;
    int pend_rank;          // how much the offered format is liked; -1: none yet
    char offered[200];      // the formats the compositor offered, for the log
    bool fmt_ok;
    uint32_t fmt;           // wl_shm format of the buffer in use
    bool convert;           // 10-bit source: copy to an 8-bit picture first
    uint8_t *conv;          // that picture (BGRX)
    size_t conv_len;
    uint32_t rfx_fmt;       // pixel format of what goes to the encoder
    uint32_t w, h, stride; // size of the buffer in use
    struct wl_buffer *buffer;
    uint8_t *pixels;
    size_t pixels_len;
    bool session_ready; // `done` seen: constraints are known and a buffer exists
    bool frame_pending;
    bool capture_wanted;
    uint64_t next_capture_ms;
    int dmg_x1, dmg_y1, dmg_x2, dmg_y2; // damage of the frame in flight
    bool dmg_any;

    // input
    struct zwlr_virtual_pointer_v1 *vptr;
    struct zwp_virtual_keyboard_v1 *vkbd;
    bool key_down[256];
} A;

static void out_name(void *d, struct wl_output *o, const char *name) {
    (void)o;
    struct out *x = d;
    snprintf(x->name, sizeof x->name, "%s", name);
}
static void out_geometry(void *d, struct wl_output *o, int32_t a, int32_t b, int32_t c, int32_t e, int32_t f,
                         const char *g, const char *h, int32_t i) {
    (void)d; (void)o; (void)a; (void)b; (void)c; (void)e; (void)f; (void)g; (void)h; (void)i;
}
static void out_mode(void *d, struct wl_output *o, uint32_t f, int32_t w, int32_t h, int32_t r) {
    (void)d; (void)o; (void)f; (void)w; (void)h; (void)r;
}
static void out_done(void *d, struct wl_output *o) { (void)d; (void)o; }
static void out_scale(void *d, struct wl_output *o, int32_t s) { (void)d; (void)o; (void)s; }
static void out_desc(void *d, struct wl_output *o, const char *s) { (void)d; (void)o; (void)s; }
static const struct wl_output_listener out_listener = {
    .geometry = out_geometry, .mode = out_mode, .done = out_done,
    .scale = out_scale, .name = out_name, .description = out_desc,
};

static void reg_global(void *d, struct wl_registry *r, uint32_t id, const char *iface, uint32_t ver) {
    (void)d;
    if (!strcmp(iface, wl_shm_interface.name)) {
        A.shm = wl_registry_bind(r, id, &wl_shm_interface, 1);
    } else if (!strcmp(iface, wl_seat_interface.name) && !A.seat) {
        A.seat = wl_registry_bind(r, id, &wl_seat_interface, 1);
    } else if (!strcmp(iface, wl_output_interface.name)) {
        struct out *o = calloc(1, sizeof *o);
        if (!o) return;
        uint32_t v = ver < 4 ? ver : 4; // `name` is version 4
        o->wl = wl_registry_bind(r, id, &wl_output_interface, v);
        snprintf(o->name, sizeof o->name, "output-%u", id);
        wl_output_add_listener(o->wl, &out_listener, o);
        o->next = A.outputs;
        A.outputs = o;
    } else if (!strcmp(iface, ext_output_image_capture_source_manager_v1_interface.name)) {
        A.src_mgr = wl_registry_bind(r, id, &ext_output_image_capture_source_manager_v1_interface, 1);
    } else if (!strcmp(iface, ext_image_copy_capture_manager_v1_interface.name)) {
        A.cap_mgr = wl_registry_bind(r, id, &ext_image_copy_capture_manager_v1_interface, 1);
    } else if (!strcmp(iface, zwlr_virtual_pointer_manager_v1_interface.name)) {
        A.vptr_ver = ver < 2 ? ver : 2;
        A.vptr_mgr = wl_registry_bind(r, id, &zwlr_virtual_pointer_manager_v1_interface, A.vptr_ver);
    } else if (!strcmp(iface, zwp_virtual_keyboard_manager_v1_interface.name)) {
        A.vkbd_mgr = wl_registry_bind(r, id, &zwp_virtual_keyboard_manager_v1_interface, 1);
    }
}
static void reg_remove(void *d, struct wl_registry *r, uint32_t id) { (void)d; (void)r; (void)id; }
static const struct wl_registry_listener reg_listener = { reg_global, reg_remove };

// ---- Wayland: virtual input -----------------------------------------------------------------

static int memfd_with(const void *data, size_t len) {
    int fd = memfd_create("wmaker-rdp", MFD_CLOEXEC);
    if (fd < 0) return -1;
    if (ftruncate(fd, (off_t)len) != 0) {
        close(fd);
        return -1;
    }
    void *m = mmap(NULL, len, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    if (m == MAP_FAILED) {
        close(fd);
        return -1;
    }
    memcpy(m, data, len);
    munmap(m, len);
    return fd;
}

// The remote side sends physical key positions (scancodes), so the keymap is
// the one of the local session: the same layout names wmaker-wl was given.
static bool upload_keymap(void) {
    struct xkb_context *ctx = xkb_context_new(XKB_CONTEXT_NO_FLAGS);
    if (!ctx) return false;
    struct xkb_rule_names names = {
        .rules = NULL,
        .model = O.model && *O.model ? O.model : NULL,
        .layout = O.layout && *O.layout ? O.layout : NULL,
        .variant = O.variant && *O.variant ? O.variant : NULL,
        .options = O.options && *O.options ? O.options : NULL,
    };
    struct xkb_keymap *km = xkb_keymap_new_from_names(ctx, &names, XKB_KEYMAP_COMPILE_NO_FLAGS);
    if (!km) {
        LOGW("keymap `%s` `%s` not found, using the default", names.layout ? names.layout : "", names.variant ? names.variant : "");
        km = xkb_keymap_new_from_names(ctx, NULL, XKB_KEYMAP_COMPILE_NO_FLAGS);
    }
    bool ok = false;
    if (km) {
        char *text = xkb_keymap_get_as_string(km, XKB_KEYMAP_FORMAT_TEXT_V1);
        if (text) {
            size_t len = strlen(text) + 1;
            int fd = memfd_with(text, len);
            if (fd >= 0) {
                zwp_virtual_keyboard_v1_keymap(A.vkbd, WL_KEYBOARD_KEYMAP_FORMAT_XKB_V1, fd, (uint32_t)len);
                close(fd);
                ok = true;
            }
            free(text);
        }
        xkb_keymap_unref(km);
    }
    xkb_context_unref(ctx);
    return ok;
}

static bool create_input(void) {
    if (!A.vptr_mgr || !A.vkbd_mgr || !A.seat) {
        LOGE("the compositor offers no virtual pointer / keyboard (is this wmaker-wl with RDP support?)");
        return false;
    }
    if (A.vptr_ver >= 2) {
        A.vptr = zwlr_virtual_pointer_manager_v1_create_virtual_pointer_with_output(A.vptr_mgr, A.seat, A.target->wl);
    } else {
        LOGW("virtual pointer v1: absolute motion is mapped to the whole desk, not to the output");
        A.vptr = zwlr_virtual_pointer_manager_v1_create_virtual_pointer(A.vptr_mgr, A.seat);
    }
    A.vkbd = zwp_virtual_keyboard_manager_v1_create_virtual_keyboard(A.vkbd_mgr, A.seat);
    if (!A.vptr || !A.vkbd || !upload_keymap()) return false;
    return true;
}

static void release_all_keys(void) {
    if (!A.vkbd) return;
    uint32_t t = (uint32_t)now_ms();
    for (int k = 0; k < 256; k++) {
        if (A.key_down[k]) {
            zwp_virtual_keyboard_v1_key(A.vkbd, t, (uint32_t)k, 0);
            A.key_down[k] = false;
        }
    }
    wl_display_flush(A.dpy);
}

// ---- Wayland: capture -------------------------------------------------------------------------

static void destroy_buffer(void) {
    free(A.conv);
    A.conv = NULL;
    A.conv_len = 0;
    if (A.buffer) wl_buffer_destroy(A.buffer);
    if (A.pixels) munmap(A.pixels, A.pixels_len);
    A.buffer = NULL;
    A.pixels = NULL;
    A.pixels_len = 0;
}

static bool make_buffer(uint32_t w, uint32_t h, uint32_t fmt) {
    destroy_buffer();
    // Refuse sizes that would overflow the arithmetic below; no screen is this big.
    if (w == 0 || h == 0 || w > 16384 || h > 16384) return false;
    uint32_t stride = w * 4;
    size_t len = (size_t)stride * h;
    int fd = memfd_create("wmaker-rdp-frame", MFD_CLOEXEC);
    if (fd < 0 || ftruncate(fd, (off_t)len) != 0) {
        if (fd >= 0) close(fd);
        return false;
    }
    void *m = mmap(NULL, len, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    if (m == MAP_FAILED) {
        close(fd);
        return false;
    }
    struct wl_shm_pool *pool = wl_shm_create_pool(A.shm, fd, (int32_t)len);
    A.buffer = wl_shm_pool_create_buffer(pool, 0, (int32_t)w, (int32_t)h, (int32_t)stride, fmt);
    wl_shm_pool_destroy(pool);
    close(fd);
    A.pixels = m;
    A.pixels_len = len;
    A.w = w;
    A.h = h;
    A.stride = stride;
    A.fmt = fmt;
    A.convert = (fmt == WL_SHM_FORMAT_XRGB2101010 || fmt == WL_SHM_FORMAT_XBGR2101010);
    // What the encoder reads: the capture itself, or the 8-bit copy of it.
    // Memory order B,G,R,x is BGRX32; R,G,B,x is RGBX32.
    A.rfx_fmt = (fmt == WL_SHM_FORMAT_XBGR8888 || fmt == WL_SHM_FORMAT_ABGR8888) ? PIXEL_FORMAT_RGBX32
                                                                                  : PIXEL_FORMAT_BGRX32;
    if (A.convert) {
        A.conv_len = len;
        A.conv = calloc(1, len);
        if (!A.conv) return false;
    }
    return A.buffer != NULL;
}

extern const struct ext_image_copy_capture_frame_v1_listener frame_listener;

static void request_frame(void) {
    if (!A.session_ready || A.frame_pending || !A.buffer) return;
    A.frame = ext_image_copy_capture_session_v1_create_frame(A.session);
    ext_image_copy_capture_frame_v1_add_listener(A.frame, &frame_listener, NULL);
    ext_image_copy_capture_frame_v1_attach_buffer(A.frame, A.buffer);
    ext_image_copy_capture_frame_v1_damage_buffer(A.frame, 0, 0, (int32_t)A.w, (int32_t)A.h);
    ext_image_copy_capture_frame_v1_capture(A.frame);
    A.frame_pending = true;
    A.dmg_any = false;
    wl_display_flush(A.dpy);
}

static void peer_frame_ready(void); // the RDP half, below

static void sess_buffer_size(void *d, struct ext_image_copy_capture_session_v1 *s, uint32_t w, uint32_t h) {
    (void)d; (void)s;
    // First event of a round of constraints: start the list afresh.
    A.pend_w = w;
    A.pend_h = h;
    A.pend_rank = -1;
    A.fmt_ok = false;
    A.offered[0] = 0;
}
// How much a capture format is liked: 8-bit ones are read as they are, the
// 10-bit ones are converted (convert_rect). Anything else is not usable.
static int format_rank(uint32_t fmt) {
    switch (fmt) {
    case WL_SHM_FORMAT_XRGB8888: return 6;
    case WL_SHM_FORMAT_ARGB8888: return 5;
    case WL_SHM_FORMAT_XBGR8888: return 4;
    case WL_SHM_FORMAT_ABGR8888: return 3;
    case WL_SHM_FORMAT_XRGB2101010: return 2;
    case WL_SHM_FORMAT_XBGR2101010: return 1;
    default: return -1;
    }
}

static void sess_shm_format(void *d, struct ext_image_copy_capture_session_v1 *s, uint32_t fmt) {
    (void)d; (void)s;
    size_t n = strlen(A.offered);
    if (n + 12 < sizeof A.offered) snprintf(A.offered + n, sizeof A.offered - n, "%s0x%08x", n ? " " : "", fmt);
    int r = format_rank(fmt);
    if (r > A.pend_rank) {
        A.pend_rank = r;
        A.pend_fmt = fmt;
        A.fmt_ok = true;
    }
}
static void sess_dmabuf_device(void *d, struct ext_image_copy_capture_session_v1 *s, struct wl_array *a) {
    (void)d; (void)s; (void)a;
}
static void sess_dmabuf_format(void *d, struct ext_image_copy_capture_session_v1 *s, uint32_t f, struct wl_array *a) {
    (void)d; (void)s; (void)f; (void)a;
}
static void peer_size_changed(void); // the RDP half, below
static void sess_done(void *d, struct ext_image_copy_capture_session_v1 *s) {
    (void)d; (void)s;
    if (!A.fmt_ok) {
        LOGE("the compositor offers no capture format this server can read; offered (wl_shm codes): %s",
             A.offered[0] ? A.offered : "none");
        g_running = 0;
        return;
    }
    if (!A.buffer || A.pend_w != A.w || A.pend_h != A.h || A.pend_fmt != A.fmt) {
        uint32_t old_w = A.w, old_h = A.h;
        if (!make_buffer(A.pend_w, A.pend_h, A.pend_fmt)) {
            LOGE("cannot make a %ux%u capture buffer", A.pend_w, A.pend_h);
            g_running = 0;
            return;
        }
        if (old_w && (old_w != A.w || old_h != A.h)) peer_size_changed();
    }
    A.session_ready = true;
    if (A.capture_wanted) request_frame();
}
static void sess_stopped(void *d, struct ext_image_copy_capture_session_v1 *s) {
    (void)d; (void)s;
    LOGW("the compositor stopped the screen capture (output gone?)");
    g_running = 0;
}
static const struct ext_image_copy_capture_session_v1_listener session_listener = {
    .buffer_size = sess_buffer_size, .shm_format = sess_shm_format,
    .dmabuf_device = sess_dmabuf_device, .dmabuf_format = sess_dmabuf_format,
    .done = sess_done, .stopped = sess_stopped,
};

static void fr_transform(void *d, struct ext_image_copy_capture_frame_v1 *f, uint32_t t) { (void)d; (void)f; (void)t; }
static void fr_damage(void *d, struct ext_image_copy_capture_frame_v1 *f, int32_t x, int32_t y, int32_t w, int32_t h) {
    (void)d; (void)f;
    if (w <= 0 || h <= 0) return;
    if (!A.dmg_any) {
        A.dmg_x1 = x; A.dmg_y1 = y; A.dmg_x2 = x + w; A.dmg_y2 = y + h;
        A.dmg_any = true;
        return;
    }
    if (x < A.dmg_x1) A.dmg_x1 = x;
    if (y < A.dmg_y1) A.dmg_y1 = y;
    if (x + w > A.dmg_x2) A.dmg_x2 = x + w;
    if (y + h > A.dmg_y2) A.dmg_y2 = y + h;
}
static void fr_time(void *d, struct ext_image_copy_capture_frame_v1 *f, uint32_t a, uint32_t b, uint32_t c) {
    (void)d; (void)f; (void)a; (void)b; (void)c;
}
static void fr_ready(void *d, struct ext_image_copy_capture_frame_v1 *f) {
    (void)d;
    ext_image_copy_capture_frame_v1_destroy(f);
    A.frame = NULL;
    A.frame_pending = false;
    peer_frame_ready();
    // At most MAX_FPS pictures a second: the next request waits (main loop).
    A.next_capture_ms = now_ms() + 1000 / MAX_FPS;
}
static void fr_failed(void *d, struct ext_image_copy_capture_frame_v1 *f, uint32_t reason) {
    (void)d;
    ext_image_copy_capture_frame_v1_destroy(f);
    A.frame = NULL;
    A.frame_pending = false;
    if (reason == EXT_IMAGE_COPY_CAPTURE_FRAME_V1_FAILURE_REASON_STOPPED) {
        LOGW("capture stopped");
        g_running = 0;
    } else if (reason == EXT_IMAGE_COPY_CAPTURE_FRAME_V1_FAILURE_REASON_BUFFER_CONSTRAINTS) {
        // New constraints and a `done` follow; the buffer is remade there.
        A.session_ready = false;
    } else {
        A.next_capture_ms = now_ms() + 200; // try again shortly
    }
}
const struct ext_image_copy_capture_frame_v1_listener frame_listener = {
    .transform = fr_transform, .damage = fr_damage, .presentation_time = fr_time,
    .ready = fr_ready, .failed = fr_failed,
};

static bool create_capture(void) {
    if (!A.shm || !A.src_mgr || !A.cap_mgr) {
        LOGE("the compositor lacks wl_shm, ext-output-image-capture-source or ext-image-copy-capture");
        return false;
    }
    struct ext_image_capture_source_v1 *src =
        ext_output_image_capture_source_manager_v1_create_source(A.src_mgr, A.target->wl);
    // options 0: the cursor is not painted into the picture; the remote
    // side draws its own pointer.
    A.session = ext_image_copy_capture_manager_v1_create_session(A.cap_mgr, src, 0);
    ext_image_capture_source_v1_destroy(src);
    ext_image_copy_capture_session_v1_add_listener(A.session, &session_listener, NULL);
    return true;
}

// ---- RDP: input -------------------------------------------------------------------------------

typedef struct {
    rdpContext _p; // must be first
    bool activated;
    uint64_t accepted_ms;
    RFX_CONTEXT *rfx;
    wStream *s;
    uint32_t sent_w, sent_h;
    bool need_full;
} PeerCtx;

static freerdp_peer *g_peer;
static int g_fail_streak;
static uint64_t g_lockout_until_ms;
static int g_lockouts;

static PeerCtx *ctx_of(rdpInput *in) { return (PeerCtx *)in->context; }

// RDP scancodes are XT set 1 plus an "extended" bit; evdev codes for the
// plain ones are the same numbers.
static int evdev_from_scancode(uint16_t flags, uint8_t code) {
    if (flags & KBD_FLAGS_EXTENDED1) return (code == 0x1D || code == 0x45) ? 119 : -1; // Pause
    if (flags & KBD_FLAGS_EXTENDED) {
        switch (code) {
        case 0x1C: return 96;  // keypad enter
        case 0x1D: return 97;  // right ctrl
        case 0x35: return 98;  // keypad /
        case 0x37: return 99;  // print screen (sysrq)
        case 0x38: return 100; // right alt / AltGr
        case 0x46: return 119; // ctrl+break
        case 0x47: return 102; // home
        case 0x48: return 103; // up
        case 0x49: return 104; // page up
        case 0x4B: return 105; // left
        case 0x4D: return 106; // right
        case 0x4F: return 107; // end
        case 0x50: return 108; // down
        case 0x51: return 109; // page down
        case 0x52: return 110; // insert
        case 0x53: return 111; // delete
        case 0x5B: return 125; // left windows -> super
        case 0x5C: return 126; // right windows
        case 0x5D: return 127; // menu
        default: return -1;
        }
    }
    if (code >= 0x01 && code <= 0x58) return code; // main block, F1-F12, keypad
    switch (code) {
    case 0x70: return 93;  // katakana/hiragana
    case 0x73: return 89;  // ro
    case 0x79: return 92;  // henkan
    case 0x7B: return 94;  // muhenkan
    case 0x7D: return 124; // yen
    default: return -1;
    }
}

static BOOL on_keyboard(rdpInput *in, UINT16 flags, UINT8 code) {
    PeerCtx *pc = ctx_of(in);
    if (!pc->activated || !A.vkbd) return TRUE;
    int k = evdev_from_scancode(flags, code);
    if (k < 0 || k > 255) return TRUE;
    bool release = (flags & KBD_FLAGS_RELEASE) != 0;
    zwp_virtual_keyboard_v1_key(A.vkbd, (uint32_t)now_ms(), (uint32_t)k, release ? 0 : 1);
    A.key_down[k] = !release;
    return TRUE;
}

// Unicode input (an IME on the remote side): there is no key for it on this
// side; dropped in the prototype.
static BOOL on_unicode(rdpInput *in, UINT16 flags, UINT16 code) {
    (void)in; (void)flags; (void)code;
    return TRUE;
}

static BOOL on_sync(rdpInput *in, UINT32 flags) {
    (void)in; (void)flags; // lock keys (caps, num): the local state is kept
    return TRUE;
}

static void pointer_button(uint32_t t, uint32_t code, bool down) {
    zwlr_virtual_pointer_v1_button(A.vptr, t, code, down ? 1 : 0);
}

static void pointer_move(PeerCtx *pc, uint16_t x, uint16_t y) {
    (void)pc;
    uint32_t px = x < A.w ? x : (A.w ? A.w - 1 : 0);
    uint32_t py = y < A.h ? y : (A.h ? A.h - 1 : 0);
    zwlr_virtual_pointer_v1_motion_absolute(A.vptr, (uint32_t)now_ms(), px, py, A.w, A.h);
}

static BOOL on_mouse(rdpInput *in, UINT16 flags, UINT16 x, UINT16 y) {
    PeerCtx *pc = ctx_of(in);
    if (!pc->activated || !A.vptr || A.w == 0) return TRUE;
    uint32_t t = (uint32_t)now_ms();
    // Every mouse event carries the position, buttons and wheel included.
    pointer_move(pc, x, y);

    bool down = (flags & PTR_FLAGS_DOWN) != 0;
    if (flags & PTR_FLAGS_BUTTON1) pointer_button(t, BTN_LEFT, down);
    if (flags & PTR_FLAGS_BUTTON2) pointer_button(t, BTN_RIGHT, down);
    if (flags & PTR_FLAGS_BUTTON3) pointer_button(t, BTN_MIDDLE, down);

    if (flags & (PTR_FLAGS_WHEEL | PTR_FLAGS_HWHEEL)) {
        int delta = flags & 0xFF;
        if (flags & PTR_FLAGS_WHEEL_NEGATIVE) delta = -(0x100 - delta);
        if (delta != 0) {
            // 120 units are one notch. Positive means "away from the user"
            // (up); Wayland's vertical axis is positive downwards.
            double notches = delta / 120.0;
            int discrete = (int)(notches < 0 ? notches - 0.5 : notches + 0.5);
            if (discrete == 0) discrete = notches < 0 ? -1 : 1;
            bool vertical = (flags & PTR_FLAGS_WHEEL) != 0;
            uint32_t axis = vertical ? 0 : 1;
            double value = (vertical ? -notches : notches) * 15.0;
            zwlr_virtual_pointer_v1_axis_source(A.vptr, 0); // wheel
            zwlr_virtual_pointer_v1_axis_discrete(A.vptr, t, axis, wl_fixed_from_double(value),
                                                  vertical ? -discrete : discrete);
        }
    }
    zwlr_virtual_pointer_v1_frame(A.vptr);
    return TRUE;
}

static BOOL on_xmouse(rdpInput *in, UINT16 flags, UINT16 x, UINT16 y) {
    PeerCtx *pc = ctx_of(in);
    if (!pc->activated || !A.vptr || A.w == 0) return TRUE;
    uint32_t t = (uint32_t)now_ms();
    pointer_move(pc, x, y);
    bool down = (flags & PTR_XFLAGS_DOWN) != 0;
    if (flags & PTR_XFLAGS_BUTTON1) pointer_button(t, BTN_SIDE, down);
    if (flags & PTR_XFLAGS_BUTTON2) pointer_button(t, BTN_EXTRA, down);
    zwlr_virtual_pointer_v1_frame(A.vptr);
    return TRUE;
}

// ---- RDP: picture -----------------------------------------------------------------------------

// 10-bit capture to 8-bit BGRX, for the rectangle the encoder is going to read.
static void convert_rect(int x1, int y1, int x2, int y2) {
    bool xbgr = A.fmt == WL_SHM_FORMAT_XBGR2101010;
    for (int y = y1; y < y2; y++) {
        const uint32_t *src = (const uint32_t *)(A.pixels + (size_t)y * A.stride) + x1;
        uint8_t *dst = A.conv + (size_t)y * A.stride + (size_t)x1 * 4;
        for (int x = x1; x < x2; x++, src++, dst += 4) {
            uint32_t p = *src;
            uint32_t hi = (p >> 20) & 0x3FF, g = (p >> 10) & 0x3FF, lo = p & 0x3FF;
            uint32_t r = xbgr ? lo : hi, b = xbgr ? hi : lo;
            dst[0] = (uint8_t)(b >> 2);
            dst[1] = (uint8_t)(g >> 2);
            dst[2] = (uint8_t)(r >> 2);
            dst[3] = 0xFF;
        }
    }
}

static bool send_picture(PeerCtx *pc, const RFX_RECT *rect) {
    rdpUpdate *update = pc->_p.update;
    rdpSettings *st = pc->_p.settings;
    SURFACE_BITS_COMMAND cmd;
    memset(&cmd, 0, sizeof cmd);

    Stream_SetPosition(pc->s, 0);
    // The whole picture is the source; only the damaged rectangle becomes
    // tiles in the message (the way FreeRDP's own shadow server does it).
    if (!rfx_compose_message(pc->rfx, pc->s, rect, 1, A.convert ? A.conv : A.pixels, A.w, A.h, A.stride)) return false;

    cmd.cmdType = CMDTYPE_STREAM_SURFACE_BITS;
    cmd.skipCompression = TRUE;
    cmd.destLeft = 0;
    cmd.destTop = 0;
    cmd.destRight = A.w;
    cmd.destBottom = A.h;
    cmd.bmp.bpp = 32;
    cmd.bmp.codecID = freerdp_settings_get_uint32(st, FreeRDP_RemoteFxCodecId);
    cmd.bmp.width = A.w;
    cmd.bmp.height = A.h;
    cmd.bmp.bitmapDataLength = (UINT32)Stream_GetPosition(pc->s);
    cmd.bmp.bitmapData = Stream_Buffer(pc->s);
    return update->SurfaceBits(update->context, &cmd);
}

static void peer_drop(const char *why) {
    if (!g_peer) return;
    LOGI("closing the connection from %s: %s", g_peer->hostname, why);
    g_peer->Close(g_peer);
}

static void peer_size_changed(void) {
    // The remote desktop has the size the screen had at login; a different
    // size needs a new login (resizing a live session is not in the prototype).
    if (g_peer && ((PeerCtx *)g_peer->context)->activated) peer_drop("the screen changed its size");
}

static void peer_frame_ready(void) {
    if (!g_peer) return;
    PeerCtx *pc = (PeerCtx *)g_peer->context;
    if (!pc->activated) return;
    RFX_RECT r;
    if (pc->need_full || !A.dmg_any) {
        r.x = 0; r.y = 0; r.width = (UINT16)A.w; r.height = (UINT16)A.h;
        pc->need_full = false;
    } else {
        int x1 = A.dmg_x1 < 0 ? 0 : A.dmg_x1, y1 = A.dmg_y1 < 0 ? 0 : A.dmg_y1;
        int x2 = A.dmg_x2 > (int)A.w ? (int)A.w : A.dmg_x2, y2 = A.dmg_y2 > (int)A.h ? (int)A.h : A.dmg_y2;
        if (x2 <= x1 || y2 <= y1) return;
        r.x = (UINT16)x1; r.y = (UINT16)y1; r.width = (UINT16)(x2 - x1); r.height = (UINT16)(y2 - y1);
    }
    if (A.convert) convert_rect(r.x, r.y, r.x + r.width, r.y + r.height);
    if (!send_picture(pc, &r)) peer_drop("sending the picture failed");
}

// ---- RDP: connection life cycle ------------------------------------------------------------------

static BOOL peer_capabilities(freerdp_peer *client) {
    rdpSettings *st = client->context->settings;
    if (!freerdp_settings_get_bool(st, FreeRDP_RemoteFxCodec)) {
        LOGW("%s: the client does not offer RemoteFX, which is the only codec of the prototype", client->hostname);
        return FALSE;
    }
    return TRUE;
}

static BOOL peer_post_connect(freerdp_peer *client) {
    // Defense in depth: only NLA is enabled, but a client that got here
    // without having logged in is never served.
    if (!client->authenticated) {
        LOGW("%s: not authenticated, refused", client->hostname);
        return FALSE;
    }
    rdpSettings *st = client->context->settings;
    PeerCtx *pc = (PeerCtx *)client->context;
    // The desktop is as big as the captured output.
    if (freerdp_settings_get_uint32(st, FreeRDP_DesktopWidth) != A.w ||
        freerdp_settings_get_uint32(st, FreeRDP_DesktopHeight) != A.h) {
        freerdp_settings_set_uint32(st, FreeRDP_DesktopWidth, A.w);
        freerdp_settings_set_uint32(st, FreeRDP_DesktopHeight, A.h);
        client->context->update->DesktopResize(client->context);
    }
    rfx_context_reset(pc->rfx, A.w, A.h);
    rfx_context_set_pixel_format(pc->rfx, A.rfx_fmt);
    pc->sent_w = A.w;
    pc->sent_h = A.h;
    return TRUE;
}

static BOOL peer_activate(freerdp_peer *client) {
    PeerCtx *pc = (PeerCtx *)client->context;
    pc->activated = TRUE;
    pc->need_full = true;
    g_fail_streak = 0;
    g_lockouts = 0;
    LOGI("%s logged in, session started (%ux%u)", client->hostname, A.w, A.h);
    A.capture_wanted = true;
    A.next_capture_ms = 0;
    return TRUE;
}

static BOOL peer_context_new(freerdp_peer *client, rdpContext *ctx) {
    (void)client;
    PeerCtx *pc = (PeerCtx *)ctx;
    pc->rfx = rfx_context_new_ex(TRUE, freerdp_settings_get_uint32(ctx->settings, FreeRDP_ThreadingFlags));
    if (!pc->rfx) return FALSE;
    rfx_context_set_mode(pc->rfx, RLGR3);
    rfx_context_set_pixel_format(pc->rfx, PIXEL_FORMAT_BGRX32);
    pc->s = Stream_New(NULL, 1 << 16);
    return pc->s != NULL;
}

static void peer_context_free(freerdp_peer *client, rdpContext *ctx) {
    (void)client;
    PeerCtx *pc = (PeerCtx *)ctx;
    if (!pc) return;
    if (pc->s) Stream_Free(pc->s, TRUE);
    if (pc->rfx) rfx_context_free(pc->rfx);
    pc->s = NULL;
    pc->rfx = NULL;
}

static bool configure_peer(freerdp_peer *client) {
    rdpSettings *st = client->context->settings;
    bool ok = true;

    // Security. NLA only: the user is checked against the SAM file before
    // any session exists. Legacy RDP security and plain TLS (which would let
    // anybody in without a login) stay off.
    ok &= freerdp_settings_set_bool(st, FreeRDP_RdpSecurity, FALSE);
    ok &= freerdp_settings_set_bool(st, FreeRDP_TlsSecurity, FALSE);
    ok &= freerdp_settings_set_bool(st, FreeRDP_NlaSecurity, TRUE);
    ok &= freerdp_settings_set_bool(st, FreeRDP_ExtSecurity, FALSE);
    ok &= freerdp_settings_set_string(st, FreeRDP_NtlmSamFile, g_sam);

    // The certificate and its key.
    rdpCertificate *cert = freerdp_certificate_new_from_file(g_crt);
    rdpPrivateKey *key = freerdp_key_new_from_file(g_key);
    if (!cert || !key) {
        LOGE("cannot load %s / %s", g_crt, g_key);
        if (cert) freerdp_certificate_free(cert);
        if (key) freerdp_key_free(key);
        return false;
    }
    ok &= freerdp_settings_set_pointer_len(st, FreeRDP_RdpServerCertificate, cert, 1);
    ok &= freerdp_settings_set_pointer_len(st, FreeRDP_RdpServerRsaKey, key, 1);

    // Picture and input.
    ok &= freerdp_settings_set_bool(st, FreeRDP_RemoteFxCodec, TRUE);
    ok &= freerdp_settings_set_uint32(st, FreeRDP_ColorDepth, 32);
    ok &= freerdp_settings_set_bool(st, FreeRDP_SurfaceCommandsEnabled, TRUE);
    ok &= freerdp_settings_set_bool(st, FreeRDP_FastPathInput, TRUE);
    ok &= freerdp_settings_set_bool(st, FreeRDP_FastPathOutput, TRUE);
    ok &= freerdp_settings_set_bool(st, FreeRDP_DesktopResize, TRUE);
    ok &= freerdp_settings_set_uint32(st, FreeRDP_DesktopWidth, A.w);
    ok &= freerdp_settings_set_uint32(st, FreeRDP_DesktopHeight, A.h);
    // No audio, clipboard, drives or printers: not in the prototype.

    rdpInput *in = client->context->input;
    in->KeyboardEvent = on_keyboard;
    in->UnicodeKeyboardEvent = on_unicode;
    in->SynchronizeEvent = on_sync;
    in->MouseEvent = on_mouse;
    in->ExtendedMouseEvent = on_xmouse;

    client->Capabilities = peer_capabilities;
    client->PostConnect = peer_post_connect;
    client->Activate = peer_activate;
    return ok;
}

static BOOL listener_accepted(freerdp_listener *l, freerdp_peer *client) {
    (void)l;
    uint64_t t = now_ms();
    if (g_peer) {
        LOGW("%s: refused, a session is already running", client->hostname);
        return FALSE;
    }
    if (t < g_lockout_until_ms) {
        LOGW("%s: refused, too many failed logins (locked for %llu s more)", client->hostname,
             (unsigned long long)((g_lockout_until_ms - t) / 1000));
        return FALSE;
    }
    if (!A.session_ready) {
        LOGW("%s: refused, the screen capture is not ready", client->hostname);
        return FALSE;
    }
    client->ContextSize = sizeof(PeerCtx);
    client->ContextNew = peer_context_new;
    client->ContextFree = peer_context_free;
    if (!freerdp_peer_context_new(client)) return FALSE;
    if (!configure_peer(client) || !client->Initialize(client)) {
        freerdp_peer_context_free(client);
        return FALSE;
    }
    ((PeerCtx *)client->context)->accepted_ms = t;
    g_peer = client;
    LOGI("connection from %s", client->hostname);
    return TRUE;
}

static void peer_gone(void) {
    PeerCtx *pc = (PeerCtx *)g_peer->context;
    bool logged_in = pc->activated;
    LOGI("%s disconnected%s", g_peer->hostname, logged_in ? "" : " before the login was done");
    if (!logged_in) {
        // A failed login (or just a port scan). Too many in a row: lock.
        if (++g_fail_streak >= FAIL_LIMIT) {
            uint64_t span = LOCKOUT_BASE_MS << (g_lockouts < 5 ? g_lockouts : 5);
            if (span > LOCKOUT_MAX_MS) span = LOCKOUT_MAX_MS;
            g_lockouts++;
            g_fail_streak = 0;
            g_lockout_until_ms = now_ms() + span;
            LOGW("%d failed logins in a row: refusing connections for %llu s", FAIL_LIMIT,
                 (unsigned long long)(span / 1000));
        }
    }
    g_peer->Disconnect(g_peer);
    freerdp_peer_context_free(g_peer);
    freerdp_peer_free(g_peer);
    g_peer = NULL;
    release_all_keys();
    A.capture_wanted = false; // nobody looks: stop capturing
}

// ---- main loop ------------------------------------------------------------------------------------

static int fds_of(HANDLE *handles, DWORD n, struct pollfd *out, int at, int max) {
    for (DWORD i = 0; i < n && at < max; i++) {
        int fd = GetEventFileDescriptor(handles[i]);
        if (fd < 0) continue;
        out[at].fd = fd;
        out[at].events = POLLIN;
        out[at].revents = 0;
        at++;
    }
    return at;
}

static int serve(void) {
    freerdp_listener *listener = freerdp_listener_new();
    if (!listener) return EXIT_LISTEN;
    listener->PeerAccepted = listener_accepted;
    if (!listener->Open(listener, O.listen, (UINT16)O.port)) {
        LOGE("cannot listen on %s:%d (port in use? address not on this machine?)", O.listen, O.port);
        freerdp_listener_free(listener);
        return EXIT_LISTEN;
    }
    LOGI("listening on %s:%d, output %s, %ux%u", O.listen, O.port, A.target->name, A.w, A.h);

    while (g_running) {
        struct pollfd pfd[40];
        int n = 0;

        // Wayland: dispatch what is queued, then wait for more.
        while (wl_display_prepare_read(A.dpy) != 0) wl_display_dispatch_pending(A.dpy);
        if (wl_display_flush(A.dpy) < 0 && errno != EAGAIN) {
            wl_display_cancel_read(A.dpy);
            LOGE("lost the connection to the compositor");
            break;
        }
        pfd[n].fd = wl_display_get_fd(A.dpy);
        pfd[n].events = POLLIN;
        pfd[n].revents = 0;
        n++;

        HANDLE handles[32];
        DWORD hn = listener->GetEventHandles(listener, handles, 32);
        n = fds_of(handles, hn, pfd, n, 40);
        if (g_peer) {
            hn = g_peer->GetEventHandles(g_peer, handles, 32);
            n = fds_of(handles, hn, pfd, n, 40);
        }

        // Short enough for the picture rate and the login timeout.
        int timeout = g_peer ? 20 : 1000;
        int rc = poll(pfd, (nfds_t)n, timeout);
        if (rc < 0 && errno != EINTR) {
            wl_display_cancel_read(A.dpy);
            LOGE("poll: %s", strerror(errno));
            break;
        }
        if (rc > 0 && (pfd[0].revents & POLLIN)) {
            if (wl_display_read_events(A.dpy) < 0) {
                LOGE("lost the connection to the compositor");
                break;
            }
        } else {
            wl_display_cancel_read(A.dpy);
        }
        if (wl_display_dispatch_pending(A.dpy) < 0) {
            LOGE("Wayland protocol error: %s", strerror(wl_display_get_error(A.dpy)));
            break;
        }
        if (pfd[0].revents & (POLLERR | POLLHUP)) {
            LOGE("the compositor went away");
            break;
        }

        if (!listener->CheckFileDescriptor(listener)) LOGW("listener: error while accepting");

        if (g_peer) {
            PeerCtx *pc = (PeerCtx *)g_peer->context;
            if (!g_peer->CheckFileDescriptor(g_peer)) {
                peer_gone();
            } else if (!pc->activated && now_ms() - pc->accepted_ms > LOGIN_TIMEOUT_MS) {
                LOGW("%s: no login within 30 seconds, dropped", g_peer->hostname);
                peer_gone();
            }
        }

        if (A.capture_wanted && !A.frame_pending && now_ms() >= A.next_capture_ms) request_frame();
    }

    if (g_peer) peer_gone();
    listener->Close(listener);
    freerdp_listener_free(listener);
    return 0;
}

// ---- start up ------------------------------------------------------------------------------------

static int setup_wayland(void) {
    A.pend_rank = -1;
    A.dpy = wl_display_connect(NULL);
    if (!A.dpy) {
        LOGE("cannot connect to the compositor (WAYLAND_DISPLAY=%s)", getenv("WAYLAND_DISPLAY") ? getenv("WAYLAND_DISPLAY") : "(unset)");
        return EXIT_WAYLAND;
    }
    A.reg = wl_display_get_registry(A.dpy);
    wl_registry_add_listener(A.reg, &reg_listener, NULL);
    wl_display_roundtrip(A.dpy);
    wl_display_roundtrip(A.dpy); // the output names come in the second

    if (!A.outputs) {
        LOGE("the compositor has no output");
        return EXIT_WAYLAND;
    }
    // The list was built newest first; the first output the compositor
    // announced is the last in it.
    for (struct out *o = A.outputs; o; o = o->next) {
        if (O.output && *O.output) {
            if (!strcmp(o->name, O.output)) A.target = o;
        } else {
            A.target = o;
        }
    }
    if (!A.target) {
        LOGE("no output called `%s`; the outputs are:", O.output);
        for (struct out *o = A.outputs; o; o = o->next) LOGE("  %s", o->name);
        return EXIT_WAYLAND;
    }
    if (!create_capture() || !create_input()) return EXIT_WAYLAND;

    // Wait for the first `done`: the size of the screen and the buffer.
    for (int i = 0; i < 50 && !A.session_ready && g_running; i++) {
        if (wl_display_roundtrip(A.dpy) < 0) break;
    }
    if (!A.session_ready) {
        LOGE("the compositor did not answer the screen capture request");
        return EXIT_WAYLAND;
    }
    return 0;
}

static void usage(void) {
    fputs("usage: wmaker-rdp [OPTION]\n"
          "RDP server for wmaker-wl (prototype); wmaker-wl starts it by itself.\n\n"
          "  --listen ADDR       address to listen on (default 127.0.0.1)\n"
          "  --port N            port (default 3389)\n"
          "  --output NAME       output to share, e.g. DP-1 (default: the first)\n"
          "  --state-dir DIR     certificate, key and logins (default ~/.config/wmaker-wl/rdp)\n"
          "  --log FILE          log to FILE\n"
          "  --layout/--variant/--model/--options X\n"
          "                      xkb names of the keymap (what the compositor uses)\n"
          "  --add-user NAME     add or change a login, then exit\n"
          "  --fingerprint       print the SHA-256 of the server certificate, then exit\n",
          stderr);
}

static bool parse_args(int argc, char **argv) {
    for (int i = 1; i < argc; i++) {
        const char *a = argv[i];
        const char *v = (i + 1 < argc) ? argv[i + 1] : NULL;
#define TAKE(name, dst) if (!strcmp(a, name)) { if (!v) return false; dst = v; i++; continue; }
        TAKE("--listen", O.listen)
        TAKE("--output", O.output)
        TAKE("--state-dir", O.state_dir)
        TAKE("--log", O.log_file)
        TAKE("--layout", O.layout)
        TAKE("--variant", O.variant)
        TAKE("--model", O.model)
        TAKE("--options", O.options)
        TAKE("--add-user", O.add_user)
#undef TAKE
        if (!strcmp(a, "--port")) {
            if (!v) return false;
            char *end;
            long p = strtol(v, &end, 10);
            if (*end || p < 1 || p > 65535) return false;
            O.port = (int)p;
            i++;
        } else if (!strcmp(a, "--fingerprint")) {
            O.fingerprint = true;
        } else {
            return false;
        }
    }
    return true;
}

int main(int argc, char **argv) {
    if (!parse_args(argc, argv)) {
        usage();
        return EXIT_USAGE;
    }
    // Private files only: key, logins, log.
    umask(0077);
    if (!set_paths()) return EXIT_USAGE;

    if (O.add_user) return cmd_add_user(O.add_user);
    if (O.fingerprint) {
        char fp[160];
        if (!cert_fingerprint(fp, sizeof fp)) {
            fprintf(stderr, "wmaker-rdp: no certificate yet in %s (it is made at the first start)\n", O.state_dir);
            return EXIT_CERT;
        }
        printf("%s\n", fp);
        return 0;
    }

    // Started by the compositor, stderr goes nowhere: the log is a file then.
    static char default_log[4200];
    if (!O.log_file && !isatty(2)) {
        snprintf(default_log, sizeof default_log, "%s/wmaker-rdp.log", O.state_dir);
        O.log_file = default_log;
    }
    if (O.log_file) {
        int fd = open(O.log_file, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, 0600);
        if (fd >= 0) g_log = fdopen(fd, "a");
    }

    struct sigaction sa = { .sa_handler = on_signal };
    sigemptyset(&sa.sa_mask);
    sigaction(SIGTERM, &sa, NULL);
    sigaction(SIGINT, &sa, NULL);
    signal(SIGPIPE, SIG_IGN);

    if (!sam_has_users()) {
        LOGE("no RDP login yet: run `wmaker-rdp --add-user NAME` (it writes %s)", g_sam);
        return EXIT_NO_LOGIN;
    }
    if (!ensure_cert()) return EXIT_CERT;
    {
        char fp[160];
        if (cert_fingerprint(fp, sizeof fp)) LOGI("server certificate SHA-256 %s", fp);
    }
    if (strcmp(O.listen, "127.0.0.1") != 0 && strcmp(O.listen, "::1") != 0 && strcmp(O.listen, "localhost") != 0)
        LOGW("listening on %s: reachable from the network; use a firewall, a VPN or an SSH tunnel", O.listen);

    int rc = setup_wayland();
    if (rc != 0) return rc;
    rc = serve();

    release_all_keys();
    destroy_buffer();
    LOGI("stopped");
    return rc;
}
