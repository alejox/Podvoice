#include "vcam.h"

#include <sddl.h>
#include <algorithm>

using namespace podcam;

// PINNAME_VIDEO_CAPTURE (ksmedia.h) definido aqui para no depender de ksguid.lib
static const GUID kPinCategoryCapture = {0xfb6c4281, 0x0353, 0x11d1, {0x90, 0x5f, 0x00, 0x00, 0xc0, 0xcc, 0x16, 0xba}};
static const LONGLONG kFrameDuration = 10'000'000 / 30;

static HRESULT MakeVideoType(const GUID& subtype, IMFMediaType** out) {
    ComPtr<IMFMediaType> t;
    HRESULT hr = MFCreateMediaType(&t);
    if (FAILED(hr)) return hr;
    t->SetGUID(MF_MT_MAJOR_TYPE, MFMediaType_Video);
    t->SetGUID(MF_MT_SUBTYPE, subtype);
    MFSetAttributeSize(t.Get(), MF_MT_FRAME_SIZE, kFrameWidth, kFrameHeight);
    MFSetAttributeRatio(t.Get(), MF_MT_FRAME_RATE, 30, 1);
    MFSetAttributeRatio(t.Get(), MF_MT_PIXEL_ASPECT_RATIO, 1, 1);
    t->SetUINT32(MF_MT_INTERLACE_MODE, MFVideoInterlace_Progressive);
    t->SetUINT32(MF_MT_ALL_SAMPLES_INDEPENDENT, TRUE);
    UINT32 stride = subtype == MFVideoFormat_NV12 ? kFrameWidth : kFrameWidth * 4;
    UINT32 size = subtype == MFVideoFormat_NV12 ? kNv12Size : kFrameWidth * kFrameHeight * 4;
    t->SetUINT32(MF_MT_DEFAULT_STRIDE, stride);
    t->SetUINT32(MF_MT_SAMPLE_SIZE, size);
    t->SetUINT32(MF_MT_AVG_BITRATE, size * 8 * 30);
    *out = t.Detach();
    return S_OK;
}

HRESULT MediaStream::Initialize(MediaSource* source, DWORD index) {
    _source = source;
    HRESULT hr = MFCreateEventQueue(&_queue);
    if (FAILED(hr)) return hr;
    hr = MFCreateAttributes(&_attributes, 8);
    if (FAILED(hr)) return hr;
    _attributes->SetGUID(MF_DEVICESTREAM_STREAM_CATEGORY, kPinCategoryCapture);
    _attributes->SetUINT32(MF_DEVICESTREAM_STREAM_ID, index);
    _attributes->SetUINT32(MF_DEVICESTREAM_FRAMESERVER_SHARED, 1);
    _attributes->SetUINT32(MF_DEVICESTREAM_ATTRIBUTE_FRAMESOURCE_TYPES, MFFrameSourceTypes_Color);

    ComPtr<IMFMediaType> nv12, rgb32;
    hr = MakeVideoType(MFVideoFormat_NV12, &nv12);
    if (SUCCEEDED(hr)) hr = MakeVideoType(MFVideoFormat_RGB32, &rgb32);
    if (FAILED(hr)) return hr;
    IMFMediaType* types[] = {nv12.Get(), rgb32.Get()};
    hr = MFCreateStreamDescriptor(index, 2, types, &_descriptor);
    if (FAILED(hr)) return hr;
    ComPtr<IMFMediaTypeHandler> handler;
    hr = _descriptor->GetMediaTypeHandler(&handler);
    if (SUCCEEDED(hr)) hr = handler->SetCurrentMediaType(nv12.Get());
    return hr;
}

HRESULT MediaStream::SetAllocator(IUnknown* allocator) {
    std::lock_guard g(_lock);
    _allocator.Reset();
    if (allocator) allocator->QueryInterface(IID_PPV_ARGS(&_allocator));
    return S_OK;
}

HRESULT MediaStream::Start(IMFMediaType* type) {
    std::lock_guard g(_lock);
    if (_shutdown) return MF_E_SHUTDOWN;
    if (type) type->GetGUID(MF_MT_SUBTYPE, &_subtype);
    if (_allocator) {
        _allocator->UninitializeSampleAllocator();
        HRESULT hr = _allocator->InitializeSampleAllocator(10, type);
        if (FAILED(hr)) return hr;
    }
    _reader.Open();
    _state = MF_STREAM_STATE_RUNNING;
    return S_OK;
}

HRESULT MediaStream::Stop() {
    std::lock_guard g(_lock);
    if (_shutdown) return MF_E_SHUTDOWN;
    if (_allocator) _allocator->UninitializeSampleAllocator();
    _state = MF_STREAM_STATE_STOPPED;
    return _queue->QueueEventParamVar(MEStreamStopped, GUID_NULL, S_OK, nullptr);
}

void MediaStream::Shutdown() {
    std::lock_guard g(_lock);
    if (_shutdown) return;
    _shutdown = true;
    if (_allocator) { _allocator->UninitializeSampleAllocator(); _allocator.Reset(); }
    _queue->Shutdown();
    _source = nullptr;
}

IFACEMETHODIMP MediaStream::BeginGetEvent(IMFAsyncCallback* callback, IUnknown* state) {
    std::lock_guard g(_lock);
    if (_shutdown) return MF_E_SHUTDOWN;
    return _queue->BeginGetEvent(callback, state);
}

IFACEMETHODIMP MediaStream::EndGetEvent(IMFAsyncResult* result, IMFMediaEvent** event) {
    std::lock_guard g(_lock);
    if (_shutdown) return MF_E_SHUTDOWN;
    return _queue->EndGetEvent(result, event);
}

IFACEMETHODIMP MediaStream::GetEvent(DWORD flags, IMFMediaEvent** event) {
    ComPtr<IMFMediaEventQueue> q;
    {
        std::lock_guard g(_lock);
        if (_shutdown) return MF_E_SHUTDOWN;
        q = _queue;
    }
    return q->GetEvent(flags, event);
}

IFACEMETHODIMP MediaStream::QueueEvent(MediaEventType type, REFGUID ext, HRESULT status, const PROPVARIANT* value) {
    std::lock_guard g(_lock);
    if (_shutdown) return MF_E_SHUTDOWN;
    return _queue->QueueEventParamVar(type, ext, status, value);
}

IFACEMETHODIMP MediaStream::GetMediaSource(IMFMediaSource** source) {
    if (!source) return E_POINTER;
    std::lock_guard g(_lock);
    if (_shutdown || !_source) return MF_E_SHUTDOWN;
    return _source->QueryInterface(IID_PPV_ARGS(source));
}

IFACEMETHODIMP MediaStream::GetStreamDescriptor(IMFStreamDescriptor** descriptor) {
    if (!descriptor) return E_POINTER;
    std::lock_guard g(_lock);
    if (_shutdown) return MF_E_SHUTDOWN;
    return _descriptor.CopyTo(descriptor);
}

IFACEMETHODIMP MediaStream::RequestSample(IUnknown* token) {
    // Ritmo de 30 fps: el consumidor pide frames tan rapido como se le entregan.
    LONGLONG now = MFGetSystemTime();
    LONGLONG due = _nextDue.load();
    if (due > now) Sleep((DWORD)((due - now) / 10000));
    now = MFGetSystemTime();
    _nextDue.store((due > 0 && now - due < kFrameDuration) ? due + kFrameDuration : now + kFrameDuration);

    std::lock_guard g(_lock);
    if (_shutdown) return MF_E_SHUTDOWN;
    if (_state != MF_STREAM_STATE_RUNNING) return MF_E_INVALIDREQUEST;

    bool nv12 = _subtype == MFVideoFormat_NV12;
    ComPtr<IMFSample> sample;
    HRESULT hr;
    if (_allocator) {
        hr = _allocator->AllocateSample(&sample);
    } else {
        ComPtr<IMFMediaBuffer> buf;
        hr = MFCreate2DMediaBuffer(kFrameWidth, kFrameHeight, nv12 ? MFVideoFormat_NV12.Data1 : MFVideoFormat_RGB32.Data1, FALSE, &buf);
        if (SUCCEEDED(hr)) hr = MFCreateSample(&sample);
        if (SUCCEEDED(hr)) hr = sample->AddBuffer(buf.Get());
    }
    if (FAILED(hr)) return hr;

    ComPtr<IMFMediaBuffer> buffer;
    hr = sample->GetBufferByIndex(0, &buffer);
    if (FAILED(hr)) return hr;
    ComPtr<IMF2DBuffer2> b2d;
    BYTE* scan0 = nullptr;
    LONG pitch = 0;
    if (SUCCEEDED(buffer.As(&b2d))) {
        BYTE* start = nullptr;
        DWORD length = 0;
        hr = b2d->Lock2DSize(MF2DBuffer_LockFlags_Write, &scan0, &pitch, &start, &length);
        if (FAILED(hr)) return hr;
        if (nv12) _reader.CopyNv12(scan0, pitch, scan0 + (size_t)pitch * kFrameHeight, pitch);
        else _reader.CopyBgra(scan0, pitch);
        b2d->Unlock2D();
    } else {
        DWORD max = 0;
        hr = buffer->Lock(&scan0, &max, nullptr);
        if (FAILED(hr)) return hr;
        if (nv12) _reader.CopyNv12(scan0, kFrameWidth, scan0 + kFrameWidth * kFrameHeight, kFrameWidth);
        else _reader.CopyBgra(scan0, kFrameWidth * 4);
        buffer->Unlock();
        buffer->SetCurrentLength(nv12 ? kNv12Size : kFrameWidth * kFrameHeight * 4);
    }
    sample->SetSampleTime(MFGetSystemTime());
    sample->SetSampleDuration(kFrameDuration);
    if (token) sample->SetUnknown(MFSampleExtension_Token, token);
    return _queue->QueueEventParamUnk(MEMediaSample, GUID_NULL, S_OK, sample.Get());
}

IFACEMETHODIMP MediaStream::SetStreamState(MF_STREAM_STATE state) {
    std::lock_guard g(_lock);
    if (_shutdown) return MF_E_SHUTDOWN;
    _state = state;
    return S_OK;
}

IFACEMETHODIMP MediaStream::GetStreamState(MF_STREAM_STATE* state) {
    if (!state) return E_POINTER;
    std::lock_guard g(_lock);
    if (_shutdown) return MF_E_SHUTDOWN;
    *state = _state;
    return S_OK;
}

IFACEMETHODIMP MediaStream::KsProperty(PKSPROPERTY, ULONG, LPVOID, ULONG, ULONG* returned) {
    if (returned) *returned = 0;
    return HRESULT_FROM_WIN32(ERROR_SET_NOT_FOUND);
}

IFACEMETHODIMP MediaStream::KsMethod(PKSMETHOD, ULONG, LPVOID, ULONG, ULONG* returned) {
    if (returned) *returned = 0;
    return HRESULT_FROM_WIN32(ERROR_SET_NOT_FOUND);
}

IFACEMETHODIMP MediaStream::KsEvent(PKSEVENT, ULONG, LPVOID, ULONG, ULONG* returned) {
    if (returned) *returned = 0;
    return HRESULT_FROM_WIN32(ERROR_SET_NOT_FOUND);
}

// ---------------------------------------------------------------- FrameReader

FrameReader::~FrameReader() {
    if (_view) UnmapViewOfFile(_view);
    if (_mapping) CloseHandle(_mapping);
}

void FrameReader::Open() {
    EnsurePlaceholder();
    if (_view) return;
    // Acceso para todos (la app corre como el usuario; este codigo, como LocalService).
    SECURITY_ATTRIBUTES sa{sizeof(sa), nullptr, FALSE};
    PSECURITY_DESCRIPTOR sd = nullptr;
    if (ConvertStringSecurityDescriptorToSecurityDescriptorW(L"D:(A;;GA;;;WD)(A;;GA;;;SY)(A;;GA;;;LS)(A;;GA;;;BA)S:(ML;;NW;;;LW)",
                                                             SDDL_REVISION_1, &sd, nullptr))
        sa.lpSecurityDescriptor = sd;
    _mapping = CreateFileMappingW(INVALID_HANDLE_VALUE, sd ? &sa : nullptr, PAGE_READWRITE, 0, kSharedFrameSize, kSharedFrameName);
    if (sd) LocalFree(sd);
    if (!_mapping) return;
    _view = static_cast<BYTE*>(MapViewOfFile(_mapping, FILE_MAP_ALL_ACCESS, 0, 0, kSharedFrameSize));
    if (!_view) { CloseHandle(_mapping); _mapping = nullptr; return; }
    auto* h = reinterpret_cast<SharedFrameHeader*>(_view);
    if (h->magic != kFrameMagic) {
        h->width = kFrameWidth;
        h->height = kFrameHeight;
        h->sequence = 0;
        h->writtenTick = 0;
        MemoryBarrier();
        h->magic = kFrameMagic;
    }
}

void FrameReader::EnsurePlaceholder() {
    if (!_placeholder.empty()) return;
    _placeholder.resize(kNv12Size);
    FillPlaceholderNv12(_placeholder.data(), kFrameWidth, _placeholder.data() + kFrameWidth * kFrameHeight, kFrameWidth);
    _frame = _placeholder;
}

// Copia el ultimo frame de la app si es reciente (< 1 s); si no, deja la imagen de "sin senal".
bool FrameReader::Snapshot() {
    EnsurePlaceholder();
    if (!_view) Open();
    if (!_view) { _frame = _placeholder; return false; }
    auto* h = reinterpret_cast<SharedFrameHeader*>(_view);
    if (h->magic != kFrameMagic || (int64_t)GetTickCount64() - h->writtenTick > 1000) { _frame = _placeholder; return false; }
    for (int attempt = 0; attempt < 3; attempt++) {
        long before = h->sequence;
        if (before & 1) { Sleep(1); continue; }
        MemoryBarrier();
        memcpy(_frame.data(), _view + sizeof(SharedFrameHeader), kNv12Size);
        MemoryBarrier();
        if (h->sequence == before) return true;
    }
    return true;  // frame posiblemente mezclado: mejor que congelar
}

void FrameReader::CopyNv12(BYTE* y, LONG yPitch, BYTE* uv, LONG uvPitch) {
    Snapshot();
    const BYTE* sy = _frame.data();
    const BYTE* suv = sy + kFrameWidth * kFrameHeight;
    for (UINT32 r = 0; r < kFrameHeight; r++) memcpy(y + (size_t)r * yPitch, sy + (size_t)r * kFrameWidth, kFrameWidth);
    for (UINT32 r = 0; r < kFrameHeight / 2; r++) memcpy(uv + (size_t)r * uvPitch, suv + (size_t)r * kFrameWidth, kFrameWidth);
}

void FrameReader::CopyBgra(BYTE* dst, LONG pitch) {
    Snapshot();
    const BYTE* Y = _frame.data();
    const BYTE* UV = Y + kFrameWidth * kFrameHeight;
    for (UINT32 r = 0; r < kFrameHeight; r++) {
        const BYTE* yrow = Y + (size_t)r * kFrameWidth;
        const BYTE* uvrow = UV + (size_t)(r / 2) * kFrameWidth;
        BYTE* out = dst + (size_t)r * pitch;
        for (UINT32 c = 0; c < kFrameWidth; c++) {
            int yv = yrow[c] - 16, u = uvrow[c & ~1u] - 128, v = uvrow[(c & ~1u) + 1] - 128;
            out[c * 4 + 0] = (BYTE)std::clamp((298 * yv + 541 * u + 128) >> 8, 0, 255);
            out[c * 4 + 1] = (BYTE)std::clamp((298 * yv - 55 * u - 136 * v + 128) >> 8, 0, 255);
            out[c * 4 + 2] = (BYTE)std::clamp((298 * yv + 459 * v + 128) >> 8, 0, 255);
            out[c * 4 + 3] = 255;
        }
    }
}
