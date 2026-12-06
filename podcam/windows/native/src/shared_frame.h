// Memoria compartida entre la app Podcam (escribe) y la camara virtual (lee).
// La crea la camara virtual (corre dentro del servicio Windows Camera Frame Server,
// que puede crear objetos "Global\"); la app la abre cuando existe.
#pragma once
#include <cstdint>

namespace podcam {

constexpr wchar_t kSharedFrameName[] = L"Global\\PodcamVirtualCameraFrame2";
// Tamano por defecto (vista previa, imagen de "sin senal", formato preferido de la camara).
constexpr uint32_t kFrameWidth = 1920;
constexpr uint32_t kFrameHeight = 1080;
constexpr uint32_t kFrameMagic = 0x50434D32;  // "PCM2"
constexpr uint32_t kNv12Size = kFrameWidth * kFrameHeight * 3 / 2;
// La app escribe el frame a la resolucion del celular, hasta 4K; la camara lo escala a lo que pida cada programa.
constexpr uint32_t kMaxFrameWidth = 3840;
constexpr uint32_t kMaxFrameHeight = 2160;
constexpr uint32_t kMaxNv12Size = kMaxFrameWidth * kMaxFrameHeight * 3 / 2;

struct SharedFrameHeader {
    uint32_t magic;
    uint32_t width;               // tamano del frame escrito (NV12 compacto: pitch = width)
    uint32_t height;
    volatile long sequence;       // impar = escribiendo (seqlock)
    volatile int64_t writtenTick; // GetTickCount64 de la ultima escritura
    uint32_t reserved[10];
};

constexpr uint32_t kSharedFrameSize = sizeof(SharedFrameHeader) + kMaxNv12Size;

// NV12 de "sin senal": gris oscuro con una barra roja.
inline void FillPlaceholderNv12(uint8_t* y, uint32_t yPitch, uint8_t* uv, uint32_t uvPitch) {
    for (uint32_t r = 0; r < kFrameHeight; r++) {
        bool bar = r > kFrameHeight / 2 - 6 && r < kFrameHeight / 2 + 6;
        uint8_t* row = y + r * yPitch;
        for (uint32_t c = 0; c < kFrameWidth; c++)
            row[c] = (bar && c > kFrameWidth / 3 && c < 2 * kFrameWidth / 3) ? 97 : 30;
    }
    for (uint32_t r = 0; r < kFrameHeight / 2; r++) {
        bool bar = r > kFrameHeight / 4 - 3 && r < kFrameHeight / 4 + 3;
        uint8_t* row = uv + r * uvPitch;
        for (uint32_t c = 0; c < kFrameWidth; c += 2) {
            bool red = bar && c > kFrameWidth / 3 && c < 2 * kFrameWidth / 3;
            row[c] = red ? 109 : 128;      // U
            row[c + 1] = red ? 212 : 128;  // V
        }
    }
}

}  // namespace podcam
