// Utilidades de diagnostico: listar camaras y leer frames de una (las usa la herramienta de pruebas).
#include <windows.h>
#include <mfapi.h>
#include <mfidl.h>
#include <mfreadwrite.h>
#include <wrl/client.h>

#include <string>

#include "native.h"

using Microsoft::WRL::ComPtr;

namespace {
struct Devices {
    IMFActivate** list = nullptr;
    UINT32 count = 0;
    ~Devices() {
        for (UINT32 i = 0; i < count; i++) list[i]->Release();
        CoTaskMemFree(list);
    }
    HRESULT Enumerate() {
        ComPtr<IMFAttributes> a;
        HRESULT hr = MFCreateAttributes(&a, 1);
        if (SUCCEEDED(hr)) hr = a->SetGUID(MF_DEVSOURCE_ATTRIBUTE_SOURCE_TYPE, MF_DEVSOURCE_ATTRIBUTE_SOURCE_TYPE_VIDCAP_GUID);
        if (SUCCEEDED(hr)) hr = MFEnumDeviceSources(a.Get(), &list, &count);
        return hr;
    }
    std::wstring Name(UINT32 i) {
        wchar_t* n = nullptr;
        UINT32 len = 0;
        std::wstring s;
        if (SUCCEEDED(list[i]->GetAllocatedString(MF_DEVSOURCE_ATTRIBUTE_FRIENDLY_NAME, &n, &len))) { s = n; CoTaskMemFree(n); }
        return s;
    }
};
}  // namespace

// Escribe los nombres de las camaras separados por '\n'. Devuelve cuantas hay (o HRESULT negativo).
PC_API int32_t pc_test_list_cameras(wchar_t* buffer, int32_t chars) {
    Devices d;
    HRESULT hr = d.Enumerate();
    if (FAILED(hr)) return hr;
    std::wstring all;
    for (UINT32 i = 0; i < d.count; i++) all += d.Name(i) + L"\n";
    wcsncpy_s(buffer, chars, all.c_str(), _TRUNCATE);
    return (int32_t)d.count;
}

// Abre la camara `name`, lee frames durante `timeoutMs` y devuelve cuantos leyo (o HRESULT negativo).
// `centerY` = luma del pixel central del ultimo frame (NV12).
PC_API int32_t pc_test_capture(const wchar_t* name, int32_t timeoutMs, int32_t* width, int32_t* height, int32_t* centerY) {
    return pc_test_capture_size(name, timeoutMs, 0, 0, width, height, centerY);
}

PC_API int32_t pc_test_capture_size(const wchar_t* name, int32_t timeoutMs, int32_t requestWidth, int32_t requestHeight,
                                    int32_t* width, int32_t* height, int32_t* centerY) {
    Devices d;
    HRESULT hr = d.Enumerate();
    if (FAILED(hr)) return hr;
    for (UINT32 i = 0; i < d.count; i++) {
        if (d.Name(i).rfind(name, 0) != 0) continue;  // Windows anade " (Windows Virtual Camera)"
        ComPtr<IMFMediaSource> source;
        hr = d.list[i]->ActivateObject(IID_PPV_ARGS(&source));
        if (FAILED(hr)) return hr;
        ComPtr<IMFSourceReader> reader;
        hr = MFCreateSourceReaderFromMediaSource(source.Get(), nullptr, &reader);
        if (FAILED(hr)) return hr;
        ComPtr<IMFMediaType> type;
        MFCreateMediaType(&type);
        type->SetGUID(MF_MT_MAJOR_TYPE, MFMediaType_Video);
        type->SetGUID(MF_MT_SUBTYPE, MFVideoFormat_NV12);
        if (requestWidth > 0 && requestHeight > 0) {
            // Elige el formato nativo de la camara con ese tamano.
            for (DWORD t = 0;; t++) {
                ComPtr<IMFMediaType> native;
                if (FAILED(reader->GetNativeMediaType((DWORD)MF_SOURCE_READER_FIRST_VIDEO_STREAM, t, &native))) break;
                GUID sub{};
                UINT32 nw = 0, nh = 0;
                native->GetGUID(MF_MT_SUBTYPE, &sub);
                MFGetAttributeSize(native.Get(), MF_MT_FRAME_SIZE, &nw, &nh);
                if (sub == MFVideoFormat_NV12 && nw == (UINT32)requestWidth && nh == (UINT32)requestHeight) { type = native; break; }
            }
        }
        hr = reader->SetCurrentMediaType((DWORD)MF_SOURCE_READER_FIRST_VIDEO_STREAM, nullptr, type.Get());
        if (FAILED(hr)) return hr;
        ComPtr<IMFMediaType> current;
        reader->GetCurrentMediaType((DWORD)MF_SOURCE_READER_FIRST_VIDEO_STREAM, &current);
        UINT32 w = 0, h = 0;
        MFGetAttributeSize(current.Get(), MF_MT_FRAME_SIZE, &w, &h);
        *width = (int32_t)w;
        *height = (int32_t)h;
        int32_t frames = 0;
        ULONGLONG end = GetTickCount64() + (ULONGLONG)timeoutMs;
        while (GetTickCount64() < end) {
            DWORD idx = 0, flags = 0;
            LONGLONG ts = 0;
            ComPtr<IMFSample> sample;
            hr = reader->ReadSample((DWORD)MF_SOURCE_READER_FIRST_VIDEO_STREAM, 0, &idx, &flags, &ts, &sample);
            if (FAILED(hr)) return frames > 0 ? frames : hr;
            if (!sample) continue;
            ComPtr<IMFMediaBuffer> buf;
            if (FAILED(sample->ConvertToContiguousBuffer(&buf))) continue;
            BYTE* p = nullptr;
            DWORD len = 0;
            if (SUCCEEDED(buf->Lock(&p, nullptr, &len))) {
                size_t off = (size_t)(h / 2) * w + w / 2;
                if (off < len) *centerY = p[off];
                buf->Unlock();
            }
            frames++;
        }
        source->Shutdown();
        return frames;
    }
    return HRESULT_FROM_WIN32(ERROR_NOT_FOUND);
}
