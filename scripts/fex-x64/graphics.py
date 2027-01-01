# SPDX-License-Identifier: LGPL-2.1-or-later
"""Map the typed FineWineCore plan to the native Neptune renderer only."""

import re
import stat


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
    if type(mib) is not int or not 0 <= mib <= ((1 << 33) - 1) * 1024 or mib % 1024:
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
