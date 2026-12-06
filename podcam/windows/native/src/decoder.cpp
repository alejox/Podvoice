// Decodificadores de Media Foundation (incluidos en Windows): H.264 y AAC.
#include <windows.h>
#include <mfapi.h>
#include <mferror.h>
#include <mfidl.h>
#include <mftransform.h>
#include <wmcodecdsp.h>
#include <wrl/client.h>

#include <algorithm>
#include <atomic>
#include <cstring>
#include <mutex>
#include <vector>

#include "adjust.h"
#include "native.h"
#include "shared_frame.h"

using Microsoft::WRL::ComPtr;
using namespace podcam;

int32_t VcamWriteNv12(const uint8_t* y, uint32_t yPitch, const uint8_t* uv, uint32_t uvPitch, uint32_t w, uint32_t h);  // vcam_client.cpp

namespace {

HRESULT MakeSample(const uint8_t* data, DWORD length, LONGLONG time, IMFSample** out) {
    ComPtr<IMFMediaBuffer> buf;
    HRESULT hr = MFCreateMemoryBuffer(length, &buf);
    if (FAILED(hr)) return hr;
    BYTE* dst = nullptr;
    hr = buf->Lock(&dst, nullptr, nullptr);
    if (FAILED(hr)) return hr;
    memcpy(dst, data, length);
    buf->Unlock();
    buf->SetCurrentLength(length);
    ComPtr<IMFSample> sample;
    hr = MFCreateSample(&sample);
    if (FAILED(hr)) return hr;
    sample->AddBuffer(buf.Get());
    sample->SetSampleTime(time);
    *out = sample.Detach();
    return S_OK;
}

// Obtiene una muestra de salida de un MFT (sirve tanto si el MFT aporta las muestras como si no).
HRESULT PullOutput(IMFTransform* mft, IMFSample** out) {
    MFT_OUTPUT_STREAM_INFO info{};
    HRESULT hr = mft->GetOutputStreamInfo(0, &info);
    if (FAILED(hr)) return hr;
    ComPtr<IMFSample> sample;
    bool provides = (info.dwFlags & (MFT_OUTPUT_STREAM_PROVIDES_SAMPLES | MFT_OUTPUT_STREAM_CAN_PROVIDE_SAMPLES)) != 0;
    if (!provides) {
        ComPtr<IMFMediaBuffer> buf;
        hr = MFCreateMemoryBuffer(std::max<DWORD>(info.cbSize, 4096), &buf);
        if (FAILED(hr)) return hr;
        MFCreateSample(&sample);
        sample->AddBuffer(buf.Get());
    }
    MFT_OUTPUT_DATA_BUFFER odb{};
    odb.pSample = sample.Get();
    DWORD status = 0;
    hr = mft->ProcessOutput(0, 1, &odb, &status);
    if (odb.pEvents) odb.pEvents->Release();
    if (FAILED(hr)) {
        if (provides && odb.pSample) odb.pSample->Release();
        return hr;
    }
    if (provides) *out = odb.pSample;  // ya viene con una referencia
    else *out = sample.Detach();
    return S_OK;
}

// ---------------------------------------------------------------- Video

struct VideoDecoder {
    ComPtr<IMFTransform> mft;
    int previewW, previewH;
    UINT32 width = 0, height = 0;          // tamano visible
    UINT32 codedHeight = 0;                // con relleno (p.ej. 1088)
    std::vector<uint8_t> nv12;             // ultimo frame NV12 1920x1080
    std::mutex lock;
    bool hasFrame = false;
    bool newPreview = false;
    std::atomic<bool> vcam{false};
    std::mutex adjustLock;                 // protege `adjust` (lo cambia la interfaz desde otro hilo)
    Adjust adjust;                         // ajustes pedidos, ya saneados
    AdjustTables tables;                   // solo las toca el hilo que decodifica
    std::vector<uint8_t> work;             // frame intermedio de los ajustes (solo el hilo que decodifica)

    HRESULT Init() {
        HRESULT hr = CoCreateInstance(CLSID_CMSH264DecoderMFT, nullptr, CLSCTX_INPROC_SERVER, IID_PPV_ARGS(&mft));
        if (FAILED(hr)) return hr;
        ComPtr<IMFAttributes> attrs;
        if (SUCCEEDED(mft->GetAttributes(&attrs))) attrs->SetUINT32(MF_LOW_LATENCY, TRUE);
        ComPtr<IMFMediaType> in;
        MFCreateMediaType(&in);
        in->SetGUID(MF_MT_MAJOR_TYPE, MFMediaType_Video);
        in->SetGUID(MF_MT_SUBTYPE, MFVideoFormat_H264);
        in->SetUINT32(MF_MT_INTERLACE_MODE, MFVideoInterlace_Progressive);
        hr = mft->SetInputType(0, in.Get(), 0);
        if (FAILED(hr)) return hr;
        hr = SetOutputNv12();
        if (FAILED(hr)) return hr;
        mft->ProcessMessage(MFT_MESSAGE_NOTIFY_BEGIN_STREAMING, 0);
        mft->ProcessMessage(MFT_MESSAGE_NOTIFY_START_OF_STREAM, 0);
        nv12.assign(kNv12Size, 0);
        FillPlaceholderNv12(nv12.data(), kFrameWidth, nv12.data() + kFrameWidth * kFrameHeight, kFrameWidth);
        return S_OK;
    }

    HRESULT SetOutputNv12() {
        for (DWORD i = 0;; i++) {
            ComPtr<IMFMediaType> t;
            HRESULT hr = mft->GetOutputAvailableType(0, i, &t);
            if (FAILED(hr)) return hr;
            GUID sub{};
            t->GetGUID(MF_MT_SUBTYPE, &sub);
            if (sub == MFVideoFormat_NV12) {
                hr = mft->SetOutputType(0, t.Get(), 0);
                if (FAILED(hr)) return hr;
                UINT32 w = 0, h = 0;
                MFGetAttributeSize(t.Get(), MF_MT_FRAME_SIZE, &w, &h);
                codedHeight = h;
                MFVideoArea area{};
                if (SUCCEEDED(t->GetBlob(MF_MT_MINIMUM_DISPLAY_APERTURE, reinterpret_cast<UINT8*>(&area), sizeof(area), nullptr))) {
                    width = area.Area.cx; height = area.Area.cy;
                } else { width = w; height = h; }
                return S_OK;
            }
        }
    }

    int32_t Decode(const uint8_t* data, int32_t length, int64_t ptsUs) {
        ComPtr<IMFSample> in;
        HRESULT hr = MakeSample(data, (DWORD)length, ptsUs * 10, &in);
        if (FAILED(hr)) return hr;
        hr = mft->ProcessInput(0, in.Get(), 0);
        int32_t frames = 0;
        if (hr == MF_E_NOTACCEPTING) { frames += Drain(); hr = mft->ProcessInput(0, in.Get(), 0); }
        if (FAILED(hr)) return hr;
        frames += Drain();
        return frames;
    }

    int32_t Drain() {
        int32_t frames = 0;
        for (int guard = 0; guard < 8; guard++) {
            ComPtr<IMFSample> out;
            HRESULT hr = PullOutput(mft.Get(), &out);
            if (hr == MF_E_TRANSFORM_STREAM_CHANGE) { if (FAILED(SetOutputNv12())) break; continue; }
            if (FAILED(hr)) break;  // MF_E_TRANSFORM_NEED_MORE_INPUT
            if (SUCCEEDED(Store(out.Get()))) frames++;
        }
        return frames;
    }

    HRESULT Store(IMFSample* sample) {
        ComPtr<IMFMediaBuffer> buf;
        HRESULT hr = sample->ConvertToContiguousBuffer(&buf);
        if (FAILED(hr)) return hr;
        BYTE* p = nullptr;
        LONG pitch = 0;
        ComPtr<IMF2DBuffer> b2d;
        bool locked2d = false;
        if (SUCCEEDED(buf.As(&b2d)) && SUCCEEDED(b2d->Lock2D(&p, &pitch))) locked2d = true;
        else {
            DWORD len = 0;
            if (FAILED(buf->Lock(&p, nullptr, &len))) return E_FAIL;
            pitch = (LONG)width;
        }
        if (width == 0 || height == 0 || pitch <= 0) { if (locked2d) b2d->Unlock2D(); else buf->Unlock(); return E_FAIL; }
        UINT32 coded = codedHeight >= height ? codedHeight : height;
        const uint8_t* y = p;
        const uint8_t* uv = p + (size_t)pitch * coded;
        Adjust a;
        {
            std::lock_guard<std::mutex> g(adjustLock);
            a = adjust;
        }
        uint8_t* ny = nv12.data();
        uint8_t* nuv = ny + kFrameWidth * kFrameHeight;
        // Ajustes de imagen: a la resolucion original si la camara virtual esta en uso; si no, basta con 1080p.
        // Lo pesado se hace sobre `work` antes de tomar el lock que comparte la vista previa.
        bool adjusted = false, adjustedFull = false;
        bool wantFull = vcam && width <= kMaxFrameWidth && height <= kMaxFrameHeight && !AdjustIsNeutral(a) && pc_vcam_in_use() == 1;
        if (wantFull && tables.Prepare(a, width, height)) {
            const size_t ySize = (size_t)width * height;
            work.resize(ySize * 3 / 2);
            tables.Apply(y, (size_t)pitch, uv, (size_t)pitch, work.data(), work.data() + ySize);
            adjusted = adjustedFull = true;
        } else if (tables.Prepare(a, kFrameWidth, kFrameHeight)) {
            work.resize(kNv12Size);
            ScaleNv12(y, pitch, uv, pitch, width, height, work.data(), kFrameWidth, work.data() + kFrameWidth * kFrameHeight,
                      kFrameWidth, kFrameWidth, kFrameHeight);
            adjusted = true;
        }
        {
            std::lock_guard<std::mutex> g(lock);
            if (adjustedFull)
                ScaleNv12(work.data(), (LONG)width, work.data() + (size_t)width * height, (LONG)width, width, height,
                          ny, kFrameWidth, nuv, kFrameWidth, kFrameWidth, kFrameHeight);
            else if (adjusted)
                tables.Apply(work.data(), kFrameWidth, work.data() + kFrameWidth * kFrameHeight, kFrameWidth, ny, nuv);
            else
                ScaleNv12(y, pitch, uv, pitch, width, height, ny, kFrameWidth, nuv, kFrameWidth, kFrameWidth, kFrameHeight);
            hasFrame = true;
            newPreview = true;
        }
        // A la camara virtual va el frame a la resolucion original (hasta 4K); si es mayor, el de 1080p.
        if (vcam) {
            int32_t written = 0;
            if (adjustedFull)
                written = VcamWriteNv12(work.data(), width, work.data() + (size_t)width * height, width, width, height);
            else if (!adjusted)
                written = VcamWriteNv12(y, (uint32_t)pitch, uv, (uint32_t)pitch, width, height);
            if (!written) VcamWriteNv12(ny, kFrameWidth, nuv, kFrameWidth, kFrameWidth, kFrameHeight);
        }
        if (locked2d) b2d->Unlock2D(); else buf->Unlock();
        return S_OK;
    }

    // Escalado NV12 por vecino mas cercano (si el tamano coincide, es una copia).
    static void ScaleNv12(const uint8_t* sy, LONG syp, const uint8_t* suv, LONG suvp, UINT32 sw, UINT32 sh,
                          uint8_t* dy, UINT32 dyp, uint8_t* duv, UINT32 duvp, UINT32 dw, UINT32 dh) {
        if (sw == dw && sh == dh) {
            for (UINT32 r = 0; r < dh; r++) memcpy(dy + r * dyp, sy + r * syp, dw);
            for (UINT32 r = 0; r < dh / 2; r++) memcpy(duv + r * duvp, suv + r * suvp, dw);
            return;
        }
        std::vector<UINT32> xs(dw);
        for (UINT32 x = 0; x < dw; x++) xs[x] = (UINT32)((uint64_t)x * sw / dw);
        for (UINT32 r = 0; r < dh; r++) {
            const uint8_t* src = sy + (size_t)((uint64_t)r * sh / dh) * syp;
            uint8_t* dst = dy + (size_t)r * dyp;
            for (UINT32 x = 0; x < dw; x++) dst[x] = src[xs[x]];
        }
        for (UINT32 r = 0; r < dh / 2; r++) {
            const uint8_t* src = suv + (size_t)((uint64_t)r * (sh / 2) / (dh / 2)) * suvp;
            uint8_t* dst = duv + (size_t)r * duvp;
            for (UINT32 x = 0; x < dw; x += 2) {
                UINT32 sx = xs[x] & ~1u;
                dst[x] = src[sx];
                dst[x + 1] = src[sx + 1];
            }
        }
    }

    // NV12 1920x1080 -> BGRA (tamano de vista previa), BT.709 rango limitado.
    int32_t Preview(uint8_t* bgra, int32_t stride) {
        std::lock_guard<std::mutex> g(lock);
        if (!hasFrame) return 0;
        bool fresh = newPreview;
        newPreview = false;
        const uint8_t* Y = nv12.data();
        const uint8_t* UV = nv12.data() + kFrameWidth * kFrameHeight;
        for (int r = 0; r < previewH; r++) {
            UINT32 sr = (UINT32)((uint64_t)r * kFrameHeight / previewH);
            const uint8_t* yrow = Y + sr * kFrameWidth;
            const uint8_t* uvrow = UV + (sr / 2) * kFrameWidth;
            uint8_t* out = bgra + (size_t)r * stride;
            for (int c = 0; c < previewW; c++) {
                UINT32 sc = (UINT32)((uint64_t)c * kFrameWidth / previewW);
                int yv = yrow[sc] - 16, u = uvrow[sc & ~1u] - 128, v = uvrow[(sc & ~1u) + 1] - 128;
                int R = (298 * yv + 459 * v + 128) >> 8;
                int G = (298 * yv - 55 * u - 136 * v + 128) >> 8;
                int B = (298 * yv + 541 * u + 128) >> 8;
                out[c * 4 + 0] = (uint8_t)std::clamp(B, 0, 255);
                out[c * 4 + 1] = (uint8_t)std::clamp(G, 0, 255);
                out[c * 4 + 2] = (uint8_t)std::clamp(R, 0, 255);
                out[c * 4 + 3] = 255;
            }
        }
        return fresh ? 1 : 0;
    }
};

// ---------------------------------------------------------------- Audio

struct AudioDecoder {
    ComPtr<IMFTransform> mft;
    int rate = 0, channels = 0;

    HRESULT Configure(int sampleRate, int ch) {
        mft.Reset();
        HRESULT hr = CoCreateInstance(CLSID_CMSAACDecMFT, nullptr, CLSCTX_INPROC_SERVER, IID_PPV_ARGS(&mft));
        if (FAILED(hr)) return hr;
        ComPtr<IMFMediaType> in;
        MFCreateMediaType(&in);
        in->SetGUID(MF_MT_MAJOR_TYPE, MFMediaType_Audio);
        in->SetGUID(MF_MT_SUBTYPE, MFAudioFormat_AAC);
        in->SetUINT32(MF_MT_AUDIO_SAMPLES_PER_SECOND, sampleRate);
        in->SetUINT32(MF_MT_AUDIO_NUM_CHANNELS, ch);
        in->SetUINT32(MF_MT_AUDIO_BITS_PER_SAMPLE, 16);
        in->SetUINT32(MF_MT_AAC_PAYLOAD_TYPE, 0);  // raw
        in->SetUINT32(MF_MT_AAC_AUDIO_PROFILE_LEVEL_INDICATION, 0x29);
        // HEAACWAVEINFO (sin WAVEFORMATEX) + AudioSpecificConfig
        static const int rates[] = {96000, 88200, 64000, 48000, 44100, 32000, 24000, 22050, 16000, 12000, 11025, 8000, 7350};
        int idx = 3;
        for (int i = 0; i < 13; i++) if (rates[i] == sampleRate) idx = i;
        uint8_t user[14] = {0, 0, 0xFE, 0, 0, 0, 0, 0, 0, 0, 0, 0,
                            (uint8_t)((2 << 3) | (idx >> 1)), (uint8_t)(((idx & 1) << 7) | (ch << 3))};
        in->SetBlob(MF_MT_USER_DATA, user, sizeof(user));
        hr = mft->SetInputType(0, in.Get(), 0);
        if (FAILED(hr)) return hr;
        for (DWORD i = 0;; i++) {
            ComPtr<IMFMediaType> t;
            hr = mft->GetOutputAvailableType(0, i, &t);
            if (FAILED(hr)) return hr;
            GUID sub{};
            t->GetGUID(MF_MT_SUBTYPE, &sub);
            if (sub == MFAudioFormat_Float) { hr = mft->SetOutputType(0, t.Get(), 0); break; }
        }
        if (FAILED(hr)) return hr;
        mft->ProcessMessage(MFT_MESSAGE_NOTIFY_BEGIN_STREAMING, 0);
        rate = sampleRate; channels = ch;
        return S_OK;
    }

    int32_t Decode(const uint8_t* aac, int32_t length, int sampleRate, int ch, float* out, int32_t maxPerChannel) {
        if (!mft || sampleRate != rate || ch != channels) {
            HRESULT hr = Configure(sampleRate, ch);
            if (FAILED(hr)) return hr;
        }
        ComPtr<IMFSample> in;
        HRESULT hr = MakeSample(aac, (DWORD)length, 0, &in);
        if (FAILED(hr)) return hr;
        hr = mft->ProcessInput(0, in.Get(), 0);
        if (FAILED(hr)) return hr;
        int32_t written = 0;
        for (int guard = 0; guard < 4; guard++) {
            ComPtr<IMFSample> s;
            if (FAILED(PullOutput(mft.Get(), &s))) break;
            ComPtr<IMFMediaBuffer> buf;
            if (FAILED(s->ConvertToContiguousBuffer(&buf))) break;
            BYTE* p = nullptr;
            DWORD len = 0;
            if (FAILED(buf->Lock(&p, nullptr, &len))) break;
            int32_t frames = (int32_t)(len / sizeof(float) / channels);
            int32_t n = std::min(frames, maxPerChannel - written);
            memcpy(out + (size_t)written * channels, p, (size_t)n * channels * sizeof(float));
            written += n;
            buf->Unlock();
        }
        return written;
    }
};

}  // namespace

PC_API void* pc_vdec_create(int32_t previewWidth, int32_t previewHeight) {
    auto d = new VideoDecoder();
    d->previewW = previewWidth;
    d->previewH = previewHeight;
    if (FAILED(d->Init())) { delete d; return nullptr; }
    return d;
}

PC_API void pc_vdec_destroy(void* dec) { delete static_cast<VideoDecoder*>(dec); }

PC_API int32_t pc_vdec_decode(void* dec, const uint8_t* annexB, int32_t length, int64_t ptsUs) {
    return static_cast<VideoDecoder*>(dec)->Decode(annexB, length, ptsUs);
}

PC_API int32_t pc_vdec_preview(void* dec, uint8_t* bgra, int32_t stride) {
    return static_cast<VideoDecoder*>(dec)->Preview(bgra, stride);
}

PC_API int32_t pc_vdec_nv12(void* dec, uint8_t* out) {
    auto d = static_cast<VideoDecoder*>(dec);
    std::lock_guard<std::mutex> g(d->lock);
    if (!d->hasFrame) return 0;
    memcpy(out, d->nv12.data(), kNv12Size);
    return 1;
}

PC_API void pc_vdec_source_size(void* dec, int32_t* width, int32_t* height) {
    auto d = static_cast<VideoDecoder*>(dec);
    *width = (int32_t)d->width;
    *height = (int32_t)d->height;
}

PC_API void pc_vdec_set_vcam_output(void* dec, int32_t enabled) { static_cast<VideoDecoder*>(dec)->vcam = enabled != 0; }

PC_API void pc_vdec_set_adjust(void* dec, const PcAdjust* adjust) {
    auto d = static_cast<VideoDecoder*>(dec);
    Adjust a;  // neutro
    if (adjust) {
        a.exp = adjust->exp; a.con = adjust->con; a.sat = adjust->sat; a.temp = adjust->temp; a.tint = adjust->tint;
        a.vignette = adjust->vignette; a.zoomPermille = adjust->zoomPermille; a.mirror = adjust->mirror; a.rotate = adjust->rotate;
    }
    a = SanitizeAdjust(a);
    std::lock_guard<std::mutex> g(d->adjustLock);
    d->adjust = a;
}

PC_API void* pc_adec_create() { return new AudioDecoder(); }
PC_API void pc_adec_destroy(void* dec) { delete static_cast<AudioDecoder*>(dec); }

PC_API int32_t pc_adec_decode(void* dec, const uint8_t* aac, int32_t length, int32_t sampleRate, int32_t channels,
                              float* out, int32_t maxSamplesPerChannel) {
    return static_cast<AudioDecoder*>(dec)->Decode(aac, length, sampleRate, channels, out, maxSamplesPerChannel);
}
