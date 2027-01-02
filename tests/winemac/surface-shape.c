/* SPDX-License-Identifier: LGPL-2.1-or-later */
#include <stdio.h>
#include <string.h>

/* Only the scalar types and rectangle used by the extracted helper. */
typedef unsigned char BYTE;
typedef unsigned int UINT;
typedef struct { int left, top, right, bottom; } RECT;

#include "surface-shape.inc"

static int check_spans( BYTE initial )
{
    enum { stride = 4, rows = 4 };
    BYTE actual[stride * rows], expected[stride * rows];
    RECT rect = {0, 1, 0, 3};
    int failed = 0, total = 0, x, y;

    /* All nonempty spans, including byte boundaries and the full-stride fast path. */
    for (rect.left = 0; rect.left < 8 * stride; rect.left++)
    for (rect.right = rect.left + 1; rect.right <= 8 * stride; rect.right++)
    {
        memset( actual, initial, sizeof(actual) );
        memset( expected, initial, sizeof(expected) );
        for (y = rect.top; y < rect.bottom; y++)
            for (x = rect.left; x < rect.right; x++)
                expected[y * stride + x / 8] |= 0x80 >> (x % 8);

        set_surface_shape_rect( actual, stride, &rect );
        total++;
        /* Compare guard rows and trailing padding as well as the covered pixels. */
        if (!memcmp( actual, expected, sizeof(actual) )) continue;
        if (!failed++)
        {
            int i = 0;
            while (actual[i] == expected[i]) i++;
            fprintf( stderr, "[%d,%d) byte %d: got %02x, expected %02x\n",
                     rect.left, rect.right, i, actual[i], expected[i] );
        }
    }
    printf( "initial %02x: %d/%d spans failed\n", initial, failed, total );
    return failed;
}

int main(void)
{
    int failed = check_spans( 0 );
    failed += check_spans( 0x5a );
    return failed != 0;
}
