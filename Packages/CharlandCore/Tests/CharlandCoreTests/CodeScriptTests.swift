import Foundation
import Testing
@testable import CharlandCore

/// Testo inventato, coi tempi delle parole: nessun testo di canzoni vere nelle prove.
private let tagged = """
[00:01.00]<00:01.00>I <00:01.30>wish <00:01.80>you <00:02.20>were <00:02.50>near <00:03.00>tonight
[00:04.00]<00:04.00>Wake <00:04.40>up <00:04.70>in <00:04.90>the <00:05.10>quiet <00:05.80>morning
[00:07.00]<00:07.00>If <00:07.30>it's <00:07.60>late <00:08.00>to <00:08.20>call <00:08.60>you
[00:09.50]<00:09.50>I <00:09.70>don't <00:10.00>need <00:10.40>the <00:10.60>light
[00:12.00]<00:12.00>Oh <00:12.60>oh
[00:14.00]<00:14.00>Paper <00:14.60>moons
[00:16.00]<00:16.00>Hold <00:16.40>me <00:16.80>close <00:17.30>again
"""

private let italian = """
[00:01.20] Resta ancora un minuto qui
[00:04.70] la città si spegne piano
[00:08.20] e io conto le finestre accese
[00:11.90] come stelle a portata di mano
[00:19.60] Luce bianca sopra i tetti
[00:23.60] portami dove non fa rumore
"""

/// Un duetto inventato: la seconda voce attacca mentre la prima canta ancora.
private let duet = """
[00:01.00]<00:01.00>I <00:01.30>love <00:01.80>you <00:02.30>so <00:02.80>much
[00:01.50]<00:01.50>Stay <00:01.90>with <00:02.20>me
[00:04.00]<00:04.00>Paper <00:04.60>moons
"""

private func script(_ text: String = tagged, title: String = "Paper Moons", columns: Int = 50) -> (CodeScript, Lyrics) {
    let lyrics = LRC.parse(text, trackDuration: 40)
    return (CodeScript.make(lyrics, title: title, maxColumns: columns), lyrics)
}

/// Dove sta ogni parola di una riga cantata nelle righe di codice che le appartengono: (riga di codice, colonna).
/// Ogni parola si cerca dopo quella prima, così l'ordine conta.
private func places(_ s: CodeScript, _ lyrics: Lyrics, line index: Int) -> [(line: Int, column: Int)]? {
    let rows = s.lines.indices.filter { s.lines[$0].lyric == index }
    var out: [(Int, Int)] = []
    var row = 0, from = 0
    for word in lyrics.lines[index].words {
        let forms = [word.text, CodeScript.identifier(word.text), String(word.text.dropLast())].filter { !$0.isEmpty }
        var found: (Int, Int)?
        while row < rows.count, found == nil {
            let chars = s.lines[rows[row]].chars
            for form in forms {
                let target = Array(form)
                guard target.count <= chars.count else { continue }
                var c = from
                while c + target.count <= chars.count {
                    if Array(chars[c..<(c + target.count)]) == target { found = (rows[row], c); break }
                    c += 1
                }
                if found != nil { break }
            }
            if found == nil { row += 1; from = 0 }
        }
        guard let place = found else { return nil }
        out.append(place)
        from = place.1 + max(1, CodeScript.identifier(word.text).count)
    }
    return out
}

@Test func theSongBecomesCodeLineByLine() {
    let (s, _) = script()
    let texts = s.lines.map { String(repeating: " ", count: $0.lead) + $0.text }
    #expect(texts[0] == "def paper_moons(you):")
    #expect(texts[1] == "    i.wish(you, \"were near tonight\")")
    #expect(texts[2] == "    wake_up(\"in the quiet morning\")")
    #expect(texts[3] == "    if its_late(\"to call\", you):")
    // il blocco aperto fa rientrare la riga dopo
    #expect(texts[4] == "        i.dont_need(\"the light\")")
    #expect(texts.contains("    # Oh oh..."))
    #expect(texts.contains("    paper = \"moons\""))
    #expect(texts.last == "    return hold(me, \"close again\")")
    #expect(s.file == "paper_moons.py")
}

@Test func aNegationGetsTheRedMarkWhenTheLineIsDone() {
    let (s, _) = script()
    let line = s.lines.first { $0.text.contains("dont_need") }!
    #expect(line.error == "AssertionError: False")
    #expect(line.errorAt > line.end)
}

@Test func noWordIsLostAndTheOrderStays() {
    for text in [tagged, italian] {
        let (s, lyrics) = script(text)
        for i in lyrics.lines.indices {
            #expect(places(s, lyrics, line: i) != nil, "parola persa nella riga \(i): \(lyrics.lines[i].text)")
        }
    }
}

@Test func aWordBeginsExactlyWhenItIsSung() {
    // anche nel duetto: le parole della prima voce non si anticipano per far posto alla seconda
    for text in [tagged, italian, duet] {
        let (s, lyrics) = script(text)
        for i in lyrics.lines.indices {
            guard let spots = places(s, lyrics, line: i) else { Issue.record("riga \(i)"); continue }
            let words = lyrics.lines[i].words
            for (w, word) in words.enumerated() {
                let (row, column) = spots[w]
                let line = s.lines[row]
                // al suo inizio la parola c'è già, un attimo prima no
                #expect(line.visible(at: word.start) > column, "«\(word.text)» non comincia a \(word.start)")
                #expect(line.visible(at: word.start - 0.002) <= column, "«\(word.text)» comincia prima di essere cantata")
                // e la parola dopo non è ancora cominciata
                if w + 1 < words.count, words[w + 1].start > word.start + 0.01 {
                    let next = spots[w + 1]
                    #expect(s.lines[next.line].visible(at: word.start) <= next.column, "«\(words[w + 1].text)» comincia troppo presto")
                }
                // ed è tutta scritta prima che finisca di cantarla (le note tenute non si scrivono al rallentatore)
                let length = max(1, CodeScript.identifier(word.text).count)
                #expect(line.visible(at: word.start + max(word.duration, 0.05)) >= column + length - 1)
            }
        }
    }
}

@Test func goingBackShowsTheSameCode() {
    let (a, _) = script()
    let (b, _) = script()
    #expect(a == b)
    // quello che si vede cresce col tempo e solo col tempo: tornare indietro riporta lo stesso stato
    var previous = Array(repeating: 0, count: a.lines.count)
    var previousLine = 0
    for step in 0...400 {
        let t = Double(step) * 0.05
        let now = a.lines.map { $0.visible(at: t) }
        #expect(zip(now, previous).allSatisfy { $0 >= $1 })
        #expect(a.line(at: t) >= previousLine)
        previous = now; previousLine = a.line(at: t)
    }
    #expect(a.lines.map { $0.visible(at: 9.73) } == b.lines.map { $0.visible(at: 9.73) })
}

@Test func theCursorWaitsOnTheNewLineBeforeTheWords() {
    let (s, lyrics) = script()
    for i in lyrics.lines.indices {
        let row = s.lines.firstIndex { $0.lyric == i }!
        let first = lyrics.lines[i].words[0].start
        #expect(s.lines[row].start <= first)
        // mezzo secondo prima dei segni in testa (`return `, `with `), che si scrivono appena prima della parola
        #expect(s.lines[row].start >= first - 0.5 - 0.03 * 8)
        #expect(s.line(at: first) >= row)
    }
}

@Test func italianLinesReadAsCode() {
    let (s, _) = script(italian, title: "Luce bianca (Live)")
    let texts = s.lines.map(\.text)
    #expect(texts[0] == "def luce_bianca(you):")
    #expect(texts.contains("resta_ancora(\"un minuto qui\")"))
    #expect(texts.contains("la_città = \"si spegne piano\""))
    #expect(texts.contains("e io.conto(\"le finestre accese\")"))
    #expect(texts.last == "return portami(\"dove non fa rumore\")")
}

@Test func aLongLineWrapsInsideItsString() {
    let long = "[00:02.00] I keep the window open for the summer rain and every little thing it carries home\n[00:09.00] Paper moons"
    let (s, lyrics) = script(long, columns: 44)
    let rows = s.lines.filter { $0.lyric == 0 }
    #expect(rows.count >= 2)
    for row in rows { #expect(row.lead + row.chars.count <= 44 || row.chars.firstIndex(of: "\"") == nil) }
    #expect(rows.dropFirst().allSatisfy { $0.continued })
    #expect(places(s, lyrics, line: 0) != nil)
}

@Test func estimatedTimesAreTypedTheSameWay() {
    let (s, lyrics) = script(italian)
    #expect(!s.wordsReal)
    let row = s.lines.firstIndex { $0.lyric == 0 }!
    let first = lyrics.lines[0].words[0]
    #expect(s.lines[row].visible(at: first.start) >= 1)
    #expect(s.lines[row].visible(at: first.start - 0.01) == 0)
}

@Test func suggestionsComeWhileANameIsTyped() {
    let lines = (0..<9).map { i in
        let t = Double(i) * 4 + 1
        return String(format: "[00:%02d.00]<00:%02d.00>Wandering <00:%02d.90>slowly <00:%02d.60>through <00:%02d.00>the <00:%02d.40>city", Int(t), Int(t), Int(t), Int(t) + 1, Int(t) + 2, Int(t) + 2)
    }.joined(separator: "\n")
    let (s, _) = script(lines)
    let suggested = s.lines.compactMap(\.suggest)
    #expect(!suggested.isEmpty)
    for suggest in suggested {
        #expect(suggest.options.first == "wandering_slowly")
        #expect(suggest.to > suggest.from)
    }
}


@Test func wideCharactersWrapByTheirRealWidth() {
    // testo inventato: ogni carattere giapponese occupa due colonne, come in un editor
    let long = "[00:02.00] I wish 東京の 夜は 静かで 星が 見える 窓の 外に ずっと\n[00:09.00] Paper moons"
    let (s, lyrics) = script(long, columns: 30)
    let rows = s.lines.filter { $0.lyric == 0 }
    #expect(rows.count >= 2)
    for row in rows {
        let columns = row.lead + row.chars.reduce(0) { $0 + CodeScript.columns($1) }
        #expect(columns <= 31, "\(String(row.chars)) occupa \(columns) colonne")
    }
    #expect(CodeScript.columns("東") == 2 && CodeScript.columns("a") == 1 && CodeScript.columns("🌙") == 2)
    #expect(places(s, lyrics, line: 0) != nil)
}
