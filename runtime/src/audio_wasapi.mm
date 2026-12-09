/* audio_wasapi.mm - ole32.dll COM layer + WASAPI COM -> macOS CoreAudio AudioUnit.
 * Because Bayonetta statically links CRI AtomEx + ADX/HCA decoders inside Bayonetta.exe,
 * shimming IMMDeviceEnumerator -> IMMDevice -> IAudioClient -> IAudioRenderClient into a
 * CoreAudio AudioUnit gives 100% native low-latency game music, SFX, and cutscene audio!
 */
#import <AudioToolbox/AudioToolbox.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <pthread.h>
#include "bayo_rt.h"

/* ============================================================================
 * Lock-free-style Audio Ring Buffer (float32 interleaved stereo/5.1 -> CoreAudio)
 * ============================================================================ */
#define RING_FRAMES 16384u
typedef struct WasapiClient {
    AudioComponentInstance au;
    u32 sample_rate;
    u32 channels;
    u32 bits_per_sample;
    bool is_float;
    bool started;
    u32 buf_frames;
    u32 staging_va;     /* Guest buffer returned by GetBuffer() */
    u32 pending_frames;

    float ring[RING_FRAMES * 2];
    volatile u32 rd_pos;
    volatile u32 wr_pos;
    u32 event_handle;
} WasapiClient;

static OSStatus coreaudio_render_cb(
    void *inRefCon,
    AudioUnitRenderActionFlags *ioActionFlags,
    const AudioTimeStamp *inTimeStamp,
    UInt32 inBusNumber,
    UInt32 inNumberFrames,
    AudioBufferList *ioData)
{
    (void)ioActionFlags; (void)inTimeStamp; (void)inBusNumber;
    WasapiClient *wc = (WasapiClient *)inRefCon;
    float *out = (float *)ioData->mBuffers[0].mData;
    u32 avail = wc->wr_pos - wc->rd_pos;
    u32 take = inNumberFrames < avail ? inNumberFrames : avail;
    for (u32 i = 0; i < take; i++) {
        u32 idx = (wc->rd_pos + i) & (RING_FRAMES - 1u);
        out[i * 2 + 0] = wc->ring[idx * 2 + 0];
        out[i * 2 + 1] = wc->ring[idx * 2 + 1];
    }
    if (take < inNumberFrames) {
        memset(out + take * 2, 0, (inNumberFrames - take) * 2 * sizeof(float));
    }
    wc->rd_pos += take;
    return noErr;
}

static void start_coreaudio(WasapiClient *wc) {
    if (wc->au) return;
    AudioComponentDescription desc = {
        .componentType = kAudioUnitType_Output,
        .componentSubType = kAudioUnitSubType_DefaultOutput,
        .componentManufacturer = kAudioUnitManufacturer_Apple,
    };
    AudioComponent comp = AudioComponentFindNext(NULL, &desc);
    if (!comp || AudioComponentInstanceNew(comp, &wc->au) != noErr) return;

    AudioStreamBasicDescription fmt = {0};
    fmt.mSampleRate = wc->sample_rate ? (double)wc->sample_rate : 48000.0;
    fmt.mFormatID = kAudioFormatLinearPCM;
    fmt.mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked;
    fmt.mFramesPerPacket = 1;
    fmt.mChannelsPerFrame = 2;
    fmt.mBitsPerChannel = 32;
    fmt.mBytesPerFrame = 8;
    fmt.mBytesPerPacket = 8;

    AudioUnitSetProperty(wc->au, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0, &fmt, sizeof(fmt));
    AURenderCallbackStruct cb = { coreaudio_render_cb, wc };
    AudioUnitSetProperty(wc->au, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0, &cb, sizeof(cb));
    AudioUnitInitialize(wc->au);
    AudioOutputUnitStart(wc->au);
    wc->started = true;
    fprintf(stderr, "[audio] Started CoreAudio output @ %u Hz stereo float32\n", wc->sample_rate);
}

/* ============================================================================
 * IAudioRenderClient COM vtable
 * ============================================================================ */
static void com_qi(XCtx *c, void *u)      { (void)u; u32 out = g_arg(c, 2); if (out) M32(out) = g_arg(c, 0); ret_stdcall(c, 0, 12); }
static void com_addref(XCtx *c, void *u)  { (void)u; ret_stdcall(c, 2, 4); }
static void com_release(XCtx *c, void *u) { (void)u; ret_stdcall(c, 1, 4); }

static void arc_GetBuffer(XCtx *c, void *u) {
    WasapiClient *wc = (WasapiClient *)u;
    u32 frames = g_arg(c, 1);
    u32 ppData = g_arg(c, 2);
    if (!wc->staging_va) wc->staging_va = bayo_malloc(RING_FRAMES * 32);
    wc->pending_frames = frames;
    if (ppData) M32(ppData) = wc->staging_va;
    ret_stdcall(c, 0, 12);
}

static void arc_ReleaseBuffer(XCtx *c, void *u) {
    WasapiClient *wc = (WasapiClient *)u;
    u32 frames = g_arg(c, 1);
    u32 flags  = g_arg(c, 2);
    if (frames > 0 && wc->staging_va) {
        u32 ch = wc->channels ? wc->channels : 2;
        u32 free_sp = RING_FRAMES - (wc->wr_pos - wc->rd_pos);
        u32 n = frames < free_sp ? frames : free_sp;
        if (flags & 2u /* AUDCLNT_BUFFERFLAGS_SILENT */) {
            for (u32 i = 0; i < n; i++) {
                u32 idx = (wc->wr_pos + i) & (RING_FRAMES - 1u);
                wc->ring[idx * 2 + 0] = 0.0f;
                wc->ring[idx * 2 + 1] = 0.0f;
            }
        } else if (wc->is_float || wc->bits_per_sample == 32) {
            const float *src = (const float *)gptr(wc->staging_va);
            for (u32 i = 0; i < n; i++) {
                u32 idx = (wc->wr_pos + i) & (RING_FRAMES - 1u);
                wc->ring[idx * 2 + 0] = src[i * ch + 0];
                wc->ring[idx * 2 + 1] = (ch > 1) ? src[i * ch + 1] : src[i * ch + 0];
            }
        } else {
            const s16 *src = (const s16 *)gptr(wc->staging_va);
            for (u32 i = 0; i < n; i++) {
                u32 idx = (wc->wr_pos + i) & (RING_FRAMES - 1u);
                wc->ring[idx * 2 + 0] = src[i * ch + 0] * (1.0f / 32768.0f);
                wc->ring[idx * 2 + 1] = ((ch > 1) ? src[i * ch + 1] : src[i * ch + 0]) * (1.0f / 32768.0f);
            }
        }
        wc->wr_pos += n;
    }
    ret_stdcall(c, 0, 12);
}

/* ============================================================================
 * IAudioClient COM vtable
 * ============================================================================ */
static void ac_Initialize(XCtx *c, void *u) {
    WasapiClient *wc = (WasapiClient *)u;
    /* (this, ShareMode, StreamFlags, hnsBufDur[8], hnsPeriodicity[8], pFormat, SessionGuid) = 36 bytes! */
    u32 fmt_va = g_arg(c, 7);
    if (fmt_va) {
        u16 tag = M16(fmt_va + 0);
        wc->channels        = M16(fmt_va + 2);
        wc->sample_rate     = M32(fmt_va + 4);
        wc->bits_per_sample = M16(fmt_va + 14);
        wc->is_float        = (tag == 3 || tag == 0xFFFEu || wc->bits_per_sample == 32);
    } else {
        wc->channels = 2; wc->sample_rate = 48000; wc->bits_per_sample = 32; wc->is_float = true;
    }
    wc->buf_frames = 2048;
    fprintf(stderr, "[audio] IAudioClient::Initialize(rate=%u ch=%u bits=%u float=%d)\n",
            wc->sample_rate, wc->channels, wc->bits_per_sample, (int)wc->is_float);
    ret_stdcall(c, 0, 36);
}
static void ac_GetBufferSize(XCtx *c, void *u) {
    WasapiClient *wc = (WasapiClient *)u;
    u32 out = g_arg(c, 1);
    if (out) M32(out) = wc->buf_frames ? wc->buf_frames : 2048u;
    ret_stdcall(c, 0, 8);
}
static void ac_GetStreamLatency(XCtx *c, void *u) {
    (void)u; u32 out = g_arg(c, 1); if (out) M64(out) = 100000ull; /* 10 ms */
    ret_stdcall(c, 0, 8);
}
static void ac_GetCurrentPadding(XCtx *c, void *u) {
    WasapiClient *wc = (WasapiClient *)u;
    u32 out = g_arg(c, 1);
    u32 queued = wc->wr_pos - wc->rd_pos;
    if (queued > wc->buf_frames) queued = wc->buf_frames;
    if (out) M32(out) = queued;
    ret_stdcall(c, 0, 8);
}
static void ac_IsFormatSupported(XCtx *c, void *u) { (void)u; ret_stdcall(c, 0, 16); }
static void ac_GetMixFormat(XCtx *c, void *u) {
    (void)u;
    u32 ppFmt = g_arg(c, 1);
    u32 wf = bayo_malloc(40);
    memset(gptr(wf), 0, 40);
    /* WAVEFORMATEXTENSIBLE (40 bytes): 48 kHz stereo float32 (KSDATAFORMAT_SUBTYPE_IEEE_FLOAT) */
    M16(wf + 0)  = 0xFFFEu; /* WAVE_FORMAT_EXTENSIBLE */
    M16(wf + 2)  = 2u;      /* nChannels */
    M32(wf + 4)  = 48000u;  /* nSamplesPerSec */
    M32(wf + 8)  = 48000u * 8u; /* nAvgBytesPerSec */
    M16(wf + 12) = 8u;      /* nBlockAlign */
    M16(wf + 14) = 32u;     /* wBitsPerSample */
    M16(wf + 16) = 22u;     /* cbSize */
    M16(wf + 18) = 32u;     /* wValidBitsPerSample */
    M32(wf + 20) = 3u;      /* dwChannelMask = SPEAKER_FRONT_LEFT | SPEAKER_FRONT_RIGHT */
    /* KSDATAFORMAT_SUBTYPE_IEEE_FLOAT = {00000003-0000-0010-8000-00aa00389b71} */
    static const u8 kFloatGuid[16] = {
        0x03,0x00,0x00,0x00, 0x00,0x00, 0x10,0x00, 0x80,0x00, 0x00,0xaa,0x00,0x38,0x9b,0x71
    };
    memcpy(gptr(wf + 24), kFloatGuid, 16);
    if (ppFmt) M32(ppFmt) = wf;
    ret_stdcall(c, 0, 8);
}
static void ac_GetDevicePeriod(XCtx *c, void *u) {
    (void)u;
    u32 p1 = g_arg(c, 1), p2 = g_arg(c, 2);
    if (p1) M64(p1) = 100000ull;
    if (p2) M64(p2) = 30000ull;
    ret_stdcall(c, 0, 12);
}
static void ac_Start(XCtx *c, void *u) { start_coreaudio((WasapiClient *)u); ret_stdcall(c, 0, 4); }
static void ac_Stop(XCtx *c, void *u)  {
    WasapiClient *wc = (WasapiClient *)u;
    if (wc->au) AudioOutputUnitStop(wc->au);
    ret_stdcall(c, 0, 4);
}
static void ac_Reset(XCtx *c, void *u) {
    WasapiClient *wc = (WasapiClient *)u;
    wc->rd_pos = wc->wr_pos = 0;
    ret_stdcall(c, 0, 4);
}
static void ac_SetEventHandle(XCtx *c, void *u) {
    ((WasapiClient *)u)->event_handle = g_arg(c, 1);
    ret_stdcall(c, 0, 8);
}
static void ac_GetService(XCtx *c, void *u) {
    WasapiClient *wc = (WasapiClient *)u;
    u32 ppv = g_arg(c, 2);
    BayoComFn vt[6] = { com_qi, com_addref, com_release, arc_GetBuffer, arc_ReleaseBuffer, com_release };
    u32 v = bayo_create_com_vtable(vt, 6, wc, "IAudioRenderClient");
    u32 obj = bayo_alloc_com(16); M32(obj) = v;
    if (ppv) M32(ppv) = obj;
    ret_stdcall(c, 0, 12);
}

/* ============================================================================
 * IMMDevice & IMMDeviceEnumerator COM vtables
 * ============================================================================ */
static void dev_Activate(XCtx *c, void *u) {
    (void)u;
    u32 ppv = g_arg(c, 4);
    WasapiClient *wc = (WasapiClient *)calloc(1, sizeof(WasapiClient));
    wc->sample_rate = 48000; wc->channels = 2; wc->bits_per_sample = 32; wc->is_float = true;
    BayoComFn vt[15] = {
        com_qi, com_addref, com_release,
        ac_Initialize, ac_GetBufferSize, ac_GetStreamLatency, ac_GetCurrentPadding,
        ac_IsFormatSupported, ac_GetMixFormat, ac_GetDevicePeriod,
        ac_Start, ac_Stop, ac_Reset, ac_SetEventHandle, ac_GetService
    };
    u32 v = bayo_create_com_vtable(vt, 15, wc, "IAudioClient");
    u32 obj = bayo_alloc_com(16); M32(obj) = v;
    if (ppv) M32(ppv) = obj;
    ret_stdcall(c, 0, 20);
}
static void dev_stub(XCtx *c, void *u) { (void)u; ret_stdcall(c, 0, 12); }
static void dev_GetState(XCtx *c, void *u) {
    (void)u; u32 out = g_arg(c, 1); if (out) M32(out) = 1u; /* DEVICE_STATE_ACTIVE */
    ret_stdcall(c, 0, 8);
}

static void enum_GetDefaultAudioEndpoint(XCtx *c, void *u) {
    (void)u;
    u32 ppDev = g_arg(c, 3);
    BayoComFn vt[8] = { com_qi, com_addref, com_release, dev_Activate, dev_stub, dev_stub, dev_GetState, dev_stub };
    u32 v = bayo_create_com_vtable(vt, 8, NULL, "IMMDevice");
    u32 obj = bayo_alloc_com(16); M32(obj) = v;
    if (ppDev) M32(ppDev) = obj;
    ret_stdcall(c, 0, 16);
}
static void enum_stub8(XCtx *c, void *u)  { (void)u; ret_stdcall(c, 0, 8); }
static void enum_stub16(XCtx *c, void *u) { (void)u; ret_stdcall(c, 0, 16); }

static u32 create_mmdevice_enumerator(void) {
    BayoComFn vt[8] = {
        com_qi, com_addref, com_release,
        enum_stub16, enum_GetDefaultAudioEndpoint, enum_stub16, enum_stub8, enum_stub8
    };
    u32 v = bayo_create_com_vtable(vt, 8, NULL, "IMMDeviceEnumerator");
    u32 obj = bayo_alloc_com(16); M32(obj) = v;
    return obj;
}

/* ============================================================================
 * ole32.dll exports (8 imports)
 * ============================================================================ */
static void ole_CoInitializeEx(XCtx *c)  { ret_stdcall(c, 0, 8); }
static void ole_CoUninitialize(XCtx *c)  { ret_stdcall(c, 0, 0); }
static void ole_OleInitialize(XCtx *c)   { ret_stdcall(c, 0, 4); }
static void ole_OleUninitialize(XCtx *c) { ret_stdcall(c, 0, 0); }
static void ole_CoTaskMemFree(XCtx *c)   { bayo_free(g_arg(c, 0)); ret_stdcall(c, 0, 4); }
static void ole_CoCreateGuid(XCtx *c) {
    u32 out = g_arg(c, 0);
    if (out) arc4random_buf(gptr(out), 16);
    ret_stdcall(c, 0, 4);
}
static void ole_CreateStreamOnHGlobal(XCtx *c) { ret_stdcall(c, 0x80004001u, 12); }

static void ole_CoCreateInstance(XCtx *c) {
    u32 clsid_va = g_arg(c, 0);
    u32 ppv = g_arg(c, 4);
    u32 d1 = clsid_va ? M32(clsid_va) : 0;
    /* CLSID_MMDeviceEnumerator = {bcde0395-...} */
    if (d1 == 0xbcde0395u) {
        fprintf(stderr, "[audio] CoCreateInstance(CLSID_MMDeviceEnumerator) -> CoreAudio WASAPI shim\n");
        if (ppv) M32(ppv) = create_mmdevice_enumerator();
        ret_stdcall(c, 0, 20);
        return;
    }
    /* Return E_NOINTERFACE for XAudio2_7 so CRI AtomEx cleanly picks our WASAPI path! */
    fprintf(stderr, "[ole32] CoCreateInstance(clsid=0x%08x) -> E_NOINTERFACE\n", d1);
    if (ppv) M32(ppv) = 0;
    ret_stdcall(c, 0x80004002u, 20);
}

void bayo_register_audio(void) {
    bayo_register_import("ole32.dll", "CoInitializeEx", ole_CoInitializeEx);
    bayo_register_import("ole32.dll", "CoUninitialize", ole_CoUninitialize);
    bayo_register_import("ole32.dll", "OleInitialize", ole_OleInitialize);
    bayo_register_import("ole32.dll", "OleUninitialize", ole_OleUninitialize);
    bayo_register_import("ole32.dll", "CoTaskMemFree", ole_CoTaskMemFree);
    bayo_register_import("ole32.dll", "CoCreateGuid", ole_CoCreateGuid);
    bayo_register_import("ole32.dll", "CreateStreamOnHGlobal", ole_CreateStreamOnHGlobal);
    bayo_register_import("ole32.dll", "CoCreateInstance", ole_CoCreateInstance);
}
