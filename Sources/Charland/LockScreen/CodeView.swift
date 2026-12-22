import SwiftUI
import CharlandCore
import CoreText

/// «Code»: la copertina aperta come un editor di notte, e la canzone che si scrive da sola come codice mentre la si
/// canta (carpa, 10 dicembre 2026: «quando appaiono i testi uno stile del genere, chiamalo Code», dal reel di
/// «romantic coding» salvato in Albo).
///
/// - il testo diventa codice in stile Python (`CodeScript`): ogni parola compare lettera per lettera quando viene
///   cantata, i segni del codice subito dopo;
/// - il foglio è inclinato in prospettiva e la «camera» segue il cursore: la riga che si scrive sta sempre allo stesso
///   punto, nitida, su una fascia di luce; quelle già scritte salgono e vanno fuori fuoco;
/// - mentre si scrive il nome di una funzione compare il riquadro dei suggerimenti; una riga con una negazione, finita,
///   si prende un errore rosso;
/// - sotto c'è la copertina, sfocata e scurita come un editor di notte, che si schiarisce dove si scrive.
///
/// Come gli altri stili a tutto schermo sta dentro la finestra di `MappaView` (apertura dalla foto del lettore,
/// orologio, lettore, bordo luminoso) e il punto della canzone è quello di `Mappa.step` (`MappaState.time`).
@MainActor @Observable
final class CodeState {
    /// Il codice del testo che suona.
    var script: CodeScript?
    /// Il punto della canzone a cui si guarda il codice: quello di `MappaState.time`, tranne al cambio brano, quando il
    /// codice di prima resta fermo dov'era mentre sfuma (il punto è già quello del brano nuovo, vicino a zero: il codice
    /// tornerebbe alla prima riga).
    var time = 0.0
    /// Il brano di cui è il codice.
    @ObservationIgnored var track = ""
    /// La camera: il punto del foglio che sta al centro della scena (in punti del foglio). Insegue il cursore.
    var cameraX = 0.0
    var cameraY = 0.0
    @ObservationIgnored var speedX = 0.0
    @ObservationIgnored var speedY = 0.0
    /// Di quale testo e di quale schermo è il codice (`LockModel.rowsStamp` e la misura).
    @ObservationIgnored var stamp = ""
    /// La camera è già al suo posto: da lì insegue; al codice nuovo ci va dritta.
    @ObservationIgnored var placed = false
    /// La riga che si scriveva al passo prima: per riconoscere i salti.
    @ObservationIgnored var line = 0
}

/// Le misure del foglio per uno schermo.
struct CodeMetrics: Equatable {
    /// Il corpo del codice, la larghezza di un carattere (monospaziato) e l'altezza di una riga.
    let font: CGFloat
    let char: CGFloat
    let line: CGFloat
    let k: CGFloat

    @MainActor init(_ size: CGSize) {
        k = min(size.width / 1710, size.height / 1107)
        font = (35 * k).rounded()
        char = CodeMetrics.advance(font)
        line = (font * 1.92).rounded()
    }

    /// Quanto è largo un carattere di SF Mono a quel corpo (tutti uguali, anche in corsivo).
    @MainActor static func advance(_ size: CGFloat) -> CGFloat {
        if let known = cache[size] { return known }
        let font = NSFont.monospacedSystemFont(ofSize: size, weight: .medium)
        let width = ("0000000000" as NSString).size(withAttributes: [.font: font]).width / 10
        cache[size] = width
        return width
    }
    @MainActor private static var cache: [CGFloat: CGFloat] = [:]

    func top(_ index: Int) -> CGFloat { CGFloat(index) * line }
}

@MainActor
enum Code {
    static var active: Bool { LockSettings.shared.theme == .code }

    /// Dove sta, sullo schermo, il bordo sinistro del codice quando la camera non ha bisogno di spostarsi.
    static func margin(_ size: CGSize) -> CGFloat { size.width * 0.2 }
    /// Il centro della prospettiva, ed è lì che sta la riga che si scrive.
    static func pivot(_ size: CGSize) -> CGPoint { CGPoint(x: size.width * 0.5, y: size.height * 0.6) }
    /// Quanto può andare a destra il cursore prima che la camera lo segua.
    static func run(_ size: CGSize) -> CGFloat { size.width * 0.42 }
    /// Quante colonne prima che una stringa vada a capo.
    static func columns(_ size: CGSize) -> Int {
        let m = CodeMetrics(size)
        return min(64, max(32, Int(size.width * 0.5 / max(1, m.char))))
    }

    // MARK: Un passo

    /// A ogni fotogramma a copertina aperta: il codice del testo se è cambiato, la camera che insegue il cursore.
    static func step(_ model: LockModel, _ dt: Double) {
        guard active else { return }
        build(model)
        let state = model.code
        if (model.music?.trackKey ?? "") == state.track, state.time != model.mappa.time { state.time = model.mappa.time }
        follow(model, dt)
    }

    /// Per gli scatti: il codice subito e la camera già al suo posto.
    static func fill(_ model: LockModel) {
        guard active else { return }
        build(model)
        model.code.time = model.mappa.time
        model.code.placed = false
        follow(model, 0)
    }

    private static func build(_ model: LockModel) {
        let state = model.code
        let stamp = "\(model.rowsStamp)|\(model.size.width)x\(model.size.height)"
        guard stamp != state.stamp else { return }
        state.stamp = stamp
        state.placed = false
        state.track = model.music?.trackKey ?? ""
        state.time = model.mappa.time
        guard let lyrics = model.lyrics, !model.rows.isEmpty else { state.script = nil; return }
        // si costruisce in un attimo (un brano lungo: meno di un millisecondo), e solo quando cambia il testo
        state.script = CodeScript.make(lyrics, title: model.music?.title ?? "", maxColumns: columns(model.size))
    }

    /// La camera: in verticale la riga che si scrive sta al centro della prospettiva; in orizzontale il codice resta
    /// fermo finché il cursore non va troppo a destra, poi lo segue. Una molla senza rimbalzo, un filo più svelta in
    /// orizzontale per stare dietro alle lettere. Un salto lungo (la barra trascinata) ci va dritto.
    private static func follow(_ model: LockModel, _ dt: Double) {
        let state = model.code
        guard let script = state.script, !script.lines.isEmpty else { return }
        let m = CodeMetrics(model.size)
        let time = state.time
        let current = script.line(at: time)
        let line = script.lines[current]
        let targetY = Double(m.top(current) + m.line / 2)
        let cursor = Double(CGFloat(line.lead) * m.char + width(line, line.visible(at: time), m))
        let targetX = max(0, cursor - Double(run(model.size)))
        // un salto di più di due righe in un passo è la barra trascinata o il punto spostato dal lettore: la camera ci va
        // dritta (inseguendo, le righe vicine al punto di prima sparivano di colpo e per un attimo lo schermo restava vuoto)
        let jumped = abs(current - state.line) > 2
        state.line = current
        if !state.placed || dt == 0 || jumped || abs(targetY - state.cameraY) > Double(m.line) * 14 {
            state.cameraX = targetX; state.cameraY = targetY; state.speedX = 0; state.speedY = 0
            state.placed = true
            return
        }
        let still = Mappa.still
        if still {
            state.cameraX = targetX; state.cameraY = targetY
            return
        }
        var x = state.cameraX, vx = state.speedX, y = state.cameraY, vy = state.speedY
        _ = model.spring(&x, &vx, to: targetX, response: 0.42, dt: dt)
        _ = model.spring(&y, &vy, to: targetY, response: 0.55, dt: dt)
        if x != state.cameraX { state.cameraX = x }
        if y != state.cameraY { state.cameraY = y }
        state.speedX = vx; state.speedY = vy
    }

    /// Quanto è largo, disegnato, il codice di una riga fino al carattere `count` (escluso). Nelle lingue a lettere
    /// latine, greche e cirilliche ogni carattere è largo uguale; i caratteri cinesi, giapponesi e coreani, le emoji,
    /// l'arabo e l'ebraico vengono da altri caratteri tipografici, e si misurano davvero (una volta sola per pezzo).
    static func width(_ line: CodeScript.Line, _ count: Int, _ m: CodeMetrics) -> CGFloat {
        let n = min(max(0, count), line.chars.count)
        guard n > 0 else { return 0 }
        let piece = line.chars[..<n]
        if piece.allSatisfy(narrow) { return CGFloat(n) * m.char }
        let text = CodeLineText.text(line, visible: n)
        let key = "\(m.font)|\(text)"
        if let known = measured[key] { return known }
        if measured.count > 4000 { measured.removeAll() }
        let font = NSFont.monospacedSystemFont(ofSize: m.font, weight: .medium)
        let typeset = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [.font: font]))
        let width = CGFloat(CTLineGetTypographicBounds(typeset, nil, nil, nil))
        measured[key] = width
        return width
    }
    /// Un carattere largo quanto gli altri di SF Mono: lettere latine, greche, cirilliche, coi loro segni.
    static func narrow(_ char: Character) -> Bool { char.unicodeScalars.allSatisfy { $0.value < 0x0530 } }
    private static var measured: [String: CGFloat] = [:]

    /// Quanto è fitto il canto adesso, da 0 a 1: per la luce del bordo.
    static func density(_ model: LockModel, at time: Double) -> Double {
        model.code.script?.density(at: time) ?? 0
    }

    // MARK: I colori

    /// I colori del codice, come un tema scuro da editor: viola le parole chiave, azzurro le funzioni, rosa i pronomi,
    /// ambra le stringhe, grigio-blu i commenti.
    static func color(_ ink: CodeScript.Ink) -> Color {
        switch ink {
        case .keyword: Color(red: 0.78, green: 0.62, blue: 1.0)
        case .call: Color(red: 0.50, green: 0.79, blue: 1.0)
        case .param: Color(red: 1.0, green: 0.50, blue: 0.68)
        case .string: Color(red: 1.0, green: 0.79, blue: 0.47)
        case .comment: Color(red: 0.50, green: 0.55, blue: 0.76)
        case .punct: Color(red: 0.74, green: 0.77, blue: 0.93)
        case .plain: Color(red: 0.87, green: 0.89, blue: 1.0)
        }
    }
    static func italic(_ ink: CodeScript.Ink) -> Bool { ink == .keyword || ink == .param || ink == .comment }

    /// La fascia della riga che si scrive e la luce del cursore.
    static let band = Color(red: 0.32, green: 0.42, blue: 1.0)
    static let glow = Color(red: 0.55, green: 0.45, blue: 1.0)
    static let error = Color(red: 1.0, green: 0.38, blue: 0.45)
    /// Il buio dell'editor sopra la copertina.
    static let night = Color(red: 0.03, green: 0.028, blue: 0.085)
}

// MARK: - La scena

/// La scena di Code, dentro la finestra di `MappaView`.
struct CodeScene: View {
    let model: LockModel
    var thumb: CGRect
    var z: CGFloat
    /// Quanto si vede il codice: arriva nella seconda parte dell'apertura e se ne va per primo.
    var late: Double
    /// Mentre la copertina si apre il codice c'è già, trasparente quanto basta per non vedersi (`MappaView`).
    var warm: Double
    /// Il testo acceso, da 0 a 1.
    var words: Double

    var body: some View {
        let size = model.size
        let settle = Double(LockModel.ease((z - 0.45) / 0.55))
        let lift = max(late, warm)
        let pivot = Code.pivot(size)
        // il lettore che compare col puntatore: il codice sale quel tanto che basta per non finirci sotto
        let rise = CGFloat(model.hoverS) * 64 * model.layout.k
        ZStack(alignment: .topLeading) {
            // la copertina sfocata, che si schiarisce dove si scrive
            MappaBackdrop(model: model, thumb: thumb, z: z, voice: (CGPoint(x: pivot.x * 0.9, y: pivot.y - rise), 0.85 * words * lift))
            // il buio dell'editor: la copertina resta sotto, nei suoi colori, ma il codice si legge come di notte
            Code.night.opacity(0.62 * settle)
            // la luce viola sotto la riga che si scrive, come lo schermo che illumina il buio. Ferma: non si ridisegna
            RadialGradient(colors: [Code.glow.opacity(0.3), Code.glow.opacity(0.08), .clear], center: UnitPoint(x: 0.42, y: 0.72),
                           startRadius: 0, endRadius: size.width * 0.38)
                .opacity(settle * words * lift)
            LinearGradient(stops: [.init(color: .clear, location: 0.45), .init(color: Code.night.opacity(0.7), location: 1)],
                           startPoint: .top, endPoint: .bottom)
                .opacity(settle)
            if let script = model.code.script, words > 0.001 {
                CodePlane(script: script, time: model.code.time, now: model.mappa.now, cameraX: model.code.cameraX, cameraY: model.code.cameraY,
                          size: size, playing: model.playing)
                    .opacity(words * lift)
                    .offset(y: -rise)
            }
        }
        .frame(width: size.width, height: size.height, alignment: .topLeading)
        .allowsHitTesting(false)
    }
}

/// Il foglio del codice, inclinato in prospettiva attorno alla riga che si scrive.
struct CodePlane: View {
    let script: CodeScript
    let time: Double
    /// Un tempo che scorre sempre, anche in pausa: per il cursore che lampeggia.
    let now: Double
    let cameraX: Double
    let cameraY: Double
    let size: CGSize
    let playing: Bool

    /// Quante righe sopra quella che si scrive si disegnano ancora.
    static let reach = 14

    var body: some View {
        let m = CodeMetrics(size)
        let pivot = Code.pivot(size)
        let current = script.line(at: time)
        // dal foglio allo schermo (prima della prospettiva)
        let ox = Code.margin(size) - CGFloat(cameraX)
        let oy = pivot.y - CGFloat(cameraY)
        let anchor = UnitPoint(x: pivot.x / size.width, y: pivot.y / size.height)
        let first = max(0, current - Self.reach)
        ZStack(alignment: .topLeading) {
            // la fascia della riga che si scrive, larga quanto il foglio
            band(m, current: current)
                .offset(x: ox, y: oy + m.top(current))
            // le righe già scritte: più sono lontane dalla camera più sono sfocate e spente. La distanza si misura dalla
            // camera, che scivola, e non dalla riga che si scrive, che cambia di colpo: al cambio di riga la sfocatura
            // cresce piano insieme al movimento (a gruppi saltava tutta in un fotogramma)
            let focus = CGFloat(cameraY)
            let header = Self.distance(focus, center: -m.line * 1.6, m: m)
            if header < Self.gone {
                tab(m)
                    .blur(radius: Self.blur(header) * m.k)
                    .opacity(Self.fade(header))
                    .offset(x: ox, y: oy - m.line * 2.1)
            }
            // Tutte le righe, quella che si scrive compresa, sono la stessa vista dall'inizio alla fine: al cambio di riga
            // cambiano solo i numeri (prima la riga finita rinasceva fra quelle sopra e il fotogramma durava 14 ms). C'è già
            // anche la riga dopo, vuota e trasparente quanto basta per non vedersi, così quando tocca a lei non nasce niente
            let last = min(script.lines.count - 1, current + 1)
            ForEach(first...last, id: \.self) { index in
                let d = Self.distance(focus, center: m.top(index) + m.line / 2, m: m)
                if d < Self.gone {
                    row(index, m: m, current: index == current)
                        .blur(radius: Self.blur(d) * m.k)
                        .opacity(index > current && script.lines[index].visible(at: time) == 0 ? 0.004 : Self.fade(d))
                        .offset(x: ox, y: oy + m.top(index))
                }
            }
            // il riflesso della riga che si scrive, appena sotto, come su un vetro
            reflection(current, m: m)
                .offset(x: ox, y: oy + m.top(current) + m.line * 0.98)
            cursor(current, m: m)
                .offset(x: ox, y: oy + m.top(current))
            // i suggerimenti della riga che si scrive, quelli della riga appena finita (se stavano ancora sfumando) e, già
            // pronti e invisibili, quelli della riga dopo
            ForEach((max(first, current - 1)...last).filter { script.lines[$0].suggest != nil }, id: \.self) { index in
                suggestions(index, m: m, ready: index <= current)
                    .offset(x: ox, y: oy + m.top(index) + m.line * 0.9)
            }
        }
        .frame(width: size.width, height: size.height, alignment: .topLeading)
        .rotationEffect(.degrees(-6), anchor: anchor)
        .rotation3DEffect(.degrees(24), axis: (x: 1, y: -0.62, z: 0), anchor: anchor, perspective: 0.55)
    }

    // MARK: Profondità

    /// Quante righe sopra la camera sta una riga (mai meno di zero: la riga che si scrive è sempre a fuoco).
    static func distance(_ focus: CGFloat, center: CGFloat, m: CodeMetrics) -> CGFloat { max(0, (focus - center) / m.line) }
    /// Da quante righe di distanza non si vede più niente: le righe che entrano in fondo all'elenco (`reach`) sono già oltre.
    static let gone: CGFloat = 12.5
    /// La sfocatura (in punti, per `k`) e la luce di una riga a quella distanza: nitida e piena a fuoco, poi via via.
    static func blur(_ d: CGFloat) -> CGFloat { ramp(d, [(0, 0), (1, 1.1), (2, 2.2), (3.5, 3.4), (5, 5), (12.5, 5.5)]) }
    static func fade(_ d: CGFloat) -> Double { Double(ramp(d, [(0, 1), (1, 0.8), (2, 0.62), (3.5, 0.47), (5, 0.32), (9, 0.2), (12.5, 0)])) }
    /// Una spezzata: il valore in `x` fra i punti dati (in ordine), fermo oltre il primo e l'ultimo.
    static func ramp(_ x: CGFloat, _ points: [(CGFloat, CGFloat)]) -> CGFloat {
        guard let first = points.first, x > first.0 else { return points.first?.1 ?? 0 }
        for (a, b) in zip(points, points.dropFirst()) where x <= b.0 {
            return a.1 + (b.1 - a.1) * (x - a.0) / (b.0 - a.0)
        }
        return points.last!.1
    }

    // MARK: Pezzi

    private func band(_ m: CodeMetrics, current: Int) -> some View {
        ZStack(alignment: .leading) {
            Rectangle().fill(Code.band.opacity(0.24))
            Rectangle().fill(Code.band.opacity(0.75)).frame(width: 3 * m.k)
        }
        .frame(width: size.width * 3, height: m.line)
        .offset(x: -m.font * 4.6)
    }

    /// Una riga al punto della canzone.
    private func row(_ index: Int, m: CodeMetrics, current: Bool) -> some View {
        let line = script.lines[index]
        let error = line.error != nil && time >= line.errorAt ? LockModel.ease((time - line.errorAt) / 0.25) : 0
        let width = line.error == nil ? 0 : Code.width(line, line.chars.count, m)
        return CodeRow(line: line, visible: line.visible(at: time), error: error, current: current, width: width, m: m).equatable()
    }

    private func reflection(_ index: Int, m: CodeMetrics) -> some View {
        let line = script.lines[index]
        return CodeLineText(line: line, visible: line.visible(at: time), font: m.font)
            .equatable()
            .frame(height: m.line * 0.8, alignment: .top)
            .scaleEffect(x: 1, y: -0.62, anchor: .top)
            .offset(x: CGFloat(line.lead) * m.char)
            .blur(radius: 2.4 * m.k)
            .opacity(0.16)
    }

    /// Il cursore: fermo e pieno mentre si scrive, lampeggia quando la riga aspetta (pause, musica ferma).
    private func cursor(_ index: Int, m: CodeMetrics) -> some View {
        let line = script.lines[index]
        let visible = line.visible(at: time)
        let lastTyped = visible > 0 ? line.reveal[visible - 1] : line.start
        let typing = playing && time - lastTyped < 0.45
        let on = typing || now.truncatingRemainder(dividingBy: 1.06) < 0.62
        let h = m.font * 1.22
        return RoundedRectangle(cornerRadius: 1.2 * m.k)
            .fill(.white)
            .frame(width: 2.8 * m.k, height: h)
            .shadow(color: Code.glow.opacity(0.9), radius: 7 * m.k)
            .opacity(on ? 1 : 0.12)
            .offset(x: CGFloat(line.lead) * m.char + Code.width(line, visible, m) - 1 * m.k, y: (m.line - h) / 2)
    }

    /// Il riquadro dei suggerimenti sotto il nome che si sta scrivendo: compare e se ne va in un attimo.
    @ViewBuilder
    private func suggestions(_ index: Int, m: CodeMetrics, ready: Bool) -> some View {
        let line = script.lines[index]
        // c'è già da prima, trasparente quanto basta per non vedersi: se nascesse quando compare, le sue scritte si
        // preparerebbero tutte in quel fotogramma, a metà della riga
        if let suggest = line.suggest {
            let show = ready ? min(LockModel.ease((time - suggest.from) / 0.1), 1 - LockModel.ease((time - suggest.to) / 0.15)) : 0
            CodeSuggestions(suggest: suggest, file: script.file, m: m)
                .equatable()
                .opacity(max(show, 0.004))
                .scaleEffect(0.96 + 0.04 * show, anchor: .topLeading)
                .offset(x: CGFloat(line.lead) * m.char + Code.width(line, suggest.column, m) - 12 * m.k)
        }
    }

    /// La linguetta del file e il percorso, in cima al foglio: si vedono all'inizio del brano, poi salgono via.
    private func tab(_ m: CodeMetrics) -> some View {
        let small = m.font * 0.5
        return VStack(alignment: .leading, spacing: m.line * 0.32) {
            HStack(spacing: 8 * m.k) {
                Image(systemName: "chevron.left.forwardslash.chevron.right").font(.system(size: small * 0.9, weight: .bold))
                    .foregroundStyle(Color(red: 1.0, green: 0.82, blue: 0.4))
                Text(verbatim: script.file).font(.system(size: small, weight: .semibold, design: .monospaced)).foregroundStyle(.white.opacity(0.85))
                Circle().fill(.white.opacity(0.6)).frame(width: 6 * m.k, height: 6 * m.k)
            }
            .padding(.horizontal, 14 * m.k)
            .padding(.vertical, 9 * m.k)
            .background(UnevenRoundedRectangle(topLeadingRadius: 8 * m.k, topTrailingRadius: 8 * m.k).fill(.white.opacity(0.07)))
            .overlay(alignment: .bottom) { Rectangle().fill(Code.band.opacity(0.9)).frame(height: 2 * m.k) }
            Text(verbatim: "src  ›  \(script.file)  ›  def \(script.name)")
                .font(.system(size: small * 0.92, weight: .medium, design: .monospaced))
                .foregroundStyle(.white.opacity(0.42))
        }
        .fixedSize()
        .offset(x: -m.font * 1.1)
    }
}

/// Una riga: il numero, il segno di riga cambiata, il codice e, se c'è, l'errore. Si ricalcola solo quando cambia
/// qualcosa di suo (le righe ferme, quasi tutte, a ogni fotogramma no).
struct CodeRow: View, Equatable {
    let line: CodeScript.Line
    let visible: Int
    /// Quanto si vede l'errore, da 0 a 1.
    let error: Double
    let current: Bool
    /// Quanto è largo il codice della riga, disegnato (per l'errore).
    let width: CGFloat
    let m: CodeMetrics

    nonisolated static func == (a: CodeRow, b: CodeRow) -> Bool {
        a.visible == b.visible && a.error == b.error && a.current == b.current && a.width == b.width && a.m == b.m
            && a.line.number == b.line.number && a.line.lead == b.line.lead && a.line.chars == b.line.chars
    }

    var body: some View {
        ZStack(alignment: .topLeading) {
            Text(verbatim: "\(line.number)")
                .font(.system(size: m.font * 0.62, weight: .medium, design: .monospaced))
                .foregroundStyle(.white.opacity(current ? 0.88 : 0.4))
                .frame(width: m.font * 2.4, height: m.line, alignment: .trailing)
                .offset(x: -m.font * 4.1)
            if line.lyric != nil {
                Capsule().fill(Color(red: 0.31, green: 0.64, blue: 1.0).opacity(current ? 0.95 : 0.6))
                    .frame(width: 3 * m.k, height: m.line * 0.42)
                    .offset(x: -m.font * 1.25, y: m.line * 0.29)
            }
            CodeLineText(line: line, visible: visible, font: m.font)
                .equatable()
                .frame(height: m.line, alignment: .leading)
                .offset(x: CGFloat(line.lead) * m.char)
            // come i suggerimenti: c'è da quando la riga compare, e si vede quando la riga è finita
            if let message = line.error {
                mark(message).opacity(max(error, 0.004))
            }
        }
    }

    /// Il codice sottolineato in rosso e l'etichetta dell'errore in fondo alla riga.
    private func mark(_ message: String) -> some View {
        let start = CGFloat(line.lead) * m.char
        return ZStack(alignment: .topLeading) {
            CodeSquiggle(step: 5 * m.k)
                .stroke(Code.error.opacity(0.9), style: StrokeStyle(lineWidth: 1.6 * m.k, lineCap: .round, lineJoin: .round))
                .frame(width: width, height: 4 * m.k)
                .offset(x: start, y: m.line * 0.74)
            HStack(spacing: 6 * m.k) {
                Image(systemName: "xmark.circle").font(.system(size: m.font * 0.42, weight: .semibold))
                Text(verbatim: message).font(.system(size: m.font * 0.5, weight: .medium, design: .monospaced))
            }
            .foregroundStyle(Code.error)
            .padding(.horizontal, 10 * m.k)
            .padding(.vertical, 5 * m.k)
            .background(RoundedRectangle(cornerRadius: 7 * m.k, style: .continuous).fill(Code.error.opacity(0.16)))
            .overlay(RoundedRectangle(cornerRadius: 7 * m.k, style: .continuous).stroke(Code.error.opacity(0.42), lineWidth: 1))
            .fixedSize()
            .frame(height: m.line, alignment: .center)
            .offset(x: start + width + m.font * 0.7)
        }
    }
}

/// Il testo di una riga di codice fin dove è scritto, coi suoi colori. Si ridisegna solo quando cambia quanto è scritto.
struct CodeLineText: View, Equatable {
    let line: CodeScript.Line
    let visible: Int
    let font: CGFloat

    nonisolated static func == (a: CodeLineText, b: CodeLineText) -> Bool {
        a.visible == b.visible && a.font == b.font && a.line.number == b.line.number && a.line.chars == b.line.chars
    }

    var body: some View {
        Text(Self.attributed(line, visible: visible, font: font))
            .lineLimit(1)
            .fixedSize()
    }

    static func attributed(_ line: CodeScript.Line, visible: Int, font: CGFloat) -> AttributedString {
        var out = AttributedString()
        for (text, ink) in runs(line, visible: visible) {
            var run = AttributedString(text)
            let base = Font.system(size: font, weight: ink == .keyword ? .semibold : .medium, design: .monospaced)
            run.font = Code.italic(ink) ? base.italic() : base
            run.foregroundColor = Code.color(ink)
            out += run
        }
        return out
    }

    /// Lo stesso testo senza colori, per misurarlo (`Code.width`).
    static func text(_ line: CodeScript.Line, visible: Int) -> String { runs(line, visible: visible).map(\.0).joined() }

    /// I pezzi dello stesso colore fin dove la riga è scritta. Se la riga ha dell'arabo o dell'ebraico, ogni pezzo sta
    /// chiuso fra due segni invisibili che tengono la riga da sinistra a destra: la parola araba si legge da destra
    /// com'è giusto, ma parentesi e virgolette restano al loro posto (senza, finivano dall'altra parte e girate).
    static func runs(_ line: CodeScript.Line, visible: Int) -> [(String, CodeScript.Ink)] {
        let count = min(visible, line.chars.count)
        let rtl = line.chars[..<count].contains { $0.unicodeScalars.contains(where: Self.rightToLeft) }
        var out: [(String, CodeScript.Ink)] = []
        var i = 0
        while i < count {
            let ink = line.inks[i]
            var j = i + 1
            while j < count, line.inks[j] == ink { j += 1 }
            let piece = String(line.chars[i..<j])
            out.append((rtl ? "\u{2066}" + piece + "\u{2069}" : piece, ink))
            i = j
        }
        if rtl, !out.isEmpty { out[0].0 = "\u{200E}" + out[0].0 }
        return out
    }
    static func rightToLeft(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x0590...0x08FF, 0xFB1D...0xFDFF, 0xFE70...0xFEFF: true
        default: false
        }
    }
}

/// Il riquadro dei suggerimenti, come in un editor: il nome giusto evidenziato in cima, due vicini, il file in fondo.
struct CodeSuggestions: View, Equatable {
    let suggest: CodeScript.Suggest
    let file: String
    let m: CodeMetrics

    nonisolated static func == (a: CodeSuggestions, b: CodeSuggestions) -> Bool {
        a.suggest.options == b.suggest.options && a.suggest.detail == b.suggest.detail && a.file == b.file && a.m == b.m
    }

    var body: some View {
        let text = m.font * 0.52
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(suggest.options.enumerated()), id: \.offset) { index, option in
                HStack(spacing: 9 * m.k) {
                    Text(verbatim: "ƒ")
                        .font(.system(size: text * 0.8, weight: .bold, design: .monospaced))
                        .foregroundStyle(Code.color(.keyword))
                        .frame(width: text * 1.2, height: text * 1.2)
                        .background(Circle().fill(Code.color(.keyword).opacity(0.18)))
                    Text(verbatim: option)
                        .font(.system(size: text, weight: index == 0 ? .semibold : .medium, design: .monospaced))
                        .foregroundStyle(.white.opacity(index == 0 ? 0.95 : 0.7))
                    Spacer(minLength: 18 * m.k)
                    if index == 0 {
                        Text(verbatim: suggest.detail)
                            .font(.system(size: text * 0.86, weight: .medium, design: .monospaced))
                            .foregroundStyle(.white.opacity(0.42))
                    }
                }
                .padding(.horizontal, 10 * m.k)
                .padding(.vertical, 6 * m.k)
                .background(RoundedRectangle(cornerRadius: 5 * m.k, style: .continuous).fill(index == 0 ? Code.band.opacity(0.42) : .clear))
            }
            Rectangle().fill(.white.opacity(0.1)).frame(height: 1).padding(.top, 4 * m.k)
            HStack {
                Text(verbatim: "function · \(file)")
                Spacer()
                Text(verbatim: "⇥")
            }
            .font(.system(size: text * 0.76, weight: .medium, design: .monospaced))
            .foregroundStyle(.white.opacity(0.36))
            .padding(.horizontal, 10 * m.k)
            .padding(.top, 5 * m.k)
            .padding(.bottom, 3 * m.k)
        }
        .padding(5 * m.k)
        .frame(minWidth: 330 * m.k, alignment: .leading)
        .fixedSize()
        .background(RoundedRectangle(cornerRadius: 10 * m.k, style: .continuous).fill(Color(red: 0.08, green: 0.075, blue: 0.16).opacity(0.94)))
        .overlay(RoundedRectangle(cornerRadius: 10 * m.k, style: .continuous).stroke(.white.opacity(0.13), lineWidth: 1))
        .shadow(color: .black.opacity(0.5), radius: 18 * m.k, y: 8 * m.k)
    }
}

/// La sottolineatura a onde degli errori.
struct CodeSquiggle: Shape {
    var step: CGFloat

    func path(in rect: CGRect) -> Path {
        var path = Path()
        let mid = rect.midY, amp = rect.height / 2
        path.move(to: CGPoint(x: rect.minX, y: mid))
        var x = rect.minX, up = true
        while x < rect.maxX {
            let next = min(rect.maxX, x + step)
            path.addQuadCurve(to: CGPoint(x: next, y: mid), control: CGPoint(x: (x + next) / 2, y: up ? mid - amp * 2 : mid + amp * 2))
            x = next; up.toggle()
        }
        return path
    }
}
