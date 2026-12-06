// API C de podcam_native.dll (la usa la app C# por P/Invoke).
#pragma once
#include <cstdint>

#define PC_API extern "C" __declspec(dllexport)

// Inicializa COM + Media Foundation en el hilo que llama. Devuelve HRESULT.
PC_API int32_t pc_init();

// ---- Video: H.264 (Annex B) -> NV12 1920x1080 + vista previa BGRA ----
PC_API void* pc_vdec_create(int32_t previewWidth, int32_t previewHeight);
PC_API void pc_vdec_destroy(void* dec);
// Decodifica un access unit. Devuelve cuantos frames nuevos hay (0 o mas) o un HRESULT negativo.
PC_API int32_t pc_vdec_decode(void* dec, const uint8_t* annexB, int32_t length, int64_t ptsUs);
// Copia el ultimo frame como BGRA (previewWidth x previewHeight). Devuelve 1 si habia frame nuevo.
PC_API int32_t pc_vdec_preview(void* dec, uint8_t* bgra, int32_t stride);
// Copia el ultimo frame como NV12 1920x1080 (para pruebas). Devuelve 1 si hay frame.
PC_API int32_t pc_vdec_nv12(void* dec, uint8_t* nv12);
// Tamano real del video recibido.
PC_API void pc_vdec_source_size(void* dec, int32_t* width, int32_t* height);
// Si se activa, cada frame decodificado se envia a la camara virtual.
PC_API void pc_vdec_set_vcam_output(void* dec, int32_t enabled);

// Ajustes de imagen (se aplican al frame decodificado: vista previa y camara virtual). Todo int32.
struct PcAdjust {
    int32_t exp, con, sat, temp, tint;  // -100..100, 0 = sin cambio
    int32_t vignette;                   // 0..100
    int32_t zoomPermille;               // 1000 = 1,0x (hasta 4000)
    int32_t mirror;                     // 0/1
    int32_t rotate;                     // 0/90/180/270 (dentro del mismo tamano, con bandas negras)
};
// Se puede llamar desde cualquier hilo; vale a partir del frame siguiente. Con todo en neutro no se procesa nada.
PC_API void pc_vdec_set_adjust(void* dec, const PcAdjust* adjust);

// ---- Audio: AAC crudo -> PCM float32 intercalado ----
PC_API void* pc_adec_create();
PC_API void pc_adec_destroy(void* dec);
// Devuelve el numero de muestras por canal escritas en `out` (o HRESULT negativo).
PC_API int32_t pc_adec_decode(void* dec, const uint8_t* aac, int32_t length, int32_t sampleRate, int32_t channels,
                              float* out, int32_t maxSamplesPerChannel);

// ---- Camara virtual (Windows 11) ----
// Crea la camara "Podcam" mientras la app esta abierta. Devuelve HRESULT.
PC_API int32_t pc_vcam_start(const wchar_t* clsid);
PC_API void pc_vcam_stop();
// 1 si la camara virtual de Windows 11 esta disponible en este sistema.
PC_API int32_t pc_vcam_supported();
// 1 si alguna app esta usando la camara (la memoria compartida existe).
PC_API int32_t pc_vcam_in_use();
// Envia un frame NV12 1920x1080 directamente (pruebas).
PC_API int32_t pc_vcam_push_nv12(const uint8_t* nv12);
// Envia un frame NV12 compacto de width x height (hasta 3840x2160).
PC_API int32_t pc_vcam_push_frame(const uint8_t* nv12, int32_t width, int32_t height);

// ---- Diagnostico ----
PC_API int32_t pc_test_list_cameras(wchar_t* buffer, int32_t chars);
PC_API int32_t pc_test_capture(const wchar_t* name, int32_t timeoutMs, int32_t* width, int32_t* height, int32_t* centerY);
// Igual, pidiendo a la camara un tamano concreto (0 = el preferido de la camara).
PC_API int32_t pc_test_capture_size(const wchar_t* name, int32_t timeoutMs, int32_t requestWidth, int32_t requestHeight,
                                    int32_t* width, int32_t* height, int32_t* centerY);
