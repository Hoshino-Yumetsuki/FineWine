/* SPDX-License-Identifier: MIT */
/* cc -std=c11 -Wall -Werror -fsanitize=address,undefined -I<mesa>/src swap-pressure.c */
#include <assert.h>
#include <stdio.h>
#include "vulkan/wsi/wsi_metal_frame_stats.h"

/* Replay the actual decision code. No memory pressure or display required. */
struct stream {
   struct wsi_metal_pressure p;
   struct wsi_metal_activity a;
   double t;
};

static void sample(struct stream *s, double dt, unsigned swaps, unsigned pages)
{
   s->t += dt;
   s->a.swapins += swaps;
   s->a.decompressions += pages;
   wsi_metal_pressure_tick(&s->p, s->t, false, s->a);
}

/* 15 frames in just over half a second, with or without one 60 ms gap. */
static void window(struct stream *s, unsigned swaps, unsigned pages, bool late)
{
   for (int i = 0; i < 14; i++) sample(s, .033, swaps, pages);
   sample(s, late ? .060 : .040, swaps, pages);
}

int main(void)
{
   struct stream s = { .a = { .vm_valid = true, .decompressions = UINT32_MAX - 20 } };
   sample(&s, 1, 0, 0);
   for (int i = 0; i < 4; i++) window(&s, 0, 1000, true);
   for (int i = 0; i < 4; i++) window(&s, 1, 30, true);
   for (int i = 0; i < 4; i++) window(&s, 1, 1000, false);
   assert(!s.p.level);
   window(&s, 1, 1000, true);
   assert(!s.p.level);
   window(&s, 1, 1000, true);
   assert(s.p.level == 1);
   window(&s, 1, 1000, true);
   window(&s, 1, 1000, true);
   assert(s.p.level == 2);
   struct stream high = s;
   for (int i = 0; i < 6; i++) window(&s, 1, 1000, false);
   assert(s.p.level == 2);
   for (int i = 0; i < 3; i++) window(&s, 0, 0, false);
   assert(s.p.level == 2);
   window(&s, 0, 0, false);
   assert(s.p.level == 1);
   for (int i = 0; i < 4; i++) window(&s, 0, 0, false);
   s = high;
   wsi_metal_pressure_tick(&s.p, 0, false, (struct wsi_metal_activity){0});
   wsi_metal_pressure_tick(&s.p, s.t - .01, false, (struct wsi_metal_activity){0});
   assert(s.p.level == 2 && s.p.last == s.t);
   wsi_metal_pressure_tick(&s.p, 0, true, s.a);
   assert(!s.p.level && !s.p.last);
   s = high; s.a.vm_valid = false; sample(&s, .03, 1, 800);
   assert(!s.p.level && !s.p.last);
   s = high; s.a.swapins = 0; sample(&s, .03, 0, 0);
   assert(!s.p.level && s.p.last == s.t);
   s = high; sample(&s, 3, 100, 900000);
   assert(!s.p.level && !s.p.samples);
   /* A long gap never supplies its own evidence. Count only active
    * decompressions on either side, with one discontinuity per window. */
   s = high;
   for (int i = 0; i < 9; i++) sample(&s, .033, 1, 700);
   struct stream before = s;
   sample(&s, 1.6, 11, 900000);
   assert(s.p.carried && s.p.level == 2 && s.p.pages == 6300 && s.p.samples == 9);
   struct stream after = s;
   for (int i = 0; i < 7; i++) sample(&s, .033, 1, 700);
   assert(!s.p.carried && !s.p.samples && s.p.level == 2);
   s = after; sample(&s, 1.6, 11, 900000);
   assert(!s.p.level && !s.p.samples);
   s = before; sample(&s, 1.6, 0, 900000);
   assert(!s.p.level && !s.p.samples);
   s = high;
   for (int i = 0; i < 9; i++) sample(&s, .033, 1, 5);
   sample(&s, 1.6, 10, 900000);
   assert(!s.p.level && !s.p.samples);
   s = (struct stream){ .a.vm_valid = true };
   sample(&s, 1, 0, 0);
   for (int j = 0; j < 2; j++) {
      for (int i = 0; i < 9; i++) sample(&s, .033, 1, 700);
      sample(&s, 1.6, 1, 0);
      for (int i = 0; i < 7; i++) sample(&s, .033, 1, 700);
      assert(s.p.level == (j ? 1 : 0));
   }
   puts("swap-pressure: sustained 0 -> 1 -> 2 -> 1 -> 0; bounded gaps, hidden and invalid: ok");
   return 0;
}
