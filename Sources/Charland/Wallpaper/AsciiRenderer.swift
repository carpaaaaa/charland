import AppKit
import CoreText
import Metal
import simd

/// Le scene degli sfondi ASCII. Il nome salvato è la stringa: aggiungerne una non tocca le impostazioni di chi c'è già.
enum AsciiScene: String, CaseIterable, Sendable {
    /// Il samurai che cammina nel campo: il mondo gli scorre sotto.
    case samurai
    /// La figura incappucciata con sei ali davanti alla luna piena: una composizione ferma, che respira.
    case nimbo
}

/// Chi cammina nel campo (carpa, 11 dicembre 2026: «oltre al samurai creiamo una ragazza coi capelli lunghi»). Stesso
/// passo e stessa strada, un altro corpo. Il nome salvato è la stringa.
enum AsciiFigure: String, CaseIterable, Sendable {
    /// Il samurai col cappello di paglia e le due spade al fianco.
    case samurai
    /// La ragazza vestita di nero, coi codini biondi e la spada rosa.
    case girl
}

/// Che cosa c'è lungo la strada del samurai: niente, ciliegi (con gli andon, a volte uno stagno con le carpe), casette
/// (con le lanterne gialle, a volte un ponticello) o tutto. Il nome salvato è
/// la stringa: `both` era «Tutti e due», ed è rimasto quello.
enum AsciiProps: String, CaseIterable, Sendable {
    case off
    case sakura
    case houses
    case both
}

/// Che cosa fa il cursore quando passa sui segni.
enum AsciiEffect: String, CaseIterable, Sendable {
    /// Niente: lo sfondo non guarda il cursore.
    case off
    /// I segni si girano nel verso del passaggio e si accendono, l'erba si piega e torna.
    case wake
    /// Una macchia calda dal bordo sfrangiato, coi segni che si rimescolano.
    case blot
    /// Una luce calda attorno al cursore, coi segni che si fanno più pieni.
    case lantern
    /// Niente luce: il cursore passa come un soffio e sposta le cose (erba, segni, lucciole), che poi tornano.
    case breeze

    var mode: Int32 {
        switch self {
        case .off: 0
        case .wake: 1
        case .blot: 2
        case .lantern: 3
        case .breeze: 4
        }
    }

    /// Gli effetti che fanno luce, e quindi hanno un colore che si può scegliere.
    var hasColor: Bool { self == .wake || self == .blot || self == .lantern }
}

/// Il colore degli effetti del cursore che fanno luce (Scia, Macchia, Lanterna); di serie ognuno ha il suo. Il nome
/// salvato è la stringa.
enum AsciiTint: String, CaseIterable, Sendable {
    case standard, white, ice, mint, gold, ember, rose, violet

    /// rgb, e a = 1 quando prende il posto dei colori di serie.
    var value: SIMD4<Float> {
        switch self {
        case .standard: SIMD4<Float>(0, 0, 0, 0)
        case .white: SIMD4<Float>(0.95, 0.95, 0.95, 1)
        case .ice: SIMD4<Float>(0.45, 0.85, 1.0, 1)
        case .mint: SIMD4<Float>(0.40, 1.0, 0.70, 1)
        case .gold: SIMD4<Float>(1.0, 0.84, 0.30, 1)
        case .ember: SIMD4<Float>(1.0, 0.45, 0.22, 1)
        case .rose: SIMD4<Float>(1.0, 0.45, 0.65, 1)
        case .violet: SIMD4<Float>(0.68, 0.52, 1.0, 1)
        }
    }
}

/// Quello che gli shader ricevono a ogni fotogramma: stesso ordine e stessi tipi della struttura `U` in `AsciiShaders`.
struct AsciiUniforms {
    var res = SIMD2<Float>(), cell = SIMD2<Float>()
    var scrollCell = SIMD2<Int32>(), scrollFrac = SIMD2<Float>()
    var windCell = SIMD2<Int32>(), windFrac = SIMD2<Float>()
    var anchor = SIMD2<Float>(), dir = SIMD2<Float>()
    var mouse = SIMD2<Float>(-1, -1), glyph: Float = 0, time: Float = 0
    var k: Float = 0, stoneFrac: Float = 0, sinP: Float = 0, cosP: Float = 0
    var stoneIdx: Int32 = 0, mode: Int32 = 0, mouseOn: Float = 0, phase: Float = 0
    var look = SIMD4<Float>()
    var fres = SIMD2<Float>(), delta = SIMD2<Float>()
    var a = SIMD2<Float>(), b = SIMD2<Float>()
    var on: Float = 0, dt: Float = 0, hero: Float = 0, heading: Float = 0
    var gaitS: Float = 0.6, gaitD: Float = 0.62, spare = SIMD2<Float>()
    /// Il colore scelto per gli effetti del cursore (a = 1), o quelli di serie (a = 0).
    var tint = SIMD4<Float>()
}

/// Una cosa lungo la strada che fa luce attorno (casa con gli shoji accesi, lanterna): la struttura `PL` degli shader.
/// Gli shader decidono da soli colore, altezza e raggio della luce dal tipo e dal seme.
struct AsciiLight {
    var base = SIMD2<Float>()
    var seed: Int32 = 0, kind: Int32 = 0
    /// Quante luci al massimo: terreno ed erba le provano tutte, cella per cella e filo per filo.
    static let capacity = 12
}

/// Per le passate a istanze (erba, lucciole): la struttura `D` degli shader.
private struct AsciiDraw {
    var cols: Int32 = 0, rowStart: Int32 = 0, perCell: Int32 = 0, margin: Int32 = 0
    var kind: Int32 = 0, p0: Int32 = 0, p1: Int32 = 0, p2: Int32 = 0
}

/// Una cosa lungo la strada (un ciliegio, una casa, una lanterna, uno stagno...): la struttura `PD` degli shader.
/// `base` è il punto dello schermo dove poggia, `tex` dove stanno le sue celle nella tela delle celle.
private struct AsciiPropDraw {
    var base = SIMD2<Float>()
    var seed: Int32 = 0, kind: Int32 = 0, p0: Int32 = 0, p1: Int32 = 0
    var tex = SIMD2<Int32>()
}

/// La memoria di uno schermo: il campo della scia (due tele che si scambiano) e dove stava il cursore.
@MainActor
final class AsciiSurface {
    fileprivate var width = 0, height = 0
    fileprivate var field: [MTLTexture] = []
    fileprivate var cellInk: MTLTexture?, cellZone: MTLTexture?
    /// Le celle delle cose lungo la strada: un pixel per segno, un riquadro di 96 x 80 per cosa (fino a 30).
    fileprivate var propCells: MTLTexture?
    /// Le celle del samurai: un pixel per lettera della figura (128 x 96).
    fileprivate var heroCells: MTLTexture?
    fileprivate var which = 0
    fileprivate var cursor = SIMD2<Float>(-1, -1)
    fileprivate var previous: SIMD2<Float>?
    fileprivate var strength: Float = 0
    fileprivate var look = SIMD3<Float>()
    /// Il cammino del samurai: quanta strada ha fatto (in metri) e a che punto del passo è, sommati fotogramma per
    /// fotogramma. Così cambiando la velocità mentre cammina il mondo non salta e il piede non scivola.
    fileprivate var walked = 0.0, stepPhase = 0.0
    fileprivate var walkTime: Double?
    /// La velocità a cui cammina adesso: va verso quella scelta in un terzo di secondo circa, così un salto del
    /// cursore non fa scattare il piede a terra (lunghezza del passo e appoggio seguono lei, non la scelta).
    fileprivate var walkSpeed: Double?

    /// Dimentica il cursore (lo sfondo è stato fermo: il prossimo passaggio non deve tirare una riga da dov'era).
    func forgetCursor() {
        previous = nil
    }
}

/// Disegna una scena ASCII con Metal: il campo della scia, il fondo, l'erba, la figura, le lucciole. Ogni scena ha i
/// suoi shader con gli stessi nomi; qui cambiano solo la misura, dove sta la figura e l'ordine delle passate.
/// Non sa niente di finestre: riceve una tela e un istante.
@MainActor
final class AsciiRenderer {
    let device: MTLDevice
    let queue: MTLCommandQueue
    let scene: AsciiScene
    /// Chi cammina nel campo; in Nimbo sempre `.samurai` (non conta).
    let figure: AsciiFigure
    /// Da quale cella parte il mondo: grande, perché camminando le celle scendono e non devono mai diventare negative
    /// (a 6 celle al secondo ci vuole più di un anno).
    var worldBase: Int32 = 1 << 28
    /// Solo per le prove: sposta il tempo degli shader (che gira ogni 4096 s) lasciando fermo il mondo, per guardare
    /// il giro senza che il passo copra tutto.
    var shaderTimeShift: Double = 0

    private let groundPipeline, grassPipeline, heroPipeline, dotsPipeline, fieldPipeline, cellPipeline: MTLRenderPipelineState
    /// Le cose lungo la strada: solo il samurai le ha. Prima le celle (una per segno), poi i segni.
    private let propsPipeline, propCellPipeline: MTLRenderPipelineState?
    /// Anche il samurai è fatto di celle: prima una lettera per cella nella sua tela, poi la figura le disegna.
    private let heroCellPipeline: MTLRenderPipelineState?
    private let atlas: MTLTexture
    private let trilinear, linear: MTLSamplerState

    /// La velocità di serie del samurai, in metri al secondo: un passo lento e solenne.
    static let baseSpeed = 0.655
    private static let heading = 160.0 * Double.pi / 180, pitch = 41.0 * Double.pi / 180

    /// Il passo a una velocità, come cammina una persona: andando più svelti si allunga il passo e sale il ritmo.
    /// `cycle` è la strada di un passo intero (destro e sinistro), `stance` quanto del passo un piede sta a terra,
    /// `travel` quanto il piede d'appoggio scorre sotto i fianchi.
    static func gait(speed: Double) -> (cycle: Double, stance: Double, travel: Double) {
        let cycle = 1.4 * pow(max(speed, 0.05) / 1.3, 0.55)
        let stance = 0.63 - 0.04 * min(max((speed - 0.6) / 1.0, 0), 1)
        return (cycle, stance, stance * cycle)
    }

    /// Il moltiplicatore della velocità dal valore del cursore delle Impostazioni (da 0 a 1, di serie 0,5): da 0,4
    /// a 2,5 volte, con 1 al centro e ogni tratto del cursore che cambia la velocità della stessa proporzione.
    static func pace(fromSlider value: Double) -> Double {
        0.4 * pow(6.25, min(max(value, 0), 1))
    }

    /// Compila gli shader della scena (mezzo secondo la prima volta, poi li tiene la cache di Metal): fuori dal thread
    /// principale, così accendendo lo sfondo le Impostazioni non si piantano.
    init?(scene: AsciiScene, figure: AsciiFigure = .samurai, device: MTLDevice? = MTLCreateSystemDefaultDevice()) async {
        guard let device, let queue = device.makeCommandQueue() else { return nil }
        self.device = device
        self.queue = queue
        self.scene = scene
        self.figure = scene == .samurai ? figure : .samurai
        do {
            let library = try await device.makeLibrary(source: AsciiShaders.source(for: scene, figure: self.figure), options: nil)
            func pipeline(_ vertex: String, _ fragment: String, format: MTLPixelFormat, blend: Bool) async throws -> MTLRenderPipelineState {
                let d = MTLRenderPipelineDescriptor()
                d.vertexFunction = library.makeFunction(name: vertex)
                d.fragmentFunction = library.makeFunction(name: fragment)
                let color = d.colorAttachments[0]!
                color.pixelFormat = format
                if blend {
                    // Colori già moltiplicati per la loro opacità; con opacità zero la stessa regola somma (le lucciole).
                    color.isBlendingEnabled = true
                    color.sourceRGBBlendFactor = .one
                    color.sourceAlphaBlendFactor = .one
                    color.destinationRGBBlendFactor = .oneMinusSourceAlpha
                    color.destinationAlphaBlendFactor = .oneMinusSourceAlpha
                }
                return try await device.makeRenderPipelineState(descriptor: d)
            }
            groundPipeline = try await pipeline("fullVS", "groundFS", format: .bgra8Unorm, blend: false)
            grassPipeline = try await pipeline("grassVS", "grassFS", format: .bgra8Unorm, blend: true)
            heroPipeline = try await pipeline("heroVS", "heroFS", format: .bgra8Unorm, blend: true)
            dotsPipeline = try await pipeline("dotsVS", "dotsFS", format: .bgra8Unorm, blend: true)
            fieldPipeline = try await pipeline("fullVS", "fieldFS", format: .rgba8Unorm, blend: false)
            let hasProps = library.functionNames.contains("propsFS")
            propsPipeline = hasProps ? try await pipeline("propsVS", "propsFS", format: .bgra8Unorm, blend: true) : nil
            propCellPipeline = hasProps ? try await pipeline("propCellVS", "propCellFS", format: .rgba16Float, blend: false) : nil
            heroCellPipeline = library.functionNames.contains("heroCellFS")
                ? try await pipeline("heroCellVS", "heroCellFS", format: .rgba16Float, blend: false) : nil
            let cells = MTLRenderPipelineDescriptor()
            cells.vertexFunction = library.makeFunction(name: "fullVS")
            cells.fragmentFunction = library.makeFunction(name: "cellFS")
            cells.colorAttachments[0].pixelFormat = .rgba16Float
            cells.colorAttachments[1].pixelFormat = .rg8Unorm
            cellPipeline = try await device.makeRenderPipelineState(descriptor: cells)
        } catch {
            NSLog("Charland: gli shader dello sfondo ASCII non si compilano: \(error)")
            return nil
        }

        let smooth = MTLSamplerDescriptor()
        smooth.minFilter = .linear
        smooth.magFilter = .linear
        smooth.mipFilter = .linear
        smooth.sAddressMode = .clampToEdge
        smooth.tAddressMode = .clampToEdge
        let plain = MTLSamplerDescriptor()
        plain.minFilter = .linear
        plain.magFilter = .linear
        plain.sAddressMode = .clampToEdge
        plain.tAddressMode = .clampToEdge
        guard let trilinear = device.makeSamplerState(descriptor: smooth), let linear = device.makeSamplerState(descriptor: plain),
              let atlas = Self.makeAtlas(device: device, queue: queue) else { return nil }
        self.trilinear = trilinear
        self.linear = linear
        self.atlas = atlas
    }

    // MARK: - L'atlante dei segni

    /// Una casella di 128 px per segno, bianco su nero, col carattere a spaziatura fissa di sistema.
    private static func makeAtlas(device: MTLDevice, queue: MTLCommandQueue) -> MTLTexture? {
        let cell = 128, columns = AsciiShaders.atlasColumns, side = cell * columns
        guard let context = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side,
                                      space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return nil }
        context.setFillColor(gray: 0, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: side, height: side))
        let font = NSFont.monospacedSystemFont(ofSize: 86, weight: .semibold) as CTFont
        let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.white]
        // A metà altezza del carattere (fra ascendente e discendente), quattro punti sotto il centro della casella.
        let middle = (CTFontGetAscent(font) - CTFontGetDescent(font)) / 2
        for (index, glyph) in AsciiShaders.glyphs.enumerated() where glyph != " " {
            let line = CTLineCreateWithAttributedString(NSAttributedString(string: String(glyph), attributes: attributes))
            let width = CTLineGetTypographicBounds(line, nil, nil, nil)
            let column = index % columns, row = index / columns
            let centerX = CGFloat(column * cell + cell / 2)
            // La memoria parte dalla riga in alto, Core Graphics conta da sotto.
            let centerY = CGFloat(side - (row * cell + cell / 2 + 4))
            context.textPosition = CGPoint(x: centerX - width / 2, y: centerY - middle)
            CTLineDraw(line, context)
        }
        guard let data = context.data else { return nil }
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r8Unorm, width: side, height: side, mipmapped: true)
        d.usage = [.shaderRead]
        guard let texture = device.makeTexture(descriptor: d) else { return nil }
        texture.replace(region: MTLRegionMake2D(0, 0, side, side), mipmapLevel: 0, withBytes: data, bytesPerRow: side)
        guard let buffer = queue.makeCommandBuffer(), let blit = buffer.makeBlitCommandEncoder() else { return nil }
        blit.generateMipmaps(for: texture)
        blit.endEncoding()
        buffer.commit()
        return texture
    }

    // MARK: - Un fotogramma

    /// Il campo della scia alla misura della tela, a un ottavo: spinta nulla e niente calore.
    private func prepare(_ surface: AsciiSurface, width: Int, height: Int, cell: SIMD2<Double>) -> Bool {
        // La griglia dei segni: una cella in più per lato, perché scorrendo ne entra un pezzo.
        let columns = Int((Double(width) / cell.x).rounded(.up)) + 1, rows = Int((Double(height) / cell.y).rounded(.up)) + 1
        if surface.cellInk?.width != columns || surface.cellInk?.height != rows {
            let ink = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: columns, height: rows, mipmapped: false)
            ink.usage = [.renderTarget, .shaderRead]
            let zone = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rg8Unorm, width: columns, height: rows, mipmapped: false)
            zone.usage = [.renderTarget, .shaderRead]
            surface.cellInk = device.makeTexture(descriptor: ink)
            surface.cellZone = device.makeTexture(descriptor: zone)
        }
        guard surface.cellInk != nil, surface.cellZone != nil else { return false }
        if surface.width == width, surface.height == height, surface.field.count == 2 { return true }
        let w = (width + 7) / 8, h = (height + 7) / 8
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: w, height: h, mipmapped: false)
        d.usage = [.renderTarget, .shaderRead]
        var still = [UInt8](repeating: 0, count: w * h * 4)
        for i in stride(from: 0, to: still.count, by: 4) { still[i] = 128; still[i + 1] = 128; still[i + 3] = 255 }
        var made: [MTLTexture] = []
        for _ in 0..<2 {
            guard let texture = device.makeTexture(descriptor: d) else { return false }
            texture.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: still, bytesPerRow: w * 4)
            made.append(texture)
        }
        surface.field = made
        surface.which = 0
        surface.width = width
        surface.height = height
        surface.previous = nil
        return true
    }

    /// Quanto ingrandire la scena su uno schermo alto: fino a 1000 punti resta com'è stata disegnata.
    static func screenFactor(pointHeight: Double) -> Double {
        min(max(pointHeight / 1000, 1), 1.8)
    }

    // Nimbo è disegnato su un palco di 1710 × 1107 punti: la figura sta a 282 punti dal fondo.
    private static let nimboStage = 1107.0, nimboFeet = 282.285
    // In metri del campo (104 punti) sotto la figura: dove comincia l'erba. Lo stesso numero degli shader.
    private static let nimboHorizon = 1.27731
    // La figura è a 150 punti per metro, il campo a 104.
    private static let nimboFigure = 150.0 / 104.0

    /// Nimbo è una composizione: luna, ali e figura crescono insieme con lo schermo e devono starci tutte. Su uno
    /// schermo stretto comanda la larghezza (le ali aperte vogliono 1250 punti), cielo ed erba riempiono il resto.
    static func nimboFactor(pointWidth: Double, pointHeight: Double) -> Double {
        min(pointHeight / nimboStage, pointWidth / 1250, 2)
    }

    /// Disegna un fotogramma dentro `target`.
    /// - Parameters:
    ///   - time: l'istante del mondo, in secondi (decide dove sono arrivati il passo e il terreno).
    ///   - delta: quanto è passato dal fotogramma prima (zero: il campo della scia resta com'è).
    ///   - scale: pixel per punto dello schermo.
    ///   - shrink: sotto 1 la tela è una miniatura dello schermo intero (l'anteprima nelle Impostazioni): stessa
    ///     composizione, tutto più piccolo in proporzione.
    ///   - cursor: il cursore in pixel dall'angolo in alto a sinistra della tela, `nil` se è fuori.
    ///   - pace: la velocità del samurai rispetto a quella di serie (1).
    ///   - props: che cosa c'è lungo la strada (solo il samurai).
    func encode(into target: MTLTexture, surface: AsciiSurface, buffer: MTLCommandBuffer, time: Double, delta: Double,
                scale: Double, shrink: Double = 1, cursor: SIMD2<Double>?, effect: AsciiEffect, pace: Double = 1,
                props: AsciiProps = .off, tint: AsciiTint = .standard) {
        let width = target.width, height = target.height
        let pointWidth = Double(width) / (scale * shrink), pointHeight = Double(height) / (scale * shrink)
        let factor: Double, anchor: SIMD2<Double>
        switch scene {
        case .samurai:
            factor = Self.screenFactor(pointHeight: pointHeight) * scale * shrink
            anchor = SIMD2<Double>((0.60 * Double(width)).rounded(), (0.60 * Double(height)).rounded())
        case .nimbo:
            let fit = Self.nimboFactor(pointWidth: pointWidth, pointHeight: pointHeight)
            factor = fit * scale * shrink
            // Se lo schermo è più alto del palco (in piedi, o enorme) il gruppo sale di un terzo dello spazio in più:
            // sotto si allunga il campo, sopra il cielo.
            let spare = max(pointHeight - Self.nimboStage * fit, 0) * scale * shrink
            anchor = SIMD2<Double>((0.5 * Double(width)).rounded(), (Double(height) - Self.nimboFeet * factor - 0.35 * spare).rounded())
        }
        let k = 104 * factor
        // Sullo schermo vero le celle sono pixel interi (segni nitidi); in miniatura contano le proporzioni.
        let cell = shrink == 1 ? SIMD2<Double>((11 * factor).rounded(), (17 * factor).rounded())
                               : SIMD2<Double>(max(11 * factor, 1), max(17 * factor, 1.5))
        guard prepare(surface, width: width, height: height, cell: cell), let cellInk = surface.cellInk, let cellZone = surface.cellZone else { return }
        let sinP = sin(Self.pitch), cosP = cos(Self.pitch)
        // Il cammino: la strada fatta e il punto del passo si sommano col tempo che passa. All'inizio (o dopo un salto
        // del tempo) ripartono da quelli della velocità di serie a quell'istante: l'immagine ferma non dipende dalla
        // velocità scelta, e la finestra viva nasce uguale a lei.
        let walks = scene == .samurai
        let wanted = Self.baseSpeed * max(pace, 0.05)
        if let last = surface.walkTime, abs(time - last) < 1, let now = surface.walkSpeed {
            surface.walkSpeed = now + (wanted - now) * (1 - exp(-abs(time - last) / 0.35))
        } else {
            surface.walkSpeed = wanted
        }
        let speed = surface.walkSpeed ?? wanted
        let step = Self.gait(speed: speed)
        if let last = surface.walkTime, abs(time - last) < 1 {
            let advance = speed * (time - last)
            surface.walked += advance
            surface.stepPhase = (surface.stepPhase + advance / step.cycle).truncatingRemainder(dividingBy: 1)
            if surface.stepPhase < 0 { surface.stepPhase += 1 }
        } else {
            surface.walked = Self.baseSpeed * time
            surface.stepPhase = (surface.walked / Self.gait(speed: Self.baseSpeed).cycle).truncatingRemainder(dividingBy: 1)
        }
        let moved = surface.walkTime.map { abs(time - $0) < 1 ? speed * (time - $0) : 0 } ?? 0
        surface.walkTime = time
        // La strada sullo schermo: il mondo scorre sotto la figura al contrario. Nimbo sta fermo.
        let ux = walks ? cos(Self.heading) * k : 0, uy = walks ? sin(Self.heading) * sinP * k : 0
        let ul = (ux * ux + uy * uy).squareRoot()
        let walked = walks ? surface.walked : 0
        func split(_ value: Double, _ step: Double) -> (Int32, Double) {
            let whole = (value / step).rounded(.down)
            return (Int32(truncatingIfNeeded: Int(whole)), value - whole * step)
        }
        let (cx, fx) = split(ux * walked, cell.x), (cy, fy) = split(uy * walked, cell.y)
        let (wx, wfx) = split(-26 * factor * time, cell.x), (wy, wfy) = split(7 * factor * time, cell.y)
        let stoneGap = 0.66 * k
        let (si, sf) = split(ul * walked, stoneGap)

        // Il cursore: entra ed esce in un attimo, non di colpo.
        let inside = cursor != nil && effect != .off
        if let cursor { surface.cursor = SIMD2<Float>(Float(cursor.x), Float(cursor.y)) }
        surface.strength += ((inside ? 1 : 0) - surface.strength) * Float(min(1, delta * 8))

        var u = AsciiUniforms()
        u.res = SIMD2<Float>(Float(width), Float(height))
        u.cell = SIMD2<Float>(Float(cell.x), Float(cell.y))
        u.glyph = Float(cell.y * 0.80)
        u.scrollCell = SIMD2<Int32>(worldBase &+ cx, worldBase &+ cy)
        u.scrollFrac = SIMD2<Float>(Float(fx), Float(fy))
        u.windCell = SIMD2<Int32>(worldBase &+ wx, worldBase &+ wy)
        u.windFrac = SIMD2<Float>(Float(wfx / cell.x), Float(wfy / cell.y))
        // Il tempo degli sfarfallii riparte ogni 68 minuti: un numero piccolo resta preciso al millisecondo.
        u.time = Float((time + shaderTimeShift).truncatingRemainder(dividingBy: 4096))
        u.anchor = SIMD2<Float>(Float(anchor.x), Float(anchor.y))
        u.k = Float(k)
        u.dir = ul > 0 ? SIMD2<Float>(Float(ux / ul), Float(uy / ul)) : SIMD2<Float>(1, 0)
        u.stoneIdx = 65536 &+ si
        u.stoneFrac = Float(sf)
        u.sinP = Float(sinP)
        u.cosP = Float(cosP)
        u.mode = effect.mode
        u.tint = tint.value
        u.mouse = inside || surface.strength > 0.02 ? surface.cursor : SIMD2<Float>(-1, -1)
        u.mouseOn = surface.strength
        u.phase = Float(surface.stepPhase)
        u.heading = Float(Self.heading)
        u.gaitS = Float(step.travel)
        u.gaitD = Float(step.stance)

        // La figura si accorge del cursore: il samurai gira il cappello verso di lui quando è vicino, Nimbo china
        // appena il capo e l'aureola dalla sua parte.
        var near: Float = 0, lookX: Float = 0, lookY: Float = 0
        if inside {
            switch scene {
            case .samurai:
                let gx = (Double(surface.cursor.x) - anchor.x) / k
                let gz = (Double(surface.cursor.y) - anchor.y + 0.9 * k * cosP) / (k * sinP)
                let distance = max((gx * gx + gz * gz).squareRoot(), 1e-6)
                near = Float(max(0, min(1, (3.2 - distance) / 1.6)) * min(1, distance / 0.5))
                lookX = Float((gx * cos(Self.heading) + gz * sin(Self.heading)) / distance)
                lookY = Float((-gx * sin(Self.heading) + gz * cos(Self.heading)) / distance)
            case .nimbo:
                let figure = k * Self.nimboFigure
                let gx = (Double(surface.cursor.x) - anchor.x) / figure, gy = (anchor.y - 1.6 * figure - Double(surface.cursor.y)) / figure
                let distance = (gx * gx + gy * gy).squareRoot()
                near = Float(max(0, min(1, (5 - distance) / 2.5)))
                lookX = Float(max(-1, min(1, gx / 2)))
            }
        }
        let ease = Float(min(1, delta * 5))
        surface.look.x += (lookX - surface.look.x) * ease
        surface.look.y += (lookY - surface.look.y) * ease
        surface.look.z += (near - surface.look.z) * Float(min(1, delta * 3.5))
        u.look = SIMD4<Float>(surface.look, 0)

        // 1. il campo della scia (a tempo fermo resta com'è)
        if delta > 0 {
            let before = surface.field[surface.which], after = surface.field[1 - surface.which]
            u.fres = SIMD2<Float>(Float(after.width), Float(after.height))
            u.delta = walks ? SIMD2<Float>(Float(ux * moved), Float(uy * moved)) : SIMD2<Float>()
            u.a = (inside ? surface.previous : nil) ?? surface.cursor
            u.b = surface.cursor
            u.on = inside ? 1 : 0
            u.dt = Float(max(delta, 1e-3))
            // Il samurai lascia una scia dove passa; Nimbo sta fermo e le sue ali leggono la spinta: niente.
            u.hero = walks ? 1 : 0
            let pass = MTLRenderPassDescriptor()
            pass.colorAttachments[0].texture = after
            pass.colorAttachments[0].loadAction = .dontCare
            pass.colorAttachments[0].storeAction = .store
            if let encoder = buffer.makeRenderCommandEncoder(descriptor: pass) {
                encoder.setRenderPipelineState(fieldPipeline)
                encoder.setFragmentBytes(&u, length: MemoryLayout<AsciiUniforms>.stride, index: 0)
                encoder.setFragmentTexture(before, index: 0)
                encoder.setFragmentSamplerState(linear, index: 1)
                encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
                encoder.endEncoding()
            }
            surface.which = 1 - surface.which
            surface.previous = inside ? surface.cursor : nil
        }
        let field = surface.field[surface.which]
        let size = MemoryLayout<AsciiUniforms>.stride

        // Le cose lungo la strada che si vedono, e quelle che fanno luce (anche appena fuori dallo schermo: la loro luce
        // entra prima di loro). Servono già alle celle del terreno, che prendono la luce.
        var roadsideDraws: [AsciiPropDraw] = []
        var lights = [AsciiLight](repeating: AsciiLight(), count: AsciiLight.capacity)
        if walks, props != .off {
            let found = roadside(props, walked: walked, anchor: anchor, k: k, sinP: sinP, width: width, height: height)
            roadsideDraws = found.draws
            for (i, light) in found.lights.prefix(AsciiLight.capacity).enumerated() { lights[i] = light }
            u.spare.x = Float(min(found.lights.count, AsciiLight.capacity))
        }
        let lightBytes = MemoryLayout<AsciiLight>.stride * AsciiLight.capacity

        // 2. le celle del terreno: quale segno e che colore, una volta per cella
        let cells = MTLRenderPassDescriptor()
        cells.colorAttachments[0].texture = cellInk
        cells.colorAttachments[0].loadAction = .dontCare
        cells.colorAttachments[0].storeAction = .store
        cells.colorAttachments[1].texture = cellZone
        cells.colorAttachments[1].loadAction = .dontCare
        cells.colorAttachments[1].storeAction = .store
        if let encoder = buffer.makeRenderCommandEncoder(descriptor: cells) {
            encoder.setRenderPipelineState(cellPipeline)
            encoder.setFragmentBytes(&u, length: size, index: 0)
            encoder.setFragmentBytes(&lights, length: lightBytes, index: 2)
            encoder.setFragmentTexture(field, index: 1)
            encoder.setFragmentSamplerState(linear, index: 1)
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
            encoder.endEncoding()
        }

        // 2b. le cose lungo la strada: una cella per segno, ognuna nel suo riquadro della tela delle celle
        if !roadsideDraws.isEmpty, let propCellPipeline, let propCells = propCells(surface) {
            let columns = propCells.width / 96
            roadsideDraws = Array(roadsideDraws.prefix(columns * (propCells.height / 80)))
            for i in roadsideDraws.indices { roadsideDraws[i].tex = SIMD2<Int32>(Int32(i % columns * 96), Int32(i / columns * 80)) }
            let cellsPass = MTLRenderPassDescriptor()
            cellsPass.colorAttachments[0].texture = propCells
            cellsPass.colorAttachments[0].loadAction = .dontCare
            cellsPass.colorAttachments[0].storeAction = .store
            if !roadsideDraws.isEmpty, let encoder = buffer.makeRenderCommandEncoder(descriptor: cellsPass) {
                encoder.setRenderPipelineState(propCellPipeline)
                encoder.setVertexBytes(&u, length: size, index: 0)
                encoder.setFragmentBytes(&u, length: size, index: 0)
                encoder.setFragmentBytes(&lights, length: lightBytes, index: 2)
                for var draw in roadsideDraws {
                    encoder.setVertexBytes(&draw, length: MemoryLayout<AsciiPropDraw>.stride, index: 1)
                    encoder.setFragmentBytes(&draw, length: MemoryLayout<AsciiPropDraw>.stride, index: 1)
                    encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)
                }
                encoder.endEncoding()
            }
        }

        // 2c. il samurai: una lettera per cella nella sua tela, un raggio per cella
        var heroCells: MTLTexture?
        if let heroCellPipeline, let cellsTexture = heroCellTexture(surface) {
            let heroPass = MTLRenderPassDescriptor()
            heroPass.colorAttachments[0].texture = cellsTexture
            heroPass.colorAttachments[0].loadAction = .dontCare
            heroPass.colorAttachments[0].storeAction = .store
            if let encoder = buffer.makeRenderCommandEncoder(descriptor: heroPass) {
                encoder.setRenderPipelineState(heroCellPipeline)
                encoder.setVertexBytes(&u, length: size, index: 0)
                encoder.setFragmentBytes(&u, length: size, index: 0)
                encoder.setFragmentBytes(&lights, length: lightBytes, index: 2)
                encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)
                encoder.endEncoding()
                heroCells = cellsTexture
            }
        }

        // 3. la scena
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = target
        pass.colorAttachments[0].loadAction = .dontCare
        pass.colorAttachments[0].storeAction = .store
        guard let encoder = buffer.makeRenderCommandEncoder(descriptor: pass) else { return }
        encoder.setVertexBytes(&u, length: size, index: 0)
        encoder.setFragmentBytes(&u, length: size, index: 0)
        encoder.setVertexBytes(&lights, length: lightBytes, index: 2)
        encoder.setFragmentBytes(&lights, length: lightBytes, index: 2)
        encoder.setFragmentTexture(atlas, index: 0)
        encoder.setFragmentTexture(field, index: 1)
        encoder.setFragmentTexture(cellInk, index: 2)
        encoder.setFragmentTexture(cellZone, index: 3)
        if !roadsideDraws.isEmpty { encoder.setFragmentTexture(surface.propCells, index: 4) }
        if let heroCells { encoder.setFragmentTexture(heroCells, index: 5) }
        encoder.setVertexTexture(field, index: 1)
        encoder.setFragmentSamplerState(trilinear, index: 0)
        encoder.setFragmentSamplerState(linear, index: 1)
        encoder.setVertexSamplerState(linear, index: 1)

        encoder.setRenderPipelineState(groundPipeline)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)

        let margin = 4, perCell = 2
        let columns = Int((Double(width) / cell.x).rounded(.up)) + margin * 2
        let rowsBelow = Int((1.15 * k / cell.y).rounded(.up)) + 1
        let last = Int((Double(height) / cell.y).rounded(.up)) + rowsBelow
        func grass(from first: Int, to end: Int) {
            guard end >= first else { return }
            var draw = AsciiDraw(cols: Int32(columns), rowStart: Int32(first), perCell: Int32(perCell), margin: Int32(margin))
            encoder.setRenderPipelineState(grassPipeline)
            encoder.setVertexBytes(&draw, length: MemoryLayout<AsciiDraw>.stride, index: 1)
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 12, instanceCount: columns * (end - first + 1) * perCell)
        }
        func hero() {
            encoder.setRenderPipelineState(heroPipeline)
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)
        }
        // Quante faville (il samurai) o piume che scendono (Nimbo).
        let loose: Int
        switch scene {
        case .samurai:
            // L'erba a pezzi: ogni figura (il samurai e le cose lungo la strada) sta fra le file d'erba che le
            // nascono dietro e quelle davanti, e le figure vanno da dietro in avanti.
            var sprites: [(y: Double, prop: AsciiPropDraw?)] = [(anchor.y, nil)]
            sprites += roadsideDraws.map { (Double($0.base.y), $0) }
            sprites.sort { $0.y < $1.y }
            var from = -1
            for sprite in sprites {
                let row = Int(((sprite.y + fy) / cell.y).rounded(.down))
                grass(from: from, to: min(row, last))
                from = max(from, row + 1)
                if var draw = sprite.prop, let propsPipeline {
                    encoder.setRenderPipelineState(propsPipeline)
                    encoder.setVertexBytes(&draw, length: MemoryLayout<AsciiPropDraw>.stride, index: 1)
                    encoder.setFragmentBytes(&draw, length: MemoryLayout<AsciiPropDraw>.stride, index: 1)
                    encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)
                } else {
                    hero()
                }
            }
            grass(from: from, to: last)
            loose = 22
        case .nimbo:
            // La figura è sospesa sopra il campo: prima lei, poi l'erba dall'orizzonte in giù.
            hero()
            let horizon = anchor.y + Self.nimboHorizon * k
            grass(from: Int((horizon / cell.y).rounded(.down)) - 1, to: last)
            loose = 26
        }

        let dotColumns = Int((Double(width) / (12 * cell.x)).rounded(.up)) + 2
        let dotRows = Int((Double(height) / (7 * cell.y)).rounded(.up)) + 2
        var fireflies = AsciiDraw(cols: Int32(dotColumns), kind: 0)
        encoder.setRenderPipelineState(dotsPipeline)
        encoder.setVertexBytes(&fireflies, length: MemoryLayout<AsciiDraw>.stride, index: 1)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6, instanceCount: dotColumns * dotRows)
        var sparks = AsciiDraw(cols: 1, kind: 1)
        encoder.setVertexBytes(&sparks, length: MemoryLayout<AsciiDraw>.stride, index: 1)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6, instanceCount: loose)
        encoder.endEncoding()
    }

    // MARK: - Lungo la strada

    /// La tela delle celle delle cose lungo la strada (512 x 512, mezza virgola mobile: 2 MB), fatta la prima volta.
    private func propCells(_ surface: AsciiSurface) -> MTLTexture? {
        if let t = surface.propCells { return t }
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: 512, height: 512, mipmapped: false)
        d.usage = [.renderTarget, .shaderRead]
        d.storageMode = .private
        surface.propCells = device.makeTexture(descriptor: d)
        return surface.propCells
    }

    /// La tela delle celle del samurai (128 x 96, mezza virgola mobile: 96 kB), fatta la prima volta.
    private func heroCellTexture(_ surface: AsciiSurface) -> MTLTexture? {
        if let t = surface.heroCells { return t }
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: 128, height: 96, mipmapped: false)
        d.usage = [.renderTarget, .shaderRead]
        d.storageMode = .private
        surface.heroCells = device.makeTexture(descriptor: d)
        return surface.heroCells
    }

    /// Ogni quanti metri di strada c'è un posto per una cosa, da ciascun lato.
    private static let propGap = 2.6

    /// Un numero a caso, sempre lo stesso per lo stesso posto (SplitMix64).
    private struct Dice {
        var state: UInt64
        mutating func next() -> Double {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            z ^= z >> 31
            return Double(z >> 11) / Double(1 << 53)
        }
    }

    /// I numeri a caso di un posto: sempre gli stessi per lo stesso posto e lo stesso lato. `thing` e `pick` vengono
    /// dopo gli altri: aggiungerli non ha spostato le case e i ciliegi che c'erano già.
    private static func rolls(_ i: Int, side: Int) -> (roll: Double, lat: Double, shift: Double, other: Double, seed: Int32, thing: Double, pick: Double) {
        var dice = Dice(state: UInt64(bitPattern: Int64(i)) &* 0x2545_F491_4F6C_DD1D &+ UInt64(side) &* 0x9E37_79B9)
        let roll = dice.next(), lat = dice.next(), jitter = dice.next(), other = dice.next()
        let seed = Int32(truncatingIfNeeded: Int(dice.next() * 8_388_607))
        return (roll, lat, (jitter - 0.5) * 1.0, other, seed, dice.next(), dice.next())
    }

    /// Le altre cose (tipo 5): quale, negli ultimi due bit del seme. Lo stagno e il ponticello sono larghi come una
    /// casa. (Il cervo e le due volpi, 2 e 3, li ha tolti carpa l'11 dicembre.)
    private enum Thing: Int32 { case pond = 0, bridge = 1 }

    private static func seed(_ seed: Int32, _ thing: Thing) -> Int32 { (seed & ~3) | thing.rawValue }

    /// Nei posti pari dietro la strada può stare una casa (è larga: i posti dispari accanto restano ai ciliegi).
    private static func hasHouse(_ i: Int, _ props: AsciiProps) -> Bool {
        guard i % 2 == 0, props == .houses || props == .both else { return false }
        return rolls(i, side: 0).roll < (props == .houses ? 0.55 : 0.40)
    }

    /// Nei posti pari senza casa, a volte uno stagno (fra i ciliegi) o un ponticello (fra le case). Come le case,
    /// spingono indietro i ciliegi accanto.
    private static func wideThing(_ i: Int, _ props: AsciiProps) -> Thing? {
        // mai due di fila: il posto pari prima resta a una casa o a un ciliegio
        guard let thing = wideRoll(i, props), wideRoll(i - 2, props) == nil else { return nil }
        return thing
    }
    private static func wideRoll(_ i: Int, _ props: AsciiProps) -> Thing? {
        guard i % 2 == 0, props != .off, !hasHouse(i, props) else { return nil }
        let r = rolls(i, side: 0)
        guard r.thing < (props == .both ? 0.13 : 0.10) else { return nil }
        switch props {
        case .sakura: return .pond
        case .houses: return .bridge
        default: return r.pick < 0.5 ? .pond : .bridge
        }
    }

    /// Che cosa sta in un posto: 0 niente, 1 ciliegio, 2 casa, 4 lanterna gialla, 5 una delle altre cose; quanto è
    /// lontano dalla strada (in metri, positivo dietro, cioè più su sullo schermo), lo spostamento lungo la strada e il
    /// seme dei dettagli.
    private static func slot(_ i: Int, side: Int, _ props: AsciiProps) -> (kind: Int32, lateral: Double, shift: Double, seed: Int32) {
        let r = rolls(i, side: side)
        let none: (kind: Int32, lateral: Double, shift: Double, seed: Int32) = (0, 0, 0, 0)
        if props == .off { return none }
        #if DEBUG
        if let list = showcase {
            guard side == 0 else { return none }
            let e = list[((i % list.count) + list.count) % list.count]
            return e.kind == 0 ? none : (e.kind, e.lateral, 0, e.seed ?? r.seed)
        }
        #endif
        if side == 0 {
            if hasHouse(i, props) { return (2, 2.1 + 0.9 * r.lat, r.shift * 0.5, r.seed) }
            if let wide = wideThing(i, props) { return (5, 2.0 + 0.6 * r.lat, r.shift * 0.4, seed(r.seed, wide)) }
            // accanto a una casa, a uno stagno o a un ponte il ciliegio sta più indietro, e la chioma spunta sopra
            let crowded = hasHouse(i - 1, props) || hasHouse(i + 1, props) || wideThing(i - 1, props) != nil || wideThing(i + 1, props) != nil
            switch props {
            case .sakura: return r.roll < 0.50 ? (1, crowded ? 4.9 + 0.7 * r.lat : 1.9 + 2.0 * r.lat, r.shift, r.seed) : none
            case .both:
                guard r.other < 0.45 else { return none }
                return (1, crowded ? 4.9 + 0.7 * r.lat : 1.9 + 2.0 * r.lat, r.shift, r.seed)
            default: return none
            }
        }
        // davanti alla strada solo le lanterne gialle, basse e vicine: non coprono mai il samurai. Fra i ciliegi gli
        // andon di carta, fra le case anche i toro di pietra (seme dispari)
        let chance = props == .houses ? 0.26 : (props == .both ? 0.18 : 0.12)
        guard r.roll < chance else { return none }
        let toro = props != .sakura && r.other < 0.55
        return (4, -(1.9 + 0.5 * r.lat), r.shift, (r.seed & ~1) | (toro ? 1 : 0))
    }

    /// Le cose lungo la strada che si vedono adesso, con il punto dello schermo dove poggiano. Calcolate in Double:
    /// la strada fatta cresce per sempre, sullo schermo arrivano solo numeri piccoli.
    private func roadside(_ props: AsciiProps, walked: Double, anchor: SIMD2<Double>, k: Double, sinP: Double,
                          width: Int, height: Int) -> (draws: [AsciiPropDraw], lights: [AsciiLight]) {
        let fx = cos(Self.heading), fz = sin(Self.heading)     // avanti, sul terreno
        let nx = -fz, nz = fx                                     // di lato, verso il fondo
        let span = Double(width) / k / abs(fx) + 8
        let first = Int(((walked - span) / Self.propGap).rounded(.down)), last = Int(((walked + span) / Self.propGap).rounded(.up))
        var out: [AsciiPropDraw] = []
        var lights: [(light: AsciiLight, far: Double)] = []
        for i in first...last {
            for side in 0..<2 {
                let s = Self.slot(i, side: side, props)
                guard s.kind != 0 else { continue }
                let ahead = Double(i) * Self.propGap + s.shift - walked
                let gx = ahead * fx + s.lateral * nx, gz = ahead * fz + s.lateral * nz
                let base = SIMD2<Double>(anchor.x + gx * k, anchor.y + gz * sinP * k)
                // chi fa luce la porta fino a 4 metri: conta anche un po' fuori dallo schermo
                if Self.emits(s.kind) {
                    let reach = 4.0 * k
                    if base.x + reach > 0, base.x - reach < Double(width), base.y - reach < Double(height), base.y + reach > 0 {
                        let far = abs(base.x - Double(width) * 0.5) + abs(base.y - Double(height) * 0.5)
                        lights.append((AsciiLight(base: SIMD2<Float>(Float(base.x), Float(base.y)), seed: s.seed, kind: s.kind), far))
                    }
                }
                // quanto occupa sullo schermo, in metri: di lato, sopra e sotto il punto d'appoggio
                let (half, up, down): (Double, Double, Double) = switch s.kind {
                case 1: (1.9, 3.8, 1.3)
                case 2: (2.6, 5.6, 0.6)
                case 4: (0.4, 1.3, 0.4)
                case 5: (2.0, 2.8, 0.6)
                default: (2.6, 5.6, 1.0)
                }
                guard base.x + half * k > 0, base.x - half * k < Double(width), base.y - up * k < Double(height), base.y + down * k > 0 else { continue }
                // ci sono già, anche davanti a lui (carpa ha scelto «già lì» al posto di «spuntano», 10 dicembre)
                out.append(AsciiPropDraw(base: SIMD2<Float>(Float(base.x), Float(base.y)), seed: s.seed, kind: s.kind))
            }
        }
        // se sono troppe restano le più vicine al centro dello schermo
        lights.sort { $0.far < $1.far }
        #if DEBUG
        // Solo nelle prove: `CHARLAND_ASCII_CONTA=1` scrive quante cose e quante luci ci sono in ogni fotogramma.
        if Self.countLog {
            let things = out.filter { $0.kind == 5 }.map { "5.\($0.seed & 3)" } + out.filter { $0.kind == 4 }.map { "4.\($0.seed & 1)" }
            print("strada \(Int(walked)) cose \(out.count) luci \(lights.count) \(things.joined(separator: " "))")
        }
        #endif
        return (out, lights.map(\.light))
    }

    /// Le cose che fanno luce attorno: le case (gli shoji accesi) e le lanterne gialle.
    private static func emits(_ kind: Int32) -> Bool { kind == 2 || kind == 4 }

    #if DEBUG
    private static let countLog = ProcessInfo.processInfo.environment["CHARLAND_ASCII_CONTA"] != nil

    /// Solo nelle prove: `CHARLAND_ASCII_VETRINA="4:-2.2,2:2.4:17,0"` mette in fila, posto dopo posto dietro la strada,
    /// le cose elencate (tipo:distanza:seme, 0 = posto vuoto), al posto di quelle a caso. Per le tavole.
    private static let showcase: [(kind: Int32, lateral: Double, seed: Int32?)]? = {
        guard let text = ProcessInfo.processInfo.environment["CHARLAND_ASCII_VETRINA"] else { return nil }
        let list = text.split(separator: ",").map { item -> (kind: Int32, lateral: Double, seed: Int32?) in
            let f = item.split(separator: ":")
            return (Int32(f[0]) ?? 0, f.count > 1 ? Double(f[1]) ?? 2.4 : 2.4, f.count > 2 ? Int32(f[2]) : nil)
        }
        return list.isEmpty ? nil : list
    }()
    #endif

    // MARK: - Un'immagine ferma

    /// Un fotogramma fuori schermo: tre di rincorsa (la scia della figura ha memoria), poi quello chiesto.
    /// È l'immagine che macOS tiene come sfondo sotto la finestra viva, e quella che si vede a schermo bloccato.
    func still(width: Int, height: Int, scale: Double, shrink: Double = 1, time: Double, effect: AsciiEffect = .off,
               cursorPath: ((Int) -> SIMD2<Double>?)? = nil, warmUp: Int = 3, surface: AsciiSurface = AsciiSurface(),
               pace: Double = 1, props: AsciiProps = .off, tint: AsciiTint = .standard) -> CGImage? {
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: false)
        d.usage = [.renderTarget, .shaderRead]
        d.storageMode = .shared
        guard let target = device.makeTexture(descriptor: d) else { return nil }
        let frames = max(warmUp, 1)
        for i in 0..<frames {
            guard let buffer = queue.makeCommandBuffer() else { return nil }
            encode(into: target, surface: surface, buffer: buffer, time: time - Double(frames - 1 - i) / 60, delta: 1.0 / 60,
                   scale: scale, shrink: shrink, cursor: cursorPath?(i), effect: effect, pace: pace, props: props, tint: tint)
            buffer.commit()
            if i == frames - 1 { buffer.waitUntilCompleted() }
        }
        return Self.image(from: target)
    }

    /// Quanto costa un fotogramma alla scheda grafica, in millisecondi: la media su `frames` fotogrammi a 30 al
    /// secondo, col cursore che attraversa la scena (così conta anche il campo della scia). Solo per le prove.
    func cost(width: Int, height: Int, scale: Double, frames: Int = 90, effect: AsciiEffect = .wake, pace: Double = 1,
              props: AsciiProps = .off) -> Double? {
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: false)
        d.usage = [.renderTarget]
        d.storageMode = .private
        guard let target = device.makeTexture(descriptor: d) else { return nil }
        let surface = AsciiSurface()
        var total = 0.0, counted = 0
        for i in 0..<(frames + 10) {
            guard let buffer = queue.makeCommandBuffer() else { return nil }
            let s = Double(i) / Double(frames + 10)
            encode(into: target, surface: surface, buffer: buffer, time: 40 + Double(i) / 30, delta: 1.0 / 30, scale: scale,
                   cursor: SIMD2(Double(width) * (0.2 + 0.6 * s), Double(height) * (0.3 + 0.4 * s)), effect: effect, pace: pace,
                   props: props)
            buffer.commit()
            buffer.waitUntilCompleted()
            // I primi dieci scaldano la scheda e non contano.
            if i >= 10 { total += buffer.gpuEndTime - buffer.gpuStartTime; counted += 1 }
        }
        return counted > 0 ? total / Double(counted) * 1000 : nil
    }

    /// I pixel di una tela condivisa, come immagine sRGB.
    static func image(from texture: MTLTexture) -> CGImage? {
        let width = texture.width, height = texture.height, rowBytes = width * 4
        var bytes = [UInt8](repeating: 0, count: rowBytes * height)
        texture.getBytes(&bytes, bytesPerRow: rowBytes, from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
        guard let provider = CGDataProvider(data: Data(bytes) as CFData), let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        let info = CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: rowBytes, space: space,
                       bitmapInfo: info, provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }
}
