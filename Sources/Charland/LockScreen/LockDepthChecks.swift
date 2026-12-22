import AppKit
import SwiftUI

/// Le prove dell'orologio di Charland sul blocco (`LockDepth`), fuori schermo e senza toccare né la scrivania né le
/// impostazioni (le scelte si passano da riga di comando: `-lockDepthEffect YES -lockClockTall YES -lockClockAuto NO
/// -lockClockReach 0.6`).
///
/// `Charland --render-profondita <cartella> --sfondo <file> [--schermo 1710x1107] [--ora 4:26] [--fotogrammi]`
/// - `0-macos.jpg`: lo sfondo con l'orologio e l'accesso di macOS finti, com'è oggi;
/// - `1-chiusa.jpg`: con l'orologio di Charland alla sua altezza;
/// - `2-lettore.jpg`: col lettore della musica (le cifre si accorciano);
/// - `crescita/NNNN.jpg` (con `--fotogrammi`): le cifre che crescono dopo il blocco, 30 al secondo;
/// - stampa l'altezza scelta, quanto il soggetto copre le cifre e quanto la toppa differisce dallo sfondo sotto.
@MainActor
enum LockDepthChecks {
    /// La memoria di questo processo, adesso e nel momento peggiore, in MB (gli stessi numeri di `footprint`).
    static func footprint() -> (now: Double, peak: Double) {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        guard result == KERN_SUCCESS else { return (0, 0) }
        return (Double(info.phys_footprint) / 1_048_576, Double(info.ledger_phys_footprint_peak) / 1_048_576)
    }

    static func render(folder: String, wallpaper: String, screen: String?, time: String?, frames: Bool) -> Bool {
        let dir = URL(fileURLWithPath: folder)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let size = LockChecks.screenSize(screen) ?? CGSize(width: 1710, height: 1107)
        let scale: CGFloat = 2
        let url = URL(fileURLWithPath: wallpaper)
        let key = "prova|\(url.path)|\(Date().timeIntervalSince1970)"
        let started = Date()
        guard case .success(let scene) = LockDepthMaker.make(url: url, key: key, maskKey: key, size: size, scale: scale, plateRect: LockDepth.plateRect(size, scale: scale),
                                                                       subjectRect: LockDepthScene.subjectRect(size, plate: LockDepth.plateRect(size, scale: scale)),
                                                                       cut: LockSettings.shared.depthEffect) else {
            print("sfondo non leggibile"); return false
        }
        print(String(format: "scena pronta in %.0f ms, soggetto %@", Date().timeIntervalSince(started) * 1000, scene.subject == nil ? "no" : "sì"))
        let memory = Self.footprint()
        print(String(format: "memoria: %.0f MB dopo la scena, picco %.0f MB", memory.now, memory.peak))
        let settings = LockSettings.shared
        print(String(format: "impostazioni: profondità %@, espandibile %@, %@", settings.depthEffect ? "sì" : "no", settings.clockTall ? "sì" : "no",
                     settings.clockAuto ? "altezza automatica" : String(format: "a mano al %.0f%%", settings.clockHeight * 100)))
        // la prova non lascia ritagli nella cache
        let cached = LockDepthMaker.cacheFolder.appendingPathComponent(LockDepthMaker.name(key))
        try? FileManager.default.removeItem(at: cached.appendingPathExtension("png"))
        try? FileManager.default.removeItem(at: cached.appendingPathExtension("vuoto"))
        // l'effetto acceso su un orologio già pronto: prima la scena senza soggetto, poi la stessa col soggetto. La scelta
        // (davanti o dietro, e l'altezza) deve rifarsi, non restare quella di prima
        if settings.depthEffect, case .success(let bare) = LockDepthMaker.make(url: url, key: key, maskKey: key, size: size, scale: scale, plateRect: LockDepth.plateRect(size, scale: scale),
                                                                               subjectRect: LockDepthScene.subjectRect(size, plate: LockDepth.plateRect(size, scale: scale)), cut: false) {
            let limit = LockDepth.limit(LockLayout(size: size, notch: .zero), present: false, signs: true)
            func choose(_ limit: CGFloat) -> LockDepth.Choice { LockDepth.shared.choose(text: time ?? "4:26", size: size, limit: limit) }
            LockDepth.shared.use(bare)
            let before = choose(limit)
            LockDepth.shared.use(scene)
            let after = choose(limit)
            _ = choose(limit - 1)   // la memoria tiene una scelta sola: così quella dopo è un conto nuovo
            let fresh = choose(limit)
            let same = after.front == fresh.front && after.height == fresh.height
            print("effetto acceso dopo: \(before.front ? "davanti" : "dietro"), poi \(after.front ? "davanti" : "dietro"), da capo \(fresh.front ? "davanti" : "dietro"): \(same ? "a posto" : "SBAGLIATO")")
            if !same { return false }
        }
        LockDepth.shared.use(scene)
        guard let photo = NSImage(contentsOf: url) else { return false }

        let model = LockModel()
        model.direct = true
        model.size = size
        model.notch = LockChecks.notch(for: size)
        model.clockText = time ?? "4:26"
        model.clockDay = LockClockFace.day(Date())
        model.signs = [LockSign(kind: .weather, symbol: "cloud.sun.fill", text: "11°"), LockSign(kind: .claude, ring: 0.57, text: "57%"),
                       LockSign(kind: .agenda, symbol: "calendar", text: "9:45"), LockSign(kind: .battery, symbol: "battery.75percent", text: "62%")]
        model.shown = true
        model.depthOn = true

        func settle(present: Bool) -> LockDepth.Choice {
            model.present = present
            let L = LockLayout(size: size, notch: model.notch)
            let limit = LockDepth.limit(L, present: present, signs: true)
            let choice = LockDepth.shared.choose(text: model.clockText, size: size, limit: limit)
            model.depthFront = choice.front
            model.clockTarget = choice.height
            model.settle()
            if let grid = scene.grid {
                let cover = LockDepth.hidden(text: model.clockText, size: size, height: choice.height, scene: scene, grid: grid)
                print(String(format: "%@: altezza %.0f, cifre fino a %.0f punti (limite %.0f), soggetto %@, coperte %.0f%%, la più coperta %.0f%%",
                             present ? "col lettore" : "senza lettore", choice.height, LockDepth.digitsBottom(size: size, height: choice.height), limit,
                             choice.front ? "davanti" : "dietro", cover.total * 100, cover.worst * 100))
            } else {
                print(String(format: "%@: altezza %.0f, cifre fino a %.0f punti (limite %.0f), niente soggetto", present ? "col lettore" : "senza lettore",
                             choice.height, LockDepth.digitsBottom(size: size, height: choice.height), limit))
            }
            return choice
        }

        /// Lo sfondo come lo disegna macOS: a riempire lo schermo.
        func wallpaperView() -> some View {
            Image(nsImage: photo).resizable().aspectRatio(contentMode: .fill).frame(width: size.width, height: size.height).clipped()
        }
        func picture(_ name: String, depth: Bool, pixelScale: CGFloat = 1) {
            let view = ZStack(alignment: .topLeading) {
                wallpaperView()
                LockClock(size: size, flat: true)
                LockChecks.fakeLogin(size)
                if depth { LockStage(model: model, offscreen: true) }
            }
            .frame(width: size.width, height: size.height)
            .environment(\.colorScheme, .dark)
            write(view, name: name, scale: pixelScale)
        }
        func write(_ view: some View, name: String, scale: CGFloat) {
            let renderer = ImageRenderer(content: view)
            renderer.scale = scale
            guard let image = renderer.cgImage else { print("scatto \(name) non riuscito"); return }
            let rep = NSBitmapImageRep(cgImage: image)
            guard let data = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.88]) else { return }
            try? data.write(to: dir.appendingPathComponent(name + ".jpg"))
        }

        picture("0-macos", depth: false)
        // quanto costa scegliere l'altezza (si rifà a ogni minuto e, nelle impostazioni, a ogni passo della maniglia)
        let timing = Date()
        for _ in 0..<10 {
            _ = LockDepth.shared.choose(text: model.clockText, size: size, limit: LockDepth.limit(LockLayout(size: size, notch: model.notch), present: false, signs: true))
        }
        print(String(format: "scelta dell'altezza: %.1f ms", Date().timeIntervalSince(timing) * 100))
        let preview = settleChoice()
        // l'editor delle impostazioni, all'ora dello scatto (senza i controlli di AppKit, che fuori schermo non si disegnano)
        _ = preview
        let s = LockDepthPreview.width / size.width
        write(LockDepthPreview().frame(width: LockDepthPreview.width, height: size.height * s).environment(\.colorScheme, .dark), name: "3-anteprima", scale: 2)
        func settleChoice() -> LockDepth.Choice {
            LockDepth.shared.choose(text: model.clockText, size: size, limit: LockDepth.limit(LockLayout(size: size, notch: .zero), present: false, signs: true))
        }
        _ = settle(present: false)
        picture("1-chiusa", depth: true)
        fillMusic(model)
        _ = settle(present: true)
        picture("2-lettore", depth: true)

        // la toppa contro lo sfondo che c'è sotto, a pixel veri: deve sparire
        let plateOnly = ZStack(alignment: .topLeading) {
            wallpaperView()
            Image(decorative: scene.plate, scale: scene.scale).resizable()
                .frame(width: scene.plateRect.width, height: scene.plateRect.height)
                .offset(x: scene.plateRect.minX, y: scene.plateRect.minY)
        }.frame(width: size.width, height: size.height, alignment: .topLeading)
        let bare = ImageRenderer(content: wallpaperView().frame(width: size.width, height: size.height))
        bare.scale = scale
        let patched = ImageRenderer(content: plateOnly)
        patched.scale = scale
        if let a = bare.cgImage, let b = patched.cgImage {
            let diff = difference(a, b, in: LockDepthMaker.pixels(scene.plateRect, scale))
            print(String(format: "toppa contro sfondo: differenza media %.2f, massima %d (su 255)", diff.mean, diff.max))
        }

        // le cifre che crescono, come dopo il blocco: da quelle di macOS all'altezza scelta
        if frames {
            model.present = false
            let choice = settle(present: false)
            model.clockH = 100; model.clockV = 0; model.clockTarget = choice.height
            try? FileManager.default.createDirectory(at: dir.appendingPathComponent("crescita"), withIntermediateDirectories: true)
            var last = model.clockH
            var steps: [Double] = []
            for frame in 0..<48 {
                if frame % 2 == 0 { picture(String(format: "crescita/%04d", frame / 2), depth: true, pixelScale: 0.5) }
                _ = model.advance(1.0 / 60)
                steps.append(model.clockH - last)
                last = model.clockH
            }
            print("crescita, di quanto si allunga a ogni fotogramma (60 al secondo): " + steps.map { String(format: "%.1f", $0) }.joined(separator: " "))
        }
        return true
    }

    /// Il vetro vero, che `ImageRenderer` non disegna: `Charland --scatto-vetro <cartella> --sfondo <file> [--ora 4:26]
    /// [--altezza 240] [--dove dietro]`. Finestre fuori dagli schermi (con `--dove dietro`, al livello più basso, sotto
    /// lo sfondo della scrivania), fotografate con `screencapture -l`: l'orologio a grandezza vera sopra lo sfondo
    /// (`vetro.png`), lo sfondo da solo (`sfondo.png`), dove sono le cifre (`maschera.png`) e il pannello delle
    /// impostazioni con l'editor (`pannello.png`). Nessuno le vede e le impostazioni non si toccano.
    static func glassShot(folder: String, wallpaper: String, time: String?, height: Double?, place: String?) {
        let dir = URL(fileURLWithPath: folder)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let size = CGSize(width: 1710, height: 1107), scale: CGFloat = 2
        let url = URL(fileURLWithPath: wallpaper)
        let key = "prova|\(url.path)|\(Date().timeIntervalSince1970)"
        let plate = LockDepth.plateRect(size, scale: scale)
        guard case .success(let scene) = LockDepthMaker.make(url: url, key: key, maskKey: key, size: size, scale: scale, plateRect: plate,
                                                             subjectRect: LockDepthScene.subjectRect(size, plate: plate), cut: LockSettings.shared.depthEffect),
              let photo = NSImage(contentsOf: url) else { print("sfondo non leggibile"); exit(1) }
        let cached = LockDepthMaker.cacheFolder.appendingPathComponent(LockDepthMaker.name(key))
        try? FileManager.default.removeItem(at: cached.appendingPathExtension("png"))
        try? FileManager.default.removeItem(at: cached.appendingPathExtension("vuoto"))
        LockDepth.shared.use(scene, pinned: true)
        let text = time ?? "4:26"
        let limit = LockDepth.limit(LockLayout(size: size, notch: .zero), present: false, signs: true)
        let choice = LockDepth.shared.choose(text: text, size: size, limit: limit)
        let h = height ?? choice.height
        print(String(format: "altezza %.0f, soggetto %@", h, choice.front ? "davanti" : "dietro"))

        let level = place == "dietro" ? NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.minimumWindow))) : NSWindow.Level.normal
        func panel(_ view: some View, size: CGSize, x: CGFloat) -> NSWindow {
            let origin = place == "dietro" ? CGPoint(x: x, y: 0) : CGPoint(x: -30000 + x, y: -30000)
            let window = LockPanel(frame: CGRect(origin: origin, size: size))
            window.level = level
            window.isOpaque = true
            window.backgroundColor = .black
            window.contentView = NSHostingView(rootView: view.environment(\.colorScheme, .dark))
            window.orderFrontRegardless()
            return window
        }
        let face = ZStack(alignment: .topLeading) {
            Image(nsImage: photo).resizable().aspectRatio(contentMode: .fill).frame(width: size.width, height: size.height).clipped()
            LockDepthFace(scene: scene, size: size, text: text, day: LockClockFace.day(Date()), height: h, front: choice.front ? 1 : 0)
        }.frame(width: size.width, height: size.height)
        // il pannello vero delle impostazioni (la scena è fissata: aprendolo non rilegge la scrivania)
        let pane = LockScreenPane().frame(width: 620, height: 1000)
        let bare = Image(nsImage: photo).resizable().aspectRatio(contentMode: .fill).frame(width: size.width, height: size.height).clipped()
        let windows = [(panel(face, size: size, x: 0), "vetro"), (panel(bare, size: size, x: 0), "sfondo"),
                       (panel(pane, size: CGSize(width: 620, height: 1000), x: 0), "pannello")]
        // dove sono le cifre, pixel per pixel, per misurare il vetro dentro e fuori
        let digits = LockDepth.outline(text, size: size, height: h)
        let mask = ImageRenderer(content: ZStack(alignment: .topLeading) { Color.black; LockClockShape(outline: digits).fill(.white) }
            .frame(width: size.width, height: size.height))
        mask.scale = scale
        if let image = mask.cgImage, let data = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) {
            try? data.write(to: dir.appendingPathComponent("maschera.png"))
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) {
            for (window, name) in windows {
                let task = Process()
                task.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
                task.arguments = ["-x", "-o", "-l\(window.windowNumber)", dir.appendingPathComponent(name + ".png").path]
                try? task.run()
                task.waitUntilExit()
            }
            exit(0)
        }
    }

    /// La maniglia dell'editor tirata davvero: `Charland --prova-maniglia <sfondo> -lockClockTall YES -lockClockAuto YES`.
    /// L'editor in una finestra al livello più basso (sotto lo sfondo della scrivania, nessuno la vede), eventi del mouse
    /// finti mandati alla finestra: presa sulla maniglia, giù di 15 passi da 10 punti, su di 40, giù di 10, rilascio.
    /// Stampa a ogni passo dove è il puntatore e dove finiscono le cifre (punti dell'anteprima), l'altezza e se è
    /// automatica. Le impostazioni cambiano solo in memoria (`LockSettings.persists`).
    static func handleTest(wallpaper: String) {
        LockSettings.persists = false
        let size = CGSize(width: 1710, height: 1107), scale: CGFloat = 2
        let url = URL(fileURLWithPath: wallpaper)
        let key = "prova|\(url.path)|\(Date().timeIntervalSince1970)"
        let plate = LockDepth.plateRect(size, scale: scale)
        guard case .success(let scene) = LockDepthMaker.make(url: url, key: key, maskKey: key, size: size, scale: scale, plateRect: plate,
                                                             subjectRect: LockDepthScene.subjectRect(size, plate: plate), cut: LockSettings.shared.depthEffect) else { print("sfondo non leggibile"); exit(1) }
        let cached = LockDepthMaker.cacheFolder.appendingPathComponent(LockDepthMaker.name(key))
        try? FileManager.default.removeItem(at: cached.appendingPathExtension("png"))
        try? FileManager.default.removeItem(at: cached.appendingPathExtension("vuoto"))
        LockDepth.shared.use(scene, pinned: true)
        let width: CGFloat = 600, s = width / size.width, height = size.height * s
        let window = LockPanel(frame: CGRect(x: 0, y: 0, width: width, height: height))
        window.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.minimumWindow)))
        window.isOpaque = true
        window.ignoresMouseEvents = false
        window.contentView = NSHostingView(rootView: LockDepthPreview().frame(width: width, height: height).environment(\.colorScheme, .dark))
        window.orderFrontRegardless()

        Task { @MainActor in
            let lock = LockSettings.shared
            var number = 0
            var pointer = CGPoint.zero
            @MainActor func send(_ type: NSEvent.EventType) {
                number += 1
                // dall'alto (vista) al basso (finestra)
                guard let event = NSEvent.mouseEvent(with: type, location: CGPoint(x: pointer.x, y: height - pointer.y), modifierFlags: [],
                                                     timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                                                     eventNumber: number, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1) else { return }
                window.sendEvent(event)
            }
            @MainActor func report(_ label: String) {
                let now = LockDepthPreview.snapshot(Date(), scene: scene)
                print(String(format: "%@ puntatore %.1f, cifre fino a %.1f, altezza %.1f (massimo %.1f), %@", label, pointer.y,
                             LockDepth.digitsBottom(size: size, height: now.choice.height) * s, now.choice.height, now.maxH,
                             lock.clockAuto ? "automatica" : String(format: "a mano %.3f", lock.clockHeight)))
            }
            try? await Task.sleep(for: .seconds(1.5))
            let now = LockDepthPreview.snapshot(Date(), scene: scene)
            let box = LockDepthPreview.frameRect(now.text, size: size, height: now.choice.height)
            // la maniglia: il cerchio nell'angolo in basso a destra della cornice
            pointer = CGPoint(x: box.maxX * s, y: box.maxY * s)
            report("prima:   ")
            var steps: [(NSEvent.EventType, CGFloat)] = [(.leftMouseDown, 0)]
            steps += Array(repeating: (.leftMouseDragged, 10), count: 15)
            steps += Array(repeating: (.leftMouseDragged, -10), count: 40)
            steps += Array(repeating: (.leftMouseDragged, 10), count: 10)
            steps.append((.leftMouseUp, 0))
            for (i, step) in steps.enumerated() {
                pointer.y += step.1
                send(step.0)
                try? await Task.sleep(for: .milliseconds(30))
                report(String(format: "passo %2d", i))
            }
            report("rilascio:")
            exit(0)
        }
    }

    private static func fillMusic(_ model: LockModel) {
        LockChecks.fill(model, artwork: nil, text: false, rate: 0)
        model.present = true
    }

    /// Differenza media e massima fra due immagini, canale per canale, dentro `rect` (pixel, dall'alto).
    static func difference(_ a: CGImage, _ b: CGImage, in rect: CGRect) -> (mean: Double, max: Int) {
        func pixels(_ image: CGImage) -> [UInt8]? {
            let w = image.width, h = image.height
            guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            guard let data = ctx.data?.assumingMemoryBound(to: UInt8.self) else { return nil }
            return Array(UnsafeBufferPointer(start: data, count: w * h * 4))
        }
        guard a.width == b.width, a.height == b.height, let pa = pixels(a), let pb = pixels(b) else { return (-1, -1) }
        let r = rect.intersection(CGRect(x: 0, y: 0, width: a.width, height: a.height))
        var sum = 0, count = 0, worst = 0
        for y in Int(r.minY)..<Int(r.maxY) {
            for x in Int(r.minX)..<Int(r.maxX) {
                let i = (y * a.width + x) * 4
                for c in 0..<3 { let d = abs(Int(pa[i + c]) - Int(pb[i + c])); sum += d; worst = max(worst, d) }
                count += 3
            }
        }
        return (count > 0 ? Double(sum) / Double(count) : 0, worst)
    }
}
