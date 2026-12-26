import SwiftUI

/// The moderator game: pick two candidates, then call their fallacies.
struct ModeratorView: View {
    @State private var game: DebateGame?

    var body: some View {
        if let game {
            DebateChatView(game: game) { self.game = nil }
        } else {
            GameSetupView { game = $0 }
        }
    }
}

// MARK: - Setup

struct GameSetupView: View {
    @Environment(DataStore.self) private var store
    @Environment(Summarizer.self) private var summarizer
    @AppStorage(Summarizer.readyKey) private var modelReady = false
    @AppStorage("gameUsesModel") private var useModel = true
    @AppStorage("gameFirst") private var first = "donald-trump"
    @AppStorage("gameSecond") private var second = "hillary-clinton"
    @AppStorage("gameLength") private var length = 10
    @State private var preparing = false
    var onStart: (DebateGame) -> Void

    private var candidates: [Politician] { store.politicians.filter { !LineReader.playableDebates(of: $0.id, in: store.index).isEmpty } }
    private var unavailable: [Politician] {
        let presidential = Set(store.summaries.filter { $0.kind == "Presidential" }.flatMap(\.participants))
        return store.politicians.filter { presidential.contains($0.id) && LineReader.playableDebates(of: $0.id, in: store.index).isEmpty }
    }

    /// The stored choices may name nobody who can play, or the same candidate twice.
    private var canStart: Bool { candidates.count { $0.id == first || $0.id == second } == 2 }

    private var candidatesNote: String {
        let note = "Presidential candidates from debates with fallacy annotations."
        guard !unavailable.isEmpty else { return note }
        return note + " Not available, because no presidential debate of theirs is annotated: \(unavailable.map(\.name).joined(separator: ", "))."
    }

    var body: some View {
        List {
            Section {
                Text("You moderate. Two candidates debate with sentences they really said. After each one, say whether you heard a fallacy; the reviewer checks your call against the expert annotations. A right call is worth a point, naming the right type of fallacy one more, and a false alarm costs one. The annotators made judgement calls too: you may disagree with some.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            Section {
                candidatePicker("First candidate", selection: $first, other: second)
                candidatePicker("Second candidate", selection: $second, other: first)
            } header: {
                Text("Candidates")
            } footer: {
                Text(candidatesNote)
            }
            Section {
                Picker("Statements", selection: $length) { ForEach([6, 10, 16], id: \.self) { Text("\($0)").tag($0) } }
                    .pickerStyle(.segmented)
            } header: { Text("Statements to judge") }
            if modelReady {
                Section {
                    Toggle("Candidates think with \(summarizer.model.name)", isOn: $useModel)
                } footer: {
                    Text("The model on your device picks which real sentence each candidate says next. It takes a few seconds per turn. Without it, the sentence closest to the topic and to the opponent's words is used.")
                }
            }
            Section {
                Button { Task { await start() } } label: {
                    HStack {
                        Spacer()
                        if preparing { ProgressView() } else { Text("Start the debate").fontWeight(.semibold) }
                        Spacer()
                    }
                }
                .disabled(preparing || !canStart)
            }
        }
        .navigationTitle("Moderate")
    }

    private func candidatePicker(_ title: String, selection: Binding<String>, other: String) -> some View {
        Picker(title, selection: selection) {
            ForEach(candidates.filter { $0.id != other }) { p in Text("\(p.name) · \(years(of: p))").tag(p.id) }
        }
    }

    /// Only the years they can be heard in: Bush also debated in 1984, but for vice president.
    private func years(of p: Politician) -> String {
        Set(LineReader.playableDebates(of: p.id, in: store.index).compactMap { store.summary($0)?.year }).sorted().map(String.init).joined(separator: ", ")
    }

    private func start() async {
        guard let a = store.politician(first), let b = store.politician(second) else { return }
        preparing = true
        defer { preparing = false }
        var ids = LineReader.playableDebates(of: a.id, in: store.index)
        ids += LineReader.playableDebates(of: b.id, in: store.index).filter { !ids.contains($0) }
        let debates = await store.load(ids)
        let agents = await Task.detached(priority: .userInitiated) {
            [a, b].map { p in CandidateAgent(politician: p, debates: debates.filter { $0.participants.contains(p.id) }) }
        }.value
        var model: DebateGame.Model?
        if modelReady && useModel {
            let summarizer = summarizer
            model = { await summarizer.shortReply(instructions: $0, prompt: $1) }
        }
        onStart(DebateGame(agents: agents, debates: debates, length: length, model: model))
    }
}

// MARK: - Chat

struct DebateChatView: View {
    @Environment(DataStore.self) private var store
    let game: DebateGame
    var onNewGame: () -> Void

    @State private var question = ""
    @State private var showTypes = false
    @State private var confirmEnd = false

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(spacing: 10) {     // not lazy: a debate is short, and scrolling to the end needs the real heights
                    Text("\(game.agents[0].politician.name) vs \(game.agents[1].politician.name)").font(.headline).padding(.top, 12)
                    if game.messages.isEmpty {
                        Text("Open the debate: pick a topic, type a question, or just give \(game.nextSpeaker.name) the floor.")
                            .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center).padding(.vertical, 24)
                    }
                    ForEach(game.messages) { m in row(m) }
                    if game.phase == .choosing {
                        HStack(spacing: 8) {
                            ProgressView()
                            Text("\(game.nextSpeaker.name) is choosing their words…").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    if game.phase == .finished { GameSummary(game: game, onNewGame: onNewGame) }
                    Color.clear.frame(height: 1).id("end")
                }
                .padding(.horizontal, 12)
                .padding(.bottom, 12)
            }
            .background(Color(uiColor: .systemGroupedBackground))
            .scrollDismissesKeyboard(.interactively)
            .onChange(of: game.phase) { withAnimation { proxy.scrollTo("end", anchor: .bottom) } }
        }
        .onChange(of: game.messages.count) { announceLast() }
        .safeAreaInset(edge: .bottom) { controls }
        .navigationTitle(game.phase == .finished ? "Debate over" : "\(game.verdicts.count) of \(game.length) judged")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if game.phase != .finished {
                ToolbarItem(placement: .cancellationAction) { Button("End") { confirmEnd = true } }
            }
            ToolbarItem(placement: .primaryAction) {
                Button { showTypes = true } label: { Label("Fallacy types", systemImage: "questionmark.circle") }
            }
        }
        .confirmationDialog("End this debate?", isPresented: $confirmEnd, titleVisibility: .visible) {
            Button("End debate", role: .destructive) { if game.verdicts.isEmpty { onNewGame() } else { game.finish() } }
        }
        .sheet(isPresented: $showTypes) { FallacyTypesSheet() }
    }

    @ViewBuilder private func row(_ m: GameMessage) -> some View {
        switch m.body {
        case .moderator(let text): ModeratorBubble(text: text)
        case .candidate(let line, let aside):
            LineBubble(line: line, aside: aside, politician: store.politician(line.politician),
                       trailing: line.politician == game.agents[1].politician.id,
                       fallacies: game.verdicts.first { $0.line.id == line.id }?.verdict.fallacies ?? [])
        case .verdict(let verdict, let line): VerdictBubble(verdict: verdict, line: line)
        }
    }

    @ViewBuilder private var controls: some View {
        switch game.phase {
        case .open:
            VStack(spacing: 10) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(GameTopic.all) { t in
                            Button(t.name) { ask("Let's talk about \(t.sentenceName).", topic: t) }
                                .buttonStyle(.bordered).buttonBorderShape(.capsule).font(.callout)
                        }
                    }
                    .padding(.horizontal, 12)
                }
                HStack(spacing: 8) {
                    TextField("Ask \(game.nextSpeaker.name) a question", text: $question)
                        .textFieldStyle(.roundedBorder)
                        .submitLabel(.send)
                        .onSubmit { ask(question) }
                    Button(question.trimmingCharacters(in: .whitespaces).isEmpty ? (game.messages.isEmpty ? "Start" : "Go on") : "Ask") { ask(question) }
                        .buttonStyle(.borderedProminent)
                }
                .padding(.horizontal, 12)
            }
            .padding(.vertical, 10)
            .background(.bar)
        case .awaitingCall:
            HStack(spacing: 10) {
                Button { game.call(.clean) } label: { Text("No fallacy").frame(maxWidth: .infinity) }
                    .buttonStyle(.bordered)
                Menu {
                    ForEach(fallacyDefinitions.keys.sorted(), id: \.self) { c in
                        Button { game.call(.fallacy(category: c)) } label: { Text(c); Text(fallacyHints[c] ?? "") }    // the second text shows as a subtitle
                    }
                    Divider()
                    Button("Not sure which") { game.call(.fallacy(category: nil)) }
                } label: { Label("Fallacy!", systemImage: "exclamationmark.triangle.fill").frame(maxWidth: .infinity) }
                    .buttonStyle(.borderedProminent)
                    .tint(Color.fallacy)
            }
            .controlSize(.large)
            .padding(12)
            .background(.bar)
        case .choosing, .finished: EmptyView()
        }
    }

    /// The buttons that were just used disappear, so VoiceOver has to be told what came of them.
    private func announceLast() {
        switch game.messages.last?.body {
        case .candidate(let line, _): UIAccessibility.post(notification: .announcement, argument: "\(store.politician(line.politician)?.name ?? ""): \(line.text)")
        case .verdict(let verdict, _): UIAccessibility.post(notification: .announcement, argument: verdict.title + (game.phase == .finished ? ". Debate over: \(game.score) of \(game.bestScore) points." : ""))
        case .moderator, nil: break
        }
    }

    private func ask(_ text: String, topic: GameTopic? = nil) {
        question = ""
        Task { await game.giveFloor(question: text, topic: topic) }
    }
}

/// One-line reminders for the menu; the full definitions are in `fallacyDefinitions`.
private let fallacyHints = [
    "Ad Hominem": "Attacks the person",
    "Appeal to Emotion": "Loaded words, fear, pity, flag waving",
    "Appeal to Authority": "“Experts say”, “everyone knows”",
    "False Cause": "It came after, so it was caused by",
    "Slippery Slope": "One step leads to disaster",
    "Slogans": "A catchphrase instead of a reason",
]

struct ModeratorBubble: View {
    var text: String
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("You, the moderator").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            Text(text).font(.callout)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.claim.opacity(0.12), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }
}

/// A candidate's line. The annotated passages are underlined once the user has made a call.
struct LineBubble: View {
    var line: Line
    var aside: GameMessage.Aside?
    var politician: Politician?
    var trailing: Bool
    var fallacies: [Fallacy]

    var body: some View {
        HStack(spacing: 0) {
            if trailing { Spacer(minLength: 40) }
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    PartyDot(politician: politician)
                    Text(politician?.name ?? line.politician).font(.caption.weight(.semibold))
                    Spacer()
                    Text(line.date?.prettyDate ?? String(line.year)).font(.caption2).foregroundStyle(.secondary)
                }
                Text(attributed).font(.body).fontDesign(.serif).lineSpacing(3)
                if let aside { Text(aside.note).font(.caption2).foregroundStyle(.secondary) }
            }
            .padding(12)
            .background(Color(uiColor: .secondarySystemGroupedBackground))
            .overlay(alignment: .leading) { if let politician { Rectangle().fill(politician.partyColor).frame(width: 4) } }
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            .accessibilityElement(children: .combine)
            // VoiceOver doesn't read the underlining.
            .accessibilityHint(fallacies.isEmpty ? "" : "Annotated: " + fallacies.compactMap { Reviewer.quote(of: $0, in: line) }.joined(separator: "; "))
            if !trailing { Spacer(minLength: 40) }
        }
    }

    private var attributed: AttributedString {
        var a = AttributedString(line.text)
        for f in fallacies {
            guard let r = Reviewer.range(of: f, in: line) else { continue }
            let u = a.unicodeScalars
            let range = u.index(u.startIndex, offsetBy: r.lowerBound)..<u.index(u.startIndex, offsetBy: r.upperBound)
            a[range].underlineStyle = Text.LineStyle(pattern: .solid, color: Color.fallacy)
            a[range].backgroundColor = Color.fallacy.opacity(0.12)
        }
        return a
    }
}

private extension GameMessage.Aside {
    var note: String {
        switch self {
        case .near: "No line on exactly this, so they stayed close to it."
        case .offTopic: "No line on this, so they changed the subject."
        case .exhausted: "Nothing more on this, so they changed the subject."
        }
    }
}

private extension Verdict {
    var title: String {
        switch outcome {
        case .caught: named == nil ? "Good call: there is a fallacy" : namedCorrectly ? "Exactly right" : "There is a fallacy, but of another type"
        case .falseAlarm: "No fallacy is annotated here"
        case .missed: "You let one through"
        case .rightlyPassed: "Right, no fallacy is annotated here"
        }
    }
}

struct VerdictBubble: View {
    var verdict: Verdict
    var line: Line

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(verdict.title, systemImage: verdict.isCorrect ? "checkmark.seal.fill" : "xmark.seal.fill")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(verdict.isCorrect ? Color.support : Color.attack)
            if let named = verdict.named, !verdict.namedCorrectly { Text("You said \(named).").font(.footnote).foregroundStyle(.secondary) }
            ForEach(marks, id: \.kind) { m in
                VStack(alignment: .leading, spacing: 4) {
                    Text(m.kind).font(.footnote.weight(.semibold)).foregroundStyle(Color.fallacy)
                    Text("The annotators marked \(m.quotes.map { "“\($0)”" }.joined(separator: ", "))").font(.footnote).fontDesign(.serif)
                    if let d = fallacyDefinitions[m.category] { Text(d).font(.caption).foregroundStyle(.secondary) }
                }
            }
            HStack {
                Text("Reviewer").font(.caption).foregroundStyle(.secondary)
                Spacer()
                NavigationLink(value: Route.debate(id: line.debateId, turn: line.turnId)) { Text("See it in the debate").font(.caption) }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background((verdict.isCorrect ? Color.support : Color.attack).opacity(0.1), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    /// One entry per type of fallacy, since a line can carry the same type several times.
    private var marks: [(kind: String, category: String, quotes: [String])] {
        var out: [(kind: String, category: String, quotes: [String])] = []
        for f in verdict.fallacies {
            guard let quote = Reviewer.quote(of: f, in: line) else { continue }
            let kind = f.subcategory.isEmpty || f.subcategory.lowercased() == f.category.lowercased() ? f.category : "\(f.category) · \(f.subcategory)"
            if let i = out.firstIndex(where: { $0.kind == kind }) {
                // "marriage penalty" inside "the marriage penalty" is one mark, not two.
                if out[i].quotes.contains(where: { $0.contains(quote) }) { continue }
                out[i].quotes = out[i].quotes.filter { !quote.contains($0) } + [quote]
            } else { out.append((kind, f.category, [quote])) }
        }
        return out
    }
}

struct GameSummary: View {
    var game: DebateGame
    var onNewGame: () -> Void

    private func count(_ o: Verdict.Outcome) -> Int { game.verdicts.filter { $0.verdict.outcome == o }.count }

    var body: some View {
        VStack(spacing: 14) {
            Text(game.fallaciesHeard == 0 ? "No fallacy came up" : "You caught \(count(.caught)) of \(game.fallaciesHeard) fallac\(game.fallaciesHeard == 1 ? "y" : "ies")")
                .font(.title2.weight(.semibold))
            Text("\(game.score) of \(game.bestScore) points: \(game.correct) right call\(game.correct == 1 ? "" : "s"), \(game.named) type\(game.named == 1 ? "" : "s") named.")
                .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
            HStack {
                StatPill(value: count(.caught), label: "caught", color: .support)
                StatPill(value: count(.missed), label: "missed", color: .attack)
                StatPill(value: count(.falseAlarm), label: "false alarms", color: .attack)
                StatPill(value: count(.rightlyPassed), label: "rightly passed", color: .support)
            }
            Button("New debate", action: onNewGame).buttonStyle(.borderedProminent)
        }
        .padding(16)
        .frame(maxWidth: .infinity)
        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }
}

struct FallacyTypesSheet: View {
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        NavigationStack {
            List(fallacyDefinitions.keys.sorted(), id: \.self) { c in
                VStack(alignment: .leading, spacing: 4) {
                    Text(c).font(.headline)
                    Text(fallacyDefinitions[c] ?? "").font(.callout).foregroundStyle(.secondary)
                }
            }
            .navigationTitle("Fallacy types")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } } }
        }
    }
}
