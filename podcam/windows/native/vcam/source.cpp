#include "vcam.h"

#include <propvarutil.h>

using Microsoft::WRL::Make;

// ---------------------------------------------------------------- Activator

HRESULT Activator::RuntimeClassInitialize() { return MFCreateAttributes(&_a, 1); }

IFACEMETHODIMP Activator::ActivateObject(REFIID riid, void** ppv) {
    if (!ppv) return E_POINTER;
    *ppv = nullptr;
    if (!_source) {
        auto source = Make<MediaSource>();
        if (!source) return E_OUTOFMEMORY;
        HRESULT hr = source->Initialize(this);
        if (FAILED(hr)) return hr;
        _source = source;
    }
    return _source->QueryInterface(riid, ppv);
}

IFACEMETHODIMP Activator::ShutdownObject() {
    if (_source) { _source->Shutdown(); _source.Reset(); }
    return S_OK;
}

IFACEMETHODIMP Activator::DetachObject() {
    _source.Reset();
    return S_OK;
}

// ---------------------------------------------------------------- MediaSource

HRESULT MediaSource::Initialize(IMFAttributes* activatorAttributes) {
    HRESULT hr = MFCreateEventQueue(&_queue);
    if (FAILED(hr)) return hr;
    hr = MFCreateAttributes(&_attributes, 4);
    if (FAILED(hr)) return hr;
    if (activatorAttributes) activatorAttributes->CopyAllItems(_attributes.Get());

    auto stream = Make<MediaStream>();
    if (!stream) return E_OUTOFMEMORY;
    hr = stream->Initialize(this, 0);
    if (FAILED(hr)) return hr;
    _streams.push_back(stream);

    IMFStreamDescriptor* sds[] = {stream->Descriptor()};
    hr = MFCreatePresentationDescriptor(1, sds, &_descriptor);
    if (FAILED(hr)) return hr;
    return _descriptor->SelectStream(0);
}

IFACEMETHODIMP MediaSource::BeginGetEvent(IMFAsyncCallback* callback, IUnknown* state) {
    std::lock_guard g(_lock);
    if (_shutdown) return MF_E_SHUTDOWN;
    return _queue->BeginGetEvent(callback, state);
}

IFACEMETHODIMP MediaSource::EndGetEvent(IMFAsyncResult* result, IMFMediaEvent** event) {
    std::lock_guard g(_lock);
    if (_shutdown) return MF_E_SHUTDOWN;
    return _queue->EndGetEvent(result, event);
}

IFACEMETHODIMP MediaSource::GetEvent(DWORD flags, IMFMediaEvent** event) {
    ComPtr<IMFMediaEventQueue> q;
    {
        std::lock_guard g(_lock);
        if (_shutdown) return MF_E_SHUTDOWN;
        q = _queue;
    }
    return q->GetEvent(flags, event);  // puede bloquear: fuera del lock
}

IFACEMETHODIMP MediaSource::QueueEvent(MediaEventType type, REFGUID ext, HRESULT status, const PROPVARIANT* value) {
    std::lock_guard g(_lock);
    if (_shutdown) return MF_E_SHUTDOWN;
    return _queue->QueueEventParamVar(type, ext, status, value);
}

IFACEMETHODIMP MediaSource::CreatePresentationDescriptor(IMFPresentationDescriptor** pd) {
    if (!pd) return E_POINTER;
    std::lock_guard g(_lock);
    if (_shutdown) return MF_E_SHUTDOWN;
    return _descriptor->Clone(pd);
}

IFACEMETHODIMP MediaSource::GetCharacteristics(DWORD* characteristics) {
    if (!characteristics) return E_POINTER;
    std::lock_guard g(_lock);
    if (_shutdown) return MF_E_SHUTDOWN;
    *characteristics = MFMEDIASOURCE_IS_LIVE;
    return S_OK;
}

IFACEMETHODIMP MediaSource::Pause() { return MF_E_INVALID_STATE_TRANSITION; }

IFACEMETHODIMP MediaSource::Shutdown() {
    std::lock_guard g(_lock);
    if (_shutdown) return S_OK;
    _shutdown = true;
    for (auto& s : _streams) s->Shutdown();
    _queue->Shutdown();
    _streams.clear();
    return S_OK;
}

IFACEMETHODIMP MediaSource::Start(IMFPresentationDescriptor* pd, const GUID* timeFormat, const PROPVARIANT* start) {
    if (!pd) return E_INVALIDARG;
    if (timeFormat && *timeFormat != GUID_NULL) return MF_E_UNSUPPORTED_TIME_FORMAT;
    std::lock_guard g(_lock);
    if (_shutdown) return MF_E_SHUTDOWN;

    PROPVARIANT time;
    InitPropVariantFromInt64(MFGetSystemTime(), &time);
    DWORD count = 0;
    HRESULT hr = pd->GetStreamDescriptorCount(&count);
    if (FAILED(hr)) return hr;
    for (DWORD i = 0; i < count; i++) {
        BOOL selected = FALSE;
        ComPtr<IMFStreamDescriptor> sd;
        hr = pd->GetStreamDescriptorByIndex(i, &selected, &sd);
        if (FAILED(hr)) return hr;
        DWORD id = 0;
        sd->GetStreamIdentifier(&id);
        if (id >= _streams.size()) return MF_E_INVALIDSTREAMNUMBER;
        auto& stream = _streams[id];
        if (!selected) { if (stream->IsActive()) stream->Stop(); continue; }
        ComPtr<IMFMediaTypeHandler> handler;
        ComPtr<IMFMediaType> type;
        hr = sd->GetMediaTypeHandler(&handler);
        if (SUCCEEDED(hr)) hr = handler->GetCurrentMediaType(&type);
        if (FAILED(hr)) return hr;
        bool wasActive = stream->IsActive();
        hr = stream->Start(type.Get());
        if (FAILED(hr)) return hr;
        ComPtr<IUnknown> unk;
        stream.As(&unk);
        _queue->QueueEventParamUnk(wasActive ? MEUpdatedStream : MENewStream, GUID_NULL, S_OK, unk.Get());
        stream->QueueEvent(MEStreamStarted, GUID_NULL, S_OK, &time);
    }
    hr = _queue->QueueEventParamVar(MESourceStarted, GUID_NULL, S_OK, &time);
    PropVariantClear(&time);
    return hr;
}

IFACEMETHODIMP MediaSource::Stop() {
    std::lock_guard g(_lock);
    if (_shutdown) return MF_E_SHUTDOWN;
    for (auto& s : _streams) if (s->IsActive()) s->Stop();
    return _queue->QueueEventParamVar(MESourceStopped, GUID_NULL, S_OK, nullptr);
}

IFACEMETHODIMP MediaSource::GetSourceAttributes(IMFAttributes** attributes) {
    if (!attributes) return E_POINTER;
    std::lock_guard g(_lock);
    if (_shutdown) return MF_E_SHUTDOWN;
    return _attributes.CopyTo(attributes);
}

IFACEMETHODIMP MediaSource::GetStreamAttributes(DWORD id, IMFAttributes** attributes) {
    if (!attributes) return E_POINTER;
    std::lock_guard g(_lock);
    if (_shutdown) return MF_E_SHUTDOWN;
    if (id >= _streams.size()) return MF_E_INVALIDSTREAMNUMBER;
    *attributes = _streams[id]->Attributes();
    (*attributes)->AddRef();
    return S_OK;
}

IFACEMETHODIMP MediaSource::SetD3DManager(IUnknown*) { return S_OK; }  // usamos memoria de sistema

IFACEMETHODIMP MediaSource::GetService(REFGUID, REFIID, LPVOID* object) {
    if (object) *object = nullptr;
    return MF_E_UNSUPPORTED_SERVICE;
}

IFACEMETHODIMP MediaSource::KsProperty(PKSPROPERTY, ULONG, LPVOID, ULONG, ULONG* returned) {
    if (returned) *returned = 0;
    return HRESULT_FROM_WIN32(ERROR_SET_NOT_FOUND);
}

IFACEMETHODIMP MediaSource::KsMethod(PKSMETHOD, ULONG, LPVOID, ULONG, ULONG* returned) {
    if (returned) *returned = 0;
    return HRESULT_FROM_WIN32(ERROR_SET_NOT_FOUND);
}

IFACEMETHODIMP MediaSource::KsEvent(PKSEVENT, ULONG, LPVOID, ULONG, ULONG* returned) {
    if (returned) *returned = 0;
    return HRESULT_FROM_WIN32(ERROR_SET_NOT_FOUND);
}

IFACEMETHODIMP MediaSource::SetDefaultAllocator(DWORD streamId, IUnknown* allocator) {
    std::lock_guard g(_lock);
    if (_shutdown) return MF_E_SHUTDOWN;
    if (streamId >= _streams.size()) return MF_E_INVALIDSTREAMNUMBER;
    return _streams[streamId]->SetAllocator(allocator);
}

IFACEMETHODIMP MediaSource::GetAllocatorUsage(DWORD streamId, DWORD* inputStreamId, MFSampleAllocatorUsage* usage) {
    if (!inputStreamId || !usage) return E_POINTER;
    std::lock_guard g(_lock);
    if (streamId >= _streams.size()) return MF_E_INVALIDSTREAMNUMBER;
    *inputStreamId = streamId;
    *usage = MFSampleAllocatorUsage_UsesProvidedAllocator;
    return S_OK;
}
