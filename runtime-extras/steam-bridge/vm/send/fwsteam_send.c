/* fwsteam-send: sends the bridge's guest files to fwsteam.exe over a Seemless byte channel.
 *
 *   fwsteam-send --channel <socket> --tree <folder> [--timeout S]
 *
 * Waits for the guest helper's hello (it repeats it), then sends every regular file under
 * the folder with its SHA-256, and exits 0 when the helper says all were written.
 *
 * Copyright 2026 FineWine contributors. GPL-3.0-or-later.
 */
#include <CommonCrypto/CommonDigest.h>
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <time.h>
#include <unistd.h>

#include "protocol.h"

static int chan = -1;
static int timeout_s = 120;
static time_t deadline;

static void die(const char *fmt, const char *arg)
{
    fprintf(stderr, "fwsteam-send: ");
    fprintf(stderr, fmt, arg);
    fputc('\n', stderr);
    exit(1);
}

static int write_all(const void *buf, size_t n)
{
    const char *p = buf;
    while (n)
    {
        ssize_t r = write(chan, p, n);
        if (r < 0 && errno == EINTR) continue;
        if (r <= 0) return -1;
        p += r;
        n -= (size_t)r;
    }
    return 0;
}

static void send_frame(uint16_t type, const void *a, size_t alen, const void *b, size_t blen)
{
    struct fws_header h = { FWS_MAGIC, type, 0, (uint32_t)(alen + blen) };
    if (write_all(&h, sizeof(h)) || (alen && write_all(a, alen)) || (blen && write_all(b, blen)))
        die("the channel closed%s", "");
}

static int read_all(void *buf, size_t n)
{
    char *p = buf;
    while (n)
    {
        int left = (int)(deadline - time(NULL));
        if (left <= 0) return -2;
        struct pollfd pf = { chan, POLLIN, 0 };
        int r = poll(&pf, 1, left * 1000);
        if (r < 0 && errno == EINTR) continue;
        if (r == 0) return -2;
        ssize_t got = read(chan, p, n);
        if (got < 0 && errno == EINTR) continue;
        if (got <= 0) return -1;
        p += got;
        n -= (size_t)got;
    }
    return 0;
}

static int read_frame(struct fws_header *h, uint8_t *body, int resync)
{
    int e = read_all(h, sizeof(*h));
    if (e) return e;
    while (h->magic != FWS_MAGIC)
    {
        if (!resync) return -3;
        memmove(h, (uint8_t *)h + 1, sizeof(*h) - 1);
        if ((e = read_all((uint8_t *)h + sizeof(*h) - 1, 1))) return e;
    }
    if (h->len > FWS_MAX_FRAME) return -3;
    return read_all(body, h->len);
}

struct file { char rel[FWS_COPY_MAX_PATH + 1]; char path[1024]; uint64_t size; };
static struct file files[FWS_COPY_MAX_FILES];
static unsigned nfiles;
static uint64_t total;

static void walk(const char *root, const char *rel)
{
    char dir[1024];
    snprintf(dir, sizeof(dir), "%s%s%s", root, *rel ? "/" : "", rel);
    DIR *d = opendir(dir);
    if (!d) die("cannot open %s", dir);
    struct dirent *e;
    while ((e = readdir(d)))
    {
        if (e->d_name[0] == '.') continue;
        char r[FWS_COPY_MAX_PATH + 1], full[1024];
        if ((size_t)snprintf(r, sizeof(r), "%s%s%s", rel, *rel ? "/" : "", e->d_name) >= sizeof(r)) die("path too long: %s", e->d_name);
        snprintf(full, sizeof(full), "%s/%s", root, r);
        struct stat st;
        if (lstat(full, &st)) die("cannot read %s", full);
        if (S_ISDIR(st.st_mode)) { walk(root, r); continue; }
        if (!S_ISREG(st.st_mode)) continue;
        if (nfiles == FWS_COPY_MAX_FILES) die("too many files in %s", root);
        snprintf(files[nfiles].rel, sizeof(files[nfiles].rel), "%s", r);
        snprintf(files[nfiles].path, sizeof(files[nfiles].path), "%s", full);
        files[nfiles].size = (uint64_t)st.st_size;
        total += (uint64_t)st.st_size;
        nfiles++;
    }
    closedir(d);
}

static int by_name(const void *a, const void *b) { return strcmp(((const struct file *)a)->rel, ((const struct file *)b)->rel); }

int main(int argc, char **argv)
{
    const char *socket_path = NULL, *tree = NULL;
    for (int i = 1; i < argc; i++)
    {
        if (!strcmp(argv[i], "--channel") && i + 1 < argc) socket_path = argv[++i];
        else if (!strcmp(argv[i], "--tree") && i + 1 < argc) tree = argv[++i];
        else if (!strcmp(argv[i], "--timeout") && i + 1 < argc) timeout_s = atoi(argv[++i]);
        else { fprintf(stderr, "usage: fwsteam-send --channel <socket> --tree <folder> [--timeout S]\n"); return 2; }
    }
    if (!socket_path || !tree) { fprintf(stderr, "usage: fwsteam-send --channel <socket> --tree <folder> [--timeout S]\n"); return 2; }
    signal(SIGPIPE, SIG_IGN);
    walk(tree, "");
    qsort(files, nfiles, sizeof(files[0]), by_name);
    if (!nfiles) die("nothing to send in %s", tree);
    if (total > FWS_COPY_MAX_BYTES) die("too much to send in %s", tree);

    struct sockaddr_un sa = { .sun_family = AF_UNIX };
    if (strlen(socket_path) >= sizeof(sa.sun_path)) die("channel path too long: %s", socket_path);
    strcpy(sa.sun_path, socket_path);
    chan = socket(AF_UNIX, SOCK_STREAM, 0);
    if (chan < 0 || connect(chan, (struct sockaddr *)&sa, sizeof(sa))) die("cannot open the channel %s", socket_path);

    uint8_t *body = malloc(FWS_MAX_FRAME);
    struct fws_header h;
    deadline = time(NULL) + timeout_s;
    struct fws_copy_hello hello;
    for (;;)
    {
        int e = read_frame(&h, body, 1);
        if (e == -2) die("no hello from the guest%s", "");
        if (e) die("the channel closed before the guest said hello%s", "");
        if (h.type == FWS_COPY_HELLO && h.len == sizeof(hello)) { memcpy(&hello, body, sizeof(hello)); break; }
    }
    /* An earlier helper's hellos can still be in the channel ahead of the live one's; the
     * live helper repeats its hello every second, so the newest within 1.5 s is it. */
    struct timespec t0, now;
    clock_gettime(CLOCK_MONOTONIC, &t0);
    for (;;)
    {
        clock_gettime(CLOCK_MONOTONIC, &now);
        long spent = (now.tv_sec - t0.tv_sec) * 1000 + (now.tv_nsec - t0.tv_nsec) / 1000000;
        if (spent >= 1500) break;
        struct pollfd pf = { chan, POLLIN, 0 };
        if (poll(&pf, 1, (int)(1500 - spent)) <= 0) break;
        deadline = time(NULL) + 2;
        if (read_frame(&h, body, 1)) break;
        if (h.type == FWS_COPY_HELLO && h.len == sizeof(hello)) memcpy(&hello, body, sizeof(hello));
    }
    if (hello.protocol != FWS_PROTOCOL) die("the guest helper speaks another protocol%s", "");
    fprintf(stderr, "fwsteam-send: guest helper %u; sending %u files, %llu bytes\n", hello.guest_pid, nfiles, (unsigned long long)total);

    struct fws_files_begin b = { FWS_PROTOCOL, nfiles, total, hello.nonce };
    send_frame(FWS_FILES_BEGIN, &b, sizeof(b), NULL, 0);
    uint8_t *chunk = malloc(32768);
    for (unsigned i = 0; i < nfiles; i++)
    {
        int fd = open(files[i].path, O_RDONLY);
        if (fd < 0) die("cannot open %s", files[i].path);
        struct fws_file_begin fb = { files[i].size };
        send_frame(FWS_FILE_BEGIN, &fb, sizeof(fb), files[i].rel, strlen(files[i].rel));
        CC_SHA256_CTX ctx;
        CC_SHA256_Init(&ctx);
        uint64_t sent = 0;
        for (;;)
        {
            ssize_t n = read(fd, chunk, 32768);
            if (n < 0) die("cannot read %s", files[i].path);
            if (n == 0) break;
            CC_SHA256_Update(&ctx, chunk, (CC_LONG)n);
            send_frame(FWS_FILE_DATA, chunk, (size_t)n, NULL, 0);
            sent += (uint64_t)n;
        }
        close(fd);
        if (sent != files[i].size) die("%s changed while it was sent", files[i].path);
        uint8_t digest[32];
        CC_SHA256_Final(digest, &ctx);
        send_frame(FWS_FILE_END, digest, 32, NULL, 0);
        fprintf(stderr, "fwsteam-send: %s (%llu bytes)\n", files[i].rel, (unsigned long long)sent);
    }
    send_frame(FWS_FILES_END, NULL, 0, NULL, 0);

    deadline = time(NULL) + timeout_s;
    for (;;)
    {
        int e = read_frame(&h, body, 0);
        if (e) die("no answer from the guest%s", "");
        if (h.type == FWS_COPY_HELLO) continue;
        if (h.type == FWS_COPY_DONE && h.len >= 4)
        {
            uint32_t status;
            memcpy(&status, body, 4);
            fprintf(stderr, "fwsteam-send: the guest says: %.*s\n", (int)(h.len - 4), body + 4);
            return status ? 1 : 0;
        }
    }
}
