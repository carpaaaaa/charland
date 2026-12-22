import Foundation

/// «Code»: il testo della canzone scritto come codice, mentre lo si canta (lo stile «Code» del blocco schermo, dal
/// trend dei reel di «romantic coding»; carpa, 10 dicembre 2026).
///
/// Ogni riga cantata diventa una riga di codice in stile Python, con tutte le sue parole nell'ordine in cui si cantano:
/// «I wish you right here» → `i.wish(you, "right here")`, «Wake up in the morning» → `wake_up("in the morning")`,
/// «If it's hard to see you» → `if its_hard("to see", you):` e la riga dopo rientra. Le esclamazioni («oh», «yeah»)
/// e i cori fra parentesi sono commenti, l'ultima riga del brano è un `return` (se non è un commento), e una riga con
/// una negazione si prende, finita, un `AssertionError: False`.
///
/// Ogni carattere ha l'istante in cui compare: le lettere di una parola dentro il tempo della parola (la prima proprio
/// quando la parola comincia), i segni del codice (`_`, `("`, `):`) subito dopo la parola prima, senza mai spostare
/// una parola. Quello che si vede dipende solo dall'istante della canzone: tornando indietro con la barra il codice è
/// lo stesso, carattere per carattere.
public struct CodeScript: Sendable, Equatable {
    /// Il colore di un carattere, come in un editor.
    public enum Ink: UInt8, Sendable, Equatable {
        case keyword, call, param, string, comment, punct, plain
    }

    /// Il riquadro dei suggerimenti mentre si scrive il nome di una funzione: il nome giusto in cima, due vicini sotto.
    public struct Suggest: Sendable, Equatable {
        /// Dove comincia il nome nella riga, in caratteri (dopo `lead`).
        public var column: Int
        public var options: [String]
        /// Il suggerimento accanto al primo nome, come `(you)`.
        public var detail: String
        /// Quando si vede: da quando sono scritte due lettere del nome a poco dopo che è finito.
        public var from: Double
        public var to: Double
    }

    public struct Line: Sendable, Equatable {
        /// Il numero della riga, da 1.
        public var number: Int
        /// Gli spazi davanti al codice: il rientro dei blocchi e, nelle righe che continuano una stringa, l'allineamento.
        public var lead: Int
        public var chars: [Character]
        public var inks: [Ink]
        /// L'istante in cui compare ogni carattere: non scende mai lungo la riga.
        public var reveal: [Double]
        /// Quando il cursore arriva su questa riga.
        public var start: Double
        /// La riga cantata da cui viene (indice in `Lyrics.lines`); `nil` per l'intestazione e le righe vuote.
        public var lyric: Int?
        /// Il segno rosso a riga finita, e da quando si vede.
        public var error: String?
        public var errorAt: Double = .infinity
        public var suggest: Suggest?
        /// La riga continua la stringa di quella sopra.
        public var continued = false

        /// Quanti caratteri sono già scritti a quell'istante.
        public func visible(at time: Double) -> Int {
            var low = 0, high = reveal.count
            while low < high {
                let mid = (low + high) / 2
                if reveal[mid] <= time { low = mid + 1 } else { high = mid }
            }
            return low
        }

        /// Quando è scritto l'ultimo carattere.
        public var end: Double { reveal.last ?? start }
        public var text: String { String(chars) }
    }

    /// Il nome della funzione che contiene la canzone (dal titolo) e quello del file.
    public var name: String
    public var file: String
    public var lines: [Line]
    /// Vero se i tempi delle parole sono quelli veri della fonte.
    public var wordsReal: Bool

    /// La riga su cui sta il cursore a quell'istante: l'ultima già raggiunta (l'intestazione c'è da subito).
    public func line(at time: Double) -> Int {
        var low = 0, high = lines.count
        while low < high {
            let mid = (low + high) / 2
            if lines[mid].start <= time { low = mid + 1 } else { high = mid }
        }
        return max(0, low - 1)
    }

    /// Quante parole sono cominciate negli ultimi quattro secondi, da 0 a 1 (12 o più): per la luce del bordo.
    public func density(at time: Double) -> Double {
        var count = 0
        for line in lines where line.lyric != nil && line.start <= time && line.end >= time - 4 {
            var previous: Character = " "
            for (i, c) in line.chars.enumerated() where line.reveal[i] <= time && line.reveal[i] > time - 4 {
                if previous == " " || previous == "(" || previous == "\"" || previous == "." || previous == "_" { count += 1 }
                previous = c
            }
        }
        return min(1, Double(count) / 12)
    }

    // MARK: Costruzione

    /// Scrive la canzone come codice. `maxColumns`: oltre, una stringa va a capo allineata alla sua parentesi.
    public static func make(_ lyrics: Lyrics, title: String, maxColumns: Int = 50) -> CodeScript {
        let vocab = CodeVocabulary.detect(lyrics)
        let name = slug(title)
        var builder = CodeBuilder(lyrics: lyrics, vocab: vocab, name: name, maxColumns: maxColumns)
        builder.build()
        return CodeScript(name: name, file: name + ".py", lines: builder.lines, wordsReal: lyrics.wordTimingIsReal)
    }

    /// Il titolo come nome di funzione: «Luce bianca (Live)» → `luce_bianca`. Al massimo quattro parole.
    static func slug(_ title: String) -> String {
        let words = LRCLIB.clean(title).split(whereSeparator: { $0 == " " || $0 == "-" || $0 == "_" || $0 == "/" })
            .map { identifier(String($0)) }.filter { !$0.isEmpty }
        let joined = words.prefix(4).joined(separator: "_")
        guard let first = joined.first, !first.isNumber else { return joined.isEmpty ? "song" : "song_" + joined }
        return joined
    }

    /// Una parola come nome nel codice: minuscola, senza apostrofi né punteggiatura («Don't» → `dont`). Lettere di
    /// ogni alfabeto e cifre restano; può tornare vuota («&», «…»).
    /// Quante colonne occupa un carattere in un editor a larghezza fissa: due i caratteri larghi (cinesi, giapponesi,
    /// coreani, emoji), uno tutti gli altri.
    public static func columns(_ char: Character) -> Int {
        guard let scalar = char.unicodeScalars.first else { return 1 }
        if scalar.properties.isEmojiPresentation { return 2 }
        switch scalar.value {
        case 0x1100...0x115F, 0x2E80...0x303E, 0x3041...0x33FF, 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xA000...0xA4CF,
             0xAC00...0xD7A3, 0xF900...0xFAFF, 0xFE30...0xFE4F, 0xFF00...0xFF60, 0xFFE0...0xFFE6, 0x1F300...0x1FAFF,
             0x20000...0x3FFFD:
            return 2
        default:
            return 1
        }
    }

    static func identifier(_ word: String) -> String {
        var out = ""
        for scalar in word.lowercased().unicodeScalars where CharacterSet.letters.contains(scalar) || CharacterSet.decimalDigits.contains(scalar)
            || CharacterSet.nonBaseCharacters.contains(scalar) {
            out.unicodeScalars.append(scalar)
        }
        return out
    }

    /// La parola per cercarla negli elenchi: minuscola, apostrofi dritti, senza punteggiatura ai bordi.
    static func key(_ word: String) -> String {
        let straight = word.lowercased().replacingOccurrences(of: "’", with: "'").replacingOccurrences(of: "‘", with: "'")
        let edges = CharacterSet.punctuationCharacters.union(.symbols).union(.whitespaces).subtracting(CharacterSet(charactersIn: "'"))
        return straight.trimmingCharacters(in: edges).trimmingCharacters(in: CharacterSet(charactersIn: "'"))
            .trimmingCharacters(in: edges)
    }
}

// MARK: - Le parole che contano

/// Gli elenchi di parole che decidono la forma del codice, per lingua. La lingua del brano si sceglie una volta, dalle
/// parole più comuni: così «come» è «like» in italiano e un verbo in inglese, «i» un articolo o «I».
struct CodeVocabulary: Sendable {
    /// Chi fa la cosa, in testa alla riga: diventa l'oggetto del metodo (`i.wish(...)`).
    var subjects: Set<String>
    /// Pronomi dentro la riga: diventano un argomento nudo (`you`), non una stringa.
    var objects: Set<String>
    /// Preposizioni, articoli, possessivi, congiunzioni: dove finisce il nome della funzione e cominciano gli argomenti.
    var stops: Set<String>
    /// Articoli e possessivi in testa: «la città si spegne piano» → `la_città = "si spegne piano"`.
    var determiners: Set<String>
    var conditions: Set<String>
    var loops: Set<String>
    var fors: Set<String>
    var ins: Set<String>
    /// In testa alla riga aprono un `with` («at the end of the story» → `with at_the_end("of the story"):`).
    var places: Set<String>
    /// Congiunzioni in testa: restano parole chiave colorate (`but i.want(you)`).
    var joins: Set<String>
    var copulas: Set<String>
    var negations: Set<String>
    /// Le esclamazioni: una riga fatta di queste è un commento.
    var cries: Set<String>
    /// Le parole che dicono la lingua.
    var signature: Set<String>

    static func detect(_ lyrics: Lyrics) -> CodeVocabulary {
        var scores: [(CodeVocabulary, Int)] = all.map { ($0, 0) }
        for line in lyrics.lines {
            for word in line.words {
                let k = CodeScript.key(word.text)
                for i in scores.indices where scores[i].0.signature.contains(k) { scores[i].1 += 1 }
            }
        }
        let best = scores.max { $0.1 < $1.1 }
        return (best?.1 ?? 0) >= 3 ? best!.0 : english
    }

    static let all = [english, italian, spanish, french]

    static let english = CodeVocabulary(
        subjects: ["i", "you", "we", "they", "he", "she", "it", "u", "i'm", "i've", "i'll", "i'd", "you're", "you've", "you'll", "you'd",
                   "we're", "we've", "we'll", "they're", "they've", "they'll", "he's", "she's", "it's"],
        objects: ["you", "me", "us", "them", "him", "her", "it", "u", "ya", "yourself", "myself", "i"],
        stops: ["in", "on", "at", "to", "of", "for", "with", "from", "into", "onto", "the", "a", "an", "my", "your", "our", "their", "his",
                "its", "this", "that", "these", "those", "like", "than", "by", "about", "over", "under", "through", "around", "without",
                "inside", "outside", "across", "every", "some", "when", "where", "if", "while", "because", "'cause", "cause", "cuz",
                "until", "till", "as", "but", "and", "or", "nor", "then", "so"],
        determiners: ["the", "a", "an", "my", "your", "our", "their", "his", "this", "that", "these", "those", "every", "some"],
        conditions: ["if", "when", "whenever", "unless", "once"],
        loops: ["while", "until", "till"],
        fors: ["for"],
        ins: ["in"],
        places: ["at", "in", "on", "under", "inside", "into", "through", "after", "before", "from", "beneath", "behind", "between", "within"],
        joins: ["and", "but", "or", "so", "'cause", "cause", "cuz", "then"],
        copulas: ["is", "are", "was", "were", "be", "been", "am"],
        negations: ["don't", "dont", "not", "never", "no", "nothing", "can't", "cant", "won't", "wont", "cannot", "isn't", "aren't",
                    "wasn't", "didn't", "doesn't", "couldn't", "wouldn't", "shouldn't", "ain't", "nobody", "nowhere"],
        cries: ["oh", "ooh", "ohh", "oooh", "ah", "ahh", "yeah", "yeh", "yea", "hey", "la", "na", "mm", "mmm", "uh", "woah", "whoa", "ay",
                "ayy", "eh", "ha", "huh", "da", "doo", "sha", "yo", "uh-huh", "oh-oh", "ooh-ooh", "na-na", "la-la", "woo", "hoo"],
        signature: ["the", "and", "you", "i", "to", "me", "my", "it", "of", "that", "is", "your", "love", "don't", "i'm", "be", "we", "on",
                    "what", "know"])

    static let italian = CodeVocabulary(
        subjects: ["io", "tu", "noi", "voi", "lui", "lei", "loro", "egli"],
        objects: ["te", "me", "ti", "mi", "ci", "vi", "noi", "voi", "lui", "lei", "loro"],
        stops: ["in", "a", "ad", "da", "di", "del", "dello", "della", "dei", "degli", "delle", "nel", "nello", "nella", "nei", "negli",
                "nelle", "al", "allo", "alla", "ai", "agli", "alle", "dal", "dalla", "dai", "sul", "sulla", "sui", "con", "per", "tra", "fra",
                "il", "lo", "la", "i", "gli", "le", "l'", "un", "uno", "una", "un'", "mio", "mia", "miei", "mie", "tuo", "tua", "tuoi", "tue",
                "suo", "sua", "nostro", "nostra", "questo", "questa", "quel", "quella", "quello", "che", "come", "dove", "quando", "se",
                "mentre", "ma", "e", "ed", "o", "oppure", "perché", "senza", "sopra", "sotto", "dentro", "fuori", "verso", "oltre"],
        determiners: ["il", "lo", "la", "i", "gli", "le", "l'", "un", "uno", "una", "un'", "mio", "mia", "tuo", "tua", "questo", "questa",
                      "quel", "quella", "ogni"],
        conditions: ["se", "quando"],
        loops: ["mentre", "finché"],
        fors: ["per"],
        ins: ["in", "nel", "nella", "nei", "dentro"],
        places: ["nel", "nella", "sotto", "dentro", "dopo", "prima", "tra", "fra", "sopra", "dietro", "oltre", "alla", "al"],
        joins: ["e", "ed", "ma", "o", "poi", "però", "quindi", "perché", "anche"],
        copulas: ["è", "sono", "sei", "era", "siamo", "siete", "ero", "fu"],
        negations: ["non", "mai", "niente", "nessuno", "nulla", "né"],
        cries: ["oh", "ah", "eh", "uh", "yeah", "ehi", "ehy", "oi", "mh", "mmm", "lalala", "la", "na", "uoh", "uo", "ohh", "ooh", "hey"],
        signature: ["il", "che", "non", "di", "e", "un", "per", "mi", "ti", "sei", "sono", "ma", "come", "io", "tu", "è", "della", "nel",
                    "con", "una"])

    static let spanish = CodeVocabulary(
        subjects: ["yo", "tú", "nosotros", "vosotros", "ellos", "ellas", "él", "ella", "usted"],
        objects: ["te", "me", "ti", "mí", "nos"],
        stops: ["en", "a", "de", "del", "al", "con", "por", "para", "sin", "sobre", "bajo", "el", "la", "los", "las", "un", "una", "unos",
                "unas", "mi", "mis", "tu", "tus", "su", "sus", "nuestro", "que", "como", "donde", "cuando", "si", "mientras", "pero", "y",
                "o", "porque", "hasta", "entre", "desde", "hacia"],
        determiners: ["el", "la", "los", "las", "un", "una", "mi", "mis", "tu", "tus", "su", "sus", "este", "esta", "ese", "esa"],
        conditions: ["si", "cuando"],
        loops: ["mientras", "hasta"],
        fors: ["por", "para"],
        ins: ["en"],
        places: ["en", "bajo", "sobre", "entre", "desde", "tras", "después", "antes"],
        joins: ["y", "e", "pero", "o", "u", "porque", "entonces", "pues"],
        copulas: ["es", "son", "eres", "soy", "está", "estás", "estoy", "era", "fue"],
        negations: ["no", "nunca", "nada", "nadie", "jamás", "ni", "tampoco"],
        cries: ["oh", "ah", "eh", "ay", "uh", "yeah", "oye", "ey", "hey", "la", "na", "uoh", "wo", "uuh"],
        signature: ["el", "que", "de", "y", "en", "no", "me", "te", "mi", "es", "por", "con", "para", "yo", "lo", "se", "pero", "tú", "los",
                    "las"])

    static let french = CodeVocabulary(
        subjects: ["je", "j'", "tu", "il", "elle", "nous", "vous", "ils", "elles", "on"],
        objects: ["moi", "toi", "nous", "vous", "lui", "eux", "te", "me", "m'", "t'"],
        stops: ["dans", "à", "de", "du", "des", "d'", "le", "la", "les", "l'", "un", "une", "mon", "ma", "mes", "ton", "ta", "tes", "son", "sa",
                "ses", "notre", "votre", "leur", "pour", "avec", "sur", "sous", "par", "sans", "que", "qui", "comme", "quand", "si", "mais",
                "et", "ou", "en", "vers", "chez", "entre"],
        determiners: ["le", "la", "les", "l'", "un", "une", "mon", "ma", "mes", "ton", "ta", "tes", "son", "sa", "ses", "ce", "cette", "ces"],
        conditions: ["si", "quand", "lorsque"],
        loops: ["tant"],
        fors: ["pour"],
        ins: ["dans", "en"],
        places: ["dans", "sous", "sur", "après", "avant", "entre", "chez", "derrière", "devant"],
        joins: ["et", "mais", "ou", "donc", "car", "puis", "alors"],
        copulas: ["est", "es", "suis", "sont", "était"],
        negations: ["ne", "n'", "pas", "jamais", "rien", "personne", "aucun"],
        cries: ["oh", "ah", "eh", "hé", "ouais", "yeah", "la", "na", "ooh", "hey"],
        signature: ["le", "les", "et", "de", "je", "tu", "que", "pas", "est", "une", "des", "pour", "dans", "qui", "moi", "toi", "ne",
                    "c'est", "j'ai", "mon"])

    /// La parola sta nell'elenco, anche quando è attaccata con l'apostrofo («j'ai» comincia con «j'»).
    func has(_ set: Set<String>, _ key: String) -> Bool {
        if set.contains(key) { return true }
        if let quote = key.firstIndex(of: "'"), quote != key.startIndex {
            return set.contains(String(key[...quote]))
        }
        return false
    }

    func isCry(_ key: String) -> Bool {
        if cries.contains(key) { return true }
        let parts = key.split(separator: "-")
        return parts.count > 1 && parts.allSatisfy { cries.contains(String($0)) }
    }
}

// MARK: - Il costruttore

/// Un pezzo di riga: una parola cantata (`word`, indice nella riga) o un segno del codice (`word == nil`).
struct CodeSegment {
    var text: String
    var ink: CodeScript.Ink
    var word: Int?
    /// Fa parte del nome della funzione (per i suggerimenti).
    var head = false
}

struct CodeBuilder {
    let lyrics: Lyrics
    let vocab: CodeVocabulary
    let name: String
    let maxColumns: Int
    private(set) var lines: [CodeScript.Line] = []

    /// Il passo con cui si scrivono i segni del codice, in secondi per carattere.
    static let gluePace = 0.035
    /// Il passo più lento con cui si scrive una parola: una nota tenuta non si scrive al rallentatore.
    static let slowestLetter = 0.085
    /// Le lettere di una parola si scrivono nei primi quattro quinti della parola: è leggibile mentre la si canta.
    static let typingShare = 0.8

    init(lyrics: Lyrics, vocab: CodeVocabulary, name: String, maxColumns: Int) {
        self.lyrics = lyrics; self.vocab = vocab; self.name = name; self.maxColumns = maxColumns
    }

    private struct Planned {
        var segments: [CodeSegment]
        var lyric: Int
        var opener: Bool
        var comment: Bool
        var negation: Bool
        var hint: String
    }

    mutating func build() {
        let base = 1
        // le strofe: fra una e l'altra una riga vuota, e i blocchi si chiudono
        let breaks = Set(lyrics.stanzas(maxLines: 8, maxWords: 64).map(\.lowerBound).filter { $0 > 0 })
        let planned = lyrics.lines.indices.map { plan($0, isLast: $0 == lyrics.lines.count - 1) }
        let heads = Self.distinctHeads(planned.map(\.segments))

        lines.append(header(firstSung: lyrics.lines.first?.start))
        var depth = 0, lastError = -10
        for (i, item) in planned.enumerated() {
            if breaks.contains(i) {
                depth = 0
                lines.append(CodeScript.Line(number: lines.count + 1, lead: 0, chars: [], inks: [], reveal: [], start: 0, lyric: nil))
            }
            let indent = (base + depth) * 4
            let nextStart = i + 1 < lyrics.lines.count ? lyrics.lines[i + 1].words.first?.start : nil
            let (chars, inks, reveal, headRange) = timed(item.segments, line: lyrics.lines[i], next: nextStart)
            var pieces = wrap(chars: chars, inks: inks, reveal: reveal, lead: indent)
            // il segno rosso: una negazione, non troppo vicino al precedente
            if item.negation, !item.comment, lines.count - lastError > 3, let last = pieces.indices.last {
                pieces[last].error = "AssertionError: False"
                pieces[last].errorAt = (pieces[last].reveal.last ?? 0) + 0.2
                lastError = lines.count + pieces.count
            }
            // i suggerimenti: una riga su tre, se il nome è abbastanza lungo e si scrive abbastanza piano da leggerli
            if i % 3 == 1, !item.comment, let range = headRange, range.count >= 5, range.upperBound <= pieces[0].reveal.count {
                let from = pieces[0].reveal[range.lowerBound + 1], to = pieces[0].reveal[range.upperBound - 1] + 0.2
                if to - from >= 0.3 {
                    let head = String(chars[range])
                    pieces[0].suggest = CodeScript.Suggest(column: range.lowerBound, options: [head] + Self.neighbours(of: head, in: heads),
                                                           detail: item.hint, from: from, to: to)
                }
            }
            for var piece in pieces {
                piece.number = lines.count + 1
                piece.lyric = i
                lines.append(piece)
            }
            // un blocco aperto fa rientrare la riga dopo (anche un altro blocco, fino a tre); i commenti non lo chiudono
            if item.opener { depth = min(3, depth + 1) } else if !item.comment { depth = 0 }
        }
        placeStarts()
    }

    // MARK: La forma di una riga

    private func plan(_ index: Int, isLast: Bool) -> Planned {
        let words = lyrics.lines[index].words
        let keys = words.map { CodeScript.key($0.text) }
        let negation = keys.contains { vocab.has(vocab.negations, $0) }
        if isComment(words, keys) {
            return Planned(segments: comment(words), lyric: index, opener: false, comment: true, negation: negation, hint: "")
        }
        var out: [CodeSegment] = []
        var opener = false
        var hint = ""
        let all = Array(words.indices)
        let first = keys.first ?? ""
        if keys.count >= 2, vocab.conditions.contains(first) || vocab.loops.contains(first) {
            // if / when / while: la parola cantata è la parola chiave, il resto la condizione
            out.append(CodeSegment(text: identifierOrText(words[0].text), ink: .keyword, word: 0))
            out.append(CodeSegment(text: " ", ink: .plain))
            let (call, h) = self.call(Array(all.dropFirst()), words, keys)
            out += call; hint = h
            out.append(CodeSegment(text: ":", ink: .punct)); opener = true
        } else if keys.count >= 4, vocab.fors.contains(first), let inAt = keys.indices.dropFirst(2).first(where: { vocab.ins.contains(keys[$0]) }),
                  inAt < keys.count - 1 {
            // for all_this_time in thinking:
            out.append(CodeSegment(text: identifierOrText(words[0].text), ink: .keyword, word: 0))
            out.append(CodeSegment(text: " ", ink: .plain))
            out += joined(Array(1..<inAt), words, ink: .param)
            out.append(CodeSegment(text: " ", ink: .plain))
            out.append(CodeSegment(text: identifierOrText(words[inAt].text), ink: .keyword, word: inAt))
            out.append(CodeSegment(text: " ", ink: .plain))
            out += joined(Array((inAt + 1)..<keys.count), words, ink: .param)
            out.append(CodeSegment(text: ":", ink: .punct)); opener = true
        } else if keys.count >= 3, vocab.places.contains(first), !isLast {
            // with at_the_end("of the story"):
            out.append(CodeSegment(text: "with ", ink: .keyword))
            let (call, h) = self.call(all, words, keys, throughStops: true)
            out += call; hint = h
            out.append(CodeSegment(text: ":", ink: .punct)); opener = true
        } else if keys.count >= 2, vocab.joins.contains(first) {
            // and / but / so: restano parole chiave, poi la frase
            out.append(CodeSegment(text: identifierOrText(words[0].text), ink: .keyword, word: 0))
            out.append(CodeSegment(text: " ", ink: .plain))
            let (statement, h) = self.statement(Array(all.dropFirst()), words, keys)
            out += statement; hint = h
        } else {
            // l'ultima riga del brano restituisce
            if isLast { out.append(CodeSegment(text: "return ", ink: .keyword)) }
            let (statement, h) = self.statement(all, words, keys)
            out += statement; hint = h
        }
        return Planned(segments: out, lyric: index, opener: opener, comment: false, negation: negation, hint: hint)
    }

    /// Una riga fatta di esclamazioni, o un coro fra parentesi.
    private func isComment(_ words: [TimedWord], _ keys: [String]) -> Bool {
        guard let first = words.first?.text, let last = words.last?.text else { return true }
        if first.hasPrefix("("), last.hasSuffix(")") { return true }
        let cries = keys.filter { vocab.isCry($0) }.count
        if keys.count <= 2, cries >= 1 { return true }
        return Double(cries) / Double(keys.count) >= 0.6
    }

    /// `# oh, no...`: le parole come sono cantate, coi puntini se la riga non finisce con un segno suo.
    private func comment(_ words: [TimedWord]) -> [CodeSegment] {
        var out = [CodeSegment(text: "# ", ink: .comment)]
        for (i, word) in words.enumerated() {
            if i > 0 { out.append(CodeSegment(text: " ", ink: .comment)) }
            out.append(CodeSegment(text: word.text, ink: .comment, word: i))
        }
        if let last = words.last?.text.last, !".,!?…".contains(last) { out.append(CodeSegment(text: "...", ink: .comment)) }
        return out
    }

    /// Una frase: `i.wish(you, "right here")`, `everything = "alright"`, `la_città = "si spegne piano"`, `wake_up("in the morning")`.
    private func statement(_ indices: [Int], _ words: [TimedWord], _ keys: [String]) -> ([CodeSegment], String) {
        guard let first = indices.first else { return ([], "") }
        // chi fa la cosa, in testa: diventa l'oggetto del metodo
        if indices.count >= 2, vocab.has(vocab.subjects, keys[first]), !CodeScript.identifier(words[first].text).isEmpty {
            var out = [CodeSegment(text: CodeScript.identifier(words[first].text), ink: .param, word: first),
                       CodeSegment(text: ".", ink: .punct)]
            let (call, hint) = self.call(Array(indices.dropFirst()), words, keys)
            out += call
            return (out, hint)
        }
        let pronouns = indices.contains { vocab.has(vocab.objects, keys[$0]) || vocab.has(vocab.subjects, keys[$0]) }
        let named = indices.allSatisfy { !CodeScript.identifier(words[$0].text).isEmpty }
        // le righe corte, senza nessuno dentro: un'assegnazione
        if (2...3).contains(indices.count), !pronouns, named, !vocab.stops.contains(keys[first]), let rest = indices.dropFirst().first {
            let left = indices.count == 3 && vocab.copulas.contains(keys[rest]) ? Array(indices.prefix(2)) : [first]
            return (assignment(left, Array(indices.dropFirst(left.count)), words), "")
        }
        // un articolo in testa: il soggetto e la sua cosa
        if indices.count >= 3, vocab.determiners.contains(keys[first]), named || indices.count > 3,
           let thing = indices.dropFirst().first(where: { !vocab.stops.contains(keys[$0]) }), thing < indices.last!,
           !CodeScript.identifier(words[thing].text).isEmpty {
            let left = Array(indices.prefix(through: indices.firstIndex(of: thing)!))
            if left.allSatisfy({ !CodeScript.identifier(words[$0].text).isEmpty }) {
                return (assignment(left, Array(indices.dropFirst(left.count)), words), "")
            }
        }
        return call(indices, words, keys)
    }

    /// `nome = "il resto"`
    private func assignment(_ left: [Int], _ right: [Int], _ words: [TimedWord]) -> [CodeSegment] {
        var out = joined(left, words, ink: .param)
        out.append(CodeSegment(text: " = ", ink: .punct))
        out += string(right, words)
        return out
    }

    /// `nome_della_funzione(argomenti)`. Il nome: le parole fino alla prima preposizione, al primo pronome o alla terza
    /// parola piena. Con `throughStops` le preposizioni in testa ci entrano fino alla prima parola piena (`at_the_end`).
    private func call(_ indices: [Int], _ words: [TimedWord], _ keys: [String], throughStops: Bool = false) -> ([CodeSegment], String) {
        guard !indices.isEmpty else { return ([CodeSegment(text: "()", ink: .punct)], "") }
        var head: [Int] = []
        var full = 0
        for i in indices {
            let id = CodeScript.identifier(words[i].text)
            let stop = vocab.has(vocab.stops, keys[i])
            let pronoun = vocab.has(vocab.objects, keys[i]) || vocab.has(vocab.subjects, keys[i])
            if id.isEmpty || id.first!.isNumber { break }
            if head.isEmpty {
                head.append(i); if !stop { full += 1 }
                continue
            }
            if throughStops, full == 0 { head.append(i); if !stop { full += 1 }; continue }
            if stop || pronoun || full >= 2 || head.count >= 3 { break }
            head.append(i); full += 1
        }
        guard !head.isEmpty else {
            // niente che possa fare da nome (un numero, un segno): la riga intera è una stringa
            var out = [CodeSegment(text: "print(", ink: .call)]
            out += string(indices, words)
            out.append(CodeSegment(text: ")", ink: .punct))
            return (out, "")
        }
        var out = joined(head, words, ink: .call, head: true)
        let rest = Array(indices.dropFirst(head.count))
        out.append(CodeSegment(text: "(", ink: .punct))
        var hint = "()"
        if !rest.isEmpty {
            let (args, first) = arguments(rest, words, keys)
            out += args
            hint = "(\(first))"
        }
        out.append(CodeSegment(text: ")", ink: .punct))
        return (out, hint)
    }

    /// Gli argomenti, nell'ordine cantato: i pronomi nudi, il resto a pezzi di stringa (`you, "right here"`).
    private func arguments(_ indices: [Int], _ words: [TimedWord], _ keys: [String]) -> ([CodeSegment], String) {
        var out: [CodeSegment] = []
        var run: [Int] = []
        var first = ""
        func flush() {
            guard !run.isEmpty else { return }
            if !out.isEmpty { out.append(CodeSegment(text: ", ", ink: .punct)) }
            out += string(run, words)
            if first.isEmpty { first = "str" }
            run = []
        }
        for i in indices {
            let id = CodeScript.identifier(words[i].text)
            if vocab.has(vocab.objects, keys[i]), !id.isEmpty {
                flush()
                if !out.isEmpty { out.append(CodeSegment(text: ", ", ink: .punct)) }
                out.append(CodeSegment(text: id, ink: .param, word: i))
                if first.isEmpty { first = id }
            } else {
                run.append(i)
            }
        }
        flush()
        return (out, first)
    }

    /// `"parole come sono cantate"`: le virgolette doppie dentro diventano semplici, la virgola in coda resta fuori.
    private func string(_ indices: [Int], _ words: [TimedWord]) -> [CodeSegment] {
        var out = [CodeSegment(text: "\"", ink: .string)]
        for (n, i) in indices.enumerated() {
            if n > 0 { out.append(CodeSegment(text: " ", ink: .string)) }
            var text = words[i].text.replacingOccurrences(of: "\"", with: "'").replacingOccurrences(of: "“", with: "'")
                .replacingOccurrences(of: "”", with: "'")
            if n == indices.count - 1, text.count > 1, text.last == "," { text.removeLast() }
            out.append(CodeSegment(text: text, ink: .string, word: i))
        }
        out.append(CodeSegment(text: "\"", ink: .string))
        return out
    }

    /// Parole unite dal trattino basso: `all_this_time`.
    private func joined(_ indices: [Int], _ words: [TimedWord], ink: CodeScript.Ink, head: Bool = false) -> [CodeSegment] {
        var out: [CodeSegment] = []
        for (n, i) in indices.enumerated() {
            if n > 0 { out.append(CodeSegment(text: "_", ink: ink, head: head)) }
            out.append(CodeSegment(text: identifierOrText(words[i].text), ink: ink, word: i, head: head))
        }
        return out
    }

    private func identifierOrText(_ word: String) -> String {
        let id = CodeScript.identifier(word)
        return id.isEmpty ? word : id
    }

    /// `def luce_bianca(you):`, già scritta se il canto comincia subito; se no si scrive nell'introduzione.
    private func header(firstSung: Double?) -> CodeScript.Line {
        let parts: [(String, CodeScript.Ink)] = [("def ", .keyword), (name, .call), ("(", .punct), ("you", .param), ("):", .punct)]
        var chars: [Character] = [], inks: [CodeScript.Ink] = []
        for (text, ink) in parts { for c in text { chars.append(c); inks.append(ink) } }
        var reveal = Array(repeating: -1.0, count: chars.count)
        if let firstSung, firstSung >= 2.4 {
            let pace = 0.05
            let begin = max(0.3, firstSung - 0.9 - Double(chars.count) * pace)
            reveal = chars.indices.map { begin + Double($0) * pace }
        }
        return CodeScript.Line(number: 1, lead: 0, chars: chars, inks: inks, reveal: reveal, start: -1, lyric: nil)
    }

    // MARK: I tempi

    /// L'istante di ogni carattere di una riga cantata. Le lettere di una parola partono quando la parola comincia e si
    /// scrivono nei suoi primi quattro quinti (mai più piano di `slowestLetter`); i segni del codice subito dopo la
    /// parola prima, sempre prima di quella dopo; quelli in testa poco prima della prima parola, quelli in coda dopo
    /// l'ultima ma prima della riga dopo.
    private func timed(_ segments: [CodeSegment], line: TimedLine, next: Double?) -> ([Character], [CodeScript.Ink], [Double], Range<Int>?) {
        let words = line.words
        var times: [[Double]] = segments.map { Array(repeating: 0, count: $0.text.count) }
        // le parole
        var typedEnd: [Int: Double] = [:]
        for (s, segment) in segments.enumerated() {
            guard let w = segment.word else { continue }
            let n = max(1, segment.text.count)
            let step = min(Self.slowestLetter, Self.typingShare * max(0.05, words[w].duration) / Double(n))
            times[s] = (0..<segment.text.count).map { words[w].start + Double($0) * step }
            typedEnd[s] = times[s].last ?? words[w].start
        }
        let wordSegments = segments.indices.filter { segments[$0].word != nil }
        guard let firstWord = wordSegments.first, let lastWord = wordSegments.last else {
            return ([], [], [], nil)
        }
        let limit = next.map { $0 - 0.06 } ?? .infinity
        // in testa
        let leading = segments.indices.filter { $0 < firstWord }
        let leadCount = leading.reduce(0) { $0 + segments[$1].text.count }
        var k = 0
        for s in leading {
            for j in 0..<segments[s].text.count {
                times[s][j] = words[segments[firstWord].word!].start - Double(leadCount - k) * 0.03
                k += 1
            }
        }
        // in mezzo
        var s = firstWord + 1
        while s <= lastWord {
            guard segments[s].word == nil else { s += 1; continue }
            var e = s
            while e <= lastWord, segments[e].word == nil { e += 1 }
            let after = typedEnd[s - 1] ?? 0
            let before = times[e].first ?? after
            let count = (s..<e).reduce(0) { $0 + segments[$1].text.count }
            var j = 0
            for g in s..<e {
                for c in 0..<segments[g].text.count {
                    let t = min(after + Double(j + 1) * Self.gluePace, before - Double(count - j) * 0.003)
                    times[g][c] = max(after, t)
                    j += 1
                }
            }
            s = e
        }
        // in coda
        let lastTyped = typedEnd[lastWord] ?? 0
        var j = 0
        for g in segments.indices where g > lastWord {
            for c in 0..<segments[g].text.count {
                let t = lastTyped + Double(j + 1) * 0.04
                times[g][c] = max(lastTyped + Double(j + 1) * 0.002, min(t, limit))
                j += 1
            }
        }
        // tutto in fila, senza mai tornare indietro. Le parole non si anticipano mai, nemmeno nei duetti, dove la riga
        // dopo comincia prima che questa finisca: le due righe si scrivono insieme (prima le lettere finali venivano
        // tirate indietro fino a 0,7 s prima del canto)
        var chars: [Character] = [], inks: [CodeScript.Ink] = [], reveal: [Double] = []
        var headFrom: Int?, headTo: Int?
        var high = -Double.infinity
        for (g, segment) in segments.enumerated() {
            for (c, char) in segment.text.enumerated() {
                if segment.head { if headFrom == nil { headFrom = chars.count }; headTo = chars.count + 1 }
                let t = times[g][c]
                high = max(high, t)
                chars.append(char); inks.append(segment.ink); reveal.append(high)
            }
        }
        let head = headFrom.flatMap { from in headTo.map { from..<$0 } }
        return (chars, inks, reveal, head)
    }

    /// Una riga troppo lunga va a capo dentro la sua stringa, allineata dopo la parentesi:
    /// `i.wish(you, "right here, right now"` / `           "and forever")`.
    private func wrap(chars: [Character], inks: [CodeScript.Ink], reveal: [Double], lead: Int) -> [CodeScript.Line] {
        var out: [CodeScript.Line] = []
        var chars = chars, inks = inks, reveal = reveal
        var lead = lead, continued = false
        let paren = chars.firstIndex(of: "(").map { index in chars[..<index].reduce(1) { $0 + CodeScript.columns($1) } }
        while lead + chars.reduce(0, { $0 + CodeScript.columns($1) }) > maxColumns, out.count < 4 {
            // l'ultimo spazio dentro una stringa che sta nella riga, non troppo presto (in colonne: un carattere cinese,
            // giapponese, coreano o un'emoji ne occupa due)
            let room = maxColumns - lead
            var column = 0, at: [Int] = []
            for char in chars { at.append(column); column += CodeScript.columns(char) }
            let candidates = chars.indices.filter { at[$0] > room / 2 && at[$0] <= room && chars[$0] == " " && inks[$0] == .string }
            guard let cut = candidates.last else { break }
            var line = CodeScript.Line(number: 0, lead: lead, chars: Array(chars[..<cut]) + ["\""], inks: Array(inks[..<cut]) + [.string],
                                       reveal: Array(reveal[..<cut]) + [reveal[cut]], start: 0, lyric: nil)
            line.continued = continued
            out.append(line)
            let restChars: [Character] = ["\""] + Array(chars[(cut + 1)...])
            let restInks: [CodeScript.Ink] = [.string] + Array(inks[(cut + 1)...])
            let restReveal = [reveal[cut]] + Array(reveal[(cut + 1)...])
            if !continued { lead += paren ?? 4 }
            chars = restChars; inks = restInks; reveal = restReveal
            continued = true
        }
        var last = CodeScript.Line(number: 0, lead: lead, chars: chars, inks: inks, reveal: reveal, start: 0, lyric: nil)
        last.continued = continued
        out.append(last)
        return out
    }

    /// Quando il cursore arriva su ogni riga: poco prima che la riga cominci a scriversi (mezzo secondo, se c'è tempo:
    /// il cursore aspetta sulla riga nuova come nel video), sulle righe vuote un attimo dopo la fine della strofa.
    private mutating func placeStarts() {
        var previousEnd = lines.first.map { max(0, $0.end) } ?? 0
        var previousStart = -1.0
        for i in lines.indices.dropFirst() {
            if lines[i].chars.isEmpty {
                let next = lines[(i + 1)...].first(where: { !$0.chars.isEmpty })?.reveal.first ?? (previousEnd + 1)
                let start = max(previousStart + 0.01, previousEnd + min(0.45, max(0.08, (next - previousEnd) * 0.3)))
                lines[i].start = start
                previousStart = start
                continue
            }
            let first = lines[i].reveal.first ?? previousEnd
            var start = lines[i].continued ? first : min(first - 0.02, max(previousEnd + 0.12, first - 0.5))
            start = max(start, previousStart + 0.01)
            lines[i].start = start
            previousStart = start
            previousEnd = max(previousEnd, lines[i].end)
        }
    }

    // MARK: I suggerimenti

    static func distinctHeads(_ planned: [[CodeSegment]]) -> [String] {
        var seen: Set<String> = [], out: [String] = []
        for segments in planned {
            let head = segments.filter(\.head).map(\.text).joined()
            if !head.isEmpty, seen.insert(head).inserted { out.append(head) }
        }
        return out
    }

    /// Due nomi del brano vicini a `head`: prima quelli con la stessa iniziale.
    static func neighbours(of head: String, in heads: [String]) -> [String] {
        let others = heads.filter { $0 != head }
        let same = others.filter { $0.first == head.first }
        let rest = others.filter { $0.first != head.first }
        return Array((same + rest).prefix(2))
    }
}
