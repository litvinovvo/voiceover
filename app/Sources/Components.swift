import AppKit
import SwiftUI

@MainActor
final class TextController: ObservableObject {
    weak var textView: NSTextView?

    func insertCue(_ cue: String) {
        guard let tv = textView else { return }
        let range = tv.selectedRange()
        let selected = (tv.string as NSString).substring(with: range)
        var insertion: String
        var caretOffset: Int
        if cue.hasPrefix("<"), let close = cue.range(of: "></") {
            let tag = String(cue[cue.index(after: cue.startIndex)..<close.lowerBound])
            insertion = "<\(tag)>\(selected)</\(tag)>"
            caretOffset = tag.count + 2 + (selected as NSString).length
        } else {
            insertion = cue + " "
            caretOffset = (insertion as NSString).length
        }
        if tv.shouldChangeText(in: range, replacementString: insertion) {
            tv.replaceCharacters(in: range, with: insertion)
            tv.didChangeText()
        }
        tv.setSelectedRange(NSRange(location: range.location + caretOffset, length: 0))
        tv.window?.makeFirstResponder(tv)
    }
}

struct ScriptEditor: NSViewRepresentable {
    @Binding var text: String
    let controller: TextController

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        let tv = scroll.documentView as! NSTextView
        tv.delegate = context.coordinator
        tv.isRichText = false
        tv.allowsUndo = true
        tv.font = .systemFont(ofSize: 15)
        tv.textContainerInset = NSSize(width: 6, height: 8)
        tv.isAutomaticQuoteSubstitutionEnabled = false
        tv.isAutomaticDashSubstitutionEnabled = false
        tv.isAutomaticTextReplacementEnabled = false
        tv.string = text
        scroll.borderType = .noBorder
        scroll.drawsBackground = false
        tv.drawsBackground = false
        controller.textView = tv
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let tv = scroll.documentView as? NSTextView else { return }
        if tv.string != text {
            tv.string = text
        }
        context.coordinator.parent = self
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: ScriptEditor
        init(_ parent: ScriptEditor) { self.parent = parent }
        func textDidChange(_ notification: Notification) {
            guard let tv = notification.object as? NSTextView else { return }
            parent.text = tv.string
        }
    }
}

struct FlowLayout: Layout {
    var spacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? 400
        var x: CGFloat = 0, y: CGFloat = 0, rowH: CGFloat = 0
        for s in subviews {
            let size = s.sizeThatFits(.unspecified)
            if x + size.width > width, x > 0 {
                x = 0
                y += rowH + spacing
                rowH = 0
            }
            x += size.width + spacing
            rowH = max(rowH, size.height)
        }
        return CGSize(width: width, height: y + rowH)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX, y = bounds.minY, rowH: CGFloat = 0
        for s in subviews {
            let size = s.sizeThatFits(.unspecified)
            if x + size.width > bounds.maxX, x > bounds.minX {
                x = bounds.minX
                y += rowH + spacing
                rowH = 0
            }
            s.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
            x += size.width + spacing
            rowH = max(rowH, size.height)
        }
    }
}

struct Chip: View {
    let label: String
    var count: Int? = nil
    var on: Bool = false
    var mono: Bool = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Text(label).font(mono ? .system(size: 11, design: .monospaced) : .system(size: 12))
                if let count { Text("\(count)").font(.system(size: 11)).foregroundStyle(.secondary) }
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 3)
            .background(Capsule().fill(on ? Color.accentColor.opacity(0.18) : Color.secondary.opacity(0.12)))
            .overlay(Capsule().stroke(on ? Color.accentColor : .clear, lineWidth: 1))
            .foregroundStyle(on ? Color.accentColor : Color.primary)
        }
        .buttonStyle(.plain)
    }
}

struct CoverImage: View {
    let voice: Voice
    var size: CGFloat = 44

    var body: some View {
        Group {
            if voice.has_cover == true, let url = URL(string: "\(serverBase)/voices/\(voice.id)/cover") {
                AsyncImage(url: url) { phase in
                    if let img = phase.image {
                        img.resizable().scaledToFill()
                    } else {
                        placeholder
                    }
                }
            } else {
                placeholder
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: size * 0.2))
    }

    var placeholder: some View {
        ZStack {
            RoundedRectangle(cornerRadius: size * 0.2).fill(Color.secondary.opacity(0.15))
            Image(systemName: "waveform").foregroundStyle(.secondary)
        }
    }
}

struct StatusDot: View {
    let color: Color
    var body: some View { Circle().fill(color).frame(width: 8, height: 8) }
}

struct Card<Content: View>: View {
    let title: String
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title.uppercased()).font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
            content
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color(nsColor: .controlBackgroundColor)))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.secondary.opacity(0.15)))
    }
}


@MainActor func isDenoised(_ id: String) -> Bool {
    Backend.shared.state?.settings.denoise?.contains(id) ?? false
}

@MainActor func sampleURL(_ id: String) -> URL {
    URL(string: "\(serverBase)/voices/\(id)/sample" + (isDenoised(id) ? "?clean=1" : ""))!
}

@MainActor func sampleKey(_ id: String) -> String {
    "sample-\(id)-\(isDenoised(id))"
}

struct DenoiseToggle: View {
    let voiceId: String
    @ObservedObject private var b = Backend.shared
    @State private var working = false

    var body: some View {
        HStack(spacing: 6) {
            Toggle("Reduce noise", isOn: Binding(
                get: { b.state?.settings.denoise?.contains(voiceId) ?? false },
                set: { on in
                    working = true
                    LocalPlayer.shared.stop()
                    Task {
                        await b.admin("denoise", ["voice_id": voiceId, "enabled": on])
                        working = false
                    }
                }
            ))
            .toggleStyle(.switch)
            .controlSize(.small)
            .disabled(working)
            if working { ProgressView().controlSize(.small) }
        }
        .fixedSize()
        .help("Clean this voice's reference sample with DeepFilterNet before cloning, so background noise in the sample isn't reproduced. The sample preview plays the version in use.")
    }
}


struct ParamControl: View {
    let label: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    let limits: ClosedRange<Double>
    var step: Double = 0.01
    var fmt: String = "%.2f"
    var log = false
    let hint: String
    var compact = false

    @State private var text = ""
    @FocusState private var editing: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: compact ? 2 : 3) {
            HStack {
                Text(label).font(compact ? .caption : .callout.weight(.medium))
                    .foregroundStyle(compact ? .secondary : .primary)
                Spacer()
                TextField("", text: $text)
                    .font((compact ? Font.caption : .callout).monospacedDigit())
                    .multilineTextAlignment(.trailing)
                    .textFieldStyle(.plain)
                    .frame(width: 52)
                    .focused($editing)
                    .onSubmit(commit)
            }
            if log {
                Slider(value: Binding(
                    get: { Foundation.log(min(max(value, range.lowerBound), range.upperBound)) },
                    set: { value = snap(exp($0)) }
                ), in: Foundation.log(range.lowerBound)...Foundation.log(range.upperBound))
                .controlSize(compact ? .small : .regular)
            } else {
                Slider(value: Binding(
                    get: { min(max(value, range.lowerBound), range.upperBound) },
                    set: { value = snap($0) }
                ), in: range)
                .controlSize(compact ? .small : .regular)
            }
            if !compact {
                Text(hint).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(minWidth: 150)
        .help(hint)
        .onAppear { text = format(value) }
        .onChange(of: value) { if !editing { text = format(value) } }
        .onChange(of: editing) { if !editing { commit() } }
    }

    func snap(_ v: Double) -> Double {
        min(max((v / step).rounded() * step, limits.lowerBound), limits.upperBound)
    }

    func format(_ v: Double) -> String { String(format: fmt, v) }

    func commit() {
        if let d = Double(text.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: ".")), d.isFinite {
            value = min(max(d, limits.lowerBound), limits.upperBound)
        }
        text = format(value)
    }
}

struct TopKControl: View {
    @Binding var value: Int?
    var compact = false

    var body: some View {
        VStack(alignment: .leading, spacing: compact ? 2 : 3) {
            Toggle("Cap top-k", isOn: Binding(
                get: { value != nil },
                set: { value = $0 ? (value ?? 80) : nil }
            ))
            .toggleStyle(.checkbox).controlSize(.small)
            if value != nil {
                ParamControl(label: compact ? "top_k" : "Top-k", value: Binding(
                    get: { Double(value ?? 80) },
                    set: { value = Int($0) }
                ), range: 1...4097, limits: 1...4097, step: 1, fmt: "%.0f", log: true, hint: "Caps the main speech token to the K most likely of 4097 candidates per step. Off = the model's default (Drama 3: no cap, top-p alone decides; S2 Pro: 30). 50-100 = slightly steadier; below 30 it also narrows fine acoustic detail and can sound flat or robotic.", compact: compact)
            } else {
                Text(compact ? "top_k: model default" : "Top-k: model default").font(compact ? .caption : .callout).foregroundStyle(.secondary)
                if !compact {
                    Text("Caps the main speech token to the K most likely of 4097 candidates per step. Off = the model's default (Drama 3: no cap, top-p alone decides; S2 Pro: 30). 50-100 = slightly steadier; below 30 it also narrows fine acoustic detail and can sound flat or robotic.").font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .frame(minWidth: 150, alignment: .leading)
        .help("Caps the main speech token to the K most likely of 4097 candidates per step. Off = the model's default (Drama 3: no cap, top-p alone decides; S2 Pro: 30). 50-100 = slightly steadier; below 30 it also narrows fine acoustic detail and can sound flat or robotic.")
    }
}

struct SeedControl: View {
    @Binding var value: Int?
    var compact = false

    var body: some View {
        VStack(alignment: .leading, spacing: compact ? 2 : 3) {
            Text(compact ? "seed" : "Seed").font(compact ? .caption : .callout.weight(.medium))
                .foregroundStyle(compact ? .secondary : .primary)
            HStack(spacing: 4) {
                TextField("random", text: Binding(
                    get: { value.map(String.init) ?? "" },
                    set: { value = Int($0.trimmingCharacters(in: .whitespaces)) }
                ))
                .textFieldStyle(.roundedBorder)
                .frame(width: compact ? 90 : 110)
                Button { value = Int.random(in: 1...999_999) } label: { Image(systemName: "dice") }
                    .buttonStyle(.borderless).help("Pick a random seed and keep it")
                if value != nil {
                    Button { value = nil } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.borderless).foregroundStyle(.secondary).help("Back to random")
                }
            }
            if !compact {
                Text("Same seed + same text + same voice + same params = the same take. Empty = a new random take each time.").font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
        .help("Same seed + same text + same voice + same params = the same take. Empty = a new random take each time.")
    }
}

let testLines: [String: String] = [
    "en": "[warm] Hi! This is how voice-overs will sound by default. <emphasis>Like it</emphasis>?",
    "ru": "[тепло] Привет! Так будут звучать озвучки по умолчанию. <emphasis>Нравится</emphasis>?",
    "uk": "[тепло] Привіт! Так звучатимуть озвучення за замовчуванням. <emphasis>Подобається</emphasis>?",
    "es": "[cálido] ¡Hola! Así sonarán las locuciones por defecto. ¿Te <emphasis>gusta</emphasis>?",
    "pt": "[caloroso] Olá! É assim que as narrações vão soar por padrão. <emphasis>Gostou</emphasis>?",
    "fr": "[chaleureux] Salut ! Voici comment sonneront les voix off par défaut. Ça te <emphasis>plaît</emphasis> ?",
    "de": "[warm] Hallo! So klingen Sprachausgaben standardmäßig. <emphasis>Gefällt</emphasis> es dir?",
    "it": "[caloroso] Ciao! Ecco come suoneranno le voci fuori campo predefinite. Ti <emphasis>piace</emphasis>?",
    "pl": "[ciepło] Cześć! Tak domyślnie będą brzmieć nagrania lektorskie. <emphasis>Podoba</emphasis> ci się?",
    "nl": "[warm] Hoi! Zo klinken voice-overs standaard. Vind je het <emphasis>mooi</emphasis>?",
    "sv": "[varmt] Hej! Så här låter uppläsningarna som standard. <emphasis>Gillar</emphasis> du det?",
    "cs": "[vřele] Ahoj! Takhle budou ve výchozím nastavení znít namluvené texty. <emphasis>Líbí</emphasis> se ti to?",
    "tr": "[sıcak] Merhaba! Seslendirmeler varsayılan olarak böyle duyulacak. <emphasis>Beğendin</emphasis> mi?",
    "zh": "[温暖] 你好！默认的配音就是这样的。<emphasis>喜欢</emphasis>吗？",
    "ja": "[温かく] こんにちは！デフォルトのナレーションはこんな感じです。<emphasis>気に入りました</emphasis>か？",
    "ko": "[따뜻하게] 안녕하세요! 기본 음성은 이렇게 들립니다. <emphasis>마음에 드세요</emphasis>?",
    "ar": "[بدفء] مرحبًا! هكذا سيبدو التعليق الصوتي افتراضيًا. هل <emphasis>يعجبك</emphasis>؟",
    "fa": "[گرم] سلام! صداگذاری به طور پیش‌فرض این‌طور شنیده می‌شود. <emphasis>دوستش داری</emphasis>؟",
    "hi": "[गर्मजोशी से] नमस्ते! डिफ़ॉल्ट रूप से वॉइस-ओवर ऐसा सुनाई देगा। <emphasis>पसंद आया</emphasis>?",
    "id": "[hangat] Halo! Beginilah suara narasi secara default. <emphasis>Suka</emphasis>?",
    "vi": "[ấm áp] Xin chào! Giọng đọc mặc định sẽ nghe như thế này. Bạn có <emphasis>thích</emphasis> không?",
    "th": "[อบอุ่น] สวัสดี! นี่คือเสียงพากย์เริ่มต้น <emphasis>ชอบไหม</emphasis>?",
]

func testLine(_ lang: String) -> String { testLines[lang] ?? testLines["en"]! }

struct LanguageFilter: View {
    @Binding var selection: String
    @ObservedObject private var b = Backend.shared

    var body: some View {
        Picker("", selection: $selection) {
            Text("All languages").tag("all")
            ForEach(b.libraryLanguages, id: \.self) { Text(b.languageName($0)).tag($0) }
        }
        .labelsHidden()
        .fixedSize()
        .help("Filter by the voice's original language. Any voice can speak any language.")
    }
}

func fmtDefault(_ v: Double) -> String { String(format: "%g", v) }
