import AppKit
import SwiftUI
import Vision
import CoreImage
import ImageIO

/// L'effetto profondità e l'orologio espandibile sul blocco, come su iPhone (carpa, 21 dicembre 2026: «come su iPhone i
/// wallpaper possano avere il depth effect, nella lockscreen il numero dell'orologio sia espandibile»).
/// Studio e misure: `Design/blocco/profondita/Studio.md` nella cartella di Charland.
///
/// Il blocco di macOS è una finestra sola (sfondo, orologio e accesso insieme) e Charland può stare solo sopra tutto.
/// Così, a copertina chiusa, disegna tre strati sopra il blocco:
/// 1. una toppa di sfondo sopra l'orologio e la data di macOS, presa dallo stesso file che macOS mostra, alla stessa
///    scala e nello stesso punto, coi bordi sfumati: l'orologio di sistema sparisce e non si vede dove finisce la toppa;
/// 2. la data e l'orologio di Charland, nel vetro e nel posto di quello di macOS (`LockClock`), con le cifre che si
///    allungano grazie all'asse `HGHT` del carattere di Apple (`LockClockFace.font(size:height:)`);
/// 3. il soggetto, ritagliato da Vision dallo stesso file, solo dove passa sopra le cifre: fuori dalle cifre restano i
///    pixel di macOS, quindi non c'è niente da far combaciare. La data non viene mai coperta.
///
/// Funziona solo con uno sfondo fermo (una sola immagine, messa a riempire lo schermo) sullo schermo principale, e solo
/// se in macOS l'orologio grande è acceso. Altrimenti resta l'orologio di macOS.
@MainActor @Observable
final class LockDepth {
    static let shared = LockDepth()

    enum Status: Error, Equatable {
        /// Né profondità né orologio espandibile.
        case off
        case working
        /// Pronto, col soggetto.
        case ready
        /// Pronto, ma nello sfondo Vision non trova un soggetto: c'è solo l'orologio espandibile.
        case noSubject
        /// Lo sfondo non è una foto ferma (dinamico, aereo, a più immagini) o non si legge.
        case noPhoto
        /// Lo sfondo non è messo a riempire lo schermo.
        case notFilled
        /// In macOS l'orologio grande sul blocco è spento.
        case noClock
    }

    private(set) var status: Status = .off
    /// La scena pronta per lo schermo principale.
    private(set) var scene: LockDepthScene?
    /// Quando la scena cambia (pronta, tolta): `LockScreen` ricalcola l'orologio.
    @ObservationIgnored var onChange: (() -> Void)?
    @ObservationIgnored private var job: (key: String, task: Task<Void, Never>)?

    private init() {}

    /// Le impostazioni vogliono l'orologio di Charland.
    var wanted: Bool {
        let s = LockSettings.shared
        return Features.shared.lockScreen && (s.depthEffect || s.clockTall)
    }

    /// La scena c'è, per uno schermo di queste misure, e va mostrata.
    func ready(for size: CGSize) -> Bool {
        guard wanted, let scene, scene.size == size else { return false }
        return status == .ready || status == .noSubject
    }

    /// Per le prove: una scena fatta da un file qualsiasi, senza guardare la scrivania. Fissata (`pinned`), `prepare`
    /// non la sostituisce con lo sfondo vero.
    func use(_ scene: LockDepthScene, pinned: Bool = false) {
        job?.task.cancel(); job = nil
        self.scene = scene
        self.pinned = pinned
        status = scene.subject == nil ? .noSubject : .ready
    }
    @ObservationIgnored private var pinned = false

    /// Acceso o spento l'effetto o l'orologio espandibile: la scena si fa o si toglie.
    func settingsChanged() {
        prepare()
        onChange?()
    }

    /// Charland ha messo uno sfondo nuovo: la scena si rifà un attimo dopo, una volta sola anche se gli sfondi arrivano
    /// uno dietro l'altro (un effetto ridisegnato più volte), quando macOS lo dà per messo.
    @ObservationIgnored private var soon: Task<Void, Never>?
    func prepareSoon() {
        soon?.cancel()
        soon = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1.5))
            guard !Task.isCancelled else { return }
            self?.prepare()
        }
    }

    /// Cambiata solo l'altezza (anche a ogni passo del trascinamento nell'anteprima): la scena resta quella.
    func choiceChanged() {
        onChange?()
    }

    // MARK: Lo sfondo del blocco

    struct Source {
        var url: URL
        var key: String
    }

    /// Lo sfondo che macOS mostra sul blocco: quello della scrivania dello schermo principale.
    static func source(for screen: NSScreen) -> Result<Source, Status> {
        // «Mostra l'orologio in formato grande» in Impostazioni di Sistema (sul salvaschermo e sul blocco, solo sul
        // blocco, mai): per il blocco macOS 27 tiene `UsesLargeDateTime` in `com.apple.loginwindow` (che manca finché
        // non si cambia, e allora vale sì); `showClock` di `com.apple.screensaver` è quello del salvaschermo. Letto dalle
        // chiavi che scrive il pannello Sfondo, 21 dicembre 2026. Spento: macOS non lo mette e Charland non lo rimette
        if let shown = CFPreferencesCopyAppValue("UsesLargeDateTime" as CFString, "com.apple.loginwindow" as CFString) as? NSNumber,
           !shown.boolValue { return .failure(.noClock) }
        guard let url = NSWorkspace.shared.desktopImageURL(for: screen), url.isFileURL else { return .failure(.noPhoto) }
        let options = NSWorkspace.shared.desktopImageOptions(for: screen) ?? [:]
        let scaling = (options[.imageScaling] as? NSNumber)?.uintValue ?? NSImageScaling.scaleProportionallyUpOrDown.rawValue
        let clipping = (options[.allowClipping] as? NSNumber)?.boolValue ?? true
        guard scaling == NSImageScaling.scaleProportionallyUpOrDown.rawValue, clipping else { return .failure(.notFilled) }
        let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
        let stamp = values?.contentModificationDate?.timeIntervalSince1970 ?? 0
        let size = screen.frame.size, scale = screen.backingScaleFactor
        let key = "\(LockDepthMaker.version)|\(url.path)|\(stamp)|\(values?.fileSize ?? 0)|\(Int(size.width))x\(Int(size.height))@\(scale)"
        return .success(Source(url: url, key: key))
    }

    /// Prepara la scena, se serve: subito se è già in memoria, se no dal ritaglio salvato o da Vision, fuori dal thread
    /// principale. Si chiama all'avvio, a ogni blocco e sblocco e quando cambiano le impostazioni.
    func prepare(screen: NSScreen? = NSScreen.screens.first) {
        Self.refreshFont()
        if pinned { return }
        guard wanted, let screen else {
            job?.task.cancel(); job = nil
            if status != .off { status = .off }
            if scene != nil { scene = nil }
            return
        }
        let source: Source
        switch Self.source(for: screen) {
        case .failure(let reason):
            job?.task.cancel(); job = nil
            scene = nil
            status = reason
            onChange?()
            return
        case .success(let found): source = found
        }
        let size = screen.frame.size, scale = screen.backingScaleFactor
        // la toppa dipende anche dal carattere e dal peso dell'orologio di macOS e dalla lingua della data
        let plate = Self.plateRect(size, scale: scale)
        let px = LockDepthMaker.pixels(plate, scale)
        let key = "\(source.key)|\(Int(px.minX)),\(Int(px.minY)),\(Int(px.width)),\(Int(px.height))"
        // il soggetto serve solo all'effetto profondità: con il solo orologio espandibile niente Vision (tempo e memoria
        // per un ritaglio che nessuno guarda). Una scena che il soggetto ce l'ha già va bene anche a effetto spento
        let cut = LockSettings.shared.depthEffect
        if let scene, scene.key == key, scene.cut || !cut {
            // lo sfondo è tornato quello della scena: un lavoro partito per un altro sfondo non deve arrivare dopo e
            // rimettere la scena sbagliata
            job?.task.cancel(); job = nil
            let ready: Status = scene.subject == nil ? .noSubject : .ready
            if status != ready { status = ready; onChange?() }
            return
        }
        let jobKey = "\(key)|\(cut)"
        if let job, job.key == jobKey { return }
        job?.task.cancel()
        // effetto acceso su un orologio che c'è già: l'orologio e l'anteprima restano, il soggetto arriva quando è pronto
        status = scene?.key == key ? .ready : .working
        let task = Task { [weak self] in
            // il lavoro staccato non sente l'annullamento di chi lo aspetta: glielo si passa, così `make` si ferma
            let worker = Task.detached(priority: .utility) {
                LockDepthMaker.make(url: source.url, key: key, maskKey: source.key, size: size, scale: scale, plateRect: plate,
                                    subjectRect: LockDepthScene.subjectRect(size, plate: plate), cut: cut)
            }
            let made = await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
            guard !Task.isCancelled, let self, self.job?.key == jobKey else { return }
            self.job = nil
            switch made {
            case .success(let scene):
                self.scene = scene
                self.status = scene.subject == nil ? .noSubject : .ready
            case .failure(let reason):
                self.scene = nil
                self.status = reason
            }
            self.onChange?()
        }
        job = (jobKey, task)
    }

    /// Dove sta la toppa: copre l'orologio di macOS (col carattere e il peso scelti, sull'ora più larga) e la data (il
    /// giorno più lungo dell'anno nella lingua di adesso), con margine e sfumatura. Misurato il 21 dicembre 2026: col peso
    /// al massimo le cifre di New York arrivano a 251 punti dal centro su 1107, quelle di carpa (Morbido, 314) a 191.
    /// I bordi cadono su pixel interi dello schermo: a mezzo pixel la toppa si ridisegna spostata di una frazione e non
    /// combacia più con lo sfondo (misurato con New York al peso massimo: differenza fino a 58 su 255, poi 1).
    private static var plates: (key: String, rect: CGRect)?
    static func plateRect(_ size: CGSize, scale: CGFloat) -> CGRect {
        refreshFont()
        let key = "\(fontIdentity)|\(size.width)x\(size.height)@\(scale)|\(Locale.current.identifier)"
        if let plates, plates.key == key { return plates.rect }
        let h = size.height / 1107, feather = LockDepthScene.feather(size), margin = 18 * h
        let clock = LockClockFace.font(size: clockSize(size))
        var half: CGFloat = 0, below: CGFloat = 0
        for text in ["00:00", "20:08", "23:59", "12:58", "10:11", "8:08", "0:00"] {
            let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [.font: clock]))
            let advance = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
            let ink = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)
            half = max(half, advance / 2 - ink.minX, ink.maxX - advance / 2)
            below = max(below, -ink.minY)
        }
        let date = NSFont.systemFont(ofSize: 31 * h, weight: .medium)
        let calendar = Calendar.current, year = calendar.component(.year, from: Date())
        for month in 1...12 {
            for day in 22...28 {
                guard let when = calendar.date(from: DateComponents(year: year, month: month, day: day)) else { continue }
                let width = NSAttributedString(string: LockClockFace.day(when), attributes: [.font: date]).size().width
                half = max(half, width / 2)
            }
        }
        let wide = min(size.width / 2, max(260 * h, half + margin + feather))
        let bottom = min(size.height, max(330 * h, baseline(size) + below + margin + feather))
        func snap(_ value: CGFloat) -> CGFloat { (value * scale).rounded() / scale }
        let left = snap(size.width / 2 - wide), right = snap(size.width / 2 + wide), top = snap(46 * h)
        let rect = CGRect(x: left, y: top, width: right - left, height: snap(bottom) - top)
        plates = (key, rect)
        return rect
    }

    // MARK: Misure dell'orologio

    /// Le misure dell'orologio di macOS (`LockClock`): corpo 155 punti e linea di base a 263 su uno schermo alto 1107.
    static func clockSize(_ size: CGSize) -> CGFloat { 155 * size.height / 1107 }
    static func baseline(_ size: CGSize) -> CGFloat { 263 * size.height / 1107 }

    private static var bottoms: [Int: CGFloat] = [:]
    private static var bottomsFont = ""
    /// Carattere e peso dell'orologio scelti in macOS, letti una volta per blocco (`refreshFont`): `digitsBottom` lo
    /// chiede la disposizione a ogni fotogramma, e rileggere le preferenze di sistema ogni volta costa.
    private static var fontIdentity = ""
    static func refreshFont() { fontIdentity = "\(LockClockFace.identifier)|\(LockClockFace.weight)|\(LockClockFace.canStretch)" }

    /// Quanto si ingrandisce l'orologio allungandosi. Nel video di riferimento (e su iPhone) le cifre alte sono anche
    /// più grandi di quelle di macOS, circa 1,8 volte (larghe 600 punti contro 330, stimato su un fotogramma del video il 21 dicembre 2026), e
    /// così restano piene; allungate e basta, col peso leggero, diventano stecchini. Cresce con l'altezza fino a
    /// `autoMax`, poi resta.
    nonisolated static let grow = 0.8
    /// Su uno schermo stretto (un monitor in verticale) si ingrandisce meno: le cifre stanno nel 90% della larghezza.
    static func magnification(_ size: CGSize, height: Double) -> CGFloat {
        guard LockClockFace.canStretch else { return 1 }
        let room = max(1, min(1 + grow, size.width * 0.45 / clockMeasures(size).half))
        return 1 + (room - 1) * min(1, max(0, (height - 100) / (autoMax - 100)))
    }

    /// Le cifre di macOS: quanto sta sopra la linea di base l'inchiostro (la cima, che resta ferma sotto la data) e
    /// quanto è larga mezza ora, sulla più larga.
    private static var measures: (key: String, top: CGFloat, half: CGFloat)?
    private static func clockMeasures(_ size: CGSize) -> (top: CGFloat, half: CGFloat) {
        if fontIdentity.isEmpty { refreshFont() }
        let key = "\(fontIdentity)|\(size.height)"
        if let measures, measures.key == key { return (measures.top, measures.half) }
        let clock = LockClockFace.font(size: clockSize(size))
        var half: CGFloat = 1
        for text in ["00:00", "20:08", "23:59", "12:58", "10:11"] {
            let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [.font: clock]))
            let advance = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
            let ink = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)
            half = max(half, advance / 2 - ink.minX, ink.maxX - advance / 2)
        }
        let top = baseline(size) - digitsTop(size: size)
        measures = (key, top, half)
        return (top, half)
    }

    /// Corpo e linea di base delle cifre a `height`: ingrandite attorno alla loro cima, che resta dov'è in macOS.
    static func metrics(_ size: CGSize, height: Double) -> (font: CGFloat, baseline: CGFloat) {
        let m = magnification(size, height: height)
        guard m != 1 else { return (clockSize(size), baseline(size)) }
        return (clockSize(size) * m, baseline(size) + (m - 1) * clockMeasures(size).top)
    }

    /// Dove finisce in basso l'inchiostro delle cifre allungate a `height`, in punti dall'alto. Sulle dieci cifre, così
    /// non cambia col minuto.
    static func digitsBottom(size: CGSize, height: Double) -> CGFloat {
        if fontIdentity.isEmpty { refreshFont() }
        // anche la larghezza: su uno schermo stretto l'orologio si ingrandisce meno
        let font = "\(fontIdentity)|\(size.width)x\(size.height)"
        if font != bottomsFont { bottoms = [:]; bottomsFont = font }
        // a passi di un quarto, e tutto misurato al passo: corpo, linea di base e allungamento dalla stessa altezza
        let key = Int((height * 4).rounded()), step = Double(key) / 4
        let m = metrics(size, height: step)
        if let below = bottoms[key] { return m.baseline + below }
        let ct = LockClockFace.font(size: m.font, height: LockClockFace.canStretch ? step : 100)
        var characters = Array("0123456789".utf16), glyphs = [CGGlyph](repeating: 0, count: 10)
        CTFontGetGlyphsForCharacters(ct, &characters, &glyphs, 10)
        var rects = [CGRect](repeating: .zero, count: 10)
        CTFontGetBoundingRectsForGlyphs(ct, .horizontal, glyphs, &rects, 10)
        let below = -(rects.map(\.minY).min() ?? 0)
        if bottoms.count > 4000 { bottoms = [:] }
        bottoms[key] = below
        return m.baseline + below
    }

    /// Dove comincia in alto l'inchiostro delle cifre (non cambia con l'altezza: le cifre scendono).
    static func digitsTop(size: CGSize) -> CGFloat {
        let ct = LockClockFace.font(size: clockSize(size), height: 100)
        var characters = Array("0123456789".utf16), glyphs = [CGGlyph](repeating: 0, count: 10)
        CTFontGetGlyphsForCharacters(ct, &characters, &glyphs, 10)
        var rects = [CGRect](repeating: .zero, count: 10)
        CTFontGetBoundingRectsForGlyphs(ct, .horizontal, glyphs, &rects, 10)
        return baseline(size) - (rects.map(\.maxY).max() ?? 0)
    }

    /// Fin dove possono scendere le cifre: sopra la fila dei segni, che sta sopra il lettore (o l'accesso).
    static func limit(_ L: LockLayout, present: Bool, signs: Bool) -> CGFloat {
        let floor = present || signs ? L.card.minY - 34 : L.avatarTop - 40 * L.h
        return floor - (signs ? 51 * L.h + 23 * L.signScale : 0)
    }

    // MARK: Quanto si allunga

    struct Choice: Equatable {
        /// L'altezza delle cifre (asse `HGHT`).
        var height: Double
        /// Il soggetto sta davanti.
        var front: Bool
    }

    /// Quanto possono essere coperte le cifre dal soggetto: tutte insieme e la più coperta (la regola di iPhone: l'ora si legge).
    nonisolated static let maxHidden = 0.25, maxHiddenDigit = 0.5
    /// Fin dove si allungano da sole: le proporzioni di iPhone e del video di riferimento (cifre alte circa 3,5 volte
    /// la loro larghezza, stimato sul video il 21 dicembre 2026), ed è lì che hanno finito di ingrandirsi (`grow`). Più in là,
    /// col peso leggero, diventano stecchini; tirando a mano nell'anteprima si può andare oltre.
    nonisolated static let autoMax = 240.0

    /// L'ultima scelta: si rifà solo se cambia qualcosa (l'ora, il posto, le impostazioni, lo sfondo). Misurata il 21
    /// dicembre 2026: da 12 a 40 ms senza, e si chiede a ogni minuto e a ogni ridisegno dell'anteprima.
    @ObservationIgnored private var chosen: (key: String, choice: Choice)?

    /// L'altezza delle cifre e se il soggetto sta davanti, per l'ora `text` su uno schermo `size`, con le cifre che non
    /// scendono oltre `limit`.
    func choose(text: String, size: CGSize, limit: CGFloat) -> Choice {
        let s = LockSettings.shared
        let key = "\(text)|\(size.width)x\(size.height)|\(limit)|\(s.depthEffect)|\(s.clockTall)|\(s.clockAuto)|\(s.clockHeight)|\(scene?.key ?? "")|\(scene?.cut ?? false)|\(Self.fontIdentity)"
        if let chosen, chosen.key == key { return chosen.choice }
        let choice = compute(text: text, size: size, limit: limit)
        chosen = (key, choice)
        return choice
    }

    /// L'altezza più grande a cui le cifre non scendono oltre `limit` (100 se il carattere non si allunga).
    static func maxHeight(size: CGSize, limit: CGFloat) -> Double {
        guard LockClockFace.canStretch else { return 100 }
        if fontIdentity.isEmpty { refreshFont() }
        let key = "\(size.width)x\(size.height)|\(limit)|\(fontIdentity)"
        if let reach = reaches[key] { return reach }
        var lo = 100.0, hi = 500.0
        if digitsBottom(size: size, height: hi) <= limit { lo = hi } else {
            for _ in 0..<14 { let mid = (lo + hi) / 2; if digitsBottom(size: size, height: mid) <= limit { lo = mid } else { hi = mid } }
        }
        if reaches.count > 32 { reaches.removeAll() }
        reaches[key] = lo
        return lo
    }
    private static var reaches: [String: Double] = [:]

    /// L'altezza scelta a mano: `clockHeight` va da 0 (le cifre di macOS) a 1 (fin dove ci stanno), così tutta la corsa
    /// del cursore e della maniglia cambia qualcosa. Fino al 21 dicembre 2026 andava da 100 a 500 e oltre 236 (dove le
    /// cifre arrivano al limite su un MacBook Air 15) non cambiava più niente: mezza corsa a vuoto. Conta dove finiscono
    /// le cifre, non l'asse: a metà corsa sono a metà strada (allungandosi si ingrandiscono, e sull'asse andrebbero
    /// sempre più veloci verso la fine).
    static func manualHeight(_ fraction: Double, maxH: Double, size: CGSize) -> Double {
        guard maxH > 100 else { return 100 }
        let f = min(1, max(0, fraction))
        if f <= 0 { return 100 }
        if f >= 1 { return maxH }
        let low = digitsBottom(size: size, height: 100), high = digitsBottom(size: size, height: maxH)
        return height(reaching: low + (high - low) * f, size: size, maxH: maxH)
    }
    static func fraction(of height: Double, maxH: Double, size: CGSize) -> Double {
        guard maxH > 100 else { return 0 }
        let low = digitsBottom(size: size, height: 100), high = digitsBottom(size: size, height: maxH)
        return high > low ? min(1, max(0, (digitsBottom(size: size, height: height) - low) / (high - low))) : 0
    }
    /// L'altezza a cui le cifre finiscono a `bottom` (fra 100 e `maxH`).
    static func height(reaching bottom: CGFloat, size: CGSize, maxH: Double) -> Double {
        if bottom <= digitsBottom(size: size, height: 100) { return 100 }
        if bottom >= digitsBottom(size: size, height: maxH) { return maxH }
        var lo = 100.0, hi = maxH
        for _ in 0..<14 { let mid = (lo + hi) / 2; if digitsBottom(size: size, height: mid) <= bottom { lo = mid } else { hi = mid } }
        return lo
    }

    private func compute(text: String, size: CGSize, limit: CGFloat) -> Choice {
        let s = LockSettings.shared
        let subject = s.depthEffect ? scene?.grid : nil
        // l'altezza più grande che ci sta
        let maxH = s.clockTall ? Self.maxHeight(size: size, limit: limit) : 100
        func legible(_ height: Double) -> Bool {
            guard let subject, let scene else { return true }
            return Self.hidden(text: text, size: size, height: height, scene: scene, grid: subject).ok
        }
        guard s.clockTall, maxH > 100 else { return Choice(height: 100, front: subject != nil && legible(100)) }
        if !s.clockAuto {
            let height = Self.manualHeight(s.clockHeight, maxH: maxH, size: size)
            return Choice(height: height, front: subject != nil && legible(height))
        }
        // automatica: senza soggetto davanti, un orologio alto come nel video di riferimento (due volte e mezza)
        let top = min(maxH, Self.autoMax)
        guard subject != nil else { return Choice(height: top, front: false) }
        // con il soggetto: l'altezza più grande a cui l'ora si legge ancora. Non è detto che allungando il soggetto copra
        // di più (una testa in alto copre una parte sempre più piccola di cifre più lunghe), quindi niente ricerca a
        // metà: passi da 40 dall'alto, poi da 10 sopra il primo buono. Al più 14 misure invece di 40
        var coarse: [Double] = []
        var step = top
        while step > 100 { coarse.append(step); step -= 40 }
        coarse.append(100)
        // nemmeno corte si leggono: il soggetto resta dietro
        guard let first = coarse.firstIndex(where: legible) else { return Choice(height: top, front: false) }
        var best = coarse[first]
        if first > 0 {
            var next = best + 10
            while next < coarse[first - 1], legible(next) { best = next; next += 10 }
        }
        return Choice(height: best, front: true)
    }

    /// Quanto il soggetto copre le cifre (in tutto e la più coperta, i due punti esclusi), su una griglia di celle da
    /// due punti.
    static func hidden(text: String, size: CGSize, height: Double, scene: LockDepthScene, grid: [UInt8]) -> (total: Double, worst: Double, ok: Bool) {
        let cell = LockDepthScene.cell
        var ink = 0, covered = 0, worst = 0.0
        let m = metrics(size, height: height)
        for glyph in LockClockFace.glyphs(text, size: m.font, height: LockClockFace.canStretch ? height : 100, centerX: size.width / 2, baseline: m.baseline) {
            let box = glyph.path.boundingBoxOfPath
            guard box.width > 0, box.height > 0 else { continue }
            let x0 = Int((box.minX / cell).rounded(.down)), y0 = Int((box.minY / cell).rounded(.down))
            let w = Int((box.maxX / cell).rounded(.up)) - x0, h = Int((box.maxY / cell).rounded(.up)) - y0
            guard w > 0, h > 0, let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                                                    space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { continue }
            // la cella (x0, y0) in alto a sinistra: dal sistema della vista (y in giù) a quello del contesto (y in su)
            ctx.translateBy(x: 0, y: CGFloat(h))
            ctx.scaleBy(x: 1 / cell, y: -1 / cell)
            ctx.translateBy(x: -CGFloat(x0) * cell, y: -CGFloat(y0) * cell)
            ctx.addPath(glyph.path)
            ctx.setFillColor(gray: 1, alpha: 1)
            ctx.fillPath()
            guard let data = ctx.data?.assumingMemoryBound(to: UInt8.self) else { continue }
            var mine = 0, hid = 0
            for y in 0..<h {
                let gy = y0 + y
                guard gy >= 0, gy < scene.gridH else { continue }
                for x in 0..<w where data[y * w + x] > 127 {
                    let gx = x0 + x
                    guard gx >= 0, gx < scene.gridW else { continue }
                    mine += 1
                    if grid[gy * scene.gridW + gx] > 127 { hid += 1 }
                }
            }
            ink += mine; covered += hid
            if glyph.character.isNumber, mine > 0 { worst = max(worst, Double(hid) / Double(mine)) }
        }
        let total = ink > 0 ? Double(covered) / Double(ink) : 0
        return (total, worst, total <= maxHidden && worst <= maxHiddenDigit)
    }

    /// Il contorno delle cifre allungate, nelle misure dello schermo.
    private static var outlineCache: (key: String, path: Path)?
    static func outline(_ text: String, size: CGSize, height: Double) -> Path {
        let h = LockClockFace.canStretch ? height : 100
        if fontIdentity.isEmpty { refreshFont() }
        // carattere e peso letti al blocco (`fontIdentity`): rileggerli dalle preferenze a ogni fotogramma costa
        let key = "\(text)|\(size.width)x\(size.height)|\(h)|\(fontIdentity)"
        if let outlineCache, outlineCache.key == key { return outlineCache.path }
        let path = CGMutablePath()
        let m = metrics(size, height: h)
        for glyph in LockClockFace.glyphs(text, size: m.font, height: h, centerX: size.width / 2, baseline: m.baseline) { path.addPath(glyph.path) }
        let made = Path(path)
        outlineCache = (key, made)
        return made
    }
}

/// Quello che serve per disegnare l'orologio di Charland su uno schermo: tutto già alla misura in pixel dello schermo.
struct LockDepthScene: @unchecked Sendable {
    let key: String
    /// Lo schermo, in punti, e quanti pixel per punto.
    let size: CGSize
    let scale: CGFloat
    /// La toppa: lo sfondo sopra l'orologio e la data di macOS, coi bordi già sfumati.
    let plate: CGImage
    let plateRect: CGRect
    /// Il soggetto ritagliato, nella zona dove possono stare le cifre; niente se Vision non trova un soggetto lì.
    let subject: CGImage?
    let subjectRect: CGRect
    /// Il soggetto è stato cercato (`subject` può mancare lo stesso: Vision non l'ha trovato).
    let cut: Bool
    /// Il soggetto in celle da `cell` punti (0-255), su tutto lo schermo: serve a misurare quanto copre le cifre.
    let grid: [UInt8]?
    let gridW: Int, gridH: Int
    /// Lo sfondo e il soggetto interi, in piccolo, per l'anteprima nelle impostazioni.
    let thumb: CGImage
    let subjectThumb: CGImage?
    nonisolated static let cell: CGFloat = 2

    /// La sfumatura dei bordi della toppa (dove sta la toppa: `LockDepth.plateRect`).
    nonisolated static func feather(_ size: CGSize) -> CGFloat { 38 * size.height / 1107 }

    /// Dove possono stare le cifre allungate e ingrandite: è lì che serve il soggetto. Larga quanto la toppa (che
    /// contiene le cifre di macOS) ingrandita come l'orologio, più un margine.
    nonisolated static func subjectRect(_ size: CGSize, plate: CGRect) -> CGRect {
        let h = size.height / 1107
        let half = min(size.width / 2, plate.width / 2 * (1 + LockDepth.grow) + 20 * h)
        return CGRect(x: size.width / 2 - half, y: 120 * h, width: 2 * half, height: size.height * 0.86 - 120 * h)
    }
}

/// Il lavoro pesante, fuori dal thread principale: legge lo sfondo, lo mette alla misura dello schermo come fa macOS,
/// ritaglia il soggetto con Vision (o lo riprende dalla cache) e prepara toppa, soggetto, griglia e anteprime.
enum LockDepthMaker {
    /// Cambia quando cambia il modo di fare la scena: i ritagli salvati prima non valgono più.
    nonisolated static let version = 1

    nonisolated static var cacheFolder: URL {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("com.charstudio.charland/Profondita", isDirectory: true)
    }

    /// Un nome di file stabile per una chiave (FNV-1a a 64 bit).
    nonisolated static func name(_ key: String) -> String {
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in key.utf8 { hash ^= UInt64(byte); hash = hash &* 0x100000001b3 }
        return String(format: "%016llx", hash)
    }

    /// `key` è la scena (sfondo, schermo e toppa), `maskKey` il ritaglio salvato (sfondo e schermo: cambiare carattere
    /// all'orologio non rifà Vision). Senza `cut` il soggetto non si cerca.
    nonisolated static func make(url: URL, key: String, maskKey: String, size: CGSize, scale: CGFloat, plateRect: CGRect, subjectRect zoneRect: CGRect, cut: Bool) -> Result<LockDepthScene, LockDepth.Status> {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil), CGImageSourceGetCount(source) == 1,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let iw = properties[kCGImagePropertyPixelWidth] as? Int, let ih = properties[kCGImagePropertyPixelHeight] as? Int,
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                                                          kCGImageSourceThumbnailMaxPixelSize: max(iw, ih),
                                                                          kCGImageSourceCreateThumbnailWithTransform: true] as CFDictionary)
        else { return .failure(.noPhoto) }
        let pw = Int((size.width * scale).rounded()), ph = Int((size.height * scale).rounded())
        guard pw > 0, ph > 0, let full = fill(image, width: pw, height: ph) else { return .failure(.noPhoto) }
        if Task.isCancelled { return .failure(.working) }
        let mask = cut ? cachedMask(key: maskKey, width: pw, height: ph) ?? cutout(full, key: maskKey) : nil
        if Task.isCancelled { return .failure(.working) }

        // la toppa, coi bordi sfumati
        guard let plate = feathered(full, rect: pixels(plateRect, scale), feather: LockDepthScene.feather(size) * scale) else { return .failure(.noPhoto) }

        // il soggetto nella zona delle cifre, la griglia, le anteprime
        var subject: CGImage?, subjectRect = zoneRect, grid: [UInt8]?, subjectThumb: CGImage?
        let gridW = Int((size.width / LockDepthScene.cell).rounded(.up)), gridH = Int((size.height / LockDepthScene.cell).rounded(.up))
        if let mask {
            let zone = pixels(subjectRect, scale).intersection(CGRect(x: 0, y: 0, width: pw, height: ph))
            if let box = inkBox(mask, width: pw, height: ph, in: zone) {
                subjectRect = CGRect(x: box.minX / scale, y: box.minY / scale, width: box.width / scale, height: box.height / scale)
                subject = masked(full, mask: mask, width: pw, height: ph, rect: box)
            }
            grid = cells(mask, width: pw, height: ph, scale: scale, gridW: gridW, gridH: gridH)
        }
        // l'editor è largo fino a 640 punti: 1280 pixel sullo schermo Retina
        let thumbW = 1280, thumbH = max(1, Int((CGFloat(thumbW) * size.height / size.width).rounded()))
        guard let thumb = resized(full, width: thumbW, height: thumbH) else { return .failure(.noPhoto) }
        if let mask { subjectThumb = masked(resized(full, width: thumbW, height: thumbH), mask: maskImage(mask, width: pw, height: ph), width: thumbW, height: thumbH) }
        return .success(LockDepthScene(key: key, size: size, scale: scale, plate: plate, plateRect: plateRect, subject: subject, subjectRect: subjectRect, cut: cut,
                                       grid: subject == nil ? nil : grid, gridW: gridW, gridH: gridH, thumb: thumb, subjectThumb: subject == nil ? nil : subjectThumb))
    }

    nonisolated static func pixels(_ rect: CGRect, _ scale: CGFloat) -> CGRect {
        CGRect(x: (rect.minX * scale).rounded(), y: (rect.minY * scale).rounded(), width: (rect.width * scale).rounded(), height: (rect.height * scale).rounded())
    }

    /// Lo spazio dei colori in cui lavorare: quello dell'immagine, se è RGB, così i colori arrivano allo schermo come
    /// quando li disegna macOS.
    nonisolated static func space(of image: CGImage) -> CGColorSpace {
        if let space = image.colorSpace, space.model == .rgb, space.supportsOutput { return space }
        return CGColorSpace(name: CGColorSpace.sRGB)!
    }

    nonisolated static func context(width: Int, height: Int, space: CGColorSpace) -> CGContext? {
        CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            ?? CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                         bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    }

    /// Lo sfondo come lo mette macOS con «Riempi lo schermo»: ingrandito finché copre tutto, al centro, il resto tagliato.
    nonisolated static func fill(_ image: CGImage, width: Int, height: Int) -> CGImage? {
        guard let ctx = context(width: width, height: height, space: space(of: image)) else { return nil }
        ctx.interpolationQuality = .high
        let f = max(CGFloat(width) / CGFloat(image.width), CGFloat(height) / CGFloat(image.height))
        let w = CGFloat(image.width) * f, h = CGFloat(image.height) * f
        ctx.draw(image, in: CGRect(x: (CGFloat(width) - w) / 2, y: (CGFloat(height) - h) / 2, width: w, height: h))
        return ctx.makeImage()
    }

    nonisolated static func resized(_ image: CGImage, width: Int, height: Int) -> CGImage? {
        guard let ctx = context(width: width, height: height, space: space(of: image)) else { return nil }
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return ctx.makeImage()
    }

    /// Il soggetto con Vision (lo stesso ritaglio di «Copia soggetto» nelle Foto), salvato nella cache. Niente se non c'è.
    nonisolated static func cutout(_ image: CGImage, key: String) -> [UInt8]? {
        let folder = cacheFolder
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent(name(key))
        let request = VNGenerateForegroundInstanceMaskRequest()
        let handler = VNImageRequestHandler(cgImage: image)
        // un errore di Vision non vuol dire «niente soggetto»: in quel caso non si salva niente e si riprova al prossimo giro
        guard (try? handler.perform([request])) != nil else { return nil }
        guard let result = request.results?.first, !result.allInstances.isEmpty else {
            try? Data().write(to: file.appendingPathExtension("vuoto"))
            tidy()
            return nil
        }
        guard let buffer = try? result.generateScaledMaskForImage(forInstances: result.allInstances, from: handler) else { return nil }
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let w = CVPixelBufferGetWidth(buffer), h = CVPixelBufferGetHeight(buffer), row = CVPixelBufferGetBytesPerRow(buffer)
        guard w == image.width, h == image.height, let base = CVPixelBufferGetBaseAddress(buffer) else { return nil }
        var out = [UInt8](repeating: 0, count: w * h)
        if CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_OneComponent32Float {
            for y in 0..<h {
                let line = (base + y * row).assumingMemoryBound(to: Float32.self)
                for x in 0..<w { out[y * w + x] = UInt8(max(0, min(255, (line[x] * 255).rounded()))) }
            }
        } else {
            for y in 0..<h { memcpy(&out[y * w], base + y * row, w) }
        }
        if let image = maskImage(out, width: w, height: h),
           let destination = CGImageDestinationCreateWithURL(file.appendingPathExtension("png") as CFURL, "public.png" as CFString, 1, nil) {
            CGImageDestinationAddImage(destination, image, nil)
            CGImageDestinationFinalize(destination)
        }
        tidy()
        return out
    }

    /// Tiene solo gli ultimi ritagli (uno per sfondo e misura dello schermo): gli sfondi di prima non servono più.
    nonisolated static func tidy(keep: Int = 6) {
        let keys: [URLResourceKey] = [.contentModificationDateKey]
        guard let files = try? FileManager.default.contentsOfDirectory(at: cacheFolder, includingPropertiesForKeys: keys) else { return }
        let sorted = files.sorted {
            let a = (try? $0.resourceValues(forKeys: Set(keys)).contentModificationDate) ?? .distantPast
            let b = (try? $1.resourceValues(forKeys: Set(keys)).contentModificationDate) ?? .distantPast
            return a > b
        }
        for file in sorted.dropFirst(keep) { try? FileManager.default.removeItem(at: file) }
    }

    /// Il ritaglio già fatto per questa chiave: `nil` se non c'è, un vettore vuoto se Vision non aveva trovato niente.
    nonisolated static func cachedMask(key: String, width: Int, height: Int) -> [UInt8]?? {
        let file = cacheFolder.appendingPathComponent(name(key))
        // ripreso, torna fra gli ultimi: `tidy` toglie per data, e non deve togliere quello in uso
        func touch(_ url: URL) { try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path) }
        let empty = file.appendingPathExtension("vuoto")
        if FileManager.default.fileExists(atPath: empty.path) { touch(empty); return .some(nil) }
        touch(file.appendingPathExtension("png"))
        guard let source = CGImageSourceCreateWithURL(file.appendingPathExtension("png") as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil), image.width == width, image.height == height,
              let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width,
                                  space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return nil }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let data = ctx.data?.assumingMemoryBound(to: UInt8.self) else { return nil }
        return .some(Array(UnsafeBufferPointer(start: data, count: width * height)))
    }

    /// La maschera come immagine grigia (la prima riga in alto).
    nonisolated static func maskImage(_ mask: [UInt8], width: Int, height: Int) -> CGImage? {
        guard let provider = CGDataProvider(data: Data(mask) as CFData) else { return nil }
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(),
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue), provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }

    /// Il riquadro dell'inchiostro della maschera dentro `zone` (in pixel, dall'alto), allargato di poco.
    nonisolated static func inkBox(_ mask: [UInt8], width: Int, height: Int, in zone: CGRect) -> CGRect? {
        var minX = Int.max, minY = Int.max, maxX = -1, maxY = -1
        for y in Int(zone.minY)..<Int(zone.maxY) {
            let row = y * width
            for x in Int(zone.minX)..<Int(zone.maxX) where mask[row + x] > 8 {
                if x < minX { minX = x }; if x > maxX { maxX = x }
                if y < minY { minY = y }; if y > maxY { maxY = y }
            }
        }
        guard maxX >= minX, maxY >= minY else { return nil }
        let box = CGRect(x: minX - 2, y: minY - 2, width: maxX - minX + 5, height: maxY - minY + 5)
        return box.intersection(zone)
    }

    /// `image` attraverso la maschera, ritagliato a `rect` (pixel, dall'alto).
    nonisolated static func masked(_ image: CGImage, mask: [UInt8], width: Int, height: Int, rect: CGRect) -> CGImage? {
        guard let crop = image.cropping(to: rect), let full = maskImage(mask, width: width, height: height), let part = full.cropping(to: rect) else { return nil }
        return masked(crop, mask: part, width: crop.width, height: crop.height)
    }

    nonisolated static func masked(_ image: CGImage?, mask: CGImage?, width: Int, height: Int) -> CGImage? {
        guard let image, let mask, let ctx = context(width: width, height: height, space: space(of: image)) else { return nil }
        let all = CGRect(x: 0, y: 0, width: width, height: height)
        ctx.interpolationQuality = .high
        ctx.clip(to: all, mask: mask)
        ctx.draw(image, in: all)
        return ctx.makeImage()
    }

    /// Un pezzo di `image` (pixel, dall'alto) che sfuma ai bordi per `feather` pixel.
    nonisolated static func feathered(_ image: CGImage, rect: CGRect, feather: CGFloat) -> CGImage? {
        guard let crop = image.cropping(to: rect) else { return nil }
        let w = crop.width, h = crop.height
        var ramp = [UInt8](repeating: 0, count: w * h)
        func edge(_ d: CGFloat) -> CGFloat { let t = min(1, max(0, d / feather)); return t * t * (3 - 2 * t) }
        for y in 0..<h {
            let fy = edge(min(CGFloat(y) + 0.5, CGFloat(h - y) - 0.5))
            for x in 0..<w {
                let fx = edge(min(CGFloat(x) + 0.5, CGFloat(w - x) - 0.5))
                ramp[y * w + x] = UInt8((fx * fy * 255).rounded())
            }
        }
        return masked(crop, mask: maskImage(ramp, width: w, height: h), width: w, height: h)
    }

    /// La maschera in celle da `cell` punti: il valore medio di ogni cella.
    nonisolated static func cells(_ mask: [UInt8], width: Int, height: Int, scale: CGFloat, gridW: Int, gridH: Int) -> [UInt8] {
        let step = LockDepthScene.cell * scale
        var out = [UInt8](repeating: 0, count: gridW * gridH)
        for gy in 0..<gridH {
            let y0 = Int(CGFloat(gy) * step), y1 = min(height, Int(CGFloat(gy + 1) * step))
            guard y1 > y0 else { continue }
            for gx in 0..<gridW {
                let x0 = Int(CGFloat(gx) * step), x1 = min(width, Int(CGFloat(gx + 1) * step))
                guard x1 > x0 else { continue }
                var sum = 0
                for y in y0..<y1 { let row = y * width; for x in x0..<x1 { sum += Int(mask[row + x]) } }
                out[gy * gridW + gx] = UInt8(sum / ((y1 - y0) * (x1 - x0)))
            }
        }
        return out
    }
}

// MARK: - Le viste

/// L'orologio di Charland come lo vede chi guarda: toppa, data, cifre di vetro e soggetto davanti. Per il blocco
/// (a grandezza vera) e per l'anteprima nelle impostazioni (rimpicciolito da fuori).
struct LockDepthFace: View {
    var scene: LockDepthScene
    var size: CGSize
    var text: String
    var day: String
    var height: Double
    /// Quanto si vede il soggetto davanti (da 0 a 1).
    var front: Double
    /// Nelle impostazioni lo sfondo intero c'è già sotto: la toppa non serve, e il soggetto viene dall'anteprima.
    var preview = false
    /// Senza vetro: per gli scatti fuori schermo.
    var flat = false
    /// La larghezza delle luci del vetro (`LockClockGlass.lights`).
    var lights: CGFloat = 1

    var body: some View {
        let h = size.height / 1107
        let digits = LockDepth.outline(text, size: size, height: height)
        let box = digits.boundingRect.insetBy(dx: -10, dy: -10)
        let shape = LockClockShape(outline: digits.offsetBy(dx: -box.minX, dy: -box.minY))
        ZStack(alignment: .topLeading) {
            if !preview {
                Image(decorative: scene.plate, scale: scene.scale)
                    .resizable()
                    .frame(width: scene.plateRect.width, height: scene.plateRect.height)
                    .offset(x: scene.plateRect.minX, y: scene.plateRect.minY)
            }
            // la data come quella di macOS (`LockClock`)
            Text(day)
                .font(.system(size: 31 * h, weight: .medium))
                .foregroundStyle(.white.opacity(0.62))
                .fixedSize()
                .frame(width: size.width)
                .offset(y: (129 - 31 * 0.952) * h)
            Group {
                if flat && !LockClockGlass.drawsOffscreen { shape.fill(.white.opacity(0.5)) } else { LockClockGlass(shape: shape, lights: lights) }
            }
            .frame(width: box.width, height: box.height)
            .offset(x: box.minX, y: box.minY)
            if front > 0 { subject(digits, h: h).opacity(front) }
        }
        .frame(width: size.width, height: size.height, alignment: .topLeading)
        .allowsHitTesting(false)
    }

    /// Il soggetto, solo sopra le cifre (un filo più larghe, per coprire anche la luce dei bordi del vetro).
    @ViewBuilder private func subject(_ digits: Path, h: CGFloat) -> some View {
        let outline = LockClockShape(outline: digits)
        Group {
            if preview, let thumb = scene.subjectThumb {
                Image(decorative: thumb, scale: 1).resizable().frame(width: size.width, height: size.height)
            } else if let cut = scene.subject {
                Image(decorative: cut, scale: scene.scale)
                    .resizable()
                    .frame(width: scene.subjectRect.width, height: scene.subjectRect.height)
                    .offset(x: scene.subjectRect.minX, y: scene.subjectRect.minY)
                    .frame(width: size.width, height: size.height, alignment: .topLeading)
            }
        }
        .mask {
            ZStack {
                outline.fill(.white)
                outline.stroke(.white, lineWidth: 8 * h)
            }
            .frame(width: size.width, height: size.height)
        }
    }
}

/// Sul blocco, a copertina chiusa.
struct LockDepthLayer: View {
    let model: LockModel
    var offscreen = false

    var body: some View {
        if let scene = LockDepth.shared.scene, scene.size == model.size {
            LockDepthFace(scene: scene, size: model.size, text: model.clockText, day: model.clockDay, height: model.clockH,
                          front: LockModel.ease(model.frontT), flat: offscreen)
        }
    }
}

/// L'editor dell'orologio nelle impostazioni, come la personalizzazione del blocco di iPhone (iOS 26): il blocco con lo
/// sfondo vero e i segni, l'ora in una cornice con la maniglia nell'angolo in basso a destra. Si trascina la cornice o
/// la maniglia: in giù le cifre si allungano, in su si accorciano, fin dove ci stanno (`LockDepth.manualHeight`), e
/// l'altezza diventa «a mano». I cambi che non vengono dal trascinamento (automatica, cursore, effetto profondità)
/// si vedono con lo stesso movimento morbido del blocco.
struct LockDepthPreview: View {
    @Bindable private var lock = LockSettings.shared
    private var depth = LockDepth.shared
    /// Dove finivano le cifre (in punti dello schermo vero) quando è cominciato il trascinamento.
    @State private var grabBottom: CGFloat?
    @State private var hovering = false
    /// In fondo alla corsa in su (-1), in giù (1) o in mezzo (0): arrivando in fondo il trackpad dà un colpetto.
    @State private var edge = 0

    static let maxWidth: CGFloat = 640
    /// Per gli scatti fuori schermo (`LockDepthChecks`).
    static let width: CGFloat = 460

    /// Quello che c'è sul blocco adesso: lo stesso conto per l'anteprima, i controlli e le scritte sotto.
    struct Snapshot {
        var text: String
        var day: String
        var signs: [LockSign]
        var choice: LockDepth.Choice
        /// Fin dove si possono allungare le cifre su questo schermo.
        var maxH: Double
    }

    static func snapshot(_ date: Date, scene: LockDepthScene) -> Snapshot {
        let text = LockClockFace.time(date)
        let signs = LockSettings.shared.slots.compactMap { LockScreen.sign($0, now: date) }
        // i segni come sul blocco: contano solo quelli che hanno qualcosa da dire
        let limit = LockDepth.limit(LockLayout(size: scene.size, notch: .zero), present: false, signs: !signs.isEmpty)
        return Snapshot(text: text, day: LockClockFace.day(date), signs: signs, choice: LockDepth.shared.choose(text: text, size: scene.size, limit: limit),
                        maxH: LockDepth.maxHeight(size: scene.size, limit: limit))
    }

    /// La cornice dell'ora all'altezza `height`, in punti dello schermo vero.
    static func frameRect(_ text: String, size: CGSize, height: Double) -> CGRect {
        let h = size.height / 1107
        return LockDepth.outline(text, size: size, height: height).boundingRect.insetBy(dx: -18 * h, dy: -14 * h)
    }

    var body: some View {
        if let scene = depth.scene {
            // la misura la dà un rettangolo vuoto in proporzione allo schermo: la riga del modulo è alta giusta subito
            Color.clear
                .aspectRatio(scene.size.width / scene.size.height, contentMode: .fit)
                .frame(maxWidth: Self.maxWidth)
                .overlay {
                    GeometryReader { geo in
                        TimelineView(.everyMinute) { context in
                            // il carattere dell'orologio di macOS può essere cambiato col pannello aperto
                            let _ = LockDepth.refreshFont()
                            editor(scene, Self.snapshot(context.date, scene: scene), width: geo.size.width)
                        }
                    }
                }
                .frame(maxWidth: .infinity)
                .onDisappear { hovering = false; grabBottom = nil }
            .accessibilityElement(children: .contain)
            .accessibilityLabel(Text("Anteprima del blocco schermo"))
        }
    }

    private func editor(_ scene: LockDepthScene, _ now: Snapshot, width: CGFloat) -> some View {
        let s = width / scene.size.width
        let editable = lock.clockTall && LockClockFace.canStretch && now.maxH > 100
        let box = Self.frameRect(now.text, size: scene.size, height: now.choice.height)
        return ZStack(alignment: .topLeading) {
            Image(decorative: scene.thumb, scale: 1).resizable()
                .frame(width: width, height: scene.size.height * s)
            LockEditorFace(scene: scene, text: now.text, day: now.day, signs: now.signs, height: now.choice.height,
                           front: now.choice.front ? 1 : 0, scale: s, editable: editable, lit: hovering || grabBottom != nil)
                // trascinando segue quasi subito, ma il soggetto che passa davanti o dietro sfuma invece di scattare
                .animation(.smooth(duration: grabBottom == nil ? 0.45 : 0.12), value: now.choice)
                .animation(.easeOut(duration: 0.15), value: hovering || grabBottom != nil)
            if editable {
                // dove si prende: il bordo sotto della cornice e la maniglia
                Color.clear
                    .contentShape(Rectangle())
                    .frame(width: box.width * s + 24, height: 40)
                    .offset(x: box.minX * s - 12, y: box.maxY * s - 22)
                    .onHover { hovering = $0 }
                    .pointerStyle(.frameResize(position: .bottom))
                    // in coordinate dello schermo: la zona scende con le cifre, misurato da lei lo spostamento si mangerebbe
                    .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global).onChanged { value in drag(value, scene: scene, now: now, scale: s) }
                        .onEnded { _ in grabBottom = nil; edge = 0 })
                    .accessibilityElement()
                    .accessibilityLabel(Text("Altezza dell'orologio"))
                    .accessibilityValue(Text(LockDepth.fraction(of: now.choice.height, maxH: now.maxH, size: scene.size).formatted(.percent.precision(.fractionLength(0)))))
                    .accessibilityAdjustableAction { direction in
                        let step = direction == .increment ? 0.1 : -0.1
                        let from = lock.clockAuto ? LockDepth.fraction(of: now.choice.height, maxH: now.maxH, size: scene.size) : lock.clockHeight
                        lock.clockAuto = false
                        lock.clockHeight = min(1, max(0, from + step))
                    }
            }
        }
        .frame(width: width, height: scene.size.height * s)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    /// La nuova fine delle cifre è quella di quando si è preso, più lo spostamento: si cerca l'altezza che ci arriva.
    private func drag(_ value: DragGesture.Value, scene: LockDepthScene, now: Snapshot, scale s: CGFloat) {
        let size = scene.size
        if grabBottom == nil {
            grabBottom = LockDepth.digitsBottom(size: size, height: now.choice.height)
            // presa già in fondo alla corsa: il colpetto solo quando ci si arriva
            edge = now.choice.height <= 100 ? -1 : now.choice.height >= now.maxH ? 1 : 0
            // da automatica a mano partendo da dove era, senza salti
            if lock.clockAuto {
                lock.clockHeight = LockDepth.fraction(of: now.choice.height, maxH: now.maxH, size: scene.size)
                lock.clockAuto = false
            }
        }
        guard let start = grabBottom else { return }
        let height = LockDepth.height(reaching: start + value.translation.height / s, size: size, maxH: now.maxH)
        let reached = height <= 100 ? -1 : height >= now.maxH ? 1 : 0
        if reached != 0, reached != edge { NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now) }
        edge = reached
        lock.clockHeight = LockDepth.fraction(of: height, maxH: now.maxH, size: size)
    }
}

/// L'anteprima disegnata a una data altezza: l'altezza e il soggetto davanti si muovono morbidi (`Animatable`), e con
/// loro la cornice, la maniglia e i segni sotto.
private struct LockEditorFace: View, @MainActor Animatable {
    var scene: LockDepthScene
    var text: String
    var day: String
    var signs: [LockSign]
    var height: Double
    var front: Double
    var scale: CGFloat
    var editable: Bool
    /// Il puntatore è sopra la cornice, o la si sta tirando.
    var lit: Bool

    var animatableData: AnimatablePair<Double, Double> {
        get { AnimatablePair(height, front) }
        set { height = newValue.first; front = newValue.second }
    }

    var body: some View {
        let size = scene.size, s = scale
        let L = LockLayout(size: size, notch: .zero, clockBottom: LockDepth.digitsBottom(size: size, height: height))
        let box = LockDepthPreview.frameRect(text, size: size, height: height)
        ZStack(alignment: .topLeading) {
            ZStack(alignment: .topLeading) {
                // le luci del vetro un po' più larghe: rimpicciolite come tutto il resto sparirebbero
                LockDepthFace(scene: scene, size: size, text: text, day: day, height: height, front: front, preview: true, lights: min(2.5, 0.6 / s))
                if !signs.isEmpty {
                    HStack(spacing: 34) { ForEach(signs) { sign in LockSignView(sign: sign) } }
                        .frame(width: size.width, height: 46)
                        .scaleEffect(L.signScale)
                        .offset(y: L.signsY - 23)
                }
            }
            .scaleEffect(s, anchor: .topLeading)
            .frame(width: size.width * s, height: size.height * s, alignment: .topLeading)
            if editable {
                // la cornice dell'ora e la maniglia nell'angolo, come nella personalizzazione di iPhone
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(.white.opacity(lit ? 0.85 : 0.5), lineWidth: 1.5)
                    .frame(width: box.width * s, height: box.height * s)
                    .offset(x: box.minX * s, y: box.minY * s)
                Circle()
                    .fill(.white)
                    .frame(width: 18, height: 18)
                    .overlay(Image(systemName: "arrow.up.and.down").font(.system(size: 9, weight: .bold)).foregroundStyle(.black.opacity(0.75)))
                    .shadow(color: .black.opacity(0.3), radius: 3, y: 1)
                    .scaleEffect(lit ? 1.12 : 1)
                    .offset(x: box.maxX * s - 9, y: box.maxY * s - 9)
            }
        }
        .frame(width: size.width * s, height: size.height * s, alignment: .topLeading)
        .allowsHitTesting(false)
        .environment(\.colorScheme, .dark)
    }
}

/// Sotto l'anteprima: «Automatica» o «A mano», e a mano il cursore, che va dalle cifre di macOS a fin dove ci stanno.
struct LockClockHeightControls: View {
    @Bindable private var lock = LockSettings.shared

    var body: some View {
        Picker("Altezza", selection: Binding(get: { lock.clockAuto }, set: { auto in
            // passando a mano si parte da dove l'aveva messa l'automatica: niente salti
            if !auto, lock.clockAuto, let scene = LockDepth.shared.scene {
                let now = LockDepthPreview.snapshot(Date(), scene: scene)
                lock.clockHeight = LockDepth.fraction(of: now.choice.height, maxH: now.maxH, size: scene.size)
            }
            lock.clockAuto = auto
        })) {
            Text("Automatica").tag(true)
            Text("A mano").tag(false)
        }
        .pickerStyle(.segmented)
        if !lock.clockAuto {
            Slider(value: $lock.clockHeight, in: 0...1) {
                Text("Allungamento")
            } minimumValueLabel: {
                Image(systemName: "textformat.size.smaller").accessibilityLabel(Text("Come macOS"))
            } maximumValueLabel: {
                Image(systemName: "textformat.size.larger").accessibilityLabel(Text("Fin dove ci sta"))
            }
        }
    }
}
