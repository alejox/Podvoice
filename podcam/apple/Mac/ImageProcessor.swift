import CoreGraphics
import CoreImage
import CoreVideo
import Foundation
import ImageIO
import Metal
import Vision

/// Aplica los ajustes de imagen a un frame BGRA con Core Image (GPU) y devuelve otro del mismo tamano.
/// No es seguro entre hilos: se usa siempre desde la cola de `FramePipeline`.
final class ImageProcessor {
    private let context: CIContext
    private var pool: CVPixelBufferPool?
    private var poolWidth = 0, poolHeight = 0

    private let segmentation = VNGeneratePersonSegmentationRequest()
    private let faceRequest = VNDetectFaceRectanglesRequest()
    private var frameIndex = 0
    /// Cara mas grande vista hace poco, normalizada (0...1) con origen abajo a la izquierda.
    private var face: CGRect?
    private var framesWithoutFace = 0

    /// Recorte del seguimiento: centro y fraccion del frame (1 = frame completo), suavizado en el tiempo.
    private struct Framing {
        var cx: CGFloat = 0.5, cy: CGFloat = 0.5, size: CGFloat = 1
    }
    private var framing = Framing()
    private var framingGoal = Framing()

    init() {
        let options: [CIContextOption: Any] = [.cacheIntermediates: false]
        if let device = MTLCreateSystemDefaultDevice() {
            context = CIContext(mtlDevice: device, options: options)
        } else {
            context = CIContext(options: options)
        }
        segmentation.qualityLevel = .balanced
        segmentation.outputPixelFormat = kCVPixelFormatType_OneComponent8
    }

    /// Olvida lo aprendido del flujo anterior (cara, recorte).
    func reset() {
        face = nil; framesWithoutFace = 0; frameIndex = 0
        framing = Framing(); framingGoal = Framing()
    }

    /// Devuelve nil si no se pudo procesar (el llamador usa entonces el frame original).
    func process(_ pixelBuffer: CVPixelBuffer, settings s: ImageSettings, background: CIImage?) -> CVPixelBuffer? {
        let w = CVPixelBufferGetWidth(pixelBuffer), h = CVPixelBufferGetHeight(pixelBuffer)
        guard w > 0, h > 0, let output = makeBuffer(width: w, height: h) else { return nil }
        let extent = CGRect(x: 0, y: 0, width: w, height: h)
        let source = CIImage(cvPixelBuffer: pixelBuffer)
        var image = source
        frameIndex += 1

        // Vision trabaja sobre el frame original: mascara de la persona y posicion de la cara.
        let wantsMask = s.background == .blur || s.background == .color || (s.background == .image && background != nil)
        let wantsFace = s.follow || s.skin > 0
        if !wantsFace { face = nil; framesWithoutFace = 0 }
        let detectFace = wantsFace && (face == nil || frameIndex % 3 == 0)
        var mask: CIImage?
        var requests = [VNRequest]()
        if wantsMask { requests.append(segmentation) }
        if detectFace { requests.append(faceRequest) }
        if !requests.isEmpty {
            let handler = VNImageRequestHandler(cvPixelBuffer: pixelBuffer, options: [:])
            var ok = true
            do { try handler.perform(requests) } catch { ok = false }
            if ok, wantsMask, let m = segmentation.results?.first?.pixelBuffer {
                let mw = CVPixelBufferGetWidth(m), mh = CVPixelBufferGetHeight(m)
                if mw > 0, mh > 0 {
                    mask = CIImage(cvPixelBuffer: m)
                        .transformed(by: CGAffineTransform(scaleX: CGFloat(w) / CGFloat(mw), y: CGFloat(h) / CGFloat(mh)))
                }
            }
            if ok, detectFace { updateFace(faceRequest.results ?? []) }
        }

        if s.skin > 0, let f = face {
            image = smoothSkin(image, face: f, amount: CGFloat(s.skin) / 100, extent: extent)
        }
        if let mask {
            image = replaceBackground(image, mask: mask, settings: s, picture: background, extent: extent)
        }
        image = reframe(image, settings: s, extent: extent)
        if s.mirror {
            image = image.transformed(by: CGAffineTransform(scaleX: -1, y: 1)
                .concatenating(CGAffineTransform(translationX: extent.width, y: 0)))
        }
        if s.rotation != 0 { image = rotate(image, quarterTurns: s.rotation, extent: extent) }
        if s.hasColorChanges { image = adjustColor(image, settings: s) }
        if s.vignette > 0 {
            image = image.applyingFilter("CIVignette", parameters: [
                "inputIntensity": Double(s.vignette) / 100 * 1.6,
                "inputRadius": 1.6 as Double,
            ])
        }

        // Mismo espacio de color que la entrada, para que lo que no se toca quede identico.
        let colorSpace = source.colorSpace ?? CGColorSpaceCreateDeviceRGB()
        context.render(image.cropped(to: extent), to: output, bounds: extent, colorSpace: colorSpace)
        CVBufferPropagateAttachments(pixelBuffer, output)
        return output
    }

    // MARK: - Pasos

    private func updateFace(_ found: [VNFaceObservation]) {
        var best: CGRect?
        for obs in found {
            let box = obs.boundingBox
            if best == nil || box.width * box.height > best!.width * best!.height { best = box }
        }
        if let best {
            face = best
            framesWithoutFace = 0
        } else {
            framesWithoutFace += 1
            // Unas 15 detecciones seguidas sin cara (~1,5 s): se da por perdida.
            if framesWithoutFace > 15 { face = nil }
        }
    }

    /// Suavizado sencillo: mezcla la zona de la cara con una copia desenfocada, con borde difuminado.
    /// No detecta piel; solo actua alrededor de la cara mas grande.
    private func smoothSkin(_ image: CIImage, face f: CGRect, amount: CGFloat, extent: CGRect) -> CIImage {
        let box = CGRect(x: f.minX * extent.width, y: f.minY * extent.height,
                         width: f.width * extent.width, height: f.height * extent.height)
        let region = box.insetBy(dx: -box.width * 0.6, dy: -box.height * 0.6).intersection(extent).integral
        guard !region.isNull, region.width > 8, region.height > 8 else { return image }
        let side = max(box.width, box.height)
        let patch = image.cropped(to: region)
        let sigma = Double(max(1.5, side * 0.012))
        let soft = patch.clampedToExtent().applyingGaussianBlur(sigma: sigma).cropped(to: region)
        let level = 0.7 * amount
        let gradientFilter = CIFilter(name: "CIRadialGradient", parameters: [
            "inputCenter": CIVector(x: box.midX, y: box.midY),
            "inputRadius0": Double(side * 0.45),
            "inputRadius1": Double(side * 0.9),
            "inputColor0": CIColor(red: level, green: level, blue: level),
            "inputColor1": CIColor(red: 0, green: 0, blue: 0),
        ])
        guard let gradient = gradientFilter?.outputImage?.cropped(to: region) else { return image }
        let blended = soft.applyingFilter("CIBlendWithMask", parameters: [
            "inputBackgroundImage": patch,
            "inputMaskImage": gradient,
        ]).cropped(to: region)
        return blended.composited(over: image)
    }

    private func replaceBackground(_ image: CIImage, mask: CIImage, settings s: ImageSettings, picture: CIImage?,
                                   extent: CGRect) -> CIImage {
        let back: CIImage
        switch s.background {
        case .blur:
            // Se desenfoca a un cuarto de resolucion: mucho mas barato y el resultado es el mismo.
            let k: CGFloat = 0.25
            let sigma = (2 + Double(s.blur) / 100 * Double(extent.height) * 0.03) * Double(k)
            back = image.transformed(by: CGAffineTransform(scaleX: k, y: k))
                .clampedToExtent()
                .applyingGaussianBlur(sigma: sigma)
                .transformed(by: CGAffineTransform(scaleX: 1 / k, y: 1 / k))
                .cropped(to: extent)
        case .color:
            back = CIImage(color: CIColor(red: CGFloat(s.bgRed), green: CGFloat(s.bgGreen), blue: CGFloat(s.bgBlue)))
                .cropped(to: extent)
        case .image:
            guard let picture else { return image }
            back = Self.fill(picture, extent)
        case .off:
            return image
        }
        // La mascara de Vision es de un solo canal: Core Image la ve en el canal rojo.
        return image.applyingFilter("CIBlendWithRedMask", parameters: [
            "inputBackgroundImage": back,
            "inputMaskImage": mask,
        ]).cropped(to: extent)
    }

    /// Escala `picture` hasta cubrir `extent` (recortando lo que sobre), centrada.
    private static func fill(_ picture: CIImage, _ extent: CGRect) -> CIImage {
        let pe = picture.extent
        guard pe.width > 0, pe.height > 0, !pe.isInfinite else { return picture.cropped(to: extent) }
        let k = max(extent.width / pe.width, extent.height / pe.height)
        let t = CGAffineTransform(translationX: -pe.midX, y: -pe.midY)
            .concatenating(CGAffineTransform(scaleX: k, y: k))
            .concatenating(CGAffineTransform(translationX: extent.midX, y: extent.midY))
        return picture.transformed(by: t).cropped(to: extent)
    }

    /// Seguimiento automatico (recorte suavizado alrededor de la cara) y zoom digital.
    private func reframe(_ image: CIImage, settings s: ImageSettings, extent: CGRect) -> CIImage {
        if s.follow {
            var target = Framing()
            if let f = face {
                // Cabeza y hombros: la cara ocupa cerca de un tercio de la altura del recorte.
                target.size = min(1, max(0.34, f.height * 3))
                target.cx = f.midX
                target.cy = f.midY - f.height * 0.2
            }
            // Zona muerta: los movimientos pequenos no mueven el encuadre.
            if abs(target.cx - framingGoal.cx) > 0.03 || abs(target.cy - framingGoal.cy) > 0.03
                || abs(target.size - framingGoal.size) > 0.05 {
                framingGoal = target
            }
            let a: CGFloat = 0.08
            framing.cx += (framingGoal.cx - framing.cx) * a
            framing.cy += (framingGoal.cy - framing.cy) * a
            framing.size += (framingGoal.size - framing.size) * a
        } else {
            framing = Framing(); framingGoal = Framing()
        }

        let zoom = CGFloat(min(300, max(100, s.zoom))) / 100
        let size = min(1, max(0.2, framing.size / zoom))
        guard size < 0.999 else { return image }
        let cw = extent.width * size, ch = extent.height * size
        let x = min(extent.width - cw, max(0, framing.cx * extent.width - cw / 2))
        let y = min(extent.height - ch, max(0, framing.cy * extent.height - ch / 2))
        let rect = CGRect(x: x, y: y, width: cw, height: ch)
        let k = 1 / size
        return image.cropped(to: rect)
            .transformed(by: CGAffineTransform(translationX: -x, y: -y).concatenating(CGAffineTransform(scaleX: k, y: k)))
            .cropped(to: extent)
    }

    /// Gira en cuartos de vuelta (sentido horario) y ajusta dentro del mismo frame con bandas negras.
    private func rotate(_ image: CIImage, quarterTurns: Int, extent: CGRect) -> CIImage {
        let turns = ((quarterTurns % 4) + 4) % 4
        guard turns != 0 else { return image }
        // En Core Image (eje Y hacia arriba) un angulo negativo gira en sentido horario.
        var turned = image.cropped(to: extent).transformed(by: CGAffineTransform(rotationAngle: -CGFloat(turns) * .pi / 2))
        let te = turned.extent
        guard te.width > 0, te.height > 0, !te.isInfinite else { return image }
        let k = min(extent.width / te.width, extent.height / te.height)
        let t = CGAffineTransform(translationX: -te.midX, y: -te.midY)
            .concatenating(CGAffineTransform(scaleX: k, y: k))
            .concatenating(CGAffineTransform(translationX: extent.midX, y: extent.midY))
        turned = turned.transformed(by: t)
        let black = CIImage(color: CIColor(red: 0, green: 0, blue: 0)).cropped(to: extent)
        return turned.composited(over: black).cropped(to: extent)
    }

    private func adjustColor(_ input: CIImage, settings s: ImageSettings) -> CIImage {
        var image = input
        if s.exp != 0 {
            // Referencia: brillo x(1 + exp/160) sobre valores con gamma; en luz lineal equivale a elevarlo a 2,2.
            let factor = 1 + Double(s.exp) / 160
            image = image.applyingFilter("CIExposureAdjust", parameters: ["inputEV": 2.2 * log2(factor)])
        }
        if s.con != 0 || s.sat != 0 {
            image = image.applyingFilter("CIColorControls", parameters: [
                "inputContrast": 1 + Double(s.con) / 140,
                "inputSaturation": 1 + Double(s.sat) / 100,
                "inputBrightness": 0.0,
            ])
        }
        if s.temp != 0 || s.tint != 0 {
            // Temperatura: positivo = naranja, negativo = azul. Tinte: positivo = magenta, negativo = verde.
            let t = CGFloat(s.temp) / 100, m = CGFloat(s.tint) / 100
            let r: CGFloat = (1 + 0.16 * t) * (1 + 0.05 * m)
            let g: CGFloat = (1 + 0.02 * t) * (1 - 0.10 * m)
            let b: CGFloat = (1 - 0.18 * t) * (1 + 0.05 * m)
            image = image.applyingFilter("CIColorMatrix", parameters: [
                "inputRVector": CIVector(x: r, y: 0, z: 0, w: 0),
                "inputGVector": CIVector(x: 0, y: g, z: 0, w: 0),
                "inputBVector": CIVector(x: 0, y: 0, z: b, w: 0),
                "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 1),
            ])
        }
        return image
    }

    // MARK: - Buffers

    private func makeBuffer(width: Int, height: Int) -> CVPixelBuffer? {
        if pool == nil || poolWidth != width || poolHeight != height {
            let attrs: [CFString: Any] = [
                kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey: width,
                kCVPixelBufferHeightKey: height,
                kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
                kCVPixelBufferMetalCompatibilityKey: true,
            ]
            var created: CVPixelBufferPool?
            guard CVPixelBufferPoolCreate(kCFAllocatorDefault, nil, attrs as CFDictionary, &created) == kCVReturnSuccess,
                  let created else { return nil }
            pool = created; poolWidth = width; poolHeight = height
        }
        guard let pool else { return nil }
        var buffer: CVPixelBuffer?
        let status = CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &buffer)
        return status == kCVReturnSuccess ? buffer : nil
    }

    // MARK: - Imagen de fondo

    /// Carga una imagen de fondo ya reducida (como mucho 3840 px de lado) y con su orientacion aplicada.
    static func loadBackground(_ url: URL) -> CIImage? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 3840,
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, options as CFDictionary) else { return nil }
        return CIImage(cgImage: cg)
    }
}

/// Lleva los frames decodificados a la salida (vista previa + camara virtual) pasando por el procesado
/// cuando hay ajustes activos. Si el procesado no da abasto se queda solo con el frame mas reciente.
final class FramePipeline {
    /// Se llama con cada frame listo (desde el hilo del decodificador o desde la cola de efectos).
    var onOutput: ((CVPixelBuffer) -> Void)?

    private let processor = ImageProcessor()
    private let queue = DispatchQueue(label: "podcam.effects", qos: .userInteractive)
    private let lock = NSLock()
    private var settings = ImageSettings()
    private var picture: CIImage?
    private var bypass = false
    private var busy = false
    private var pending: CVPixelBuffer?
    private var lastInput: CVPixelBuffer?
    private var lastInputTime: TimeInterval = 0

    private var received = 0
    private var processed = 0
    private var processedSeconds = 0.0
    private var lastMs = 0.0

    /// true si ahora mismo se esta modificando la imagen.
    var isActive: Bool {
        lock.lock(); defer { lock.unlock() }
        return !settings.isNeutral(hasBackgroundImage: picture != nil)
    }

    func update(settings s: ImageSettings) {
        lock.lock(); settings = s; lock.unlock()
        refresh()
    }

    func setBackgroundPicture(_ image: CIImage?) {
        lock.lock(); picture = image; lock.unlock()
        refresh()
    }

    /// "Manten pulsado para ver el original".
    func setBypass(_ on: Bool) {
        lock.lock(); bypass = on; lock.unlock()
        refresh()
    }

    /// Frame nuevo del decodificador.
    func submit(_ pixelBuffer: CVPixelBuffer) {
        lock.lock()
        received += 1
        lastInput = pixelBuffer
        lastInputTime = ProcessInfo.processInfo.systemUptime
        lock.unlock()
        route(pixelBuffer)
    }

    /// Al desconectar: suelta los frames guardados.
    func reset() {
        lock.lock()
        pending = nil; lastInput = nil; received = 0; processed = 0; processedSeconds = 0; lastMs = 0
        lock.unlock()
        queue.async { self.processor.reset() }
    }

    /// Frames recibidos y milisegundos medios de procesado desde la ultima llamada (nil = sin efectos).
    func takeStats() -> (frames: Int, effectsMs: Double?) {
        lock.lock(); defer { lock.unlock() }
        let frames = received
        if processed > 0 { lastMs = processedSeconds / Double(processed) * 1000 }
        let active = !bypass && !settings.isNeutral(hasBackgroundImage: picture != nil)
        received = 0; processed = 0; processedSeconds = 0
        return (frames, active ? lastMs : nil)
    }

    /// Con el video en pausa (o muy lento) vuelve a pasar el ultimo frame para que se vea el cambio.
    private func refresh() {
        lock.lock()
        let last = lastInput
        let idle = ProcessInfo.processInfo.systemUptime - lastInputTime > 0.25
        lock.unlock()
        if idle, let last { route(last) }
    }

    private func route(_ pixelBuffer: CVPixelBuffer) {
        lock.lock()
        let active = !bypass && !settings.isNeutral(hasBackgroundImage: picture != nil)
        if !active {
            pending = nil
            lock.unlock()
            onOutput?(pixelBuffer)
            return
        }
        if busy {
            pending = pixelBuffer  // reemplaza al que estuviera esperando: ese se descarta
            lock.unlock()
            return
        }
        busy = true
        lock.unlock()
        queue.async { self.drain(pixelBuffer) }
    }

    private func drain(_ first: CVPixelBuffer) {
        var next: CVPixelBuffer? = first
        while let frame = next {
            lock.lock()
            let s = settings, pic = picture
            let active = !bypass && !s.isNeutral(hasBackgroundImage: pic != nil)
            lock.unlock()

            var output = frame
            if active {
                let start = ProcessInfo.processInfo.systemUptime
                if let done = processor.process(frame, settings: s, background: pic) {
                    output = done
                    let elapsed = ProcessInfo.processInfo.systemUptime - start
                    lock.lock(); processed += 1; processedSeconds += elapsed; lock.unlock()
                }
            }
            onOutput?(output)

            lock.lock()
            next = pending
            pending = nil
            if next == nil { busy = false }
            lock.unlock()
        }
    }
}
