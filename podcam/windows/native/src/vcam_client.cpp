// Lado de la app: crea la camara virtual "Podcam" (Windows 11, MFCreateVirtualCamera)
// y le entrega frames NV12 por memoria compartida.
#include <windows.h>
#include <mfapi.h>
#include <mfvirtualcamera.h>
#include <wrl/client.h>

#include <cstring>
#include <mutex>

#include "native.h"
#include "shared_frame.h"

using Microsoft::WRL::ComPtr;
using namespace podcam;

namespace {

using CreateVirtualCameraFn = HRESULT(WINAPI*)(__MFVirtualCameraType, __MFVirtualCameraLifetime, __MFVirtualCameraAccess,
                                               LPCWSTR, LPCWSTR, const GUID*, ULONG, IMFVirtualCamera**);

std::mutex g_lock;
ComPtr<IMFVirtualCamera> g_camera;
HANDLE g_mapping = nullptr;
uint8_t* g_view = nullptr;
ULONGLONG g_lastOpenAttempt = 0;

CreateVirtualCameraFn LoadCreate() {
    static CreateVirtualCameraFn fn = [] {
        HMODULE m = LoadLibraryExW(L"mfsensorgroup.dll", nullptr, LOAD_LIBRARY_SEARCH_SYSTEM32);
        return m ? reinterpret_cast<CreateVirtualCameraFn>(GetProcAddress(m, "MFCreateVirtualCamera")) : nullptr;
    }();
    return fn;
}

// La memoria compartida la crea la camara virtual cuando una app abre la camara.
bool OpenSharedLocked() {
    if (g_view) return true;
    ULONGLONG now = GetTickCount64();
    if (now - g_lastOpenAttempt < 500) return false;
    g_lastOpenAttempt = now;
    g_mapping = OpenFileMappingW(FILE_MAP_READ | FILE_MAP_WRITE, FALSE, kSharedFrameName);
    if (!g_mapping) return false;
    g_view = static_cast<uint8_t*>(MapViewOfFile(g_mapping, FILE_MAP_READ | FILE_MAP_WRITE, 0, 0, kSharedFrameSize));
    if (!g_view) { CloseHandle(g_mapping); g_mapping = nullptr; return false; }
    return true;
}

void CloseSharedLocked() {
    if (g_view) UnmapViewOfFile(g_view);
    if (g_mapping) CloseHandle(g_mapping);
    g_view = nullptr;
    g_mapping = nullptr;
}

}  // namespace

int32_t VcamWriteNv12(const uint8_t* y, uint32_t yPitch, const uint8_t* uv, uint32_t uvPitch) {
    std::lock_guard<std::mutex> g(g_lock);
    if (!OpenSharedLocked()) return 0;
    auto* h = reinterpret_cast<SharedFrameHeader*>(g_view);
    if (h->magic != kFrameMagic) return 0;
    uint8_t* dy = g_view + sizeof(SharedFrameHeader);
    uint8_t* duv = dy + kFrameWidth * kFrameHeight;
    InterlockedIncrement(&h->sequence);  // impar: escribiendo
    for (uint32_t r = 0; r < kFrameHeight; r++) memcpy(dy + r * kFrameWidth, y + (size_t)r * yPitch, kFrameWidth);
    for (uint32_t r = 0; r < kFrameHeight / 2; r++) memcpy(duv + r * kFrameWidth, uv + (size_t)r * uvPitch, kFrameWidth);
    h->writtenTick = (int64_t)GetTickCount64();
    InterlockedIncrement(&h->sequence);  // par: listo
    return 1;
}

PC_API int32_t pc_vcam_supported() { return LoadCreate() != nullptr ? 1 : 0; }

PC_API int32_t pc_vcam_start(const wchar_t* clsid) {
    std::lock_guard<std::mutex> g(g_lock);
    if (g_camera) return S_OK;
    auto create = LoadCreate();
    if (!create) return HRESULT_FROM_WIN32(ERROR_NOT_SUPPORTED);
    ComPtr<IMFVirtualCamera> cam;
    HRESULT hr = create(MFVirtualCameraType_SoftwareCameraSource, MFVirtualCameraLifetime_Session,
                        MFVirtualCameraAccess_CurrentUser, L"Podcam", clsid, nullptr, 0, &cam);
    if (FAILED(hr)) return hr;
    hr = cam->Start(nullptr);
    if (FAILED(hr)) { cam->Shutdown(); return hr; }
    g_camera = cam;
    return S_OK;
}

PC_API void pc_vcam_stop() {
    std::lock_guard<std::mutex> g(g_lock);
    CloseSharedLocked();
    if (g_camera) {
        g_camera->Remove();
        g_camera->Shutdown();
        g_camera.Reset();
    }
}

PC_API int32_t pc_vcam_in_use() {
    std::lock_guard<std::mutex> g(g_lock);
    return OpenSharedLocked() ? 1 : 0;
}

PC_API int32_t pc_vcam_push_nv12(const uint8_t* nv12) {
    return VcamWriteNv12(nv12, kFrameWidth, nv12 + kFrameWidth * kFrameHeight, kFrameWidth);
}

PC_API int32_t pc_init() {
    HRESULT hr = CoInitializeEx(nullptr, COINIT_MULTITHREADED);
    if (FAILED(hr) && hr != RPC_E_CHANGED_MODE) return hr;
    return MFStartup(MF_VERSION, MFSTARTUP_FULL);
}
