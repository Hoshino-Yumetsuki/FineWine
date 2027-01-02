# SPDX-License-Identifier: LGPL-2.1-or-later
"""Separate native Neptune policy from guest-only WineD3D/Mesa controls."""

import re
import stat


MAX_GIB = (1 << 33) - 1  # ShaderCacheLimit.maximumGiB on this 64-bit target.


def guest_graphics_environment(options):
    """Use only the bundled surfaceless EGL stack, never host GL or a caller-supplied path."""
    dxmt = options.get('dxmt', {})
    if not isinstance(dxmt, dict):
        raise ValueError('invalid guest graphics plan')
    if not {'wineD3D', 'wineD3D9', 'mesaShaderMiB'}.intersection(dxmt):
        return {}
    mib = dxmt.get('mesaShaderMiB')
    split = 'wineD3D9' in dxmt
    if (split and 'wineD3D' in dxmt or dxmt.get('wineD3D9' if split else 'wineD3D') is not True
            or type(mib) is not int
            or not 0 <= mib <= MAX_GIB * 1024 or mib % 1024):
        raise ValueError('invalid WineD3D/Mesa options')
    # Debian Mesa interprets 0 and "unlimited" as the one-GiB default.
    # Saturate unlimited at the largest addressable cache instead.
    guest = options.get('guestOptions', {})
    if not isinstance(guest, dict):
        raise ValueError('invalid guest options')
    mib = guest.get('mesaCacheMiB', mib)
    if type(mib) is not int or not 0 <= mib <= MAX_GIB * 1024:
        raise ValueError('invalid guest cache limit')
    limit = f'{mib}M' if mib % 1024 else f'{mib // 1024 or MAX_GIB}G'
    routing = {'FINEWINE_FEX_D3D9_ONLY': '1'} if split else {}
    return {**routing, 'FINEWINE_FEX_SOFTWARE_GL': '1', '__EGL_VENDOR_LIBRARY_FILENAMES': '/opt/finewine/50_mesa.json',
            'EGL_PLATFORM': 'surfaceless', 'LIBGL_ALWAYS_SOFTWARE': '1', 'GALLIUM_DRIVER': 'llvmpipe',
            'MESA_SHADER_CACHE_DIR': '/home/user/.cache/mesa', 'MESA_SHADER_CACHE_MAX_SIZE': limit}


def renderer_environment(options, state, safe_directory):
    # Old plan helpers and an explicitly disabled archive both omit the size.
    # DXMT_SHADER_CACHE_PATH is a separate translation cache, not a PSO archive.
    dxmt = options.get('dxmt', {})
    if not isinstance(dxmt, dict) or type(dxmt.get('logArchive', False)) is not bool:
        raise ValueError('invalid DXMT graphics plan')
    if 'pipelineArchiveMiB' not in dxmt:
        return {}
    mib = dxmt['pipelineArchiveMiB']
    # Match ShaderCacheLimit.maximumGiB on the arm64 host. In particular, a
    # JSON false must never become zero (unlimited) at the process boundary.
    if type(mib) is not int or not 0 <= mib <= MAX_GIB * 1024 or mib % 1024:
        raise ValueError('invalid DXMT pipeline archive limit')
    archive = safe_directory(state / 'dxmt-pipelines')
    # The runner owns the prefix lock here, before any renderer is started.
    # A Neptune worker starting later cannot safely remove another's partial
    # write. Only reclaim 0022's time-pid-chunk files left by a killed worker.
    for path in archive.glob('*.mtlarchive.tmp'):
        if re.fullmatch(r'[0-9]+-[0-9]+-[0-9]+\.mtlarchive\.tmp', path.name) and stat.S_ISREG(path.lstat().st_mode):
            path.unlink()
    env = {'FW_DXMT_PIPELINE_ARCHIVE_DIR': str(archive),
           'FW_DXMT_PIPELINE_ARCHIVE_MAX_MB': str(mib)}
    if options.get('recordDXMT') is True:
        # No Mac file-provider paths, guest paths, shared shader lists or
        # arbitrary environment overrides. The recorder also checks MNT_LOCAL.
        path = state.as_posix().casefold() + '/'
        if '/library/mobile documents/' not in path and '/library/cloudstorage/' not in path:
            recipes = safe_directory(state / 'dxmt-recipes')
            if recipes.lstat().st_mode & 0o077:
                raise ValueError('non-private DXMT recording directory')
            env['FW_DXMT_RECIPES_DIR'] = str(recipes)
    if dxmt.get('logArchive'):
        env['FW_DXMT_PIPELINE_ARCHIVE_LOG'] = '1'
    return env
