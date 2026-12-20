#!/usr/bin/env python3
"""Generates the call tables of FineWine's Steam bridge across a VM.

Reads lsteamclient's unixlib.h and unixlib_generated.h (Valve's, from the tree that
scripts/build-steam-bridge.sh assembles) and writes:

  fws_tables_pe.c     for the guest stand-in: each call's params size (the compiler's
                      sizeof, so it is right for x64 and for 32-bit builds) and name.
  fws_tables_mac.cpp  for the Mac proxy: each call's sizes, what each field of its params
                      is (an interface handle, a buffer the Mac half returns, a pointer
                      into the game's memory, a value to keep as it is, ...) and the calls
                      that are refused across a VM, with the reason.
  fws_tables.h        the declarations, the table hash and the codes of the hand-written calls.

Both sides compare the table hash (FNV-1a of the call names, in order) at connection time.

Usage: gen_tables.py <lsteamclient tree> <output dir>

Copyright 2026 FineWine contributors. GPL-3.0-or-later.
"""
import os
import re
import sys

FNV_START = 0xcbf29ce484222325
FNV_PRIME = 0x100000001b3
MASK = (1 << 64) - 1

# Field kinds (fws_tables.h has the same numbers).
K_IFACE = 1        # struct u_iface: a handle the Mac half gave out; checked
K_IFACE_RET = 2    # struct u_iface _ret: a handle given out; remembered
K_BUFFER_RET = 3   # struct u_buffer _ret: a buffer of the Mac half; remembered for get_unix_buffer
K_RELOC = 4        # a pointer into the game's memory (64-bit only: moved to an arena)
K_OPAQUE = 5       # a pointer the Mac half only keeps and gives back (function, game object)
K_STRARRAY = 6     # w_SteamParamStringArray_t *: a pointer to pointers (64-bit only)
K_CONFIG = 7       # const SteamNetworkingConfigValue_t *: values that may hold a string; aux = count field
K_BUFFER_IN = 8    # struct u_buffer passed in (get_unix_buffer): must be one the Mac half returned

REFUSE = [
    # (test on the function name or a field's type, reason)
    (lambda fn, t: fn.startswith("ISteamMatchmakingServers_"), "the server browser keeps the game's objects"),
    (lambda fn, t: "SteamNetworkingMessage_t" in t, "networking messages point into memory on both sides"),
    (lambda fn, t: fn.startswith("steamclient_networking_message"), "networking messages point into memory on both sides"),
    (lambda fn, t: re.search(r"\bchar \*\*", t) is not None, "a list of strings that point into memory on the other side"),
    (lambda fn, t: "/*ISteamNetworking" in t or "CustomSignaling" in t, "custom signaling calls back into the game"),
    (lambda fn, t: "SteamDatagramRelayAuthTicket" in t, "relay tickets hold pointers"),
    (lambda fn, t: fn.endswith("_GetIVAC"), "VAC is not available"),
]

MANUAL = [
    "steamclient_init", "steamclient_init_registry", "steamclient_next_callback",
    "steamclient_set_callback_result", "steamclient_get_unix_buffer", "steamclient_CreateInterface",
    "steamclient_Steam_GetAPICallResult", "steamclient_Steam_BGetCallback",
    "steamclient_callback_message_receive", "steamclient_Steam_FreeLastCallback",
    "steamclient_Steam_ReleaseThreadLocalMemory", "steamclient_Steam_IsKnownInterface",
    "steamclient_Steam_NotifyMissingInterface",
]


def fnv(h, s):
    for c in s.encode():
        h ^= c
        h = (h * FNV_PRIME) & MASK
    h ^= 0xff
    return (h * FNV_PRIME) & MASK


def parse_structs(text):
    """struct name -> list of (type, field name) for every params struct."""
    out = {}
    for name, body in re.findall(r"^struct (\w+_params)\n\{\n(.*?)\n\};", text, re.M | re.S):
        fields = []
        for line in body.split("\n"):
            line = line.strip()
            if not line or line.startswith("/*") or line.startswith("#"):
                continue
            line = re.sub(r"/\*[^*]*\*/\s*$", "", line).strip().rstrip(";").strip()
            m = re.match(r"W32_PTR\((.*), (\w+), (.*)\)$", line)
            if m:
                fields.append(("W32_PTR " + m.group(3).strip(), m.group(2)))
                continue
            m = re.match(r"(.*\(\*W_CDECL (\w+)\)\(.*\))$", line)
            if m:
                fields.append(("FUNC " + m.group(1), m.group(2)))
                continue
            m = re.match(r"(.*\(\*(\w+)\)\[\d+\])$", line)     # char (*errMsg)[1024]
            if m:
                fields.append((m.group(1).replace(m.group(2), ""), m.group(2)))
                continue
            m = re.match(r"(.*?)(\w+)(\[\d+\])?$", line)
            if not m:
                raise SystemExit("cannot read field %r of %s" % (line, name))
            fields.append((m.group(1).strip() + (m.group(3) or ""), m.group(2)))
        out[name] = fields
    return out


def classify64(fn, fields):
    """(field list, refusal) for the 64-bit params."""
    kinds = []
    for i, (t, n) in enumerate(fields):
        for test, reason in REFUSE:
            if test(fn, t):
                return [], reason
        if t == "struct u_iface":
            kinds.append((n, K_IFACE_RET if n == "_ret" else K_IFACE, None))
        elif t == "struct u_buffer":
            kinds.append((n, K_BUFFER_IN if fn == "steamclient_get_unix_buffer" else K_BUFFER_RET, None))
        elif t.startswith("FUNC "):
            kinds.append((n, K_OPAQUE, None))
        elif "*" not in t:
            continue
        elif re.search(r"\bw_ISteam\w+ \*", t):
            kinds.append((n, K_OPAQUE, None))
        elif "SteamParamStringArray_t" in t:
            kinds.append((n, K_STRARRAY, None))
        elif "SteamNetworkingConfigValue_t" in t:
            count = next((m for _, m in fields if m.lower().startswith("noptions")), None)
            if not count:
                return [], "config values without a count"
            kinds.append((n, K_CONFIG, count))
        elif n == "_ret" and re.match(r"(const )?void \*$", t):
            return [], "returns a pointer of the Mac half"
        elif re.match(r"(const )?void \*$", t) and re.match(r"h[A-Z]", n):
            return [], "a handle of the Mac half typed as a pointer"
        elif "**" in t:
            return [], "a pointer to pointers"
        else:
            kinds.append((n, K_RELOC, None))
    return kinds, None


def classify32(fn, fields):
    kinds = []
    for i, (t, n) in enumerate(fields):
        if t == "struct u_iface":
            kinds.append((n, K_IFACE_RET if n == "_ret" else K_IFACE, None))
        elif t == "struct u_buffer":
            kinds.append((n, K_BUFFER_IN if fn == "steamclient_get_unix_buffer" else K_BUFFER_RET, None))
        elif "SteamNetworkingConfigValue_t" in t:
            count = next((m for _, m in fields if m.lower().startswith("noptions")), None)
            if not count:
                return [], "config values without a count"
            kinds.append((n, K_CONFIG, count))
    return kinds, None


def cstr(s):
    return '"' + s.replace("\\", "\\\\").replace('"', '\\"') + '"'


def main():
    tree, out = sys.argv[1], sys.argv[2]
    text = open(os.path.join(tree, "unixlib_generated.h")).read()
    manual = open(os.path.join(tree, "unixlib.h")).read()
    m = re.search(r"^enum unix_funcs\n\{\n(.*?)\n\};", text, re.M | re.S)
    names = [l.strip().rstrip(",") for l in m.group(1).split("\n") if l.strip() and not l.strip().startswith("unix_funcs_count")]
    names = [n[len("unix_"):] for n in names]
    structs = parse_structs(text)
    structs.update(parse_structs(manual))

    h = FNV_START
    for n in names:
        h = fnv(h, n)

    os.makedirs(out, exist_ok=True)
    with open(os.path.join(out, "fws_tables.h"), "w") as f:
        f.write("/* Generated by gen_tables.py; do not edit. */\n#ifndef FWS_TABLES_H\n#define FWS_TABLES_H\n\n")
        f.write("#include <stdint.h>\n\n")
        f.write("#define FWS_CALL_COUNT %du\n#define FWS_TABLE_HASH 0x%016xull\n\n" % (len(names), h))
        for i, n in enumerate(names):
            if n in MANUAL or n.startswith("steamclient_"):
                f.write("#define FWS_CODE_%s %d\n" % (n[len("steamclient_"):], i))
        f.write("\nenum fws_kind { FWS_K_IFACE = 1, FWS_K_IFACE_RET, FWS_K_BUFFER_RET, FWS_K_RELOC, FWS_K_OPAQUE,"
                " FWS_K_STRARRAY, FWS_K_CONFIG, FWS_K_BUFFER_IN };\n\n")
        f.write("struct fws_field { uint16_t offset; uint8_t kind; uint8_t pad; uint16_t aux; };\n")
        f.write("struct fws_call_info\n{\n    const char *name;\n    uint16_t size64, size32;\n"
                "    uint32_t fields64, nfields64, fields32, nfields32;\n"
                "    const char *refused64, *refused32;\n};\n\n")
        f.write("#ifdef __cplusplus\nextern \"C\" {\n#endif\n")
        f.write("extern const unsigned short fws_params_size[];\nextern const char *const fws_call_names[];\n")
        f.write("extern const struct fws_call_info fws_calls[];\nextern const struct fws_field fws_fields[];\n")
        f.write("#ifdef __cplusplus\n}\n#endif\n\n#endif\n")

    with open(os.path.join(out, "fws_tables_pe.c"), "w") as f:
        f.write("/* Generated by gen_tables.py; do not edit. */\n#include \"steamclient_private.h\"\n#include \"fws_tables.h\"\n\n")
        f.write("const unsigned short fws_params_size[] =\n{\n")
        for n in names:
            f.write("    %s,\n" % ("0" if n == "steamclient_init_registry" else "sizeof(struct %s_params)" % n))
        f.write("};\n\nconst char *const fws_call_names[] =\n{\n")
        for n in names:
            f.write("    %s,\n" % cstr(n))
        f.write("};\n")

    refused64 = refused32 = 0
    with open(os.path.join(out, "fws_tables_mac.cpp"), "w") as f:
        f.write("/* Generated by gen_tables.py; do not edit. */\n#include \"unix_private.h\"\n#include <stddef.h>\n"
                "#include \"fws_tables.h\"\n\n")
        fields = []
        calls = []
        for n in names:
            s64 = structs.get(n + "_params")
            s32 = structs.get("wow64_" + n + "_params")
            if s64 is None and s32 is None and n == "steamclient_init_registry":
                calls.append("    { %s, 0, 0, %d, 0, %d, 0, NULL, NULL }," % (cstr(n), len(fields), len(fields)))
                continue
            if s64 is None or s32 is None:
                raise SystemExit("no params struct for %s" % n)
            k64, r64 = classify64(n, s64)
            k32, r32 = classify32(n, s32)
            if r64 is None and r32 is not None:
                r64 = r32
            if r32 is None and r64 is not None and not r64.startswith("a pointer to pointers"):
                # the reasons that come from what the call does hold for 32-bit games too
                r32 = r64
            refused64 += r64 is not None
            refused32 += r32 is not None
            start64 = len(fields)
            for fname, kind, aux in k64 if r64 is None else []:
                a = "offsetof(struct %s_params, %s)" % (n, aux) if aux else "0"
                fields.append("    { offsetof(struct %s_params, %s), %d, 0, %s }," % (n, fname, kind, a))
            start32 = len(fields)
            for fname, kind, aux in k32 if r32 is None else []:
                a = "offsetof(struct wow64_%s_params, %s)" % (n, aux) if aux else "0"
                fields.append("    { offsetof(struct wow64_%s_params, %s), %d, 0, %s }," % (n, fname, kind, a))
            calls.append("    { %s, sizeof(struct %s_params), sizeof(struct wow64_%s_params), %d, %d, %d, %d, %s, %s },"
                         % (cstr(n), n, n, start64, start32 - start64, start32, len(fields) - start32,
                            cstr(r64) if r64 else "NULL", cstr(r32) if r32 else "NULL"))
        f.write("extern \"C\" const struct fws_field fws_fields[] =\n{\n" + "\n".join(fields) +
                "\n    { 0, 0, 0, 0 }\n};\n\n")
        f.write("extern \"C\" const struct fws_call_info fws_calls[] =\n{\n" + "\n".join(calls) + "\n};\n")
        # Layouts fwsteam-proxy.c relies on.
        f.write("\nstatic_assert(offsetof(w64_CallbackMsg_t, m_pubParam) == 8, \"CallbackMsg_t\");\n"
                "static_assert(sizeof(SteamNetworkingConfigValue_t) == 16, \"SteamNetworkingConfigValue_t\");\n"
                "static_assert(offsetof(SteamNetworkingConfigValue_t, m_val) == 8, \"SteamNetworkingConfigValue_t\");\n"
                "static_assert(offsetof(w64_SteamParamStringArray_t, m_nNumStrings) == 8, \"SteamParamStringArray_t\");\n"
                "static_assert(sizeof(struct u_iface) == 8 && sizeof(struct u_buffer) == 16, \"u_iface/u_buffer\");\n")
    print("%d calls, table %016x; refused across a VM: %d for 64-bit games, %d for 32-bit games"
          % (len(names), h, refused64, refused32))


if __name__ == "__main__":
    main()
