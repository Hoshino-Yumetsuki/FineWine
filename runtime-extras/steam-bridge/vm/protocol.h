/* FineWine's Steam bridge across a VM: the wire format.
 *
 * Shared by the guest stand-in (steamclient.dll / steamclient64.dll), the guest helper
 * (fwsteam.exe), the Mac proxy (fwsteam-proxy) and the file sender (fwsteam-send).
 * See README.md in this folder for the design.
 *
 * Every message is a frame: a 12-byte header, then `len` bytes. All integers are
 * little-endian. Between the stand-in and the helper (a named pipe) `conn` is 0; the helper
 * gives each pipe a connection number and rewrites `conn` on the channel, both ways.
 *
 * Copyright 2026 FineWine contributors. GPL-3.0-or-later.
 */
#ifndef FWS_PROTOCOL_H
#define FWS_PROTOCOL_H

#include <stdint.h>

#define FWS_MAGIC        0x42535746u   /* "FWSB" */
#define FWS_PROTOCOL     2u            /* 1 was the lost bridge of 2026-12-15 */
#define FWS_MAX_FRAME    (256u * 1024u)
#define FWS_PAGE         16384u        /* the proxy's page; fetches are whole pages */
#define FWS_GUEST_PAGE   4096u
#define FWS_MAX_CONNS    64u

/* The guest's port writes and reads stay at or under 4 KiB (Seemless runner §2A.9). */
#define FWS_CHANNEL_CHUNK 4096u

#pragma pack(push, 1)
struct fws_header
{
    uint32_t magic;
    uint16_t type;
    uint16_t conn;
    uint32_t len;
};

/* ---- Steam calls (channel "steam") ---- */

enum fws_type
{
    /* guest -> Mac */
    FWS_HELLO = 1,       /* conn 0: struct fws_hello, repeated until WELCOME */
    FWS_OPEN = 2,        /* struct fws_open: a game process connected to the helper */
    FWS_CALL = 3,        /* struct fws_call, then the params */
    FWS_DATA = 4,        /* struct fws_data, then the page: answer to FETCH */
    FWS_CLOSE = 5,       /* no body: the game process went away */
    FWS_EXITED = 6,      /* conn 0, uint32 exit code: the game has ended */
    FWS_LOG = 7,         /* text for the proxy's log (capped, made printable) */
    FWS_STORED = 8,      /* answer to STORE: uint32 status (0 = all written) */

    /* Mac -> guest */
    FWS_WELCOME = 64,    /* conn 0: struct fws_welcome */
    FWS_OPENED = 65,     /* uint32 status: 0 accepted, else refused */
    FWS_FETCH = 66,      /* struct fws_fetch: send me this page */
    FWS_STORE = 67,      /* struct fws_store, then bytes: write these into your memory */
    FWS_RESULT = 68,     /* struct fws_result, then the params as the call left them */
    FWS_BYE = 69,        /* conn 0: uint32 code, then text; the proxy is going away */
};

struct fws_hello
{
    uint32_t protocol;
    uint32_t guest_pid;      /* the helper */
    uint64_t table;          /* hash of the unix call table (names, in order) */
    uint64_t nonce;          /* random per helper run: WELCOME echoes it */
};

struct fws_welcome
{
    uint32_t protocol;
    uint32_t status;         /* 0 ok; 1 protocol differs; 2 table differs */
    uint64_t table;
    uint64_t nonce;
    uint32_t proxy_pid;
};

struct fws_open
{
    uint32_t pid;
    uint32_t bits;           /* 32 or 64 */
    uint64_t table;
    /* then the program's name, up to 260 bytes, not terminated */
};

struct fws_call
{
    uint32_t code;           /* index in lsteamclient's unix call table */
    uint32_t seq;
    /* then the params, exactly as long as the table says for this code and bitness */
};

struct fws_fetch
{
    uint64_t addr;           /* multiple of FWS_PAGE */
    uint32_t len;            /* FWS_PAGE */
};

struct fws_data
{
    uint64_t addr;
    uint32_t len;
    uint32_t readable;       /* bit n: guest page n (4 KiB) could be read; others are zeros */
    /* then len bytes */
};

struct fws_store
{
    uint64_t addr;
    uint32_t len;
    /* then len bytes */
};

struct fws_result
{
    uint32_t seq;
    uint32_t status;         /* NTSTATUS of the call, as Wine would give it */
    /* then the params */
};

/* ---- File copy (channel "files"): fwsteam-send -> fwsteam.exe ---- */

enum fws_copy_type
{
    FWS_COPY_HELLO = 1,      /* guest -> Mac: struct fws_copy_hello, repeated until the Mac answers */
    FWS_FILES_BEGIN = 101,   /* Mac -> guest: struct fws_files_begin, then the build id */
    FWS_FILE_BEGIN = 102,    /* struct fws_file_begin, then the relative path ('/' separated, UTF-8) */
    FWS_FILE_DATA = 103,     /* bytes */
    FWS_FILE_END = 104,      /* 32-byte SHA-256 of the file */
    FWS_FILES_END = 105,     /* no body */
    FWS_COPY_DONE = 106,     /* guest -> Mac: uint32 status, then text */
};

struct fws_copy_hello
{
    uint32_t protocol;
    uint32_t guest_pid;
    uint64_t nonce;
};

struct fws_files_begin
{
    uint32_t protocol;
    uint32_t files;
    uint64_t bytes;
    uint64_t nonce;          /* the guest's, echoed */
};

struct fws_file_begin
{
    uint64_t size;
};
#pragma pack(pop)

#define FWS_COPY_MAX_FILES  64u
#define FWS_COPY_MAX_BYTES  (256ull * 1024 * 1024)
#define FWS_COPY_MAX_PATH   200u

/* FNV-1a, for the table hash. */
static inline uint64_t fws_fnv1a(uint64_t h, const char *s)
{
    while (*s) { h ^= (unsigned char)*s++; h *= 0x100000001b3ull; }
    h ^= 0xff; h *= 0x100000001b3ull;   /* separator */
    return h;
}
#define FWS_FNV_START 0xcbf29ce484222325ull

#endif /* FWS_PROTOCOL_H */
