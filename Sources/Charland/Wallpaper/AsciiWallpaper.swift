import AppKit
import Metal
import QuartzCore
import SwiftUI
import UniformTypeIdentifiers

/// Una vista che disegna una scena ASCII dal vivo: riempie la finestra sulla scrivania e fa da anteprima nelle
/// Impostazioni. Segue lo schermo con il suo `CADisplayLink` e si ferma da sola quando la finestra non si vede (coperta
/// da altre finestre, in un altro spazio, a schermo spento): uno sfondo che nessuno guarda non deve disegnare.
@MainActor
final class AsciiView: NSView {
    var effect: AsciiEffect = .wake
    /// La velocità del samurai rispetto a quella di serie: cambiarla mentre cammina non fa saltare niente.
    var pace: Double = 1
    /// Che cosa c'è lungo la strada del samurai.
    var props: AsciiProps = .off
    /// Il colore degli effetti del cursore che fanno luce.
    var tint: AsciiTint = .standard
    /// La misura in punti dello schermo di cui la vista è una miniatura (l'anteprima); `nil`: riempie il suo schermo.
    var miniatureOf: CGSize?
    /// Chiamata una volta, quando il primo fotogramma è andato a schermo.
    var onFirstFrame: (() -> Void)?
    /// Fermata da fuori (schermi spenti, sessione bloccata), qualunque cosa dica la finestra.
    var suspended = false { didSet { updateLink() } }
    /// Finché è falso la vista disegna anche se la finestra risulta coperta (sta ancora comparendo).
    var pausesWhenHidden = true { didSet { updateLink() } }
    /// Angoli tondi ritagliati dalla vista stessa (l'anteprima): un ritaglio di SwiftUI sopra uno strato Metal non
    /// è garantito.
    var cornerRadius: CGFloat = 0 {
        didSet {
            metalLayer.cornerRadius = cornerRadius
            metalLayer.cornerCurve = .continuous
            metalLayer.masksToBounds = cornerRadius > 0
        }
    }
    /// Quanti fotogrammi ha disegnato (per le prove).
    private(set) var framesDrawn = 0
    /// La scena che l'anteprima ha chiesto per ultima: un motore che finisce di compilarsi dopo che la scelta è
    /// cambiata non deve prendere il posto di quello giusto.
    var wantedScene: AsciiScene?
    /// Anche chi cammina: samurai o ragazza.
    var wantedFigure: AsciiFigure = .samurai

    var renderer: AsciiRenderer? {
        didSet {
            guard renderer !== oldValue else { return }
            metalLayer.device = renderer?.device
            updateLink()
        }
    }

    private let metalLayer = CAMetalLayer()
    private let surface = AsciiSurface()
    private var link: CADisplayLink?
    private var occlusion: NSObjectProtocol?
    private var time = AsciiWallpaper.posterTime
    private var lastStamp: CFTimeInterval = 0

    init(renderer: AsciiRenderer?) {
        self.renderer = renderer
        super.init(frame: .zero)
        metalLayer.device = renderer?.device
        metalLayer.pixelFormat = .bgra8Unorm
        metalLayer.framebufferOnly = true
        metalLayer.isOpaque = true
        // I colori degli shader sono già sRGB, come nella tavola da cui la scena è nata.
        metalLayer.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
        metalLayer.backgroundColor = CGColor(red: 0.013, green: 0.017, blue: 0.021, alpha: 1)
        wantsLayer = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) non serve") }

    override func makeBackingLayer() -> CALayer { metalLayer }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let occlusion { NotificationCenter.default.removeObserver(occlusion) }
        occlusion = nil
        link?.invalidate()
        link = nil
        guard let window else { return }
        occlusion = NotificationCenter.default.addObserver(forName: NSWindow.didChangeOcclusionStateNotification, object: window,
                                                           queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.updateLink() }
        }
        // Il collegamento della vista segue lo schermo dove sta la finestra, anche se cambia.
        let link = displayLink(target: self, selector: #selector(tick(_:)))
        // Trenta fotogrammi bastano a un passo lento e dimezzano quello che il sistema ricompone sopra lo sfondo.
        let rate = AsciiWallpaper.frameRate
        link.preferredFrameRateRange = CAFrameRateRange(minimum: rate, maximum: rate, preferred: rate)
        link.add(to: .main, forMode: .common)
        self.link = link
        updateLink()
    }

    private func updateLink() {
        guard let link else { return }
        let hidden = pausesWhenHidden && !(window?.occlusionState.contains(.visible) ?? false)
        let paused = renderer == nil || suspended || hidden
        guard link.isPaused != paused else { return }
        link.isPaused = paused
        if !paused {
            // Dopo una pausa: niente salto del tempo, niente riga tirata da dove stava il cursore.
            lastStamp = 0
            surface.forgetCursor()
        }
    }

    @objc private func tick(_ link: CADisplayLink) {
        let stamp = link.targetTimestamp
        let delta = lastStamp == 0 ? 1.0 / Double(AsciiWallpaper.frameRate) : min(max(stamp - lastStamp, 0), 0.1)
        lastStamp = stamp
        time += delta
        draw(delta: delta)
    }

    /// Un fotogramma. Lo chiama il collegamento allo schermo; le prove lo chiamano a mano (`AsciiChecks.renderPane`).
    func draw(delta: Double) {
        guard let renderer, bounds.width >= 1, bounds.height >= 1 else { return }
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        let size = CGSize(width: (bounds.width * scale).rounded(), height: (bounds.height * scale).rounded())
        if metalLayer.drawableSize != size { metalLayer.drawableSize = size }
        guard let drawable = metalLayer.nextDrawable(), let buffer = renderer.queue.makeCommandBuffer() else { return }
        let shrink = miniatureOf.map { Double(size.width / max($0.width * scale, 1)) } ?? 1
        renderer.encode(into: drawable.texture, surface: surface, buffer: buffer, time: time, delta: delta, scale: Double(scale),
                        shrink: min(shrink, 1), cursor: cursor(in: size), effect: effect, pace: pace, props: props, tint: tint)
        buffer.present(drawable)
        buffer.commit()
        framesDrawn += 1
        if framesDrawn == 1, let done = onFirstFrame {
            onFirstFrame = nil
            done()
        }
    }

    /// Dove sta il cursore sulla tela, in pixel dall'alto a sinistra. La finestra della scrivania non riceve il mouse
    /// (i clic devono arrivare alle icone): la posizione si legge a ogni fotogramma.
    private func cursor(in size: CGSize) -> SIMD2<Double>? {
        guard effect != .off, let window else { return nil }
        let point = convert(window.mouseLocationOutsideOfEventStream, from: nil)
        guard bounds.contains(point) else { return nil }
        let k = size.width / bounds.width
        return SIMD2(Double(point.x * k), Double((bounds.height - point.y) * k))
    }
}

/// Lo sfondo ASCII sulla scrivania: una finestra per schermo al livello della scrivania (come la tenda e lo sfondo
/// dal vivo: sopra lo sfondo di macOS, sotto le icone), con dentro una `AsciiView`.
///
/// macOS intanto tiene come sfondo vero un'immagine ferma della stessa scena (`stills`): è quella che si vede a
/// schermo bloccato, prima che Charland parta e in Mission Control. Il mondo riparte sempre dallo stesso istante
/// dell'immagine ferma, così la finestra viva nasce uguale a quello che c'è sotto.
@MainActor
final class AsciiWallpaper {
    static let shared = AsciiWallpaper()

    /// L'istante dell'immagine ferma, e da dove riparte il mondo.
    static let posterTime = 43.5
    /// Fotogrammi al secondo.
    static var frameRate: Float = 30

    private struct Shown {
        let window: NSWindow
        let view: AsciiView
    }

    /// Quello che le impostazioni vogliono adesso: lo legge `install`, anche quando arriva dopo la compilazione.
    private struct Wanted {
        var scene: AsciiScene
        var figure: AsciiFigure
        var effect: AsciiEffect
        var pace: Double
        var props: AsciiProps
        var tint: AsciiTint
        var allSpaces: Bool
        var here: Bool
    }

    private var shown: [String: Shown] = [:]
    /// Un motore per scena e figura: Nimbo non ha figure da scegliere, conta solo col samurai.
    private struct Look: Hashable {
        let scene: AsciiScene
        let figure: AsciiFigure
        init(_ scene: AsciiScene, _ figure: AsciiFigure) { self.scene = scene; self.figure = scene == .samurai ? figure : .samurai }
    }

    private var renderers: [Look: AsciiRenderer] = [:]
    private var loading: [Look: Task<AsciiRenderer?, Never>] = [:]
    private var wanted: Wanted?
    private var observers: [NSObjectProtocol] = []
    private var asleep = false, locked = false
    /// Schermi spenti, sessione bloccata o Risparmio energetico acceso: lo sfondo resta fermo sull'ultimo fotogramma.
    private var mustRest: Bool { asleep || locked || ProcessInfo.processInfo.isLowPowerModeEnabled }

    var isRunning: Bool { !shown.isEmpty }

    /// Il motore di una scena: si compila una volta e resta per finestre, anteprima e immagini ferme.
    func renderer(for scene: AsciiScene, figure: AsciiFigure = .samurai) async -> AsciiRenderer? {
        let look = Look(scene, figure)
        if let ready = renderers[look] { return ready }
        if let task = loading[look] { return await task.value }
        let task = Task { await AsciiRenderer(scene: look.scene, figure: look.figure) }
        loading[look] = task
        let made = await task.value
        loading[look] = nil
        renderers[look] = made
        return made
    }

    /// Mette (o toglie, con `scene` nil) lo sfondo vivo su tutti gli schermi. Si può chiamare a ogni cambio di
    /// impostazione, di schermi o di scrivania: tiene le finestre che ci sono e aggiorna solo quello che è cambiato.
    ///
    /// `here`: la scrivania dove sei è quella del disegno. Conta con «Su tutte le scrivanie» spento, quando il disegno
    /// sta in uno spazio solo: la finestra viva nasce lì e non dove capita di essere all'avvio.
    func apply(scene: AsciiScene?, figure: AsciiFigure = .samurai, effect: AsciiEffect, pace: Double = 1, props: AsciiProps = .off,
               tint: AsciiTint = .standard, allSpaces: Bool, here: Bool = true) {
        guard let scene else { stop(); return }
        let look = Look(scene, figure)
        wanted = Wanted(scene: scene, figure: look.figure, effect: effect, pace: pace, props: props, tint: tint, allSpaces: allSpaces, here: here)
        if let ready = renderers[look] { install(ready); return }
        Task {
            guard let renderer = await renderer(for: scene, figure: figure), wanted?.scene == scene, wanted?.figure == look.figure else { return }
            install(renderer)
        }
    }

    private func install(_ renderer: AsciiRenderer) {
        guard let wanted else { return }
        let effect = wanted.effect, pace = wanted.pace, props = wanted.props, tint = wanted.tint, allSpaces = wanted.allSpaces
        watch()
        let screens = NSScreen.screens
        let ids = Set(screens.map(WallpaperFiles.displayID))
        for (id, entry) in shown where !ids.contains(id) {
            entry.window.orderOut(nil)
            entry.window.close()
            shown[id] = nil
        }
        for screen in screens {
            let id = WallpaperFiles.displayID(screen)
            if let entry = shown[id] {
                // In uno spazio solo: una finestra rimasta nello spazio sbagliato si rifà in quello giusto.
                if allSpaces || entry.window.isOnActiveSpace == wanted.here {
                    entry.view.renderer = renderer
                    entry.view.effect = effect
                    entry.view.pace = pace
                    entry.view.props = props
                    entry.view.tint = tint
                    entry.window.collectionBehavior = Self.behavior(allSpaces: allSpaces)
                    if entry.window.frame != screen.frame { entry.window.setFrame(screen.frame, display: true) }
                    continue
                }
                entry.window.orderOut(nil)
                entry.window.close()
                shown[id] = nil
            }
            guard allSpaces || wanted.here else { continue }
            let view = AsciiView(renderer: renderer)
            view.effect = effect
            view.pace = pace
            view.props = props
            view.tint = tint
            view.suspended = mustRest
            // Finché compare disegna comunque: una finestra trasparente può risultare «non visibile».
            view.pausesWhenHidden = false
            let window = Self.desktopWindow(frame: screen.frame, view: view, allSpaces: allSpaces)
            shown[id] = Shown(window: window, view: view)
            window.alphaValue = 0
            window.orderFrontRegardless()
            // Sale quando ha un fotogramma: prima sotto si vede lo sfondo che c'era, mai il nero.
            view.onFirstFrame = { [weak window, weak view] in
                NSAnimationContext.runAnimationGroup({ context in
                    context.duration = 0.35
                    context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                    window?.animator().alphaValue = 1
                }, completionHandler: {
                    MainActor.assumeIsolated {
                        view?.pausesWhenHidden = true
                        // Piena: da qui il sistema sa che sotto non si vede niente e non lo ricompone a ogni fotogramma.
                        window?.isOpaque = true
                        window?.backgroundColor = .black
                    }
                })
            }
        }
    }

    /// Via lo sfondo vivo, con una dissolvenza breve su quello che c'è sotto.
    func stop() {
        wanted = nil
        let closing = shown.values.map(\.window)
        shown = [:]
        guard !closing.isEmpty else { return }
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = 0.25
            for window in closing { window.animator().alphaValue = 0 }
        }, completionHandler: {
            MainActor.assumeIsolated {
                for window in closing { window.orderOut(nil); window.close() }
            }
        })
    }

    /// Di nuovo davanti alle altre finestre dello stesso livello: la tenda che copre la ripartenza di WallpaperAgent
    /// mostra l'immagine ferma, e sopra lo sfondo vivo fermerebbe il passo per un paio di secondi.
    func raise() {
        for entry in shown.values { entry.window.orderFrontRegardless() }
    }

    /// L'immagine ferma di ogni schermo, da dare a macOS come sfondo vero.
    func stills(scene: AsciiScene, figure: AsciiFigure = .samurai, props: AsciiProps = .off) async -> [String: CGImage] {
        guard let renderer = await renderer(for: scene, figure: figure) else { return [:] }
        var out: [String: CGImage] = [:]
        for screen in NSScreen.screens {
            let scale = screen.backingScaleFactor
            let width = Int((screen.frame.width * scale).rounded()), height = Int((screen.frame.height * scale).rounded())
            if let image = renderer.still(width: width, height: height, scale: Double(scale), time: Self.posterTime, props: props) {
                out[WallpaperFiles.displayID(screen)] = image
            }
        }
        return out
    }

    // MARK: - Finestre

    private static func behavior(allSpaces: Bool) -> NSWindow.CollectionBehavior {
        // «Su tutte le scrivanie» spento: la finestra resta nello spazio dove è nata, come il disegno dato a macOS.
        allSpaces ? [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenNone] : [.stationary, .ignoresCycle, .fullScreenNone]
    }

    private static func desktopWindow(frame: NSRect, view: AsciiView, allSpaces: Bool) -> NSWindow {
        let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        // Lo stesso livello della tenda (`WallpaperCurtain`): sopra le finestre «Wallpaper», sotto le icone.
        window.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopWindow)))
        window.collectionBehavior = behavior(allSpaces: allSpaces)
        window.isOpaque = false
        window.hasShadow = false
        window.ignoresMouseEvents = true
        window.backgroundColor = .clear
        window.isReleasedWhenClosed = false
        window.animationBehavior = .none
        view.frame = NSRect(origin: .zero, size: frame.size)
        view.autoresizingMask = [.width, .height]
        window.contentView = view
        window.setFrame(frame, display: false)
        return window
    }

    // MARK: - Pause

    /// Schermi spenti, sessione bloccata, Risparmio energetico: fermi, anche se la finestra dicesse di vedersi ancora.
    private func watch() {
        guard observers.isEmpty else { return }
        let workspace = NSWorkspace.shared.notificationCenter
        let distributed = DistributedNotificationCenter.default()
        func on(_ center: NotificationCenter, _ name: Notification.Name, _ change: @escaping @MainActor (AsciiWallpaper) -> Void) {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    change(self)
                    for entry in self.shown.values { entry.view.suspended = self.mustRest }
                }
            })
        }
        on(workspace, NSWorkspace.screensDidSleepNotification) { $0.asleep = true }
        on(workspace, NSWorkspace.screensDidWakeNotification) { $0.asleep = false }
        on(workspace, NSWorkspace.sessionDidResignActiveNotification) { $0.locked = true }
        on(workspace, NSWorkspace.sessionDidBecomeActiveNotification) { $0.locked = false }
        on(distributed, Notification.Name("com.apple.screenIsLocked")) { $0.locked = true }
        on(distributed, Notification.Name("com.apple.screenIsUnlocked")) { $0.locked = false }
        // Col Risparmio energetico acceso uno sfondo che si muove sarebbe l'unica cosa a non risparmiare.
        on(.default, .NSProcessInfoPowerStateDidChange) { _ in }
    }

    /// Per le prove: quanti fotogrammi ha disegnato ogni schermo, con che scena, e se la sua finestra risulta visibile.
    var report: [(id: String, frames: Int, visible: Bool, level: Int, number: Int, scene: String)] {
        shown.map { id, entry in
            (id, entry.view.framesDrawn, entry.window.occlusionState.contains(.visible), entry.window.level.rawValue, entry.window.windowNumber,
             entry.view.renderer?.scene.rawValue ?? "nessuna")
        }
    }
}

/// Lo spazio di Mission Control dove sei: il numero che gli dà il sistema, lo stesso fra un avvio e l'altro
/// (`ManagedSpaceID` in `com.apple.spaces`), e se è una scrivania vera o un'app a schermo intero (tipo 4: lì lo
/// sfondo non c'è). Nil se il sistema non lo dice.
enum ActiveSpace {
    private typealias MainConnection = @convention(c) () -> Int32
    private typealias Active = @convention(c) (Int32) -> UInt64
    private typealias Kind = @convention(c) (Int32, UInt64) -> Int32

    @MainActor static var current: (id: Int, isDesktop: Bool)? {
        let handle = UnsafeMutableRawPointer(bitPattern: -2)
        guard let main = dlsym(handle, "CGSMainConnectionID"), let active = dlsym(handle, "CGSGetActiveSpace") else { return nil }
        let connection = unsafeBitCast(main, to: MainConnection.self)()
        guard connection != 0 else { return nil }
        let space = unsafeBitCast(active, to: Active.self)(connection)
        guard space != 0 else { return nil }
        let kind = dlsym(handle, "CGSSpaceGetType").map { unsafeBitCast($0, to: Kind.self)(connection, space) } ?? 0
        return (Int(truncatingIfNeeded: space), kind == 0)
    }
}

/// La scena dal vivo in miniatura, nell'anteprima di Impostazioni › Sfondo. Passandoci sopra col cursore l'effetto
/// si prova lì.
struct AsciiPreview: NSViewRepresentable {
    let scene: AsciiScene
    /// Chi cammina nel campo.
    var figure: AsciiFigure = .samurai
    let effect: AsciiEffect
    /// La velocità del samurai rispetto a quella di serie.
    var pace: Double = 1
    /// Che cosa c'è lungo la strada del samurai.
    var props: AsciiProps = .off
    /// Il colore degli effetti del cursore che fanno luce.
    var tint: AsciiTint = .standard
    /// La misura in punti dello schermo che l'anteprima rimpicciolisce.
    let screen: CGSize
    /// Il raggio degli angoli del riquadro dell'anteprima.
    var cornerRadius: CGFloat = 0

    func makeNSView(context: Context) -> AsciiView {
        let view = AsciiView(renderer: nil)
        update(view)
        return view
    }

    func updateNSView(_ view: AsciiView, context: Context) { update(view) }

    private func update(_ view: AsciiView) {
        view.effect = effect
        view.pace = pace
        view.props = props
        view.tint = tint
        view.miniatureOf = screen
        if view.cornerRadius != cornerRadius { view.cornerRadius = cornerRadius }
        let figure = scene == .samurai ? figure : .samurai
        view.wantedScene = scene
        view.wantedFigure = figure
        guard view.renderer?.scene != scene || view.renderer?.figure != figure else { return }
        let scene = scene
        Task { @MainActor in
            let made = await AsciiWallpaper.shared.renderer(for: scene, figure: figure)
            if view.wantedScene == scene, view.wantedFigure == figure { view.renderer = made }
        }
    }
}

/// Le prove dello sfondo ASCII da riga di comando, senza toccare le impostazioni di chi usa il Mac.
enum AsciiChecks {
    /// `Charland --render-ascii <file.png>`: un fotogramma fuori schermo. Opzioni: `--scena samurai|nimbo`,
    /// `--misura 2940x1912`, `--scala 2`, `--istante 43.5`, `--cursore wake|blot|lantern` (con un passaggio finto
    /// del cursore prima dello scatto), `--miniatura 0.25` (lo schermo intero rimpicciolito, come nell'anteprima),
    /// `--base 19` (da quale cella parte il mondo, come potenza di due: 19 è quella delle tavole), `--costo`
    /// (stampa anche quanti millisecondi di scheda grafica costa un fotogramma a quella misura), `--passo 1.5` (la
    /// velocità del samurai rispetto a quella di serie). Con `--fotogrammi 60` scrive una sequenza a 30 al secondo
    /// (il nome deve contenere `%04d`), con `--ritaglio x,y,l,a` solo quel pezzo: serve a guardare il passo;
    /// `--passo2 2` cambia la velocità a metà sequenza (il mondo e il piede non devono saltare).
    /// `--oggetti ciliegi|casette|tutti` mette le cose lungo la strada, `--personaggio ragazza` fa camminare la ragazza.
    @MainActor
    static func render(to path: String, arguments: [String]) async -> Bool {
        func value(_ name: String) -> String? { arguments.firstIndex(of: name).flatMap { arguments.indices.contains($0 + 1) ? arguments[$0 + 1] : nil } }
        let scene = value("--scena").flatMap(AsciiScene.init(rawValue:)) ?? .samurai
        var width = 2940, height = 1912
        if let m = value("--misura")?.split(separator: "x").compactMap({ Int($0) }), m.count == 2 { width = m[0]; height = m[1] }
        let scale = value("--scala").flatMap(Double.init) ?? 2
        let time = value("--istante").flatMap(Double.init) ?? AsciiWallpaper.posterTime
        let effect = value("--cursore").flatMap(AsciiEffect.init(rawValue:)) ?? .off
        let tint = value("--colore").flatMap(AsciiTint.init(rawValue:)) ?? .standard
        let shrink = min(value("--miniatura").flatMap(Double.init) ?? 1, 1)
        if shrink < 1 { width = Int((Double(width) * shrink).rounded()); height = Int((Double(height) * shrink).rounded()) }
        let start = Date()
        let figure: AsciiFigure = value("--personaggio") == "ragazza" ? .girl : .samurai
        guard let renderer = await AsciiRenderer(scene: scene, figure: figure) else { print("Gli shader non si compilano"); return false }
        // `--sfasa <secondi>`: solo il tempo degli shader, per provare il suo giro a mondo fermo.
        renderer.shaderTimeShift = value("--sfasa").flatMap(Double.init) ?? 0
        if let base = value("--base").flatMap(Int.init), (8...30).contains(base) { renderer.worldBase = 1 << Int32(base) }
        let ready = Int(Date().timeIntervalSince(start) * 1000)
        // `--giro`: il cursore non si ferma, gira a otto attorno alla figura (per vedere l'effetto in movimento)
        let loop = arguments.contains("--giro")
        let path_: ((Int) -> SIMD2<Double>?)? = effect == .off ? nil : { i in
            if loop {
                let a = Double(i) / 30 * 0.9
                return SIMD2(Double(width) * (0.50 + 0.22 * sin(a)), Double(height) * (0.66 + 0.12 * sin(2 * a)))
            }
            let s = min(Double(i) / 92, 1), e = s * s * (3 - 2 * s)
            return SIMD2(Double(width) * (0.12 + 0.36 * e), Double(height) * (0.80 - 0.30 * sin(e * 2.6) - 0.10 * e))
        }
        let pace = value("--passo").flatMap(Double.init) ?? 1
        let pace2 = value("--passo2").flatMap(Double.init) ?? pace
        let props: AsciiProps = switch value("--oggetti") {
        case "ciliegi": .sakura
        case "casette": .houses
        case "tutti": .both
        default: .off
        }
        if let count = value("--fotogrammi").flatMap(Int.init), count > 0 {
            let crop = value("--ritaglio")?.split(separator: ",").compactMap { Double($0) }
            let surface = AsciiSurface()
            // mezzo secondo di rincorsa (meno di un secondo: oltre, il passo riparte da capo), poi i fotogrammi
            _ = renderer.still(width: width, height: height, scale: scale, shrink: shrink, time: time - 0.5, effect: effect, warmUp: 30,
                               surface: surface, pace: pace, props: props)
            for i in 0..<count {
                guard var image = renderer.still(width: width, height: height, scale: scale, shrink: shrink, time: time + Double(i) / 30,
                                                 effect: effect, cursorPath: path_.map { p in { _ in p(i) } }, warmUp: 1,
                                                 surface: surface, pace: i < count / 2 ? pace : pace2, props: props, tint: tint) else { return false }
                if let crop, crop.count == 4, let part = image.cropping(to: CGRect(x: crop[0], y: crop[1], width: crop[2], height: crop[3])) { image = part }
                let url = URL(fileURLWithPath: String(format: path, i))
                guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else { return false }
                CGImageDestinationAddImage(dest, image, nil)
                guard CGImageDestinationFinalize(dest) else { return false }
            }
            print("Scena \(scene.rawValue): \(count) fotogrammi, passo \(pace)")
            return true
        }
        guard let image = renderer.still(width: width, height: height, scale: scale, shrink: shrink, time: time, effect: effect, cursorPath: path_,
                                         warmUp: effect == .off ? 3 : 100, pace: pace, props: props, tint: tint) else { print("Disegno fallito"); return false }
        let out = URL(fileURLWithPath: path)
        // Con un nome `.heic` scrive come il file dato a macOS (`WallpaperFiles.write`).
        let heic = out.pathExtension.lowercased() == "heic"
        guard let dest = CGImageDestinationCreateWithURL(out as CFURL, (heic ? UTType.heic : UTType.png).identifier as CFString, 1, nil) else { return false }
        CGImageDestinationAddImage(dest, image, heic ? [kCGImageDestinationLossyCompressionQuality: 0.9] as CFDictionary : nil)
        guard CGImageDestinationFinalize(dest) else { return false }
        print("Scena \(scene.rawValue): \(width) x \(height), shader pronti in \(ready) ms -> \(out.path)")
        if arguments.contains("--costo"), shrink == 1, let ms = renderer.cost(width: width, height: height, scale: scale, effect: effect == .off ? .wake : effect, pace: pace, props: props) {
            print("Scheda grafica: \(String(format: "%.2f", ms)) ms a fotogramma")
        }
        return true
    }

    /// `Charland --render-pannello-ascii <file.png> -wallpaperEnabled NO -wallpaperKind ascii`: Impostazioni › Sfondo
    /// con la sezione ASCII, disegnato fuori schermo. Vuole lo sfondo spento per questa esecuzione (i due argomenti
    /// valgono solo per lei, non si salvano): con lo sfondo acceso il pannello toccherebbe la scrivania vera.
    @MainActor
    static func renderPane(to path: String) -> Bool {
        guard !UserDefaults.standard.bool(forKey: "wallpaperEnabled") else {
            print("Va lanciato con -wallpaperEnabled NO: così la prova non tocca lo sfondo vero")
            return false
        }
        let host = NSHostingView(rootView: WallpaperPane().frame(width: 640, height: 760))
        host.frame = NSRect(x: 0, y: 0, width: 640, height: 760)
        let window = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.6))
        // L'anteprima viva è uno strato Metal, che questo scatto non prende: si contano i suoi fotogrammi.
        func find(_ view: NSView) -> AsciiView? { (view as? AsciiView) ?? view.subviews.lazy.compactMap(find).first }
        if let preview = find(host) {
            // Il motore arriva appena compilato; la finestra di prova non è su nessuno schermo, quindi il suo
            // collegamento non batte: i fotogrammi si chiedono a mano.
            RunLoop.main.run(until: Date().addingTimeInterval(1.5))
            let before = preview.framesDrawn
            for _ in 0..<5 { preview.draw(delta: 1.0 / 30) }
            print("Anteprima viva: \(Int(preview.bounds.width)) x \(Int(preview.bounds.height)) punti, motore \(preview.renderer == nil ? "assente" : "pronto"), \(preview.framesDrawn - before) fotogrammi su 5 chiesti")
        } else {
            print("Anteprima viva: non c'è")
        }
        guard let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return false }
        host.cacheDisplay(in: host.bounds, to: bitmap)
        guard let data = bitmap.representation(using: .png, properties: [:]) else { return false }
        do { try data.write(to: URL(fileURLWithPath: path)) } catch { return false }
        print("Pannello -> \(path)")
        return true
    }

    /// `Charland --prova-cambio-ascii`: il cambio di scena a motore acceso, fuori schermo e senza toccare le
    /// impostazioni. Un'anteprima come quella del pannello passa da una scena all'altra: la prima volta due cambi
    /// di fila mentre i motori si compilano ancora (deve restare l'ultima scelta, `--scena`), poi avanti e indietro;
    /// ogni volta deve avere il motore della scena chiesta e disegnare. Alla fine una tela già usata dal samurai
    /// passa a Nimbo e deve dare lo stesso fotogramma di una tela nuova. Nel campo anche il cambio di figura, dal samurai
    /// alla ragazza e ritorno.
    @MainActor
    static func switchScenes(arguments: [String]) async -> Bool {
        final class Choice: ObservableObject {
            @Published var scene = AsciiScene.samurai
            @Published var figure = AsciiFigure.samurai
        }
        struct Host: View {
            @ObservedObject var choice: Choice
            var body: some View {
                AsciiPreview(scene: choice.scene, figure: choice.figure, effect: .wake, screen: CGSize(width: 1470, height: 956))
            }
        }
        let last = arguments.firstIndex(of: "--scena").flatMap { arguments.indices.contains($0 + 1) ? AsciiScene(rawValue: arguments[$0 + 1]) : nil } ?? .samurai
        let other = AsciiScene.allCases.first { $0 != last } ?? last
        let choice = Choice()
        choice.scene = other
        let host = NSHostingView(rootView: Host(choice: choice).frame(width: 417, height: 270))
        host.frame = NSRect(x: 0, y: 0, width: 417, height: 270)
        let window = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        func find(_ view: NSView) -> AsciiView? { (view as? AsciiView) ?? view.subviews.lazy.compactMap(find).first }
        guard let preview = find(host) else { print("Anteprima: non c'è"); return false }
        var good = true
        // La finestra di prova non è su nessuno schermo: i fotogrammi si chiedono a mano.
        func settle(_ scene: AsciiScene, _ label: String, figure: AsciiFigure = .samurai) async {
            host.layoutSubtreeIfNeeded()
            for _ in 0..<40 where preview.renderer?.scene != scene || preview.renderer?.figure != figure {
                try? await Task.sleep(for: .milliseconds(100))
            }
            try? await Task.sleep(for: .milliseconds(400))
            let before = preview.framesDrawn
            for _ in 0..<3 { preview.draw(delta: 1.0 / 30) }
            let ok = preview.renderer?.scene == scene && preview.renderer?.figure == figure && preview.framesDrawn - before == 3
            good = good && ok
            let asked = scene.rawValue + (figure == .samurai ? "" : " (\(figure.rawValue))")
            let engine = (preview.renderer?.scene.rawValue ?? "assente") + (preview.renderer.map { $0.figure == .samurai ? "" : " (\($0.figure.rawValue))" } ?? "")
            print("\(label): chiesta \(asked), motore \(engine), \(preview.framesDrawn - before) fotogrammi su 3\(ok ? "" : "  SBAGLIATO")")
        }
        choice.scene = last
        await settle(last, "Due cambi di fila a motori freddi")
        for scene in [other, last, other] {
            choice.scene = scene
            await settle(scene, "Cambio")
        }
        choice.scene = .samurai
        for figure in [AsciiFigure.girl, .samurai, .girl] {
            choice.figure = figure
            await settle(.samurai, "Figura", figure: figure)
        }
        choice.figure = .samurai
        await settle(.samurai, "Figura")
        guard let samurai = await AsciiWallpaper.shared.renderer(for: .samurai), let nimbo = await AsciiWallpaper.shared.renderer(for: .nimbo) else { return false }
        let used = AsciiSurface()
        _ = samurai.still(width: 1470, height: 956, scale: 1, time: 43.5, effect: .wake, warmUp: 30, surface: used)
        func bytes(_ image: CGImage?) -> Data? { image?.dataProvider?.data as Data? }
        let reused = bytes(nimbo.still(width: 1470, height: 956, scale: 1, time: 43.5, surface: used))
        let fresh = bytes(nimbo.still(width: 1470, height: 956, scale: 1, time: 43.5))
        let same = reused != nil && reused == fresh
        good = good && same
        print("Tela del samurai passata a Nimbo: \(same ? "uguale a una tela nuova" : "DIVERSA da una tela nuova")")
        return good
    }

    /// `Charland --prova-ascii [secondi]`: lo sfondo vivo sulla scrivania per qualche secondo (6 di serie), poi via.
    /// Stampa ogni secondo i fotogrammi disegnati e se la finestra risulta visibile: coperta da altre finestre deve
    /// fermarsi. Prima dice in che spazio sei: a schermo intero la scrivania non si vede e zero fotogrammi è giusto.
    /// Opzioni: `--scena`, `--cursore`, `--tutte` (la finestra su tutte le scrivanie, come con l'interruttore), `--copri` (dal terzo al quinto secondo una finestra nera subito
    /// sopra lo sfondo, sotto le icone e tutte le altre finestre: i fotogrammi devono andare a zero), `--poi <scena>`
    /// (a metà cambia scena, come dal pannello a sfondo acceso: stessa finestra, i fotogrammi continuano).
    @MainActor
    static func live(seconds: Double, arguments: [String]) async {
        func value(_ name: String) -> String? { arguments.firstIndex(of: name).flatMap { arguments.indices.contains($0 + 1) ? arguments[$0 + 1] : nil } }
        let scene = value("--scena").flatMap(AsciiScene.init(rawValue:)) ?? .samurai
        let effect = value("--cursore").flatMap(AsciiEffect.init(rawValue:)) ?? .wake
        if let rate = value("--cadenza").flatMap(Float.init) { AsciiWallpaper.frameRate = rate }
        if let space = ActiveSpace.current {
            print("Spazio \(space.id): \(space.isDesktop ? "una scrivania" : "un'app a schermo intero, lo sfondo non si vede")")
        }
        AsciiWallpaper.shared.apply(scene: scene, effect: effect, allSpaces: arguments.contains("--tutte"))
        var before: [String: Int] = [:]
        var covers: [NSWindow] = []
        let then = value("--poi").flatMap(AsciiScene.init(rawValue:))
        for second in 1...max(Int(seconds), 1) {
            if let then, second == max(Int(seconds), 1) / 2 + 1 {
                AsciiWallpaper.shared.apply(scene: then, effect: effect, allSpaces: arguments.contains("--tutte"))
            }
            if arguments.contains("--copri") {
                if second == 3 {
                    for screen in NSScreen.screens {
                        let cover = NSWindow(contentRect: screen.frame, styleMask: .borderless, backing: .buffered, defer: false)
                        cover.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopWindow)) + 1)
                        cover.collectionBehavior = [.stationary, .ignoresCycle, .fullScreenNone]
                        cover.isOpaque = true
                        cover.backgroundColor = .black
                        cover.ignoresMouseEvents = true
                        cover.isReleasedWhenClosed = false
                        cover.orderFrontRegardless()
                        covers.append(cover)
                    }
                } else if second == 6 {
                    for cover in covers { cover.orderOut(nil); cover.close() }
                    covers = []
                }
            }
            try? await Task.sleep(for: .seconds(1))
            for entry in AsciiWallpaper.shared.report {
                print("\(second) s  schermo \(entry.id.prefix(8))  \(entry.scene)  +\(entry.frames - (before[entry.id] ?? 0)) fotogrammi  visibile \(entry.visible ? "sì" : "no")  livello \(entry.level)  finestra \(entry.number)")
                before[entry.id] = entry.frames
            }
        }
        AsciiWallpaper.shared.stop()
        try? await Task.sleep(for: .milliseconds(400))
    }
}
