import re
import threading

from num2words import num2words

from .models import Profile

GUIDE = """\
# Preparing text for {title} voice-over

Text is spoken, not read. Rewrite it into a short spoken script before calling `speak`.

## 1. Compress
- Keep the point, drop the scaffolding. Default target: under ~120 words (~45 s) unless the user asks for the full text.
- Lead with the answer or outcome, then 1-3 key details. Skip caveats, repetitions, sign-offs, and "here is..." preambles.
- Lists and tables become one or two flowing sentences ("Three things changed: A, B, and C.").
- Use short sentences. One idea per sentence. Punctuation is prosody: commas = short pause, full stop = longer pause, "..." = trailing off, "—" = break.

## 2. Remove what can't be heard
- Code blocks, diffs, logs, stack traces, JSON: drop them. If essential, describe in one sentence ("I added a retry loop to the upload function.").
- URLs, file paths, hashes, IDs, emails: drop or name them ("the config file", "the link above"). Say a file name only if it matters, as words ("the server dot py file").
- Markdown symbols (#, *, `, |, >, bullets), emojis, footnotes, citations, parenthetical asides: remove.
- identifiersLikeThis / snake_case: say as words ("the speak tool", "the voice ID").

## 3. Normalize for pronunciation
- Numbers: write as words when it reads better: "2026" -> "twenty twenty-six" (year) vs "two thousand twenty-six" (count); "3.5" -> "three and a half"; "1,200" -> "twelve hundred"; "v2.1" -> "version two point one".
- Russian: write numbers as words in the grammatically correct case and gender ("в 2 файлах" -> "в двух файлах", "21 минута" -> "двадцать одна минута"), and expand abbreviations ("т.е." -> "то есть", "млн" -> "миллионов", "руб." -> "рублей").
- Units and symbols: "%" -> "percent" / "процентов", "$5" -> "five dollars", "->" -> "to", "~" -> "about", "x2" -> "twice", "&" -> "and", "+" -> "plus", "°C" -> "degrees".
- Dates and times: "Dec 11" -> "December eleventh", "14:30" -> "two thirty pm" / "четырнадцать тридцать".
- Acronyms: spell those that are spelled out with spaces or dots if needed ("A-P-I", "M-C-P"); leave ones read as words ("NASA"). Latin acronyms inside Russian text are fine as-is or transliterated ("эм-си-пи").
- Keep one language per utterance; translate stray foreign words or wrap a deliberate foreign phrase in a language tag.

## 4. Perform it like a real person in this situation
You are directing an actor. The goal is a take that sounds like a real person reacting to this specific moment: different every time, because the moment is different every time. A flat, evenly tagged read fails. So does the same "excited presenter" routine on every run.

### Syntax
{syntax}
### Step 1: read the context before writing a single cue
- **What happened?** A win, a failure, a fix after a long struggle, a routine status, a warning, an apology, an explanation, a question back to the user.
- **What does it mean for the user?** Relief, bad news, a small step, a surprise, a decision they must make.
- **What is the mood of the conversation?** Look at how the user writes: frustrated, joking, rushed, curious, tired. Match it or gently lift it; never ignore it. A user who is annoyed doesn't want a giddy announcer.
- **What are the stakes?** Set an intensity from 1 to 5:
  - 1-2: routine updates. Alive but understated, closer to a colleague talking than a show.
  - 3: good or bad news.
  - 4-5: a real breakthrough or a disaster.
  Most voice-overs are 2-3. Don't default to 5.
- **Pick the speaker's attitude for this take** and keep it as the through-line, varying only its shades:
  - a slightly tired colleague at the end of a long day
  - a friend who is genuinely excited
  - a calm expert
  - a wry narrator
  - someone apologising
  - a coach reassuring a player
  - a storyteller
  The same words get a different delivery in a different situation.

### Step 2: make this run different from the previous ones
Check your earlier `speak` calls in this conversation and deliberately change at least three of these:
- **Opening:**
  - the result, flatly
  - a sound: [sighs], [laughs], [clears throat]
  - a question
  - mid-thought ("So, here's the thing...")
  - quietly, then building
  - a single word
- **Arc shape:**
  - rising: calm, then excited
  - falling: big start, then settling
  - flat, then one twist
  - steady and warm throughout
  - a roller-coaster: up, down, up
  - deadpan delivery with one crack of emotion at the end
- **Cue density:** sometimes a direction on every sentence. Sometimes only 2-3 in the whole script, letting a mood carry several sentences.
- **Signature moves:**
  - the whisper aside
  - the chuckle
  - the mock-ominous line
  - the "warm offer" at the end
  Use each at most once in a while, never in two consecutive voice-overs.
- **Ending:**
  - a punchline
  - a plain statement
  - a question
  - trailing off "..."
  - a sound
  - an abrupt stop

### Step 3: sound like a person, not a performer
- **Real speech is uneven.** Mix short and long sentences. Use 1-2 natural imperfections per script:
  - a filler ("well", "so", "ну", "в общем", "короче")
  - a self-correction ("I mean —", "в смысле —")
  - a hesitation ([hesitates], "hmm...")
  - a breath before a long sentence
  - trailing off
- **Emotion often leaks rather than being announced.** Understatement, dryness, a smile you can hear ([through a smile]) are often more real than [ecstatic]. Describe how a real person sounds in that exact situation: `[a bit tired, but pleased]`, `[trying not to laugh]`, `[relieved, almost laughing]`, `[carefully, choosing words]`, `[matter-of-fact, then softening]`.
- **Use non-verbal sounds only where motivated,** 0-2 per script. No sound is better than a random one.
- **Change the direction when the feeling changes,** not on a fixed schedule.
- **<emphasis> goes on the 1-2 words that carry the meaning,** never on whole sentences.
- **Don't fix the seed.** Sampling randomness is part of what makes each run sound alive.

### Palette (rotate; don't reuse a direction within a script)
- joy: pleased, delighted, relieved, proud, giddy, triumphant
- surprise: puzzled, incredulous, stunned, "wait, what?"
- tension: careful, urgent, uneasy, ominous, icy
- humour: dry, deadpan, teasing, wry, mock-serious, cheeky
- tenderness: soft, gentle, reassuring, nostalgic
- frustration: weary, exasperated, grumbling, fed up
- authority: calm, crisp, confident, matter-of-fact

### Stay coherent
- No contradictory directions in one cue.
- At most 3 descriptors per direction.
- No tags inside words, and no unclosed paired tags.
- Big feelings only for big moments.

### Examples
The same content, different contexts:
- Routine, mid-session, user relaxed: "[matter-of-fact, a little pleased] Tests are green. [short pause] Two bugs fixed, nothing else touched."
- After an hour of the user fighting the same failure: "[exhales sharply] Okay. [relieved, almost laughing] It passes. All of it. [pause] [quieter, wry] Turns out it was <emphasis>one</emphasis> missing await... the whole time."
- User is in a hurry: "[crisp, quick] Fixed, tested, pushed. Two bugs, both in the parser."

Russian, same content, two takes:
- Calm: "[спокойно, по-деловому] Сборка упала. Причина — лишняя запятая в конфиге. [мягче] Уже поправил."
- After the third failed build today: "[tsk] [устало, с иронией] Ну конечно... опять. [pause] [сдержанно] На этот раз — <emphasis>одна</emphasis> запятая. [выдох] Поправил, работает."

## 5. Sampling parameters (speak tool)
{sampling}
## Example
Input: "## Done ✅\\nI fixed `parse_config()` in `src/cfg.py` — it now handles 3 edge cases (empty, null, >10MB). See https://github.com/x/y/pull/42."
Spoken: "[relieved, upbeat] Done! [proud] I fixed the config parser — it now survives <emphasis>three</emphasis> nasty edge cases. [fast, playful] Empty files, null values, [mock-ominous, slow] and files over ten megabytes. [chuckles] They don't scare it anymore."
"""

INSTRUCTIONS = """\
{intro}

For "voice over the last message", "read that aloud", "say it", "озвучь" and similar:
1. Before the first voice-over in a conversation, call `tts_guide` and follow it: it has this model's cue syntax, the full performance rules, a direction palette and examples. This summary alone gives flat, samey takes.
2. Take the text they mean (by default your previous reply). Write the script in the language the user asks for or prefers (translate naturally), otherwise the source's language.
3. Make it speakable: keep the point (under ~120 words), drop code, URLs, paths and markdown, write numbers, units and abbreviations as words (in Russian, in the right case and gender).
4. Perform it. This matters most: a flat, evenly tagged read fails, and so does the same routine every time.
   - Read the moment: what happened, what it means for the user, their mood, the stakes. Pick an intensity from 1 to 5 (most takes are 2-3, big moments get more) and one attitude for the whole take: a tired colleague, an excited friend, a calm expert, a wry narrator, someone apologising, a reassuring coach, a storyteller.
   - Change at least three of these from your previous voice-overs in this conversation: the opening (the result flatly, a sound, a question, mid-thought, one word), the arc (rising, falling, flat with one twist, deadpan that cracks at the end), cue density (a direction per sentence, or two or three in total), the signature move (a whisper aside, a chuckle, a mock-ominous line, a warm offer) and the ending (a punchline, a question, trailing off, a sound, an abrupt stop).
   - Sound like a person, not a presenter: uneven sentence lengths, one or two fillers or hesitations ("well", "hmm...", "ну", "в общем"), a self-correction, a breath. Write concrete directions ({cue_examples}) rather than [happy], and change them when the feeling changes. Use 0-2 non-verbal sounds ([sighs], [laughs], [exhales sharply]) and only where motivated. Emphasise one or two words, never whole sentences.
   - {syntax_short}
5. Call `speak` with the script. Omit voice_id and the sampling params (temperature, top_p, top_k, speed, seed) unless the user asks: the user sets defaults per language in the Voiceover app. The tool returns once the audio is generated.
Do not paste the script back unless asked; just confirm briefly.
Use `list_voices` to find a voice by description and `set_default_voice` to change defaults, `transcribe` for speech-to-text of a local audio file, and `add_voice` to clone a voice from a local clip.
"""

CUE_EXAMPLES = "[a bit tired, but pleased], [trying not to laugh], [carefully, choosing words], [устало, с иронией]"

SYNTAX_SHORT_PAIRED = "Syntax: a free-form [direction] before the words it shapes holds until the next one; point sounds go where they happen; paired tags <emphasis>…</emphasis>, <whisper>…</whisper>, <soft>…</soft>, <slow>…</slow>, <fast>…</fast> must close."

SYNTAX_SHORT_POINT = "Syntax: a free-form [direction] before the words it shapes holds until the next one; point sounds go where they happen. This model has no paired tags: write [emphasis] one, [whisper] between us."


SYNTAX_PAIRED = """\
- `[direction]`: free-form text, placed before the words it shapes; holds until the next direction. Write it in English or in the script's language (`[шёпотом, заговорщически]`). There is no fixed list: the model reads directions as text, and common phrasings work most reliably.
- Point sounds go exactly where they happen: [laughs], [chuckles], [giggles], [snorts], [sighs], [relieved sigh], [exhales sharply], [gasps], [groans], [tsk], [hums], [clears throat], [sniffs], [breath], [shaky breath], [hesitates], [pause], [short pause], [long pause].
- Paired tags (must close): <emphasis>…</emphasis>, <stress>…</stress>, <whisper>…</whisper>, <soft>…</soft>, <forceful>…</forceful>, <slow>…</slow>, <fast>…</fast>.
- Multiple voices: `<|speaker:0|> line <|speaker:1|> line`."""

SYNTAX_POINT = """\
- `[direction]`: free-form text, placed before the words it shapes; holds until the next direction. Write it in English or in the script's language (`[шёпотом, заговорщически]`). There is no fixed list: the model reads directions as text, and common phrasings work most reliably.
- Point sounds go exactly where they happen: [laughs], [chuckles], [sighs], [exhales sharply], [gasps], [groans], [tsk], [clears throat], [breath], [hesitates], [pause], [short pause], [long pause].
- This model has no paired tags: put a point cue before the words instead, e.g. `[emphasis] one`, `[whisper] keep it between us`, `[low voice]`, `[slow]`. Paired tags like <emphasis>…</emphasis> in a script are converted to point cues automatically.
- Multiple voices: `<|speaker:0|> line <|speaker:1|> line`."""

SAMPLING = """\
- temperature (model default {temperature}): lower = steadier, flatter, more predictable; higher = more varied and emotive, with more risk of glitches.
- top_p (model default {top_p}): lower = safer delivery; higher = livelier.
- top_k (model default {top_k}): caps the main speech token to the K most likely candidates per step. Lower = steadier; below 30 it can sound flat. Leave unset unless asked.
- speed (default 1.0): post-processing time-stretch, 0.75-1.5; pitch is preserved.
- seed: fix it to reproduce a take."""

SPEED_CLOUD = "- speed (default 1.0): 0.5-2.0, applied by Fish Audio; pitch is preserved."


def _sampling(profile: Profile) -> str:
    d = profile.defaults
    text = (
        SAMPLING.replace("{temperature}", str(d["temperature"]))
        .replace("{top_p}", str(d["top_p"]))
        .replace("{top_k}", "no cap" if d["top_k"] is None else str(d["top_k"]))
    )
    if not profile.cloud:
        return text
    lines = [l for l in text.splitlines() if l[2:].split(" ")[0] in profile.params]
    lines = [SPEED_CLOUD if l.startswith("- speed") else l for l in lines]
    if "temperature" not in profile.params:
        lines.insert(0, "- Fish Audio tunes sampling for this model itself; temperature, top_p, top_k and seed are ignored.")
    else:
        lines.append("- top_k and seed are ignored by the cloud API.")
    return "\n".join(lines)


def guide(profile: Profile) -> str:
    sampling = _sampling(profile)
    return (
        GUIDE.replace("{title}", profile.title)
        .replace("{syntax}", SYNTAX_PAIRED if profile.paired_tags else SYNTAX_POINT)
        .replace("{sampling}", sampling)
    )


def instructions(profile: Profile) -> str:
    return (
        INSTRUCTIONS.replace("{intro}", profile.intro)
        .replace("{cue_examples}", CUE_EXAMPLES)
        .replace("{syntax_short}", SYNTAX_SHORT_PAIRED if profile.paired_tags else SYNTAX_SHORT_POINT)
    )


PAIRED_TAGS = ("whisper", "emphasis", "stress", "soft", "forceful", "slow", "fast")
LANG_TAGS = ("english", "russian", "french", "spanish", "german", "japanese", "chinese", "korean", "italian")
KEEP_TAG_RE = re.compile(
    r"</?(?:%s)>|<\|speaker:\d+\|>|<\|phoneme_(?:start|end)\|>" % "|".join(PAIRED_TAGS + LANG_TAGS)
)
CUE_RE = re.compile(r"\[[^\]]*\]")

_identifiers: dict[tuple[str, ...], object] = {}
_id_lock = threading.Lock()


def _identifier(languages: tuple[str, ...]):
    from py3langid.langid import MODEL_FILE, LanguageIdentifier

    with _id_lock:
        if languages not in _identifiers:
            ident = LanguageIdentifier.from_model_file(MODEL_FILE, norm_probs=True)
            ident.set_languages(list(languages) or None)
            _identifiers[languages] = ident
        return _identifiers[languages]


def _plain(text: str) -> str:
    return KEEP_TAG_RE.sub(" ", CUE_RE.sub(" ", text))


def detect_language(text: str, languages: list[str]) -> str:
    if len(languages) == 1:
        return languages[0]
    plain = _plain(text)
    if not re.search(r"\w", plain):
        return languages[0]
    return _identifier(tuple(sorted(languages))).classify(plain)[0]


def sounds_like(text: str, lang: str, top: int = 3) -> bool:
    plain = _plain(text)
    if not re.search(r"\w", plain):
        return False
    return lang in [l for l, _ in _identifier(()).rank(plain)[:top]]


DEFAULT_WORDS = {"version": "v", "link": "", "percent": "%", "and": "&", "to": "—"}
WORDS = {
    "en": {"version": "version ", "link": "the link", "percent": "percent", "and": "and", "to": "to"},
    "ru": {"version": "версия ", "link": "ссылка", "percent": "процентов", "and": "и", "to": "до"},
    "uk": {"version": "версія ", "link": "посилання", "percent": "відсотків", "and": "і", "to": "до"},
    "es": {"version": "versión ", "link": "el enlace", "percent": "por ciento", "and": "y", "to": "a"},
    "pt": {"version": "versão ", "link": "o link", "percent": "por cento", "and": "e", "to": "para"},
    "fr": {"version": "version ", "link": "le lien", "percent": "pour cent", "and": "et", "to": "à"},
    "de": {"version": "Version ", "link": "der Link", "percent": "Prozent", "and": "und", "to": "bis"},
    "it": {"version": "versione ", "link": "il link", "percent": "per cento", "and": "e", "to": "a"},
    "pl": {"version": "wersja ", "link": "link", "percent": "procent", "and": "i", "to": "do"},
    "nl": {"version": "versie ", "link": "de link", "percent": "procent", "and": "en", "to": "naar"},
    "sv": {"version": "version ", "link": "länken", "percent": "procent", "and": "och", "to": "till"},
    "cs": {"version": "verze ", "link": "odkaz", "percent": "procent", "and": "a", "to": "do"},
    "tr": {"version": "sürüm ", "link": "bağlantı", "percent": "yüzde", "and": "ve", "to": "ile"},
}
DOT_DECIMAL = {"en", "zh", "ja", "ko", "th", "hi"}


EMOJI_RE = re.compile(
    "[\U0001f000-\U0001faff\U00002600-\U000027bf\U0001f900-\U0001f9ff\U00002b00-\U00002bff️‍]+"
)


def _number_words(match: re.Match, lang: str) -> str:
    raw = match.group(0)
    if lang in DOT_DECIMAL:
        num = raw.replace(",", "")
    else:
        num = raw.replace(" ", "").replace("\u00a0", "").replace("\u202f", "")
    try:
        if "." in num or ("," in num and lang not in DOT_DECIMAL):
            return num2words(float(num.replace(",", ".")), lang=lang)
        value = int(num)
        if lang == "en" and 1100 <= value <= 2099 and len(raw) == 4:
            return num2words(value, lang=lang, to="year")
        return num2words(value, lang=lang)
    except (ValueError, OverflowError, NotImplementedError):
        return raw


def clean_text(text: str, lang: str, numbers_to_words: bool = True) -> str:
    """Deterministic cleanup: strip markdown/code/URLs/emojis, optionally spell numbers. Keeps cue tags."""
    w = WORDS.get(lang, DEFAULT_WORDS)

    t = re.sub(r"```.*?(```|$)", " ", text, flags=re.S)
    t = re.sub(r"~~~.*?(~~~|$)", " ", t, flags=re.S)
    t = re.sub(r"!\[[^\]]*\]\([^)]*\)", " ", t)
    t = re.sub(r"\[([^\]]+)\]\((?:https?://|/|#)[^)]*\)", r"\1", t)
    t = re.sub(r"https?://\S+|www\.\S+", w["link"] or " ", t)
    t = re.sub(r"`([^`\n]+)`", lambda m: re.sub(r"[_./]+", " ", m.group(1).replace("()", "")), t)

    kept: list[str] = []
    t = KEEP_TAG_RE.sub(lambda m: kept.append(m.group(0)) or chr(0xE000 + len(kept) - 1), t)
    t = re.sub(r"<[^>\n]{1,80}>", " ", t)

    lines = []
    for line in t.splitlines():
        s = line.strip()
        if not s or re.fullmatch(r"[|:\-\s]+", s) or re.fullmatch(r"[-*_=]{3,}", s):
            continue
        s = re.sub(r"^#{1,6}\s*", "", s)
        s = re.sub(r"^>\s?", "", s)
        s = re.sub(r"^(?:[-*+•]|\d+[.)])\s+", "", s)
        if s.startswith("|"):
            s = ", ".join(c.strip() for c in s.strip("|").split("|") if c.strip())
        if s and s[-1] not in ".!?…:;,»\"')]>":
            s += "."
        lines.append(s)
    t = " ".join(lines)

    t = re.sub(r"(\*\*|__)(.+?)\1", r"\2", t)
    t = re.sub(r"(?<![\w*])[*_](\S(?:.*?\S)?)[*_](?![\w*])", r"\1", t)
    t = EMOJI_RE.sub(" ", t)
    t = re.sub(r"\s*(?:->|→|=>)\s*", f" {w['to']} ", t)
    t = t.replace("&", f" {w['and']} ").replace("~", "")

    t = re.sub(r"\bv(?=\d)", w["version"], t)
    if numbers_to_words:
        t = re.sub(r"(\d+(?:[.,]\d+)?)\s*%", lambda m: f"{m.group(1)} {w['percent']}", t)
        pattern = r"(?<![\w.])\d{1,3}(?:,\d{3})+(?:\.\d+)?(?![\w])|(?<![\w.])\d+(?:[.,]\d+)?(?![\w])"
        t = re.sub(pattern, lambda m: _number_words(m, lang), t)

    t = re.sub(r"[#*`|^]", " ", t)
    t = re.sub("[\ue000-\uefff]", lambda m: kept[ord(m.group(0)) - 0xE000], t)
    t = re.sub(r"\s+([,.!?;:])", r"\1", t)
    t = re.sub(r"([!?])\.+", r"\1", t)
    return re.sub(r"\s{2,}", " ", t).strip()
