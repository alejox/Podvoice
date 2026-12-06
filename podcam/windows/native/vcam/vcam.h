// Camara virtual "Podcam" para Windows 11: fuente de Media Foundation que carga el
// servicio Windows Camera Frame Server cuando una app abre la camara.
#pragma once
#include <windows.h>
#include <mfapi.h>
#include <mferror.h>
#include <mfidl.h>
#include <ks.h>
#include <ksproxy.h>
#include <ksmedia.h>
#include <wrl/client.h>
#include <wrl/implements.h>

#include <atomic>
#include <mutex>
#include <string>
#include <vector>

#include "../src/shared_frame.h"

// {7E1E4A6B-2B0C-4E43-9D61-3F5C2A9C4D10}
inline constexpr CLSID CLSID_PodcamVirtualCamera = {0x7e1e4a6b, 0x2b0c, 0x4e43, {0x9d, 0x61, 0x3f, 0x5c, 0x2a, 0x9c, 0x4d, 0x10}};
inline constexpr wchar_t kClsidString[] = L"{7E1E4A6B-2B0C-4E43-9D61-3F5C2A9C4D10}";

using Microsoft::WRL::ChainInterfaces;
using Microsoft::WRL::ClassicCom;
using Microsoft::WRL::ComPtr;
using Microsoft::WRL::RuntimeClass;
using Microsoft::WRL::RuntimeClassFlags;

class MediaSource;

/// Lee los frames que escribe la app (memoria compartida con seqlock).
class FrameReader {
public:
    ~FrameReader();
    void Open();
    // Copia el frame actual (o la imagen de "sin senal") en un buffer NV12 de w x h, escalando si hace falta.
    void CopyNv12(BYTE* y, LONG yPitch, BYTE* uv, LONG uvPitch, UINT32 w, UINT32 h);
    // Igual, pero convertido a BGRA (formato RGB32 de Media Foundation).
    void CopyBgra(BYTE* dst, LONG pitch, UINT32 w, UINT32 h);

private:
    void EnsurePlaceholder();
    bool Snapshot();
    HANDLE _mapping = nullptr;
    BYTE* _view = nullptr;
    void UsePlaceholder();
    std::vector<BYTE> _frame;        // NV12 actual, compacto, de _fw x _fh
    std::vector<BYTE> _placeholder;  // NV12 1920x1080 de "sin senal"
    std::vector<UINT32> _xs;         // tabla de columnas para escalar
    UINT32 _fw = 0, _fh = 0;
};

class MediaStream : public RuntimeClass<RuntimeClassFlags<ClassicCom>,
                                        ChainInterfaces<IMFMediaStream2, IMFMediaStream, IMFMediaEventGenerator>, IKsControl> {
public:
    HRESULT Initialize(MediaSource* source, DWORD index);
    HRESULT Start(IMFMediaType* type);
    HRESULT Stop();
    void Shutdown();
    bool IsActive() const { return _state == MF_STREAM_STATE_RUNNING; }
    HRESULT SetAllocator(IUnknown* allocator);
    IMFStreamDescriptor* Descriptor() { return _descriptor.Get(); }
    IMFAttributes* Attributes() { return _attributes.Get(); }

    // IMFMediaEventGenerator
    IFACEMETHODIMP BeginGetEvent(IMFAsyncCallback* callback, IUnknown* state) override;
    IFACEMETHODIMP EndGetEvent(IMFAsyncResult* result, IMFMediaEvent** event) override;
    IFACEMETHODIMP GetEvent(DWORD flags, IMFMediaEvent** event) override;
    IFACEMETHODIMP QueueEvent(MediaEventType type, REFGUID ext, HRESULT status, const PROPVARIANT* value) override;
    // IMFMediaStream
    IFACEMETHODIMP GetMediaSource(IMFMediaSource** source) override;
    IFACEMETHODIMP GetStreamDescriptor(IMFStreamDescriptor** descriptor) override;
    IFACEMETHODIMP RequestSample(IUnknown* token) override;
    // IMFMediaStream2
    IFACEMETHODIMP SetStreamState(MF_STREAM_STATE state) override;
    IFACEMETHODIMP GetStreamState(MF_STREAM_STATE* state) override;
    // IKsControl
    IFACEMETHODIMP KsProperty(PKSPROPERTY, ULONG, LPVOID, ULONG, ULONG*) override;
    IFACEMETHODIMP KsMethod(PKSMETHOD, ULONG, LPVOID, ULONG, ULONG*) override;
    IFACEMETHODIMP KsEvent(PKSEVENT, ULONG, LPVOID, ULONG, ULONG*) override;

private:
    std::recursive_mutex _lock;
    MediaSource* _source = nullptr;  // referencia debil: la fuente nos posee
    ComPtr<IMFMediaEventQueue> _queue;
    ComPtr<IMFStreamDescriptor> _descriptor;
    ComPtr<IMFAttributes> _attributes;
    ComPtr<IMFVideoSampleAllocatorEx> _allocator;
    MF_STREAM_STATE _state = MF_STREAM_STATE_STOPPED;
    GUID _subtype = MFVideoFormat_NV12;
    UINT32 _width = podcam::kFrameWidth, _height = podcam::kFrameHeight;  // formato elegido por el programa
    FrameReader _reader;
    std::atomic<LONGLONG> _nextDue{0};
    bool _shutdown = false;
};

class MediaSource : public RuntimeClass<RuntimeClassFlags<ClassicCom>,
                                        ChainInterfaces<IMFMediaSourceEx, IMFMediaSource, IMFMediaEventGenerator>,
                                        IMFGetService, IKsControl, IMFSampleAllocatorControl> {
public:
    HRESULT Initialize(IMFAttributes* activatorAttributes);

    // IMFMediaEventGenerator
    IFACEMETHODIMP BeginGetEvent(IMFAsyncCallback* callback, IUnknown* state) override;
    IFACEMETHODIMP EndGetEvent(IMFAsyncResult* result, IMFMediaEvent** event) override;
    IFACEMETHODIMP GetEvent(DWORD flags, IMFMediaEvent** event) override;
    IFACEMETHODIMP QueueEvent(MediaEventType type, REFGUID ext, HRESULT status, const PROPVARIANT* value) override;
    // IMFMediaSource
    IFACEMETHODIMP CreatePresentationDescriptor(IMFPresentationDescriptor** pd) override;
    IFACEMETHODIMP GetCharacteristics(DWORD* characteristics) override;
    IFACEMETHODIMP Pause() override;
    IFACEMETHODIMP Shutdown() override;
    IFACEMETHODIMP Start(IMFPresentationDescriptor* pd, const GUID* timeFormat, const PROPVARIANT* start) override;
    IFACEMETHODIMP Stop() override;
    // IMFMediaSourceEx
    IFACEMETHODIMP GetSourceAttributes(IMFAttributes** attributes) override;
    IFACEMETHODIMP GetStreamAttributes(DWORD id, IMFAttributes** attributes) override;
    IFACEMETHODIMP SetD3DManager(IUnknown* manager) override;
    // IMFGetService
    IFACEMETHODIMP GetService(REFGUID service, REFIID riid, LPVOID* object) override;
    // IKsControl
    IFACEMETHODIMP KsProperty(PKSPROPERTY, ULONG, LPVOID, ULONG, ULONG*) override;
    IFACEMETHODIMP KsMethod(PKSMETHOD, ULONG, LPVOID, ULONG, ULONG*) override;
    IFACEMETHODIMP KsEvent(PKSEVENT, ULONG, LPVOID, ULONG, ULONG*) override;
    // IMFSampleAllocatorControl
    IFACEMETHODIMP SetDefaultAllocator(DWORD streamId, IUnknown* allocator) override;
    IFACEMETHODIMP GetAllocatorUsage(DWORD streamId, DWORD* inputStreamId, MFSampleAllocatorUsage* usage) override;

private:
    std::recursive_mutex _lock;
    ComPtr<IMFMediaEventQueue> _queue;
    ComPtr<IMFAttributes> _attributes;
    ComPtr<IMFPresentationDescriptor> _descriptor;
    std::vector<ComPtr<MediaStream>> _streams;
    bool _shutdown = false;
};

/// Lo que registra la DLL como CLSID: Frame Server lo activa para crear la fuente.
class Activator : public RuntimeClass<RuntimeClassFlags<ClassicCom>, ChainInterfaces<IMFActivate, IMFAttributes>> {
public:
    HRESULT RuntimeClassInitialize();

    // IMFActivate
    IFACEMETHODIMP ActivateObject(REFIID riid, void** ppv) override;
    IFACEMETHODIMP ShutdownObject() override;
    IFACEMETHODIMP DetachObject() override;

    // IMFAttributes (delegado)
    IFACEMETHODIMP GetItem(REFGUID k, PROPVARIANT* v) override { return _a->GetItem(k, v); }
    IFACEMETHODIMP GetItemType(REFGUID k, MF_ATTRIBUTE_TYPE* t) override { return _a->GetItemType(k, t); }
    IFACEMETHODIMP CompareItem(REFGUID k, REFPROPVARIANT v, BOOL* r) override { return _a->CompareItem(k, v, r); }
    IFACEMETHODIMP Compare(IMFAttributes* o, MF_ATTRIBUTES_MATCH_TYPE m, BOOL* r) override { return _a->Compare(o, m, r); }
    IFACEMETHODIMP GetUINT32(REFGUID k, UINT32* v) override { return _a->GetUINT32(k, v); }
    IFACEMETHODIMP GetUINT64(REFGUID k, UINT64* v) override { return _a->GetUINT64(k, v); }
    IFACEMETHODIMP GetDouble(REFGUID k, double* v) override { return _a->GetDouble(k, v); }
    IFACEMETHODIMP GetGUID(REFGUID k, GUID* v) override { return _a->GetGUID(k, v); }
    IFACEMETHODIMP GetStringLength(REFGUID k, UINT32* l) override { return _a->GetStringLength(k, l); }
    IFACEMETHODIMP GetString(REFGUID k, LPWSTR v, UINT32 s, UINT32* l) override { return _a->GetString(k, v, s, l); }
    IFACEMETHODIMP GetAllocatedString(REFGUID k, LPWSTR* v, UINT32* l) override { return _a->GetAllocatedString(k, v, l); }
    IFACEMETHODIMP GetBlobSize(REFGUID k, UINT32* s) override { return _a->GetBlobSize(k, s); }
    IFACEMETHODIMP GetBlob(REFGUID k, UINT8* b, UINT32 s, UINT32* l) override { return _a->GetBlob(k, b, s, l); }
    IFACEMETHODIMP GetAllocatedBlob(REFGUID k, UINT8** b, UINT32* s) override { return _a->GetAllocatedBlob(k, b, s); }
    IFACEMETHODIMP GetUnknown(REFGUID k, REFIID r, LPVOID* p) override { return _a->GetUnknown(k, r, p); }
    IFACEMETHODIMP SetItem(REFGUID k, REFPROPVARIANT v) override { return _a->SetItem(k, v); }
    IFACEMETHODIMP DeleteItem(REFGUID k) override { return _a->DeleteItem(k); }
    IFACEMETHODIMP DeleteAllItems() override { return _a->DeleteAllItems(); }
    IFACEMETHODIMP SetUINT32(REFGUID k, UINT32 v) override { return _a->SetUINT32(k, v); }
    IFACEMETHODIMP SetUINT64(REFGUID k, UINT64 v) override { return _a->SetUINT64(k, v); }
    IFACEMETHODIMP SetDouble(REFGUID k, double v) override { return _a->SetDouble(k, v); }
    IFACEMETHODIMP SetGUID(REFGUID k, REFGUID v) override { return _a->SetGUID(k, v); }
    IFACEMETHODIMP SetString(REFGUID k, LPCWSTR v) override { return _a->SetString(k, v); }
    IFACEMETHODIMP SetBlob(REFGUID k, const UINT8* b, UINT32 s) override { return _a->SetBlob(k, b, s); }
    IFACEMETHODIMP SetUnknown(REFGUID k, IUnknown* u) override { return _a->SetUnknown(k, u); }
    IFACEMETHODIMP LockStore() override { return _a->LockStore(); }
    IFACEMETHODIMP UnlockStore() override { return _a->UnlockStore(); }
    IFACEMETHODIMP GetCount(UINT32* c) override { return _a->GetCount(c); }
    IFACEMETHODIMP GetItemByIndex(UINT32 i, GUID* k, PROPVARIANT* v) override { return _a->GetItemByIndex(i, k, v); }
    IFACEMETHODIMP CopyAllItems(IMFAttributes* d) override { return _a->CopyAllItems(d); }

private:
    ComPtr<IMFAttributes> _a;
    ComPtr<MediaSource> _source;
};
