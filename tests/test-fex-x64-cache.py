#!/usr/bin/env python3
# SPDX-License-Identifier: LGPL-2.1-or-later
"""Offline tests on a small git archive. Never build or run the translator."""

import os
from pathlib import Path
import platform
import re
import runpy
import shutil
from string import Template
import subprocess
import sys
import tempfile
import unittest


REPO = Path(__file__).resolve().parents[1]
SCRIPT = REPO / 'scripts/fex-x64/apply-finewine-cache.py'
TOOL = runpy.run_path(str(SCRIPT))
PATCHES = REPO / 'patches/fex'
FEX = Path(os.environ.get('FEX_DARWIN_SOURCE', REPO / 'build/fex-darwin/lkd')).resolve() / 'fex'
PIN = 'ea5cd565957966dd12e8404cd955861b459e332f'
GENERATOR = 'FEXCore/Scripts/config_generator.py'
INTERFACE = 'FEXCore/Source/Interface/'
CORE = INTERFACE + 'Core/'
BRANCH = CORE + 'JIT/BranchOps.cpp'
DECODER = CORE + 'X86Tables/SecondaryTables.cpp'
DISPATCH = CORE + 'OpcodeDispatcher/SecondaryTables.h'
RESERVED = REPO / 'patches/fex-darwin/core/0001-reserved-guest-opcodes.patch'
GIT_ENV = dict(PATH='/usr/bin:/bin', GIT_ALLOW_PROTOCOL='', GIT_NO_LAZY_FETCH='1',
               GIT_NO_REPLACE_OBJECTS='1', GIT_OPTIONAL_LOCKS='0', GIT_CONFIG_GLOBAL=os.devnull)


class PatchTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory(dir='/tmp', prefix='finewine-cache.')
        self.addCleanup(tmp.cleanup)
        self.work = Path(tmp.name).resolve()
        self.root = self.work / 'FEX snapshot'
        self.root.mkdir()

    def snapshot(self, *extra):
        if not (FEX / '.git').exists() and 'FEX_DARWIN_SOURCE' not in os.environ:
            self.skipTest('need the pinned local voile-lkd/fex checkout')
        data = subprocess.check_output(['/usr/bin/git', '-C', FEX, 'archive', '--format=tar', PIN, '--',
                                        *TOOL['INPUTS'], BRANCH, GENERATOR, *extra], env=GIT_ENV, timeout=20)
        subprocess.run(['/usr/bin/tar', '-xf', '-'], input=data, cwd=self.root, check=True, timeout=10)

    def apply(self, error=None, script=SCRIPT):
        result = subprocess.run([sys.executable, '-IB', script, self.root], cwd=self.work,
                                capture_output=True, text=True, timeout=10)
        if error:
            self.assertNotEqual(result.returncode, 0)
            self.assertIn(error, result.stderr)
        else:
            self.assertEqual(result.returncode, 0, result.stderr)

    def contents(self):
        return {str(p.relative_to(self.root)): p.read_bytes() for p in self.root.rglob('*') if p.is_file()}

    def test_only_the_two_pinned_patches(self):
        self.assertEqual(list(TOOL['PATCHES']), ['0008', '0019'])
        for number, digest in TOOL['PATCHES'].items():
            patch, = PATCHES.glob(f'{number}-*.patch')
            TOOL['checked_text'](patch, digest)

    def test_refuses_checkout_even_inside_tmp(self):
        (self.work / '.git').touch()
        self.apply('refusing to patch a checkout')

    def test_changed_or_linked_frontend_never_partially_applies_cache(self):
        self.snapshot()
        frontend = self.root / CORE / 'Frontend.cpp'
        original = frontend.rename(self.work / 'original')
        for kind in ('modified', 'symlink', 'hard link'):
            with self.subTest(kind=kind):
                if kind == 'modified':
                    frontend.write_bytes(original.read_bytes() + b'\n')
                elif kind == 'symlink':
                    frontend.symlink_to(original)
                else:
                    os.link(original, frontend)
                before = self.contents()
                self.apply('unexpected contents' if kind == 'modified' else 'regular file')
                self.assertEqual(self.contents(), before)
                frontend.unlink()

    def test_modified_second_patch_leaves_all_inputs_intact(self):
        self.snapshot()
        copy = self.work / 'repo' / SCRIPT.relative_to(REPO)
        copy.parent.mkdir(parents=True)
        shutil.copyfile(SCRIPT, copy)
        patches = self.work / 'repo/patches/fex'
        patches.mkdir(parents=True)
        for number in ('0008', '0019'):
            patch, = PATCHES.glob(f'{number}-*.patch')
            (patches / patch.name).write_bytes(patch.read_bytes() + (b'\n' if number == '0019' else b''))
        before = self.contents()
        self.apply('unexpected contents', copy)
        self.assertEqual(self.contents(), before)

    def test_original_decoder_hunk_no_doorbell_patch_and_no_reapplication(self):
        self.snapshot()
        before = self.contents()
        self.apply()
        after = self.contents()
        self.assertEqual(before.keys(), after.keys())
        self.assertEqual({p for p in after if before[p] != after[p]},
                         {INTERFACE + 'Config/Config.json.in', CORE + 'LookupCache.h',
                          CORE + 'LookupCache.cpp', CORE + 'Frontend.cpp'})
        self.apply('already patched')
        self.assertEqual(self.contents(), after)
        # 0004 fits textually, but Darwin's HostTypeEnum::Unknown never rings the
        # Windows doorbell. Only 0019 should reverse cleanly to the exact input.
        for number, flags in [('0004', ['--check']), ('0019', ['--reverse'])]:
            patch, = PATCHES.glob(f'{number}-*.patch')
            subprocess.run(['/usr/bin/git', 'apply', *flags, patch], env=GIT_ENV, cwd=self.root,
                           check=True, timeout=10)
        self.assertEqual((self.root / CORE / 'Frontend.cpp').read_bytes(), before[CORE + 'Frontend.cpp'])

    def secondary_tables(self, platform_macro):
        # Keep the real conditional directives, but omit includes so no generated
        # headers or target SDK are needed. -undef removes the build host's macros.
        source = '\n'.join((self.root / path).read_text() for path in (DECODER, DISPATCH))
        source = re.sub(r'(?m)^[ \t]*#[ \t]*(?:include\b|pragma once).*$', '', source)
        cpp = shutil.which('clang++') or 'c++'
        output = subprocess.check_output([cpp, '-E', '-P', '-undef', '-nostdinc', '-x', 'c++',
                                          '-D' + platform_macro, '-'], input=source, text=True,
                                         cwd=self.work, timeout=10)

        def slots(name):
            table = re.search(r'\b' + name + r'\s*\[\s*\]\s*=\s*\{(.*?)\}\s*;', output, re.S)
            self.assertIsNotNone(table, name)
            # Both arrays encode {first opcode, count, payload}. Expand ranges so
            # a single invalid entry cannot stand in for two reserved opcodes.
            entries = {}
            body = ''.join(table[1].split()).rstrip(',')
            for row in re.split(r'(?<=\}),(?=\{)', body):
                start, count, payload = row[1:-1].split(',', 2)
                first = int(start, 0)
                for op in range(first, first + int(count, 0)):
                    self.assertNotIn(op, entries, f'{name}: overlapping opcode {op:#x}')
                    entries[op] = payload
            return entries

        return slots('TwoByteOpTable'), slots('OpDispatch_TwoByteOpTable')

    def test_reserved_guest_opcodes_after_cache_patches(self):
        self.snapshot(DECODER, DISPATCH)
        self.apply()  # The same 0008, 0019 sequence as build-host.sh.
        linux = self.secondary_tables('__linux__')
        win32 = self.secondary_tables('_WIN32')
        cmd = ['/usr/bin/git', 'apply', '-p1', '--whitespace=error-all', '--verbose']
        for flags in (['--check'], []):
            result = subprocess.run([*cmd, *flags, RESERVED], cwd=self.root, env=GIT_ENV,
                                    capture_output=True, text=True, timeout=10)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertNotIn('offset', result.stderr)

        self.assertEqual(self.secondary_tables('__linux__'), linux)
        self.assertEqual(self.secondary_tables('_WIN32'), win32)
        self.assertIn('sizeof(IR::SHA256Sum)', linux[0][0x3f])
        decoder, dispatch = self.secondary_tables('__APPLE__')
        for op, mnemonic, handler in ((0x3e, 'CALLBACKRET', 'CallbackReturnOp'), (0x3f, 'ALTINST', 'ThunkOp')):
            with self.subTest(opcode=hex(op)):
                self.assertIn(f'"{mnemonic}",TYPE_INST,', linux[0][op])
                self.assertEqual(linux[1][op], '&OpDispatchBuilder::' + handler)
                self.assertNotIn(op, win32[0])
                self.assertNotIn(op, win32[1])
                self.assertEqual(decoder[op], 'X86InstInfo{"",TYPE_INVALID,FLAGS_NO_OVERLAY,0}')
                self.assertNotIn(op, dispatch)

    def test_real_config_generator_exposes_the_host_option(self):
        self.snapshot()
        self.apply()
        values = self.work / 'ConfigValues.inl'
        subprocess.run([sys.executable, '-IB', GENERATOR, INTERFACE + 'Config/Config.json.in', values,
                        'FEX.1', 'ConfigOptions.inl'], cwd=self.root, check=True, timeout=10)
        options = values.read_text().splitlines()
        self.assertIn('OPT_BOOL (EMULATION, COMPACTBLOCKRECORDS, CompactBlockRecords, false)', options)
        self.assertIn('OPT_BOOL (DEBUG, GDBSERVER, GdbServer, false)', options)
        header = (self.root / CORE / 'LookupCache.h').read_text()
        self.assertIn('FEX_CONFIG_OPT(CompactBlockRecords, COMPACTBLOCKRECORDS)', header)

    @unittest.skipUnless((platform.system(), platform.machine()) == ('Darwin', 'arm64'), 'native arm64 only')
    def test_record_invalidation_and_partial_length(self):
        self.snapshot()
        self.apply()
        # Exercise the patched C++ fragments, not a Python reimplementation.
        # Substitute only containers, the lock and the L1/L2 eviction sink.
        header = (self.root / CORE / 'LookupCache.h').read_text()
        cache = (self.root / CORE / 'LookupCache.cpp').read_text()
        frontend = (self.root / CORE / 'Frontend.cpp').read_text()
        part = TOOL['fragment']
        code = PROBE.substitute(
            records=part(header, '  fextl::robin_map<uint64_t, fextl::robin_set<uint64_t>> CachedCodePages;',
                         '  uintptr_t PagePointer;'),
            add=part(header[header.index('  void CacheBlockMapping('):], '    if (CompactBlockRecords())', '    // Do L1'),
            invalidate=part(header, '  bool InvalidateCacheRange(', '  void AddBlockLink('),
            clear=part(cache, '  CachedCodePages.clear();', '\n}'),
            fault=part(frontend, '      if (DecodeInst->InstSize == 0', '\n    }'))
        exe = self.work / 'probe'
        subprocess.run(['/usr/bin/clang++', '-arch', 'arm64', '-std=c++17', '-x', 'c++', '-', '-o', exe],
                       cwd=self.work, input=code, text=True, check=True, timeout=60)
        subprocess.run([exe], cwd=self.work, check=True, timeout=10)


PROBE = Template('''
#include <algorithm>
#include <cassert>
#include <cstdint>
#include <unordered_map>
#include <unordered_set>
#include <vector>
namespace fextl {
using std::vector;
template<class K, class V> using robin_map = std::unordered_map<K, V>;
template<class K> using robin_set = std::unordered_set<K>;
}
struct Cache {
  bool compact;
  bool CompactBlockRecords() { return compact; }
  Cache* Shared = this;
  int AcquireWriteLock() { return 0; }
  std::vector<uint64_t> dropped;
  void InvalidateCache(uint64_t addr, int) { dropped.push_back(addr); }
  struct Mapping { std::vector<uint64_t> CodePages; };
  $records
  void add(uint64_t Address, Mapping Entry) { $add }
  void clear() { $clear }
  $invalidate
};
enum class DecodedBlockStatus { PARTIAL_DECODE_INST, NOEXEC_INST };
struct Inst { unsigned InstSize; };
DecodedBlockStatus fault(unsigned InstructionSize, Inst* DecodeInst) {
  constexpr unsigned MAX_INST_SIZE = 15;
  $fault
}
int main() {
  for (bool compact : {false, true}) {
    Cache c{compact};
    for (int i = 0; i < 2; ++i) {
      c.add(0x2005, {{0x2000}});
      c.add(0x1ffe, {{0x1000, 0x2000}});
      c.add(0x100000003ULL, {{0x4000}});
    }
    if (compact) {
      assert(c.CachedCodePages.empty() && c.FarCodePages.size() == 1);
      assert((c.CompactCodePages.at(2) == std::vector<int32_t>{-2, 5}));
    } else {
      assert(c.CompactCodePages.empty() && c.FarCodePages.empty());
    }
    assert(c.InvalidateCacheRange(0x2000, 1));
    std::sort(c.dropped.begin(), c.dropped.end());
    assert((c.dropped == std::vector<uint64_t>{0x1ffe, 0x2005}));
    c.dropped.clear();
    assert(!c.InvalidateCacheRange(0x2000, 1));
    assert(c.InvalidateCacheRange(0x4000, 1)); // far record only
    assert(c.dropped == std::vector<uint64_t>{0x100000003ULL});
    c.dropped.clear();
    assert(c.InvalidateCacheRange(0, 0x10000)); // scan the map, not individual pages
    assert(c.dropped == std::vector<uint64_t>{0x1ffe});
    c.add(0x1000, {{0x1000, 0x100000000ULL}});
    c.clear();
    assert(!c.InvalidateCacheRange(0, 1ULL << 47));
  }
  using Status = DecodedBlockStatus;
  Inst inst{0};
  assert(fault(0, &inst) == Status::NOEXEC_INST && inst.InstSize == 0);
  assert(fault(15, &inst) == Status::NOEXEC_INST && inst.InstSize == 0);
  assert(fault(2, &inst) == Status::PARTIAL_DECODE_INST && inst.InstSize == 2);
  assert(fault(3, &inst) == Status::PARTIAL_DECODE_INST && inst.InstSize == 2);
}
''')


if __name__ == '__main__':
    unittest.main()
