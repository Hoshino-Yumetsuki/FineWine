/* SPDX-License-Identifier: MIT */
/* cc -std=c11 -Wall -Werror -I<patched mesa>/src tests/kosmickrisp/frame-stats.c -o frame-stats */
#include <assert.h>
#include <stdio.h>
#include "vulkan/wsi/wsi_metal_frame_stats.h"

int main(void)
{
   struct wsi_metal_frame_stats s = {0}, other = {0};
   struct wsi_metal_report r = {0};
   struct wsi_metal_activity a = {0};
   /* Discard repeated/late/unshown timestamps. A hidden window breaks
    * the interval, not the accumulated sample. */
   assert(!wsi_metal_frame_tick(&s, 1, false, a, &r));
   assert(!wsi_metal_frame_tick(&s, 0, false, a, &r));
   assert(!wsi_metal_frame_tick(&s, 1, false, a, &r));
   assert(!wsi_metal_frame_tick(&s, .5, false, a, &r));
   assert(!wsi_metal_frame_tick(&s, 1.05, false, a, &r));
   assert(!wsi_metal_frame_tick(&s, 0, true, a, &r));
   assert(!wsi_metal_frame_tick(&s, 20, false, a, &r));
   assert(s.report.intervals == 1 && !s.report.slow);
   assert(!wsi_metal_frame_tick(&other, 25, false, a, &r));
   /* A call spans two callback intervals. Another begins and ends
    * between callbacks. The archive and a wait can overlap. */
   a.active++;
   assert(!wsi_metal_frame_tick(&s, 20.08, false, a, &r));
   a.active--;
   a.pipelines++;
   assert(!wsi_metal_frame_tick(&s, 20.20, false, a, &r));
   a.libraries++;
   assert(!wsi_metal_frame_tick(&s, 20.30, false, a, &r));
   a.hits++;
   a.waits++;
   assert(!wsi_metal_frame_tick(&s, 20.36, false, a, &r));
   assert(!wsi_metal_frame_tick(&s, 20.60, false, a, &r));
   for (unsigned i = 1; i <= 467; ++i)
      assert(!wsi_metal_frame_tick(&s, 20.60 + i * .02, false, a, &r));
   assert(wsi_metal_frame_tick(&s, 29.96, false, a, &r));
   assert(r.intervals == 474 && r.slow == 5 && r.severe == 2);
   assert(r.p99_ms == 60 && r.max_ms > 239.99 && r.max_ms < 240.01);
   assert(r.builds == 3 && r.only_hits == 1 && r.waits == 1);
   assert(!other.report.intervals && !s.report.intervals);
   assert(!wsi_metal_frame_tick(&s, 30.02, false, a, &r));
   assert(!s.report.builds && !s.report.only_hits && !s.report.waits);
   assert(wsi_metal_frame_tick(&s, 41, false, a, &r));
   assert(r.intervals == 2 && r.p99_ms == 1000 && r.max_ms > 10979);
   assert(r.severe_builds == 0 && !r.measured && !r.vm_pairs);

   /* Preparation belongs to the displayed drawable. A late callback for an
    * older frame must not advance its time or the process counters. */
   s = (struct wsi_metal_frame_stats){0};
   a = (struct wsi_metal_activity){ .prepared = 49.96, .vm_valid = true, .callback_ns = 50001000000ull,
                                   .cpu = {.signals = 64, .system_us = 100, .user_us = 50, .valid = true},
                                   .decompressions = UINT32_MAX - 2 };
   assert(!wsi_metal_frame_tick(&s, 50, false, a, &r));
   a.prepared += .12;
   a.acquire_start = 50.00;
   a.acquire_end = 50.03;
   a.decompressions = 2;
   a.swapins++;
   a.active = 1;
   a.acquire_ms = 8;
   a.footprint_mib = 1234;
   a.callback_ns = 50125000000ull;
   a.cpu.signals += 8000;
   a.cpu.system_us += 320000;
   a.cpu.user_us += 50000;
   assert(!wsi_metal_frame_tick(&s, 50.12, false, a, &r));
   assert(s.report.worst.vm_valid && s.report.worst.swapins == 1);
   assert(s.report.worst.decompressions == 5 && s.report.worst.compiler);
   assert(!s.report.worst.gpu);
   assert(s.report.worst.footprint_mib == 1234);
   assert(s.report.worst.from_ns == 50001000000ull && s.report.worst.until_ns == 50125000000ull);
   assert(s.report.worst.cpu.valid && s.report.worst.cpu.signals == 8000);
   assert(s.report.worst.cpu.user_us == 50000 && s.report.worst.cpu.system_us == 320000);
   assert(s.report.regular_seconds == 0);
   struct wsi_metal_frame_stats reversed = s;
   struct wsi_metal_activity older = a;
   older.cpu.signals--;
   assert(!wsi_metal_frame_tick(&reversed, 50.40, false, older, &r));
   assert(!reversed.report.worst.cpu.valid && !reversed.report.worst.cpu.signals);
   assert(s.report.worst.before_ms > 39.99 && s.report.worst.before_ms < 40.01);
   assert(s.report.worst.inside_ms > 29.99 && s.report.worst.inside_ms < 30.01);
   assert(s.report.worst.after_ms > 49.99 && s.report.worst.after_ms < 50.01);
   struct wsi_metal_frame_stats overlap = s;
   struct wsi_metal_activity early = a;
   early.acquire_start = 50.05;
   early.acquire_end = 50.09;
   early.prepared = 50.25;
   assert(!wsi_metal_frame_tick(&overlap, 50.30, false, early, &r));
   assert(overlap.report.worst.before_ms == -1);
   assert(overlap.report.worst.inside_ms > 39.99 && overlap.report.worst.inside_ms < 40.01);
   assert(overlap.report.worst.after_ms > 159.99 && overlap.report.worst.after_ms < 160.01);
   assert(s.report.worst.gap_ms > 119.99 && s.report.worst.gap_ms < 120.01);
   assert(s.report.worst.to_show_ms > 39.99 && s.report.worst.to_show_ms < 40.01);
   assert(!wsi_metal_frame_tick(&s, 50.06, false, (struct wsi_metal_activity){0}, &r));
   a.prepared += .02;
   a.active = 0;
   a.acquire_ms = 1;
   a.slow_gpu++;
   assert(!wsi_metal_frame_tick(&s, 50.20, false, a, &r));
   a.swapins++;
   a.decompressions += 7;
   a.cpu.signals += 8;
   a.cpu.user_us += 250;
   a.cpu.system_us += 120;
   a.prepared += .02;
   assert(!wsi_metal_frame_tick(&s, 50.22, false, a, &r));
   a.cpu.valid = false;
   a.vm_valid = false;
   a.prepared = 61; /* Impossible preparation after presentation. */
   assert(wsi_metal_frame_tick(&s, 60.5, false, a, &r));
   assert(r.severe_builds == 1 && r.builds == 2 && r.slow == 3);
   assert(r.measured == 2 && r.late == 1 && r.growing == 1);
   assert(r.gpu == 1 && r.acquired == 1 && r.max_acquire_ms == 8);
   assert(r.max_prepare_gap_ms > 119.99 && r.max_prepare_gap_ms < 120.01);
   assert(r.max_to_show_ms > 99.99 && r.max_to_show_ms < 100.01);
   assert(r.vm_pairs == 3 && r.slow_vm_pairs == 2);
   assert(r.swapped == 2 && r.slow_swapped == 1);
   assert(r.decompressions == 12 && r.slow_decompressions == 5);
   assert(!r.worst.vm_valid && !r.worst.swapins && !r.worst.decompressions);
   assert(!r.worst.cpu.valid && !r.worst.cpu.signals && !r.worst.cpu.system_us);
   assert(r.regular.signals == 8 && r.regular.user_us == 250 && r.regular.system_us == 120);
   assert(r.regular_seconds > .01999 && r.regular_seconds < .02001);
   assert(r.worst.gap_ms == -1 && r.worst.to_show_ms == -1);
   assert(r.worst.before_ms == -1 && r.worst.inside_ms == -1 && r.worst.after_ms == -1);
   assert(r.worst.acquire_ms == 1 && !r.worst.compiler && !r.worst.gpu);
   assert(!r.worst.footprint_mib && r.over250 == 1 && r.over1000 == 1);
   /* The pressure detector must not discard long displayed intervals. */
   for (int i = 1; i < 7; i++)
      assert(!wsi_metal_frame_tick(&s, 60.5 + i * 1.6, false, a, &r));
   assert(wsi_metal_frame_tick(&s, 70.6, false, a, &r));
   assert(r.severe == 7 && r.over250 == 7 && r.over1000 == 6);
   puts("frame-stats: ok");
}
