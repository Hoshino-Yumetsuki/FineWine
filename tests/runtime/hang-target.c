/* Target for the hang snapshot check (runtime-extras/hang-snapshot): an x64 program frozen the
 * way Genshin Impact froze on 2026-12-12, its main thread spinning in its own code with no
 * system calls while every other thread waits.
 *
 * The main thread calls hang_outer -> hang_middle -> hang_spin, which loops until the flag is set
 * (it never is), counting in a structure it reaches through a pointer (marker "HANGSTAT"). The functions are exported, so the snapshot can name them. Three more threads
 * wait on an event that is never set.
 *
 * Like Genshin's world-entry freeze (2026-12-17 snapshot), the loop also takes a float step from
 * another function, hang_step (a leaf: no unwind entry), that returns 0, and subtracts it from an
 * accumulator that therefore never shrinks; a float it multiplies by (1234.5) stays in an SSE
 * register across the call. The snapshot has to show that register, write out hang_step as a
 * function hang_spin calls, and read the structure through the exported pointer hang_state_ptr
 * when asked with --mem. hang_report is called only on a branch the loop never takes, so no sample
 * lands in it: it must still be written out, as a function hang_spin calls. Prints "hang-target: spinning" once everything is in place;
 * the check then runs finewine-hang-snapshot.exe on it and kills it.
 *
 * hang_middle first calls hang_leftovers, whose return addresses stay on the stack inside
 * hang_spin's large frame. A scan of the stack finds those before the real caller; the snapshot's
 * unwinding has to name hang_middle first, with the 4321.5 it keeps in an SSE register.
 *
 * --objects has to find every object of a class nothing in the loop refers to, by the class's name:
 * three of HangTrail (its name inside the class) with the rates 30, 0 and 60, and one of HangRibbon
 * (its class points to the name). hang_make and hang_set, never called by the loop, lie next to each
 * other: --code with a length has to write out both, hang_set being a leaf that sets 0x1234567.
 *
 * Build: x86_64-w64-mingw32-clang -O1 -o hang-target.exe hang-target.c */
#include <windows.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

volatile LONG hang_flag;

/* What the loop works on, reached through a register: the snapshot writes out the memory each
 * register points to, so the marker shows up there and the count can be seen going up. */
struct hang_state
{
    char marker[8];          /* "HANGSTAT" */
    volatile LONG64 count;
    float acc, step, scale;
    struct hang_owner *owner;
};
/* The state's owner has its name behind two more pointers, in ASCII and in UTF-16, as a game
 * engine's objects do, all on the heap: --names has to find both from hang_spin's registers. */
struct hang_owner { void *unused; const char **name; const WCHAR *title; };
static const char *owner_name = "HangEffectName";
static struct hang_state state = { { 'H','A','N','G','S','T','A','T' }, 0, 0.5f, 0.0f, 1234.5f };
__declspec(dllexport) struct hang_state *hang_state_ptr = &state;

__declspec(dllexport) __attribute__((noinline)) float hang_step( struct hang_state *s )
{
    return s->step;
}

__declspec(dllexport) __attribute__((noinline)) void hang_report( struct hang_state *s )
{
    printf( "hang-target: count %lld\n", (long long)s->count );
}

__declspec(dllexport) __attribute__((noinline)) void hang_spin( struct hang_state *s )
{
    volatile char room[2048]; /* never written: old return addresses stay in it */
    float scale = s->scale; /* kept in a callee-saved SSE register across hang_step */

    /* a loop with a little work in it, like a polling loop */
    while (!hang_flag)
    {
        float step = hang_step( s );
        if (s->acc >= step) s->acc -= step * scale;
        s->count++;
        if (s->count < 0) hang_report( s );
        if (s->count % 1000 == 0) s->count += s->count & 1;
    }
    (void)room[0];
}

/* leaves return addresses into itself on the stack */
__declspec(dllexport) __attribute__((noinline)) int hang_leftovers( int depth )
{
    volatile int kept = depth;
    if (depth) kept += hang_leftovers( depth - 1 );
    return kept;
}

__declspec(dllexport) __attribute__((noinline)) void hang_middle( void )
{
    float kept = state.scale + 3087.0f; /* 4321.5, in a callee-saved SSE register across the loop */

    hang_leftovers( 24 );
    hang_spin( &state );
    state.scale = kept; /* also keeps the call from becoming a jump */
}

__declspec(dllexport) __attribute__((noinline)) void hang_outer( void )
{
    hang_middle();
    __asm__ volatile( "" ::: "memory" );
}

struct hang_class { const char *name_ptr; void *self; const char *left[2]; char pad[0x10]; char name[32]; };
struct hang_object { struct hang_class *cls; void *monitor; int rate, tag; };
static struct hang_object *objects[4];

__declspec(dllexport) __attribute__((noinline)) struct hang_object *hang_make( struct hang_class *cls, int rate )
{
    struct hang_object *o = calloc( 1, sizeof(*o) );
    o->cls = cls;
    o->rate = rate;
    o->tag = 0x4b524d48; /* "HMRK" */
    return o;
}

__declspec(dllexport) __attribute__((noinline)) void hang_set( struct hang_object *o )
{
    o->rate = 0x1234567;
}

static DWORD WINAPI waiter( void *event )
{
    WaitForSingleObject( event, INFINITE );
    return 0;
}

int main( void )
{
    HANDLE event = CreateEventW( NULL, TRUE, FALSE, NULL );
    const char **name = malloc( sizeof(*name) );

    *name = owner_name;
    state.owner = calloc( 1, sizeof(*state.owner) );
    state.owner->name = name;
    state.owner->title = L"HangEffectTitle";
    {
        struct hang_class *inside = calloc( 1, sizeof(*inside) ), *behind = calloc( 1, sizeof(*behind) );
        inside->self = inside;
        strcpy( inside->name, "HangTrail" );
        behind->self = behind;
        behind->name_ptr = _strdup( "HangRibbon" );
        objects[0] = hang_make( inside, 30 );
        objects[1] = hang_make( inside, 0 );
        objects[2] = hang_make( inside, 60 );
        objects[3] = hang_make( behind, 0 );
        hang_set( objects[3] );
        /* what is left of environment variables next to a class: must not be in the report */
        inside->left[0] = _strdup( "=C:\\HangLeftover" );
        inside->left[1] = _strdup( "C:\\users\\HangLeftover\\AppData" );
    }
    for (int i = 0; i < 3; i++) CloseHandle( CreateThread( NULL, 0, waiter, event, 0, NULL ) );
    Sleep( 200 );
    printf( "hang-target: spinning\n" );
    fflush( stdout );
    hang_outer();
    return 0;
}
