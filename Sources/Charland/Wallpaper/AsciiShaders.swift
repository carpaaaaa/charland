import Foundation

/// Gli shader degli sfondi ASCII, in Metal Shading Language dentro una stringa: si compilano all'avvio dello sfondo
/// (`makeLibrary(source:)`), così il progetto non ha file `.metal` e si costruisce anche senza la Metal Toolchain.
///
/// Lo stile non è un filtro che traduce un'immagine in caratteri: ogni materiale ha i suoi segni. Il terreno è una
/// griglia ariosa di `< = > ; ~`, l'erba sono fili disegnati sopra la griglia, la figura ha i segni incollati al
/// tessuto in file, come su una stoffa. Nel campo del samurai la notte fa la profondità: verso l'orizzonte tutto si
/// spegne e si fa freddo, la luna cade a pozze che il vento sposta, i segni del terreno vengono dalla luce che arriva
/// e l'erba cresce a chiazze (radure, verde, ciuffi alti).
///
/// Le celle del mondo sono numeri interi (lo scorrimento non perde precisione dopo ore) e il caso viene da un hash
/// su interi: la stessa cella dà sempre lo stesso segno, su qualunque scheda grafica.
enum AsciiShaders {
    /// I segni dell'atlante, nell'ordine in cui gli shader li chiamano per numero. Si aggiunge solo in coda: i
    /// numeri di quelli che ci sono non devono cambiare.
    static let glyphs = Array(" <=>;~:.-+*#/\\()|!ZS7o0@%xcsur^v',BHMRT\"")
    /// L'atlante è una griglia di 8 × 8 caselle.
    static let atlasColumns = 8

    /// Il sorgente di una scena. Il motore cerca le funzioni per nome (`cellFS`, `groundFS`, `grassVS`, `heroVS`,
    /// `heroFS`, `dotsVS`, `dotsFS`): ogni scena porta le sue con quei nomi; in comune restano le basi, il campo
    /// della scia e la forma del filo d'erba.
    /// Nella scena del campo cammina la figura scelta: il samurai o la ragazza.
    static func source(for scene: AsciiScene, figure walker: AsciiFigure = .samurai) -> String {
        switch scene {
        case .samurai: common + (walker == .girl ? girlFlag : "") + field + piece(ground, "CHARLAND_ASCII_GROUND") + grassShape + piece(grass, "CHARLAND_ASCII_GRASS")
            + piece(dots, "CHARLAND_ASCII_DOTS") + piece(figure, "CHARLAND_ASCII_FIGURA")
            + (walker == .girl ? piece(girl, "CHARLAND_ASCII_RAGAZZA") : piece(samurai, "CHARLAND_ASCII_SAMURAI"))
            + piece(props, "CHARLAND_ASCII_PROPS")
        case .nimbo: common + field + nimboShared + piece(nimboSky, "CHARLAND_ASCII_NIMBOSKY") + grassShape
            + piece(nimboGrass, "CHARLAND_ASCII_NIMBOGRASS") + piece(nimboDots, "CHARLAND_ASCII_NIMBODOTS") + piece(nimboHero, "CHARLAND_ASCII_NIMBO")
        }
    }

    /// Con la ragazza le faville restano quelle azzurre (il samurai ha le braci). Sta in testa perché le faville vengono
    /// prima della figura nel sorgente.
    private static let girlFlag = "#define WALKER_GIRL 1\n"

    /// Solo nelle build di prova: un pezzo (la figura, le cose lungo la strada, il terreno, l'erba, le lucciole) si
    /// può leggere da un file (variabile d'ambiente col percorso), così si ritocca senza ricompilare l'app.
    private static func piece(_ built: String, _ key: String) -> String {
        #if DEBUG
        if let path = ProcessInfo.processInfo.environment[key], let text = try? String(contentsOfFile: path, encoding: .utf8) { return text }
        #endif
        return built
    }

    // MARK: - In comune

    private static let common = """
    #include <metal_stdlib>
    using namespace metal;

    #define PI 3.14159265f
    #define ATL 8.0f

    // Lo stesso ordine e gli stessi tipi di `AsciiUniforms` in Swift.
    struct U {
        float2 res; float2 cell;
        int2 scrollCell; float2 scrollFrac;
        int2 windCell; float2 windFrac;
        float2 anchor; float2 dir;
        float2 mouse; float glyph; float time;
        float k; float stoneFrac; float sinP; float cosP;
        int stoneIdx; int mode; float mouseOn; float phase;
        float4 look;
        float2 fres; float2 delta;
        float2 a; float2 b;
        float on; float dt; float hero; float heading;
        float gaitS; float gaitD; float2 spare;
        float4 tint;
    };
    // Per le passate a istanze.
    struct D { int cols; int rowStart; int perCell; int margin; int kind; int p0; int p1; int p2; };

    struct VFull { float4 pos [[position]]; };

    static inline uint hashu(uint2 v) {
        v = v * 1664525u + 1013904223u;
        v.x += v.y * 1664525u; v.y += v.x * 1664525u;
        v ^= v >> 16u;
        v.x += v.y * 1664525u; v.y += v.x * 1664525u;
        v ^= v >> 16u;
        return v.x ^ v.y;
    }
    // Il tempo degli shader riparte ogni 4096 s (di più un float non lo tiene preciso). Perché in quel momento non
    // salti niente, ogni pulsazione fa un numero intero di giri nel periodo e ogni ritmo un numero intero di battiti:
    // la correzione è di un millesimo e mezzo di radiante al secondo, non si vede.
    static inline float loopw(float w) { return round(w * 651.89865f) * 0.0015339808f; }
    static inline float loopr(float r) { return round(r * 4096.0f) / 4096.0f; }

    static inline float h1(int2 c, int seed) {
        return float(hashu(uint2(c) + uint(seed) * 2654435769u) >> 8) * (1.0f / 16777216.0f);
    }

    // rumore liscio su un reticolo di n celle; le celle del mondo sono sempre positive
    static float vnoise(int2 c, float2 f, int n, int seed) {
        int2 L = c / n;
        float2 t = (float2(c - L * n) + f) / float(n);
        t = t * t * (3.0f - 2.0f * t);
        float a = h1(L, seed), b = h1(L + int2(1, 0), seed), d = h1(L + int2(0, 1), seed), e = h1(L + int2(1, 1), seed);
        return mix(mix(a, b, t.x), mix(d, e, t.x), t.y);
    }

    struct Zone { float tall; float hollow; float red; float gust; };

    // la distanza dalla linea di marcia, in metri di schermo
    static float corridor(float2 px, constant U &u) {
        float2 d = px - u.anchor;
        return abs(d.x * -u.dir.y + d.y * u.dir.x) / u.k;
    }

    static Zone zones(int2 c, float2 f, float2 px, constant U &u) {
        Zone z;
        float cor = smoothstep(0.55f, 1.5f, corridor(px, u));
        z.tall = smoothstep(0.58f, 0.68f, vnoise(c, f, 30, 11) * 0.75f + vnoise(c, f, 9, 12) * 0.25f);
        z.hollow = smoothstep(0.66f, 0.72f, vnoise(c, f, 26, 21) * 0.8f + vnoise(c, f, 7, 22) * 0.2f) * cor;
        z.tall *= 1.0f - z.hollow;
        z.red = smoothstep(0.80f, 0.86f, vnoise(c, f, 13, 31)) * (1.0f - z.hollow);
        float2 g = f + u.windFrac; int2 gc = c + u.windCell + int2(floor(g)); g = fract(g);
        float n = vnoise(gc, g, 16, 41);
        z.gust = smoothstep(0.52f, 0.86f, n);
        return z;
    }

    // le pietre del sentiero: distanza con segno in px, q = coordinate dentro la pietra, sid = quale
    static float stone(float2 px, constant U &u, thread float2 &q, thread int &sid) {
        float SP = 0.66f * u.k;
        float2 d = px - u.anchor;
        float a = dot(d, u.dir) + u.stoneFrac;
        float p = d.x * -u.dir.y + d.y * u.dir.x;
        // le pietre stanno tutte entro 0,6 metri dalla linea di marcia: più in là niente conti
        if (abs(p) > 0.62f * u.k) { q = float2(0.0f); sid = 0; return 1e4f; }
        float kf = floor(a / SP);
        sid = u.stoneIdx + int(kf);
        int2 hc = int2(sid, 7);
        float present = step(h1(hc, 51), 0.86f);
        float2 c = float2((kf + 0.5f + (h1(hc, 52) - 0.5f) * 0.3f) * SP, (h1(hc, 53) - 0.5f) * 0.34f * u.k + sin(float(sid) * 0.37f) * 0.16f * u.k);
        float2 w = float2(a, p) - c;
        q = w.x * u.dir + w.y * float2(-u.dir.y, u.dir.x);     // di nuovo dritto sullo schermo
        float r = (h1(hc, 54) - 0.5f) * 0.5f;
        float2 qq = float2(q.x * cos(r) - q.y * sin(r), q.x * sin(r) + q.y * cos(r));
        float2 hf = float2(0.24f + 0.08f * h1(hc, 55), 0.14f + 0.05f * h1(hc, 56)) * u.k;
        float2 e = abs(qq) - hf + 0.05f * u.k;
        float sd = length(max(e, 0.0f)) + min(max(e.x, e.y), 0.0f) - 0.05f * u.k;
        return mix(1e4f, sd, present);
    }

    // il campo della scia: spinta (rg) e calore (b)
    static float4 fieldAt(float2 px, constant U &u, texture2d<float> t, sampler s) {
        return t.sample(s, px / u.res, level(0));
    }

    // la luce che la figura porta con sé, sul terreno
    static float heroLight(float2 px, constant U &u) {
        float2 d = (px - u.anchor) / u.k; d.y /= u.sinP; d.y += 0.5f;
        return exp(-dot(d, d) / 3.2f);
    }

    // Il colore degli effetti del cursore: quello di serie, o quello scelto (a = 1), chiaro quanto quello di serie e con
    // appena un filo di bianco se quello di serie era quasi bianco (di più e i colori sembrano tutti uguali).
    static float3 effectTint(float3 builtIn, constant U &u) {
        if (u.tint.a < 0.5f) return builtIn;
        float hi = max(builtIn.r, max(builtIn.g, builtIn.b)), lo = min(builtIn.r, min(builtIn.g, builtIn.b));
        float white = clamp(lo / max(hi, 1e-3f) - 0.80f, 0.0f, 0.15f);
        return mix(u.tint.rgb, float3(1.0f), white) * hi;
    }

    static float2 atlasUV(float idx, float2 uvg) { return (float2(fmod(idx, ATL), floor(idx / ATL)) + uvg) / ATL; }
    static float2 toClip(float2 px, constant U &u) { return float2(px.x / u.res.x * 2.0f - 1.0f, 1.0f - px.y / u.res.y * 2.0f); }
    static float2 corner6(uint k) {
        return float2((k == 0 || k == 2 || k == 3) ? -1.0f : 1.0f, (k == 0 || k == 1 || k == 4) ? -1.0f : 1.0f);
    }
    static float2 rot2(float2 v, float a) { float c = cos(a), s = sin(a); return float2(v.x * c - v.y * s, v.x * s + v.y * c); }

    vertex VFull fullVS(uint vid [[vertex_id]]) {
        float2 p = float2(float((vid << 1) & 2), float(vid & 2));
        VFull o; o.pos = float4(p * 2.0f - 1.0f, 0.0f, 1.0f); return o;
    }

    """

    // MARK: - Il campo della scia

    /// La memoria del cursore, a un ottavo della misura: scorre col mondo, si spegne da sola in un secondo circa.
    private static let field = """
    static float segDist(float2 p, float2 a, float2 b) {
        float2 pa = p - a, ba = b - a;
        float h = clamp(dot(pa, ba) / max(dot(ba, ba), 1e-4f), 0.0f, 1.0f);
        return length(pa - ba * h);
    }

    fragment float4 fieldFS(VFull in [[stage_in]], constant U &u [[buffer(0)]], texture2d<float> prev [[texture(0)]], sampler lin [[sampler(1)]]) {
        float2 px = in.pos.xy * (u.res / u.fres);
        float2 src = px + u.delta;
        float4 v = prev.sample(lin, src / u.res, level(0));
        float2 push = (v.rg - 0.5f) * 2.0f; float heat = v.b;
        push *= exp(-u.dt / 0.75f); heat *= exp(-u.dt / 1.05f);
        push -= sign(push) * min(abs(push), float2(0.006f)); heat = max(heat - 0.004f, 0.0f);
        if (u.on > 0.5f) {
            float2 mv = u.b - u.a; float sp = length(mv) / max(u.dt, 1e-3f) / u.k;   // metri al secondo
            float d = segDist(px, u.a, u.b) / u.k;
            float w = exp(-d * d / 0.20f);
            float k = clamp(sp / 4.0f, 0.0f, 1.0f);
            if (sp > 0.02f) push += normalize(mv) * w * (0.35f + 0.65f * k) * 0.55f * min(u.dt * 60.0f, 2.0f);
            heat = max(heat, w * (0.30f + 0.70f * k));
        }
        if (u.hero > 0.5f) {
            float2 d = (px - u.anchor - u.dir * 0.05f * u.k) / u.k; d.y *= 1.6f;
            float w = exp(-dot(d, d) / 0.045f);
            push += u.dir * w * 0.10f * min(u.dt * 60.0f, 2.0f);
        }
        push = clamp(push, -1.0f, 1.0f);
        return float4(push * 0.5f + 0.5f, clamp(heat, 0.0f, 1.0f), 1.0f);
    }

    """

    // MARK: - Il terreno

    /// La griglia dei segni. Quale segno, che colore e quanta luce si decidono una volta per cella, su una tela
    /// piccola quanto la griglia (`cellFS`); la passata a tutto schermo (`groundFS`) legge la cella e disegna il
    /// segno. Solo le pietre del sentiero, che hanno una griglia loro più fitta, si calcolano punto per punto.
    /// Il segno lo decide la luce che arriva (luna a pozze, profondità, lanterne, figura): al buio quasi niente.
    private static let ground = """
    // La profondità. La camera non ha prospettiva, quindi la distanza la dice la luce: verso l'orizzonte (in alto sullo
    // schermo) tutto si spegne e si fa freddo come nella nebbia, in primo piano appena. La luna cade a pozze che il vento
    // porta piano, come nuvole che passano. Le usano anche l'erba e le cose lungo la strada.
    static float depthFar(float2 px, constant U &u) { return smoothstep(0.4f, 6.5f, (u.anchor.y - px.y) / u.k); }
    static float depthNear(float2 px, constant U &u) { return smoothstep(1.2f, 4.5f, (px.y - u.anchor.y) / u.k); }
    // quanta luce resta a quella profondità
    static float depthLight(float2 px, constant U &u) { return (1.0f - 0.40f * depthFar(px, u)) * (1.0f - 0.18f * depthNear(px, u)); }
    // il colore a quella profondità: verso l'orizzonte meno saturo, più freddo e più scuro
    static float3 depthFog(float3 col, float2 px, constant U &u) {
        float f = depthFar(px, u);
        float3 cold = float3(dot(col, float3(0.30f, 0.40f, 0.30f))) * float3(0.62f, 0.74f, 1.0f);
        return mix(col, cold, f * 0.45f) * depthLight(px, u);
    }
    // la luna sulla cella c (f: il punto dentro la cella), da 0,80 sotto le nuvole a 1,15 nelle pozze: leggere, perché
    // un'ombra più fonda spegneva lo schermo quando la figura ci camminava dentro a lungo; il vento a metà
    // velocità, senza perdere la mezza cella quando quella del vento è dispari (le pozze farebbero un passo indietro)
    static float moonLight(int2 c, float2 f, constant U &u) {
        float2 g = f + (float2(u.windCell & 1) + u.windFrac) * 0.5f; int2 gc = c + (u.windCell >> 1) + int2(floor(g)); g = fract(g);
        float m = vnoise(gc, g, 46, 91) * 0.75f + vnoise(gc, g, 17, 92) * 0.25f;
        return mix(0.80f, 1.15f, smoothstep(0.36f, 0.66f, m));
    }

    // Le cose lungo la strada che fanno luce: le lanterne di carta (gialle), le lanterne di pietra, gli shoji accesi delle
    // case. Swift manda dove poggiano, il tipo e il seme; qui si decide dove sta la luce, di che colore e quanto arriva.
    struct PL { float2 base; int seed; int kind; };

    // dove sta la luce (metri dal punto d'appoggio: x di lato, y in su, z verso chi guarda), il colore, il raggio, e quanto
    // si allarga di lato (le case fanno luce da tutta la facciata)
    static void lampOf(int kind, int seed, float t, thread float3 &at, thread float3 &col, thread float &R, thread float &wide) {
        float s0 = float(seed & 255);
        wide = 1.0f;
        if (kind == 4) {
            // la lanterna gialla: l'andon (seme pari) fa luce più in basso e più larga, il toro dalle sue finestre
            col = float3(1.0f, 0.82f, 0.36f);
            if ((seed & 1) == 0) { at = float3(0.0f, 0.50f, 0.0f); R = 1.45f; }
            else { at = float3(0.0f, 0.78f, 0.0f); R = 1.30f; }
            // la fiamma dentro la carta: respira piano, a volte trema
            float fl = 0.90f + 0.06f * sin(t * loopw(1.3f) + s0) + 0.04f * sin(t * loopw(4.7f) + s0 * 1.7f) * sin(t * loopw(0.37f) + s0);
            col *= fl;
        } else {
            // la casa: la luce degli shoji sulla pedana e davanti, che respira con loro (la kura ne ha poca)
            int type = seed % 5;
            float ph = h1(int2(seed, 83), 300) * 6.28f;
            float fl = 0.86f + 0.07f * sin(t * loopw(0.83f) + ph) + 0.05f * sin(t * loopw(2.9f) + ph * 2.0f) * sin(t * loopw(0.31f) + ph);
            at = float3(0.0f, 0.90f, type == 4 ? 0.10f : -0.20f); R = type == 4 ? 0.9f : 1.25f; wide = type == 4 ? 1.0f : 1.9f;
            col = float3(1.0f, 0.70f, 0.40f) * (type == 4 ? 0.30f : (type == 3 ? 0.55f : 0.75f)) * fl;
        }
    }
    // quanta luce arriva in un punto: d = dal punto d'appoggio della cosa al punto, in metri (x di lato, y in su, z verso
    // chi guarda)
    static float3 lampAt(float3 d, int kind, int seed, float t) {
        float3 at, col; float R, wide;
        lampOf(kind, seed, t, at, col, R, wide);
        float3 q = d - at; q.x /= wide; q *= 0.80f;                 // le pozze di luce larghe un quarto in più
        float r2 = dot(q, q) / (R * R);
        return col * (exp(-r2) + 0.12f / (1.0f + 4.0f * r2)) * step(r2, 9.0f);
    }
    // sul terreno, in un punto dello schermo
    static float3 lampGround(float2 px, constant U &u, constant PL *lamps) {
        int n = int(u.spare.x + 0.5f);
        float3 acc = float3(0.0f);
        for (int i = 0; i < n; i++) {
            float2 d = (px - lamps[i].base) / u.k;
            acc += lampAt(float3(d.x, 0.0f, d.y / u.sinP), lamps[i].kind, lamps[i].seed, u.time);
        }
        return acc;
    }
    // su una cosa: p è il punto della cosa, in metri dal suo punto d'appoggio `base` sullo schermo
    // (`self` è il seme della cosa: la sua luce non la illumina, tranne le case, che la spandono sulla loro pedana)
    static float3 lampOn(float2 base, float3 p, constant U &u, constant PL *lamps, int self) {
        int n = int(u.spare.x + 0.5f);
        float3 acc = float3(0.0f);
        for (int i = 0; i < n; i++) {
            if (lamps[i].seed == self && all(abs(lamps[i].base - base) < 0.5f)) continue;
            float2 d = (base - lamps[i].base) / u.k;
            acc += lampAt(float3(d.x + p.x, p.y, d.y / u.sinP + p.z), lamps[i].kind, lamps[i].seed, u.time);
        }
        return acc;
    }

    // la luce della figura, l'ombra sotto i piedi e il cursore: uguale per le celle del terreno e per le pietre
    static void lightAndCursor(float2 px, float2 center, int2 c, bool onStone, float4 fl, constant U &u, constant PL *lamps,
                               thread float &idx, thread float &bright, thread float3 &col) {
        float hl = heroLight(px, u);
        // poca: il terreno dietro la figura non deve schiarirsi tanto da toglierle lo stacco
        bright *= 1.0f + 0.9f * hl;
        col = mix(col, float3(0.86f, 0.93f, 1.0f), hl * 0.45f);
        float2 sh = (px - u.anchor) / u.k; sh.y /= u.sinP;
        float2 shs = sh * float2(2.4f, 3.2f);
        bright *= 1.0f - 0.75f * exp(-dot(shs, shs));
        // le lanterne e gli shoji accesi: attorno i segni si scaldano e si fanno più pieni
        float3 lc = lampGround(center, u, lamps);
        float lum = max(lc.r, max(lc.g, lc.b));
        if (lum > 0.004f) {
            // i segni restano quelli del campo, si scaldano; solo proprio sotto la luce qualcuno si fa stella
            float thl = h1(c, 76);
            if (lum > 0.62f + thl * 0.5f && !onStone && idx > 0.5f) idx = thl < 0.5f ? 10.0f : 9.0f;
            bright *= 1.0f + 1.9f * lum;
            col = mix(col, lc / lum, min(lum * 1.4f, 0.85f));
        }

        float2 push = (fl.rg - 0.5f) * 2.0f; float heat = fl.b;
        float thr = h1(c, 70);
        if (u.mode == 1) {
            // scia: i segni si girano nel verso del passaggio e si accendono, poi tornano
            if (heat > 0.06f + thr * 0.5f && !onStone) {
                float ax = abs(push.x), ay = abs(push.y);
                if (ax + ay > 0.05f) idx = ax > ay * 1.3f ? (push.x > 0.0f ? 3.0f : 1.0f) : (ay > ax * 1.3f ? (push.y > 0.0f ? 31.0f : 30.0f) : (push.x * push.y > 0.0f ? 13.0f : 12.0f));
                else idx = 9.0f;
            }
            bright += heat * (0.7f + 0.9f * thr);
            col = mix(col, effectTint(float3(0.92f, 0.97f, 1.0f), u), clamp(heat * 1.4f, 0.0f, 1.0f));
        } else if (u.mode == 2) {
            // macchia: bordo sfrangiato, i segni si rimescolano e scaldano
            float goo = 0.0f;
            if (u.mouse.x > -0.5f) {
                float d = distance(center, u.mouse) / u.k;
                float fray = thr * 0.42f + sin(u.time * loopw(1.5f) + h1(c, 71) * 6.28f) * 0.07f;
                goo = (1.0f - smoothstep(0.14f, 0.95f, d + fray)) * u.mouseOn;
            }
            goo = max(goo, heat * 0.75f * step(thr, heat * 1.6f));
            if (goo > 0.0f) {
                float turn = floor(u.time / 0.11f + h1(c, 72) * 3.0f);
                if (h1(c + int2(int(turn) * 7, int(turn) * 3), 73) < goo * 1.3f) idx = 1.0f + floor(h1(c + int2(int(turn), 0), 74) * 24.0f);
                col = mix(col, mix(effectTint(float3(1.0f, 0.62f, 0.30f), u), effectTint(float3(1.0f, 0.86f, 0.70f), u), goo), min(goo * 1.5f, 1.0f));
                bright = mix(bright, 1.0f, min(goo * 1.4f, 1.0f));
            }
        } else if (u.mode == 3) {
            // lanterna: il cursore fa luce calda, i segni si fanno più pieni vicino
            float L = 0.0f;
            if (u.mouse.x > -0.5f) { float2 d = (px - u.mouse) / u.k; d.y /= u.sinP; L = exp(-dot(d, d) / 1.1f) * u.mouseOn; }
            L = max(L, heat * 0.5f);
            if (L > 0.12f + thr * 0.7f && !onStone) {
                float k = (L - 0.12f) * 1.5f + thr * 0.35f;
                idx = k < 0.3f ? 9.0f : (k < 0.55f ? 10.0f : (k < 0.8f ? 11.0f : 24.0f));
            }
            bright *= 1.0f + 1.7f * L;
            col = mix(col, effectTint(float3(1.0f, 0.70f, 0.40f), u), min(L * 1.6f, 1.0f));
        }
    }

    struct CellOut { float4 ink [[color(0)]]; float4 zone [[color(1)]]; };

    // Il soffio (cursore senza luce): di quanto il cursore sposta un punto, in pixel. Lo allontana da sé, come una mano
    // che passa nell'erba, e lo trascina un poco dove è passato; poi la scia si spegne e il punto torna.
    static float2 breezeAt(float2 px, constant U &u, texture2d<float> fieldT, sampler lin) {
        float2 push = (fieldAt(px, u, fieldT, lin).rg - 0.5f) * 2.0f;
        float2 D = push * 0.55f * u.cell.x;
        if (u.mouse.x > -0.5f) {
            float2 r = (px - u.mouse) / u.k; r.y /= u.sinP;
            float d = length(r);
            float w = exp(-d * d / 0.30f) * u.mouseOn * smoothstep(0.02f, 0.30f, d);
            D += r / max(d, 1e-4f) * float2(1.0f, u.sinP) * w * 0.80f * u.cell.x;
        }
        return D;
    }

    // una cella per pixel: rgb = colore per luce, a = quale segno; poi erba alta e vuoto, per il fondo
    fragment CellOut cellFS(VFull in [[stage_in]], constant U &u [[buffer(0)]], constant PL *lamps [[buffer(2)]],
                           texture2d<float> fieldT [[texture(1)]], sampler lin [[sampler(1)]]) {
        int2 lc = int2(in.pos.xy);
        int2 c = u.scrollCell + lc;
        float2 center = (float2(lc) + 0.5f) * u.cell - u.scrollFrac;
        Zone z = zones(c, float2(0.5f), center, u);

        // quale segno: file di < e = con qualche ; > ~
        float r = h1(c, 1), m = vnoise(c, float2(0.5f), 5, 2);
        float idx = 1.0f;
        float t = r + (m - 0.5f) * 0.5f;
        if (r < 0.07f) idx = 0.0f;
        else if (t < 0.40f) idx = 1.0f;
        else if (t < 0.72f) idx = 2.0f;
        else if (t < 0.88f) idx = 4.0f;
        else if (t < 0.95f) idx = 3.0f;
        else idx = 5.0f;
        float bright = (0.26f + 0.26f * vnoise(c, float2(0.5f), 11, 3) + 0.09f * h1(c, 4)) * moonLight(c, float2(0.5f), u);
        float3 col = float3(0.66f, 0.70f, 0.78f);
        // la folata passa: qualche = diventa ~
        if (z.gust > 0.5f && idx == 2.0f && h1(c, 5) < z.gust * 0.6f) idx = 5.0f;
        // erba alta: i segni si diradano sotto i fili
        bright *= 1.0f - 0.35f * z.tall;
        // il vuoto scuro: quasi niente, puntini che si accendono piano
        if (z.hollow > h1(c, 6) * 0.9f + 0.05f) {
            float tw = h1(c, 7);
            idx = tw < 0.07f ? 7.0f : (tw < 0.085f ? 6.0f : 0.0f);
            bright = 0.22f + 0.5f * pow(0.5f + 0.5f * sin(u.time * loopw(0.5f + tw * 9.0f) + tw * 80.0f), 6.0f);
            col = float3(0.62f, 0.72f, 0.9f);
        }
        // petali caduti dove fioriscono i rossi
        if (z.red > 0.3f && h1(c, 8) < 0.085f * z.red) {
            idx = h1(c, 9) < 0.6f ? 21.0f : 22.0f; col = float3(0.92f, 0.26f, 0.38f); bright = 0.85f;
        }
        float idx0 = idx;
        lightAndCursor(center, center, c, false, fieldAt(center, u, fieldT, lin), u, lamps, idx, bright, col);
        {
            // i segni del campo dalla luce che arriva davvero (luna, profondità, lanterne, figura): al buio quasi niente,
            // in penombra . e :, altrove le file di < e =. Quelli che la luce o il cursore hanno già cambiato restano.
            float L = bright * depthLight(center, u);
            if (idx == idx0 && idx > 0.5f && idx < 5.5f) {
                float th = h1(c, 77);
                if (L < 0.075f) idx = th < 0.16f ? 7.0f : 0.0f;
                else if (L < 0.13f) idx = th < 0.55f ? 7.0f : 6.0f;
            }
            // qui solo il colore della profondità: quanto si spegne lo decide groundFS, punto per punto
            col = depthFog(col, center, u) / max(depthLight(center, u), 1e-3f);
        }
        CellOut o;
        o.ink = float4(col * bright, idx);
        o.zone = float4(z.tall, z.hollow, 0.0f, 1.0f);
        return o;
    }

    fragment float4 groundFS(VFull in [[stage_in]], constant U &u [[buffer(0)]], constant PL *lamps [[buffer(2)]], texture2d<float> atlas [[texture(0)]],
                             texture2d<float> fieldT [[texture(1)]], texture2d<float> cellInk [[texture(2)]],
                             texture2d<float> cellZone [[texture(3)]], sampler tri [[sampler(0)]], sampler lin [[sampler(1)]]) {
        float2 px = in.pos.xy;
        float2 g = (px + u.scrollFrac) / u.cell;
        int2 lc = int2(floor(g)); float2 f = g - float2(lc);
        // col soffio i segni si spostano interi, ognuno quanto lo sposta il cursore al suo centro
        float2 sp = px;
        if (u.mode == 4) {
            float2 D = breezeAt(px, u, fieldT, lin);
            float2 g0 = (px - D + u.scrollFrac) / u.cell;
            lc = int2(floor(g0));
            float2 cc = (float2(lc) + 0.5f) * u.cell - u.scrollFrac;
            float2 Dc = breezeAt(cc, u, fieldT, lin);
            g = (px - Dc + u.scrollFrac) / u.cell; f = g - float2(lc);
            sp = px - D;
        }
        float idx; float3 ink;
        float2 cellPx = u.cell, fr = f; float box = u.glyph;

        // le pietre del sentiero: file fitte di segni lilla
        float2 q; int sid; float sd = stone(sp, u, q, sid);
        if (sd < 0.0f) {
            int2 c = u.scrollCell + lc;
            cellPx = u.cell * float2(0.56f, 0.42f);
            float2 sg = q / cellPx; int2 sc = int2(floor(sg)) + int2(64); fr = fract(sg);
            float sr = h1(sc + int2(sid * 13, sid * 7), 61);
            idx = sr < 0.55f ? 2.0f : (sr < 0.80f ? 11.0f : (sr < 0.92f ? 8.0f : 6.0f));
            float edge = smoothstep(0.0f, -0.045f * u.k, sd);
            float bright = (0.70f + 0.3f * h1(int2(sid, 3), 62)) * (0.55f + 0.45f * edge) * (0.8f + 0.4f * sr);
            float3 col = float3(0.70f, 0.68f, 0.84f);
            box = u.glyph * 0.52f;
            float2 center = (float2(lc) + 0.5f) * u.cell - u.scrollFrac;
            lightAndCursor(px, center, c, true, fieldAt(px, u, fieldT, lin), u, lamps, idx, bright, col);
            ink = col * bright;
        } else {
            float4 cell = cellInk.read(uint2(lc));
            ink = cell.rgb; idx = cell.a;
        }

        float2 uvg = (fr - 0.5f) * cellPx / box + 0.5f;
        float inside = step(0.0f, uvg.x) * step(uvg.x, 1.0f) * step(0.0f, uvg.y) * step(uvg.y, 1.0f);
        float gd = 1.0f / (box * ATL);
        float a = atlas.sample(tri, atlasUV(idx, clamp(uvg, 0.0f, 1.0f)), gradient2d(float2(gd, 0.0f), float2(0.0f, gd))).r * inside * step(0.5f, idx);

        float2 zone = cellZone.sample(lin, g / float2(cellZone.get_width(), cellZone.get_height())).rg;
        float3 bg = float3(0.013f, 0.017f, 0.021f) + float3(0.0f, 0.006f, 0.004f) * zone.x - float3(0.006f, 0.006f, 0.002f) * zone.y;
        bg += float3(0.010f, 0.016f, 0.022f) * heroLight(px, u);
        ink *= depthLight(px, u);
        bg = mix(bg, float3(0.016f, 0.022f, 0.036f), depthFar(px, u) * 0.8f) * (1.0f - 0.3f * depthNear(px, u));
        return float4(bg + ink * a, 1.0f);
    }

    """

    // MARK: - L'erba

    /// Fili con il quadratino in punta, un'istanza per filo: il vertice decide tutto, il frammento solo il bordo.
    /// Qui la forma, uguale per tutte le scene; il vertice lo porta ogni scena.
    private static let grassShape = """
    struct VGrass { float4 pos [[position]]; float2 loc; float4 col; float kind; float2 hf; };

    fragment float4 grassFS(VGrass in [[stage_in]]) {
        float a;
        if (in.kind < 0.5f) a = 1.0f - smoothstep(in.hf.x - 0.5f, in.hf.x + 0.6f, abs(in.loc.x));
        else {
            float2 e = abs(in.loc) - in.hf + 0.6f;
            float sd = length(max(e, 0.0f)) + min(max(e.x, e.y), 0.0f) - 0.6f;
            a = 1.0f - smoothstep(-0.5f, 0.5f, sd);
        }
        a *= (in.kind < 0.5f ? 0.62f : 0.95f) * in.col.a;
        return float4(in.col.rgb * a, a);
    }

    """

    /// I fili del campo del samurai: a chiazze (radura scura, verde, ciuffo alto color oliva, con la spiga solo lì), presi
    /// dalla luna e dalla profondità; si aprono dove passa, restano bassi davanti a lui.
    private static let grass = """
    vertex VGrass grassVS(uint vid [[vertex_id]], uint iid [[instance_id]], constant U &u [[buffer(0)]], constant D &dr [[buffer(1)]],
                          constant PL *lamps [[buffer(2)]], texture2d<float> fieldT [[texture(1)]], sampler lin [[sampler(1)]]) {
        int b = int(iid) % dr.perCell; int ci = int(iid) / dr.perCell;
        int2 lc = int2(ci % dr.cols - dr.margin, dr.rowStart + ci / dr.cols);
        int2 c = u.scrollCell + lc;
        int s = 100 + b * 10;
        float2 jit = float2(h1(c, s), h1(c, s + 1));
        float2 root = (float2(lc) + jit) * u.cell - u.scrollFrac;
        Zone z = zones(c, jit, root, u);
        float2 q; int sid; float sd = stone(root, u, q, sid);
        float cor = corridor(root, u);
        // a chiazze, tre livelli con i bordi netti: radura scura quasi senza fili, verde, ciuffo alto color oliva
        float patch = vnoise(c, jit, 24, 501) * 0.66f + vnoise(c, jit, 8, 502) * 0.34f;
        float tuft = smoothstep(0.585f, 0.615f, patch);
        float clearing = 1.0f - smoothstep(0.385f, 0.415f, patch);
        float dens0 = mix(mix(0.66f, 0.97f, tuft), 0.25f, clearing);        // nelle radure qualche filo: non buchi neri
        float dens = dens0 * (1.0f - z.hollow) * step(0.02f * u.k, sd) * mix(0.55f, 1.0f, smoothstep(0.1f, 0.5f, cor));
        float alive = step(h1(c, s + 2), dens);

        float h2 = h1(c, s + 3), h3 = h1(c, s + 4), h4 = h1(c, s + 5);
        float len = u.k * mix(0.14f, 0.30f, h2) * (1.0f + 1.0f * tuft);
        float lean = mix(-0.50f, 0.22f, h3 * h3) - 0.42f * z.gust * (0.6f + 0.4f * h4) + 0.05f * sin(u.time * loopw(2.1f) + h4 * 6.28f);
        float4 fl = fieldAt(root + float2(0.0f, -len * 0.5f), u, fieldT, lin);
        float2 push = (fl.rg - 0.5f) * 2.0f;
        float pl = length(push);
        if (u.mode == 1 || u.mode == 3) { lean += push.x * 1.25f; len *= 1.0f + push.y * -0.28f - pl * 0.12f; }
        // il soffio: la scia piega i fili come le altre, e attorno al cursore fermo si aprono
        if (u.mode == 4) {
            lean += push.x * 1.40f; len *= 1.0f + push.y * -0.30f - pl * 0.14f;
            if (u.mouse.x > -0.5f) {
                float2 r = (root - u.mouse) / u.k; r.y /= u.sinP;
                float w = exp(-dot(r, r) / 0.30f) * u.mouseOn;
                lean += sign(r.x + 0.001f) * w * 1.05f * smoothstep(0.0f, 0.12f, abs(r.x)); len *= 1.0f - 0.32f * w;
            }
        }
        // la figura apre l'erba dove passa
        float2 hd = (root - u.anchor) / u.k; hd.y /= u.sinP;
        float close = exp(-dot(hd, hd) / 0.10f);
        lean += sign(hd.x + 0.001f) * close * 0.9f; len *= 1.0f - 0.35f * close;
        // davanti a lei l'erba resta bassa: la figura si deve leggere tutta
        float2 fd = (root - u.anchor) / u.k;
        float front = smoothstep(0.75f, 0.30f, abs(fd.x)) * smoothstep(-0.05f, 0.10f, fd.y) * smoothstep(1.25f, 0.55f, fd.y);
        len *= 1.0f - 0.72f * front;
        lean = clamp(lean, -1.35f, 1.35f);
        float2 dir = float2(sin(lean), -cos(lean));
        float2 tip = root + dir * len;
        float2 nrm = float2(-dir.y, dir.x);

        // colore: verde scuro e verde nel campo, oliva nei ciuffi, rosso dove fiorisce
        float pick = h1(c, s + 6);
        float3 dk = float3(0.091f, 0.312f, 0.234f), md = float3(0.156f, 0.468f, 0.351f), ol = float3(0.334f, 0.396f, 0.211f);
        float3 col = mix(pick < 0.55f ? md : dk, pick < 0.80f ? ol : ol * 0.75f, tuft);
        float flower = step(1.0f - 0.40f * z.red, h1(c, s + 7));
        float bri = mix(0.42f, 1.0f, h1(c, s + 8)) * (1.0f - 0.3f * close);
        bri *= mix(1.0f, 1.08f, tuft) * (1.0f + 0.55f * z.gust);        // le folate passano come bande di luce
        bri *= moonLight(c, jit, u) * 0.95f;
        // attorno alla figura l'erba si accende come un alone; nei ciuffi alti meno, se no diventa una macchia bianca
        float hl = heroLight(root, u);
        bri *= 1.0f + mix(2.0f, 0.55f, tuft) * hl;
        col = mix(col, float3(0.75f, 0.92f, 0.95f), hl * mix(0.50f, 0.25f, tuft));
        // vicino alle lanterne i fili prendono la loro luce
        float3 lmp = lampGround(root, u, lamps);
        float lml = max(lmp.r, max(lmp.g, lmp.b));
        // nei ciuffi alti (fili lunghi e fitti) la luce delle lanterne si posa meno: se no fanno una chiazza gialla accecante
        if (lml > 0.004f) { bri *= 1.0f + mix(1.1f, 0.25f, tuft) * lml; col = mix(col, lmp / lml, min(lml * 1.1f, mix(0.62f, 0.42f, tuft))); }
        float heat = fl.b;
        if (u.mode == 1) { bri += heat * 0.9f; col = mix(col, effectTint(float3(0.80f, 0.97f, 0.95f), u), min(heat, 1.0f) * 0.5f); }
        if (u.mode == 2) { col = mix(col, effectTint(float3(1.0f, 0.66f, 0.34f), u), min(heat * 1.2f, 1.0f)); bri += heat * 0.5f; }
        if (u.mode == 3) {
            float L = heat * 0.5f;
            if (u.mouse.x > -0.5f) { float2 d = (tip - u.mouse) / u.k; d.y /= u.sinP; L = max(L, exp(-dot(d, d) / 1.1f) * u.mouseOn); }
            bri *= 1.0f + 1.2f * L; col = mix(col, effectTint(float3(1.0f, 0.74f, 0.42f), u), min(L * 1.3f, 1.0f));
        }

        float2 pos; float kind = 0.0f; float2 loc; float2 hf = float2(0.0f);
        float w = max(0.028f * u.k, 1.0f) * 0.5f + 0.75f;        // mezzo spessore più il bordo morbido
        float hasBud = step(0.90f, h1(c, s + 9)) * tuft + flower;          // le spighe solo nei ciuffi, e i fiori
        if (vid < 6) {
            float2 corner = corner6(vid); corner.y = corner.y * 0.5f + 0.5f;
            pos = mix(root, tip, corner.y) + nrm * corner.x * w;
            loc = float2(corner.x * w, corner.y);
            hf = float2(w - 0.75f, 0.0f);
            col *= 0.82f;
        } else {
            float2 corner = corner6(vid - 6);
            hf = float2(0.011f, 0.019f) * u.k * (1.0f + 0.45f * z.tall + 0.55f * flower) * mix(0.8f, 1.15f, h4);
            hf = max(hf, float2(0.9f, 1.3f));
            pos = tip + nrm * corner.x * (hf.x + 1.0f) + dir * corner.y * (hf.y + 1.0f);
            loc = corner * (hf + 1.0f);
            kind = 1.0f;
            if (flower > 0.5f) { col = float3(0.93f, 0.25f, 0.37f); bri = max(bri, 0.75f) * 1.1f; }
            else col *= 1.18f;
            alive *= step(0.5f, hasBud);
        }
        VGrass o;
        o.loc = loc; o.kind = kind; o.hf = hf;
        // in miniatura un filo non può essere più sottile di un pixel: si fa più trasparente
        col = depthFog(col, root, u);
        o.col = float4(col * bri, clamp(0.0105f * u.k, 0.25f, 1.0f));
        o.pos = alive > 0.5f ? float4(toClip(pos, u), 0.0f, 1.0f) : float4(2.0f, 2.0f, 2.0f, 1.0f);
        return o;
    }

    """

    // MARK: - Scintille e lucciole

    /// Quadratini pieni con un alone corto (niente sfere), sommati alla scena: lucciole sul campo e, attorno alla figura,
    /// le braci che si staccano dal fodero del samurai (solo quadratini, senza alone) o le faville azzurre della ragazza.
    private static let dots = """
    struct VDot { float4 pos [[position]]; float2 loc; float4 col; float halo; };

    vertex VDot dotsVS(uint vid [[vertex_id]], uint iid [[instance_id]], constant U &u [[buffer(0)]], constant D &dr [[buffer(1)]]) {
        float2 corner = corner6(vid);
        float2 pos; float size; float3 col; float a;
        if (dr.kind == 0) {
            // una casella ogni 12 x 7 celle del mondo
            int2 big = int2(12, 7);
            int2 bc = u.scrollCell / big; float2 off = float2(u.scrollCell - bc * big) * u.cell + u.scrollFrac;
            int2 lc = int2(int(iid) % dr.cols - 1, int(iid) / dr.cols - 1);
            int2 c = bc + lc;
            float r1 = h1(c, 201), r2 = h1(c, 202), r3 = h1(c, 203), r4 = h1(c, 204);
            float2 base = (float2(lc) + float2(r1, r2)) * float2(big) * u.cell - off;
            float w = 0.25f + r3 * 0.3f, ph = r4 * 40.0f;
            pos = base + float2(sin(u.time * loopw(w * 1.3f) + ph * 1.3f) + sin(u.time * loopw(w * 0.7f) + ph * 0.7f + 2.0f),
                                cos(u.time * loopw(w * 1.1f) + ph * 1.1f) + sin(u.time * loopw(w * 0.5f) + ph * 0.5f + 1.0f) - 2.0f) * 0.16f * u.k;
            a = step(r3, 0.62f) * pow(0.5f + 0.5f * sin(u.time * loopw(0.6f + r4) + r1 * 30.0f), 3.0f);
            size = (0.012f + 0.010f * r2) * u.k; col = mix(float3(0.95f, 0.92f, 0.55f), float3(0.75f, 0.95f, 0.85f), r4);
            if (u.mode != 0 && u.mode != 4 && u.mouse.x > -0.5f) {
                float2 d = (pos - u.mouse) / u.k; float n = exp(-dot(d, d) / 1.5f) * u.mouseOn;
                a = max(a, n * 0.9f); size *= 1.0f + 0.6f * n;
            }
            // col soffio le lucciole non si accendono: si scostano dal cursore
            if (u.mode == 4 && u.mouse.x > -0.5f) {
                float2 d = (pos - u.mouse) / u.k; float n = exp(-dot(d, d) / 0.8f) * u.mouseOn;
                pos += d / max(length(d), 1e-3f) * n * 0.45f * u.k;
            }
        } else {
            float i = float(iid);
            float rate = loopr(0.34f + 0.11f * fract(i * 0.37f));
            float life = fract(u.time * rate + i * 0.173f);
            float r1 = fract(sin(i * 12.9898f) * 43758.5453f), r2 = fract(sin(i * 78.233f) * 12543.123f);
            // Il numero del giro conta modulo i giri di un periodo: quando il tempo riparte la scintilla resta la stessa.
            float turn = fmod(floor(u.time * rate + i * 0.173f), rate * 4096.0f);
            r1 = fract(r1 + turn * 0.618f); r2 = fract(r2 + turn * 0.381f);
    #ifdef WALKER_GIRL
            // la ragazza: faville azzurre che salgono dalle spalle e restano indietro
            float2 start = float2((r1 - 0.5f) * 0.52f, 1.20f + r2 * 0.62f);
            float2 m = start + float2(-u.dir.x * 0.75f * life + sin(life * 5.0f + i) * 0.05f, 0.30f * life * life + 0.10f * life);
            pos = u.anchor + float2(m.x, -m.y) * u.k;
            a = smoothstep(0.0f, 0.12f, life) * (1.0f - life) * (1.0f - life) * 0.95f;
            size = (0.010f + 0.012f * r2) * u.k * (1.0f - 0.5f * life);
            col = mix(float3(0.45f, 0.78f, 1.0f), float3(0.90f, 0.97f, 1.0f), r1 * r1);
    #else
            // il samurai: braci calde che si staccano dal fodero, salgono piano e restano indietro
            float2 start = float2(0.18f + r1 * 0.50f, 0.56f + r2 * 0.14f);
            float2 m = start + float2(-u.dir.x * 0.55f * life + sin(life * 6.0f + i) * 0.04f, 0.38f * life * life + 0.16f * life);
            pos = u.anchor + float2(m.x, -m.y) * u.k;
            a = smoothstep(0.0f, 0.12f, life) * (1.0f - life) * (1.0f - life) * 0.95f;
            size = (0.014f + 0.012f * r2) * u.k * (1.0f - 0.45f * life);
            col = mix(float3(1.0f, 0.34f, 0.18f), float3(1.0f, 0.80f, 0.48f), r1 * r1) * (1.5f - 0.6f * life);
    #endif
        }
        size = max(size, 1.0f);
        VDot o;
        o.loc = corner;
        o.col = float4(col, a);
    #ifdef WALKER_GIRL
        o.halo = 1.0f;
    #else
        o.halo = dr.kind == 0 ? 1.0f : 0.0f;              // le braci sono solo quadratini, senza alone
    #endif
        o.pos = a > 0.004f ? float4(toClip(pos + corner * size * 3.0f, u), 0.0f, 1.0f) : float4(2.0f, 2.0f, 2.0f, 1.0f);
        return o;
    }

    fragment float4 dotsFS(VDot in [[stage_in]]) {
        // un quadratino pieno al centro con un alone corto (non le braci)
        float2 q = abs(in.loc) * 3.0f;
        float core = 1.0f - smoothstep(0.8f, 1.15f, max(q.x, q.y));
        float halo = exp(-dot(in.loc, in.loc) * 5.5f) * 0.35f * in.halo;
        return float4(in.col.rgb * (core + halo) * in.col.a, 0.0f);
    }

    """

    // MARK: - Lungo la strada

    /// Ciliegi, casette e lanterne di pietra lungo la strada del samurai. Ogni cosa è un disegno a sé che scorre col
    /// mondo: forme a distanza attraversate dal raggio, come la figura, e i segni su file dritte incollate alla cosa,
    /// così scorrono con lei e non strisciano. I ciliegi lasciano cadere petali; le case hanno gli shoji accesi.
    /// Usa gli aiuti della figura (`sdTaper`, `smin`, `sdBoxR`, `toneGlyph`): sta dopo di lei nel sorgente.
    private static let props = """
    // Lungo la strada: ciliegi, casette, lanterne gialle, e a volte uno stagno o un ponticello. Ogni
    // cosa è un disegno a sé che scorre col mondo. Come il terreno, si decide una volta per segno: una passata piccola
    // (`propCellFS`, una cella della griglia per pixel) manda il raggio al centro di ogni cella e sceglie segno e colore;
    // la passata a tutto schermo (`propsFS`) legge la cella e disegna il segno. La griglia è attaccata alla cosa: i segni
    // scorrono con lei, non strisciano.
    struct PD { float2 base; int seed; int kind; int p0; int p1; int2 tex; };
    struct VProp { float4 pos [[position]]; float2 m; };

    #define PROP_SLOT int2(96, 80)
    #define PROP_TEX 512.0f

    static float pr(int seed, int k) { return h1(int2(seed, k), 300); }

    // La casa poggia sul suo bordo davanti, al centro: x di lato, z verso chi guarda, y in su. Cinque tipi, tutti
    // giapponesi: 0 minka col tetto a padiglione, 1 irimoya (padiglione in basso, timpano in cima), 2 machiya a due piani
    // con la tettoia sul davanti e la grata di listelli, 3 casa di campagna col tetto di paglia spesso, 4 kura, il
    // magazzino bianco con lo zoccolo a rombi.
    struct House { float hw; float zb; float wz; float yE; float rw; float rz0; float rz1; int type; float y2; float zu; };
    static House houseOf(int seed) {
        House H;
        H.type = seed % 5;
        H.hw = 1.40f + 0.50f * pr(seed, 1);
        H.zb = -(2.0f + 0.4f * pr(seed, 2));
        H.wz = -0.42f;
        H.yE = 1.95f + 0.12f * pr(seed, 3);
        H.y2 = 0.0f; H.zu = 0.0f;
        if (H.type == 2) { H.y2 = H.yE + 1.30f; H.zu = H.wz - 0.34f; }
        if (H.type == 3) { H.yE = 1.62f + 0.10f * pr(seed, 3); H.hw = 1.30f + 0.45f * pr(seed, 1); }
        if (H.type == 4) { H.hw = 1.00f + 0.25f * pr(seed, 1); H.zb = -(1.8f + 0.3f * pr(seed, 2)); H.wz = -0.10f; H.yE = 2.30f + 0.15f * pr(seed, 3); }
        float ov = H.type == 3 ? 0.55f : (H.type == 4 ? 0.22f : 0.36f);
        H.rw = H.hw + ov; H.rz0 = H.zb - ov;
        H.rz1 = H.type == 3 ? 0.30f : (H.type == 4 ? H.wz + 0.22f : 0.16f);
        return H;
    }
    #define RTA 0.66f
    #define RTB 1.00f
    // le pendenze del tetto: davanti e dietro, ai lati
    static float2 roofSlope(int type) { return type == 3 ? float2(1.05f, 1.30f) : (type == 4 ? float2(0.60f, 1.0f) : float2(RTA, RTB)); }
    // fin dove arriva il tetto in alto, per il riquadro
    static float houseTop(House H) {
        float2 sl = roofSlope(H.type);
        if (H.type == 2) return H.y2 + 0.5f * ((H.zu + 0.32f) - H.rz0) * sl.x + 0.25f;
        return H.yE + 0.5f * (H.rz1 - H.rz0) * sl.x + (H.type == 3 ? 0.36f : 0.25f);
    }
    #define TREE_S 0.86f

    static void propBox(constant PD &d, thread float3 &b0, thread float3 &b1) {
        if (d.kind == 1) { b0 = float3(-1.80f, 0.0f, -1.80f); b1 = float3(1.80f, 3.30f, 1.80f); }
        else if (d.kind == 2) {
            House H = houseOf(d.seed);
            b0 = float3(-H.rw - 0.05f, 0.0f, H.rz0 - 0.05f); b1 = float3(H.rw + 0.05f, houseTop(H), H.rz1 + 0.05f);
        } else if (d.kind == 5) {
            if ((d.seed & 3) == 0) { b0 = float3(-1.78f, 0.0f, -2.04f); b1 = float3(1.78f, 0.22f, 0.22f); }
            else { b0 = float3(-1.72f, 0.0f, -2.42f); b1 = float3(1.72f, 1.26f, 0.22f); }
        } else if ((d.seed & 1) == 0) { b0 = float3(-0.24f, 0.0f, -0.24f); b1 = float3(0.24f, 1.00f, 0.24f); }
        else { b0 = float3(-0.30f, 0.0f, -0.30f); b1 = float3(0.30f, 1.20f, 0.30f); }
    }
    // il riquadro sullo schermo, in metri dal punto d'appoggio (x a destra, y in su)
    static void propRect(constant PD &d, constant U &u, thread float2 &lo, thread float2 &hi) {
        float3 b0, b1; propBox(d, b0, b1);
        lo = float2(b0.x, b0.y * u.cosP - b1.z * u.sinP); hi = float2(b1.x, b1.y * u.cosP - b0.z * u.sinP);
    }
    // la cella dei segni, in metri: mai sotto 9 x 6 pixel. Le lanterne, piccole, hanno segni più fitti (come il samurai)
    static float2 propCell(constant U &u, constant PD &d) {
        float2 c = float2(max(0.052f, 6.0f / u.k), max(0.080f, 9.0f / u.k));
        if (d.kind == 4) c *= 0.58f;
        // lo stagno e il ponte sono larghi: celle un po' più grandi, così stanno nei 96 segni del loro riquadro
        if (d.kind == 5) c *= 0.80f;
        return c;
    }

    // materiali: 1 tronco, 2 fiori, 3 tetto, 4 colmo, 5 pedana, 6 muro, 7 pali, 8 lanterna di carta, 9 pietra,
    // 11 carta gialla accesa, 12 legno scuro (telai, assi), 15 paglia, 16 intonaco, 17 piastrelle a rombi, 18 noren,
    // 19 piano di sopra della machiya, 20 finestrella della kura; per le altre cose vedi `roadThingMap`
    static float2 treeMap(float3 p, int seed) {
        p /= TREE_S;
        float3 fork = float3(0.34f * (pr(seed, 11) - 0.5f), 1.30f + 0.20f * pr(seed, 12), 0.26f * (pr(seed, 13) - 0.5f));
        float tr = sdTaper(p, float3(0.0f, -0.05f, 0.0f), fork, 0.13f, 0.09f);
        tr = smin(tr, sdTaper(p, float3(0.0f, -0.05f, 0.0f), float3(0.0f, 0.28f, 0.0f), 0.22f, 0.11f), 0.07f);
        float cn = 1e4f;
        float a0 = pr(seed, 14) * 6.28f;
        for (int j = 0; j < 5; j++) {
            float ang = a0 + float(j) * 1.2566f + (pr(seed, 20 + j) - 0.5f) * 0.8f;
            float R = 0.85f + 0.40f * pr(seed, 30 + j);
            float3 e = fork + float3(cos(ang) * R, 0.40f + 0.40f * pr(seed, 40 + j), sin(ang) * R * 0.80f);
            tr = smin(tr, sdTaper(p, fork, e, 0.070f, 0.030f), 0.04f);
            // fiocchi di fiori: uno in punta al ramo, uno a metà e più su
            float3 mid = mix(fork, e, 0.55f) + float3(0.0f, 0.30f, 0.0f);
            cn = smin(cn, length(p - e - float3(0.0f, 0.16f, 0.0f)) - (0.44f + 0.16f * pr(seed, 50 + j)), 0.16f);
            cn = smin(cn, length(p - mid) - (0.36f + 0.12f * pr(seed, 60 + j)), 0.16f);
        }
        cn = smin(cn, length(p - fork - float3(0.06f, 1.00f, 0.02f)) - (0.50f + 0.12f * pr(seed, 15)), 0.18f);
        // la chioma a sbuffi: grumi di fiori, non una palla liscia
        cn += 0.055f * sin(p.x * 8.0f + float(seed & 7)) * sin(p.y * 7.0f + 1.0f) * sin(p.z * 8.0f + 2.0f)
            + 0.025f * sin(p.x * 17.0f + 3.0f) * sin(p.y * 15.0f) * sin(p.z * 16.0f + 1.0f);
        return uni(float2(tr, 1.0f), float2(cn * 0.80f, 2.0f)) * float2(TREE_S, 1.0f);
    }

    static float2 houseMap(float3 p, int seed) {
        House H = houseOf(seed);
        float2 sl = roofSlope(H.type);
        float n1 = rsqrt(1.0f + sl.x * sl.x), n2 = rsqrt(1.0f + sl.y * sl.y);
        float2 m;
        float bays = max(round(2.0f * H.hw / 0.95f), 2.0f), sp = 2.0f * H.hw / bays;
        if (H.type == 4) {
            // la kura: zoccolo di pietra, muri spessi (bianchi sopra, a rombi sotto), una finestra con gli sportelli
            float zc = 0.5f * (H.zb + H.wz), zh = 0.5f * (H.wz - H.zb);
            float plinth = sdBoxR(p - float3(0.0f, 0.09f, zc), float3(H.hw + 0.06f, 0.09f, zh + 0.06f), 0.02f);
            float body = sdBoxR(p - float3(0.0f, 0.5f * (0.18f + H.yE), zc), float3(H.hw, 0.5f * (H.yE - 0.18f), zh), 0.015f);
            m = uni(float2(plinth, 9.0f), float2(body, p.y < 0.98f ? 17.0f : 16.0f));
            float wy = H.yE - 0.70f;
            float frame = sdBoxR(p - float3(0.0f, wy, H.wz + 0.03f), float3(0.27f, 0.23f, 0.06f), 0.01f);
            float hole = sdBoxR(p - float3(0.0f, wy, H.wz + 0.05f), float3(0.16f, 0.13f, 0.09f), 0.005f);
            m = uni(m, float2(max(frame, -hole), 16.0f));
            m = uni(m, float2(sdBoxR(p - float3(0.0f, wy, H.wz - 0.02f), float3(0.16f, 0.13f, 0.03f), 0.005f), 20.0f));
        } else {
            float deck = sdBoxR(p - float3(0.0f, 0.17f, 0.5f * H.zb), float3(H.hw, 0.17f, -0.5f * H.zb), 0.02f);
            float body = sdBoxR(p - float3(0.0f, 0.5f * (0.34f + H.yE), 0.5f * (H.zb + 0.12f + H.wz)),
                                float3(H.hw - 0.12f, 0.5f * (H.yE - 0.34f), 0.5f * (H.wz - H.zb - 0.12f)), 0.01f);
            // i pali davanti, sotto la gronda: uno per campata
            float px = p.x + H.hw;
            float q = px - clamp(round(px / sp), 0.0f, bays) * sp;
            float post = sdBoxR(float3(q, p.y - 0.5f * (0.34f + H.yE), p.z + 0.10f), float3(0.05f, 0.5f * (H.yE - 0.34f), 0.05f), 0.01f);
            m = uni(float2(deck, 5.0f), float2(body, 6.0f));
            m = uni(m, float2(post, 7.0f));
            // il noren: la tenda divisa in strisce davanti a una campata, sotto la gronda
            if ((H.type == 0 || H.type == 2) && pr(seed, 7) < 0.60f) {
                float nb = floor(pr(seed, 8) * bays);
                float x0 = -H.hw + nb * sp + 0.07f, x1 = x0 + sp - 0.14f;
                float sx = (p.x - x0) / (x1 - x0);
                float strip = fract(sx * 3.0f);
                float cloth = sdBoxR(p - float3(0.5f * (x0 + x1), H.yE - 0.48f, H.wz + 0.07f), float3(0.5f * (x1 - x0), 0.34f, 0.012f), 0.004f);
                if (sx > 0.0f && sx < 1.0f && (strip < 0.04f || strip > 0.96f) && p.y < H.yE - 0.30f) cloth = max(cloth, 0.02f);
                m = uni(m, float2(cloth, 18.0f));
            }
        }
        float cz = 0.5f * (H.rz0 + H.rz1), hd = 0.5f * (H.rz1 - H.rz0);
        float ax = clamp(abs(p.x) / H.rw, 0.0f, 1.0f), az = clamp(abs(p.z - cz) / hd, 0.0f, 1.0f);
        if (H.type == 2) {
            // machiya: il piano di sopra arretrato, la tettoia sul davanti, il tetto a due falde in cima
            float upper = sdBoxR(p - float3(0.0f, 0.5f * (H.yE + H.y2), 0.5f * (H.zb + 0.12f + H.zu)),
                                 float3(H.hw - 0.12f, 0.5f * (H.y2 - H.yE), 0.5f * (H.zu - H.zb - 0.12f)), 0.01f);
            m = uni(m, float2(upper, 19.0f));
            float yh = H.yE + 0.30f - (p.z - H.zu) * 0.42f;
            float pent = max(max(abs(p.y - yh) * 0.92f - 0.045f, abs(p.x) - H.rw), max(H.zu - 0.02f - p.z, p.z - H.rz1));
            m = uni(m, float2(pent, 3.0f));
            float z1 = H.zu + 0.32f;
            float czu = 0.5f * (H.rz0 + z1), hdu = 0.5f * (z1 - H.rz0);
            float ylu = p.y - H.y2 - 0.10f * ax * ax * ax * ax;
            float du = (ylu - (hdu - abs(p.z - czu)) * sl.x) * n1;
            float roofU = max(max(du, abs(p.x) - H.rw), -(ylu + 0.09f));
            m = uni(m, float2(roofU * 0.85f, 3.0f));
            float ridgeU = sdBoxR(p - float3(0.0f, H.y2 + hdu * sl.x + 0.03f, czu), float3(H.rw + 0.03f, 0.075f, 0.07f), 0.02f);
            m = uni(m, float2(ridgeU, 4.0f));
        } else {
            float lift = (H.type == 3 || H.type == 4) ? 0.0f : (H.type == 1 ? 0.30f : 0.14f) * ax * ax * ax * ax * az * az;
            float yl = p.y - H.yE - lift;
            float d1 = (yl - (hd - abs(p.z - cz)) * sl.x) * n1;
            float d2 = (yl - (H.rw - abs(p.x)) * sl.y) * n2;
            float thick = H.type == 3 ? 0.30f : (H.type == 4 ? 0.14f : 0.09f);
            float roof;
            if (H.type == 4) roof = max(max(d1, abs(p.x) - H.rw), -(yl + thick));
            else if (H.type == 3) roof = max(smax(d1, d2, 0.14f), -(yl + thick));
            else roof = max(max(d1, d2), -(yl + thick));
            float rl = H.rw - hd * sl.x / sl.y;
            if (H.type == 1) {
                // irimoya: sopra il padiglione un timpano, coi due triangoli dritti ai lati
                roof = min(roof, max(max(d1, abs(p.x) - (H.rw - 0.62f)), -(yl + thick)));
                rl = H.rw - 0.62f;
            }
            if (H.type == 4) rl = H.rw;
            m = uni(m, float2(roof * 0.85f, H.type == 3 ? 15.0f : 3.0f));
            float rtop = H.yE + hd * sl.x;
            if (H.type == 3) {
                // il colmo di paglia, con i legni a cavallo
                float cap = sdBoxR(p - float3(0.0f, rtop + 0.02f, cz), float3(max(rl, 0.2f) + 0.10f, 0.12f, 0.16f), 0.06f);
                float pc = 0.36f;
                float qx = p.x - clamp(round(p.x / pc), -floor(rl / pc), floor(rl / pc)) * pc;
                float riders = sdBoxR(float3(qx, p.y - rtop - 0.12f, p.z - cz), float3(0.035f, 0.07f, 0.20f), 0.01f);
                m = uni(m, float2(cap, 15.0f));
                m = uni(m, float2(riders, 12.0f));
            } else {
                float ridge = sdBoxR(p - float3(0.0f, rtop + 0.03f, cz), float3(max(rl, 0.1f) + 0.05f, 0.075f, 0.07f), 0.02f);
                m = uni(m, float2(ridge, 4.0f));
            }
        }
        // le lanterne di carta appese agli angoli della gronda
        int lan = H.type == 4 ? 0 : int(pr(seed, 4) * 3.0f);
        if (lan > 0) {
            float lx = H.hw - 0.28f;
            float ly = H.type == 2 ? H.yE - 0.30f : H.yE - 0.40f;
            float3 l = float3(lan == 1 ? p.x - lx : abs(p.x) - lx, p.y - ly, p.z - 0.02f);
            float lamp = (length(float3(l.x, max(abs(l.y) - 0.09f, 0.0f), l.z)) - 0.115f) * 0.9f;
            m = uni(m, float2(lamp, 8.0f));
        }
        return m;
    }

    // Le lanterne gialle lungo la strada, due modi (seme pari o dispari): 0 andon, la lanterna quadrata di carta in piedi,
    // 1 toro, la lanterna di pietra con la luce gialla che esce dalle quattro finestre.
    static float sdCylY(float3 p, float r, float y0, float y1) {
        float2 q = float2(length(p.xz) - r, max(y0 - p.y, p.y - y1));
        return min(max(q.x, q.y), 0.0f) + length(max(q, 0.0f));
    }
    static float2 paperLanternMap(float3 p, int seed) {
        if ((seed & 1) == 0) {
            // andon: quattro piedini, la scatola di carta col telaio, il manico in cima
            float3 a = float3(abs(p.x), p.y, abs(p.z));
            float legs = sdBoxR(a - float3(0.15f, 0.12f, 0.15f), float3(0.022f, 0.12f, 0.022f), 0.005f);
            float paper = sdBoxR(p - float3(0.0f, 0.52f, 0.0f), float3(0.155f, 0.28f, 0.155f), 0.008f);
            float posts = sdBoxR(a - float3(0.158f, 0.52f, 0.158f), float3(0.022f, 0.30f, 0.022f), 0.004f);
            // i bordi sono cornici vuote: da sopra si vede dentro la carta accesa
            float ring = max(max(abs(p.x), abs(p.z)) - 0.18f, 0.13f - max(abs(p.x), abs(p.z)));
            float rims = min(max(ring, abs(p.y - 0.235f) - 0.018f), max(ring, abs(p.y - 0.81f) - 0.018f));
            float bar = sdBoxR(p - float3(0.0f, 0.93f, 0.0f), float3(0.15f, 0.014f, 0.016f), 0.004f);
            float up = sdBoxR(float3(abs(p.x) - 0.15f, p.y - 0.87f, p.z), float3(0.014f, 0.065f, 0.014f), 0.004f);
            float wood = min(min(legs, posts), min(rims, min(bar, up)));
            return uni(float2(paper, 11.0f), float2(wood, 12.0f));
        }
        // toro: la lanterna di pietra, con la luce gialla che esce dalle quattro finestre
        float base = sdBoxR(p - float3(0.0f, 0.07f, 0.0f), float3(0.20f, 0.07f, 0.20f), 0.02f);
        float post = max(length(p.xz) - 0.07f, abs(p.y - 0.36f) - 0.22f);
        float plat = sdBoxR(p - float3(0.0f, 0.60f, 0.0f), float3(0.19f, 0.03f, 0.19f), 0.015f);
        float r = max(abs(p.x), abs(p.z));
        float cap = max(max((p.y - 1.10f) + 0.55f * r, 0.95f - p.y), r - 0.24f) * 0.80f;
        float fin = length(p - float3(0.0f, 1.13f, 0.0f)) - 0.05f;
        float box = sdBoxR(p - float3(0.0f, 0.78f, 0.0f), float3(0.15f, 0.17f, 0.15f), 0.01f);
        float wy = abs(p.y - 0.78f) - 0.12f;
        float winX = max(abs(p.z) - 0.095f, wy), winZ = max(abs(p.x) - 0.095f, wy);
        box = max(box, -min(winX, winZ));
        float glow = sdBoxR(p - float3(0.0f, 0.78f, 0.0f), float3(0.11f, 0.14f, 0.11f), 0.01f);
        float2 m = float2(min(min(base, post), min(plat, min(min(cap, fin), box))), 9.0f);
        return uni(m, float2(glow, 11.0f));
    }

    // Le altre cose lungo la strada (seme & 3): 0 lo stagno con le carpe koi, 1 il ponticello rosso sopra un laghetto.
    // Poggiano sul bordo davanti, come le case: l'erba che nasce davanti le copre appena, quella dietro non le
    // attraversa. Il cervo e le due volpi di pietra (2 e 3) li ha tolti carpa l'11 dicembre: non li vuole.
    // materiali: 21 lacca vermiglia, 22 nero, 29 acqua
    #define POND_R float2(1.30f, 0.80f)
    #define POND_Z -0.86f
    #define POOL_R float2(0.92f, 1.00f)
    #define POOL_Z -1.06f
    static float pondWob(float a, float s0) { return 1.0f + 0.07f * sin(3.0f * a + s0) + 0.04f * sin(5.0f * a + s0 * 1.7f); }
    // l'acqua e i sassi sul bordo: R i raggi, zc il centro, nS quanti sassi
    static float2 pondMap(float3 p, float2 R, float zc, int nS, int seed) {
        float s0 = float(seed & 255);
        float2 q = float2(p.x, p.z - zc) / R;
        float dp = (length(q) - pondWob(atan2(q.y, q.x), s0)) * min(R.x, R.y) * 0.85f;
        float water = max(dp, abs(p.y + 0.005f) - 0.03f);
        float st = 1e4f;
        for (int j = 0; j < nS; j++) {
            float b = (float(j) + 0.3f * (pr(seed, 310 + j) - 0.5f)) * (6.2832f / float(nS));
            float w = pondWob(b, s0);
            float3 c = float3(cos(b) * R.x * w * 1.03f, 0.0f, zc + sin(b) * R.y * w * 1.05f);
            float sz = 0.09f + 0.07f * pr(seed, 330 + j);
            st = min(st, (length((p - c) / float3(sz * 1.35f, sz * 0.80f, sz)) - 1.0f) * sz * 0.78f);
        }
        return uni(float2(water, 29.0f), float2(st, 9.0f));
    }
    static float2 roadThingMap(float3 p, int seed) {
        if ((seed & 3) == 0) return pondMap(p, POND_R, POND_Z, 13, seed);
        // il ponticello: un arco di assi scure, le ringhiere di lacca rossa coi pomi neri, i piedi nell'acqua
        float2 m = pondMap(p, POOL_R, POOL_Z, 9, seed);
        float3 q = float3(p.x, p.y, p.z - POOL_Z);
        float s = clamp(q.x / 1.45f, -1.0f, 1.0f);
        float yd = 0.09f + 0.72f * (1.0f - s * s);
        float deck = max(max((abs(q.y - yd) - 0.045f) * 0.70f, abs(q.z) - 0.34f), abs(q.x) - 1.50f);
        float xi = clamp(round(q.x / 0.36f), -4.0f, 4.0f);
        float xs = xi * 0.36f / 1.45f, ydp = 0.09f + 0.72f * (1.0f - xs * xs);
        float3 a = float3(q.x - xi * 0.36f, q.y, abs(q.z) - 0.32f);
        float posts = sdBoxR(a - float3(0.0f, ydp + 0.20f, 0.0f), float3(0.034f, 0.20f, 0.034f), 0.008f);
        float rail = max(max((abs(q.y - yd - 0.38f) - 0.030f) * 0.70f, abs(abs(q.z) - 0.32f) - 0.040f), abs(q.x) - 1.47f);
        float rail2 = max(max((abs(q.y - yd - 0.19f) - 0.018f) * 0.70f, abs(abs(q.z) - 0.32f) - 0.024f), abs(q.x) - 1.45f);
        float beam = max(max((abs(q.y - yd + 0.10f) - 0.05f) * 0.70f, abs(abs(q.z) - 0.24f) - 0.05f), abs(q.x) - 1.40f);
        float legs = sdBoxR(float3(abs(q.x) - 0.70f, q.y - 0.25f, abs(q.z) - 0.24f), float3(0.045f, 0.32f, 0.045f), 0.01f);
        float ye = 0.09f + 0.72f * (1.0f - 0.9862f);
        float gibo = length(float3(abs(q.x) - 1.44f, q.y - ye - 0.45f, abs(q.z) - 0.32f)) - 0.060f;
        float abut = sdBoxR(float3(abs(q.x) - 1.52f, q.y - 0.04f, q.z), float3(0.16f, 0.07f, 0.40f), 0.03f);
        m = uni(m, float2(deck, 12.0f));
        m = uni(m, float2(min(min(posts, rail), min(rail2, min(beam, legs))), 21.0f));
        m = uni(m, float2(gibo, 22.0f));
        return uni(m, float2(abut, 9.0f));
    }

    static float2 propMap(float3 p, constant PD &d, float t) {
        if (d.kind == 5) return roadThingMap(p, d.seed);
        if (d.kind == 1) return treeMap(p, d.seed);
        return d.kind == 2 ? houseMap(p, d.seed) : paperLanternMap(p, d.seed);
    }

    static float propGlyph(float L, float r, int mat) {
        if (mat == 2) {
            if (L < 0.14f) return r < 0.6f ? 7.0f : 0.0f;
            if (L < 0.28f) return r < 0.5f ? 6.0f : 7.0f;
            if (L < 0.44f) return r < 0.6f ? 10.0f : 6.0f;
            if (L < 0.62f) return r < 0.5f ? 21.0f : 10.0f;
            if (L < 0.82f) return r < 0.5f ? 24.0f : 21.0f;
            return r < 0.5f ? 23.0f : 24.0f;
        }
        return toneGlyph(L, r);
    }

    // L'acqua dello stagno e del laghetto sotto il ponte: scura, coi riflessi che scorrono piano. Sotto nuotano le carpe
    // koi (quattro nello stagno, due sotto il ponte), che salgono e scendono; sopra galleggiano le foglie di loto, e ogni
    // tanto un cerchio si allarga dove un pesce ha toccato la superficie.
    static void waterShade(float3 p, int seed, float t, float r, thread float3 &col, thread float &L, thread float &glyph) {
        bool pond = (seed & 3) == 0;
        float2 R = pond ? POND_R : POOL_R;
        float2 w = float2(p.x, p.z - (pond ? POND_Z : POOL_Z));
        float sh = sin(w.x * 6.0f + w.y * 2.5f + t * loopw(0.50f)) * sin(w.x * 2.7f - w.y * 5.5f - t * loopw(0.34f));
        col = float3(0.30f, 0.52f, 0.80f);
        L = 0.40f + 0.14f * sh;
        glyph = sh > 0.45f ? 2.0f : (sh > -0.15f ? 5.0f : (sh > -0.60f ? 8.0f : 7.0f));
        // il cerchio che si allarga
        float ft = t * loopr(0.21f) + pr(seed, 470);
        int per = int(loopr(0.21f) * 4096.0f + 0.5f);
        int ni = int(floor(ft)) % max(per, 1);
        float fr = fract(ft);
        float2 rc = (float2(h1(int2(ni, seed & 1023), 341), h1(int2(ni, seed & 1023), 342)) * 2.0f - 1.0f) * R * 0.50f;
        float2 rq = w - rc;
        float ring = abs(length(rq) - (0.05f + 0.42f * fr));
        if (ring < 0.032f && fr < 0.85f) {
            glyph = rq.x < -0.6f * abs(rq.y) ? 14.0f : (rq.x > 0.6f * abs(rq.y) ? 15.0f : 8.0f);
            col = float3(0.70f, 0.86f, 1.0f); L = max(L, 0.75f * (1.0f - fr));
        }
        // le carpe: girano in tondo, ognuna alla sua velocità, e la coda si piega
        int nK = pond ? 4 : 2;
        for (int j = 0; j < nK; j++) {
            float ph = pr(seed, 400 + j) * 6.2832f;
            float dir = pr(seed, 410 + j) < 0.5f ? -1.0f : 1.0f;
            float rho = 0.36f + 0.26f * pr(seed, 430 + j) + 0.08f * sin(t * loopw(0.11f) + ph);
            float a = ph + dir * t * loopw(0.30f + 0.20f * pr(seed, 420 + j));
            float2 c = float2(cos(a), sin(a)) * R * rho;
            float2 fw = normalize(float2(-sin(a), cos(a)) * R * dir);
            float2 q = w - c; q = float2(dot(q, fw), dot(q, float2(-fw.y, fw.x)));
            float wag = sin(t * loopw(4.0f) + ph * 3.0f);
            if (q.x < 0.0f) q.y += wag * 0.9f * q.x * q.x;
            float body = length((q - float2(0.03f, 0.0f)) / float2(0.20f, 0.062f));
            float tail = length((q - float2(-0.21f, 0.0f)) / float2(0.045f, 0.070f));
            if (body < 1.0f || tail < 1.0f) {
                float dep = 0.5f + 0.5f * sin(t * loopw(0.23f + 0.10f * pr(seed, 450 + j)) + ph * 2.0f);
                float vis = mix(1.0f, 0.35f, dep * dep);
                float kind = pr(seed, 440 + j);
                float pat = sin(q.x * 40.0f + ph * 5.0f) + 0.7f * sin(q.y * 70.0f + ph);
                float3 white = float3(0.97f, 0.94f, 0.90f), red = float3(1.0f, 0.36f, 0.16f);
                float3 kc = kind < 0.35f ? (pat > 0.2f ? red : white)
                          : (kind < 0.60f ? float3(1.0f, 0.58f, 0.16f)
                          : (kind < 0.80f ? (pat > 0.6f ? float3(0.16f, 0.16f, 0.18f) : (pat > -0.3f ? red : white)) : float3(1.0f, 0.82f, 0.38f)));
                col = mix(col, kc, vis); L = mix(L, 0.98f, vis);
                if (body >= 1.0f) glyph = abs(fw.x) > 0.5f ? (fw.x > 0.0f ? 3.0f : 1.0f) : (fw.y > 0.0f ? 31.0f : 30.0f);
                else glyph = r < 0.5f ? 21.0f : 22.0f;
                break;
            }
        }
        // le foglie di loto, che vanno appena alla deriva; su una c'è un fiore rosa
        if (pond) {
            for (int j = 0; j < 3; j++) {
                float pa = pr(seed, 460 + j) * 6.2832f, pd = 0.30f + 0.42f * pr(seed, 463 + j);
                float2 c = float2(cos(pa), sin(pa)) * R * pd + 0.04f * float2(sin(t * loopw(0.07f) + pa), cos(t * loopw(0.05f) + pa));
                float rr = 0.13f + 0.06f * pr(seed, 466 + j);
                float2 q = w - c;
                float an = fract(atan2(q.y, q.x) / 6.2832f + pr(seed, 469 + j));
                if (length(q) < rr && an > 0.07f) {
                    col = float3(0.40f, 0.70f, 0.40f); L = 0.60f + 0.20f * r;
                    glyph = length(q) > rr * 0.62f ? (r < 0.5f ? 26.0f : 21.0f) : (r < 0.5f ? 9.0f : 27.0f);
                    if (j == 0 && length(q - float2(0.0f, -0.01f)) < rr * 0.42f) { col = float3(1.0f, 0.64f, 0.80f); L = 0.98f; glyph = 10.0f; }
                }
            }
        }
    }

    // Il quadratino della cella nella tela delle celle: un pixel per segno.
    vertex VFull propCellVS(uint vid [[vertex_id]], constant U &u [[buffer(0)]], constant PD &d [[buffer(1)]]) {
        float2 lo, hi; propRect(d, u, lo, hi);
        float2 cs = propCell(u, d);
        int2 n = min(int2(ceil(hi / cs)) - int2(floor(lo / cs)), PROP_SLOT);
        float2 c = corner6(vid) * 0.5f + 0.5f;
        float2 px = float2(d.tex) + c * float2(n);
        VFull o; o.pos = float4(px.x / PROP_TEX * 2.0f - 1.0f, 1.0f - px.y / PROP_TEX * 2.0f, 0.0f, 1.0f);
        return o;
    }

    // rgb: colore per luce; a: quale segno, -1 se il raggio non tocca niente
    fragment float4 propCellFS(VFull in [[stage_in]], constant U &u [[buffer(0)]], constant PD &d [[buffer(1)]], constant PL *lamps [[buffer(2)]]) {
        float2 lo, hi; propRect(d, u, lo, hi);
        float2 cs = propCell(u, d);
        int2 id = int2(floor(lo / cs)) + int2(in.pos.xy) - d.tex;
        float2 m = (float2(id) + 0.5f) * cs;
        float3 dW = float3(0.0f, -u.sinP, -u.cosP), upW = float3(0.0f, u.cosP, -u.sinP);
        float3 ro = float3(m.x, 0.0f, 0.0f) + upW * m.y - dW * 8.0f;
        float3 rd = dW;
        float3 b0, b1; propBox(d, b0, b1);
        // il raggio non ha componente x: la x si prova a parte, senza dividere per zero
        float2 inv = 1.0f / rd.yz;
        float2 t0 = (b0.yz - ro.yz) * inv, t1 = (b1.yz - ro.yz) * inv;
        float2 tmn = min(t0, t1), tmx = max(t0, t1);
        float tin = max(tmn.x, tmn.y), tout = min(tmx.x, tmx.y);
        if (ro.x < b0.x || ro.x > b1.x) tout = -1.0f;
        float t = max(tin, 0.0f); float2 mm = float2(1.0f, 0.0f); bool hit = false;
        if (tout > t) {
            for (int i = 0; i < 80; i++) {
                mm = propMap(ro + rd * t, d, u.time);
                if (mm.x < 0.004f) { hit = true; break; }
                t += mm.x;
                if (t > tout) break;
            }
        }
        float3 p = ro + rd * t;
        if (!hit) return float4(0.0f, 0.0f, 0.0f, -1.0f);

        const float2 kk = float2(1.0f, -1.0f); const float eps = 0.006f;
        float3 n = normalize(kk.xyy * propMap(p + kk.xyy * eps, d, u.time).x + kk.yyx * propMap(p + kk.yyx * eps, d, u.time).x +
                             kk.yxy * propMap(p + kk.yxy * eps, d, u.time).x + kk.xxx * propMap(p + kk.xxx * eps, d, u.time).x);
        float3 LW = normalize(float3(-0.50f, 0.78f, 0.42f));
        float diff = max(dot(n, LW), 0.0f);
        float fres = pow(1.0f - max(dot(n, -rd), 0.0f), 2.0f);
        // fra i grumi e sotto il tetto la luce entra meno
        float ao = clamp(0.35f + 0.65f * propMap(p + n * 0.18f, d, u.time).x / 0.18f, 0.0f, 1.0f);
        // la luce che il samurai porta con sé: passando accende le cose vicine
        float2 px = d.base + float2(m.x, -m.y) * u.k;
        float hl = heroLight(px, u);
        float I = (0.16f + 0.80f * diff + 0.20f * fres) * ao * (1.0f + 0.9f * hl);
        // le lanterne e gli shoji vicini: la loro luce sulle cose, calda, più forte sulle facce girate verso di loro
        float3 lmp = lampOn(d.base, p, u, lamps, d.kind == 2 ? -1 : d.seed);
        float lml = max(lmp.r, max(lmp.g, lmp.b));
        int mat = int(mm.y + 0.5f);
        int2 ic = id + int2(4096 + (d.seed & 1023), 4096);
        float r = h1(ic, 330);
        float3 col; float L; float glyph = -1.0f; float emit = 0.0f;
        if (mat == 1) {
            col = float3(0.64f, 0.52f, 0.48f); L = I * 1.05f + 0.06f;
            glyph = abs(n.x) > 0.55f ? (n.x > 0.0f ? 15.0f : 14.0f) : (r < 0.8f ? 16.0f : 17.0f);
            if (L < 0.18f) glyph = r < 0.5f ? 7.0f : 6.0f;
        } else if (mat == 2) {
            float tint = h1(int2(floor(p.xz * 2.2f)) + int2(512), 331);
            col = mix(float3(1.0f, 0.60f, 0.74f), float3(1.0f, 0.84f, 0.89f), tint * tint);
            col = mix(float3(0.78f, 0.38f, 0.54f), col, smoothstep(0.10f, 0.45f, I));
            L = I * 1.20f + 0.05f;
        } else if (mat == 3) {
            // le tegole: colonne di coppi, e lungo la gronda la fila dei loro tondi
            House H = houseOf(d.seed);
            col = float3(0.50f, 0.55f, 0.68f); L = I * 0.92f;
            bool slope = n.y > 0.30f;
            float eave = H.type == 2 ? min(abs(p.y - H.yE + 0.02f) * 1.8f, abs(p.y - H.y2 - 0.02f)) : p.y - H.yE - (H.type == 1 ? 0.08f : 0.0f);
            // l'irimoya ha il tetto di rame, verde di patina
            if (H.type == 1) col = float3(0.40f, 0.64f, 0.58f);
            if (!slope) glyph = 8.0f;
            else if (abs(eave) < 0.10f) { glyph = r < 0.6f ? 21.0f : 22.0f; L = max(L, 0.45f) * 1.05f; }
            else if (abs(n.x) > 0.45f) glyph = n.x < 0.0f ? 12.0f : 13.0f;
            else glyph = (id.x % 3) == 0 ? 16.0f : ((id.y & 1) == 0 ? 30.0f : 2.0f);
            if (L < 0.16f) glyph = 7.0f;
        } else if (mat == 4) {
            col = float3(0.72f, 0.76f, 0.88f); L = max(I, 0.5f) * 1.25f; glyph = 2.0f;
        } else if (mat == 5) {
            col = float3(0.60f, 0.47f, 0.37f); L = I * 0.85f; glyph = n.y > 0.5f ? ((id.y & 1) == 0 ? 2.0f : 8.0f) : 2.0f;
        } else if (mat == 6) {
            House H = houseOf(d.seed);
            float bays = max(round(2.0f * H.hw / 0.95f), 2.0f), sp = 2.0f * H.hw / bays;
            float bx = (p.x + H.hw) / sp;
            float py = p.y;
            float bay = floor(bx), bf = fract(bx);
            bool front = n.z > 0.7f;
            bool lit = pr(d.seed, 60 + int(bay)) < (H.type == 3 ? 0.45f : (H.type == 2 ? 0.80f : 0.66f));
            bool frame = bf < 0.07f || bf > 0.93f;
            bool rail = abs(py - 0.46f) < 0.06f || abs(py - (H.yE - 0.22f)) < 0.05f;
            // la grata: kumiko sottile negli shoji, listelli fitti (koshi) nella machiya
            float hx = 0.026f, hy = 0.04f / max(u.cosP, 0.3f);
            float kx = (p.x + H.hw) / 0.23f, ky = (py - 0.52f) / 0.27f;
            bool barX = H.type == 2 ? (id.x & 1) == 0 : abs(fract(kx + 0.5f) - 0.5f) * 0.23f < hx;
            bool barY = H.type == 2 ? false : abs(fract(ky + 0.5f) - 0.5f) * 0.27f < hy;
            if (front && !frame && !rail && lit) {
                // dentro c'è una lampada (a volte due): la carta è chiara vicino a lei, scura lontano
                float lx = (pr(d.seed, 80) * 2.0f - 1.0f) * H.hw * 0.65f;
                float ly = 0.75f + 0.25f * pr(d.seed, 81);
                float2 dl = float2((p.x - lx) / (H.hw * 1.05f), (py - ly) / 1.0f);
                float glow = exp(-dot(dl, dl) * 1.3f);
                if (pr(d.seed, 82) < 0.5f) { float2 d2 = float2((p.x + lx * 0.9f) / (H.hw * 0.55f), (py - ly) / 0.75f); glow = max(glow, 0.75f * exp(-dot(d2, d2) * 1.6f)); }
                // la fiamma respira, a volte trema
                float ph = pr(d.seed, 83) * 6.28f;
                float fl = 0.86f + 0.07f * sin(u.time * loopw(0.83f) + ph) + 0.05f * sin(u.time * loopw(2.9f) + ph * 2.0f) * sin(u.time * loopw(0.31f) + ph)
                         + 0.02f * sin(u.time * loopw(7.3f) + bay * 1.9f);
                float Lp = (0.48f + 0.64f * glow) * fl;
                // qualcuno passa dietro la carta: la sua ombra scivola da un capo all'altro della casa
                if (pr(d.seed, 90) < 0.70f) {
                    float span = 2.0f * H.hw + 1.6f;
                    float rate = loopr(0.020f + 0.014f * pr(d.seed, 91));
                    float xs = -H.hw - 0.8f + fract(u.time * rate + pr(d.seed, 92)) * span;
                    if (pr(d.seed, 93) < 0.5f) xs = -xs;
                    float2 q = float2(p.x - xs, py - 0.015f * sin(u.time * loopw(3.1f)));
                    float head = length(q - float2(0.0f, 1.44f)) - 0.13f;
                    float body = segDist(q, float2(0.0f, 0.50f), float2(0.0f, 1.10f)) - 0.19f;
                    float shoulders = length((q - float2(0.0f, 1.16f)) / float2(1.7f, 0.75f)) - 0.17f;
                    float sd = min(min(head, body), shoulders);
                    Lp *= 1.0f - 0.80f * (1.0f - smoothstep(-0.03f, 0.06f, sd));
                }
                emit = 1.0f; L = Lp;
                col = mix(float3(0.95f, 0.42f, 0.16f), float3(1.0f, 0.88f, 0.60f), clamp(Lp * Lp, 0.0f, 1.0f));
                if (barX || barY) {
                    glyph = barX && barY ? 9.0f : (barX ? 16.0f : 8.0f);
                    col = mix(col, float3(0.55f, 0.30f, 0.18f), 0.55f); L *= 0.62f;
                } else {
                    glyph = Lp < 0.26f ? 7.0f : (Lp < 0.40f ? 6.0f : (Lp < 0.56f ? 21.0f : (Lp < 0.72f ? 22.0f : (Lp < 0.90f ? 11.0f : 23.0f))));
                }
            } else if (front && (frame || rail)) {
                col = float3(0.60f, 0.44f, 0.34f); L = I * 0.85f; glyph = frame ? 16.0f : 2.0f;
            } else if (front) {
                // spento: la carta al buio, la grata appena
                col = float3(0.52f, 0.48f, 0.52f); L = I * 0.50f;
                glyph = barX && barY ? 9.0f : (barX ? 16.0f : (barY ? 8.0f : 7.0f));
            } else if (H.type == 3) {
                col = float3(0.46f, 0.36f, 0.30f); L = I * 0.66f; glyph = 16.0f;
            } else {
                col = float3(0.66f, 0.66f, 0.72f); L = I * 0.62f;
            }
        } else if (mat == 7) {
            col = float3(0.62f, 0.45f, 0.35f); L = I * 0.90f; glyph = 16.0f;
        } else if (mat == 8) {
            col = float3(1.0f, 0.45f, 0.30f); emit = 1.0f; L = 1.05f;
            glyph = abs(n.y) > 0.75f ? 2.0f : (r < 0.5f ? 22.0f : 21.0f);
        } else if (mat == 9) {
            col = float3(0.64f, 0.66f, 0.74f); L = I * 0.92f;
            // i sassi dello stagno e del laghetto, tondi
            if (d.kind == 5) { col = float3(0.56f, 0.58f, 0.64f); L = I * 0.72f + 0.04f; glyph = L < 0.30f ? 7.0f : (L < 0.50f ? (r < 0.5f ? 21.0f : 6.0f) : (r < 0.5f ? 22.0f : 21.0f)); }
        } else if (mat == 11) {
            // la carta gialla accesa: più chiara dove la fiamma è vicina, più scura verso i bordi; l'andon ha le stecche
            float3 at, lcol; float R, wide;
            lampOf(4, d.seed, u.time, at, lcol, R, wide);
            float facing = max(dot(n, -rd), 0.0f);
            float fl = lcol.r;
            float core = clamp(0.55f + 0.45f * facing, 0.0f, 1.0f);
            col = mix(float3(1.0f, 0.62f, 0.22f), float3(1.0f, 0.90f, 0.55f), core * core);
            emit = 1.0f; L = (0.70f + 0.40f * core) * fl;
            bool rib = (d.seed & 1) == 0 && ((id.y % 4) == 0 || (id.x % 3) == 0);
            if (rib) { glyph = (id.y % 4) == 0 ? 8.0f : 16.0f; L *= 0.78f; col = mix(col, float3(1.0f, 0.55f, 0.20f), 0.4f); }
            else glyph = L > 1.0f ? (r < 0.5f ? 23.0f : 11.0f) : (L > 0.85f ? (r < 0.5f ? 11.0f : 24.0f) : (r < 0.5f ? 24.0f : 21.0f));
        } else if (mat == 12) {
            col = float3(0.36f, 0.26f, 0.22f); L = I * 0.80f + 0.05f;
            glyph = r < 0.5f ? 16.0f : 2.0f;
            // le assi del ponticello, viste da sopra: righe di traverso
            if (d.kind == 5) { col = float3(0.62f, 0.46f, 0.36f); L = I * 0.78f + 0.06f; glyph = n.y > 0.5f ? ((id.x % 3) == 0 ? 6.0f : 16.0f) : 2.0f; }
        } else if (mat == 21) {
            col = float3(0.96f, 0.30f, 0.20f); L = max(I * 1.10f + 0.14f, 0.50f);
            glyph = abs(n.y) > 0.6f ? 2.0f : (abs(n.x) > 0.6f ? 16.0f : (n.y > 0.0f ? 2.0f : 16.0f));
        } else if (mat == 22) {
            col = float3(0.30f, 0.30f, 0.34f); L = I * 0.85f + 0.04f; glyph = n.y > 0.5f ? 8.0f : 2.0f;
            if (d.kind == 5) { col = float3(0.46f, 0.42f, 0.36f); L = I * 1.0f + 0.10f; glyph = 21.0f; }
        } else if (mat == 29) {
            waterShade(p, d.seed, u.time, r, col, L, glyph);
            L += 0.30f * hl;
        } else if (mat == 15) {
            // la paglia: fili lungo la falda, e lo spessore della gronda a ciuffi
            col = mix(float3(0.50f, 0.44f, 0.30f), float3(0.74f, 0.66f, 0.46f), r); L = I * 1.0f + 0.03f;
            if (n.y < 0.30f) glyph = r < 0.4f ? 33.0f : (r < 0.7f ? 4.0f : 32.0f);
            else if (abs(n.x) > 0.50f) glyph = n.x < 0.0f ? 12.0f : 13.0f;
            else glyph = r < 0.45f ? 16.0f : (r < 0.75f ? 32.0f : 17.0f);
            if (L < 0.16f) glyph = 7.0f;
        } else if (mat == 16) {
            // l'intonaco bianco della kura: liscio, segni piccoli
            col = float3(0.86f, 0.86f, 0.84f); L = I * 1.0f + 0.08f;
            glyph = r < 0.6f ? 6.0f : 7.0f;
        } else if (mat == 17) {
            // namako: le piastrelle scure con le giunte bianche a rombi
            float fu = abs(n.x) > 0.6f ? p.z : p.x;
            float a1 = abs(fract((fu + p.y) / 0.22f + 0.5f) - 0.5f), a2 = abs(fract((fu - p.y) / 0.22f + 0.5f) - 0.5f);
            bool j1 = a1 < 0.16f, j2 = a2 < 0.16f;
            if (j1 || j2) { col = float3(0.88f, 0.88f, 0.86f); L = I * 1.0f + 0.10f; glyph = j1 && j2 ? 25.0f : (j1 ? 13.0f : 12.0f); }
            else { col = float3(0.32f, 0.34f, 0.40f); L = I * 0.70f; glyph = 7.0f; }
        } else if (mat == 18) {
            // il noren: stoffa tinta, con lo stemma bianco nel mezzo
            float hue = pr(d.seed, 9);
            col = hue < 0.45f ? float3(0.34f, 0.42f, 0.74f) : (hue < 0.8f ? float3(0.78f, 0.30f, 0.30f) : float3(0.50f, 0.40f, 0.32f));
            L = I * 0.95f + 0.08f; glyph = 16.0f;
            House H = houseOf(d.seed);
            if (abs(p.y - (H.yE - 0.44f)) < 0.06f && (id.x % 4) == 1) { col = float3(0.92f, 0.90f, 0.86f); glyph = 21.0f; L = max(L, 0.6f); }
        } else if (mat == 19) {
            // machiya, il piano di sopra: intonaco, e sul davanti la finestra a listelli con una luce fioca
            House H = houseOf(d.seed);
            bool front = n.z > 0.7f;
            bool win = front && p.y > H.yE + 0.40f && p.y < H.y2 - 0.28f && abs(p.x) < H.hw - 0.40f;
            if (win && (id.x & 1) == 0) { col = float3(0.52f, 0.40f, 0.32f); L = I * 0.80f + 0.08f; glyph = 16.0f; }
            else if (win) {
                float ph = pr(d.seed, 84) * 6.28f;
                col = float3(1.0f, 0.70f, 0.38f); emit = 1.0f; L = 0.55f * (0.9f + 0.1f * sin(u.time * loopw(0.6f) + ph));
                glyph = r < 0.5f ? 6.0f : 21.0f;
            } else { col = float3(0.78f, 0.76f, 0.72f); L = I * 0.92f + 0.04f; }
        } else {
            // la finestrella della kura: una luce calda dietro gli sportelli
            col = float3(1.0f, 0.74f, 0.40f); emit = 1.0f; L = 0.85f + 0.08f * sin(u.time * loopw(0.7f) + float(d.seed & 63));
            glyph = r < 0.5f ? 11.0f : 22.0f;
        }
        if (emit < 0.5f && lml > 0.004f) { L *= 1.0f + 1.6f * lml; col = mix(col, lmp / lml, min(lml * 1.2f, 0.70f)); }
        float idx = glyph >= 0.0f ? glyph : propGlyph(L + (h1(ic, 332) - 0.5f) * 0.10f, r, mat);
        if (idx < 0.5f && mat != 2) idx = r < 0.5f ? 7.0f : 33.0f;
        float lum = mix(0.55f, 1.0f, clamp(L, 0.0f, 1.0f)) * clamp(L * 1.5f, 0.30f, 1.15f) * (emit > 0.0f ? 1.0f : 0.85f);
        // il segno porta anche quanto è acceso: il bagliore delle cose che fanno luce è più forte
        return float4(col * lum, idx + 0.5f * emit);
    }

    vertex VProp propsVS(uint vid [[vertex_id]], constant U &u [[buffer(0)]], constant PD &d [[buffer(1)]]) {
        float2 lo, hi; propRect(d, u, lo, hi);
        float2 c = corner6(vid) * 0.5f + 0.5f;
        VProp o;
        o.m = mix(lo, hi, c);
        o.pos = float4(toClip(d.base + float2(o.m.x, -o.m.y) * u.k, u), 0.0f, 1.0f);
        return o;
    }

    fragment float4 propsFS(VProp in [[stage_in]], constant U &u [[buffer(0)]], constant PD &d [[buffer(1)]],
                            texture2d<float> atlas [[texture(0)]], texture2d<float> cells [[texture(4)]], sampler tri [[sampler(0)]]) {
        float2 lo, hi; propRect(d, u, lo, hi);
        float2 cs = propCell(u, d);
        int2 i0 = int2(floor(lo / cs));
        int2 n = min(int2(ceil(hi / cs)) - i0, PROP_SLOT);
        float2 cuv = in.m / cs;
        int2 id = int2(floor(cuv)); float2 fr = cuv - float2(id);
        int2 tc = id - i0;
        float4 cell = float4(0.0f, 0.0f, 0.0f, -1.0f);
        bool inside = all(tc >= int2(0)) && all(tc < n);
        if (inside) cell = cells.read(uint2(d.tex + tc));
        float2 dx = dfdx(cuv) / 1.5f, dy = dfdy(cuv) / 1.5f;
        float gmax = max(length(dx), length(dy)) * 1.5f;
        if (gmax > 0.6f) { dx *= 0.6f / gmax; dy *= 0.6f / gmax; }
        float boost = mix(1.5f, 3.2f, smoothstep(0.05f, 0.22f, gmax));

        // i petali che cadono dai ciliegi: segni rosa radi, su una loro griglia che scende
        float4 petal = float4(0.0f);
        if (d.kind == 1) {
            float pc = 0.13f;
            float fall = loopr(0.30f / pc) * pc, drift = loopr(0.11f / pc) * pc;
            float2 q = float2(in.m.x + u.time * drift, in.m.y + u.time * fall) / pc;
            // la casella conta modulo le caselle di un periodo: quando il tempo riparte i petali restano gli stessi
            int2 per = int2(round(float2(0.11f, 0.30f) / pc * 4096.0f));
            int2 qc = int2(floor(q)) % per; qc += select(int2(0), per, qc < 0);
            qc += int2(8192 + (d.seed & 255) * 3, 8192);
            float2 qf = fract(q);
            float yb = in.m.y / TREE_S;
            float span = smoothstep(1.9f, 1.2f, abs(in.m.x / TREE_S)) * smoothstep(-0.8f, 0.2f, yb) * smoothstep(2.4f, 1.5f, yb);
            if (h1(qc, 320) < 0.050f * span) {
                float pg = h1(qc, 321) < 0.5f ? 32.0f : (h1(qc, 322) < 0.5f ? 33.0f : 7.0f);
                float2 g = (qf - 0.5f) * float2(pc / cs.x, pc / cs.y) / float2(1.1f, 1.0f) + 0.5f; g.y = 1.0f - g.y;
                float pa = atlas.sample(tri, atlasUV(pg, clamp(g, 0.0f, 1.0f)), gradient2d(dx / ATL, dy / ATL)).r;
                pa = clamp(pa * boost, 0.0f, 1.0f) * (0.55f + 0.45f * h1(qc, 323));
                petal = float4(float3(1.0f, 0.64f, 0.78f) * pa, pa);
            }
        }
        if (cell.a < 0.0f) {
            if (petal.a <= 0.0f) discard_fragment();
            return petal;
        }
        // sul bordo della cosa solo i segni, senza il nero sotto: il contorno resta di lettere, non di quadretti
        bool edge = false;
        for (int k = 0; k < 4; k++) {
            int2 o = int2(k == 0 ? 1 : (k == 1 ? -1 : 0), k == 2 ? 1 : (k == 3 ? -1 : 0));
            int2 nc = tc + o;
            if (any(nc < int2(0)) || any(nc >= n) || cells.read(uint2(d.tex + nc)).a < 0.0f) edge = true;
        }
        float idx = floor(cell.a), emit = (cell.a - idx) * 2.0f;
        float2 uvg = (fr - 0.5f) / float2(1.05f, 1.02f) + 0.5f; uvg.y = 1.0f - uvg.y;
        float a = atlas.sample(tri, atlasUV(idx, clamp(uvg, 0.0f, 1.0f)), gradient2d(dx / ATL, dy / ATL)).r * step(0.5f, idx);
        a = clamp(a * boost, 0.0f, 1.0f);
        float gl = atlas.sample(tri, atlasUV(idx, clamp(uvg, 0.0f, 1.0f)), gradient2d(dx * 5.0f / ATL, dy * 5.0f / ATL)).r * step(0.5f, idx);
        a = max(a, clamp(1.3f * gl, 0.0f, emit > 0.25f ? 0.60f : 0.36f));
        // in miniatura i segni diventano righe piene
        float small = smoothstep(0.22f, 0.45f, gmax) * smoothstep(75.0f, 55.0f, u.k);
        float band = smoothstep(0.05f, 0.25f, fr.y) * smoothstep(0.95f, 0.75f, fr.y);
        a = mix(a, band * (0.6f + 0.4f * h1(id + int2(4096), 335)), small);
        float3 col = cell.rgb;
        // nella notte: le parti che non fanno luce un po' più spente e prese dalla profondità; quelle che fanno luce
        // (shoji, lanterne) solo a metà, così risaltano
        col = (emit > 0.25f ? col : col * 0.80f);
        col = mix(col, depthFog(col, in.pos.xy, u), emit > 0.25f ? 0.55f : 1.0f);
        petal.rgb *= depthLight(in.pos.xy, u);
        float3 bg = float3(0.012f, 0.014f, 0.018f) + col * (0.018f + 0.040f * emit);
        float4 o = edge ? float4(col * a, a) : float4(mix(bg, col, a), 1.0f);
        // i petali davanti
        o = float4(petal.rgb + o.rgb * (1.0f - petal.a), petal.a + o.a * (1.0f - petal.a));
        return o;
    }

    """

    // MARK: - La figura

    /// Il motore di chi cammina, in comune fra il samurai e la ragazza: il riquadro sullo schermo, le forme di base, lo
    /// scheletro del passo (gamba a due ossa, piede che rulla), la griglia di lettere che segue il bacino e le due
    /// passate. Ogni figura porta dopo questo pezzo il suo corpo (`Pose`, `pose`, `map`, `heroShade`) e le sue due
    /// passate (`heroCellFS`, `heroFS`). Anche le cose lungo la strada usano le forme di base di qui.
    private static let figure = """
    struct VHero { float4 pos [[position]]; float2 m; };

    // Il riquadro della figura sullo schermo, in metri dal punto sotto i piedi: la lama in mano esce dal fianco.
    #define HBX 1.25f
    #define HBY0 -0.62f
    #define HBY1 2.35f

    vertex VHero heroVS(uint vid [[vertex_id]], constant U &u [[buffer(0)]]) {
        float2 c = corner6(vid) * 0.5f + 0.5f;
        VHero o;
        o.m = mix(float2(-HBX, HBY0), float2(HBX, HBY1), c);
        o.pos = float4(toClip(u.anchor + float2(o.m.x, -o.m.y) * u.k, u), 0.0f, 1.0f);
        return o;
    }

    static float sdTaper(float3 p, float3 a, float3 b, float ra, float rb) {
        float3 pa = p - a, ba = b - a; float h = clamp(dot(pa, ba) / dot(ba, ba), 0.0f, 1.0f);
        return length(pa - ba * h) - mix(ra, rb, h);
    }

    static float smin(float a, float b, float k) { float h = clamp(0.5f + 0.5f * (b - a) / k, 0.0f, 1.0f); return mix(b, a, h) - k * h * (1.0f - h); }

    static float smax(float a, float b, float k) { return -smin(-a, -b, k); }

    static float sdBoxR(float3 q, float3 b, float r) {
        float3 d = abs(q) - b + r;
        return length(max(d, 0.0f)) + min(max(d.x, max(d.y, d.z)), 0.0f) - r;
    }

    static float2 uni(float2 a, float2 b) { return a.x < b.x ? a : b; }

    // La gamba: coscia e stinco; la caviglia sta a 7,5 cm da terra.
    #define LR0 0.092f
    #define LR1 0.100f
    #define LR2 0.118f
    #define THIGH 0.43f
    #define SHIN 0.42f
    #define ANK 0.075f
    #define LIST 0.004f

    // Il piede in appoggio, s da 0 (il tallone tocca) a 1 (le dita si staccano): il punto a terra va indietro alla
    // velocità del mondo, così il piede non scivola. Prima il piede ruota sul tallone fino a posarsi, alla fine sulle
    // dita. Inclinazione positiva: punta in su.
    static float2 stanceAnkle(float s, float S, thread float &pit) {
        float ax = S * (0.5f - s);
        float up = 0.12f * (1.0f - smoothstep(0.0f, 0.16f, s));
        float rise = 0.62f * pow(smoothstep(0.52f, 1.0f, s), 1.4f);
        pit = up - rise;
        if (pit >= 0.0f) return float2(ax - 0.055f, 0.0f) + rot2(float2(0.055f, ANK), pit);
        return float2(ax + 0.15f, 0.0f) + rot2(float2(-0.15f, ANK), pit);
    }

    // In volo: da dove si è staccato a dove appoggerà, partendo e arrivando con la velocità vera dell'appoggio,
    // anche in verticale (un'interpolazione di Hermite): il tallone che sale allo stacco continua a salire, all'arrivo
    // il piede scende con la rotazione sul tallone. Nessuno scatto né allo stacco né all'arrivo.
    static float2 swingAnkle(float s, float S, float duty, float lift, thread float &pit) {
        float p0, p1, pq;
        float2 a0 = stanceAnkle(1.0f, S, p0), a1 = stanceAnkle(0.0f, S, p1);
        float r = (1.0f - duty) / duty / 0.015f;
        float2 v0 = (a0 - stanceAnkle(0.985f, S, pq)) * r, v1 = (stanceAnkle(0.015f, S, pq) - a1) * r;
        float s2 = s * s, s3 = s2 * s;
        float2 a = (2.0f * s3 - 3.0f * s2 + 1.0f) * a0 + (s3 - 2.0f * s2 + s) * v0 + (3.0f * s2 - 2.0f * s3) * a1 + (s3 - s2) * v1;
        // il piede si alza presto, col ginocchio che si piega dietro, e a metà volo passa basso, a pochi centimetri da terra
        float o = 1.0f - s;                                         // s² o⁴ ha pendenza zero ai due capi: allo stacco e all'appoggio
        a.y += lift * 45.5625f * s * s * o * o * o * o;             // la velocità resta quella dell'Hermite; il colmo a un terzo del volo
        float sn = sin(PI * s);
        pit = mix(p0, p1, smoothstep(0.0f, 1.0f, s)) + 0.16f * sn * s;
        return a;
    }

    static float2 ankleAt(float t, float S, float duty, float lift, thread float &pit) {
        t = fract(t);
        return t < duty ? stanceAnkle(t / duty, S, pit) : swingAnkle((t - duty) / (1.0f - duty), S, duty, lift, pit);
    }

    // Il ginocchio con due ossa, sempre in avanti.
    static float3 ikKnee(float3 hip, float3 ank) {
        float3 d = ank - hip; float L = max(length(d), 1e-4f);
        float Lc = min(L, (THIGH + SHIN) * 0.999f);
        float3 dir = d / L;
        float a = (THIGH * THIGH - SHIN * SHIN + Lc * Lc) / (2.0f * Lc);
        float h = sqrt(max(THIGH * THIGH - a * a, 0.0f));
        float3 perp = normalize(float3(1.0f, 0.0f, 0.04f) - dir * dot(float3(1.0f, 0.0f, 0.04f), dir));
        return hip + dir * a + perp * h;
    }

    // In volo, poco prima di appoggiare, il piede che va avanti non porta mai la gamba oltre la sua lunghezza: entro gli
    // ultimi due millimetri si avvicina appena al fianco, con dolcezza (all'appoggio la gamba è già più corta di così).
    static float3 reach(float3 hip, float3 ank) {
        const float Lm = 0.8485f, kk = 0.002f;
        float3 d = ank - hip; float L = length(d);
        if (L <= Lm - kk) return ank;
        return hip + d * ((Lm - kk * exp(-(L - Lm + kk) / kk)) / L);
    }

    static float3 legAt(float3 a, float3 b, float y) { return mix(a, b, clamp((a.y - y) / max(a.y - b.y, 1e-3f), 0.0f, 1.0f)); }

    // un fodero o una lama: un tubo appena schiacciato fra A e B, curvo verso N a metà (la curva della spada)
    static float sdScab(float3 p, float3 A, float3 B, float3 N, float r0, float r1, thread float &h) {
        float3 ch = B - A; float L = length(ch); float3 X = ch / L;
        float3 W = cross(X, N);
        float3 w = p - A;
        float x = dot(w, X); h = clamp(x / L, 0.0f, 1.0f);
        float e = dot(w, N) - 0.022f * 4.0f * h * (1.0f - h);
        float b = dot(w, W);
        return max(length(float2(e * 1.35f, b)) - mix(r0, r1, h), max(-x, x - L));
    }

    static float sdDisc(float3 p, float3 c, float3 ax, float r, float th) {
        float3 q = p - c; float a = dot(q, ax);
        return max(length(q - ax * a) - r, abs(a) - th);
    }

    // Il segno di un tessuto secondo la luce: dai più leggeri ai più pieni, `r` sceglie fra due dello stesso peso.
    static float toneGlyph(float L, float r) {
        if (L < 0.13f) return 0.0f;
        if (L < 0.26f) return r < 0.5f ? 7.0f : 33.0f;
        if (L < 0.40f) return r < 0.5f ? 6.0f : 8.0f;
        if (L < 0.55f) return r < 0.5f ? 2.0f : 9.0f;
        if (L < 0.71f) return r < 0.5f ? 27.0f : 26.0f;
        if (L < 0.88f) return r < 0.5f ? 18.0f : 19.0f;
        if (L < 1.08f) return r < 0.5f ? 11.0f : 35.0f;
        return r < 0.5f ? 23.0f : 36.0f;
    }

    // La figura in celle, come gli alberi e le case: una griglia di lettere dritte, ferma rispetto al punto sotto i piedi,
    // con le celle a meno di metà di quelle delle cose lungo la strada (la figura è circa 80 righe). Due passate, come per
    // le cose lungo la strada. La prima (`heroCellFS`) fa un raggio per cella, dal suo centro, in una tela piccola: se tocca
    // la figura la cella prende una lettera scelta dalla luce e dal pezzo (= l'obi, o e 0 l'orlo del cappello, = rossi i
    // foderi, <> le impugnature). La seconda (`heroFS`) disegna le lettere e guarda le quattro celle vicine: sul bordo della
    // figura solo la lettera, senza il velo sotto, così il contorno resta di lettere e non di quadretti; il cappello che
    // confina con altro è il suo orlo; sotto la tesa c'è l'ombra del cappello. Le cose sottili (spade, mani) prendono la
    // cella anche quando il raggio le sfiora, e vincono sulla stoffa dietro: altrimenti a celle così piccole sparirebbero e
    // tornerebbero a ogni passo.
    #define HCELL 0.45f
    // La tela delle celle: basta per la figura intera anche con le celle più piccole (108 x 84).
    #define HERO_TEX_W 128
    #define HERO_TEX_H 96

    static float2 heroCell(constant U &u) { return float2(max(0.052f, 6.0f / u.k), max(0.080f, 9.0f / u.k)) * HCELL; }

    // una cella in più per lato: la griglia si sposta col corpo
    static int2 heroLo(constant U &u) { return int2(floor(float2(-HBX, HBY0) / heroCell(u))) - 1; }

    static int2 heroN(constant U &u) { return min(int2(ceil(float2(HBX, HBY1) / heroCell(u))) + 1 - heroLo(u), int2(HERO_TEX_W, HERO_TEX_H)); }

    static float3 heroRo(float2 m, float3 fw, float3 rt, float3 dW, float3 upW) {
        float3 roW = float3(m.x, 0.0f, 0.0f) + upW * m.y - dW * 3.0f;
        return float3(dot(roW, fw), roW.y, dot(roW, rt));
    }

    // Un verso nella figura, visto sullo schermo: x a destra, y in su.
    static float2 heroScreen(float3 v, float3 fw, float3 rt, float3 upW) {
        float3 w = fw * v.x + float3(0.0f, v.y, 0.0f) + rt * v.z;
        return float2(w.x, dot(w, upW));
    }

    // quanto la griglia segue il bacino all'altezza y: niente ai piedi, tutto dai fianchi in su
    static float heroFollow(float y) { return smoothstep(0.12f, 0.80f, y); }

    // dallo schermo alla griglia, e ritorno (la griglia è tirata poco: tre passi bastano)
    static float2 heroToGrid(float2 m, float2 dr) { return m - dr * heroFollow(m.y); }

    static float2 heroFromGrid(float2 g, float2 dr) {
        float y = g.y;
        for (int i = 0; i < 3; i++) y = g.y + dr.y * heroFollow(y);
        return float2(g.x + dr.x * heroFollow(y), y);
    }

    // Le lettere della stoffa dalla più scura alla più piena: punti, poi minuscole (c r s u o x), poi % # @. Due per
    // gradino, scelte dalla cella: la stessa cella tiene la sua lettera finché la luce non cambia gradino.
    static float heroGlyph(float L, float r) {
        if (L < 0.14f) return r < 0.5f ? 7.0f : 33.0f;
        if (L < 0.26f) return r < 0.5f ? 6.0f : 7.0f;
        if (L < 0.38f) return r < 0.5f ? 26.0f : 29.0f;
        if (L < 0.52f) return r < 0.5f ? 27.0f : 28.0f;
        if (L < 0.66f) return r < 0.5f ? 21.0f : 25.0f;
        if (L < 0.80f) return r < 0.5f ? 24.0f : 21.0f;
        if (L < 0.95f) return r < 0.5f ? 11.0f : 24.0f;
        return r < 0.5f ? 23.0f : 34.0f;
    }

    // La lettera che segue un verso: il trattino, le due barre di sbieco, la sbarra dritta.
    static float lineGlyph(float2 d) {
        float a = fract(atan2(d.y, d.x) / PI + 1.0f + 0.125f);
        return a < 0.25f ? 8.0f : (a < 0.5f ? 12.0f : (a < 0.75f ? 16.0f : 13.0f));
    }

    // La tela delle celle: un pixel per cella, dall'angolo in alto a sinistra.
    struct VHeroCell { float4 pos [[position]]; };

    vertex VHeroCell heroCellVS(uint vid [[vertex_id]], constant U &u [[buffer(0)]]) {
        float2 px = (corner6(vid) * 0.5f + 0.5f) * float2(heroN(u));
        VHeroCell o; o.pos = float4(px.x / HERO_TEX_W * 2.0f - 1.0f, 1.0f - px.y / HERO_TEX_H * 2.0f, 0.0f, 1.0f);
        return o;
    }

    // La cella vicina: -1 se è fuori dalla figura (o fuori dalla tela).
    static float heroNeighbor(texture2d<float> cells, int2 q, int2 n) {
        if (q.x < 0 || q.y < 0 || q.x >= n.x || q.y >= n.y) return -1.0f;
        return cells.read(uint2(q)).a;
    }
    """

    // MARK: - Il samurai

    /// La figura: forme a distanza attraversate da un raggio, disegnate come alberi e case. Dal 10 dicembre sera è fatta
    /// di caratteri veri su una griglia dritta, ferma rispetto al punto sotto i piedi, con celle a meno di metà di quelle
    /// delle cose lungo la strada (la figura è circa 80 righe). Prima una passata piccola fa un raggio per cella e decide
    /// lettera e colore, poi la figura disegna le lettere. Sul bordo solo le lettere, dentro un velo della stessa luce
    /// sotto le lettere, così la sagoma si legge. La stoffa prende lettere dalla più leggera alla più piena (`. : c r s u
    /// o x % # @`), l'hakama pieghe `|` e fianchi `( )`, il cappello di paglia `- / | \` dalla punta `^` all'orlo, che è
    /// una fila di `o 0` che fa luce, con la sua ombra sotto la tesa. L'obi è una fila di `=` che fa luce, i foderi `=`
    /// rossi col puntale `>`, le impugnature `<>`, le guardie `o`. Katana e wakizashi nei foderi al fianco sinistro,
    /// verso chi guarda. Giacca aperta fino a metà coscia, hakama, maniche da kimono che si aprono al polso e pendono.
    ///
    /// Il passo è uno scheletro vero: gamba a due ossa con il ginocchio, piede che appoggia il tallone, rulla e si
    /// stacca sulle dita, velocità continua fra appoggio e volo. Le stoffe non sono incollate alle ossa: l'orlo
    /// della giacca si posa sulle cosce e resta indietro, l'orlo dell'hakama arriva dopo il piede, le maniche
    /// pendono e ondeggiano in ritardo sul braccio. Tutto in forma chiusa dalla fase del passo, senza memoria.
    /// Le gambe sono quasi tese all'appoggio, il bacino scende a ogni appoggio quanto serve, il piede in volo si alza
    /// presto e passa basso a metà. Il busto segue i fianchi un attimo dopo e si china a impulsi, le spalle girano, il
    /// capo annuisce, il cappello si inclina in ritardo. Il braccio destro dondola sciolto e poco, nella sua manica da
    /// kimono che pende a sacco; il fodero dondola e la mano sinistra sull'elsa lo segue. La griglia delle lettere sale e
    /// scende col bacino (ai piedi resta ferma): ferma sullo schermo, il cappello saltava di una riga alla volta.
    private static let samurai = """
    // Lo scheletro e le stoffe in un istante, calcolati una volta per frammento. x avanti, y in su, z a destra.
    struct Pose {
        float3 pel, hipR, hipL, kneeR, kneeL, ankR, ankL;
        float pitR, pitL;
        float3 chest, head, hat;
        float3 shR, shL, elR, elL, wrR, wrL;
        float3 sA, sB, sN, sH;          // la katana nel fodero: bocca, fondo, verso del dorso, pomolo
        float3 wA, wB, wH;              // la wakizashi nel fodero: bocca, fondo, pomolo
        float3 hemR, hemL;              // l'orlo dell'hakama, che arriva dopo il piede
        float3 coat;                    // di quanto l'orlo della giacca resta indietro e ondeggia
        float3 slR, slL;                // dove pendono le maniche
        float2 tilt;                    // di quanto il cappello si inclina in ritardo (avanti, di lato)
        float pelRest;                  // l'altezza di mezzo del bacino: la griglia delle lettere lo segue da lì
        float t, run;
    };
    static float swayAt(float t, float dsp, float run) { return 0.021f * (1.0f - 0.4f * run) * sin(2.0f * PI * (t - dsp)); }

    static Pose pose(constant U &u) {
        Pose P;
        float t = u.phase, S = u.gaitS, duty = u.gaitD;
        float run = clamp((S - 0.30f) / 0.60f, 0.0f, 1.0f);      // 0 passo lento, 1 passo svelto
        P.t = t; P.run = run;
        float lift = 0.030f * (1.0f + run);
        float pr, pl, q;
        float2 ar = ankleAt(t, S, duty, lift, pr), al = ankleAt(t + 0.5f, S, duty, lift, pl);
        // i fianchi stanno più bassi nel doppio appoggio, più alti a metà appoggio, e le gambe sono quasi tese in tutti e
        // due: a metà appoggio il ginocchio è piegato di 8 gradi, all'appoggio del tallone pure. Da lì le due altezze.
        float dsp = 0.5f * (duty - 0.5f);
        float yaw = 0.032f + 0.022f * run;
        // al passo svelto il ginocchio resta un po' piegato anche a metà appoggio: il bacino sale e scende meno (7,7 cm al massimo)
        float hi = ANK + 0.846f - LIST - 0.022f * smoothstep(0.55f, 1.0f, run);
        float ph; float2 a0 = stanceAnkle(0.0f, S, ph);
        float hx = a0.x - yaw;                                    // il tallone davanti al fianco, che è girato in avanti
        float b0 = 0.5f - 0.5f * cos(4.0f * PI * dsp);            // dove sta il bacino nella sua onda quando il tallone tocca
        float lo = (a0.y + sqrt(max(0.7157f - hx * hx, 0.30f)) + LIST * sin(2.0f * PI * dsp) - b0 * hi) / (1.0f - b0);
        lo = clamp(lo, hi - 0.12f, hi - 0.012f);                 // il basso è quello che la gamba tesa raggiunge: limitarlo di più la allungherebbe
        float bob = 0.5f - 0.5f * cos(4.0f * PI * (t - dsp));
        float sway = swayAt(t, dsp, run);
        // il peso: appena il tallone tocca il corpo affonda (il ginocchio si piega e assorbe), poi risale sulla gamba che
        // regge. Abbassare il bacino non allunga mai la gamba: il piede non scatta.
        float load = 0.5f + 0.5f * cos(4.0f * PI * (t - dsp - 0.09f));
        float dip = (0.026f + 0.006f * run) * load * load * load;
        P.pel = float3(0.0f, mix(lo, hi, bob) - dip, sway);
        P.pelRest = 0.5f * (lo + hi) - 0.010f;
        float rot = cos(2.0f * PI * t);                           // il fianco destro avanti quando appoggia il destro
        float list = LIST * sin(2.0f * PI * (t - dsp));
        P.hipR = P.pel + float3(yaw * rot, list, 0.088f);
        P.hipL = P.pel + float3(-yaw * rot, -list, -0.088f);
        P.ankR = float3(ar.x, ar.y, 0.080f); P.ankL = float3(al.x, al.y, -0.080f);
        if (fract(t) >= duty) P.ankR = reach(P.hipR, P.ankR);
        if (fract(t + 0.5f) >= duty) P.ankL = reach(P.hipL, P.ankL);
        P.pitR = pr; P.pitL = pl;
        P.kneeR = ikKnee(P.hipR, P.ankR); P.kneeL = ikKnee(P.hipL, P.ankL);
        // l'orlo dell'hakama: dove era il piede un attimo fa, appena più su e più fuori
        float2 hr = ankleAt(t - 0.035f, S, duty, lift, q), hl = ankleAt(t + 0.465f, S, duty, lift, q);
        P.hemR = float3(hr.x * 0.94f - 0.010f, hr.y + 0.010f, 0.096f);
        P.hemL = float3(hl.x * 0.94f - 0.010f, hl.y + 0.010f, -0.096f);

        // busto: appena chino, le spalle girano al contrario dei fianchi, il capo resta fermo
        // il busto segue il su e giù dei fianchi un attimo dopo e un po' meno, e si china appena di più quando spinge
        // il busto arriva un attimo dopo i fianchi, si china a ogni spinta, le spalle girano al contrario dei fianchi e
        // quella sopra il piede che regge scende; il capo annuisce dopo il busto, il cappello largo arriva ancora dopo
        float lean = 0.045f + 0.035f * run + 0.028f * cos(4.0f * PI * (t - dsp - 0.07f));
        float loadC = 0.5f + 0.5f * cos(4.0f * PI * (t - dsp - 0.12f)); float dipC = (0.026f + 0.006f * run) * loadC * loadC * loadC;
        float bobC = 0.5f - 0.5f * cos(4.0f * PI * (t - dsp - 0.04f));
        P.chest = float3(P.pel.x + lean, 0.5f * (lo + hi) + 0.85f * (hi - lo) * (bobC - 0.5f) - dipC + 0.495f, P.pel.z - sway * 0.40f);
        float cr = -(0.075f + 0.015f * run) * cos(2.0f * PI * (t - 0.04f));
        float roll = 0.022f * sin(2.0f * PI * (t - dsp - 0.08f));
        P.shR = P.chest + float3(cr, 0.010f - roll, 0.205f); P.shL = P.chest + float3(-cr, 0.010f + roll, -0.205f);
        P.head = P.chest + float3(0.040f + 0.020f * cos(4.0f * PI * (t - dsp - 0.13f)), 0.180f, sway * 0.22f);
        P.hat = P.head + float3(0.012f, 0.135f, 0.0f);
        P.tilt = float2(0.065f * (1.0f + 0.5f * run) * cos(4.0f * PI * (t - dsp - 0.17f)), 0.055f * sin(2.0f * PI * (t - dsp - 0.16f)));

        // braccio destro: dondola sciolto e al contrario della gamba destra, poco (il passo è lento e solenne),
        // l'avambraccio arriva dopo e resta appena piegato
        float aR = 0.02f + (0.22f + 0.10f * run) * cos(2.0f * PI * (t - 0.54f));
        P.elR = P.shR + float3(sin(aR), -cos(aR), 0.0f) * 0.285f + float3(0.0f, 0.0f, 0.040f);
        float fR = aR + 0.16f + (0.12f + 0.06f * run) * (0.5f + 0.5f * cos(2.0f * PI * (t - 0.62f)));
        P.wrR = P.elR + float3(sin(fR), -cos(fR), 0.02f) * 0.255f;

        // i foderi passano nell'obi al fianco sinistro e girano coi fianchi; la sinistra tiene la bocca del fodero
        float3 sh = float3(-yaw * rot, 0.0f, 0.0f);
        P.sA = P.pel + sh + float3(0.20f, 0.125f, -0.195f);
        // la coda del fodero dondola su e giù a ogni passo, dopo il bacino (perno alla cintura)
        float sw = 0.035f * cos(4.0f * PI * (t - dsp - 0.16f));
        P.sB = P.pel + sh * 2.2f + float3(-0.58f, -0.200f + sw, -0.255f);
        P.sN = normalize(cross(P.sB - P.sA, float3(0.0f, 0.0f, 1.0f)));
        P.wA = P.pel + sh + float3(0.13f, 0.160f, -0.160f);
        P.wB = P.pel + sh * 1.8f + float3(-0.34f, -0.010f + 0.6f * sw, -0.215f);
        P.wH = P.wA + normalize(P.wA - P.wB) * 0.20f;
        P.sH = P.sA + normalize(P.sA - P.sB) * 0.27f;
        P.wrL = P.sA + float3(-0.035f, 0.035f, -0.030f);
        // la mano resta sull'elsa, il gomito va avanti e indietro col passo
        float pump = cos(2.0f * PI * (t - 0.08f));
        P.wrL += float3(0.012f, 0.010f, 0.0f) * pump;
        P.elL = P.shL + float3(-0.075f + 0.045f * pump, -0.245f + 0.012f * pump, -0.080f - 0.015f * pump) + sh * 0.5f;

        // la giacca: l'orlo resta indietro mentre si cammina e ondeggia di lato dopo i fianchi
        float lag = swayAt(t - 0.11f, dsp, run);
        P.coat = float3(-0.030f - 0.035f * run + 0.024f * cos(4.0f * PI * (t - dsp - 0.10f)), 0.0f, 1.30f * lag - sway);
        // le maniche: pendono, restano indietro quando il braccio va avanti, e il passo le porta di lato
        // la manica destra è un sacco che pende giù e indietro, sempre lontano dal verso del braccio (così non si gira
        // mai di colpo), e ondeggia dopo il braccio
        P.slR = normalize(float3(-0.68f - 0.08f * run + 0.22f * sin(2.0f * PI * (t - 0.64f)), -1.0f, 0.05f + 0.6f * lag));
        P.slL = normalize(float3(-0.14f - 0.08f * run + 0.36f * sin(2.0f * PI * (t - 0.20f)), -1.0f, -0.06f + 0.6f * lag));
        return P;
    }

    // materiali: 1 hakama, 2 busto, 3 maniche, 4 obi, 5 pelle, 6 cappello, 7 lama, 8 piedi, 9 impugnatura,
    // 10 fodero, 11 giacca, 12 guardia
    static float3 kasaLocal(float3 p, thread const Pose &G, float3 look) {
        float3 l = p - G.hat;
        l.xy = rot2(l.xy, 0.13f + 0.20f * look.x * look.z + G.tilt.x);
        l.zy = rot2(l.zy, 0.24f * look.y * look.z + G.tilt.y);
        return l;
    }
    static float sdKasa(float3 p, thread const Pose &G, float3 look, thread float &t) {
        float3 l = kasaLocal(p, G, look);
        float2 q = float2(length(l.xz), -l.y); float2 e = float2(0.30f, 0.115f);
        t = clamp(dot(q, e) / dot(e, e), 0.0f, 1.0f);
        return length(q - e * t) - 0.012f;
    }

    // La giacca: un guscio sottile dalla vita all'orlo, aperto davanti. Si allarga quanto serve a coprire le cosce
    // che camminano dentro, e l'orlo resta indietro di `G.coat`. `kOut` dice a che altezza, `phi` l'angolo (0 davanti).
    static float coatDist(float3 p, thread const Pose &G, thread float &kOut, thread float &phi) {
        float yw = G.pel.y + 0.05f, yh = G.pel.y - 0.30f;
        float k = clamp((yw - p.y) / (yw - yh), 0.0f, 1.0f); kOut = k;
        float3 ax = G.pel + float3(0.012f, 0.0f, 0.0f) + G.coat * (k * k);
        float2 q = (p.xz - ax.xz) * float2(1.22f, 1.0f);
        float lq = max(length(q), 1e-4f); float2 dir = q / lq;
        float3 cR = legAt(G.hipR, G.kneeR, p.y), cL = legAt(G.hipL, G.kneeL, p.y);
        float2 rR = (cR.xz - ax.xz) * float2(1.22f, 1.0f), rL = (cL.xz - ax.xz) * float2(1.22f, 1.0f);
        float need = max(dot(rR, dir), dot(rL, dir)) + 0.110f;
        phi = atan2(q.y, q.x);
        float rad = smax(mix(0.195f, 0.215f, k), need, 0.05f) + 0.008f * sin(phi * 6.0f - 2.0f * PI * G.t * 2.0f) * k * k;
        float d = (lq - rad) * 0.80f;
        float shell = abs(d) - 0.011f;
        float hemY = yh + 0.018f * sin(phi * 3.0f + 1.0f) - 0.025f * (1.0f - smoothstep(0.3f, 1.2f, abs(phi)));
        shell = max(shell, max(p.y - yw, hemY - p.y));
        float th = 0.16f + 0.30f * k;
        return max(shell, (th - abs(phi)) * 0.20f);
    }
    // La manica del kimono: dal gomito si apre verso il polso e il suo orlo di sotto pende un poco verso `g` (la gravità
    // in ritardo), più verso il polso; l'apertura è tagliata dritta poco prima della mano.
    static float sleeveDist(float3 p, float3 el, float3 wr, float3 g) {
        float3 ua = wr - el; float L = length(ua); ua /= L;
        float3 v = normalize(g - ua * dot(g, ua)); float3 w = cross(ua, v);
        float3 l = float3(dot(p - el, ua), dot(p - el, v), dot(p - el, w));
        float x = clamp(l.x, 0.0f, L - 0.025f), k = x / L;
        float rad = mix(0.056f, 0.074f, k);
        float sag = 0.040f * k * k;                                 // il fondo che pende
        float2 q = float2(l.y - sag * 0.5f, l.z) * float2(1.0f / (1.0f + sag / rad), 1.0f);
        float d = length(q) - rad;
        return max(d * 0.85f, max(l.x - (L - 0.025f), -l.x - 0.02f));
    }
    // Il braccio dalla spalla al gomito: tondo alla spalla, più stretto al gomito, dentro la stoffa.
    // La manica da kimono del braccio destro: un sacco di stoffa che pende sotto l'avambraccio, dal gomito al polso, e
    // scende di più verso il polso, con l'angolo in basso tondo. Sopra è tonda attorno al braccio; dal polso esce la mano.
    static float sleeveBag(float3 p, float3 el, float3 wr, float3 g) {
        float3 ua = wr - el; float L = length(ua); ua /= L;
        float3 v = normalize(g - ua * dot(g, ua)); float3 w = cross(ua, v);
        float3 e = p - el;
        float x = dot(e, ua), y = dot(e, v), z = dot(e, w);
        float k = clamp(x / L, 0.0f, 1.0f);
        // il profilo di lato: da poco dietro il gomito a poco prima del polso, da sopra il braccio fin dove pende
        float x0 = -0.07f, x1 = L - 0.012f, y0 = -0.058f, y1 = mix(0.085f, 0.165f, k * k * (3.0f - 2.0f * k));
        float r = 0.050f;
        float2 q = abs(float2(x - 0.5f * (x0 + x1), y - 0.5f * (y0 + y1))) - 0.5f * float2(x1 - x0, y1 - y0) + r;
        float side = length(max(q, 0.0f)) + min(max(q.x, q.y), 0.0f) - r;
        // lo spessore: due strati di stoffa, più pieni vicino al braccio, sottili verso il fondo
        float th = mix(0.050f, 0.026f, clamp(y / y1, 0.0f, 1.0f));
        float2 b = float2(side, abs(z) - th);
        float slab = length(max(b, 0.0f)) + min(max(b.x, b.y), 0.0f);
        float tube = max(length(float2(y, z)) - mix(0.060f, 0.066f, k), max(x - x1, x0 - x));
        return smin(slab, tube, 0.030f) * 0.85f;
    }
    // Il braccio destro sopra il gomito: la manica è già larga dalla spalla.
    static float upperArmWide(float3 p, float3 sh, float3 el) {
        return smin(length(p - sh - float3(0.0f, -0.015f, 0.0f)) - 0.076f, sdTaper(p, sh, el, 0.074f, 0.070f), 0.04f);
    }
    static float upperArm(float3 p, float3 sh, float3 el) {
        return smin(length(p - sh - float3(0.0f, -0.015f, 0.0f)) - 0.072f, sdTaper(p, sh, el, 0.064f, 0.054f), 0.04f);
    }
    // La mano: il palmo un po' piatto nel verso dell'avambraccio, le dita chiuse.
    static float sdHandV(float3 p, float3 el, float3 wr) {
        float3 ua = normalize(wr - el);
        return sdTaper(p, wr - ua * 0.010f, wr + ua * 0.075f + float3(0.0f, -0.010f, 0.0f), 0.033f, 0.028f);
    }
    #define SR0 0.026f
    #define SR1 0.022f
    static float sdFoot(float3 p, float3 ank, float pit) {
        float3 l = p - ank;
        float c = cos(pit), s = sin(pit);
        float2 xy = float2(l.x * c + l.y * s, -l.x * s + l.y * c);
        return sdBoxR(float3(xy.x - 0.048f, xy.y + 0.054f, l.z), float3(0.105f, 0.022f, 0.040f), 0.020f);
    }

    static float2 map(float3 p, thread const Pose &G, float3 look) {
        float2 d = float2(1e3f, 0.0f);
        // sotto la vita: hakama, giacca, piedi. Sopra si guarda solo quanto manca ad arrivarci: un raggio scende
        // sempre, quindi i pezzi più in alto di lui non li incontrerà più, quelli più in basso sì.
        float top = G.pel.y + 0.16f;
        if (p.y >= top) d.x = p.y - top + 0.004f;
        else {
            float lr = smin(sdTaper(p, G.hipR, G.kneeR, LR0, LR1), sdTaper(p, G.kneeR, G.hemR, LR1, LR2), 0.05f);
            float ll = smin(sdTaper(p, G.hipL, G.kneeL, LR0, LR1), sdTaper(p, G.kneeL, G.hemL, LR1, LR2), 0.05f);
            lr = max(lr, G.hemR.y - p.y); ll = max(ll, G.hemL.y - p.y);
            float3 w = p - G.pel;
            float waist = length(w * float3(1.25f, 1.6f, 0.86f)) - 0.17f;
            d = float2(smin(smin(lr, ll, 0.08f), waist, 0.06f), 1.0f);
            float kc, ph; d = uni(d, float2(coatDist(p, G, kc, ph), 11.0f));
            if (p.y < 0.26f) d = uni(d, float2(min(sdFoot(p, G.ankR, G.pitR), sdFoot(p, G.ankL, G.pitL)), 8.0f));
            else d.x = min(d.x, p.y - 0.26f + 0.004f);
        }
        // busto, con le spalle; l'obi è la fascia in vita
        if (p.y > G.pel.y - 0.17f) {
            float3 tp = p - G.pel; tp.x *= 1.32f;
            float torso = sdTaper(tp + G.pel, G.pel + float3(0.0f, 0.03f, 0.0f), G.chest + float3(0.0f, -0.03f, 0.0f), 0.168f, 0.188f) / 1.32f;
            torso = smin(torso, sdTaper(p, G.shR, G.shL, 0.074f, 0.074f), 0.080f);
            float ob = abs(p.y - G.pel.y - 0.095f);
            d = uni(d, float2(torso, ob < 0.040f ? 4.0f : 2.0f));
            if (p.y > G.chest.y - 0.05f) {
                d = uni(d, float2(min(length(p - G.head) - 0.094f, sdTaper(p, G.chest + float3(0.02f, 0.05f, 0.0f), G.head, 0.055f, 0.050f)), 5.0f));
                float kt; d = uni(d, float2(sdKasa(p, G, look, kt), 6.0f));
            }
        }
        // le braccia nelle maniche (quella destra pende fin sotto la vita)
        if (p.y > G.pel.y - 0.34f) {
            float ar = smin(upperArmWide(p, G.shR, G.elR), sleeveBag(p, G.elR, G.wrR, G.slR), 0.040f);
            float al = smin(upperArm(p, G.shL, G.elL), sleeveDist(p, G.elL, G.wrL, G.slL), 0.035f);
            d = uni(d, float2(min(ar, al), 3.0f));
            d = uni(d, float2(min(sdHandV(p, G.elR, G.wrR), sdHandV(p, G.elL, G.wrL)), 5.0f));
        } else d.x = min(d.x, G.pel.y - 0.34f - p.y + 0.004f);
        float h;
        // al fianco, nell'obi: katana e wakizashi nei foderi, con guardia e impugnatura
        float bs = length(p - mix(G.sH, G.sB, 0.5f)) - 0.66f;
        if (bs > 0.0f) d.x = min(d.x, bs + 0.004f);
        else {
            d = uni(d, float2(min(sdScab(p, G.sA, G.sB, G.sN, SR0, SR1, h), sdScab(p, G.wA, G.wB, G.sN, SR0 * 0.9f, SR1 * 0.9f, h)), 10.0f));
            float3 X = normalize(G.sA - G.sB), Xw = normalize(G.wA - G.wB);
            d = uni(d, float2(min(sdDisc(p, G.sA + X * 0.008f, X, 0.042f, 0.007f), sdDisc(p, G.wA + Xw * 0.008f, Xw, 0.036f, 0.006f)), 12.0f));
            d = uni(d, float2(min(sdTaper(p, G.sA + X * 0.014f, G.sH, SR0 * 0.85f, SR0 * 0.85f), sdTaper(p, G.wA + Xw * 0.012f, G.wH, SR0 * 0.75f, SR0 * 0.75f)), 9.0f));
        }
        return d;
    }

    // La griglia segue il corpo: il bacino sale e scende a ogni passo, e con lui busto, braccia e cappello. Con le celle
    // ferme sullo schermo il cappello salterebbe di una riga intera alla volta, a scatti, come un robot; così le lettere
    // della parte alta scorrono con lui, come quelle di un albero con la strada. Ai piedi la griglia resta ferma (il piede
    // a terra non trema), in mezzo segue a metà.
    static float2 heroDrift(thread const Pose &G, float3 fw, float3 rt, float3 upW) {
        return heroScreen(float3(0.0f, G.pel.y - G.pelRest, G.pel.z), fw, rt, upW);
    }
    static bool heroThin(float mt) { int k = int(mt + 0.5f); return k == 5 || k == 9 || k == 10 || k == 12; }
    // Solo le cose sottili (foderi, guardie, impugnature, mani), misurate a parte: vicino alla stoffa la stoffa è più
    // vicina e nasconderebbe la spada che le passa accanto.
    static float2 heroThinDist(float3 p, thread const Pose &G) {
        float h;
        float2 d = float2(min(sdScab(p, G.sA, G.sB, G.sN, SR0, SR1, h), sdScab(p, G.wA, G.wB, G.sN, SR0 * 0.9f, SR1 * 0.9f, h)), 10.0f);
        float3 X = normalize(G.sA - G.sB), Xw = normalize(G.wA - G.wB);
        d = uni(d, float2(min(sdDisc(p, G.sA + X * 0.008f, X, 0.042f, 0.007f), sdDisc(p, G.wA + Xw * 0.008f, Xw, 0.036f, 0.006f)), 12.0f));
        d = uni(d, float2(min(sdTaper(p, G.sA + X * 0.014f, G.sH, SR0 * 0.85f, SR0 * 0.85f), sdTaper(p, G.wA + Xw * 0.012f, G.wH, SR0 * 0.75f, SR0 * 0.75f)), 9.0f));
        d = uni(d, float2(min(sdHandV(p, G.elR, G.wrR), sdHandV(p, G.elL, G.wrL)), 5.0f));
        return d;
    }
    static bool heroMarch(float3 ro, float3 rd, thread const Pose &G, float3 look, float2 cs, thread float &t, thread float2 &m) {
        float3 b0 = float3(-1.02f, -0.02f, -0.62f), b1 = float3(0.78f, 2.02f, 0.62f);
        float3 inv = 1.0f / rd;
        float3 t0 = (b0 - ro) * inv, t1 = (b1 - ro) * inv;
        float3 tmn = min(t0, t1), tmx = max(t0, t1);
        float tin = max(max(tmn.x, tmn.y), tmn.z), tout = min(min(tmx.x, tmx.y), tmx.z);
        t = max(tin, 0.0f); m = float2(1.0f, 0.0f);
        if (tout <= t) return false;
        float bd = 1e3f, bt = t, bm = 0.0f;
        bool hit = false;
        for (int i = 0; i < 80; i++) {
            m = map(ro + rd * t, G, look);
            if (m.x < 0.0016f) { hit = true; break; }
            // quanto può essere sfiorata per prendere la cella: le spade un terzo di fila (la riga di = non si spezza, i
            // due foderi restano due righe), le mani poco meno di mezza colonna
            float2 th = heroThinDist(ro + rd * t, G);
            float lim = th.y < 5.5f ? 0.40f * cs.x : 0.30f * cs.y;
            if (th.x - lim < bd) { bd = th.x - lim; bt = t; bm = th.y; }
            t += m.x * 0.80f;
            if (t > tout) break;
        }
        // la cosa sottile davanti vince sulla stoffa dietro, e prende la cella anche solo sfiorata
        if (bd < 0.0f && !(hit && heroThin(m.y))) { t = bt; m = float2(0.0f, bm); return true; }
        return hit;
    }

    // Il colore e la lettera di una cella toccata: rgb il colore già per la sua luce, a la lettera più mezzo se fa luce.
    static float4 heroShade(float3 p, float3 n, float3 rd, int mat, int2 id, thread const Pose &G, float3 look, constant U &u, float3 fw, float3 rt, float3 upW) {
        float3 LW = normalize(float3(-0.50f, 0.78f, 0.42f));
        float3 Ll = float3(dot(LW, fw), LW.y, dot(LW, rt));
        float diff = max(dot(n, Ll), 0.0f);
        float fres = pow(1.0f - max(dot(n, -rd), 0.0f), 2.0f);
        float I = 0.30f + 0.72f * diff + 0.24f * fres;
        int2 ic = id + int2(4096, 4096);
        float r = h1(ic, 80);
        float2 ns = heroScreen(n, fw, rt, upW);
        float3 col = float3(0.92f, 0.95f, 1.0f); float L = I; float glyph = -1.0f; float emit = 0.0f;
        if (mat == 1) {
            // l'hakama: pieghe dritte | e i fianchi ( ) come i tronchi degli alberi
            L = I * 0.90f;
            glyph = abs(ns.x) > 0.62f ? (ns.x > 0.0f ? 15.0f : 14.0f) : (L < 0.26f ? 6.0f : (r < 0.8f ? 16.0f : 17.0f));
        } else if (mat == 11) {
            L = I * 1.02f;                                   // giacca
        } else if (mat == 3) {
            L = I * 0.98f;                                   // maniche
        } else if (mat == 4) {
            glyph = 2.0f; emit = 1.0f; L = 1.2f; col = float3(0.96f, 0.98f, 1.0f);   // l'obi: una fila di = che fa luce
        } else if (mat == 5) {
            col = float3(0.90f, 0.84f, 0.80f); L = max(I * 0.75f, 0.30f);             // mani e viso
        } else if (mat == 6) {
            // il cappello di paglia: la paglia corre dalla punta all'orlo (trattino, barre, sbarra secondo il verso), la
            // punta è ^; l'anello di fuori è chiaro (quale cella è l'orlo vero lo decide la seconda passata)
            float kt; sdKasa(p, G, look, kt);
            col = float3(0.88f, 0.93f, 1.0f); L = I * 0.95f;
            if (kt > 1.0f - 1.4f * heroCell(u).x / 0.321f) { glyph = r < 0.70f ? 21.0f : 22.0f; emit = 1.0f; L = 1.30f; col = float3(0.97f, 0.98f, 1.0f); }
            else glyph = kt < 0.14f ? 30.0f : lineGlyph(heroScreen(p - G.hat, fw, rt, upW));
        } else if (mat == 8) {
            L = I * 0.60f;                                   // piedi
        } else if (mat == 9) {
            col = float3(1.0f, 0.80f, 0.80f); L = 1.0f; glyph = (id.x & 1) == 0 ? 1.0f : 3.0f;   // impugnatura <>
        } else if (mat == 10) {
            col = float3(1.0f, 0.26f, 0.32f); L = 1.0f; glyph = 2.0f;                            // fodero =
            if (length(p - G.sB) < 0.07f || length(p - G.wB) < 0.06f) glyph = 3.0f;                // il puntale >
        } else if (mat == 12) {
            col = float3(1.0f, 0.62f, 0.62f); L = 1.0f; glyph = 21.0f;                           // guardia o
        }
        // la scala spinta verso le lettere piene: con celle così piccole le lettere leggere spegnerebbero la figura
        // il bordo della stoffa verso chi guarda prende una luce fredda: lettere più piene e più chiare, la sagoma si
        // stacca dal buio (sulla stoffa sola: orlo del cappello, obi, foderi, mani restano i loro)
        float rim = pow(1.0f - max(dot(n, -rd), 0.0f), 2.0f);
        bool cloth = mat == 1 || mat == 11 || mat == 3 || mat == 8 || (mat == 6 && glyph != 21.0f && glyph != 22.0f);
        if (cloth) { L += 0.70f * rim; col = mix(col, float3(0.50f, 0.78f, 1.0f), min(rim * 1.1f, 1.0f)); }
        float idx = glyph >= 0.0f ? glyph : heroGlyph(L * 1.45f + (h1(ic, 81) - 0.5f) * 0.05f, r);
        if (idx < 0.5f) idx = r < 0.5f ? 7.0f : 33.0f;
        float lum = mix(0.80f, 1.15f, clamp(L, 0.0f, 1.0f)) * clamp(L * 1.8f, 0.50f, 1.30f);
        if (cloth) lum *= 1.0f + 0.90f * rim;
        if (emit > 0.5f || mat == 10) lum *= 1.25f;                       // orlo, obi e foderi più accesi
        return float4(col * lum, idx + 0.5f * emit);
    }

    // rgb: colore per luce; a: la lettera, più mezzo se fa luce, più 64 se è il cappello; -1 se il raggio non tocca niente
    fragment float4 heroCellFS(VHeroCell in [[stage_in]], constant U &u [[buffer(0)]]) {
        Pose G = pose(u);
        float3 look = u.look.xyz;
        float ca = cos(u.heading), sa = sin(u.heading);
        float3 fw = float3(ca, 0.0f, sa), rt = float3(-sa, 0.0f, ca);
        float3 dW = float3(0.0f, -u.sinP, -u.cosP), upW = float3(0.0f, u.cosP, -u.sinP);
        float3 rd = float3(dot(dW, fw), dW.y, dot(dW, rt));
        float2 cs = heroCell(u);
        int2 id = heroLo(u) + int2(in.pos.xy);
        float t; float2 m;
        float3 ro = heroRo(heroFromGrid((float2(id) + 0.5f) * cs, heroDrift(G, fw, rt, upW)), fw, rt, dW, upW);
        if (!heroMarch(ro, rd, G, look, cs, t, m)) return float4(0.0f, 0.0f, 0.0f, -1.0f);
        float3 p = ro + rd * t;
        const float2 kk = float2(1.0f, -1.0f); const float eps = 0.0025f;
        float3 n = normalize(kk.xyy * map(p + kk.xyy * eps, G, look).x + kk.yyx * map(p + kk.yyx * eps, G, look).x +
                             kk.yxy * map(p + kk.yxy * eps, G, look).x + kk.xxx * map(p + kk.xxx * eps, G, look).x);
        int mat = int(m.y + 0.5f);
        float4 cell = heroShade(p, n, rd, mat, id, G, look, u, fw, rt, upW);
        cell.a += mat == 6 ? 64.0f : 0.0f;
        return cell;
    }

    fragment float4 heroFS(VHero in [[stage_in]], constant U &u [[buffer(0)]], texture2d<float> atlas [[texture(0)]], sampler tri [[sampler(0)]],
                           texture2d<float> cells [[texture(5)]]) {
        Pose G = pose(u);
        float ca = cos(u.heading), sa = sin(u.heading);
        float3 fw = float3(ca, 0.0f, sa), rt = float3(-sa, 0.0f, ca), upW = float3(0.0f, u.cosP, -u.sinP);
        float2 cs = heroCell(u);
        float2 cuv = heroToGrid(in.m, heroDrift(G, fw, rt, upW)) / cs;
        int2 id = int2(floor(cuv)); float2 fr = cuv - float2(id);
        float2 dx = dfdx(cuv) / 1.5f, dy = dfdy(cuv) / 1.5f;
        int2 n = heroN(u), q = id - heroLo(u);
        float4 cell = heroNeighbor(cells, q, n) < 0.0f ? float4(-1.0f) : cells.read(uint2(q));
        if (cell.a < 0.0f) return float4(0.0f);
        bool hat = cell.a > 63.5f;
        if (hat) cell.a -= 64.0f;

        // le quattro vicine: se una manca la cella è di bordo; il cappello che confina con altro è il suo orlo, una fila
        // di o e 0 che fa luce; sotto la tesa (il cappello nella cella sopra) c'è l'ombra del cappello
        bool edge = false, hatRim = false, hatUp = false;
        for (int k = 0; k < 4; k++) {
            int2 o = int2(k == 0 ? 1 : (k == 1 ? -1 : 0), k == 2 ? 1 : (k == 3 ? -1 : 0));
            float a2 = heroNeighbor(cells, q + o, n);
            if (a2 < 0.0f) { edge = true; hatRim = true; continue; }
            bool h2 = a2 > 63.5f;
            if (!h2) hatRim = true;
            if (k == 2 && h2) hatUp = true;
        }
        if (hat && hatRim) { cell.a = (h1(id + int2(4096), 84) < 0.70f ? 21.0f : 22.0f) + 0.5f; cell.rgb = float3(0.97f, 0.98f, 1.0f) * 1.25f; }
        else if (hat && (floor(cell.a) == 21.0f || floor(cell.a) == 22.0f)) { cell.a = 16.0f; cell.rgb *= 0.85f; }
        else if (!hat && hatUp) cell.rgb *= 0.42f;

        // la lettera, disegnata come quelle degli alberi, con più inchiostro: un bagliore della stessa lettera
        float idx = floor(cell.a), emit = (cell.a - idx) * 2.0f;
        float2 uvg = (fr - 0.5f) / float2(1.05f, 1.02f) + 0.5f; uvg.y = 1.0f - uvg.y;
        float gmax = max(length(dx), length(dy)) * 1.5f;
        if (gmax > 0.6f) { dx *= 0.6f / gmax; dy *= 0.6f / gmax; }
        float boost = mix(1.5f, 3.2f, smoothstep(0.05f, 0.22f, gmax));
        float a = atlas.sample(tri, atlasUV(idx, clamp(uvg, 0.0f, 1.0f)), gradient2d(dx / ATL, dy / ATL)).r * step(0.5f, idx);
        a = clamp(a * boost, 0.0f, 1.0f);
        float gl = atlas.sample(tri, atlasUV(idx, clamp(uvg, 0.0f, 1.0f)), gradient2d(dx * 5.0f / ATL, dy * 5.0f / ATL)).r * step(0.5f, idx);
        a = max(a, clamp(1.4f * gl, 0.0f, 0.62f));
        // solo nella miniatura vera (le Impostazioni) le lettere diventano righe piene
        float small = smoothstep(0.22f, 0.45f, gmax) * smoothstep(75.0f, 55.0f, u.k);
        float band = smoothstep(0.05f, 0.25f, fr.y) * smoothstep(0.95f, 0.75f, fr.y);
        a = mix(a, band * (0.6f + 0.4f * h1(id + int2(4096), 335)), small);
        float3 col = cell.rgb;
        // sotto le lettere un velo della stessa luce, appena: la figura si legge come una forma, le lettere sopra
        float3 bg = float3(0.012f, 0.014f, 0.018f) + col * (0.10f + 0.040f * emit);
        return edge ? float4(col * a, a) : float4(mix(bg, col, a), 1.0f);
    }
    
    """

    // MARK: - La ragazza

    /// L'altra figura che cammina nel campo (carpa, 11 dicembre 2026: «una ragazza coi capelli lunghi», «vestita nera,
    /// un po' gotica», coi codini): lo stesso passo e la stessa griglia di lettere del samurai, un altro corpo. Capelli
    /// lunghi biondo chiaro con la frangia dritta e due codini alti legati da un nastro rosa (`0` che fa luce), che
    /// restano indietro e ondeggiano; abito nero col corsetto allacciato, spalle nude, maniche di rete (`x` e `+`) fino
    /// a un polsino di pizzo, gonna corta a campana con le pieghe `/ | \` e l'orlo di pizzo `v` che fa luce; calze e
    /// stivali neri. In mano una spada rosa che fa luce, che pende e dondola col braccio.
    private static let girl = """
    // La ragazza coi capelli lunghi e la spada rosa: lo stesso motore del samurai (scheletro del passo, griglia di lettere
    // che segue il bacino, due passate), un altro corpo. Abito nero col corsetto e la gonna corta a campana, calze e
    // stivali neri (un grigio viola scuro, `DRESS`, perché sul fondo nero si legga), capelli lunghi biondo chiaro con la
    // frangia dritta e due codini legati di rosa, la spada rosa che fa luce.

    static float sdEll(float3 p, float3 r) { float k0 = length(p / r), k1 = length(p / (r * r)); return k0 * (k0 - 1.0f) / max(k1, 1e-5f); }

    // Lo scheletro, la spada e le cose che ondeggiano in un istante. x avanti, y in su, z a destra.
    struct Pose {
        float3 pel, hipR, hipL, kneeR, kneeL, ankR, ankL;
        float pitR, pitL;
        float3 chest, head;
        float3 shR, shL, elR, elL, wrR, wrL;
        float3 kG, kD, kN, kH;          // la spada: guardia, verso della lama, verso del dorso, pomolo
        float3 skirt;                   // di quanto l'orlo della gonna resta indietro e ondeggia
        float3 hair;                    // di quanto le punte dei capelli restano indietro e ondeggiano
        float3 tails;                   // le due code alte
        float3 slR, slL;                // dove pendono i polsini
        float2 tilt;                    // di quanto il capo annuisce e si piega, in ritardo
        float pelRest;
        float t, run;
    };
    static float swayAt(float t, float dsp, float run) { return 0.030f * (1.0f - 0.4f * run) * sin(2.0f * PI * (t - dsp)); }

    static Pose pose(constant U &u) {
        Pose P;
        float t = u.phase, S = u.gaitS, duty = u.gaitD;
        float run = clamp((S - 0.30f) / 0.60f, 0.0f, 1.0f);
        P.t = t; P.run = run;
        float lift = 0.032f * (1.0f + run);
        float pr, pl;
        float2 ar = ankleAt(t, S, duty, lift, pr), al = ankleAt(t + 0.5f, S, duty, lift, pl);
        float dsp = 0.5f * (duty - 0.5f);
        // i fianchi girano un po' di più e i piedi vanno quasi su una riga: il passo di una ragazza
        float yaw = 0.046f + 0.020f * run;
        float hi = ANK + 0.846f - LIST - 0.022f * smoothstep(0.55f, 1.0f, run);
        float ph; float2 a0 = stanceAnkle(0.0f, S, ph);
        float hx = a0.x - yaw;
        float b0 = 0.5f - 0.5f * cos(4.0f * PI * dsp);
        float lo = (a0.y + sqrt(max(0.7157f - hx * hx, 0.30f)) + LIST * sin(2.0f * PI * dsp) - b0 * hi) / (1.0f - b0);
        lo = clamp(lo, hi - 0.12f, hi - 0.012f);
        float bob = 0.5f - 0.5f * cos(4.0f * PI * (t - dsp));
        float sway = swayAt(t, dsp, run);
        float load = 0.5f + 0.5f * cos(4.0f * PI * (t - dsp - 0.09f));
        float dip = (0.022f + 0.006f * run) * load * load * load;
        P.pel = float3(0.0f, mix(lo, hi, bob) - dip, sway);
        P.pelRest = 0.5f * (lo + hi) - 0.010f;
        float rot = cos(2.0f * PI * t);
        float list = LIST * sin(2.0f * PI * (t - dsp));
        P.hipR = P.pel + float3(yaw * rot, list, 0.075f);
        P.hipL = P.pel + float3(-yaw * rot, -list, -0.075f);
        P.ankR = float3(ar.x, ar.y, 0.048f); P.ankL = float3(al.x, al.y, -0.048f);
        if (fract(t) >= duty) P.ankR = reach(P.hipR, P.ankR);
        if (fract(t + 0.5f) >= duty) P.ankL = reach(P.hipL, P.ankL);
        P.pitR = pr; P.pitL = pl;
        P.kneeR = ikKnee(P.hipR, P.ankR); P.kneeL = ikKnee(P.hipL, P.ankL);

        // il busto dritto, appena chino; le spalle girano poco, il capo annuisce dopo
        float lean = 0.018f + 0.030f * run + 0.014f * cos(4.0f * PI * (t - dsp - 0.07f));
        float loadC = 0.5f + 0.5f * cos(4.0f * PI * (t - dsp - 0.12f)); float dipC = (0.022f + 0.006f * run) * loadC * loadC * loadC;
        float bobC = 0.5f - 0.5f * cos(4.0f * PI * (t - dsp - 0.04f));
        P.chest = float3(P.pel.x + lean, 0.5f * (lo + hi) + 0.85f * (hi - lo) * (bobC - 0.5f) - dipC + 0.440f, P.pel.z - sway * 0.45f);
        float cr = -(0.050f + 0.012f * run) * cos(2.0f * PI * (t - 0.04f));
        float roll = 0.018f * sin(2.0f * PI * (t - dsp - 0.08f));
        P.shR = P.chest + float3(cr, 0.006f - roll, 0.160f); P.shL = P.chest + float3(-cr, 0.006f + roll, -0.160f);
        P.head = P.chest + float3(0.030f + 0.012f * cos(4.0f * PI * (t - dsp - 0.13f)), 0.170f, sway * 0.20f);
        P.tilt = float2(0.040f * (1.0f + 0.5f * run) * cos(4.0f * PI * (t - dsp - 0.17f)), 0.045f * sin(2.0f * PI * (t - dsp - 0.16f)));

        // il braccio destro dondola sciolto, al contrario della gamba destra
        float aR = 0.02f + (0.13f + 0.08f * run) * cos(2.0f * PI * (t - 0.54f));
        P.elR = P.shR + float3(sin(aR), -cos(aR), 0.0f) * 0.255f + float3(0.0f, 0.0f, 0.035f);
        float fR = aR + 0.20f + (0.10f + 0.05f * run) * (0.5f + 0.5f * cos(2.0f * PI * (t - 0.62f)));
        P.wrR = P.elR + float3(sin(fR), -cos(fR), 0.03f) * 0.235f;

        // la sinistra tiene la spada
        float pump = cos(2.0f * PI * (t - 0.04f));
        // in mano, la punta in giù e indietro: il braccio dondola poco, la lama lo segue
        float aL = 0.06f + (0.09f + 0.05f * run) * pump;
        P.elL = P.shL + float3(sin(aL) * 0.255f, -cos(aL) * 0.255f, -0.050f);
        P.wrL = P.elL + float3(sin(aL + 0.22f) * 0.235f, -cos(aL + 0.22f) * 0.235f, -0.070f);
        P.kD = normalize(float3(-0.42f - 0.9f * (aL - 0.06f), -1.0f, -0.10f));
        float3 ua = normalize(P.wrL - P.elL);
        float3 g = P.wrL + ua * 0.045f;
        P.kG = g + P.kD * 0.075f;
        P.kH = g - P.kD * 0.170f;
        P.kN = normalize(cross(P.kD, float3(0.0f, 0.0f, 1.0f)));

        // la gonna, i capelli e le code restano indietro e ondeggiano dopo i fianchi, ognuno col suo ritardo
        float lag = swayAt(t - 0.11f, dsp, run);
        P.skirt = float3(-0.025f - 0.035f * run + 0.022f * cos(4.0f * PI * (t - dsp - 0.10f)), 0.0f, 1.30f * lag - sway);
        float lagH = swayAt(t - 0.22f, dsp, run);
        P.hair = float3(-0.040f - 0.060f * run + 0.022f * cos(4.0f * PI * (t - dsp - 0.24f)), 0.018f * cos(4.0f * PI * (t - dsp - 0.27f)), 1.70f * lagH - sway);
        float lagT = swayAt(t - 0.17f, dsp, run);
        P.tails = float3(-0.030f - 0.040f * run + 0.020f * cos(4.0f * PI * (t - dsp - 0.20f)), 0.022f * cos(4.0f * PI * (t - dsp - 0.23f)), 1.50f * lagT - sway * 0.7f);
        P.slR = normalize(float3(-0.30f + 0.20f * sin(2.0f * PI * (t - 0.64f)), -1.0f, 0.05f + 0.5f * lag));
        P.slL = normalize(float3(-0.20f + 0.20f * sin(2.0f * PI * (t - 0.20f)), -1.0f, -0.05f + 0.5f * lag));
        return P;
    }

    // La gonna a campana: piena dalla vita all'orlo sopra il ginocchio, con un balzo a metà (due strati) e l'orlo a
    // smerli. Si allarga quanto serve a coprire le gambe che camminano dentro, l'orlo resta indietro di `G.skirt`.
    #define SKIRT_TOP 0.065f
    #define SKIRT_LEN 0.345f
    static float skirtDist(float3 p, thread const Pose &G, thread float &kOut, thread float &phi) {
        float yw = G.pel.y + SKIRT_TOP, yh = yw - SKIRT_LEN;
        float k = clamp((yw - p.y) / SKIRT_LEN, 0.0f, 1.0f); kOut = k;
        float3 ax = G.pel + G.skirt * (k * k);
        float2 q = (p.xz - ax.xz) * float2(1.12f, 1.0f);
        float lq = max(length(q), 1e-4f); float2 dir = q / lq;
        float3 cR = legAt(G.hipR, G.kneeR, p.y), cL = legAt(G.hipL, G.kneeL, p.y);
        float2 rR = (cR.xz - ax.xz) * float2(1.12f, 1.0f), rL = (cL.xz - ax.xz) * float2(1.12f, 1.0f);
        float need = max(dot(rR, dir), dot(rL, dir)) + 0.085f;
        phi = atan2(q.y, q.x);
        float bell = 0.110f + 0.215f * k * (1.8f - 0.8f * k) + 0.026f * smoothstep(0.48f, 0.56f, k);
        float rad = smax(bell, need, 0.05f) + 0.010f * sin(phi * 9.0f - 2.0f * PI * G.t * 2.0f) * k * k;
        float d = (lq - rad) * 0.72f;
        float hemY = yh + 0.012f * cos(phi * 14.0f) - 0.020f * (1.0f - smoothstep(0.3f, 1.2f, abs(phi)));
        return max(d, max(p.y - yw, hemY - p.y));
    }
    // Il polsino a campana: dal gomito si apre verso il polso e pende un poco verso `g`.
    static float sleeveDist(float3 p, float3 el, float3 wr, float3 g) {
        float3 ua = wr - el; float L = length(ua); ua /= L;
        float3 v = normalize(g - ua * dot(g, ua)); float3 w = cross(ua, v);
        float3 l = float3(dot(p - el, ua), dot(p - el, v), dot(p - el, w));
        float x = clamp(l.x, 0.0f, L - 0.020f), k = x / L;
        float rad = mix(0.036f, 0.040f, k) + 0.030f * smoothstep(0.55f, 1.0f, k);
        float sag = 0.022f * k * k;
        float2 q = float2(l.y - sag * 0.5f, l.z) * float2(1.0f / (1.0f + sag / rad), 1.0f);
        float d = length(q) - rad;
        return max(d * 0.85f, max(l.x - (L - 0.020f), -l.x - 0.02f));
    }
    // il braccio sopra il gomito, con la spalla nuda
    static float upperArm(float3 p, float3 sh, float3 el) {
        return smin(length(p - sh - float3(-0.005f, -0.015f, 0.0f)) - 0.050f, sdTaper(p, sh, el, 0.042f, 0.035f), 0.03f);
    }
    static float sdHandV(float3 p, float3 el, float3 wr) {
        float3 ua = normalize(wr - el);
        return sdTaper(p, wr - ua * 0.010f, wr + ua * 0.068f + float3(0.0f, -0.008f, 0.0f), 0.029f, 0.024f);
    }
    #define BLADE 0.72f
    // lo stivale: punta tonda e suola alta
    static float sdFoot(float3 p, float3 ank, float pit) {
        float3 l = p - ank;
        float c = cos(pit), s = sin(pit);
        float2 xy = float2(l.x * c + l.y * s, -l.x * s + l.y * c);
        return sdBoxR(float3(xy.x - 0.040f, xy.y + 0.050f, l.z), float3(0.094f, 0.028f, 0.034f), 0.022f);
    }

    // il capo, girato col capo: annuisce in ritardo e guarda verso il cursore quando è vicino
    static float3 headLocal(float3 p, thread const Pose &G, float3 look) {
        float3 l = p - G.head;
        l.xy = rot2(l.xy, 0.16f * look.x * look.z + G.tilt.x);
        l.zy = rot2(l.zy, 0.20f * look.y * look.z + G.tilt.y);
        return l;
    }
    // La calotta dei capelli e la frangia dritta: un guscio attorno al capo, tagliato davanti sopra gli occhi; ai lati
    // scende fin sotto le orecchie, davanti alle spalle due ciocche lunghe.
    static float hairCap(float3 l) {
        float cap = sdEll(l - float3(-0.014f, 0.014f, 0.0f), float3(0.100f, 0.106f, 0.094f));
        float3 fb = abs(l - float3(0.090f, -0.075f, 0.0f)) - float3(0.080f, 0.105f, 0.054f);
        float face = length(max(fb, 0.0f)) + min(max(fb.x, max(fb.y, fb.z)), 0.0f);
        cap = max(cap, -face);
        float3 la = float3(l.x, l.y, abs(l.z));
        float lock = sdTaper(la, float3(0.036f, -0.010f, 0.070f), float3(0.028f, -0.215f, 0.088f), 0.026f, 0.018f);
        return min(cap, lock);
    }
    // I capelli lunghi dietro: una cortina dalla nuca fin sotto la vita, che si posa sulla schiena, si apre sulle spalle,
    // resta indietro e ondeggia; le punte a ciocche.
    #define HAIR_L 0.74f
    static float hairSheet(float3 p, thread const Pose &G, thread float &kOut) {
        float3 a0 = G.head + float3(-0.050f, 0.030f, 0.0f);
        float k = clamp((a0.y - p.y) / HAIR_L, 0.0f, 1.0f); kOut = k;
        float back = smoothstep(0.0f, 0.36f, k);
        float3 c = a0 + float3(-0.040f * k - 0.140f * back, -HAIR_L * k, 0.0f) + G.hair * (k * k);
        float w = 0.082f + 0.072f * smoothstep(0.0f, 0.30f, k) - 0.022f * k;
        float th = 0.040f + 0.026f * k;
        float3 q = p - c;
        float2 e = float2(abs(q.x) - th, abs(q.z) - w);
        float slab = length(max(e, 0.0f)) + min(max(e.x, e.y), 0.0f) - 0.016f;
        float tipY = a0.y - HAIR_L + G.hair.y + 0.040f * (0.5f + 0.5f * cos(q.z * 44.0f));
        return max(slab * 0.70f, max(tipY - p.y, p.y - a0.y - 0.03f));
    }
    // le due code alte, legate ai lati in cima al capo con un nastro rosa: si alzano, girano indietro e scendono gonfie
    // fino alle spalle, restando indietro
    static float hairTails(float3 p, thread const Pose &G, thread float &tie) {
        float d = 1e4f; tie = 1e4f;
        for (int s = -1; s <= 1; s += 2) {
            float sz = float(s);
            float3 at = G.head + float3(-0.035f, 0.075f, 0.080f * sz);
            float3 p1 = at + float3(-0.085f, 0.035f, 0.075f * sz) + G.tails * 0.20f;
            float3 p2 = at + float3(-0.150f, -0.120f, 0.100f * sz) + G.tails * 0.55f;
            float3 p3 = at + float3(-0.165f, -0.360f, 0.080f * sz) + G.tails;
            float tl = min(sdTaper(p, at, p1, 0.032f, 0.050f), min(sdTaper(p, p1, p2, 0.050f, 0.046f), sdTaper(p, p2, p3, 0.046f, 0.010f)));
            d = min(d, tl);
            tie = min(tie, length(p - (at + float3(-0.006f, 0.004f, 0.010f * sz))) - 0.034f);
        }
        return d;
    }

    // materiali: 1 calze, 2 corsetto, 3 braccia, 5 pelle, 6 capelli, 7 lama, 8 stivali, 9 impugnatura, 11 gonna,
    // 12 guardia, 13 nastro dei codini
    static float2 map(float3 p, thread const Pose &G, float3 look) {
        float2 d = float2(1e3f, 0.0f);
        // sotto la vita: gambe, stivali, gonna
        float top = G.pel.y + SKIRT_TOP + 0.01f;
        if (p.y >= top) d.x = p.y - top + 0.004f;
        else {
            float3 bR = mix(G.ankR, G.kneeR, 0.78f), bL = mix(G.ankL, G.kneeL, 0.78f);
            float lr = smin(sdTaper(p, G.hipR, G.kneeR, 0.070f, 0.050f), sdTaper(p, G.kneeR, G.ankR, 0.050f, 0.038f), 0.03f);
            float ll = smin(sdTaper(p, G.hipL, G.kneeL, 0.070f, 0.050f), sdTaper(p, G.kneeL, G.ankL, 0.050f, 0.038f), 0.03f);
            d = float2(min(lr, ll), 1.0f);
            float boot = min(sdTaper(p, G.ankR, bR, 0.046f, 0.056f), sdTaper(p, G.ankL, bL, 0.046f, 0.056f));
            if (p.y < 0.30f) boot = min(boot, min(sdFoot(p, G.ankR, G.pitR), sdFoot(p, G.ankL, G.pitL)));
            d = uni(d, float2(boot, 8.0f));
            float ks, ph; d = uni(d, float2(skirtDist(p, G, ks, ph), 11.0f));
        }
        // il corsetto stretto in vita e le spalle
        if (p.y > G.pel.y - 0.02f) {
            float3 tp = p - G.pel; tp.x *= 1.35f;
            float torso = sdTaper(tp + G.pel, G.pel + float3(0.0f, 0.050f, 0.0f), G.chest + float3(0.0f, -0.040f, 0.0f), 0.100f, 0.145f) / 1.35f;
            torso = smin(torso, sdEll(p - (G.chest + float3(0.045f, -0.085f, 0.0f)), float3(0.080f, 0.070f, 0.118f)), 0.04f);
            torso = smin(torso, sdTaper(p, G.shR, G.shL, 0.050f, 0.050f), 0.060f);
            d = uni(d, float2(torso, 2.0f));
            if (p.y > G.chest.y - 0.08f) {
                float3 hl = headLocal(p, G, look);
                float neck = sdTaper(p, G.chest + float3(0.010f, 0.040f, 0.0f), G.head + float3(0.0f, -0.060f, 0.0f), 0.034f, 0.030f);
                float face = sdEll(hl - float3(0.008f, -0.012f, 0.0f), float3(0.078f, 0.092f, 0.070f));
                d = uni(d, float2(min(neck, face), 5.0f));
                float hair = hairCap(hl);
                d = uni(d, float2(hair, 6.0f));
            }
            // i codini scendono più in basso del capo: fin sotto il petto
            if (p.y > G.chest.y - 0.18f) {
                float tie; d = uni(d, float2(hairTails(p, G, tie), 6.0f));
                d = uni(d, float2(tie, 13.0f));
            }
        }
        // i capelli lunghi sulla schiena
        float hb = sdTaper(p, G.head + float3(-0.05f, 0.07f, 0.0f), G.head + float3(-0.36f, -0.82f, 0.0f), 0.30f, 0.38f);
        if (hb > 0.0f) d.x = min(d.x, hb + 0.004f);
        else { float kh; d = uni(d, float2(hairSheet(p, G, kh), 6.0f)); }
        // le braccia
        if (p.y > G.pel.y - 0.20f) {
            float ar = smin(upperArm(p, G.shR, G.elR), sleeveDist(p, G.elR, G.wrR, G.slR), 0.030f);
            float al = smin(upperArm(p, G.shL, G.elL), sleeveDist(p, G.elL, G.wrL, G.slL), 0.030f);
            d = uni(d, float2(min(ar, al), 3.0f));
            d = uni(d, float2(min(sdHandV(p, G.elR, G.wrR), sdHandV(p, G.elL, G.wrL)), 5.0f));
        } else d.x = min(d.x, G.pel.y - 0.20f - p.y + 0.004f);
        // la spada rosa
        float bs = length(p - (G.kG + G.kD * (BLADE * 0.35f))) - 0.70f;
        if (bs > 0.0f) d.x = min(d.x, bs + 0.004f);
        else {
            float h;
            d = uni(d, float2(sdScab(p, G.kG + G.kD * 0.008f, G.kG + G.kD * BLADE, G.kN, 0.026f, 0.012f, h), 7.0f));
            d = uni(d, float2(sdDisc(p, G.kG - G.kD * 0.004f, G.kD, 0.040f, 0.007f), 12.0f));
            d = uni(d, float2(sdTaper(p, G.kG - G.kD * 0.012f, G.kH, 0.021f, 0.021f), 9.0f));
        }
        return d;
    }

    static float2 heroDrift(thread const Pose &G, float3 fw, float3 rt, float3 upW) {
        return heroScreen(float3(0.0f, G.pel.y - G.pelRest, G.pel.z), fw, rt, upW);
    }
    static bool heroThin(float mt) { int k = int(mt + 0.5f); return k == 5 || k == 7 || k == 9 || k == 12; }
    // Solo le cose sottili (la spada, le mani), misurate a parte: la stoffa vicina non le nasconde.
    static float2 heroThinDist(float3 p, thread const Pose &G) {
        float h;
        float2 d = float2(sdScab(p, G.kG + G.kD * 0.008f, G.kG + G.kD * BLADE, G.kN, 0.026f, 0.012f, h), 7.0f);
        d = uni(d, float2(sdDisc(p, G.kG - G.kD * 0.004f, G.kD, 0.040f, 0.007f), 12.0f));
        d = uni(d, float2(sdTaper(p, G.kG - G.kD * 0.012f, G.kH, 0.021f, 0.021f), 9.0f));
        d = uni(d, float2(min(sdHandV(p, G.elR, G.wrR), sdHandV(p, G.elL, G.wrL)), 5.0f));
        return d;
    }
    static bool heroMarch(float3 ro, float3 rd, thread const Pose &G, float3 look, float2 cs, thread float &t, thread float2 &m) {
        float3 b0 = float3(-1.02f, -0.02f, -0.62f), b1 = float3(0.78f, 2.02f, 0.62f);
        float3 inv = 1.0f / rd;
        float3 t0 = (b0 - ro) * inv, t1 = (b1 - ro) * inv;
        float3 tmn = min(t0, t1), tmx = max(t0, t1);
        float tin = max(max(tmn.x, tmn.y), tmn.z), tout = min(min(tmx.x, tmx.y), tmx.z);
        t = max(tin, 0.0f); m = float2(1.0f, 0.0f);
        if (tout <= t) return false;
        float bd = 1e3f, bt = t, bm = 0.0f;
        bool hit = false;
        for (int i = 0; i < 96; i++) {
            m = map(ro + rd * t, G, look);
            if (m.x < 0.0016f) { hit = true; break; }
            float2 th = heroThinDist(ro + rd * t, G);
            float lim = th.y < 5.5f ? 0.40f * cs.x : 0.30f * cs.y;
            if (th.x - lim < bd) { bd = th.x - lim; bt = t; bm = th.y; }
            t += m.x * 0.80f;
            if (t > tout) break;
        }
        if (bd < 0.0f && !(hit && heroThin(m.y))) { t = bt; m = float2(0.0f, bm); return true; }
        return hit;
    }

    // Il colore e la lettera di una cella toccata.
    static float4 heroShade(float3 p, float3 n, float3 rd, int mat, int2 id, thread const Pose &G, float3 look, constant U &u, float3 fw, float3 rt, float3 upW) {
        float3 LW = normalize(float3(-0.50f, 0.78f, 0.42f));
        float3 Ll = float3(dot(LW, fw), LW.y, dot(LW, rt));
        float diff = max(dot(n, Ll), 0.0f);
        float fres = pow(1.0f - max(dot(n, -rd), 0.0f), 2.0f);
        float I = 0.30f + 0.72f * diff + 0.24f * fres;
        int2 ic = id + int2(4096, 4096);
        float r = h1(ic, 80);
        float2 ns = heroScreen(n, fw, rt, upW);
        float3 col = float3(0.92f, 0.95f, 1.0f); float L = I; float glyph = -1.0f; float emit = 0.0f;
        const float3 PINK = float3(1.0f, 0.42f, 0.74f), DRESS = float3(0.58f, 0.57f, 0.68f), SKIN = float3(0.96f, 0.88f, 0.82f);
        if (mat == 1) {
            // le calze scure: righe dritte, i fianchi tondi
            L = I * 0.52f; col = DRESS;
            glyph = abs(ns.x) > 0.62f ? (ns.x > 0.0f ? 15.0f : 14.0f) : (L < 0.26f ? 6.0f : (r < 0.8f ? 16.0f : 17.0f));
        } else if (mat == 2) {
            // il corsetto nero, allacciato davanti con x chiare; sopra lo scollo le spalle nude, con due lacci `|`
            col = DRESS; L = I * 0.62f;
            float zc = p.z - G.chest.z;
            if (p.y > G.chest.y - 0.012f) {
                if (abs(abs(zc) - 0.085f) < 0.020f) { glyph = 16.0f; col = DRESS; L = I * 0.70f; }
                else { col = SKIN; L = max(I * 0.95f, 0.45f); }
            } else if (abs(p.y - G.chest.y + 0.022f) < 0.014f) { glyph = 31.0f; emit = 1.0f; L = 1.0f; col = float3(0.94f, 0.95f, 1.0f); }   // il pizzo dello scollo
            else if (n.x > 0.55f && abs(zc) < 0.035f && p.y < G.chest.y - 0.05f) { glyph = 25.0f; col = float3(0.92f, 0.93f, 1.0f); L = 0.9f; }
        } else if (mat == 3) {
            // le braccia: nude alla spalla, poi le maniche di rete nera (x e +) fino al polsino di pizzo
            float3 sh = length(p - G.shR) < length(p - G.shL) ? G.shR : G.shL, wr = length(p - G.wrR) < length(p - G.wrL) ? G.wrR : G.wrL;
            if (length(p - sh) < 0.11f) { col = SKIN; L = max(I * 0.95f, 0.45f); }
            else if (length(p - wr) < 0.075f) { glyph = 31.0f; emit = 1.0f; L = 1.05f; col = float3(0.96f, 0.97f, 1.0f); }
            else { col = mix(SKIN, DRESS, 0.55f); L = I * 0.72f; glyph = ((id.x + id.y) & 1) == 0 ? 25.0f : 9.0f; }
        } else if (mat == 5) {
            col = SKIN; L = max(I * 0.95f, 0.45f);                                   // mani, collo e viso
            if (abs(p.y - (G.head.y - 0.085f)) < 0.016f && length(p.xz - G.head.xz) < 0.06f) { glyph = 2.0f; col = DRESS; L = 0.55f; }   // il nastro nero al collo
        } else if (mat == 6) {
            // i capelli: le lettere seguono il verso delle ciocche (dalla nuca giù, dalla cima in fuori), biondo chiaro;
            // un anello di luce sulla calotta, le punte più leggere
            col = float3(1.0f, 0.90f, 0.66f); L = I * 1.02f;
            float3 hl = headLocal(p, G, look);
            float3 flow;
            if (hl.y > -0.04f && hl.x > -0.10f) flow = normalize(hl - float3(-0.02f, 0.11f, 0.0f));
            else {
                float k = clamp((G.head.y + 0.03f - p.y) / HAIR_L, 0.0f, 1.0f);
                flow = normalize(float3(-0.10f - 0.30f * (1.0f - smoothstep(0.0f, 0.36f, k)) + 2.0f * k * G.hair.x, -1.0f, 2.0f * k * G.hair.z));
                if (k > 0.90f) { L *= 0.85f; glyph = r < 0.5f ? 32.0f : 16.0f; }
            }
            if (glyph < 0.0f) glyph = abs(ns.x) > 0.70f && r < 0.5f ? (ns.x > 0.0f ? 15.0f : 14.0f) : lineGlyph(heroScreen(flow, fw, rt, upW));
            if (abs(hl.y - 0.050f) < 0.014f && hl.x < 0.04f && length(hl) < 0.125f) { glyph = 5.0f; emit = 1.0f; L = 1.15f; col = float3(1.0f, 0.96f, 0.84f); }
        } else if (mat == 7) {
            // la lama rosa: segni lungo il verso della lama, che fanno luce
            col = PINK; emit = 1.0f; L = 1.40f; glyph = lineGlyph(heroScreen(G.kD, fw, rt, upW));
            if (glyph == 16.0f && r < 0.4f) glyph = 17.0f;
        } else if (mat == 8) {
            col = DRESS; L = I * 0.50f;                                             // stivali
            glyph = L < 0.22f ? 6.0f : (r < 0.5f ? 11.0f : 35.0f);
        } else if (mat == 9) {
            col = float3(1.0f, 0.70f, 0.86f); L = 1.0f; glyph = (id.x & 1) == 0 ? 1.0f : 3.0f;   // impugnatura <>
        } else if (mat == 11) {
            // la gonna: sopra la stoffa, a metà il balzo ~, l'orlo a smerli v che fa luce
            float ks, ph; skirtDist(p, G, ks, ph);
            col = DRESS * 1.05f; L = I * 0.70f;
            // le pieghe scendono dalla vita e si aprono verso l'orlo: il segno segue la piega vista sullo schermo
            float drad = 0.215f * (1.8f - 1.6f * ks);
            float3 gen = float3(cos(ph) / 1.12f * drad, -SKIRT_LEN, sin(ph) * drad);
            glyph = lineGlyph(heroScreen(gen, fw, rt, upW));
            if (L < 0.22f) glyph = 6.0f;
            float2 cs = heroCell(u);
            if (ks > 1.0f - 0.9f * cs.y / SKIRT_LEN) { glyph = 31.0f; emit = 1.0f; L = 1.15f; col = float3(0.96f, 0.97f, 1.0f); }
            else if (abs(ks - 0.52f) < 0.45f * cs.y / SKIRT_LEN) { glyph = 5.0f; L = max(L, 0.62f); }
        } else if (mat == 12) {
            col = float3(1.0f, 0.78f, 0.90f); L = 1.0f; glyph = 21.0f;               // guardia o
        } else if (mat == 13) {
            col = PINK; L = 1.1f; glyph = 22.0f; emit = 1.0f;                        // il nastro dei codini: 0 rosa
        }
        float idx = glyph >= 0.0f ? glyph : heroGlyph(L * 1.45f + (h1(ic, 81) - 0.5f) * 0.05f, r);
        if (idx < 0.5f) idx = r < 0.5f ? 7.0f : 33.0f;
        float lum = mix(0.80f, 1.15f, clamp(L, 0.0f, 1.0f)) * clamp(L * 1.8f, 0.50f, 1.30f);
        return float4(col * lum, idx + 0.5f * emit);
    }

    // rgb: colore per luce; a: la lettera, più mezzo se fa luce, più 64 se sono i capelli; -1 se il raggio non tocca niente
    fragment float4 heroCellFS(VHeroCell in [[stage_in]], constant U &u [[buffer(0)]]) {
        Pose G = pose(u);
        float3 look = u.look.xyz;
        float ca = cos(u.heading), sa = sin(u.heading);
        float3 fw = float3(ca, 0.0f, sa), rt = float3(-sa, 0.0f, ca);
        float3 dW = float3(0.0f, -u.sinP, -u.cosP), upW = float3(0.0f, u.cosP, -u.sinP);
        float3 rd = float3(dot(dW, fw), dW.y, dot(dW, rt));
        float2 cs = heroCell(u);
        int2 id = heroLo(u) + int2(in.pos.xy);
        float t; float2 m;
        float3 ro = heroRo(heroFromGrid((float2(id) + 0.5f) * cs, heroDrift(G, fw, rt, upW)), fw, rt, dW, upW);
        if (!heroMarch(ro, rd, G, look, cs, t, m)) return float4(0.0f, 0.0f, 0.0f, -1.0f);
        float3 p = ro + rd * t;
        const float2 kk = float2(1.0f, -1.0f); const float eps = 0.0025f;
        float3 n = normalize(kk.xyy * map(p + kk.xyy * eps, G, look).x + kk.yyx * map(p + kk.yyx * eps, G, look).x +
                             kk.yxy * map(p + kk.yxy * eps, G, look).x + kk.xxx * map(p + kk.xxx * eps, G, look).x);
        int mat = int(m.y + 0.5f);
        float4 cell = heroShade(p, n, rd, mat, id, G, look, u, fw, rt, upW);
        cell.a += mat == 6 ? 64.0f : 0.0f;
        return cell;
    }

    fragment float4 heroFS(VHero in [[stage_in]], constant U &u [[buffer(0)]], texture2d<float> atlas [[texture(0)]], sampler tri [[sampler(0)]],
                           texture2d<float> cells [[texture(5)]]) {
        Pose G = pose(u);
        float ca = cos(u.heading), sa = sin(u.heading);
        float3 fw = float3(ca, 0.0f, sa), rt = float3(-sa, 0.0f, ca), upW = float3(0.0f, u.cosP, -u.sinP);
        float2 cs = heroCell(u);
        float2 cuv = heroToGrid(in.m, heroDrift(G, fw, rt, upW)) / cs;
        int2 id = int2(floor(cuv)); float2 fr = cuv - float2(id);
        float2 dx = dfdx(cuv) / 1.5f, dy = dfdy(cuv) / 1.5f;
        int2 n = heroN(u), q = id - heroLo(u);
        float4 cell = heroNeighbor(cells, q, n) < 0.0f ? float4(-1.0f) : cells.read(uint2(q));
        if (cell.a < 0.0f) return float4(0.0f);
        bool hair = cell.a > 63.5f;
        if (hair) cell.a -= 64.0f;

        // le quattro vicine: se una manca la cella è di bordo; sotto i capelli (i capelli nella cella sopra) un'ombra
        bool edge = false, hairUp = false;
        for (int k = 0; k < 4; k++) {
            int2 o = int2(k == 0 ? 1 : (k == 1 ? -1 : 0), k == 2 ? 1 : (k == 3 ? -1 : 0));
            float a2 = heroNeighbor(cells, q + o, n);
            if (a2 < 0.0f) { edge = true; continue; }
            if (k == 2 && a2 > 63.5f) hairUp = true;
        }
        if (!hair && hairUp) cell.rgb *= 0.85f;

        float idx = floor(cell.a), emit = (cell.a - idx) * 2.0f;
        float2 uvg = (fr - 0.5f) / float2(1.05f, 1.02f) + 0.5f; uvg.y = 1.0f - uvg.y;
        float gmax = max(length(dx), length(dy)) * 1.5f;
        if (gmax > 0.6f) { dx *= 0.6f / gmax; dy *= 0.6f / gmax; }
        float boost = mix(1.5f, 3.2f, smoothstep(0.05f, 0.22f, gmax));
        float a = atlas.sample(tri, atlasUV(idx, clamp(uvg, 0.0f, 1.0f)), gradient2d(dx / ATL, dy / ATL)).r * step(0.5f, idx);
        a = clamp(a * boost, 0.0f, 1.0f);
        float gl = atlas.sample(tri, atlasUV(idx, clamp(uvg, 0.0f, 1.0f)), gradient2d(dx * 5.0f / ATL, dy * 5.0f / ATL)).r * step(0.5f, idx);
        a = max(a, clamp(1.4f * gl, 0.0f, 0.62f));
        float small = smoothstep(0.22f, 0.45f, gmax) * smoothstep(75.0f, 55.0f, u.k);
        float band = smoothstep(0.05f, 0.25f, fr.y) * smoothstep(0.95f, 0.75f, fr.y);
        a = mix(a, band * (0.6f + 0.4f * h1(id + int2(4096), 335)), small);
        float3 col = cell.rgb;
        float3 bg = float3(0.012f, 0.014f, 0.018f) + col * (0.10f + 0.040f * emit);
        return edge ? float4(col * a, a) : float4(mix(bg, col, a), 1.0f);
    }
    """

    // MARK: - Nimbo

    /// Le misure della scena di Nimbo e i moti che figura, ali ed erba hanno in comune. La scena non scorre: è una
    /// composizione ferma attorno al punto sotto la figura (`u.anchor`), e tutto quello che si muove lo fa con
    /// pulsazioni a giro chiuso.
    private static let nimboShared = """
    // La figura è disegnata a 150 punti per metro, il campo e il cursore a 104: `u.k` è la misura del campo.
    #define FIGK 1.4423077f
    // Dove stanno le cose, in metri del campo a partire dal punto sotto la figura.
    #define HORIZON 1.27731f
    #define MOON_UP 3.35293f
    #define MOON_R 3.03361f
    #define WING float3(0.92f, 0.23f, 0.34f)
    #define WINGTIP float3(1.0f, 0.52f, 0.54f)
    #define ACCENT float3(0.93f, 0.25f, 0.37f)

    // resto sempre positivo (fmod tronca verso lo zero: con gli angoli negativi sbaglia quadrante)
    static inline float gmod(float x, float y) { return x - y * floor(x / y); }
    // il respiro della figura e il battito delle ali: una formula sola, così figura, ali ed erba restano insieme
    static inline float bobAt(constant U &u) { return 0.05f * sin(u.time * loopw(0.9f)); }
    static inline float beatAt(constant U &u, float phase) { return sin(u.time * loopw(1.05f) + phase); }
    static float gustAt(int2 c, float2 f, constant U &u) {
        float2 g = f + u.windFrac; int2 gc = c + u.windCell + int2(floor(g)); g = fract(g);
        return smoothstep(0.52f, 0.86f, vnoise(gc, g, 16, 41));
    }

    """

    /// Il fondo piatto. Stelle, raggiera e campo stanno sulla griglia dello schermo e si decidono una volta per
    /// cella (`cellFS`); la luna e le ali hanno griglie loro, incollate alla loro forma, e si calcolano punto per
    /// punto (`groundFS`). La luna è un disco piatto e le ali ventagli piatti: niente aloni, niente volume.
    private static let nimboSky = """
    // il cursore sui segni; `grid` dice se è una cella della griglia (può cambiare segno) o un oggetto (luna, ali)
    static void nimboCursor(float2 px, float2 center, int2 c, bool grid, float4 fl, constant U &u,
                            thread float &idx, thread float &bright, thread float3 &col) {
        float2 push = (fl.rg - 0.5f) * 2.0f; float heat = fl.b;
        float thr = h1(c, 70);
        if (u.mode == 1) {
            if (grid && heat > 0.06f + thr * 0.5f) {
                float ax = abs(push.x), ay = abs(push.y);
                if (ax + ay > 0.05f) idx = ax > ay * 1.3f ? (push.x > 0.0f ? 3.0f : 1.0f) : (ay > ax * 1.3f ? (push.y > 0.0f ? 31.0f : 30.0f) : (push.x * push.y > 0.0f ? 13.0f : 12.0f));
                else idx = 9.0f;
            }
            bright += heat * (0.7f + 0.9f * thr);
            col = mix(col, effectTint(float3(0.92f, 0.97f, 1.0f), u), clamp(heat * 1.4f, 0.0f, 1.0f));
        } else if (u.mode == 2) {
            float goo = 0.0f;
            if (u.mouse.x > -0.5f) {
                float d = distance(center, u.mouse) / u.k;
                float fray = thr * 0.42f + sin(u.time * loopw(1.5f) + h1(c, 71) * 6.28f) * 0.07f;
                goo = (1.0f - smoothstep(0.14f, 0.95f, d + fray)) * u.mouseOn;
            }
            goo = max(goo, heat * 0.75f * step(thr, heat * 1.6f));
            if (goo > 0.0f) {
                float turn = floor(u.time / 0.11f + h1(c, 72) * 3.0f);
                if (h1(c + int2(int(turn) * 7, int(turn) * 3), 73) < goo * 1.3f) idx = 1.0f + floor(h1(c + int2(int(turn), 0), 74) * 24.0f);
                col = mix(col, mix(effectTint(float3(1.0f, 0.62f, 0.30f), u), effectTint(float3(1.0f, 0.86f, 0.70f), u), goo), min(goo * 1.5f, 1.0f));
                bright = mix(bright, 1.0f, min(goo * 1.4f, 1.0f));
            }
        } else if (u.mode == 3) {
            float L = 0.0f;
            if (u.mouse.x > -0.5f) { float2 d = (px - u.mouse) / u.k; L = exp(-dot(d, d) / 1.1f) * u.mouseOn; }
            L = max(L, heat * 0.5f);
            if (grid && L > 0.12f + thr * 0.7f) {
                float k = (L - 0.12f) * 1.5f + thr * 0.35f;
                idx = k < 0.3f ? 9.0f : (k < 0.55f ? 10.0f : (k < 0.8f ? 11.0f : 24.0f));
                bright = max(bright, 0.22f);
            }
            bright *= 1.0f + 1.7f * L;
            col = mix(col, effectTint(float3(1.0f, 0.70f, 0.40f), u), min(L * 1.6f, 1.0f));
        }
    }

    struct CellOut { float4 ink [[color(0)]]; float4 zone [[color(1)]]; };

    // una cella per pixel: rgb = colore per luce, a = quale segno; poi quanto campo c'è, per il fondo
    fragment CellOut cellFS(VFull in [[stage_in]], constant U &u [[buffer(0)]], texture2d<float> fieldT [[texture(1)]], sampler lin [[sampler(1)]]) {
        int2 lc = int2(in.pos.xy);
        int2 c = lc + int2(4096);
        float2 cc = (float2(lc) + 0.5f) * u.cell;
        float K = u.k * FIGK;
        float idx = 0.0f, bright = 0.0f; float3 col = float3(0.66f, 0.70f, 0.78f);

        // cielo: poche stelle, qualcuna cremisi
        float st = h1(c, 1);
        if (st < 0.038f) {
            idx = st < 0.004f ? 10.0f : (st < 0.011f ? 9.0f : (st < 0.022f ? 6.0f : 7.0f));
            float tw = h1(c, 2);
            bright = 0.18f + 0.62f * pow(0.5f + 0.5f * sin(u.time * loopw(0.4f + tw * 2.6f) + tw * 80.0f), 5.0f);
            col = h1(c, 3) < 0.09f ? ACCENT : float3(0.62f, 0.72f, 0.90f);
        }

        // la raggiera attorno alla luna: linee sottili di segni dritti, un'onda di luce che corre in fuori
        {
            float2 v = cc - (u.anchor - float2(0.0f, MOON_UP * u.k)); float r = length(v) / K;
            float ray0 = MOON_R * u.k / K + 0.16f;
            const float N = 48.0f;
            float sa = atan2(v.y, v.x) / (2.0f * PI) * N; float k = floor(sa + 0.5f);
            int2 rc = int2(int(k) + 256, 5);
            float len = ray0 + mix(0.45f, 3.3f, pow(h1(rc, 91), 1.7f));
            float a = gmod(k / N * 2.0f * PI, PI);
            float off = abs(sa - k) / N * 2.0f * PI * r * K;
            float halfw = 0.49f * mix(u.cell.y, u.cell.x, sin(a) * sin(a));
            if (h1(rc, 90) < 0.56f && abs(cos(a)) < 0.93f && r > ray0 && r < len && off < halfw) {
                idx = (a < PI * 0.125f || a > PI * 0.875f) ? 8.0f : (a < PI * 0.375f ? 13.0f : (a < PI * 0.625f ? 16.0f : 12.0f));
                float pulse = pow(0.5f + 0.5f * sin(r * 2.4f - u.time * loopw(0.8f) + h1(rc, 92) * 6.28f), 3.0f);
                bright = (0.26f + 0.62f * pulse) * smoothstep(len, len - 1.1f, r) * smoothstep(ray0, ray0 + 0.22f, r) * (0.75f + 0.5f * exp(-(r - ray0) / 0.8f));
                col = mix(float3(0.95f, 0.90f, 0.62f), float3(0.92f, 0.96f, 1.0f), 0.35f + 0.4f * pulse);
            }
        }

        // il campo in basso: le stesse file del samurai, che in cima si diradano
        float depth = (cc.y - (u.anchor.y + HORIZON * u.k)) / u.cell.y;
        float gb = 0.0f;
        if (depth > -2.0f) {
            gb = smoothstep(-1.0f, 5.0f, depth + (h1(c, 12) - 0.5f) * 2.0f);
            if (h1(c, 13) < gb * 1.1f) {
                float r = h1(c, 14), m = vnoise(c, float2(0.5f), 5, 15), t = r + (m - 0.5f) * 0.5f;
                idx = r < 0.07f ? 0.0f : (t < 0.40f ? 1.0f : (t < 0.72f ? 2.0f : (t < 0.88f ? 4.0f : (t < 0.95f ? 3.0f : 5.0f))));
                bright = (0.26f + 0.28f * vnoise(c, float2(0.5f), 11, 16) + 0.10f * h1(c, 17)) * mix(0.5f, 1.0f, gb);
                col = float3(0.66f, 0.70f, 0.78f);
                float gust = gustAt(c, float2(0.5f), u);
                if (gust > 0.5f && idx == 2.0f && h1(c, 18) < gust * 0.6f) idx = 5.0f;
                if (h1(c, 19) < 0.022f * gb) { idx = h1(c, 20) < 0.6f ? 21.0f : 22.0f; col = ACCENT; bright = 0.8f; }
            }
        }
        nimboCursor(cc, cc, c, true, fieldAt(cc, u, fieldT, lin), u, idx, bright, col);
        CellOut o;
        o.ink = float4(col * bright, idx);
        o.zone = float4(gb, 0.0f, 0.0f, 1.0f);
        return o;
    }

    // quanto è lunga l'ala lungo l'apertura: 0 il bordo d'attacco, 1 verso il corpo
    static float wprof(float s) { return mix(0.80f, 1.0f, smoothstep(0.0f, 0.20f, s)) * mix(1.0f, 0.38f, pow(smoothstep(0.20f, 1.0f, s), 0.85f)); }

    // Il soffio (cursore senza luce): di quanto il cursore sposta un segno, in pixel; lo allontana e lo trascina un poco.
    static float2 breezeAt(float2 px, constant U &u, texture2d<float> fieldT, sampler lin) {
        float2 push = (fieldAt(px, u, fieldT, lin).rg - 0.5f) * 2.0f;
        float2 D = push * 0.55f * u.cell.x;
        if (u.mouse.x > -0.5f) {
            float2 r = (px - u.mouse) / u.k;
            float d = length(r);
            float w = exp(-d * d / 0.30f) * u.mouseOn * smoothstep(0.02f, 0.30f, d);
            D += r / max(d, 1e-4f) * w * 0.80f * u.cell.x;
        }
        return D;
    }

    fragment float4 groundFS(VFull in [[stage_in]], constant U &u [[buffer(0)]], texture2d<float> atlas [[texture(0)]],
                             texture2d<float> fieldT [[texture(1)]], texture2d<float> cellInk [[texture(2)]],
                             texture2d<float> cellZone [[texture(3)]], sampler tri [[sampler(0)]], sampler lin [[sampler(1)]]) {
        float2 px = in.pos.xy;
        float2 g = px / u.cell;
        int2 lc = int2(floor(g)); float2 f = g - float2(lc);
        if (u.mode == 4) {
            float2 D = breezeAt(px, u, fieldT, lin);
            lc = int2(floor((px - D) / u.cell));
            float2 Dc = breezeAt((float2(lc) + 0.5f) * u.cell, u, fieldT, lin);
            g = (px - Dc) / u.cell; f = g - float2(lc);
        }
        float K = u.k * FIGK;
        float4 cell = cellInk.read(uint2(lc));
        float3 ink = cell.rgb; float idx = cell.a;
        float2 cellPx = u.cell, fr = f; float box = u.glyph;
        float3 sky = float3(0.013f, 0.017f, 0.021f);
        float gb = cellZone.sample(lin, g / float2(cellZone.get_width(), cellZone.get_height())).r;
        float3 bg = sky + float3(0.0f, 0.005f, 0.004f) * gb;
        float cover = 1.0f; float3 extra = float3(0.0f);
        bool object = false; float bright = 0.0f; float3 col = float3(0.0f);

        float2 mv = px - (u.anchor - float2(0.0f, MOON_UP * u.k)); float md = length(mv) - MOON_R * u.k;
        // le ali stanno tutte in questo riquadro attorno alla figura (il perno più il raggio di ognuna): fuori non
        // si fa nessun conto
        float2 wd = (px - u.anchor) / K;
        bool wings = abs(wd.x) < 3.45f && wd.y > -4.25f && wd.y < 1.2f;
        float4 fl = float4(0.5f, 0.5f, 0.0f, 1.0f);
        if (md < 0.0f || wings) fl = fieldAt(px, u, fieldT, lin);

        // le ali: tre coppie di ventagli, i segni corrono lungo le penne. Le ultime stanno davanti: si guarda
        // dalla più vicina e ci si ferma alla prima che copre il punto
        bool feather = false;
        if (wings) {
            // perno in metri dalla figura (x verso fuori, y in su); bordo d'attacco, apertura, curvatura, luce; raggio, fase, ampiezza
            const float2 WP[3] = { float2(0.10f, 1.26f), float2(0.15f, 1.40f), float2(0.12f, 1.50f) };
            const float4 WB[3] = { float4(-0.418879f, 1.151917f, 0.20f, 0.62f), float4(0.523599f, 1.396263f, 0.34f, 0.82f), float4(1.466077f, 1.605703f, 0.42f, 1.0f) };
            const float3 WC[3] = { float3(2.25f, 1.6f, 0.6f), float3(3.05f, 0.8f, 1.0f), float3(2.45f, 0.0f, 0.8f) };
            const float3 FR = float3(1.0f, 0.61f, 0.33f), NF = float3(12.0f, 17.0f, 25.0f), TIP = float3(0.21f, 0.14f, 0.11f);
            // Lo spicchio in cui ogni ala può trovarsi, contando battito, curvatura e spinta del cursore: direzione
            // del centro e coseno della mezza apertura. Si ricava dai numeri qui sopra; serve a scartare un punto
            // con due prodotti invece di calcolarne l'angolo per tutte e sei le ali.
            const float3 WS[3] = { float3(0.412439f, -0.910985f, 0.453925f), float3(0.896020f, -0.444013f, 0.173401f), float3(0.943553f, 0.331221f, 0.049454f) };
            float2 push = (fl.rg - 0.5f) * 2.0f;
            float bob = bobAt(u);
            // in miniatura rachide e orlo si assottigliano con le celle, se no la penna diventa una macchia
            float lw = clamp(u.cell.y / 34.0f, 0.4f, 1.5f);
            for (int w = 5; w >= 0; w--) {
                int n3 = w / 2; float side = (w & 1) == 0 ? 1.0f : -1.0f;
                float4 B = WB[n3]; float amp = WC[n3].z;
                float R = WC[n3].x * K;
                float2 d = (px - (u.anchor + float2(side * WP[n3].x, -(WP[n3].y + bob)) * K)) / R; d.x *= side;
                float r = length(d);
                if (r > 1.05f || r < 0.015f) continue;
                if (d.x * WS[n3].x - d.y * WS[n3].y < r * WS[n3].z) continue;
                float th = atan2(-d.y, d.x);
                float beat = beatAt(u, WC[n3].y - r * 1.7f);                 // l'onda del battito corre verso le punte
                float t = gmod(B.x + amp * 0.10f * beat - th + PI, 2.0f * PI) - PI;   // dal bordo d'attacco, in senso orario
                float ruffle = (u.mode == 1 || u.mode == 3 || u.mode == 4) ? dot(push, float2(side * sin(th), cos(th))) * 0.20f : 0.0f;
                float tw = t - B.z * r * r * (1.0f + 0.30f * amp * beat) - ruffle;
                float span = B.y * (1.0f + 0.06f * amp * beat);
                float s = tw / span;
                if (s < 0.0f || s > 1.0f) continue;
                int L = -1; float q = 0.0f, edge = 0.0f, base = 0.0f, kf = 0.0f;
                for (int l = 2; l >= 0; l--) {
                    float n = NF[l]; float k = floor(s * n); float qq = fract(s * n) * 2.0f - 1.0f;
                    float sc = (k + 0.5f) / n;
                    float e = FR[l] * wprof(sc) * (1.0f - TIP[l] * pow(abs(qq), 2.2f)) * (0.955f + 0.09f * h1(int2(int(k) + 64 * w, l), 110));
                    if (r < e) { L = l; q = qq; edge = e; kf = k; base = l == 2 ? 0.04f : FR[l + 1] * wprof(sc) * 0.84f; break; }
                }
                if (L < 0) continue;
                float v = clamp((r - base) / max(edge - base, 1e-3f), 0.0f, 1.0f);
                float ch = u.cell.y * 0.60f, cw = u.cell.x * 0.68f;
                float rpx = r * R; float j = floor(rpx / ch); float rj = (j + 0.5f) * ch;
                float arc = tw * rj; float i = floor(arc / cw);
                int2 wc = int2(int(i) + 512, int(j) + 97 * w);
                // dov'è il centro della cella dentro la sua penna
                float sC = ((i + 0.5f) * cw / rj) / span; float qc = fract(sC * NF[L]) * 2.0f - 1.0f;
                float hr = h1(wc, 120);
                float gi;
                if (L == 0) gi = abs(qc) < 0.17f ? 16.0f : (abs(qc) > 0.84f ? (qc < 0.0f ? 14.0f : 15.0f) : (qc < 0.0f ? 13.0f : 12.0f));
                else if (L == 1) gi = abs(qc) < 0.22f ? 17.0f : (hr < 0.28f ? 32.0f : (qc < 0.0f ? 13.0f : 12.0f));
                else gi = hr < 0.34f ? 39.0f : (hr < 0.62f ? 32.0f : (hr < 0.86f ? 17.0f : 33.0f));
                if (L == 0 && v > 0.93f) gi = 30.0f;
                float shade = L == 2 ? mix(0.62f, 1.0f, v) : mix(0.26f, 1.0f, pow(v, 1.15f));
                shade *= 1.0f - 0.58f * smoothstep(0.70f, 1.0f, abs(q));
                shade *= 0.84f + 0.16f * h1(int2(int(kf) + 64 * w, L), 111);
                if (h1(wc, 121) > 0.74f + 1.0f * shade) gi = 0.0f;
                idx = gi; bright = shade * B.w * (0.86f + 0.14f * hr) * (1.45f + 0.35f * v);
                col = mix(WING, WINGTIP, L == 0 ? v * v : 0.12f * float(2 - L));
                cellPx = float2(cw, ch); fr = float2(fract(arc / cw), 1.0f - fract(rpx / ch)); box = ch * 1.36f;
                bg = float3(0.011f, 0.013f, 0.017f) + WING * 0.034f * B.w;
                object = true; cover = 1.0f;
                // la penna tirata a filo: la rachide al centro e l'orlo della punta, come i fili dell'erba
                float fw = span / NF[L] * rpx * 0.5f;
                float rach = (1.0f - smoothstep(0.5f * lw, 1.5f * lw, abs(q) * fw)) * smoothstep(0.04f, 0.16f, v) * (L == 2 ? 0.0f : 1.0f);
                float rim = 1.0f - smoothstep(0.3f * lw, 1.9f * lw, (edge - r) * R);
                extra = (WING * rach * (0.30f + 0.45f * v) + mix(WING, WINGTIP, 0.55f) * rim * (L == 0 ? 0.85f : 0.50f)) * B.w;
                feather = true;
                break;
            }
        }


        // la luna: un disco piatto di segni fitti, mari e crateri (dove un'ala la copre non si calcola)
        if (!feather && md < 0.0f) {
            object = true;
            cellPx = u.cell * float2(0.84f, 0.62f);
            float2 sg = mv / cellPx; int2 sc = int2(floor(sg)) + int2(2048); fr = fract(sg);
            float2 rp = float2(sg.x * 0.80f - sg.y * 0.60f, sg.x * 0.60f + sg.y * 0.80f) * float2(1.0f, cellPx.y / cellPx.x) + float2(2185.0f, 2107.0f);
            int2 rc = int2(floor(rp)); float2 rf = fract(rp);
            float n = vnoise(rc, rf, 23, 301) * 0.52f + vnoise(rc + int2(57, 31), rf, 10, 302) * 0.31f + vnoise(rc + int2(13, 91), rf, 4, 303) * 0.17f;
            float tone = 0.12f + 0.80f * smoothstep(0.43f, 0.53f, n);
            int2 L = sc / 20; float2 lp = (float2(sc - L * 20) + 0.5f) / 20.0f;
            if (h1(L, 304) < 0.62f) {
                float2 ctr = float2(0.32f) + 0.36f * float2(h1(L, 305), h1(L, 306)); float rad = 0.10f + 0.17f * h1(L, 307);
                float2 dd = (lp - ctr) * float2(1.0f, cellPx.y / cellPx.x); float d = length(dd) / rad;
                tone += d < 0.78f ? -0.24f : (d < 1.06f ? 0.30f : 0.0f);
            }
            tone = clamp(tone + (h1(sc, 310) - 0.5f) * 0.10f, 0.0f, 1.0f);
            idx = tone > 0.86f ? 23.0f : (tone > 0.72f ? 11.0f : (tone > 0.58f ? 24.0f : (tone > 0.45f ? 22.0f : (tone > 0.33f ? 21.0f : (tone > 0.22f ? 10.0f : 6.0f)))));
            // I segni di sistema sono più sottili di quelli della tavola: qui stanno un po' più grandi e più accesi,
            // così il disco ha lo stesso peso.
            bright = mix(0.33f, 1.30f, tone) * (0.9f + 0.1f * h1(sc, 311));
            col = float3(0.82f, 0.82f, 0.95f);
            box = u.glyph * 0.90f;
            bg = float3(0.021f, 0.023f, 0.031f);
            cover = smoothstep(0.0f, -1.5f, md);
        }

        if (object) {
            float2 cc = (float2(lc) + 0.5f) * u.cell;
            nimboCursor(px, cc, lc + int2(4096), false, fl, u, idx, bright, col);
            ink = col * bright;
        }
        float2 uvg = (fr - 0.5f) * cellPx / box + 0.5f;
        float inside = step(0.0f, uvg.x) * step(uvg.x, 1.0f) * step(0.0f, uvg.y) * step(uvg.y, 1.0f);
        float gd = 1.0f / (box * ATL);
        float a = atlas.sample(tri, atlasUV(idx, clamp(uvg, 0.0f, 1.0f)), gradient2d(float2(gd, 0.0f), float2(0.0f, gd))).r * inside * step(0.5f, idx);
        return float4(mix(sky, bg + ink * a, cover) + extra, 1.0f);
    }

    """

    /// L'erba del campo: gli stessi fili del samurai, solo sotto l'orizzonte. Il battito delle ali la schiaccia
    /// sotto la figura e la apre ai lati.
    private static let nimboGrass = """
    vertex VGrass grassVS(uint vid [[vertex_id]], uint iid [[instance_id]], constant U &u [[buffer(0)]], constant D &dr [[buffer(1)]],
                          texture2d<float> fieldT [[texture(1)]], sampler lin [[sampler(1)]]) {
        int b = int(iid) % dr.perCell; int ci = int(iid) / dr.perCell;
        int2 lc = int2(ci % dr.cols - dr.margin, dr.rowStart + ci / dr.cols);
        int2 c = lc + int2(4096);
        int s = 100 + b * 10;
        float2 jit = float2(h1(c, s), h1(c, s + 1));
        float2 root = (float2(lc) + jit) * u.cell;
        float depth = (root.y - (u.anchor.y + HORIZON * u.k)) / u.cell.y;
        float tall = smoothstep(0.58f, 0.68f, vnoise(c, jit, 30, 11) * 0.75f + vnoise(c, jit, 9, 12) * 0.25f);
        float red = smoothstep(0.78f, 0.86f, vnoise(c, jit, 13, 31));
        float gust = gustAt(c, jit, u);
        float dens = mix(0.40f, 0.84f, tall) * smoothstep(-0.5f, 4.0f, depth);
        float alive = step(h1(c, s + 2), dens);

        float h2 = h1(c, s + 3), h3 = h1(c, s + 4), h4 = h1(c, s + 5);
        float len = u.k * mix(0.22f, 0.48f, h2) * (1.0f + 0.55f * tall) * mix(0.55f, 1.0f, smoothstep(0.0f, 5.0f, depth));
        float lean = mix(-0.50f, 0.22f, h3 * h3) - 0.42f * gust * (0.6f + 0.4f * h4) + 0.05f * sin(u.time * loopw(2.1f) + h4 * 6.28f);
        float4 fl = fieldAt(root + float2(0.0f, -len * 0.5f), u, fieldT, lin);
        float2 push = (fl.rg - 0.5f) * 2.0f;
        float pl = length(push);
        if (u.mode == 1 || u.mode == 3 || u.mode == 4) { lean += push.x * 1.25f; len *= 1.0f + push.y * -0.28f - pl * 0.12f; }
        // il battito delle ali schiaccia l'erba sotto la figura e la apre ai lati
        float hx = (root.x - u.anchor.x) / (u.k * FIGK);
        float under = exp(-hx * hx / 1.6f);
        float beat = beatAt(u, -1.2f);
        lean += hx / (0.5f + abs(hx)) * under * (0.40f + 0.24f * beat); len *= 1.0f - under * (0.20f + 0.10f * beat);
        lean = clamp(lean, -1.35f, 1.35f);
        float2 dir = float2(sin(lean), -cos(lean));
        float2 tip = root + dir * len;
        float2 nrm = float2(-dir.y, dir.x);

        float3 teal = float3(0.17f, 0.56f, 0.52f), olive = float3(0.50f, 0.57f, 0.33f), deep = float3(0.10f, 0.34f, 0.36f);
        float pick = h1(c, s + 6);
        float3 col = mix(pick < 0.82f ? teal : (pick < 0.93f ? olive : deep), pick < 0.86f ? olive : teal, tall);
        float flower = step(1.0f - 0.40f * red, h1(c, s + 7));
        float bri = mix(0.42f, 1.0f, h1(c, s + 8)) * mix(0.6f, 1.0f, smoothstep(0.0f, 4.0f, depth));
        float heat = fl.b;
        if (u.mode == 1) { bri += heat * 0.9f; col = mix(col, effectTint(float3(0.80f, 0.97f, 0.95f), u), min(heat, 1.0f) * 0.5f); }
        if (u.mode == 2) { col = mix(col, effectTint(float3(1.0f, 0.66f, 0.34f), u), min(heat * 1.2f, 1.0f)); bri += heat * 0.5f; }
        if (u.mode == 3) {
            float L = heat * 0.5f;
            if (u.mouse.x > -0.5f) { float2 d = (tip - u.mouse) / u.k; L = max(L, exp(-dot(d, d) / 1.1f) * u.mouseOn); }
            bri *= 1.0f + 1.2f * L; col = mix(col, effectTint(float3(1.0f, 0.74f, 0.42f), u), min(L * 1.3f, 1.0f));
        }

        float2 pos; float kind = 0.0f; float2 loc; float2 hf = float2(0.0f);
        float w = max(0.0105f * u.k, 1.0f) * 0.5f + 0.75f;       // mezzo spessore più il bordo morbido
        float hasBud = step(0.42f, h1(c, s + 9)) + flower;
        if (vid < 6) {
            float2 corner = corner6(vid); corner.y = corner.y * 0.5f + 0.5f;
            pos = mix(root, tip, corner.y) + nrm * corner.x * w;
            loc = float2(corner.x * w, corner.y);
            hf = float2(w - 0.75f, 0.0f);
            col *= 0.82f;
        } else {
            float2 corner = corner6(vid - 6);
            hf = float2(0.011f, 0.019f) * u.k * (1.0f + 0.45f * tall + 0.55f * flower) * mix(0.8f, 1.15f, h4);
            hf = max(hf, float2(0.9f, 1.3f));
            pos = tip + nrm * corner.x * (hf.x + 1.0f) + dir * corner.y * (hf.y + 1.0f);
            loc = corner * (hf + 1.0f);
            kind = 1.0f;
            if (flower > 0.5f) { col = ACCENT; bri = max(bri, 0.75f) * 1.1f; }
            else col *= 1.18f;
            alive *= step(0.5f, hasBud);
        }
        VGrass o;
        o.loc = loc; o.kind = kind; o.hf = hf;
        o.col = float4(col * bri, clamp(0.0105f * u.k, 0.25f, 1.0f));
        o.pos = alive > 0.5f ? float4(toClip(pos, u), 0.0f, 1.0f) : float4(2.0f, 2.0f, 2.0f, 1.0f);
        return o;
    }

    """

    /// Lucciole sul campo (quadratini con un alone corto, come nel samurai) e piume che scendono dalle ali
    /// (rettangolini pieni, senza alone).
    private static let nimboDots = """
    struct VDot { float4 pos [[position]]; float2 loc; float4 col; float soft; };

    vertex VDot dotsVS(uint vid [[vertex_id]], uint iid [[instance_id]], constant U &u [[buffer(0)]], constant D &dr [[buffer(1)]],
                       texture2d<float> fieldT [[texture(1)]], sampler lin [[sampler(1)]]) {
        float2 corner = corner6(vid);
        float2 pos; float size; float3 col; float a; float soft = 1.0f;
        float K = u.k * FIGK; float horizon = u.anchor.y + HORIZON * u.k;
        if (dr.kind == 0) {
            int2 big = int2(12, 7);
            int2 lc = int2(int(iid) % dr.cols - 1, int(iid) / dr.cols - 1);
            int2 c = lc + int2(512);
            float r1 = h1(c, 201), r2 = h1(c, 202), r3 = h1(c, 203), r4 = h1(c, 204);
            float2 base = (float2(lc) + float2(r1, r2)) * float2(big) * u.cell;
            float w = 0.25f + r3 * 0.3f, ph = r4 * 40.0f;
            pos = base + float2(sin(u.time * loopw(w * 1.3f) + ph * 1.3f) + sin(u.time * loopw(w * 0.7f) + ph * 0.7f + 2.0f),
                                cos(u.time * loopw(w * 1.1f) + ph * 1.1f) + sin(u.time * loopw(w * 0.5f) + ph * 0.5f + 1.0f) - 2.0f) * 0.16f * u.k;
            a = step(r3, 0.62f) * pow(0.5f + 0.5f * sin(u.time * loopw(0.6f + r4) + r1 * 30.0f), 3.0f);
            // solo sul campo: in cielo ci sono le stelle
            a *= smoothstep(horizon - 1.6f * u.k, horizon - 0.2f * u.k, pos.y);
            size = (0.012f + 0.010f * r2) * u.k; col = mix(float3(0.95f, 0.92f, 0.55f), float3(0.75f, 0.95f, 0.85f), r4);
            if (u.mode != 0 && u.mode != 4 && u.mouse.x > -0.5f) {
                float2 d = (pos - u.mouse) / u.k; float n = exp(-dot(d, d) / 1.5f) * u.mouseOn;
                a = max(a, n * 0.9f * step(0.001f, a + step(horizon - 1.6f * u.k, pos.y))); size *= 1.0f + 0.6f * n;
            }
            // col soffio le lucciole non si accendono: si scostano dal cursore
            if (u.mode == 4 && u.mouse.x > -0.5f) {
                float2 d = (pos - u.mouse) / u.k; float n = exp(-dot(d, d) / 0.8f) * u.mouseOn;
                pos += d / max(length(d), 1e-3f) * n * 0.45f * u.k;
            }
        } else {
            float i = float(iid);
            float rate = loopr(0.052f + 0.030f * fract(i * 0.37f));
            float x = u.time * rate + i * 0.173f;
            float life = fract(x);
            // Il numero del giro conta modulo i giri di un periodo: quando il tempo riparte la piuma resta la stessa.
            float turn = gmod(floor(x), rate * 4096.0f);
            float r1 = fract(sin(i * 12.9898f) * 43758.5453f + turn * 0.618f), r2 = fract(sin(i * 78.233f) * 12543.123f + turn * 0.381f);
            float2 start = float2((r1 - 0.5f) * 2.0f * 3.2f, 1.0f + r2 * 1.5f);
            float fall = 3.2f + 1.2f * r2;
            float2 m = start + float2(0.55f * life + 0.16f * sin(life * 9.0f + i * 1.7f), -fall * life);
            pos = u.anchor + float2(m.x, -m.y) * K;
            a = smoothstep(0.0f, 0.10f, life) * smoothstep(1.0f, 0.72f, life) * 0.9f;
            // una piuma gira su se stessa mentre scende: ogni tanto mostra il taglio
            a *= 0.45f + 0.55f * abs(sin(life * 14.0f + i));
            size = (0.008f + 0.007f * r1) * K;
            col = mix(WING, WINGTIP, r2);
            if (u.mode == 1 || u.mode == 4) { float4 fl = fieldAt(pos, u, fieldT, lin); pos += (fl.rg - 0.5f) * 2.0f * 0.22f * u.k; }
            soft = 0.0f;
        }
        size = max(size, 1.0f);
        VDot o;
        o.loc = corner; o.soft = soft;
        o.col = float4(col, a);
        o.pos = a > 0.004f ? float4(toClip(pos + corner * size * 3.0f, u), 0.0f, 1.0f) : float4(2.0f, 2.0f, 2.0f, 1.0f);
        return o;
    }

    fragment float4 dotsFS(VDot in [[stage_in]]) {
        float2 q = abs(in.loc) * 3.0f;
        float core = 1.0f - smoothstep(0.8f, 1.15f, max(q.x, q.y * mix(0.55f, 1.0f, in.soft)));
        float halo = exp(-dot(in.loc, in.loc) * 5.5f) * 0.35f * in.soft;
        return float4(in.col.rgb * (core + halo) * in.col.a, 0.0f);
    }

    """

    /// La figura: un cappuccio da mietitore (grande, chino in avanti, con una punta lunga e molle che ricade di
    /// lato; è un pezzo solo con la mantellina e davanti si apre in un buco tondo tutto buio), in contrapposto
    /// (fianchi da una parte, petto dall'altra). La veste è una campana tirata di lato dal vento, che la fa
    /// ondeggiare dall'alto in basso; finisce in un orlo a brandelli larghi ed è vuota, buia dentro; maniche con
    /// un lembo lungo; la katana rossa davanti al petto, punta in
    /// giù, scritta in piedi come un disegno ASCII (| rossi, punta v, guardia =, impugnatura # x, pomolo o);
    /// l'aureola a filo sopra il capo. Forme a distanza attraversate da un raggio, i segni incollati al tessuto in
    /// file e scelti dalla luce. La stoffa è d'ombra: grafite sotto le lettere e segni lilla spenti che si
    /// accendono sul contorno, mai una figura bianca.
    private static let nimboHero = """
    struct VHero { float4 pos [[position]]; float2 m; };

    vertex VHero heroVS(uint vid [[vertex_id]], constant U &u [[buffer(0)]]) {
        float2 c = corner6(vid) * 0.5f + 0.5f;
        VHero o;
        o.m = mix(float2(-0.70f, -0.75f), float2(0.95f, 2.28f), c);
        o.pos = float4(toClip(u.anchor + float2(o.m.x, -o.m.y) * u.k * FIGK, u), 0.0f, 1.0f);
        return o;
    }

    static float sdTaper(float3 p, float3 a, float3 b, float ra, float rb) {
        float3 pa = p - a, ba = b - a; float h = clamp(dot(pa, ba) / dot(ba, ba), 0.0f, 1.0f);
        return length(pa - ba * h) - mix(ra, rb, h);
    }
    // lo stesso, e dice anche a che punto del tratto si è (0 in a, 1 in b)
    static float sdTaperH(float3 p, float3 a, float3 b, float ra, float rb, thread float &h) {
        float3 pa = p - a, ba = b - a; h = clamp(dot(pa, ba) / dot(ba, ba), 0.0f, 1.0f);
        return length(pa - ba * h) - mix(ra, rb, h);
    }
    static float smin(float a, float b, float k) { float h = clamp(0.5f + 0.5f * (b - a) / k, 0.0f, 1.0f); return mix(b, a, h) - k * h * (1.0f - h); }
    static float2 uni(float2 a, float2 b) { return a.x < b.x ? a : b; }

    // La veste è una campana lungo una linea che il vento tira di lato: quattro punti dal petto all'orlo, ognuno col
    // suo spessore, sempre più spostati verso l'orlo. Il vento la fa ondeggiare con un'onda che scende, ogni punto un
    // po' dopo quello sopra; l'orlo è a brandelli larghi e la veste è una stoffa vuota, buia dentro.
    #define NR 4
    struct Pose {
        float3 hip, chest, head, shR, shL, elR, elL, wrR, wrL;
        float3 guard, tip, pommel, edge, side;
        float3 R[NR];
        float t1, tR, tH, tC;            // il passo del vento, e i giri chiusi delle onde su veste, orlo e pieghe
    };
    constant float RR[NR] = { 0.145f, 0.170f, 0.212f, 0.248f };

    static Pose pose(constant U &u) {
        Pose P;
        float t1 = u.time * loopw(0.85f); P.t1 = t1;
        // ognuna col suo giro chiuso: moltiplicare t1 farebbe saltare l'onda ogni 68 minuti
        P.tR = u.time * loopw(0.765f); P.tH = u.time * loopw(0.595f); P.tC = u.time * loopr(0.119f);
        float bob = bobAt(u);
        // il contrapposto: fianchi da una parte, petto dall'altra, il capo appena inclinato verso i fianchi
        P.hip = float3(0.075f + 0.014f * sin(t1 - 0.6f), 1.10f + bob, 0.0f);
        P.chest = float3(-0.040f + 0.008f * sin(t1 - 0.2f), P.hip.y + 0.40f, 0.012f);
        P.head = P.chest + float3(0.040f + 0.02f * u.look.x * u.look.z, 0.224f, 0.040f);
        // la veste: dai fianchi all'orlo, appena sopra terra
        // il vento: la veste è tirata di lato, sempre di più verso l'orlo
        const float2 base[NR] = { float2(0.0f, 0.05f), float2(0.070f, -0.30f), float2(0.240f, -0.58f), float2(0.460f, -0.82f) };
        const float wa = 0.012f, wb = 0.070f;
        for (int i = 0; i < NR; i++) {
            float k = float(i) / float(NR - 1);
            float w = (wa + wb * k * k) * sin(t1 - 0.4f - 2.2f * k);
            P.R[i] = float3(P.hip.x * (1.0f - k) + base[i].x + w, P.hip.y + base[i].y, 0.010f * (1.0f - k));
        }
        P.shR = P.chest + float3(0.165f, 0.030f, 0.0f); P.shL = P.chest + float3(-0.165f, 0.030f, 0.0f);
        // la katana rossa davanti al petto, punta in giù, tutte e due le mani sull'elsa
        float3 bd = normalize(float3(0.012f, -1.0f, 0.085f));
        P.guard = P.chest + float3(0.0f, -0.20f, 0.27f);
        P.elR = P.shR + float3(0.080f, -0.25f, 0.08f); P.elL = P.shL + float3(-0.080f, -0.25f, 0.08f);
        P.wrR = P.guard + float3(0.020f, 0.065f, -0.005f); P.wrL = P.guard + float3(-0.020f, 0.150f, -0.005f);
        P.tip = P.guard + bd * 1.18f;
        P.pommel = P.guard - bd * 0.27f;
        P.edge = normalize(float3(1.0f, 0.0f, 0.0f) - bd * dot(float3(1.0f, 0.0f, 0.0f), bd));   // il filo di lato: si vede il piatto
        P.side = normalize(cross(bd, P.edge));
        return P;
    }

    // materiali: 1 veste, 2 busto e mantellina, 3 maniche, 5 mani, 6 cappuccio, 7 lama, 8 il volto in ombra,
    // 9 impugnatura, 12 guardia
    // La veste come tubo morbido lungo i sette punti; `s` dice a che punto della linea si è (0 al petto, 1 in punta).
    // `lower`: il raggio passa abbastanza in basso da toccare la coda.
    static float robeDist(float3 p, thread const Pose &G, bool lower, thread float &s) {
        float d = 1e3f; s = 0.0f; float best = 1e3f;
        for (int i = 0; i < NR - 1; i++) {
            float h;
            float3 a = G.R[i], b = G.R[i + 1];
            float3 q = p; q.z = a.z + (p.z - a.z) * 1.20f;         // un po' schiacciata davanti e dietro
            float di = sdTaperH(q, a, b, RR[i], RR[i + 1], h) / 1.20f;
            float3 ax = mix(a, b, h);
            float fa = atan2(p.z - ax.z, p.x - ax.x);
            float k = (float(i) + h) / float(NR - 1);
            // le pieghe: la stoffa ondeggia attorno alla linea, di più verso l'orlo, e l'onda scende
            di += 0.026f * sin(fa * 5.0f + k * 3.0f - G.tR) * smoothstep(0.05f, 0.8f, k);   // pieghe larghe e profonde
            if (di < best) { best = di; s = k; }
            d = smin(d, di, 0.09f);
        }
        float3 c = G.R[NR - 1];
        float fa = atan2(p.z - c.z, p.x - c.x);
        // l'orlo a brandelli larghi: sette lembi a punta, ognuno largo tre segni o più, mossi dal vento
        float lc = fa * 7.0f / (2.0f * PI) + 0.06f * sin(G.t1 - 2.0f);
        float tri = abs(fract(lc) - 0.5f) * 2.0f;
        float var = h1(int2(((int(floor(lc)) % 7) + 7) % 7 + 64, 5), 86);   // sette lembi in giro: nessuno scalino dove l'angolo ricomincia
        float hemY = c.y + 0.24f * tri - 0.07f * var * (1.0f - tri) + 0.012f * sin(fa * 3.0f - G.tH);   // lunghezze diverse, nessuno scalino fra due lembi
        // la veste è una stoffa, non un pieno: dentro è vuota e buia, e fra un lembo e l'altro si vede il buio
        float tube = d;
        d = max(d, (hemY - p.y) * 0.4f);
        float inner = -(tube + 0.035f);
        if (inner > d) s = -1.0f;
        d = max(d, inner);
        // sopra i fianchi la veste finisce nel busto
        return max(d, p.y - G.hip.y - 0.06f);
    }
    static float armDist(float3 p, float3 sh, float3 el, float3 wr, float t1, float side) {
        // la manica si apre verso il polso e lascia cadere un lembo lungo, che il vento sposta appena
        float d = smin(sdTaper(p, sh, el, 0.054f, 0.052f), sdTaper(p, el, wr, 0.052f, 0.076f), 0.03f);
        float3 a = mix(el, wr, 0.62f) + float3(0.0f, -0.03f, 0.0f);
        float3 b = mix(el, wr, 0.80f) + float3(side * 0.045f + 0.030f * sin(t1 - 1.4f), -0.25f, -0.02f);
        return smin(d, sdTaper(p, a, b, 0.066f, 0.034f), 0.06f);
    }
    // la lama curva della katana: piatta, un dorso e un filo, la punta tagliata di sbieco
    static float sdKatana(float3 p, thread const Pose &G, thread float &h, thread float &e) {
        float3 ch = G.tip - G.guard; float L = length(ch); float3 X = ch / L;
        float3 w = p - G.guard;
        float x = dot(w, X); h = clamp(x / L, 0.0f, 1.0f);
        e = dot(w, G.edge) + 0.030f * 4.0f * h * (1.0f - h);        // la curva: il dorso indietro a metà lama
        float b = dot(w, G.side);
        float wid = mix(0.020f, 0.016f, h);
        float kiss = smoothstep(0.90f, 1.0f, h);
        float top = wid, bot = mix(-wid, wid, pow(kiss, 1.2f));
        float ec = (top + bot) * 0.5f, he = max((top - bot) * 0.5f, 0.0f);
        float2 dq = abs(float2(e - ec, b)) - float2(he, 0.0055f);
        return max(length(max(dq, 0.0f)) + min(max(dq.x, dq.y), 0.0f), max(-x, x - L));
    }
    static float sdDisc(float3 p, float3 c, float3 ax, float r, float th) {
        float3 q = p - c; float a = dot(q, ax);
        return max(length(q - ax * a) - r, abs(a) - th);
    }
    // Il cappuccio da mietitore: grande, chino in avanti (la fronte sporge sopra l'apertura), con una punta lunga e
    // molle che sale da dietro e ricade di lato mossa dal vento; scende sulle spalle come una mantella e davanti si
    // apre in un buco grande e tondo, profondo: dentro solo buio.
    static float3 hoodLean(float3 w) { return float3(w.x, w.y, w.z - 0.34f * w.y); }
    static float hoodHole(float3 v) { return (length(float2(v.x, v.y + 0.008f) / float2(0.098f, 0.140f)) - 1.0f) * 0.098f; }
    static float2 hoodDist(float3 p, thread const Pose &G) {
        float3 w = p - G.head;
        float3 v = hoodLean(w);
        float3 q = (v - float3(0.0f, 0.032f, -0.030f)) / float3(0.165f, 0.192f, 0.182f);
        float outer = (length(q) - 1.0f) * 0.165f;
        float sw = 0.022f * sin(G.t1 - 1.1f), sv = 0.012f * sin(G.t1 - 1.7f);
        float3 c0 = float3(0.0f, 0.120f, -0.105f), c1 = float3(0.035f + 0.4f * sw, 0.255f, -0.150f);
        float3 c2 = float3(0.130f + sw, 0.290f + sv, -0.130f), c3 = float3(0.225f + 1.5f * sw, 0.205f + 1.6f * sv, -0.090f);
        float pk = smin(sdTaper(w, c0, c1, 0.095f, 0.062f), sdTaper(w, c1, c2, 0.062f, 0.040f), 0.035f);
        pk = smin(pk, sdTaper(w, c2, c3, 0.040f, 0.006f), 0.025f);
        outer = smin(outer, pk, 0.055f);
        float3 sh = G.chest + float3(0.0f, 0.060f, -0.050f) - G.head;
        outer = smin(outer, sdTaper(w, float3(0.0f, -0.030f, -0.050f), sh, 0.140f, 0.235f), 0.065f);
        float pocket = max(hoodHole(v), -0.005f - v.z);
        float hood = -smin(-outer, pocket, 0.014f);
        return float2(hood, -pocket > outer - 0.004f ? 8.0f : 6.0f);
    }

    // `lower` e `upper`: il raggio passa all'altezza della coda, o di braccia e capo. Un raggio sale appena mentre
    // attraversa la figura, quindi lo si sa prima di partire e si saltano i pezzi che non può toccare.
    static float2 map(float3 p, thread const Pose &G, bool lower, bool upper) {
        float s; float2 d = float2(robeDist(p, G, lower, s), 1.0f);
        float3 tp = p; tp.x /= 1.15f;
        float torso = sdTaper(tp, float3(G.hip.x / 1.15f, G.hip.y - 0.04f, 0.0f), float3(G.chest.x / 1.15f, G.chest.y, G.chest.z), 0.135f, 0.148f) / 1.15f;
        d = uni(d, float2(torso, 2.0f));
        if (upper) {
            // la mantellina: la stessa stoffa del cappuccio, scende sulle spalle e sul petto
            float3 mp = (p - G.chest - float3(0.0f, 0.065f, -0.01f)) / float3(0.225f, 0.125f, 0.160f);
            d = uni(d, float2((length(mp) - 1.0f) * 0.120f, 6.0f));
            d = uni(d, float2(min(armDist(p, G.shR, G.elR, G.wrR, G.t1, 1.0f), armDist(p, G.shL, G.elL, G.wrL, G.t1, -1.0f)), 3.0f));
            d = uni(d, float2(min(length(p - G.wrR) - 0.036f, length(p - G.wrL) - 0.036f), 5.0f));
            // il cappuccio si fonde con spalle e mantellina, nessuno scalino dove la stoffa si posa
            float2 hd = hoodDist(p, G);
            d = float2(smin(d.x, hd.x, 0.045f), hd.x < d.x ? hd.y : d.y);
        }
        // la katana: lama, guardia, impugnatura
        float h, e;
        d = uni(d, float2(sdKatana(p, G, h, e), 7.0f));
        float3 X = normalize(G.tip - G.guard);
        d = uni(d, float2(sdDisc(p, G.guard, X, 0.050f, 0.010f), 12.0f));
        d = uni(d, float2(sdTaper(p, G.guard - X * 0.008f, G.pommel, 0.021f, 0.021f), 9.0f));
        return d;
    }

    // Il segno di un tessuto secondo la luce: dai più leggeri ai più pieni, `r` sceglie fra due dello stesso peso.
    static float toneGlyph(float L, float r) {
        if (L < 0.16f) return 0.0f;
        if (L < 0.30f) return r < 0.5f ? 7.0f : 33.0f;
        if (L < 0.44f) return r < 0.5f ? 6.0f : 8.0f;
        if (L < 0.58f) return r < 0.5f ? 2.0f : 9.0f;
        if (L < 0.74f) return r < 0.5f ? 27.0f : 26.0f;
        if (L < 0.90f) return r < 0.5f ? 18.0f : 19.0f;
        if (L < 1.08f) return r < 0.5f ? 11.0f : 35.0f;
        return r < 0.5f ? 23.0f : 36.0f;
    }

    fragment float4 heroFS(VHero in [[stage_in]], constant U &u [[buffer(0)]], texture2d<float> atlas [[texture(0)]], sampler tri [[sampler(0)]]) {
        Pose G = pose(u);
        float2 vM = in.m;
        // di fronte, guardata appena dal basso
        const float se = 0.0998334f, ce = 0.9950042f;
        float3 rd = float3(0.0f, se, -ce), up = float3(0.0f, ce, se);
        float3 ro = float3(vM.x, 1.0f, 0.0f) + up * (vM.y - 1.0f) - rd * 4.0f;

        // La figura sta tutta entro 0,6 metri davanti e dietro il suo asse: il raggio parte e si ferma lì, e dalle
        // altezze a cui ci entra e ne esce si sa quali pezzi può incontrare.
        float tn = (ro.z - 0.6f) / ce, tf = (ro.z + 0.6f) / ce;
        bool lower = ro.y + se * tn < G.R[NR - 1].y + 0.30f;
        bool upper = ro.y + se * tf > G.hip.y - 0.12f;
        float t = tn; float2 m = float2(1.0f, 0.0f); bool hit = false;
        for (int i = 0; i < 72; i++) {
            m = map(ro + rd * t, G, lower, upper);
            if (m.x < 0.0018f) { hit = true; break; }
            t += m.x * 0.8f;
            if (t > tf) break;
        }

        // l'aureola: un anello a filo sospeso sopra il capo, senza alone
        float3 hw = G.head + float3(0.0f, 0.400f, -0.03f);
        float2 hc = float2(hw.x, 1.0f + (hw.y - 1.0f) * ce + hw.z * se);
        float2 hv = rot2((vM - hc) / float2(0.215f, 0.215f * 0.30f), 0.10f * u.look.x * u.look.z);
        float dr = abs(length(hv) - 1.0f) * 0.215f * mix(0.30f, 1.0f, abs(hv.x) / max(length(hv), 1e-3f));
        float3 glow = float3(0.86f, 0.93f, 1.0f) * exp(-dr * dr / 0.00016f) * 0.95f;
        // fuori dalla figura resta solo l'anello
        if (!hit) return float4(glow, 0.0f);

        float3 p = ro + rd * t;
        float2 e = float2(0.003f, 0.0f);
        float3 n = normalize(float3(map(p + e.xyy, G, lower, upper).x - map(p - e.xyy, G, lower, upper).x,
                                    map(p + e.yxy, G, lower, upper).x - map(p - e.yxy, G, lower, upper).x,
                                    map(p + e.yyx, G, lower, upper).x - map(p - e.yyx, G, lower, upper).x));
        float3 Ll = normalize(float3(-0.50f, 0.78f, 0.42f));
        float diff = max(dot(n, Ll), 0.0f);
        float fres = pow(1.0f - max(dot(n, -rd), 0.0f), 2.0f);
        float I = 0.50f + 0.74f * diff + 0.30f * fres;
    #ifdef FLAT
        { int mm = int(m.y + 0.5f); float3 fc = (mm == 7) ? float3(0.9f, 0.2f, 0.25f) : (mm == 9 || mm == 12 ? float3(0.9f, 0.8f, 0.5f) : float3(0.85f));
          return float4(fc * (0.1f + 0.6f * diff + 0.3f * fres), 1.0f); }
    #endif

        int mat = int(m.y + 0.5f);
        float2 uv = float2(0.0f); float rowH = 0.046f, colW = 0.032f; float seed = m.y;
        float3 col = float3(0.94f, 0.96f, 1.0f); float gain = 1.0f; float crease = 0.0f;
        float glyph = -1.0f;                         // un segno deciso dal pezzo (la katana); -1: dalla luce
        if (mat == 1) {
            float s; robeDist(p, G, lower, s);
            float3 ax; float fa;
            if (s < 0.0f) { gain = 0.0f; fa = 0.0f; }     // dentro la veste, fra i brandelli: buio
            else if (s < 1.0f) {
                int i = min(int(s * float(NR - 1)), NR - 2);
                ax = mix(G.R[i], G.R[i + 1], fract(s * float(NR - 1)));
                fa = atan2(p.z - ax.z, p.x - ax.x);
                // in file orizzontali, giù per la campana
                uv = float2(fa * mix(0.15f, 0.25f, s), p.y);
            } else {
                // le punte dei brandelli, sotto l'ultimo punto: attorno alla linea le file si stirerebbero di lato,
                // quindi qui restano piatte verso chi guarda, con le pieghe che corrono nel verso del vento
                float3 X = normalize(float3(0.55f + 0.07f * sin(G.t1 - 3.3f), 0.07f + 0.08f * sin(G.t1 - 3.6f), -0.06f));
                fa = dot(p - G.R[NR - 1] - float3(0.11f, 0.13f, -0.02f), X) * 9.0f;
                uv = float2(p.x, p.y);
            }
            seed += 10.0f;
            // le pieghe: righe quiete lungo la caduta
            float pl = abs(fract(fa * 6.0f / (2.0f * PI) + p.y * 0.8f - G.tC) - 0.5f);
            crease = smoothstep(0.32f, 0.5f, pl) * 0.40f;
        } else if (mat == 2) {
            float3 w = p - G.hip; uv = float2(atan2(w.z, w.x * 1.15f) * 0.17f, w.y);
            // lo scollo della mantellina
            crease = smoothstep(0.020f, 0.006f, abs(abs(w.x - (G.chest.x - G.hip.x)) - (0.54f - w.y) * 0.42f)) * step(0.0f, w.z) * 0.8f;
        } else if (mat == 3) {
            bool right = p.x > G.chest.x;
            float3 sh = right ? G.shR : G.shL, el = right ? G.elR : G.elL;
            float3 ax = normalize(el - sh);
            uv = float2(dot(p - sh, normalize(cross(ax, float3(0.0f, 0.0f, 1.0f)))) , dot(p - sh, float3(0.0f, -1.0f, 0.0f)));
            seed += right ? 40.0f : 60.0f;
        } else if (mat == 5) {
            float3 w = p - G.guard; uv = float2(w.x, w.y); gain = 0.62f; col = float3(0.90f, 0.86f, 0.84f);
        } else if (mat == 8) {
            gain = 0.0f;
        } else if (mat == 6) {
            float3 w = p - G.head; uv = float2(atan2(w.x, w.z + 0.045f) * 0.13f, w.y);
            gain = 0.92f; col = float3(0.90f, 0.94f, 1.0f);
            // l'orlo dell'apertura è il punto più chiaro, segni pieni attorno al buio; sul resto pieghe scure che
            // scendono dalla punta, come nella stoffa pesante
            float3 v = hoodLean(w);
            float rim = smoothstep(0.034f, 0.010f, hoodHole(v)) * step(-0.02f, v.z);
            float ang = atan2(w.x, w.z + 0.045f);
            float f = fract(ang * 1.25f + 0.12f * sin(w.y * 11.0f + ang * 2.0f) + 0.07f * sin(w.y * 23.0f - ang));
            crease = 0.62f * smoothstep(0.11f, 0.0f, abs(f - 0.5f)) * (1.0f - rim);
            gain += 0.50f * rim;
        } else {
            // La katana è scritta in piedi, come un disegno ASCII classico: una colonna di | rossi lungo la lama (la
            // colonna segue la curva), la punta è una v, la guardia una riga di =, l'impugnatura # e x alternati e il
            // pomolo una o. Le lettere restano dritte, solo il colore dice che è rossa.
            float3 X = normalize(G.tip - G.guard);
            float along = dot(p - G.guard, X), Lb = length(G.tip - G.guard), Lh = length(G.pommel - G.guard);
            float hb, eb; sdKatana(p, G, hb, eb);
            rowH = 0.046f; colW = 0.044f;
            float across = mat == 7 ? eb : dot(p - G.guard, G.edge);
            uv = float2(across + colW * 0.5f, -along + rowH * 0.5f);
            seed = 90.0f;
            col = float3(1.0f, 0.26f, 0.32f); gain = 1.25f;
            float row = floor(along / rowH + 0.5f), last = floor(Lb / rowH + 0.5f);
            if (mat == 7) {
                glyph = row >= last - 0.5f ? 31.0f : 16.0f;
                col = mix(col, float3(1.0f, 0.62f, 0.62f), smoothstep(0.0f, 0.012f, eb));
            } else if (mat == 12) { glyph = 2.0f; col = float3(1.0f, 0.62f, 0.62f); gain = 1.3f; }
            else {
                float up = -row, top = floor(Lh / rowH + 0.5f);
                glyph = up >= top - 0.5f ? 21.0f : (fmod(up, 2.0f) < 0.5f ? 11.0f : 25.0f);
                col = float3(1.0f, 0.82f, 0.82f); gain = 1.1f;
            }
        }

        float2 cuv = float2(uv.x / colW, uv.y / rowH);
        float2 id = floor(cuv), fr = fract(cuv);
        int2 ic = int2(id) + int2(512 + int(seed) * 37, 512);
        float r = h1(ic, 80);
        float L = I * gain * (1.0f - crease);
        float idx = glyph >= 0.0f ? glyph : toneGlyph(L + (h1(ic, 81) - 0.5f) * 0.10f, r);
        float2 uvg = (fr - 0.5f) / float2(1.14f, 1.06f) + 0.5f;
        uvg.y = 1.0f - uvg.y;                        // le file salgono con y, l'atlante scende: le lettere dritte
        float2 dx = dfdx(cuv) / 1.5f, dy = dfdy(cuv) / 1.5f;
        float gmax = max(length(dx), length(dy)) * 1.5f;
        if (gmax > 0.6f) { dx *= 0.6f / gmax; dy *= 0.6f / gmax; }
        float a = atlas.sample(tri, atlasUV(idx, clamp(uvg, 0.0f, 1.0f)), gradient2d(dx / ATL, dy / ATL)).r * step(0.5f, idx);
        a = clamp(a * mix(1.5f, 3.2f, smoothstep(0.05f, 0.22f, gmax)), 0.0f, 1.0f);
        // solo nella miniatura vera i segni diventano righe piene con un filo scuro in mezzo
        float small = smoothstep(0.22f, 0.45f, gmax) * smoothstep(95.0f, 75.0f, u.k * FIGK);
        float band = smoothstep(0.05f, 0.20f, fr.y) * smoothstep(0.95f, 0.80f, fr.y);
        a = mix(a, band * (0.66f + 0.34f * h1(ic, 82)) * clamp(L * 1.2f, 0.0f, 1.0f), small);
        float lum = mix(0.62f, 1.0f, clamp(L, 0.0f, 1.0f)) * clamp(L * 1.5f, 0.35f, 1.15f);
        // la stoffa è d'ombra: grafite sotto le lettere, scura nelle pieghe e in ombra, e segni lilla spenti che si
        // accendono solo sul contorno; il volto nel cappuccio resta nero, katana e mani col loro colore
        bool cloth = mat == 1 || mat == 2 || mat == 3 || mat == 6;
        float3 tone = float3(0.060f, 0.058f, 0.075f), ink = float3(0.46f, 0.44f, 0.56f) * (1.0f + 1.6f * fres);
        float3 body = mat == 8 ? float3(0.0f) : (cloth ? tone : col * 0.25f) * clamp(0.20f + 0.80f * L, 0.10f, 1.10f);
        float3 c = mix(body, (cloth ? ink : col) * lum, clamp(a, 0.0f, 1.0f));

        // dietro la testa l'anello non si vede
        return float4(c + glow * (hv.y > 0.0f ? 0.0f : 1.0f), 1.0f);
    }
    """
}
