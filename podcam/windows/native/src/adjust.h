// Ajustes de imagen sobre un frame NV12 ya decodificado: exposicion, contraste, saturacion, temperatura,
// tinte, vineta y geometria (zoom centrado, espejo, giro en pasos de 90 grados con bandas negras).
// Todo con tablas precalculadas y vecino mas cercano. C++ puro (sin Windows) para poder probarlo aparte.
#pragma once
#include <algorithm>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <cstring>
#include <thread>
#include <vector>

namespace podcam {

// Misma disposicion que PcAdjust (native.h) y que la struct de C#.
struct Adjust {
    int32_t exp = 0, con = 0, sat = 0, temp = 0, tint = 0;  // -100..100
    int32_t vignette = 0;                                     // 0..100
    int32_t zoomPermille = 1000;                              // 1000..4000
    int32_t mirror = 0;                                       // 0/1
    int32_t rotate = 0;                                       // 0/90/180/270
};

inline Adjust SanitizeAdjust(Adjust a) {
    a.exp = std::clamp(a.exp, -100, 100);
    a.con = std::clamp(a.con, -100, 100);
    a.sat = std::clamp(a.sat, -100, 100);
    a.temp = std::clamp(a.temp, -100, 100);
    a.tint = std::clamp(a.tint, -100, 100);
    a.vignette = std::clamp(a.vignette, 0, 100);
    a.zoomPermille = std::clamp(a.zoomPermille, 1000, 4000);
    a.mirror = a.mirror != 0 ? 1 : 0;
    a.rotate = (((a.rotate % 360) + 360) % 360) / 90 * 90;
    return a;
}

// Espera un Adjust ya saneado.
inline bool AdjustIsNeutral(const Adjust& a) {
    return a.exp == 0 && a.con == 0 && a.sat == 0 && a.temp == 0 && a.tint == 0 && a.vignette == 0 &&
           a.zoomPermille == 1000 && a.mirror == 0 && a.rotate == 0;
}

inline bool AdjustEqual(const Adjust& a, const Adjust& b) {
    return a.exp == b.exp && a.con == b.con && a.sat == b.sat && a.temp == b.temp && a.tint == b.tint &&
           a.vignette == b.vignette && a.zoomPermille == b.zoomPermille && a.mirror == b.mirror && a.rotate == b.rotate;
}

class AdjustTables {
public:
    // Prepara las tablas para estos ajustes y este tamano (las reutiliza si no cambiaron).
    // Devuelve false si no hay nada que hacer (todo en neutro) o el tamano no sirve (impar o muy pequeno).
    bool Prepare(const Adjust& a, uint32_t w, uint32_t h) {
        if (AdjustIsNeutral(a) || w < 16 || h < 16 || (w & 1) != 0 || (h & 1) != 0) return false;
        if (ready_ && w == w_ && h == h_ && AdjustEqual(a, a_)) return true;
        a_ = a; w_ = w; h_ = h;
        BuildColor();
        BuildVignette();
        BuildGeometry();
        ready_ = true;
        return true;
    }

    // Origen (con su pitch) -> destino NV12 compacto (pitch = ancho). El destino no puede ser el origen.
    // Los frames grandes se reparten por franjas entre varios hilos.
    void Apply(const uint8_t* sy, size_t syPitch, const uint8_t* suv, size_t suvPitch, uint8_t* dy, uint8_t* duv) const {
        size_t threads = 1;
        if ((uint64_t)w_ * h_ >= 1280u * 720u) threads = std::clamp<size_t>(std::thread::hardware_concurrency(), 1, 4);
        if (threads <= 1) { ApplyRows(sy, syPitch, suv, suvPitch, dy, duv, 0, h_); return; }
        const size_t step = ((size_t)h_ / threads + 1) & ~(size_t)1;  // par: cada franja incluye sus filas de color
        std::vector<std::thread> pool;
        size_t y = 0;
        for (size_t i = 0; i + 1 < threads && y + step < h_; i++, y += step) {
            const size_t y0 = y, y1 = y + step;
            pool.emplace_back([this, sy, syPitch, suv, suvPitch, dy, duv, y0, y1] { ApplyRows(sy, syPitch, suv, suvPitch, dy, duv, y0, y1); });
        }
        ApplyRows(sy, syPitch, suv, suvPitch, dy, duv, y, h_);
        for (auto& t : pool) t.join();
    }

private:
    // Filas [y0, y1) de Y (y0 e y1 pares) y sus filas de color.
    void ApplyRows(const uint8_t* sy, size_t syPitch, const uint8_t* suv, size_t suvPitch, uint8_t* dy, uint8_t* duv,
                   size_t y0, size_t y1) const {
        const size_t w = w_;
        // ---- Y
        for (size_t y = y0; y < y1; y++) {
            uint8_t* d = dy + y * w;
            size_t a = 0, b = w;
            if (!geo_) {
                memcpy(d, sy + y * syPitch, w);
            } else {
                const int32_t my = ymap_[y];
                if (my < 0) { memset(d, 16, w); continue; }
                const int32_t* xm = xmap_.data();
                if (!swapped_) {
                    const uint8_t* s = sy + (size_t)my * syPitch;
                    for (size_t x = 0; x < w; x++) d[x] = s[xm[x]];
                } else {
                    a = x0_; b = x1_;
                    if (a > 0) memset(d, 16, a);
                    if (b < w) memset(d + b, 16, w - b);
                    const uint8_t* s = sy + (size_t)my;  // columna del origen
                    for (size_t x = a; x < b; x++) d[x] = s[(size_t)xm[x] * syPitch];
                }
            }
            if (colorY_) {
                for (size_t x = a; x < b; x++) d[x] = lutY_[d[x]];
            }
            if (vig_) {
                const uint16_t* xs = xsq_.data();
                const uint32_t yq = ysq_[y];
                // El factor cambia muy despacio: uno por tramo de 16 columnas (el bucle interior se vectoriza).
                for (size_t x = a; x < b;) {
                    const size_t e = std::min(b, (x | 15) + 1);
                    const int f = vigT_[xs[x] + yq];
                    for (; x < e; x++) d[x] = (uint8_t)(16 + ((((int)d[x] - 16) * f) >> 8));
                }
            }
        }
        // ---- UV (intercalado, mitad de resolucion)
        const size_t cw = w / 2;
        for (size_t y = y0 / 2; y < y1 / 2; y++) {
            uint8_t* d = duv + y * w;
            size_t a = 0, b = cw;
            if (!geo_) {
                memcpy(d, suv + y * suvPitch, w);
            } else {
                const int32_t my = cymap_[y];
                if (my < 0) { memset(d, 128, w); continue; }
                const int32_t* xm = cxmap_.data();
                if (!swapped_) {
                    const uint8_t* s = suv + (size_t)my * suvPitch;
                    for (size_t x = 0; x < cw; x++) {
                        const size_t sx = (size_t)xm[x] * 2;
                        d[2 * x] = s[sx];
                        d[2 * x + 1] = s[sx + 1];
                    }
                } else {
                    a = cx0_; b = cx1_;
                    if (a > 0) memset(d, 128, a * 2);
                    if (b < cw) memset(d + b * 2, 128, (cw - b) * 2);
                    const uint8_t* s = suv + (size_t)my * 2;  // columna (par U,V) del origen
                    for (size_t x = a; x < b; x++) {
                        const uint8_t* p = s + (size_t)xm[x] * suvPitch;
                        d[2 * x] = p[0];
                        d[2 * x + 1] = p[1];
                    }
                }
            }
            if (colorUV_) {
                for (size_t x = a; x < b; x++) {
                    d[2 * x] = lutU_[d[2 * x]];
                    d[2 * x + 1] = lutV_[d[2 * x + 1]];
                }
            }
            if (vig_) {
                const uint32_t yq = ysq_[y * 2];
                for (size_t x = a; x < b;) {
                    const size_t e = std::min(b, (x | 7) + 1);
                    const int f = vigT_[xsq_[x * 2] + yq];
                    for (size_t i = 2 * x; i < 2 * e; i++) d[i] = (uint8_t)(128 + ((((int)d[i] - 128) * f) >> 8));
                    x = e;
                }
            }
        }
    }

    static uint8_t Clamp8(double v, int lo, int hi) {
        long r = std::lround(v);
        if (r < lo) r = lo;
        if (r > hi) r = hi;
        return (uint8_t)r;
    }

    void BuildColor() {
        colorY_ = a_.exp != 0 || a_.con != 0;
        colorUV_ = a_.sat != 0 || a_.temp != 0 || a_.tint != 0;
        const double bright = 1.0 + a_.exp / 160.0;
        const double contrast = 1.0 + a_.con / 140.0;
        const double sat = 1.0 + a_.sat / 100.0;
        // Temperatura: positivo = naranja (menos azul, mas rojo). Tinte: positivo = magenta, negativo = verde.
        const double du = -a_.temp * 0.14 + a_.tint * 0.08;
        const double dv = a_.temp * 0.09 + a_.tint * 0.08;
        for (int v = 0; v < 256; v++) {
            // Rango limitado: negro 16, blanco 235; el contraste gira alrededor del gris medio.
            lutY_[v] = Clamp8(((v - 16) * bright - 109.5) * contrast + 109.5 + 16.0, 16, 235);
            lutU_[v] = Clamp8(128.0 + (v - 128) * sat + du, 16, 240);
            lutV_[v] = Clamp8(128.0 + (v - 128) * sat + dv, 16, 240);
        }
    }

    void BuildVignette() {
        vig_ = a_.vignette > 0;
        if (!vig_) return;
        const double strength = a_.vignette / 100.0 * 0.85;
        for (int i = 0; i <= 256; i++) {
            double t = (i / 256.0 - 0.2) / 0.8;  // 0 en el centro, 1 en las esquinas
            t = std::clamp(t, 0.0, 1.0);
            const double smooth = t * t * (3.0 - 2.0 * t);
            vigT_[i] = (uint16_t)std::lround((1.0 - strength * smooth) * 256.0);
        }
        xsq_.resize(w_);
        ysq_.resize(h_);
        for (uint32_t x = 0; x < w_; x++) {
            const double n = (x + 0.5) / w_ * 2.0 - 1.0;
            xsq_[x] = (uint16_t)std::lround(n * n * 128.0);
        }
        for (uint32_t y = 0; y < h_; y++) {
            const double n = (y + 0.5) / h_ * 2.0 - 1.0;
            ysq_[y] = (uint16_t)std::lround(n * n * 128.0);
        }
    }

    // Para cada posicion del destino, la posicion del origen (o -1 fuera de la zona con imagen).
    static void BuildAxis(std::vector<int32_t>& out, uint32_t dn, uint32_t start, uint32_t len, bool negate, double zoom, uint32_t sn) {
        out.assign(dn, -1);
        for (uint32_t d = start; d < start + len && d < dn; d++) {
            double t = (d - start + 0.5) / len - 0.5;
            if (negate) t = -t;
            t /= zoom;
            long s = (long)std::floor((t + 0.5) * sn);
            if (s < 0) s = 0;
            if (s > (long)sn - 1) s = (long)sn - 1;
            out[d] = (int32_t)s;
        }
    }

    void BuildGeometry() {
        geo_ = a_.zoomPermille > 1000 || a_.mirror != 0 || a_.rotate != 0;
        swapped_ = a_.rotate == 90 || a_.rotate == 270;
        x0_ = 0; x1_ = w_; cx0_ = 0; cx1_ = w_ / 2;
        if (!geo_) return;
        const double zoom = a_.zoomPermille / 1000.0;
        const bool mirror = a_.mirror != 0;
        const uint32_t cw = w_ / 2, ch = h_ / 2;
        if (!swapped_) {
            const bool r180 = a_.rotate == 180;
            BuildAxis(xmap_, w_, 0, w_, mirror != r180, zoom, w_);
            BuildAxis(ymap_, h_, 0, h_, r180, zoom, h_);
            BuildAxis(cxmap_, cw, 0, cw, mirror != r180, zoom, cw);
            BuildAxis(cymap_, ch, 0, ch, r180, zoom, ch);
            return;
        }
        // Giro de 90/270: la imagen girada (proporcion alto:ancho) se ajusta dentro del mismo tamano.
        // Se calcula en el plano de color (mitad) y se duplica para que Y y UV coincidan.
        uint32_t ccw, cch;
        if ((uint64_t)ch * ch <= (uint64_t)cw * cw) { cch = ch; ccw = (uint32_t)((uint64_t)ch * ch / cw); }
        else { ccw = cw; cch = (uint32_t)((uint64_t)cw * cw / ch); }
        ccw = std::max<uint32_t>(ccw, 1);
        cch = std::max<uint32_t>(cch, 1);
        const uint32_t csx = (cw - ccw) / 2, csy = (ch - cch) / 2;
        // Columna del destino -> fila del origen; fila del destino -> columna del origen.
        // 90 (horario): la esquina superior izquierda del origen queda arriba a la derecha.
        const bool negX = (a_.rotate == 90) != mirror;
        const bool negY = a_.rotate == 270;
        BuildAxis(xmap_, w_, csx * 2, ccw * 2, negX, zoom, h_);
        BuildAxis(ymap_, h_, csy * 2, cch * 2, negY, zoom, w_);
        BuildAxis(cxmap_, cw, csx, ccw, negX, zoom, ch);
        BuildAxis(cymap_, ch, csy, cch, negY, zoom, cw);
        x0_ = csx * 2; x1_ = (csx + ccw) * 2;
        cx0_ = csx; cx1_ = csx + ccw;
    }

    bool ready_ = false;
    Adjust a_{};
    uint32_t w_ = 0, h_ = 0;
    bool colorY_ = false, colorUV_ = false, vig_ = false, geo_ = false, swapped_ = false;
    uint8_t lutY_[256] = {}, lutU_[256] = {}, lutV_[256] = {};
    uint16_t vigT_[257] = {};
    std::vector<uint16_t> xsq_, ysq_;
    std::vector<int32_t> xmap_, ymap_, cxmap_, cymap_;
    size_t x0_ = 0, x1_ = 0, cx0_ = 0, cx1_ = 0;
};

}  // namespace podcam
