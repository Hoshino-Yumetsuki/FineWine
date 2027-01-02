/* SPDX-License-Identifier: LGPL-2.1-or-later
 * Exercise the prepared WSD message handler and shared ring, not a second
 * implementation of the policy. Only the AudioUnit boundary and time are fake.
 * The shell driver rejects real audio imports before running this executable. */
#import <Cocoa/Cocoa.h>
#include <AudioToolbox/AudioToolbox.h>
#include <stdatomic.h>
#include <time.h>

#define CHECK(c) do { if (!(c)) { fprintf(stderr, "%s:%d: %s\n", __FILE__, __LINE__, #c); exit(1); } } while (0)

typedef struct {
    OSType subtype;
    AudioDeviceID device;
    AudioStreamBasicDescription pcm;
    AURenderCallbackStruct callback;
    BOOL input, outputDisabled, initialized, started, disposed;
} Unit;
static Unit units[12];
static unsigned made, disposed, outputReads, inputReads, converters;
static AudioDeviceID output = 41;
static _Atomic uint64_t nanos = NSEC_PER_SEC;
static enum { OK, READ_ERROR, SHORT_ID, BIND_ERROR, INIT_ERROR } fault;
static dispatch_queue_t audioQueue;

static AudioComponent findUnit(AudioComponent previous, const AudioComponentDescription *desc)
{
    dispatch_assert_queue(audioQueue);
    CHECK(!previous && desc->componentType == kAudioUnitType_Output);
    CHECK(desc->componentManufacturer == kAudioUnitManufacturer_Apple && made < sizeof(units) / sizeof(*units));
    units[made].subtype = desc->componentSubType;
    return (AudioComponent)&units[made];
}
static OSStatus newUnit(AudioComponent component, AudioComponentInstance *instance)
{
    CHECK(component == (AudioComponent)&units[made]);
    *instance = (AudioUnit)&units[made++];
    return noErr;
}
static OSStatus readDevice(AudioObjectID obj, const AudioObjectPropertyAddress *addr, UInt32 n,
                           const void *qualifier, UInt32 *size, void *data)
{
    dispatch_assert_queue(audioQueue);
    CHECK(obj == kAudioObjectSystemObject && !n && !qualifier && *size == sizeof(AudioDeviceID));
    CHECK(addr->mScope == kAudioObjectPropertyScopeGlobal && addr->mElement == kAudioObjectPropertyElementMain);
    if (addr->mSelector == kAudioHardwarePropertyDefaultInputDevice) {
        inputReads++;
        *(AudioDeviceID *)data = 77;
    } else {
        CHECK(addr->mSelector == kAudioHardwarePropertyDefaultOutputDevice);
        outputReads++;
        if (fault == READ_ERROR) return -901;
        if (fault == SHORT_ID) --*size;
        *(AudioDeviceID *)data = output;
    }
    return noErr;
}
static OSStatus setProperty(AudioUnit instance, AudioUnitPropertyID key, AudioUnitScope scope,
                            AudioUnitElement bus, const void *value, UInt32 size)
{
    dispatch_assert_queue(audioQueue);
    Unit *u = (Unit *)instance;
    CHECK(!u->initialized && !u->disposed);
    if (key == kAudioOutputUnitProperty_EnableIO) {
        CHECK(size == sizeof(UInt32) && u->subtype == kAudioUnitSubType_HALOutput);
        if (scope == kAudioUnitScope_Input && bus == 1 && *(const UInt32 *)value == 1) u->input = YES;
        else if (scope == kAudioUnitScope_Output && !bus && !*(const UInt32 *)value) u->outputDisabled = YES;
        else CHECK(NO);
    } else if (key == kAudioOutputUnitProperty_CurrentDevice) {
        CHECK(u->subtype == kAudioUnitSubType_HALOutput && !u->device && !u->pcm.mFormatID);
        CHECK(scope == kAudioUnitScope_Global && !bus && size == sizeof(AudioDeviceID));
        if (fault == BIND_ERROR) return -902;
        u->device = *(const AudioDeviceID *)value;
        CHECK(u->device && u->device == (u->input ? 77 : output));
    } else if (key == kAudioUnitProperty_StreamFormat) {
        CHECK(u->subtype == kAudioUnitSubType_DefaultOutput || u->device);
        CHECK(scope == (u->input ? kAudioUnitScope_Output : kAudioUnitScope_Input) && bus == u->input);
        CHECK(size == sizeof(u->pcm));
        u->pcm = *(const AudioStreamBasicDescription *)value;
    } else {
        CHECK(key == (u->input ? kAudioOutputUnitProperty_SetInputCallback : kAudioUnitProperty_SetRenderCallback));
        CHECK(scope == (u->input ? kAudioUnitScope_Global : kAudioUnitScope_Input) && !bus);
        CHECK(size == sizeof(u->callback) && u->pcm.mFormatID == kAudioFormatLinearPCM);
        u->callback = *(const AURenderCallbackStruct *)value;
    }
    return noErr;
}
static OSStatus getProperty(AudioUnit instance, AudioUnitPropertyID key, AudioUnitScope scope,
                            AudioUnitElement bus, void *value, UInt32 *size)
{
    CHECK(((Unit *)instance)->input && ((Unit *)instance)->device == 77);
    if (key == kAudioUnitProperty_StreamFormat) {
        CHECK(scope == kAudioUnitScope_Input && bus == 1 && *size == sizeof(AudioStreamBasicDescription));
        *(AudioStreamBasicDescription *)value = (AudioStreamBasicDescription){.mSampleRate = 48000, .mChannelsPerFrame = 1};
    } else {
        CHECK(key == kAudioUnitProperty_MaximumFramesPerSlice && scope == kAudioUnitScope_Global && !bus);
        CHECK(*size == sizeof(UInt32));
        *(UInt32 *)value = 256;
    }
    return noErr;
}
static OSStatus initialize(AudioUnit instance)
{
    Unit *u = (Unit *)instance;
    CHECK(u->callback.inputProc && u->callback.inputProcRefCon);
    if (fault == INIT_ERROR) return -903;
    u->initialized = YES;
    return noErr;
}
static OSStatus dispose(AudioUnit instance)
{
    Unit *u = (Unit *)instance;
    CHECK(!u->started && !u->initialized && !u->disposed);
    u->disposed = YES;
    disposed++;
    return noErr;
}
static OSStatus noCapture(void *unit, ...) { CHECK(NO); return -1; }
#define AudioComponentFindNext findUnit
#define AudioComponentInstanceNew newUnit
#define AudioObjectGetPropertyData readDevice
#define AudioUnitSetProperty setProperty
#define AudioUnitGetProperty getProperty
#define AudioUnitInitialize initialize
#define AudioComponentInstanceDispose dispose
#define AudioOutputUnitStart(u) (((Unit *)(u))->started = YES, noErr)
#define AudioOutputUnitStop(u) ((void)(((Unit *)(u))->started = NO))
#define AudioUnitUninitialize(u) ((void)(((Unit *)(u))->initialized = NO))
#define AudioConverterNew(f,c,p) ((void)(f), (void)(c), ++converters, *(p) = (AudioConverterRef)&converters, noErr)
#define AudioConverterDispose(c) ((void)(c), (void)--converters)
#define AudioConverterFillComplexBuffer noCapture
#define AudioUnitRender noCapture
#define clock_gettime_nsec_np(id) atomic_load(&nanos)
#define main unused_wsd_entry
#import "wsd.m"
#undef main
#undef clock_gettime_nsec_np

/* No NSApplication, sockets, input event loop or real device. */
@interface AudioClient : WsdClient
@end
@implementation AudioClient
- (void)error:(uint32_t)request code:(int32_t)error { fprintf(stderr, "request %u error %d\n", request, error); exit(1); }
@end

static void drain(void)
{
    dispatch_sync(g_audio_queue, ^{});
    dispatch_sync(g_audio_clock_queue, ^{});
}
static void tick(unsigned ms)
{
    dispatch_sync(g_audio_clock_queue, ^{ nanos += ms * NSEC_PER_MSEC; audio_clock_tick(); });
}
static struct wsd_audio_open request = {.format = WSD_AUDIO_S16, .rate = 8000, .channels = 1,
    .frame_bytes = 2, .ring_frames = 16, .size = sizeof(struct wsd_audio_ring) + 32};
static WsdAudio *openStream(AudioClient *client, uint32_t sid, BOOL input)
{
    char file[] = "ring.XXXXXX";
    int fd = mkstemp(file);
    CHECK(fd >= 0 && !unlink(file) && !ftruncate(fd, request.size));
    [client.fdQueue addObject:@(fd)];
    request.stream_id = sid;
    [client handle:input ? WSD_AUDIO_OPEN_INPUT : WSD_AUDIO_OPEN data:(void *)&request len:sizeof(request)];
    drain();
    WsdAudio *a = client.audio[@(sid)];
    CHECK(a && a.unit && a.input == input && !client.fdQueue.count);
    Unit *u = (Unit *)a.unit;
    CHECK(u->initialized && !u->started && u->callback.inputProcRefCon == a.rt);
    CHECK(u->callback.inputProc == (input ? audio_capture : audio_render));
    return a;
}
static void sendStream(AudioClient *c, uint32_t sid, uint32_t type)
{
    struct wsd_audio_stream msg = {.stream_id = sid};
    [c handle:type data:(void *)&msg len:sizeof(msg)];
    drain();
}
static void pull(Unit *u, int first)
{
    int16_t pcm[2] = {-1, -1};
    AudioBufferList io = {1, {{1, sizeof(pcm), pcm}}};
    AudioUnitRenderActionFlags flags = 0;
    AudioTimeStamp stamp = {0};
    CHECK(u->initialized && !u->disposed && u->started == (first != 0));
    CHECK(u->callback.inputProc(u->callback.inputProcRefCon, &flags, &stamp, 0, 2, &io) == noErr);
    CHECK(pcm[0] == first && pcm[1] == (first ? first + 1 : 0));
    CHECK(!!(flags & kAudioUnitRenderAction_OutputIsSilence) == !first);
}
static void playback(AudioClient *c, BOOL pinned)
{
    WsdAudio *a = openStream(c, 1, NO);
    Unit *u = (Unit *)a.unit;
    CHECK(u->subtype == (pinned ? kAudioUnitSubType_HALOutput : kAudioUnitSubType_DefaultOutput));
    CHECK(u->device == (pinned ? 41 : 0) && outputReads == pinned && !u->input && !u->outputDisabled);
    CHECK(u->pcm.mSampleRate == 8000 && u->pcm.mChannelsPerFrame == 1 && u->pcm.mBitsPerChannel == 16);
    struct wsd_audio_ring *ring = a.rt->ring;
    for (int i = 0; i < 16; ++i) ((int16_t *)a.rt->data)[i] = i + 1;
    ring->read_frames = 14;
    ring->write_frames = 30;
    sendStream(c, 1, WSD_AUDIO_START);
    pull(u, 15);
    CHECK(ring->read_frames == 16);
    output = 62; /* A -> B: no callback until after WSD's patience interval. */
    tick(99);
    CHECK(ring->read_frames == 16);
    tick(2);
    CHECK(ring->read_frames == 24); /* 1 ms * 8000 frames/s */
    pull(u, 9);
    tick(99);
    CHECK(ring->read_frames == 26 && !ring->underrun_frames);
    sendStream(c, 1, WSD_AUDIO_STOP);
    tick(200);
    pull(u, 0);
    CHECK(ring->read_frames == 26);
    WsdAudio *b = openStream(c, 2, NO);
    Unit *v = (Unit *)b.unit;
    CHECK(u != v && v->subtype == u->subtype && v->device == (pinned ? 62 : 0));
    sendStream(c, 1, WSD_AUDIO_START);
    pull(u, 11);
    CHECK(a.rt->ring == ring && ring->read_frames == 28 && ring->write_frames == 30);
    CHECK((Unit *)a.unit == u && u->device == (pinned ? 41 : 0) && outputReads == 2 * pinned);
    sendStream(c, 1, WSD_AUDIO_STOP);
    sendStream(c, 1, WSD_AUDIO_RESET);
    CHECK(ring->read_frames == 30);
    sendStream(c, 1, WSD_AUDIO_CLOSE);
    sendStream(c, 2, WSD_AUDIO_CLOSE);
    CHECK(u->disposed && v->disposed && !a.unit && !b.unit && !g_audio_clock && !g_audio_run.count);
    WsdAudio *mic = openStream(c, 3, YES);
    Unit *m = (Unit *)mic.unit;
    CHECK(m->subtype == kAudioUnitSubType_HALOutput && m->input && m->outputDisabled && m->device == 77);
    CHECK(inputReads == 1 && outputReads == 2 * pinned && converters == 1);
    sendStream(c, 3, WSD_AUDIO_CLOSE);
    CHECK(!converters && m->disposed && made == 3 && disposed == made && !c.audio.count);
    printf("%s: output reads=%u binding=%u/%u; ring=14->16->24->26->28->30; input=77\n",
           pinned ? "HALOutput" : "DefaultOutput", outputReads, u->device, v->device);
}
static void failedSetup(int reason, AudioDeviceID device, OSStatus expected)
{
    dispatch_sync(g_audio_queue, ^{
        fault = reason;
        output = device;
        unsigned before = made;
        WsdAudio *a = [WsdAudio new];
        a.rt = calloc(1, sizeof(*a.rt));
        CHECK([a setUp:request sample:2] == expected);
        CHECK(!a.unit && made == before + 1 && disposed == made);
        [a teardown];
        CHECK(disposed == made);
    });
}
int main(int argc, char **argv)
{
    @autoreleasepool {
        CHECK(argc == 2 && (!strcmp(argv[1], "pin") || !strcmp(argv[1], "follow")) && !NSApp);
        BOOL pinned = !strcmp(argv[1], "pin");
        audioQueue = g_audio_queue = dispatch_queue_create("test.audio", DISPATCH_QUEUE_SERIAL);
        g_audio_clock_queue = dispatch_queue_create("test.clock", DISPATCH_QUEUE_SERIAL);
        g_audio_run = [NSMutableArray array];
        AudioClient *client = [AudioClient new];
        client.audio = [NSMutableDictionary dictionary];
        client.fdQueue = [NSMutableArray array];
        playback(client, pinned);
        if (pinned) {
            failedSetup(READ_ERROR, 62, -901);
            failedSetup(OK, kAudioObjectUnknown, kAudioHardwareBadDeviceError);
            failedSetup(SHORT_ID, 62, kAudioHardwareBadDeviceError);
            failedSetup(BIND_ERROR, 62, -902);
        }
        failedSetup(INIT_ERROR, 62, -903);
        CHECK(!NSApp && !converters && made == disposed);
        printf("failure cleanup=%u; disposed=%u/%u; NSApp=nil\n", made - 3, disposed, made);
    }
    return 0;
}
