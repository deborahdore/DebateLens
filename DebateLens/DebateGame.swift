import Foundation
import Observation

// The moderator game, without its views: two candidates speak in turn, the user calls the fallacies, a reviewer checks the calls.
//
//   CandidateAgent  picks what a candidate says next. It can only pick a `Line`, a verbatim passage of that candidate's debates.
//   Reviewer        compares the user's call with the gold annotations. No model is involved.
//   DebateGame      runs the exchange and keeps the score.

/// One to a few consecutive sentences a candidate said, copied verbatim from a debate turn.
struct Line: Identifiable, Hashable {
    var debateId: String
    var turnId: Int
    var politician: String
    var start: Int      // offsets in the debate transcript, in Unicode scalars, like the annotations
    var end: Int
    var text: String
    var year: Int
    var date: String?
    var rebuts: Bool    // contains a component that attacks another one
    var id: String { "\(debateId)/\(start)" }
}

// MARK: - Reading the debates

/// Cuts a candidate's turns into lines that can be checked against the annotations.
enum LineReader {
    /// Passages aim for these lengths in turn. Annotated spans often cover several sentences, so without longer
    /// clean passages the length alone would tell which lines have a fallacy.
    static let targetWords = [10, 20, 14, 30], minWords = 6, maxWords = 80

    /// Presidential debates with fallacy annotations: the only ones where a call can be checked.
    static func isPlayable(_ s: DebateSummary) -> Bool { s.kind == "Presidential" && s.fallacies > 0 }

    static func playableDebates(of politician: String, in index: DebateIndex) -> [String] {
        index.debates.filter { isPlayable($0) && $0.participants.contains(politician) }.map(\.id)
    }

    /// In a few debates (1976-09-23, 2008-10-07, 2016-10-19) the annotations stop long before the end. After the last annotated
    /// fallacy "no annotation" doesn't mean "no fallacy", so nothing is read past that turn.
    static func lastAnnotatedTurn(in debate: Debate) -> Int { debate.fallacies.compactMap(\.turnId).max() ?? -1 }

    static func lines(of politician: String, in debate: Debate) -> [Line] {
        let last = lastAnnotatedTurn(in: debate)
        let spans = debate.fallacies.compactMap { f in f.start.flatMap { s in f.end.map { (start: s, end: $0) } } }
        return debate.turns.filter { $0.politician == politician && $0.id <= last }.flatMap { turn -> [Line] in
            // A few annotations run into the next speaker's turn; it is unclear who they judge, so what they touch is left out.
            let crossing = spans.filter { $0.start < turn.start && $0.end > turn.start || $0.start < turn.end && $0.end > turn.end }
            let inside = spans.filter { $0.start >= turn.start && $0.end <= turn.end }
            let comps = debate.components.filter { $0.turnId == turn.id }
            // Some interruptions are transcribed inside the turn ("… have to have. CROWLEY: Governor?"): from there on it may be someone else.
            let ownEnd = turn.text.range(of: "[A-Z]{3,}:", options: .regularExpression).map { turn.start + turn.text[..<$0.lowerBound].unicodeScalars.count } ?? turn.end
            return passages(of: turn, keepingWhole: inside).compactMap { p in
                // Brackets hold stage directions: "(Laughter)", "[crosstalk]".
                guard p.end <= ownEnd, (minWords...maxWords).contains(p.words), !p.text.contains(where: { "[(".contains($0) }), !crossing.contains(where: { $0.start < p.end && $0.end > p.start }) else { return nil }
                let own = comps.filter { $0.segments.contains { $0.start < p.end && $0.end > p.start } }
                // Greetings and "may I respond?" carry no claim or premise, and nothing to judge.
                guard !own.isEmpty else { return nil }
                return Line(debateId: debate.id, turnId: turn.id, politician: politician, start: p.start, end: p.end, text: p.text,
                            year: debate.year, date: debate.date, rebuts: own.contains { !$0.attacks.isEmpty })
            }
        }
    }

    /// Groups sentences until a passage has enough words, and never ends one inside an annotated span,
    /// so every fallacy is heard in full.
    private static func passages(of turn: Turn, keepingWhole spans: [(start: Int, end: Int)]) -> [(start: Int, end: Int, words: Int, text: String)] {
        let scalars = Array(turn.text.unicodeScalars)
        let starts = sentenceStarts(scalars) + [scalars.count]
        var out: [(start: Int, end: Int, words: Int, text: String)] = []
        var from = 0
        var target = targetWords[turn.id % targetWords.count]
        for next in starts.dropFirst() {
            let cut = turn.start + next
            if next < scalars.count && spans.contains(where: { $0.start < cut && $0.end > cut }) { continue }
            var to = next
            while to > from, scalars[to - 1].properties.isWhitespace { to -= 1 }
            let text = string(scalars[from..<to])
            let words = wordCount(text)
            if words < target && next < scalars.count { continue }
            if words > 0 { out.append((turn.start + from, turn.start + to, words, text)) }
            from = next
            target = targetWords[(turn.id + out.count) % targetWords.count]
        }
        // A short tail ("I will not.") goes with what came before it.
        if out.count > 1, out[out.count - 1].words < targetWords[0], out[out.count - 2].words + out[out.count - 1].words <= maxWords {
            let tail = out.removeLast(), previous = out.removeLast()
            out.append((previous.start, tail.end, previous.words + tail.words, string(scalars[(previous.start - turn.start)..<(tail.end - turn.start)])))
        }
        return out
    }

    private static let abbreviations: Set<String> = ["mr", "mrs", "ms", "dr", "sen", "gov", "gen", "st", "jr", "sr", "vs", "no", "rep", "lt", "col", "prof", "rev"]

    /// Offsets where a sentence begins: after . ! ? (and closing quotes), whitespace, then a capital, digit or opening quote.
    static func sentenceStarts(_ s: [Unicode.Scalar]) -> [Int] {
        var starts = [0], i = 0
        while i < s.count {
            defer { i += 1 }
            guard ".!?".unicodeScalars.contains(s[i]) else { continue }
            var j = i + 1
            while j < s.count, ".!?\"'”’)]".unicodeScalars.contains(s[j]) { j += 1 }
            guard j < s.count, s[j].properties.isWhitespace else { continue }
            if s[i] == "." && j == i + 1 {
                var w = i
                while w > 0, s[w - 1].properties.isAlphabetic || s[w - 1] == "." { w -= 1 }
                let word = string(s[w..<i]).lowercased()
                // "Mr. Nixon", "John F. Kennedy", "U.S. Senate"; "… and I. We …" is rare enough to lose.
                if abbreviations.contains(word) || word.count == 1 || word.contains(".") { continue }
            }
            while j < s.count, s[j].properties.isWhitespace { j += 1 }
            if j < s.count, s[j].properties.isUppercase || s[j].properties.numericType != nil || "\"“‘'([$".unicodeScalars.contains(s[j]) { starts.append(j) }
        }
        return starts
    }

    static func string(_ s: ArraySlice<Unicode.Scalar>) -> String { var v = String.UnicodeScalarView(); v.append(contentsOf: s); return String(v) }
    static func wordCount(_ t: String) -> Int { t.split(whereSeparator: \.isWhitespace).filter { $0.contains(where: \.isLetter) }.count }
}

// MARK: - Topics

struct GameTopic: Identifiable, Hashable {
    var name: String
    var words: String
    var id: String { name }
    /// In the middle of a sentence; Social Security keeps its capitals.
    var sentenceName: String { name == "Social Security" ? name : name.lowercased() }

    static let all = [
        GameTopic(name: "Taxes", words: "tax revenue deduction irs loophole"),
        GameTopic(name: "Jobs", words: "job unemployment employment worker wage factory"),
        GameTopic(name: "The economy", words: "economy economic inflation recession growth deficit"),
        GameTopic(name: "Health care", words: "health medicare medicaid insurance doctor hospital obamacare"),
        GameTopic(name: "War and peace", words: "war troop military peace soldier defense weapon"),
        GameTopic(name: "Education", words: "education school teacher college student"),
        GameTopic(name: "Crime", words: "crime criminal gun police prison drug"),
        GameTopic(name: "Energy", words: "energy oil coal gas climate environment"),
        GameTopic(name: "Social Security", words: "social retirement pension elderly senior benefit"),
        GameTopic(name: "Foreign policy", words: "foreign russia soviet china iran iraq israel nato ally"),
    ]
}

/// Lower-cased, lightly stemmed content words, shared by topics, questions and lines.
enum Words {
    /// "bill" is here because "the health care bill" doesn't call on Bill Clinton.
    static let stop: Set<String> = Set("""
    a about above after again against all also am an and any are as at be because been before being below between both but by can could did do does doing down during each even every few for from further \
    get go going gonna got had has have having he her here hers him his how i if in into is it its just know let like look lot make many may me might more most much must my need new no nor not now of off on \
    once one only or other our out over own people president governor senator secretary mr mrs vice congressman question answer minute minutes really right said same say saying says see she should so some \
    create raise improve fix handle support believe explain happen trust change help stand feel want done yes please continue use kind position deal reduce appoint view opinion bill \
    ever early build stop start favor best argument leave first keep bring put back away \
    still such take talk talking discuss tell than thank that the their them then there these they thing things think this those through time to too two under until up us very want was way we well were what when where which while who whom \
    why will with would year years you your yours don doesn didn won isn aren wasn weren couldn wouldn shouldn ve ll re im thats candidate respond response plan opponent policy care something anything everything nothing america american americans country states united
    """.split(whereSeparator: \.isWhitespace).map(String.init))

    static func stem(_ w: String) -> String {
        var one = singular(w)
        if let suffix = ["ment", "ism", "ist"].first(where: { one.count > $0.count + 4 && one.hasSuffix($0) }) { one.removeLast(suffix.count) }
        if one.count > 4, one.hasSuffix("e") { one.removeLast() }     // "trade" like "trading"
        return one
    }

    private static func singular(_ w: String) -> String {
        if w.count > 4, w.hasSuffix("ies") { return w.dropLast(3) + "y" }
        if w.count > 5, w.hasSuffix("ing") { return String(w.dropLast(3)) }
        if w.count > 4, w.hasSuffix("ed") { return String(w.dropLast(2)) }
        if w.count > 4, w.hasSuffix("xes") || w.hasSuffix("sses") || w.hasSuffix("ches") { return String(w.dropLast(2)) }
        if w.count > 3, w.hasSuffix("s"), !w.hasSuffix("ss"), !w.hasSuffix("us"), !w.hasSuffix("is") { return String(w.dropLast()) }
        return w
    }

    static func content(_ text: String) -> [String] {
        text.lowercased().replacing("e-mail", with: "email").split { !$0.isLetter }.map(String.init).filter { $0.count > 1 && !stop.contains($0) }.map(stem).filter { !stop.contains($0) }
    }
}

// MARK: - Candidate agent

/// Speaks for one candidate. It has read all their playable debates and answers with one of their own lines.
struct CandidateAgent {
    let politician: Politician
    let lines: [Line]
    private let words: [String: Set<String>]    // by line id
    private let weight: [String: Double]        // rarer words count more

    init(politician: Politician, debates: [Debate]) {
        self.politician = politician
        lines = debates.flatMap { LineReader.lines(of: politician.id, in: $0) }
        words = Dictionary(uniqueKeysWithValues: lines.map { ($0.id, Set(Words.content($0.text))) })
        var df: [String: Int] = [:]
        for w in words.values.joined() { df[w, default: 0] += 1 }
        let n = Double(lines.count)
        weight = df.mapValues { log((n + 1) / Double($0)) }
    }

    func lineCount(for word: String) -> Int { words.values.count { $0.contains(word) } }

    func mentions(_ topic: Set<String>, _ line: Line) -> Bool { !(words[line.id] ?? []).isDisjoint(with: topic) }

    /// The lines that fit best now: on the topic, picking up the opponent's words, and rebuttals before the rest.
    /// `length` is the number of words wanted; it is drawn by the game so that long and short lines are equally suspicious.
    func shortlist(from pool: [Line], topic: Set<String>, replyingTo last: Line?, length target: Int, count: Int, using rng: inout some RandomNumberGenerator) -> [Line] {
        let heard = Set(last.map { Words.content($0.text) } ?? [])
        var scored: [(line: Line, score: Double)] = []
        for line in pool {
            let own = words[line.id] ?? []
            let length = max(own.reduce(0) { $0 + pow(weight[$1] ?? 0, 2) }.squareRoot(), 1)
            func overlap(_ other: Set<String>) -> Double { own.intersection(other).reduce(0) { $0 + (weight[$1] ?? 0) } / length }
            let fit = abs(log(Double(max(LineReader.wordCount(line.text), 1)) / Double(target)))
            scored.append((line, overlap(topic) + 0.6 * overlap(heard) + (last != nil && line.rebuts ? 0.15 : 0) - 0.6 * fit + Double.random(in: 0..<0.35, using: &rng)))
        }
        return scored.sorted { $0.score > $1.score }.prefix(count).map(\.line)
    }

    private var years: [Int] { Set(lines.map(\.year)).sorted() }

    var instructions: String {
        "You are playing \(politician.name) (\(politician.partyName)) in a televised debate, as they spoke in \(years.map(String.init).joined(separator: ", ")). You can only use sentences \(politician.name) really said. You are given a numbered list of them. Pick the one \(politician.name) would say next: it should answer the moderator or hit back at the opponent. Reply with its number only."
    }

    func prompt(question: String?, opponent: Politician, last: Line?, options: [Line]) -> String {
        var parts: [String] = []
        if let question { parts.append("The moderator asked: \"\(question)\"") }
        if let last { parts.append("\(opponent.name) just said: \"\(last.text)\"") }
        parts.append("Your sentences:\n" + options.enumerated().map { "\($0 + 1). \($1.text)" }.joined(separator: "\n"))
        parts.append("Number of the sentence you say next:")
        return parts.joined(separator: "\n\n")
    }

    /// The first number in the model's reply, if it is one of the options.
    static func choice(in reply: String, count: Int) -> Int? {
        guard let n = reply.split(whereSeparator: { !("0"..."9").contains($0) }).first.flatMap({ Int($0) }), (1...count).contains(n) else { return nil }
        return n - 1
    }
}

// MARK: - Reviewer

enum Call: Hashable {
    case fallacy(category: String?)     // nil: the user says there is one but not which
    case clean
}

struct Verdict: Hashable {
    enum Outcome { case caught, falseAlarm, missed, rightlyPassed }
    var outcome: Outcome
    var named: String?          // the category the user gave
    var fallacies: [Fallacy]    // the gold annotations on the line
    var isCorrect: Bool { outcome == .caught || outcome == .rightlyPassed }
    var namedCorrectly: Bool { named != nil && fallacies.contains { $0.category == named } }
}

/// Checks a call against the gold annotations of the debate the line comes from.
struct Reviewer {
    let debates: [String: Debate]

    /// Annotated fallacies whose span shares at least one letter with the line.
    func gold(for line: Line) -> [Fallacy] {
        (debates[line.debateId]?.fallacies ?? []).filter { Self.quote(of: $0, in: line)?.contains(where: \.isLetter) == true }
    }

    /// Where a fallacy sits inside the line, in scalars from its start. Some annotations start or stop inside a word, or take in
    /// the first word of the next sentence; a word belongs to the fallacy when at least half of it is annotated.
    static func range(of f: Fallacy, in line: Line) -> Range<Int>? {
        guard let s = f.start, let e = f.end, max(s, line.start) < min(e, line.end) else { return nil }
        let text = Array(line.text.unicodeScalars)
        var lo = max(s - line.start, 0), hi = min(e - line.start, text.count)
        func inWord(_ i: Int) -> Bool { i > 0 && i < text.count && isWord(text[i - 1]) && isWord(text[i]) }
        func word(at i: Int) -> Range<Int> {
            var a = i, b = i
            while inWord(a) { a -= 1 }
            while inWord(b) { b += 1 }
            return a..<b
        }
        let whole = lo..<hi
        if inWord(lo) { let w = word(at: lo); lo = 2 * (min(w.upperBound, whole.upperBound) - lo) >= w.count ? w.lowerBound : w.upperBound }
        if inWord(hi) { let w = word(at: hi); hi = 2 * (hi - max(w.lowerBound, whole.lowerBound)) >= w.count ? w.upperBound : w.lowerBound }
        if let next = LineReader.sentenceStarts(text).last(where: { $0 > lo && $0 < hi }), !text[next..<hi].contains(where: \.properties.isWhitespace),
           hi < text.count, !".!?".unicodeScalars.contains(text[hi]), !".!?".unicodeScalars.contains(text[hi - 1]) { hi = next }
        while lo < hi, text[hi - 1].properties.isWhitespace { hi -= 1 }
        while lo < hi, text[lo].properties.isWhitespace || ".,;:!?".unicodeScalars.contains(text[lo]) { lo += 1 }
        return lo < hi ? lo..<hi : nil
    }

    private static func isWord(_ s: Unicode.Scalar) -> Bool { s.properties.isAlphabetic || s.properties.numericType != nil || s == "'" || s == "’" }

    /// The annotated words, as they appear in the line.
    static func quote(of f: Fallacy, in line: Line) -> String? {
        range(of: f, in: line).map { LineReader.string(Array(line.text.unicodeScalars)[$0]) }
    }

    func review(_ call: Call, on line: Line) -> Verdict {
        let fallacies = gold(for: line)
        switch call {
        case .fallacy(let category): return Verdict(outcome: fallacies.isEmpty ? .falseAlarm : .caught, named: category, fallacies: fallacies)
        case .clean: return Verdict(outcome: fallacies.isEmpty ? .rightlyPassed : .missed, named: nil, fallacies: fallacies)
        }
    }
}

// MARK: - Game

struct GameMessage: Identifiable {
    /// Said under a line that doesn't answer the question.
    enum Aside { case near, offTopic, exhausted }
    enum Body {
        case moderator(String)
        case candidate(Line, aside: Aside?)
        case verdict(Verdict, on: Line)
    }
    let id: Int
    let body: Body
}

@MainActor @Observable
final class DebateGame {
    enum Phase: Equatable { case open, choosing, awaitingCall, finished }

    /// Asks a language model to pick among numbered lines; returns its raw reply, or nil when there is no model.
    typealias Model = @MainActor (_ instructions: String, _ prompt: String) async -> String?

    /// How often the game asks for a line with an annotated fallacy. In the debates it is rarer, which would make "no fallacy" a winning habit.
    /// Topics where a candidate has few fallacies pull the share down, so it asks more often after a clean stretch.
    private var fallacyShare: Double { spoken >= 2 && Double(fallaciesSpoken) < 0.35 * Double(spoken) ? 0.8 : 0.5 }

    /// How long a candidate waits for the model before speaking without it.
    private let patience: Duration

    let agents: [CandidateAgent]
    let reviewer: Reviewer
    let length: Int

    private(set) var messages: [GameMessage] = []
    private(set) var phase = Phase.open
    private(set) var verdicts: [(line: Line, verdict: Verdict)] = []
    private(set) var spoken = 0

    @ObservationIgnored private let model: Model?
    @ObservationIgnored private var rng: any RandomNumberGenerator
    @ObservationIgnored private var fallacious: [Set<String>]     // line ids, by agent
    @ObservationIgnored private var said = Set<String>()          // texts, since some passages are transcribed twice
    @ObservationIgnored private var topics: [[Set<String>]] = [[], []]   // by agent, most specific words first; one may run out of lines on them
    @ObservationIgnored private var question: String?
    @ObservationIgnored private var answers = 0                   // to the current question
    @ObservationIgnored private var fallaciesSpoken = 0
    @ObservationIgnored private var modelRunning = false
    @ObservationIgnored private var lastLine: Line?

    init(agents: [CandidateAgent], debates: [Debate], length: Int, model: Model? = nil, patience: Duration = .seconds(20), rng: any RandomNumberGenerator = SystemRandomNumberGenerator()) {
        self.agents = agents
        self.length = length
        self.model = model
        self.patience = patience
        self.rng = rng
        let reviewer = Reviewer(debates: Dictionary(debates.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a }))
        self.reviewer = reviewer
        fallacious = agents.map { a in Set(a.lines.filter { !reviewer.gold(for: $0).isEmpty }.map(\.id)) }
    }

    private var next = 0
    var nextSpeaker: Politician { agents[next].politician }
    /// What the next candidate replies to; nothing when a question gives the floor to the same one again.
    private var opponentLine: Line? { lastLine?.politician == nextSpeaker.id ? nil : lastLine }
    var correct: Int { verdicts.filter(\.verdict.isCorrect).count }
    var named: Int { verdicts.filter(\.verdict.namedCorrectly).count }
    /// One point per correct call, one more for naming the right type, one less for a false alarm: otherwise calling
    /// everything an Appeal to Emotion, by far the most common type, pays as much as listening.
    var score: Int { max(0, correct + named - verdicts.filter { $0.verdict.outcome == .falseAlarm }.count) }
    var fallaciesHeard: Int { verdicts.filter { !$0.verdict.fallacies.isEmpty }.count }
    var bestScore: Int { verdicts.count + fallaciesHeard }

    /// Gives the floor to the next candidate, or to the one the question names. Without a question they go on with the same topic.
    func giveFloor(question text: String = "", topic preset: GameTopic? = nil) async {
        guard phase == .open else { return }
        phase = .choosing
        let asked = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !asked.isEmpty {
            post(.moderator(asked))
            question = asked
            answers = 0
            let words = topicWords(for: asked, preset: preset)
            topics = [words, words]
            if let i = addressee(of: asked) { next = i }
        }
        let i = next
        guard let (options, aside) = options(for: i) else { finish(); return }
        var line = options[0]
        if options.count > 1 {
            let agent = agents[i]
            // Each candidate answers a question once; after that they go on with each other.
            let reply = await askModel(agent.instructions, agent.prompt(question: answers < 2 ? question : nil, opponent: agents[1 - i].politician, last: opponentLine, options: options))
            guard phase == .choosing else { return }    // ended while the model was thinking
            if let reply, let n = CandidateAgent.choice(in: reply, count: options.count) { line = options[n] }
        }
        said.insert(line.text)
        answers += 1
        if fallacious[i].contains(line.id) { fallaciesSpoken += 1 }
        lastLine = line
        spoken += 1
        next = 1 - i
        post(.candidate(line, aside: aside))
        phase = .awaitingCall
    }

    /// The model's reply, or nil when there is no model, it is still busy with an earlier turn, or it takes too long.
    private func askModel(_ instructions: String, _ prompt: String) async -> String? {
        guard let model, !modelRunning else { return nil }
        modelRunning = true
        let (replies, feed) = AsyncStream.makeStream(of: String?.self)
        Task { feed.yield(await model(instructions, prompt)); modelRunning = false }
        let timeout = Task { try? await Task.sleep(for: patience); feed.yield(nil) }
        defer { timeout.cancel() }
        for await reply in replies { return reply }
        return nil
    }

    func call(_ call: Call) {
        guard phase == .awaitingCall, let line = lastLine else { return }
        let verdict = reviewer.review(call, on: line)
        verdicts.append((line, verdict))
        post(.verdict(verdict, on: line))
        phase = spoken >= length ? .finished : .open
    }

    func finish() { phase = .finished }

    private func post(_ body: GameMessage.Body) { messages.append(GameMessage(id: messages.count, body: body)) }

    /// The candidate a question names first: "Mr. Trump, was Secretary Clinton right?" is for Trump.
    private func addressee(of question: String) -> Int? {
        let names = agents.map { Set(Words.content($0.politician.name)) }
        return Words.content(question).lazy.compactMap { w in [0, 1].first { names[$0].contains(w) && !names[1 - $0].contains(w) } }.first
    }

    /// Words to look for, most specific first: the rarest word of the question that either candidate ever said, any of its words,
    /// then the topics it touches. "Iran" must not be answered with any other country as long as there is a line on Iran.
    private func topicWords(for question: String, preset: GameTopic?) -> [Set<String>] {
        if let preset { return [Set(Words.content(preset.words))] }
        let asked = Set(Words.content(question)).subtracting(agents.flatMap { Words.content($0.politician.name) })
        guard !asked.isEmpty else { return [] }
        let uses = asked.map { w in (word: w, count: agents.reduce(0) { $0 + $1.lineCount(for: w) }) }.filter { $0.count > 0 }
        let key = uses.min { ($0.count, $0.word) < ($1.count, $1.word) }.map { Set([$0.word]) }
        // The topic names stay out of it: "policy" or "security" alone doesn't mean Foreign policy or Social Security.
        let topics = GameTopic.all.map { Words.content($0.words) }.filter { !asked.isDisjoint(with: $0) }.reduce(asked) { $0.union($1) }
        return [key ?? asked, asked, topics]
    }

    /// Up to six lines for the agent to choose from, all with or all without a fallacy so that its choice can't unbalance the game.
    private func options(for i: Int) -> (lines: [Line], aside: GameMessage.Aside?)? {
        let agent = agents[i]
        let left = agent.lines.filter { !said.contains($0.text) }
        guard !left.isEmpty else { return nil }
        let bad = left.filter { fallacious[i].contains($0.id) }, good = left.filter { !fallacious[i].contains($0.id) }
        let wanted = Double.random(in: 0..<1, using: &rng) < fallacyShare ? [bad, good] : [good, bad]
        var pool = wanted.first { !$0.isEmpty } ?? left
        var aside: GameMessage.Aside?
        // Staying on topic comes before the wish for a fallacy: if only off-topic lines had one, changing the subject would give them away.
        // Both answer the question itself; after that the exchange may move on within its topic.
        if answers >= 2 { topics[i] = topics[i].suffix(1) }
        while let words = topics[i].first {
            if let found = wanted.map({ $0.filter { agent.mentions(words, $0) } }).first(where: { !$0.isEmpty }) { pool = found; break }
            topics[i].removeFirst()     // they are not expected to come back to it, so the aside shows once
            aside = !topics[i].isEmpty ? .near : answers < 2 ? .offTopic : .exhausted
        }
        let length = (bad.isEmpty ? left : bad).randomElement(using: &rng).map { LineReader.wordCount($0.text) } ?? 20
        let topic = topics[i].reduce(Set()) { $0.union($1) }
        return (agent.shortlist(from: pool, topic: topic, replyingTo: opponentLine, length: length, count: 6, using: &rng), aside)
    }
}
